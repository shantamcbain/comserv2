package Comserv::Controller::Admin::Git;

use Moose;
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)
use Comserv::Util::Logging;
use Comserv::Util::AdminAuth;
use Comserv::Util::BackupManager;
use Comserv::Util::Git;
use Comserv::Util::CommitMessage;
use Try::Tiny;
use File::Temp;
use File::Copy;
use File::Path qw(make_path);
use Archive::Tar;
use POSIX qw(strftime);
use JSON;

BEGIN { extends 'Catalyst::Controller'; }

sub auto : Private {
    my ( $self, $c ) = @_;
    return 1;
}

=head1 NAME

Comserv::Controller::Admin::Git - Git operations controller

=head1 DESCRIPTION

Handles all Git-related administrative operations including pull, deployment, and branch management.
Separated from main Admin controller to reduce file size and improve maintainability.

=cut

# Returns an instance of the logging utility
sub logging {
    my ($self) = @_;
    return Comserv::Util::Logging->instance();
}

# Returns an instance of the admin auth utility
sub admin_auth {
    my ($self) = @_;
    return Comserv::Util::AdminAuth->new();
}

# Returns an instance of the backup manager utility
sub backup_manager {
    my ($self, $c) = @_;
    my $app_dir = $c ? $c->config->{home} : undef;
    return Comserv::Util::BackupManager->new($app_dir ? (app_dir => $app_dir) : ());
}

# Returns the Git service (Comserv::Util::Git). All low-level git execution now
# lives there; controller methods are thin delegates (Phase C).
sub git_service {
    my ($self) = @_;
    $self->{_git_service} ||= Comserv::Util::Git->new(logging => $self->logging);
    return $self->{_git_service};
}

=head2 repo_path

Resolve the git repository root.

CRITICAL: this replaced 15 hardcoded C<chdir('/home/shanta/PycharmProjects/comserv2')> calls.
Those calls permanently changed the working directory of the persistent Twiggy/Starman worker,
which broke Plack::Middleware::Static / Catalyst::Plugin::Static::Simple. Static::Simple is
configured in Comserv.pm with C<< include_path => [ 'root' ] >> — a RELATIVE path. Once the worker
chdir'd to the repo root, 'root' resolved to C<comserv2/root> (which exists but contains only
ai/ and session/, no static/) instead of C<comserv2/Comserv/root>, so every /static/*.css and
/static/*.js 404'd for that worker until the app was manually restarted.

Never chdir in a request handler. Use C<git -C $repo> instead.

Resolution order: config C<git_repo_path> -> env COMSERV_GIT_REPO -> C<< $c->path_to('..') >>.

=cut

sub repo_path {
    my ($self, $c) = @_;

    my $path;
    $path = $c->config->{git_repo_path} if $c && $c->config->{git_repo_path};
    $path ||= $ENV{COMSERV_GIT_REPO};
    $path ||= $c->path_to('..')->stringify if $c;

    return $path;
}

=head2 _git

Run a git command against the repository WITHOUT changing the process working directory.

Takes the argument string exactly as it would appear after 'git' (e.g. 'status --porcelain').
Returns the combined stdout/stderr, matching the previous backtick behaviour so callers are
unchanged.

=cut

sub _git {
    my ($self, $c, $args) = @_;

    my $repo = $self->repo_path($c);
    return '' unless defined $repo && length $repo;

    # -C makes git operate on $repo without touching our cwd.
    return `git -C "$repo" $args`;
}

=head2 _bind_target

Read the dashboard "target" selector (param 'target') and stash it for the rest
of the request. Every git op in this controller then runs against that target:
local (this app host) or a remote host reached over SSH by the service layer.
Returns the resolved key (or '' for local).

=cut

sub _git_back {
    my ($self, $c) = @_;
    my $t = $c->stash->{git_target} // '';
    return $c->uri_for('/admin/git', { target => $t }) if $t && $t ne 'local';
    return $c->uri_for('/admin/git');
}

sub _bind_target {
    my ($self, $c) = @_;
    my $t = $c->req->param('target');
    $t = '' unless defined $t;
    $c->stash->{git_target} = $t;
    return $t;
}

# Bind the posted target and return resolve_target's error, or '' when the
# key is allowed (local, a TARGET_HOSTS row, or a registered external repo).
# Suggest and any other read that runs git must stop on a non-empty return
# instead of falling through to the Comserv checkout.
sub _suggest_target_error {
    my ($self, $c) = @_;
    my $t = $self->_bind_target($c);
    my $info = $self->git_service->resolve_target($c, $t);
    return $info->{error} || '';
}

=head2 _git_list

Run a git command with EXPLICIT ARGUMENT LIST — no shell, no interpolation.

Unlike _git (which builds a shell string and is fine for fixed internal commands), _git_list
is the ONLY safe way to pass browser-supplied values (file paths, messages) to git: each argument
is handed to git as a distinct argv element via IPC::Run3, so shell metacharacters in a filename
or commit message can never be interpreted.

The name refers to the explicit argument list passed to git, not to listing branches. Branch
listing is provided by C<get_local_branches>.

Usage: my ($out, $code) = $self->_git_list($c, 'add', '--', @paths);
Returns (combined_output, exit_code). Returns ('', -1) if the repo path can't be resolved.

=cut

sub _git_list {
    my ($self, $c, @argv) = @_;

    # Honor the per-request target bound by _bind_target (dashboard selector).
    # For a remote target we delegate to the service's SSH runner so file paths
    # and messages are still passed as discrete argv elements (no shell).
    if (my $t = $c->stash->{git_target}) {
        my $tinfo = $self->git_service->resolve_target($c, $t);
        # Unregistered/broken target: refuse rather than falling through to the
        # Comserv checkout below (that is the wrong repo, and this path feeds
        # _validate_paths for writes).
        return ('', -1) if $tinfo->{error};
        if ($tinfo->{mode} eq 'ssh') {
            my $r = $self->git_service->_ssh_exec_git($c, $tinfo, @argv);
            return ($r->{output}, $r->{exit_code});
        }
        # External local repo: never fall through to the Comserv checkout.
        if ($tinfo->{external}) {
            my $repo = $tinfo->{repo};
            return ('', -1) unless defined $repo && length $repo && -d $repo;
            require IPC::Run3;
            my $out = '';
            IPC::Run3::run3([ 'git', '-C', $repo, @argv ], \undef, \$out, \$out);
            my $code = $? >> 8;
            return ($out, $code);
        }
    }

    my $repo = $self->repo_path($c);
    return ('', -1) unless defined $repo && length $repo;

    require IPC::Run3;
    my $out = '';
    IPC::Run3::run3([ 'git', '-C', $repo, @argv ], \undef, \$out, \$out);
    my $code = $? >> 8;
    return ($out, $code);
}

=head2 _validate_paths

Gate browser-supplied file paths before any write. A path is accepted ONLY if it appears in the
current C<git status --porcelain> (tracked-changed OR untracked). Anything else — a path not in the
working-tree change set, an absolute path, a C<..> traversal, or a symlink whose real target escapes
the repo root — is rejected and logged at 'warn'.

Returns a hashref:
  { valid => [\@ok_paths], invalid => [\@rejected], untracked => { path => 1, ... } }

=cut

sub _validate_paths {
    my ($self, $c, $paths) = @_;

    my $tkey = $c->stash->{git_target} // '';
    my $tinfo = $self->git_service->resolve_target($c, $tkey);
    my $is_remote = ($tinfo->{mode} eq 'ssh');

    my %known;       # path => tracked|untracked
    # Read the change set from the TARGET repo (local or remote-over-SSH). For a
    # remote target this queries the remote server, so the file list we validate
    # against is the right one for where the write will actually land.
    my ($porcelain) = $self->_git_list($c, 'status', '--porcelain');
    for my $line (split /\n/, $porcelain // '') {
        # format: XY <path>   (XY = two status chars, then a space)
        next unless $line =~ /^(..)\s(.+)$/;
        my ($xy, $file) = ($1, $2);
        # porcelain may quote paths with odd chars or show "old -> new" on renames.
        # Index the destination: that is the path git add/commit can take.
        $file =~ s/^"(.*)"\z/$1/;
        $file = (split / -> /, $file)[-1] if $file =~ / -> /;
        $file =~ s/^"(.*)"\z/$1/;
        $known{$file} = ($xy eq '??') ? 'untracked' : 'tracked';
    }

    my $repo = $tinfo->{repo};

    # Porcelain paths are REPO-ROOT-relative, but the editor/dashboard collectors
    # emit APP-dir-relative paths when the app sits one level below the toplevel
    # (this worktree: repo .../aisystem/Comserv, app .../aisystem/Comserv/Comserv).
    # `data/ai_trials/x.json` was therefore rejected while `Comserv/data/ai_trials/
    # x.json` was present in the change set. Build the alias once and retry the
    # candidate with it; the alias can only PREPEND, so the traversal/absolute
    # guards above still hold.
    my $alias_prefix = '';
    if (!$is_remote && $repo) {
        require Cwd;
        my $root = Cwd::abs_path($repo) // $repo;
        my $app  = eval { Cwd::abs_path($c->path_to('')->stringify) } // '';
        if (length $app && length $root && $app ne $root && index($app, "$root/") == 0) {
            $alias_prefix = substr($app, length($root) + 1) . '/';
        }
    }

    my (@valid, @invalid, %untracked);

    for my $p (@{ $paths || [] }) {
        next unless defined $p && length $p;

        if ($p =~ m{(?:^|/)\.\.(?:/|$)} || $p =~ m{^/}) {
            push @invalid, $p; next;   # traversal or absolute
        }
        if (!exists $known{$p} && length $alias_prefix
            && index($p, $alias_prefix) != 0) {
            my $aliased = $alias_prefix . $p;
            if (exists $known{$aliased}) {
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_validate_paths',
                    "resolved app-relative path '$p' to repo-relative '$aliased'");
                $p = $aliased;   # canonical form, also what git gets below
            }
        }
        # The working-tree row used to submit the porcelain display
        # "old -> new". That string is not a path. Accept it and hand git
        # the destination, which is what the change set is indexed by.
        if ($p =~ / -> /) {
            my $dest = (split / -> /, $p)[-1];
            $dest =~ s/^"(.*)"\z/$1/;
            if (!exists $known{$dest} && length $alias_prefix
                && index($dest, $alias_prefix) != 0
                && exists $known{$alias_prefix . $dest}) {
                $dest = $alias_prefix . $dest;
            }
            if (exists $known{$dest}) {
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_validate_paths',
                    "resolved rename path to '$dest'");
                $p = $dest;
            }
        }
        unless (exists $known{$p}) {
            push @invalid, $p; next;   # not in the working-tree change set
        }
        # symlink-escape guard: real path must sit under the repo root. Only
        # possible to check for a LOCAL target (remote files aren't stat-able here).
        if (!$is_remote) {
            my $full = "$repo/$p";
            if (-l $full) {
                require Cwd;
                my $real = Cwd::abs_path($full);
                if (!$real || index($real, $repo) != 0) { push @invalid, $p; next; }
            }
        }

        push @valid, $p;
        $untracked{$p} = 1 if $known{$p} eq 'untracked';
    }

    if (@invalid) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_validate_paths',
            "Rejected git paths (not in working-tree change set or unsafe): " . join(', ', @invalid));
    }

    return { valid => \@valid, invalid => \@invalid, untracked => \%untracked,
             alias_prefix => $alias_prefix };
}

=head2 dashboard_action

Single POST endpoint for all Git dashboard write operations. POST-only, admin-gated,
requires C<confirm=1>, and dispatches on the C<op> parameter. Every file-targeted op runs its
paths through _validate_paths first and passes them to git as an explicit argv list (never a shell
string). On completion it redirects back to /admin/git with a flash message (PRG pattern).

Ops: stage, unstage, commit, push, delete, gitignore, stash.

=cut

sub dashboard_action :Path('/admin/git/action') :Args(0) {
    my ($self, $c) = @_;

    return unless $self->admin_auth->require_admin_access($c, 'git_dashboard_action');

    # Route every op below to the selected target (local or remote-over-SSH).
    $self->_bind_target($c);

    # A target that cannot be resolved (unregistered key, missing external checkout)
    # stops here: never let a write land in the Comserv checkout because the URL
    # named a repo that no longer exists in root/config/worktrees.json.
    if (my $terr = $self->git_service->resolve_target($c, $c->stash->{git_target} // '')->{error}) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'dashboard_action',
            "target error: $terr");
        $c->flash->{error_msg} = $terr;
        $c->response->redirect($self->_git_back($c));
        return;
    }

    # Every write is POST + confirm.
    unless ($c->req->method eq 'POST' && $c->req->param('confirm')) {
        $c->flash->{error_msg} = 'Git actions require a confirmed POST.';
        $c->response->redirect($self->_git_back($c));
        return;
    }

    my $op       = $c->req->param('op') || '';
    my @paths    = $c->req->param('paths');
    my $username = $c->session->{username} || ($c->user ? $c->user->username : 'unknown');

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'dashboard_action',
        "user=$username op=$op paths=" . join(',', @paths));

    my %needs_paths = map { $_ => 1 } qw(stage unstage delete gitignore stash);
    # 'commit' also accepts ticked paths (to auto-stage them) but, unlike the
    # others, an empty selection is valid — it commits whatever is already staged.
    my %requires_selection = map { $_ => 1 } qw(stage unstage delete gitignore stash);
    my $validated;
    if ($needs_paths{$op} || $op eq 'commit') {
        $validated = $self->_validate_paths($c, \@paths);
        if (@{ $validated->{invalid} }) {
            $c->flash->{error_msg} =
                "Rejected unsafe or unknown path(s): " . join(', ', @{ $validated->{invalid} })
                . " (must exactly match git status --porcelain on the bound target"
                . (($validated->{alias_prefix} // '') ne ''
                    ? ", either app-relative or prefixed with '$validated->{alias_prefix}'" : '')
                . ". Refresh view or select only current dirty paths for this target. Runtime data should be gitignored.)";
            $c->response->redirect($self->_git_back($c));
            return;
        }
        if ($requires_selection{$op} && !@{ $validated->{valid} }) {
            $c->flash->{error_msg} = 'No files selected.';
            $c->response->redirect($self->_git_back($c));
            return;
        }
    }

    my $ok = 0;
    my $msg = '';

    if ($op eq 'stage') {
        # Trial snapshots are runtime. Staging them as content re-commits a
        # timestamp and the next merge conflicts. Untrack instead; the file stays.
        my (@runtime, @rest);
        for my $p (@{ $validated->{valid} }) {
            if ($self->git_service->data_entry_runtime_path($p)) { push @runtime, $p }
            else { push @rest, $p }
        }
        my @msgs;
        my $failed = 0;
        if (@runtime) {
            my @tracked = grep { !$validated->{untracked}{$_} } @runtime;
            if (@tracked) {
                my ($out, $code) = $self->_git_list($c, 'rm', '--cached', '--', @tracked);
                if ($code != 0) {
                    $ok = 0;
                    $msg = "Untrack failed: $out";
                    $failed = 1;
                }
                else {
                    push @msgs, "Untracked " . scalar(@tracked) . " runtime trial file(s) (kept on disk). Commit to finish.";
                }
            }
            my $left = @runtime - @tracked;
            push @msgs, "Left $left untracked trial file(s) out of git." if $left && !$failed;
        }
        if (!$failed && @rest) {
            my ($out, $code) = $self->_git_list($c, 'add', '-f', '--', @rest);
            $ok = ($code == 0);
            $msg = $ok ? "Staged " . scalar(@rest) . " file(s)." : "Stage failed: $out";
            $msg .= ' ' . join(' ', @msgs) if @msgs && $ok;
        }
        elsif (!$failed) {
            $ok = @msgs ? 1 : 0;
            $msg = join(' ', @msgs) || 'Nothing staged.';
        }
    }
    elsif ($op eq 'unstage') {
        my ($out, $code) = $self->_git_list($c, 'restore', '--staged', '--', @{ $validated->{valid} });
        $ok = ($code == 0);
        $msg = $ok ? "Unstaged " . scalar(@{ $validated->{valid} }) . " file(s)." : "Unstage failed: $out";
    }
    elsif ($op eq 'commit') {
        my $message = $c->req->param('message') || '';
        $message =~ s/^\s+|\s+$//g;
        # Cycle clock (todo 3018): this request pays for the reviewer call and the
        # commit itself. The draft cost was stamped by suggest_commit_message.
        require Time::HiRes;
        my $cyc = { t0 => Time::HiRes::time(), review_secs => 0, commit_secs => 0 };
        if (!length $message) {
            $msg = 'Commit message is required.';
        }
        else {
            # Fail closed before anything is staged. A short one-line subject
            # still passes validate; a diff dump or a truncated novel does not.
            my $cm_reason = '';
            if (length($message) > 2000) {
                $cm_reason = 'longer than 2000 characters';
            }
            else {
                my $cmv = Comserv::Util::CommitMessage::validate($message);
                $cm_reason = $cmv->{reason} unless $cmv->{ok};
            }
            if (length $cm_reason) {
                $msg = "Commit message rejected: $cm_reason. Your text was kept in the box so you can edit it.";
                $c->flash->{commit_message_keep} = $message;
                goto COMMIT_DONE;
            }
            # Convenience: if files were ticked, stage them first so a single
            # "select + message + Commit" click works. Selected paths are already
            # validated against git status above. With nothing ticked, commit
            # whatever is already staged.
            if ($validated && @{ $validated->{valid} }) {
                # Only stage paths that still have an UNSTAGED working-tree change.
                # A path already in the index (e.g. a staged deletion shown as 'D  '
                # in porcelain) must NOT be passed to `git add` — `git add` on a
                # staged-deleted file errors with "pathspec did not match any files",
                # which aborts the whole commit. Such paths are already staged and will
                # be committed as-is.
                my %stage_needed;
                {
                    my ($porc) = $self->_git_list($c, 'status', '--porcelain');
                    for my $line (split /\n/, $porc // '') {
                        next unless $line =~ /^(..)\s(.+)$/;
                        my ($xy, $file) = ($1, $2);
                        $file = (split / -> /, $file)[-1] if $file =~ / -> /;
                        # untracked, or any unstaged change in column 2
                        $stage_needed{$file} = 1 if ($xy eq '??' || substr($xy, 1, 1) ne ' ');
                    }
                }
                my @to_add = grep { $stage_needed{$_} } @{ $validated->{valid} };
                # Never re-add a trial snapshot. A ticked one is untracked
                # (file stays on disk) so the commit records the deletion.
                my @runtime = grep { $self->git_service->data_entry_runtime_path($_) } @{ $validated->{valid} };
                my @runtime_tracked = grep { !$validated->{untracked}{$_} } @runtime;
                if (@runtime_tracked) {
                    my ($rout, $rcode) = $self->_git_list($c, 'rm', '--cached', '--', @runtime_tracked);
                    if ($rcode != 0) {
                        $msg = "Untrack-before-commit failed: $rout";
                        goto COMMIT_DONE;
                    }
                }
                @to_add = grep { !$self->git_service->data_entry_runtime_path($_) } @to_add;
                if (@to_add) {
                    my ($aout, $acode) = $self->_git_list($c, 'add', '-f', '--', @to_add);
                    if ($acode != 0) {
                        $msg = "Stage-before-commit failed: $aout";
                        goto COMMIT_DONE;
                    }
                }
            }

            # Refuse early with a clear message when there is nothing staged,
            # instead of surfacing raw "nothing to commit" git output.
            my ($staged_out) = $self->_git_list($c, 'diff', '--cached', '--name-only');
            if (!length $staged_out) {
                $msg = 'Nothing staged to commit. Tick the file(s) you want, then Commit '
                     . '(or use Stage first).';
                goto COMMIT_DONE;
            }

            # 2026-11-19 one-branch rule (Shanta): a branch must not commit its own
            # copy of a file that already sits on main with the same content. Those
            # copies came from files written into several worktrees (PhotoRead.pm,
            # Api.pm) and turn every later "Merge main" into an add/add conflict.
            # Skipped while concluding a merge, where main's content is expected.
            #
            # 2026-12-09: REPAIR instead of refusing. Refusing the whole commit for
            # files nobody chose to change locked every dashboard commit behind a
            # manual cleanup ("Commit refused (one branch per change)" on
            # BranchServerControl.pm three days running). The staged bytes are
            # PROVEN identical to main's blob, so dropping them from this commit
            # cannot lose unique work:
            #   - branch already tracks the path -> restore its own HEAD version
            #     (index, plus the worktree copy only when that copy is main's too;
            #     an extra working-tree edit is left alone). Main's version arrives
            #     with the next 'Merge main -> this branch'.
            #   - branch does not track the path -> untrack it and KEEP the disk copy,
            #     so a running dev server keeps loading the file.
            # A failed repair still refuses, with the old wording.
            my $copy_note = '';
            {
                my ($cur_b) = $self->_git_list($c, 'rev-parse', '--abbrev-ref', 'HEAD');
                $cur_b //= ''; $cur_b =~ s/\s+\z//;
                my (undef, $merging) = $self->_git_list($c, 'rev-parse', '--verify', '--quiet', 'MERGE_HEAD');
                if (length $cur_b && $cur_b ne 'main' && $cur_b ne 'HEAD' && $merging != 0) {
                    my ($names) = $self->_git_list($c, 'diff', '--cached', '--name-only');
                    my (@copies, %tracks_own);
                    for my $p (grep { length } split /\n/, ($names // '')) {
                        my ($idx, $ic) = $self->_git_list($c, 'rev-parse', '--verify', '--quiet', ":$p");
                        next if $ic;                     # staged deletion
                        my ($mn, $mc) = $self->_git_list($c, 'rev-parse', '--verify', '--quiet', "main:$p");
                        next if $mc;                     # not on main: genuinely this branch's work
                        my ($hd, $hc) = $self->_git_list($c, 'rev-parse', '--verify', '--quiet', "HEAD:$p");
                        s/\s+\z// for grep { defined } ($idx, $mn, $hd);
                        next unless $idx eq $mn && ($hc || $hd ne $mn);
                        push @copies, $p;
                        # rev-parse exit 0 ($hc == 0) means HEAD carries the path,
                        # i.e. this branch has its own version to fall back to.
                        $tracks_own{$p} = $hc ? 0 : 1;
                    }
                    if (@copies) {
                        my (@restored, @untracked, @kept_disk, @failed);
                        for my $p (@copies) {
                            if ($tracks_own{$p}) {
                                # Only touch the worktree when it holds main's bytes too.
                                my (undef, $wtdiff) = $self->_git_list($c, 'diff', '--quiet', '--', $p);
                                my @argv = $wtdiff == 0
                                    ? ('restore', '--source=HEAD', '--staged', '--worktree', '--', $p)
                                    : ('restore', '--source=HEAD', '--staged', '--', $p);
                                my ($out, $code) = $self->_git_list($c, @argv);
                                if ($code == 0) {
                                    push @restored, $p;
                                    push @kept_disk, $p if $wtdiff != 0;
                                }
                                else {
                                    push @failed, $p;
                                    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'dashboard_action',
                                        "copy-of-main repair failed (restore) on $cur_b: $p: $out");
                                }
                            }
                            else {
                                my ($out, $code) = $self->_git_list($c, 'rm', '--cached', '--', $p);
                                if ($code == 0) { push @untracked, $p }
                                else {
                                    push @failed, $p;
                                    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'dashboard_action',
                                        "copy-of-main repair failed (untrack) on $cur_b: $p: $out");
                                }
                            }
                        }
                        if (@failed) {
                            $msg = "Commit refused (one branch per change): "
                                 . join(', ', @failed)
                                 . " carry main's version and could not be dropped from this commit. "
                                 . "Clear them on the Working Tree card, then use 'Merge main \x{2192} this branch' to get them.";
                            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'dashboard_action',
                                "commit refused on $cur_b: unrepairable copies of main: " . join(',', @failed));
                            goto COMMIT_DONE;
                        }
                        my @parts;
                        push @parts, scalar(@restored) . " file(s) restored to this branch's own version: "
                            . join(', ', @restored) if @restored;
                        push @parts, scalar(@untracked) . " file(s) untracked here (left on disk): "
                            . join(', ', @untracked) if @untracked;
                        push @parts, 'working-tree edits left in place for: ' . join(', ', @kept_disk) if @kept_disk;
                        $copy_note = 'One-branch rule: ' . join('; ', @parts)
                            . ". Their content is main's, so use 'Merge main \x{2192} this branch' to receive it.";
                        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'dashboard_action',
                            "dropped copies of main from commit on $cur_b: restored=" . join(',', @restored)
                            . " untracked=" . join(',', @untracked)
                            . (@kept_disk ? " kept_worktree=" . join(',', @kept_disk) : ''));
                    }
                }
            }

            # Secret guard (same script as the global pre-commit hook). Never --no-verify.
            my $guard = $self->git_service->secret_guard($c);
            unless ($guard->{ok}) {
                my $where = join(', ', map {
                    $_->{file} . ($_->{line} ? ":$_->{line}" : '')
                } @{ $guard->{hits} || [] });
                $msg = "Commit refused by secret guard. "
                     . ($where ? "Location: $where. " : '')
                     . "Only the primary DB key belongs in the env; other keys belong in the database. "
                     . "Use the fix route below. Do not use --no-verify.";
                if ($guard->{hits} && @{ $guard->{hits} }) {
                    $c->flash->{guard_hits_json} = encode_json($guard->{hits});
                } else {
                    $msg .= "\n" . ($guard->{output} // q{});
                }
                goto COMMIT_DONE;
            }

            # 2026-10-15: reviewer gate before the commit goes through.
            my $t_review = Time::HiRes::time();
            my $g = $self->_dashboard_commit_gate($c, $message);
            $cyc->{review_secs} = Time::HiRes::time() - $t_review;
            unless ($g->{proceed}) {
                $msg = $g->{msg};
                $c->flash->{commit_message_keep} = $message;
                # Blocked by the reviewer: this is the attempt that should have
                # been billed and was not (todo 3018).
                $self->_commit_cycle_record($c, $cyc, { blocked => 1, reason => $g->{msg} });
                goto COMMIT_DONE;
            }

            my $t_commit = Time::HiRes::time();
            my ($out, $code) = $self->_git_list($c, 'commit', '-m', $message);
            $cyc->{commit_secs} = Time::HiRes::time() - $t_commit;
            $ok = ($code == 0);
            $msg = $ok ? "Committed staged changes." : "Commit failed: $out";
            $msg .= ' ' . $copy_note if length $copy_note;
            $msg .= ' ' . $g->{note} if $ok && $g->{note};
            # Record BEFORE the gate is cleared: the event carries the findings.
            $self->_commit_cycle_record($c, $cyc, { ok => $ok, out => $out, note => $g->{note} });
            $self->_save_user_gate($c, undef) if $ok;
        }
        COMMIT_DONE:
    }
    elsif ($op eq 'push') {
        my $branch = $self->get_current_branch($c);
        my $tracking = $self->get_tracking_info($c);
        my $tinfo = $self->git_service->resolve_target($c, $c->stash->{git_target} // '');
        $tinfo = {} unless ref($tinfo) eq 'HASH';
        # Main/master and registered external repositories publish to their own
        # origin. Other worktree branches require explicit set-upstream approval.
        my $publish = ($branch eq 'main' || $branch eq 'master' || $tinfo->{publish});
        if (!$tracking->{upstream} && !$publish && !$c->req->param('set_upstream')) {
            $msg = "Branch '$branch' has no upstream. Re-submit with 'set upstream' checked to push.";
        }
        else {
            my @cmd = ('push');
            # Restore branch.<name>.merge when it is missing so the next load
            # uses @{u} instead of the origin/<branch> inference.
            push @cmd, '--set-upstream' if !$tracking->{upstream_configured};
            push @cmd, 'origin', $branch;
            my ($out, $code) = $self->_git_list($c, @cmd);
            $ok = ($code == 0);
            $msg = $ok ? "Pushed '$branch' to origin." : "Push failed: $out";
        }
    }
    elsif ($op eq 'switch') {
        # Switch to a branch that exists in the local branch list. Name validated
        # against that list — never interpolated or free-form.
        my $target = $c->req->param('branch') // '';
        # 'git' is a reserved word (collides with the git command) and is excluded
        # from get_local_branches, but reject it explicitly so the message is clear.
        if ($target eq 'git') {
            $msg = "The branch name 'git' is reserved and cannot be switched to.";
        }
        else {
        my %known  = map { $_ => 1 } @{ $self->get_local_branches($c) };
        if (!$known{$target}) {
            $msg = "Unknown local branch: '$target'.";
        }
        elsif ($target eq $self->get_current_branch($c)) {
            $ok = 1;
            $msg = "Already on '$target'.";
        }
        else {
            my $r = $self->git_service->switch_branch($c, $target);
            $ok  = $r->{success};
            $msg = $r->{success} ? ($r->{success_msg} || "Switched to '$target'.")
                                 : ($r->{error_msg}   || "Switch to '$target' failed.");
        }
        }
    }
    elsif ($op eq 'delbranch') {
        # Delete a local branch from the branch card. Name validated against the
        # local list; the service refuses protected/current branches.
        my $target = $c->req->param('branch') // '';
        my %known  = map { $_ => 1 } @{ $self->get_local_branches($c) };
        if (!$known{$target}) {
            $msg = "Unknown local branch: '$target'.";
        }
        else {
            my $r = $self->git_service->delete_branch($c, $target);
            $ok  = $r->{success};
            $msg = $r->{success} ? ($r->{success_msg} || "Deleted '$target'.")
                                 : ($r->{error_msg}   || "Delete of '$target' failed.");
        }
    }
    elsif ($op eq 'delete') {
        my @tracked   = grep { !$validated->{untracked}{$_} } @{ $validated->{valid} };
        my @untracked = grep {  $validated->{untracked}{$_} } @{ $validated->{valid} };
        my @done;

        # Tracked files: git rm (recoverable via history).
        if (@tracked) {
            my ($out, $code) = $self->_git_list($c, 'rm', '--', @tracked);
            if ($code == 0) { push @done, @tracked; } else { $msg .= "git rm failed: $out "; }
        }

        # Untracked files: irreversible unlink -> requires the SECOND confirmation.
        if (@untracked) {
            if (!$c->req->param('confirm_permanent')) {
                $msg .= "Permanent delete of untracked file(s) needs the extra confirmation: "
                      . join(', ', @untracked) . ". ";
            }
            else {
                my $repo = $self->repo_path($c);
                for my $p (@untracked) {
                    if (unlink "$repo/$p") { push @done, $p; }
                    else { $msg .= "Failed to delete $p: $! "; }
                }
            }
        }

        $ok = (@done > 0);
        $msg = "Deleted: " . join(', ', @done) . ". $msg" if @done;
        $msg ||= 'Nothing deleted.';
    }
    elsif ($op eq 'gitignore') {
        # Untracked files: add to .gitignore. Tracked files: also untrack them with
        # 'git rm --cached' (file stays on disk) - .gitignore alone never stops git
        # tracking a file it already tracks. .gitignore is staged afterwards.
        my @tracked = grep { !$validated->{untracked}{$_} } @{ $validated->{valid} };
        my @all     = @{ $validated->{valid} };
        my (@untracked_done, @errors);
        if (@tracked) {
            my ($out, $code) = $self->_git_list($c, 'rm', '--cached', '-q', '--', @tracked);
            if ($code == 0) { @untracked_done = @tracked; }
            else            { push @errors, "git rm --cached failed: $out"; }
        }
        # Only ignore what is now untracked (skip tracked files whose rm failed).
        my %rm_ok = map { $_ => 1 } @untracked_done;
        my @ignore = grep { $validated->{untracked}{$_} || $rm_ok{$_} } @all;
        my $gi_ok = $self->_append_gitignore($c, \@ignore);
        push @errors, 'Failed to update .gitignore.' unless $gi_ok;
        if ($gi_ok && @ignore) {
            my ($out, $code) = $self->_git_list($c, 'add', '--', '.gitignore');
            push @errors, "Could not stage .gitignore: $out" if $code != 0;
        }
        $ok  = (@ignore && !@errors) ? 1 : 0;
        $msg = '';
        $msg .= "Added to .gitignore: " . join(', ', @ignore) . ". " if @ignore && $gi_ok;
        $msg .= "Stopped tracking (git rm --cached, files kept on disk): "
              . join(', ', @untracked_done) . ". " if @untracked_done;
        $msg .= ".gitignore and the removals are staged - commit to finish. " if $ok && @untracked_done;
        $msg .= ".gitignore is staged - commit to finish. " if $ok && !@untracked_done;
        $msg .= join(' ', @errors) if @errors;
    }
    elsif ($op eq 'stash') {
        my $message = $c->req->param('message') || '';
        $message =~ s/^\s+|\s+$//g;
        my @cmd = ('stash', 'push');
        push @cmd, '-m', substr($message, 0, 500) if length $message;
        push @cmd, '--', @{ $validated->{valid} };
        my ($out, $code) = $self->_git_list($c, @cmd);
        $ok = ($code == 0);
        $msg = $ok ? "Stashed " . scalar(@{ $validated->{valid} }) . " file(s)." : "Stash failed: $out";
    }
    else {
        $msg = "Unknown git operation: $op";
    }

    $self->logging->log_with_details($c, ($ok ? 'info' : 'warn'), __FILE__, __LINE__,
        'dashboard_action', "op=$op result=" . ($ok ? 'ok' : 'fail') . " : $msg");

    if ($ok) { $c->flash->{success_msg} = $msg; }
    else     { $c->flash->{error_msg}   = $msg; }

    $c->response->redirect($self->_git_back($c));
}

=head2 suggest_commit_message

AJAX endpoint: read the current diff and ask the local AI to draft a commit message.

POST /admin/git/suggest_message
  - optional repeated 'paths' params: diff only those files (validated against git status);
    with none, uses the staged diff, falling back to the full working-tree diff.

Reuses the existing AI2 provider stack (Router picks provider+model, Ollama client runs it)
so no new AI plumbing is introduced. One-shot call — does NOT create a conversation. Returns
JSON: { success, message, model, notice, junk_files } or { success => 0, error }.

=cut

# 2026-10-15: AI Editor commit form (root/ai2/editor/right_dock_commit.tt).
# step=review: review the staged diff with the in-app reviewer, return findings.
# step=confirm: commit the reviewed diff; a blocked diff needs override_reason
# ("commit anyway"). Fail closed (2026-11-18, todo #2761): not reviewed (cut-off,
# error, all reviewer models failed, cap hit with no free model, disabled) ->
# blocked with Retry review, no confirm and no override. Only an empty diff
# (or a data-entry-only diff) passes unreviewed.
sub editor_commit :Path('/admin/git/editor_commit') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');
    return unless $self->admin_auth->require_admin_access($c, 'git_commit');
    unless ($c->req->method eq 'POST') {
        $c->response->body(encode_json({ success => 0, error => 'POST required' }));
        return;
    }
    my $step = $c->req->param('step') // 'review';
    my $out;
    if ($step eq 'review') {
        my $r = $self->_review_for_commit($c, $c->req->param('commit_message'), []);
        my $gate = $c->stash->{commit_review} || {};
        my $view = $self->_reviewer_for($c)->gate_view($gate->{review} || {});
        $out = { success => ($r->{error_msg} && !$view->{blocking}) ? 0 : 1, step => 'review',
                 message => $r->{success_msg} // $r->{error_msg} // '',
                 error => ($view->{blocking} ? undef : $r->{error_msg}),
                 paths => $gate->{paths} || [], %$view };
    } elsif ($step eq 'confirm') {
        my $r = $self->_confirm_reviewed_commit($c);
        $out = { success => $r->{error_msg} ? 0 : 1, step => 'confirm',
                 message => $r->{success_msg} // '', error => $r->{error_msg}, output => $r->{output} // '' };
    } else {
        $out = { success => 0, error => "unknown step $step" };
    }
    $c->response->body(encode_json($out));
}

# Read-only inputs for suggest_commit_message. Same scope order as before:
# selected valid paths, else staged, else the HEAD working tree. Untracked
# selected paths have no diff; they are named with status A?.
sub _suggest_commit_bundle {
    my ($self, $c, $paths) = @_;
    my $v;
    if ($paths && @$paths) {
        $v = $self->_validate_paths($c, $paths);
    }

    my $scope = '';
    my @base;
    my @path_tail;
    my $selected = 0;

    if ($v && @{ $v->{valid} }) {
        my ($ns) = $self->_git_list($c, 'diff', 'HEAD', '--name-status', '--', @{ $v->{valid} });
        my $untracked = grep { $v->{untracked}{$_} } @{ $v->{valid} };
        if (length($ns // '') || $untracked) {
            $scope = 'selected files: ' . join(', ', @{ $v->{valid} });
            @base = ('HEAD');
            @path_tail = ('--', @{ $v->{valid} });
            $selected = 1;
        }
    }
    if (!length $scope) {
        my ($ns) = $self->_git_list($c, 'diff', '--cached', '--name-status');
        if (length($ns // '')) {
            $scope = 'staged changes';
            @base = ('--cached');
        }
    }
    if (!length $scope) {
        my ($ns) = $self->_git_list($c, 'diff', 'HEAD', '--name-status');
        if (length($ns // '')) {
            $scope = 'working-tree changes';
            @base = ('HEAD');
        }
    }
    unless (length $scope) {
        return { error => 'No changes to describe (nothing staged or modified).' };
    }

    my ($name_status) = $self->_git_list($c, 'diff', @base, '--name-status', @path_tail);
    my ($stat)        = $self->_git_list($c, 'diff', @base, '--stat', @path_tail);
    $name_status //= '';
    $stat //= '';

    my @files = _suggest_files_from_status($name_status);
    if ($selected && $v) {
        for my $p (@{ $v->{valid} }) {
            next unless $v->{untracked}{$p};
            next if grep { $_->{path} eq $p } @files;
            push @files, { path => $p, status => 'A?' };
            $name_status .= "\n" if length($name_status) && $name_status !~ /\n\z/;
            $name_status .= "A?\t$p\n";
        }
    }

    my $calls = 0;
    for my $f (@files) {
        if (($f->{status} // '') =~ /^A\?/) {
            $f->{diff} = undef;
            next;
        }
        if ($calls >= 60) {
            $f->{diff} = undef;
            next;
        }
        my ($d) = $self->_git_list($c, 'diff', @base, '--', $f->{path});
        $f->{diff} = $d;
        $calls++;
    }

    my @changelog = $self->_suggest_changelog($c, \@files);
    my $todo = $self->_suggest_todo($c, \@changelog, \@files);
    return {
        scope       => $scope,
        name_status => $name_status,
        stat        => $stat,
        files       => \@files,
        changelog   => \@changelog,
        todo        => $todo,
    };
}

sub _suggest_files_from_status {
    my ($text) = @_;
    my (@files, %seen);
    for my $line (split /\n/, $text // '') {
        next unless $line =~ /\S/;
        my @f = split /\t/, $line;
        next if @f < 2;
        my $path = $f[-1];
        next if $seen{$path}++;
        push @files, { path => $path, status => $f[0] };
    }
    return @files;
}

sub _suggest_changelog {
    my ($self, $c, $files) = @_;
    my @out;
    my ($top) = $self->_git_list($c, 'rev-parse', '--show-toplevel');
    $top =~ s/\s+\z// if defined $top;
    return @out unless defined $top && length $top && -d $top;
    for my $f (@$files) {
        my $path = $f->{path} // '';
        next unless $path =~ m{(?:^|/)root/Documentation/changelog/entries/[^/]+\.inc$};
        next if $path =~ m{(?:^|/)\.\.(?:/|$)};
        my $full = "$top/$path";
        next unless -f $full && -r $full;
        my $size = -s _;
        next if defined $size && $size > 200_000;
        open my $fh, '<:raw', $full or do {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                '_suggest_changelog', "could not read $full: $!");
            next;
        };
        my $text = '';
        read($fh, $text, 8000);
        close $fh;
        push @out, { path => $path, text => $text };
    }
    return @out;
}

sub _suggest_todo {
    my ($self, $c, $changelog, $files) = @_;
    my $todo_id = $c->req->param('todo_id');
    if (defined $todo_id && $todo_id =~ /^(\d+)$/) {
        $todo_id = $1;
    }
    else {
        $todo_id = undef;
        my $blob = join "\n", map { $_->{text} // '' } @{ $changelog || [] };
        $todo_id = Comserv::Util::CommitMessage::todo_id_from_text($blob);
        if (!$todo_id && $files) {
            $blob = join "\n", map {
                ref $_ eq 'HASH' ? (($_->{path} // '') . "\n" . ($_->{diff} // '')) : ''
            } @$files;
            $todo_id = Comserv::Util::CommitMessage::todo_id_from_text($blob);
        }
        if (!$todo_id) {
            my $branch = eval { $self->get_current_branch($c) };
            if ($@) {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                    '_suggest_todo', "branch lookup failed: $@");
                $branch = '';
            }
            $todo_id = Comserv::Util::CommitMessage::todo_id_from_text($branch // '');
        }
    }
    return undef unless $todo_id;
    my $title = '';
    my $desc  = '';
    eval {
        my $row = $c->model('DBEncy')->resultset('Todo')->find($todo_id);
        if ($row) {
            $title = $row->subject if $row->can('subject');
            for my $meth (qw(description details body)) {
                next unless $row->can($meth);
                my $v = $row->$meth;
                if (defined $v && $v =~ /\S/) {
                    $desc = "$v";
                    last;
                }
            }
        }
        1;
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
            '_suggest_todo', "todo lookup failed: $@");
        $title = '' unless defined $title;
        $desc  = '' unless defined $desc;
    }
    $title = '' unless defined $title;
    $desc  = '' unless defined $desc;
    return { id => $todo_id, title => $title, description => $desc };
}

# Provider/auth/quota failures stay success=>0, same wording as before.
# A missing response is not a provider error; the caller retries then templates.
sub _suggest_provider_error {
    my ($self, $resp) = @_;
    return undef unless ref $resp eq 'HASH';
    return undef if $resp->{success} && length($resp->{response} // '');
    my $err = $resp->{error} ? $resp->{error} : '';
    my $auth = $resp->{auth_failed} ? 1 : 0;
    return undef unless length($err) || $auth;
    $err = 'AI returned no message' unless length $err;
    $err =~ s/\s+/ /g;
    if ($err =~ /spending.?limit|personal-team-blocked|out of credits|add credits|upgrade at/i
        && $err !~ /unauthenticated|bad-credentials|token could not be validated/i) {
        $err = 'SuperGrok/xAI quota or spending limit reached — add credits or wait for the reset; another model was tried automatically';
    }
    elsif ($err =~ /unauthenticated|bad-credentials|token could not be validated/i || $auth) {
        $err = 'SuperGrok/xAI login expired or invalid — re-auth Hermes (xai-oauth), then run script/sync_supergrok_token.pl';
    }
    elsif (length($err) > 200) {
        $err = substr($err, 0, 200) . '…';
    }
    return $err;
}

sub suggest_commit_message :Path('/admin/git/suggest_message') :Args(0) {
    my ($self, $c) = @_;

    $c->response->content_type('application/json');
    # Cycle clock (todo 3018): drafting the message is one leg of the commit cost.
    require Time::HiRes;
    my $t_draft = Time::HiRes::time();
    return unless $self->admin_auth->require_admin_access($c, 'git_suggest_message');

    unless ($c->req->method eq 'POST') {
        $c->response->body(encode_json({ success => 0, error => 'POST required' }));
        return;
    }
    # The file form posts the selected repo as target. Bind it, then refuse a
    # key that is not in TARGET_HOSTS or external_repos. _bind_target only
    # stashes the param; without the resolve check an unknown target makes
    # _git_list return empty and Suggest reports "nothing to draft" after
    # quietly staying on the Comserv checkout.
    if (my $terr = $self->_suggest_target_error($c)) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'suggest_commit_message',
            "target error: $terr");
        $c->response->body(encode_json({ success => 0, error => $terr }));
        return;
    }

    # Per-file context for the same scope as before (selected, else staged, else HEAD).
    my @paths = $c->req->param('paths');
    my $bundle = $self->_suggest_commit_bundle($c, \@paths);
    if ($bundle->{error}) {
        $c->response->body(encode_json({ success => 0, error => $bundle->{error} }));
        return;
    }

    my $todo_id = (ref $bundle->{todo} eq 'HASH') ? $bundle->{todo}{id} : undef;
    my $context = Comserv::Util::CommitMessage::build_context(
        name_status => $bundle->{name_status},
        stat        => $bundle->{stat},
        files       => $bundle->{files},
        todo        => $bundle->{todo},
        changelog   => $bundle->{changelog},
        scope       => $bundle->{scope},
    );
    my $prompt = Comserv::Util::CommitMessage::build_prompt(
        context => $context,
        todo_id => $todo_id,
        strict  => 0,
    );

    # An explicit model from the Git dashboard wins. For commit message suggestion
    # we default to nemotron-3.5-lightning:free (north-mini-code:free was retired by OpenRouter Nov 2026) rather than
    # letting routing pick Grok/SuperGrok. The dropdown offers the full catalog;
    # value is "provider|model".
    my $requested_model = $c->req->param('model') || 'openrouter|nvidia/nemotron-3.5-lightning:free';
    $requested_model = '' if $requested_model =~ /[\x00\r\n]/;

    # SINGLE dispatch brain — identical code path to the chat widget and the
    # Focus-Tune agent (Model::AI2::Router::dispatch_chat). No bespoke Ollama
    # branch here: local vs external is decided once, in the Router, so the Git
    # dashboard can never diverge from the rest of the app.
    my $router = try { $c->model('AI2::Router') } catch { undef };
    unless ($router && $router->can('dispatch_chat')) {
        $c->response->body(encode_json({ success => 0, error => 'AI router unavailable' }));
        return;
    }

    my $dispatch = sub {
        my ($model, $user_prompt) = @_;
        my $messages = [
            { role => 'system', content => 'You are a precise git commit message generator.' },
            { role => 'user',   content => $user_prompt },
        ];
        return try {
            $router->dispatch_chat($c,
                $model,
                $messages,
                can_select => 1,
                log_usage  => 'git_commit_message',
                # coding chain (local coder after the free pin) and no 5s Ollama
                # classifier. An empty model lets the Router pick that chain.
                purpose         => 'coding',
                no_llm_classify => 1,
                # A commit message is short: let a thinking model (Nemotron) use
                # at most ~2K tokens thinking so it cannot spend the whole reply
                # cap and return nothing (finish_reason=length, 2026-12-01).
                reasoning_max_tokens => 2048,
            );
        } catch {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
                'suggest_commit_message', "AI dispatch threw: $_");
            undef;
        };
    };

    my $resp = $dispatch->($requested_model, $prompt);
    if (my $hard = $self->_suggest_provider_error($resp)) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'suggest_commit_message', "AI draft failed: $hard");
        $c->response->body(encode_json({ success => 0, error => $hard }));
        return;
    }

    my $notice = '';
    my $message;
    my $used_model;
    my $reason = '';
    if ($resp && $resp->{success} && length($resp->{response} // '')) {
        my $acc = Comserv::Util::CommitMessage::accept_draft($resp->{response});
        if ($acc->{ok} && Comserv::Util::CommitMessage::echoes_example($acc->{message}, $context)) {
            $reason = 'draft repeated the prompt example instead of describing this diff';
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                'suggest_commit_message', "AI draft rejected: $reason");
            $message = undef;
        }
        elsif ($acc->{ok}) {
            $message = $acc->{message};
            $used_model = $resp->{model} // $requested_model // 'unknown';
            if ($acc->{repaired}) {
                $notice = 'AI draft was repaired to meet the commit-message rules.';
            }
        }
        else {
            $reason = $acc->{reason} || 'invalid commit message';
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                'suggest_commit_message', "AI draft rejected: $reason");
            $message = undef;
        }
    }
    else {
        $reason = 'AI returned no message';
        $message = undef;
    }

    # Never return unvalidated model output. Repair first, then one stricter
    # retry, then an informative template.
    if (!defined $message) {
        my $strict = Comserv::Util::CommitMessage::build_prompt(
            context       => $context,
            todo_id       => $todo_id,
            strict        => 1,
            reject_reason => $reason,
        );
        my $resp2 = $dispatch->('', $strict);
        if ($resp2 && $resp2->{success} && length($resp2->{response} // '')) {
            my $acc2 = Comserv::Util::CommitMessage::accept_draft($resp2->{response});
            if ($acc2->{ok} && Comserv::Util::CommitMessage::echoes_example($acc2->{message}, $context)) {
                $reason = 'second draft repeated the prompt example instead of describing this diff';
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                    'suggest_commit_message', "AI retry rejected: $reason");
                $message = undef;
            }
            elsif ($acc2->{ok}) {
                $message = $acc2->{message};
                $used_model = $resp2->{model} // 'unknown';
                $notice = "First AI draft was rejected ($reason); second attempt used.";
                $notice .= ' The retry was repaired to meet the commit-message rules.' if $acc2->{repaired};
            }
            else {
                $reason = $acc2->{reason} || $reason || 'invalid commit message';
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                    'suggest_commit_message', "AI retry rejected: $reason");
                $message = undef;
            }
        }
        if (!defined $message) {
            $message = Comserv::Util::CommitMessage::template_message(
                name_status => $bundle->{name_status},
                stat        => $bundle->{stat},
                files       => $bundle->{files},
                todo        => $bundle->{todo},
                changelog   => $bundle->{changelog},
                scope       => $bundle->{scope},
            );
            $used_model = 'template';
            $reason = $reason || 'invalid commit message';
            $notice = "AI draft was rejected ($reason); a template message was used. Edit before committing.";
        }
    }

    # Stamp the draft leg of the commit cycle (todo 3018). The cycle id survives
    # a blocked review so the fix round and the second draft bill to the same
    # cycle; it is cleared only when a commit succeeds (_commit_cycle_record).
    {
        require Comserv::Util::CommitGate;
        my $draft_secs = int(Time::HiRes::time() - $t_draft + 0.5);
        my $prev = $self->_user_timing($c) || {};
        $self->_save_user_timing($c, {
            %$prev,   # keep cycle_id, attempt and the running cycle totals
            cycle_id => ($prev->{cycle_id} || Comserv::Util::CommitGate::new_cycle_id()),
            msg_secs => (($prev->{msg_secs} || 0) + $draft_secs),
            draft_at => time(),   # NOT 'at': that one is the last attempt's clock
            model    => $used_model,
        });

        # Asking for the commit message is the start of a commit cycle, so it
        # starts the ledger todo: the clock opened here is what the commit stops
        # with what was done, and what a blocked review writes into.
        # draft_at above is already overwritten with NOW, so the age check needs the
        # PREVIOUS stamp: otherwise every draft looks brand new and a clock left
        # running by an abandoned cycle can never be closed.
        $self->_cycle_open_log($c, $self->_gate_user($c),
            Comserv::Util::CommitGate::ledger_todo_id($self->_app_root($c)),
            $prev->{draft_at});
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'suggest_commit_message',
        "Suggested commit message (" . length($message) . " chars) via $used_model");

    # Warn about backup copies / runtime data in the change set (commit would be refused).
    my @chg;
    my ($cached_names) = $self->_git_list($c, 'diff', '--cached', '--name-only', '--diff-filter=ACMR');
    my ($wt_names)     = $self->_git_list($c, 'diff', 'HEAD', '--name-only', '--diff-filter=ACMR');
    push @chg, grep { length } split /\n/, ($cached_names // '') . "\n" . ($wt_names // '');
    push @chg, @paths;
    my $junk = eval { $self->git_service->junk_files($c, \@chg) } || [];

    $c->response->body(encode_json({
        success    => 1,
        message    => $message,
        model      => $used_model,
        notice     => $notice,
        junk_files => $junk,
    }));
}

=head2 _append_gitignore

Append paths to the repo-root .gitignore, one per line, skipping any already present.
Pure file operation — does not call git. Returns 1 on success.

=cut

sub _append_gitignore {
    my ($self, $c, $paths) = @_;
    return 1 unless $paths && @$paths;

    my $repo = $self->repo_path($c);
    return 0 unless defined $repo && length $repo;
    my $file = "$repo/.gitignore";

    my %existing;
    if (-f $file) {
        open my $rfh, '<', $file or do {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_append_gitignore',
                "Cannot read $file: $!");
            return 0;
        };
        while (my $l = <$rfh>) { chomp $l; $existing{$l} = 1; }
        close $rfh;
    }

    my @to_add = grep { !$existing{$_} } @$paths;
    return 1 unless @to_add;   # nothing new

    open my $wfh, '>>', $file or do {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_append_gitignore',
            "Cannot write $file: $!");
        return 0;
    };
    print $wfh "$_\n" for @to_add;
    close $wfh;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_append_gitignore',
        "Added to .gitignore: " . join(', ', @to_add));
    return 1;
}

=head2 index

Git dashboard — the SINGLE entry point for all git functionality.

Route lives HERE in Admin::Git, deliberately NOT in Admin.pm: every route added to this
controller instead of Admin.pm keeps Admin.pm shrinking (see the Git Subsystem Refactor Plan,
Appendix A — Admin.pm is 7,882 lines against a 4,000 hard limit).

Read-only. All write operations remain on their existing pages until Phase G moves them here
as panels.

=cut

sub index :Path('/admin/git') :Args(0) {
    my ($self, $c) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index',
        "Starting git dashboard");

    return unless $self->admin_auth->require_admin_access($c, 'git_dashboard');

    # Honor ?target= so a direct link or the selector opens on a given host.
    $self->_bind_target($c);
    my $target_key = $c->stash->{git_target} // '';
    my $tinfo = $self->git_service->resolve_target($c, $target_key);

    my $status = $self->get_git_status($c);

    # Junk warning: backup copies / app runtime data among the changed files.
    my @changed = map { @{ $status->{$_} || [] } } qw(staged_files modified_files untracked_files);
    my $junk = eval { $self->git_service->junk_files($c, \@changed) } || [];
    $c->stash(junk_files => $junk) if @$junk;

    if (my $raw = $c->flash->{guard_hits_json}) {
        my $hits = eval { decode_json($raw) };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'index',
                "guard_hits_json decode failed: $@");
        } elsif (ref $hits eq 'ARRAY') {
            $c->stash(guard_hits => $hits);
        }
    }

    $c->stash(
        # Resolved ONCE for the whole request. When the selector names a target that
        # is not registered, resolve_target returns { mode=>'unknown', repo=>undef,
        # error=>... } — surface that in the UI instead of quietly showing the local
        # Comserv checkout under a URL that claims another repo.
        repo_path       => $tinfo->{repo},
        git_external    => $tinfo->{external} ? 1 : 0,
        git_target_error => $tinfo->{error},
        current_branch  => $self->get_current_branch($c),
        # current_worktree = registry key from app_workflow (path-based worktree dir name under ~/.comserv/worktrees/).
        # Used to highlight the matching row in Develop Servers / Branch Servers list (b.name).
        # This can differ from current_branch (live git) if a feature branch was checked out inside a worktree slot.
        # The list itself is registry-driven; highlighting marks "this running server".
        current_worktree => $tinfo->{external}
            ? ($tinfo->{key} || $target_key)
            : ($c->stash->{app_workflow} || 'main'),
        local_branches  => $self->get_local_branches($c),
        branch_details  => $self->git_service->get_branch_details($c),
        recent_commits  => $self->get_recent_commits($c),
        git_status      => $status,
        stash_list      => $self->get_git_stash_list($c),
        # A merge commit refused by a hook leaves MERGE_HEAD behind. Render the
        # Abort button visible on load in that case, so the checkout can always
        # be unwedged from the page (2026-12-14).
        git_merge_in_progress => do {
            my $ms = eval { $self->git_service->merge_target_state($c, $tinfo->{repo}) } || {};
            $ms->{merge_in_progress} ? 1 : 0;
        },
        tracking        => $self->get_tracking_info($c),
        git_targets     => $self->git_service->list_targets($c),
        git_target      => $target_key,
        # Develop-server (zenflow worktree) registry — single source of truth via
        # Comserv::Util::Git->build_worktree_list (worktrees.json branches/ports,
        # plus external_repos merged from the shared registry).
        # The Git dashboard's "Develop Servers" card reuses the same data the planning
        # tab's "Branch Servers" panel shows, so the two can never drift.
        worktree_list   => $self->git_service->build_worktree_list,
        update_all_csrf => $self->_update_all_csrf_token($c),
        # Same idea for the merge card: a per-session token rendered onto the
        # merge buttons and verified by POST /admin/git/merge. The planning
        # page's attention panel reads the same session key (Planning.pm
        # _merge_csrf_token), so both entry points share one token.
        merge_csrf      => $self->_merge_csrf_token($c),
        # One-shot: the previous "Update all from main" result, rendered server-side
        # so the card works as a plain form POST (no JS required).
        update_all_result => delete $c->session->{git_update_all_result},
        # Visible marker so "did my browser get the new card?" is answerable by eye,
        # not by grepping a log that may be blind on this path.
        update_all_build => scalar(localtime) . ' pid ' . $$,
        template        => 'admin/git/index.tt',
    );

    # Body-only embed for AI2 editor Git tab iframe (?embed=1).
    # Use ai_popup_mode (not bare no_wrapper) so layout.tt still loads Header CSS + js_load.tt.
    if ($c->req->param('embed')) {
        $c->stash(
            git_embed     => 1,
            ai_popup_mode => 1,
        );
    }

    if ($c->session->{debug_mode}) {
        push @{$c->stash->{debug_msg}}, "Git dashboard - Template: admin/git/index.tt";
        push @{$c->stash->{debug_msg}}, "Repo: " . ($self->repo_path($c) || 'unresolved');
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index',
        "Completed git dashboard");
}

=head2 file_diff

GET /admin/git/file_diff?path=<repo-relative path>
Read-only: return the unified diff of a single working-tree file vs HEAD so the
dashboard can show exactly what an AI edit changed. For untracked (new) files we
diff against /dev/null so the full new content shows as additions. Admin-gated.
The path is validated to stay inside the resolved repo root (no traversal).

=cut

sub file_diff :Path('/admin/git/file_diff') :Args(0) {
    my ($self, $c) = @_;

    return unless $self->admin_auth->require_admin_access($c, 'git_dashboard');

    my $rel = $c->req->param('path') || '';
    $c->res->content_type('application/json');

    unless (length $rel) {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'path required' }));
        return;
    }

    # Normalise and confine to the repo root (block ../ traversal).
    $rel =~ s#\\#/#g;
    $rel =~ s#^\/+##;
    if ($rel =~ /\.\./) {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'Invalid path' }));
        return;
    }

    my $git     = $self->git_service;
    my $repo    = $git->repo_path($c);
    my $abs     = File::Spec->catfile($repo, $rel);
    my $repo_re = quotemeta($repo);
    # resolved path must live inside the repo root
    unless ($abs =~ /^$repo_re/) {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'Invalid path' }));
        return;
    }

    my $is_new = (!-e $abs) ? 1 : 0;
    my $r = $is_new
        ? $git->_run($c, 'diff', '--no-index', '/dev/null', $abs)
        : $git->_run($c, 'diff', 'HEAD', '--', $rel);

    # git diff exits 1 when there ARE differences (expected, not an error).
    if (!$r->{success} && !length($r->{output} // '')) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'file_diff',
            "diff failed for path=$rel is_new=$is_new : " . ($r->{error} || 'unknown') .
            " (git exit " . ($r->{exit_code} // -1) . ")");
        $c->res->status(500);
        $c->res->body(encode_json({ success => 0, error => $r->{error} || 'diff failed' }));
        return;
    }

    $c->res->body(encode_json({
        success => 1,
        path    => $rel,
        is_new  => $is_new ? 1 : 0,
        diff    => $r->{output} // '',
    }));
}

=head2 get_tracking_info

Ahead/behind counts against the upstream branch. Read-only; does not fetch.

Returns a hashref: upstream, ahead, behind. upstream is undef when the branch has no upstream.

=cut

sub get_tracking_info {
    my ($self, $c) = @_;
    return $self->git_service->get_tracking_info($c);
}

=head2 git_pull

Git pull functionality with enhanced CSC admin support

=cut

sub git_pull :Path('/admin/git_pull') :Args(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'git_pull', 
        "Starting git_pull action");
    
    # Debug: Add some basic info to stash to see if we get this far
    $c->stash->{debug_info} = "Git controller git_pull method called";
    
    # Check admin access
    return unless $self->admin_auth->require_admin_access($c, 'git_pull');
    
    # Debug: Check if user exists and log session info
    my $user_exists = $c->user_exists ? 'true' : 'false';
    my $username = $c->session->{username} || ($c->user ? $c->user->username : 'none');
    my $sitename = $c->session->{SiteName} || 'none';
    my $roles = $c->session->{roles} || [];
    my $roles_str = ref($roles) eq 'ARRAY' ? join(',', @$roles) : ($roles || 'none');
    
    # Enhanced debug - check all possible username sources
    my $session_username = $c->session->{username} || 'none';
    my $user_obj_username = ($c->user ? $c->user->username : 'none');
    my $session_user_id = $c->session->{user_id} || 'none';
    
    # Check why user_exists is false - it requires BOTH username AND user_id
    my $has_username = $c->session->{username} ? 'YES' : 'NO';
    my $has_user_id = $c->session->{user_id} ? 'YES' : 'NO';
    my $user_exists_reason = "username=$has_username, user_id=$has_user_id";
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'git_pull', 
        "DEBUG - user_exists: $user_exists ($user_exists_reason), session_username: $session_username, user_obj_username: $user_obj_username, session_user_id: $session_user_id, sitename: $sitename, roles: $roles_str");
    
    # Enhanced debug info for template
    $c->stash->{debug_session_info} = "UserExists: $user_exists ($user_exists_reason), SessionUser: $session_username, UserObj: $user_obj_username, UserID: $session_user_id, Site: $sitename, Roles: $roles_str";
    
    # Check if this is a POST request (user confirmed the git pull)
    if ($c->req->method eq 'POST' && $c->req->param('confirm')) {
        
        # Default to THIS checkout's branch, never bare 'main'. A worktree
        # server cannot `git checkout main` — already used by the primary
        # (exit 128 + ERROR audit todo).
        my $selected_branch = $c->req->param('branch');
        if (!defined $selected_branch || $selected_branch !~ /\S/) {
            $selected_branch = $self->get_current_branch($c);
            $selected_branch = 'main' if !$selected_branch || $selected_branch eq 'unknown';
        }
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'git_pull', 
            "Git pull confirmed for branch '$selected_branch', executing");
        
        # Execute the git pull operation with branch selection
        my ($success, $output, $warning) = $self->execute_git_pull($c, $selected_branch);
        
        # Store the results in stash for the template
        $c->stash(
            output => $output,
            selected_branch => $selected_branch,
            success_msg => $success ? "Git pull completed successfully for branch '$selected_branch'." : undef,
            error_msg => $success ? undef : "Git pull failed for branch '$selected_branch'. See output for details.",
            warning_msg => $warning
        );
    }
    
    # Get current branch and available branches for the interface
    my $current_branch = $self->get_current_branch($c);
    my $available_branches = $self->get_available_branches($c);
    
    # Log branch information for debugging
    my $branches_str = ref($available_branches) eq 'ARRAY' ? join(',', @$available_branches) : 'none';
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'git_pull', 
        "Branch info - current: $current_branch, available: $branches_str");
    
    # Add branch information to stash
    $c->stash(
        current_branch => $current_branch,
        available_branches => $available_branches
    );
    
    # Use the standard debug message system
    if ($c->session->{debug_mode}) {
        push @{$c->stash->{debug_msg}}, "Git controller git_pull view - Template: admin/git_pull.tt";
    }
    
    # Set the template
    $c->stash(template => 'admin/git_pull.tt');
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'git_pull', 
        "Completed git_pull action");
}

=head2 execute_git_pull

Execute the actual git pull operation

=cut

sub execute_git_pull {
    my ($self, $c, $branch) = @_;
    return $self->git_service->pull($c, $branch);
}

=head2 get_current_branch

Get the current Git branch

=cut

sub get_current_branch {
    my ($self, $c) = @_;
    return $self->git_service->get_current_branch($c);
}

=head2 get_available_branches

Get list of available Git branches

=cut

sub get_available_branches {
    my ($self, $c) = @_;
    return $self->git_service->get_available_branches($c);
}

=head2 safe_git_pull

Enhanced git pull with backup/restore functionality for production files

=cut

sub safe_git_pull :Path('/admin/safe_git_pull') :Args(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'safe_git_pull', 
        "Starting safe git pull with backup/restore");
    
    # Check admin access
    return unless $self->admin_auth->require_admin_access($c, 'safe_git_pull');
    
    # Check if this is a POST request (user confirmed the operation)
    if ($c->req->method eq 'POST' && $c->req->param('confirm')) {
        
        my $selected_branch = $c->req->param('branch');
        if (!defined $selected_branch || $selected_branch !~ /\S/) {
            $selected_branch = $self->get_current_branch($c);
            $selected_branch = 'main' if !$selected_branch || $selected_branch eq 'unknown';
        }
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'safe_git_pull', 
            "Safe git pull confirmed for branch '$selected_branch', executing");
        
        # Execute the safe git pull operation
        my $result = $self->execute_safe_git_pull($c, $selected_branch);
        
        # Store the results in stash for the template
        $c->stash(%$result);
    }
    
    # Get current branch and available branches for the interface
    my $current_branch = $self->get_current_branch($c);
    my $available_branches = $self->get_available_branches($c);
    
    # Get list of protected files
    my $protected_files = $self->get_protected_files($c);
    
    # Add information to stash
    $c->stash(
        current_branch => $current_branch,
        available_branches => $available_branches,
        protected_files => $protected_files
    );
    
    # Use the standard debug message system
    if ($c->session->{debug_mode}) {
        push @{$c->stash->{debug_msg}}, "Git controller safe_git_pull view - Template: admin/safe_git_pull.tt";
    }
    
    # Set the template
    $c->stash(template => 'admin/safe_git_pull.tt');
}

=head2 execute_safe_git_pull

Execute git pull with automatic backup and restore of protected files

=cut

sub execute_safe_git_pull {
    my ($self, $c, $branch) = @_;
    
    $branch ||= 'main';
    my $result = {
        success => 0,
        output => '',
        backup_info => {},
        restore_info => {},
        selected_branch => $branch
    };
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'execute_safe_git_pull', 
        "Starting safe git pull execution for branch '$branch'");
    
    try {
        # Step 1: Backup protected files
        $result->{output} .= "=== STEP 1: Backing up protected files ===\n";
        my $backup_result = $self->backup_protected_files($c);
        $result->{backup_info} = $backup_result;
        
        if (!$backup_result->{success}) {
            die "Backup failed: " . $backup_result->{message};
        }
        
        $result->{output} .= $backup_result->{output} . "\n";
        
        # Step 2: Execute git pull
        $result->{output} .= "=== STEP 2: Executing git pull ===\n";
        my ($pull_success, $pull_output, $pull_warning) = $self->execute_git_pull($c, $branch);
        $result->{output} .= $pull_output . "\n";
        
        if (!$pull_success) {
            die "Git pull failed";
        }
        
        # Step 3: Restore protected files
        $result->{output} .= "=== STEP 3: Restoring protected files ===\n";
        my $restore_result = $self->restore_protected_files($c, $backup_result->{backup_id});
        $result->{restore_info} = $restore_result;
        
        if (!$restore_result->{success}) {
            $result->{warning_msg} = "Git pull successful, but restore failed: " . $restore_result->{message} . 
                                   " Backup available at: " . $backup_result->{backup_path};
        }
        
        $result->{output} .= $restore_result->{output} . "\n";
        
        $result->{success} = 1;
        $result->{success_msg} = "Safe git pull completed successfully for branch '$branch'.";
        
        if ($pull_warning) {
            $result->{warning_msg} = $pull_warning;
        }
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'execute_safe_git_pull', 
            "Safe git pull completed successfully");
            
    } catch {
        my $error = $_;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'execute_safe_git_pull', 
            "Error during safe git pull: $error");
        $result->{output} .= "Error: $error\n";
        $result->{error_msg} = "Safe git pull failed: $error";
        
        # If we have backup info, include it in the error message
        if ($result->{backup_info}->{backup_path}) {
            $result->{error_msg} .= " Backup available at: " . $result->{backup_info}->{backup_path};
        }
    };
    
    return $result;
}

=head2 backup_protected_files

Create backup of protected files before git operations

=cut

sub backup_protected_files {
    my ($self, $c) = @_;
    
    # Use centralized BackupManager for protected files backup
    my $username = $c->session->{username} || 'system';
    my $result = $self->backup_manager->create_protected_files_backup($username);
    
    # Log the backup operation
    if ($result->{success}) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'backup_protected_files', 
            "Successfully created protected files backup: $result->{backup_id}");
    } else {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'backup_protected_files', 
            "Failed to create protected files backup: $result->{message}");
    }
    
    return $result;
}

=head2 restore_protected_files

Restore protected files from backup

=cut

sub restore_protected_files {
    my ($self, $c, $backup_id) = @_;
    
    my $result = {
        success => 0,
        message => '',
        output => '',
        files_restored => []
    };
    
    return $result unless $backup_id;
    
    try {
        my $app_dir = $self->repo_path($c);
        my $backup_dir = "$app_dir/Comserv/backups";
        my $backup_path = "$backup_dir/$backup_id.tar.gz";
        
        unless (-f $backup_path) {
            die "Backup file not found: $backup_path";
        }
        
        # Read the tar archive
        my $tar = Archive::Tar->new();
        $tar->read($backup_path);
        
        # Extract files to their original locations
        my @files = $tar->get_files();
        
        for my $file (@files) {
            my $file_path = $file->full_path();
            
            # Extract to original location
            $tar->extract_file($file->name(), $file_path);
            
            # Get relative path for reporting
            my $rel_path = $file_path;
            $rel_path =~ s/^\Q$app_dir\E\///;
            
            push @{$result->{files_restored}}, $rel_path;
            $result->{output} .= "Restored: $rel_path\n";
        }
        
        $result->{success} = 1;
        $result->{message} = "Files restored successfully";
        $result->{output} .= "Restoration completed. Files restored: " . scalar(@{$result->{files_restored}}) . "\n";
        
    } catch {
        my $error = $_;
        $result->{message} = "Restore failed: $error";
        $result->{output} .= "Restore error: $error\n";
    };
    
    return $result;
}

=head2 restore_individual_file

Restore a single file from a specific backup

=cut

sub restore_individual_file :Path('/admin/restore_file') :Args(0) {
    my ($self, $c) = @_;
    
    # Check admin access
    return unless $self->admin_auth->require_admin_access($c, 'restore_file');
    
    if ($c->req->method eq 'POST') {
        my $backup_id = $c->req->param('backup_id');
        my $file_path = $c->req->param('file_path');
        
        if ($backup_id && $file_path) {
            my $result = $self->execute_individual_restore($c, $backup_id, $file_path);
            $c->stash(%$result);
        } else {
            $c->stash(error_msg => "Missing backup ID or file path");
        }
    }
    
    # Get available backups
    my $backups = $self->get_available_backups($c);
    $c->stash(available_backups => $backups);
    
    if ($c->session->{debug_mode}) {
        push @{$c->stash->{debug_msg}}, "Git controller restore_file view - Template: admin/restore_file.tt";
    }
    
    $c->stash(template => 'admin/restore_file.tt');
}

=head2 execute_individual_restore

Execute restoration of a single file from backup

=cut

sub execute_individual_restore {
    my ($self, $c, $backup_id, $file_path) = @_;
    
    my $result = {
        success => 0,
        message => '',
        output => '',
        backup_id => $backup_id,
        file_path => $file_path
    };
    
    try {
        my $app_dir = $self->repo_path($c);
        my $backup_dir = "$app_dir/Comserv/backups";
        my $backup_path = "$backup_dir/$backup_id.tar.gz";
        
        unless (-f $backup_path) {
            die "Backup file not found: $backup_path";
        }
        
        # Read the tar archive
        my $tar = Archive::Tar->new();
        $tar->read($backup_path);
        
        # Find the specific file in the archive
        my $target_file = undef;
        my @files = $tar->get_files();
        
        for my $file (@files) {
            my $archive_path = $file->full_path();
            if ($archive_path =~ /\Q$file_path\E$/) {
                $target_file = $file;
                last;
            }
        }
        
        unless ($target_file) {
            die "File '$file_path' not found in backup '$backup_id'";
        }
        
        # Extract the specific file
        my $full_target_path = "$app_dir/$file_path";
        $tar->extract_file($target_file->name(), $full_target_path);
        
        $result->{success} = 1;
        $result->{message} = "File restored successfully";
        $result->{output} = "Restored '$file_path' from backup '$backup_id'\n";
        $result->{success_msg} = "File '$file_path' has been restored from backup '$backup_id'";
        
    } catch {
        my $error = $_;
        $result->{message} = "Restore failed: $error";
        $result->{output} = "Restore error: $error\n";
        $result->{error_msg} = "Failed to restore file: $error";
    };
    
    return $result;
}

=head2 get_protected_files

Get list of files that should be protected during git operations

=cut

sub get_protected_files {
    my ($self, $c) = @_;
    
    # Use centralized BackupManager for protected files list
    return $self->backup_manager->protected_files;
}

=head2 get_available_backups

Get list of available backups for restore operations

=cut

sub get_available_backups {
    my ($self, $c) = @_;
    
    my $backups = [];
    
    try {
        my $app_dir = $self->repo_path($c);
        my $backup_dir = "$app_dir/Comserv/backups";
        
        return $backups unless -d $backup_dir;
        
        opendir(my $dh, $backup_dir) or die "Cannot open backup directory: $!";
        my @files = readdir($dh);
        closedir($dh);
        
        for my $file (@files) {
            next unless $file =~ /\.tar\.gz\.meta$/;
            
            my $meta_path = "$backup_dir/$file";
            next unless -f $meta_path;
            
            try {
                open(my $fh, '<', $meta_path) or die "Cannot read metadata: $!";
                my $content = do { local $/; <$fh> };
                close($fh);
                
                my $meta = decode_json($content);
                
                # Add backup ID (filename without .tar.gz.meta)
                my $backup_id = $file;
                $backup_id =~ s/\.tar\.gz\.meta$//;
                $meta->{backup_id} = $backup_id;
                
                # Format creation date
                if ($meta->{created_at}) {
                    $meta->{created_date} = strftime("%Y-%m-%d %H:%M:%S", localtime($meta->{created_at}));
                }
                
                push @$backups, $meta;
            } catch {
                # Skip invalid metadata files
            };
        }
        
        # Sort by creation time (newest first)
        @$backups = sort { ($b->{created_at} || 0) <=> ($a->{created_at} || 0) } @$backups;
        
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'get_available_backups', 
            "Error getting available backups: $_");
    };
    
    return $backups;
}

=head2 git_stash_management

Git stash management interface

=cut

sub git_stash_management :Path('/admin/git_stash') :Args(0) {
    my ($self, $c) = @_;
    
    # Check admin access
    return unless $self->admin_auth->require_admin_access($c, 'git_stash');
    
    if ($c->req->method eq 'POST') {
        my $action = $c->req->param('action');
        my $result = {};
        
        if ($action eq 'stash_push') {
            my $message = $c->req->param('stash_message') || 'Web interface stash';
            $result = $self->execute_git_stash_push($c, $message);
        } elsif ($action eq 'stash_pop') {
            my $stash_index = $c->req->param('stash_index') || 0;
            $result = $self->execute_git_stash_pop($c, $stash_index);
        } elsif ($action eq 'stash_drop') {
            my $stash_index = $c->req->param('stash_index') || 0;
            $result = $self->execute_git_stash_drop($c, $stash_index);
        }
        
        $c->stash(%$result) if $result;
    }
    
    # Get current stash list
    my $stash_list = $self->get_git_stash_list($c);
    $c->stash(stash_list => $stash_list);
    
    # Get current git status
    my $git_status = $self->get_git_status($c);
    $c->stash(git_status => $git_status);
    {
        my @changed = map { @{ $git_status->{$_} || [] } } qw(staged_files modified_files untracked_files);
        my $junk = eval { $self->git_service->junk_files($c, \@changed) } || [];
        $c->stash(junk_files => $junk) if @$junk;
    }
    
    if ($c->session->{debug_mode}) {
        push @{$c->stash->{debug_msg}}, "Git controller git_stash view - Template: admin/git_stash.tt";
    }
    
    $c->stash(template => 'admin/git_stash.tt');
}

=head2 execute_git_stash_push

Execute git stash push operation

=cut

sub execute_git_stash_push {
    my ($self, $c, $message) = @_;
    my $result = { success => 0, output => '', message => $message };
    my $r = $self->git_service->stash_push($c, [], $message);
    $result->{output}  = $r->{output} . ($r->{error} // '');
    $result->{success} = $r->{success};
    if ($r->{success}) { $result->{success_msg} = "Changes stashed successfully with message: '$message'"; }
    else               { $result->{error_msg}   = "Stash operation failed: " . ($r->{error} || $r->{output}); }
    return $result;
}

=head2 execute_git_stash_pop

Execute git stash pop operation

=cut

sub execute_git_stash_pop {
    my ($self, $c, $stash_index) = @_;
    my $result = { success => 0, output => '', stash_index => $stash_index };
    my $r = $self->git_service->stash_pop($c, $stash_index);
    $result->{output}  = $r->{output} . ($r->{error} // '');
    $result->{success} = $r->{success};
    if ($r->{success}) { $result->{success_msg} = "Stash applied and removed successfully"; }
    else               { $result->{error_msg}   = "Stash pop operation failed: " . ($r->{error} || $r->{output}); }
    return $result;
}

=head2 execute_git_stash_drop

Execute git stash drop operation

=cut

sub execute_git_stash_drop {
    my ($self, $c, $stash_index) = @_;
    my $result = { success => 0, output => '', stash_index => $stash_index };
    my $r = $self->git_service->stash_drop($c, $stash_index);
    $result->{output}  = $r->{output} . ($r->{error} // '');
    $result->{success} = $r->{success};
    if ($r->{success}) { $result->{success_msg} = "Stash dropped successfully"; }
    else               { $result->{error_msg}   = "Stash drop operation failed: " . ($r->{error} || $r->{output}); }
    return $result;
}

=head2 get_git_stash_list

Get list of current git stashes

=cut

sub get_git_stash_list {
    my ($self, $c) = @_;
    return $self->git_service->get_git_stash_list($c);
}

=head2 get_git_status

Get current git status

=cut

sub get_git_status {
    my ($self, $c) = @_;
    return $self->git_service->get_git_status($c);
}

=head2 git_commit_management

Git commit management interface

=cut

sub git_commit_management :Path('/admin/git_commit') :Args(0) {
    my ($self, $c) = @_;
    
    # Check admin access
    return unless $self->admin_auth->require_admin_access($c, 'git_commit');
    
    if ($c->req->method eq 'POST') {
        my $action = $c->req->param('action');
        my $result = {};
        
        if ($action eq 'add_files') {
            my @files = $c->req->param('files');
            $result = $self->execute_git_add($c, \@files);
        } elsif ($action eq 'commit' || $action eq 'add_and_commit') {
            my @files = $action eq 'add_and_commit' ? $c->req->param('files') : ();
            $result = $self->_review_for_commit($c, $c->req->param('commit_message'), \@files);
        } elsif ($action eq 'confirm_commit') {
            $result = $self->_confirm_reviewed_commit($c);
        } elsif ($action eq 'ask_fixer') {
            $result = $self->_ask_fixer($c);
        } elsif ($action eq 'apply_fixer') {
            $result = $self->_apply_fixer($c);
        }
        
        $c->stash(%$result) if $result;
    }
    
    # Get current git status
    my $git_status = $self->get_git_status($c);
    $c->stash(git_status => $git_status);
    
    # Get recent commits
    my $recent_commits = $self->get_recent_commits($c);
    $c->stash(recent_commits => $recent_commits);
    my $gate = eval { $self->_user_gate($c) };
    if ($@) {
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'git_commit_management',
            "commit gate read failed: $@");
    }
    $c->stash(commit_review => $gate) if $gate && ref $gate eq 'HASH' && !$c->stash->{commit_review};
    
    if ($c->session->{debug_mode}) {
        push @{$c->stash->{debug_msg}}, "Git controller git_commit view - Template: admin/git_commit.tt";
    }
    
    $c->stash(template => 'admin/git_commit.tt');
}

=head2 execute_git_add

Execute git add operation

=cut

sub execute_git_add {
    my ($self, $c, $files) = @_;
    my $result = { success => 0, output => '', files => $files };
    return $result unless $files && @$files;
    my $r = $self->git_service->stage($c, $files);
    $result->{output}  = $r->{output} . ($r->{error} // '');
    $result->{success} = $r->{success};
    if ($r->{success}) { $result->{success_msg} = "Files added to staging area successfully"; }
    else               { $result->{error_msg}   = "Git add operation failed: " . ($r->{error} || $r->{output}); }
    return $result;
}

=head2 execute_git_commit

Execute git commit operation

=cut

=head2 execute_git_commit

Execute git commit operation. The commit form does not call this until a review is confirmed.

=cut

sub _app_root {
    my ($self, $c) = @_;
    my $r = '' . $c->path_to('');
    $r =~ s{/$}{};
    return $r;
}

sub _gate_user {
    my ($self, $c) = @_;
    return $c->session->{username} || ($c->user ? $c->user->username : '') || 'admin';
}

sub _gate_path {
    my ($self, $c) = @_;
    return $self->_app_root($c) . '/data/ai_commit_gate.json';
}

sub _read_gates {
    my ($self, $c) = @_;
    my $f = $self->_gate_path($c);
    open my $fh, '<', $f or return {};
    local $/;
    my $d = eval { JSON->new->decode(scalar <$fh>) };
    close $fh;
    return ref $d eq 'HASH' ? $d : {};
}

sub _write_gates {
    my ($self, $c, $all) = @_;
    my $f = $self->_gate_path($c);
    if (open my $fh, '>', "$f.tmp") {
        print $fh JSON->new->canonical->pretty->encode($all);
        close $fh;
        rename "$f.tmp", $f or $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            '_write_gates', "rename failed: $!");
    } else {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_write_gates', "cannot write $f: $!");
    }
}

sub _user_gate {
    my ($self, $c) = @_;
    return $self->_read_gates($c)->{ $self->_gate_user($c) };
}

sub _save_user_gate {
    my ($self, $c, $gate) = @_;
    my $all = $self->_read_gates($c);
    if (defined $gate) { $all->{ $self->_gate_user($c) } = $gate }
    else { delete $all->{ $self->_gate_user($c) } }
    $self->_write_gates($c, $all);
}

# ---------------------------------------------------------------------------
# Commit-cycle timing (todo 3018).
#
# The cycle costs real time in two requests: suggest_commit_message drafts the
# message with an AI, and op=commit runs the reviewer and then git. Both stamp
# their own elapsed seconds here so the work log bills what actually happened.
# Until this existed the agent estimated afterwards: a ~40 minute blocked cycle
# was recorded as 1 minute, which is exactly the number this removes.
#
# Kept in its own file, not in ai_commit_gate.json: the gate file drives whether
# a commit proceeds, and a timing hash in there would look like a pending review.
# ---------------------------------------------------------------------------
sub _timing_path {
    my ($self, $c) = @_;
    return $self->_app_root($c) . '/data/commit_gate_timing.json';
}

sub _read_timing {
    my ($self, $c) = @_;
    my $f = $self->_timing_path($c);
    open my $fh, '<', $f or return {};
    local $/;
    my $d = eval { JSON->new->decode(scalar <$fh>) };
    close $fh;
    return ref $d eq 'HASH' ? $d : {};
}

sub _write_timing {
    my ($self, $c, $all) = @_;
    my $f = $self->_timing_path($c);
    if (open my $fh, '>', "$f.tmp") {
        print $fh JSON->new->canonical->encode($all);
        close $fh;
        rename "$f.tmp", $f or $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            '_write_timing', "rename failed: $!");
    }
}

sub _user_timing {
    my ($self, $c) = @_;
    return $self->_read_timing($c)->{ $self->_gate_user($c) };
}

sub _save_user_timing {
    my ($self, $c, $t) = @_;
    my $all = $self->_read_timing($c);
    if (defined $t) { $all->{ $self->_gate_user($c) } = $t }
    else { delete $all->{ $self->_gate_user($c) } }
    $self->_write_timing($c, $all);
}

=head2 _cycle_open_log

Start the ledger todo's clock for this commit cycle, once, at the moment the AI is
asked for a commit message.

The user's requirement (2026-12-12): clicking "ask AI for a commit statement" must
START the todo, a blocked review must be written into that running log, and the
commit must stop it with what was done. So the ledger todo (3018) goes to status 5
while a cycle is in flight, and the minutes come from the log window itself rather
than from seconds added up afterwards.

Returns the log id, or undef when no clock could be opened (ledger missing, or
another session already holds the ledger open - adopting someone else's clock
would make its close bill their time wrongly).

=cut

sub _cycle_open_log {
    my ($self, $c, $user, $ledger, $prev_draft_at) = @_;
    return undef unless $ledger;

    my $timing = $self->_user_timing($c) || {};
    my $have   = $timing->{log_id};
    if ($have) {
        # A cycle abandoned (browser closed, commit never made) leaves its clock
        # running; a new draft half an hour later is a new cycle, not a 40-minute
        # one. Close what is open, then start clean. $prev_draft_at is the stamp
        # from BEFORE this draft overwrote it - $timing->{draft_at} is always now.
        my $age = $prev_draft_at ? (time() - int($prev_draft_at)) : 0;
        if ($age > 1800) {
            my $closed = eval {
                Comserv::Util::TodoLog->close_log($c,
                    record_id => $ledger, username => $user,
                    summary   => 'Commit cycle abandoned: no commit was made within 30 min of asking for a message',
                    preserve_comments => 1,
                );
            };
            if (!$closed || (ref $closed eq 'HASH' && !$closed->{success})) {
                # Without a close the old clock is still running, so toggle_start
                # would answer already_active and no cycle would bill at all.
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
                    '_cycle_open_log', 'abandoned cycle could not be closed (age '
                    . int($age) . 's, log ' . $have . '): ' . ($@ || 'unknown'));
                return undef;
            }
        }
        else {
            return $have;
        }
    }

    my $res = eval {
        Comserv::Util::TodoLog->toggle_start($c,
            record_id => $ledger,
            username  => $user,
            summary   => 'Commit cycle in progress',
            note      => 'opened by the commit gate when the AI commit message was requested',
        );
    };
    if (!$res || ref $res ne 'HASH') {
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__,
            '_cycle_open_log', 'could not start the ledger clock: ' . ($@ || 'unknown'));
        return undef;
    }
    if ($res->{already_active}) {
        # Somebody else's clock is running on the ledger. Never adopt it.
        return undef;
    }
    my $log_id = $res->{log_id};
    if (!$log_id) {
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__,
            '_cycle_open_log', 'toggle_start returned no log_id');
        return undef;
    }

    my $now = $self->_user_timing($c) || {};
    $now->{log_id} = $log_id;
    $self->_save_user_timing($c, $now);
    return $log_id;
}

=head2 _commit_cycle_record

Record one commit ATTEMPT (blocked or resolved) as a commit_gate_event row, append
the classified findings to the ledger todo, and on success write a measured work
log row for the whole cycle.

$cyc is { review_secs, commit_secs }; $out is { blocked => 1 } or { ok => 0|1 }.

Never throws: telemetry must not be able to stop a commit or turn a clean commit
into an error-audit todo.

=cut

sub _commit_cycle_record {
    my ($self, $c, $cyc, $out) = @_;
    my $recorded = eval {
        require Comserv::Util::CommitGate;
        require Time::HiRes;

        my $root    = $self->_app_root($c);
        my $user    = $self->_gate_user($c);
        my $timing  = $self->_user_timing($c) || {};
        my $gate    = $self->_user_gate($c) || {};
        my $rv      = ($gate->{review} || {})->{review} || {};
        my $findings = ref $rv->{findings} eq 'ARRAY' ? $rv->{findings} : [];
        my $info    = Comserv::Util::CommitGate::classes_for($findings);
        my $cycle   = $timing->{cycle_id} || Comserv::Util::CommitGate::new_cycle_id();
        my $ledger  = Comserv::Util::CommitGate::ledger_todo_id($root);
        my $msg     = int($timing->{msg_secs} || 0);   # this attempt's draft legs
        my $review  = int($cyc->{review_secs} || 0);
        my $commit  = int($cyc->{commit_secs} || 0);
        my $attempt = int($timing->{attempt} || 0) + 1;

        # Attempt number and fix round come from the timing file, not from the
        # event rows: the table may not exist yet (schema-compare Create Table is
        # a human click), and a blocked cycle still has to be counted correctly.
        my $fix = 0;
        if ($attempt > 1 && $timing->{at}) {
            my $span = time() - int($timing->{at});
            $fix = $span - ($msg + $review + $commit);
            $fix = 0 if $fix < 0;
            $fix = 7200 if $fix > 7200;   # a "fix round" over 2h is not the gate
        }

        # Cycle totals accumulate across attempts. The cost of a commit cycle is
        # the whole cycle, not the attempt that happened to land it: billing only
        # the final attempt reported 1 min for a 194 second cycle on the first
        # real run (2026-12-12, reviewer finding).
        my $acc = ref $timing->{acc} eq 'HASH' ? $timing->{acc} : {};
        $acc->{msg_secs}    = int($acc->{msg_secs}    || 0) + $msg;
        $acc->{review_secs} = int($acc->{review_secs} || 0) + $review;
        $acc->{commit_secs} = int($acc->{commit_secs} || 0) + $commit;
        $acc->{fix_secs}    = int($acc->{fix_secs}    || 0) + $fix;

        my $rs = eval { $c->model('DBEncy')->resultset('CommitGateEvent') };

        my $now_utc = do {
            require DateTime;
            DateTime->now(time_zone => 'UTC')->strftime('%Y-%m-%d %H:%M:%S');
        };
        my $rec = Comserv::Util::CommitGate::record($c,
            cycle_id       => $cycle,
            attempt        => $attempt,
            created_at     => $now_utc,
            sitename       => ($c->stash->{sitename} || $c->session->{sitename} || ''),
            username       => $user,
            branch         => ($self->get_current_branch($c) // ''),
            checkout       => ($self->git_service->repo_path($c) // ''),
            todo_record_id => $ledger,
            msg_secs       => $msg,
            review_secs    => $review,
            commit_secs    => $commit,
            fix_secs       => $fix,
            blocked        => ($out->{blocked} ? 1 : 0),
            resolved       => ($out->{ok} ? 1 : 0),
            finding_count  => scalar @$findings,
            worst_severity => $info->{worst},
            classes        => $info->{classes},
            findings_json  => (scalar(@$findings)
                ? JSON->new->canonical->encode($info->{list})
                : undef),
            actor          => $user,
        );
        unless ($rec->{ok}) {
            # The table may not exist yet (schema-compare Create Table is a human
            # click). Warn once per attempt, keep committing.
            $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__,
                '_commit_cycle_record', 'event not recorded: ' . ($rec->{error} // 'unknown'));
        }

        # Ledger: one line per finding on a blocked attempt, so the recurring
        # classes are countable without anyone copy-pasting the gate output.
        if ($out->{blocked} && @{ $info->{list} || [] }) {
            my $day = substr($now_utc, 0, 10);
            my $mins = int((($msg + $review + $commit + $fix) + 30) / 60);
            my @lines = map {
                sprintf '%s | %s | %s | %s%s | %d min | auto (cycle %s)',
                    $day, $_->{severity}, $_->{class}, $_->{file},
                    (length $_->{line} ? ':' . $_->{line} : ''), $mins, substr($cycle, 0, 8)
            } @{ $info->{list} };
            Comserv::Util::CommitGate::append_ledger($c, $ledger, \@lines);

            # What the reviewer objected to goes into the RUNNING log as well:
            # the log is finished with what happened, not just how long it took.
            if (my $log_id = $timing->{log_id}) {
                require Comserv::Util::TodoLog;
                my @brief = map {
                    sprintf '%s %s (%s%s)', $_->{severity}, $_->{class},
                        $_->{file}, (length $_->{line} ? ':' . $_->{line} : '')
                } @{ $info->{list} };
                splice(@brief, 4) if @brief > 4;   # keep the log readable
                my $note = sprintf 'Attempt %d blocked by the reviewer: %d finding(s): %s. Handed back to the AI to fix.',
                    $attempt, scalar(@{ $info->{list} }), join('; ', @brief);
                my $res = eval {
                    Comserv::Util::TodoLog->append_open_log_note($c,
                        record_id => $ledger,
                        log_id    => $log_id,
                        text      => $note,
                        stamp     => 'commit gate ' . substr($cycle, 0, 8),
                    );
                };
                if (!$res || !$res->{success}) {
                    $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__,
                        '_commit_cycle_record', 'blocked note not written to log: '
                        . ($@ || (ref $res eq 'HASH' ? ($res->{message} // $res->{error} // 'unknown') : 'unknown')));
                }
            }
        }

        # Success: bill the measured minutes to the ledger todo as its own
        # completed row. It must NOT close the agent's open log (the agent is
        # usually mid-session on that same todo) - hence log_measured_work.
        my $log;
        if ($out->{ok}) {
            require Comserv::Util::TodoLog;
            my ($sha) = $self->_git_list($c, 'rev-parse', '--short', 'HEAD');
            $sha = '' unless defined $sha;
            $sha =~ s/\s+\z//;
            my $subject = '';
            if (ref $gate eq 'HASH' && length($gate->{message} // '')) {
                ($subject) = split /\n/, $gate->{message};
            }
            my $total = int($acc->{msg_secs} || 0) + int($acc->{review_secs} || 0)
                      + int($acc->{commit_secs} || 0) + int($acc->{fix_secs} || 0);
            # Round UP, never to nearest: 84 s billed as 1 min throws away a third
            # of a real cycle, and the whole point of this ledger is that the
            # minutes are not a guess (the "1 min bs", 2026-12-12).
            my $mins  = int(($total + 59) / 60);
            $mins = 1 if $mins < 1;
            my $classes = @{ $info->{classes} || [] } ? join(',', @{ $info->{classes} }) : 'none';
            my $summary = sprintf
                'Commit %s%s. Cycle closed by the gate after %d attempt(s) (draft %ds, review %ds, commit %ds, fix %ds). Findings classes: %s.',
                $sha, (length $subject ? " \"$subject\"" : ''), $attempt,
                int($acc->{msg_secs} || 0), int($acc->{review_secs} || 0),
                int($acc->{commit_secs} || 0), int($acc->{fix_secs} || 0), $classes;

            # The gate's blocked-attempt notes live in the running log, and the
            # ledger lines live in the todo comments. close_log replaces both by
            # default, so pass preserve_comments and let it append the summary.
            if ($timing->{log_id}) {
                # Stop the clock the draft opened. Its window (AI message request ->
                # commit) IS the measured time, so nothing has to be reconstructed
                # from leg seconds; close_log also returns the todo to idle.
                $log = eval {
                    Comserv::Util::TodoLog->close_log($c,
                        record_id         => $ledger,
                        username          => $user,
                        summary           => $summary,
                        preserve_comments => 1,
                    );
                };
                if (!$log || !$log->{success}) {
                    $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__,
                        '_commit_cycle_record', 'cycle stop failed, billing measured minutes instead: ' . ($@ || 'unknown'));
                    $log = undef;
                }
            }
            if (!$log) {
                # No clock was opened for this cycle (ledger busy, or the draft
                # endpoint was not used): fall back to billing the gate's seconds.
                $log = eval {
                    Comserv::Util::TodoLog->log_measured_work($c,
                        record_id => $ledger,
                        username  => $user,
                        minutes   => $mins,
                        abstract  => 'Commit cycle: ' . ($subject || $sha),
                        summary   => $summary,
                    );
                };
            }
            if (!$log || !$log->{success}) {
                $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__,
                    '_commit_cycle_record', 'measured work log failed: ' . ($@ || 'unknown'));
            }
            elsif (ref $rec eq 'HASH' && $rec->{ok} && $rs) {
                # Link the two halves of the record: without this the event row
                # keeps log_id NULL and fix_report cannot append the fixer's
                # account to the work log (reviewer finding, 2026-12-12).
                my $linked = eval { $rs->find($rec->{id})->update({ log_id => $log->{log_id} }); 1 };
                if (!$linked) {
                    $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__,
                        '_commit_cycle_record', "event $rec->{id} not linked to log $log->{log_id}: $@");
                }
            }
            $self->_save_user_timing($c, undef);   # cycle complete: next draft starts a new one
        }
        else {
            # Keep the cycle id and the running totals for the next attempt; only
            # the per-attempt draft seconds reset, because the next attempt's row
            # records its own draft against the accumulated cycle total.
            $self->_save_user_timing($c, {
                cycle_id => $cycle,
                attempt  => $attempt,
                acc      => $acc,
                msg_secs => 0,
                at       => time(),
                draft_at => $timing->{draft_at},   # keeps _cycle_open_log from closing this clock
                log_id   => $timing->{log_id},     # the fix round bills to the same open clock
            });
        }

        { attempt => $attempt, cycle_id => $cycle, log_id => ($log ? $log->{log_id} : undef) };
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__,
            '_commit_cycle_record', 'cycle record failed: ' . substr("$@", 0, 300));
        return;
    }
    return $recorded;
}


# 2026-10-15: commit gate for the Git dashboard (the AI Editor's Git panel).
# First click reviews the staged diff and shows findings. A clean review
# commits at once; findings need a second click on the same diff; a
# high-severity finding needs a "commit anyway" reason (8+ chars).
# Reviewer off / cap hit / error -> warning, commit allowed.
#
# Data-entry files (trial state the app rewrites) are not sent to the
# reviewer. A timestamp or spend bump must not hold the first commit.
# Conflict markers, invalid JSON, the secret guard, and any finding on
# another file still stop it.
sub _data_entry_staged_error {
    my ($self, $c, $diff) = @_;
    my $git = $self->git_service;
    my %seen;
    # 2026-11-19: a staged DELETION (git rm --cached of a runtime file that is
    # now gitignored) has no staged blob to read or validate. Let it commit.
    my %deleted;
    for my $part (split /(?=^diff --git )/m, ($diff // '')) {
        my ($p) = $part =~ m{^diff --git a/(.+?) b/} or next;
        $deleted{$p} = 1 if $part =~ /^deleted file mode /m;
    }
    for my $path (($diff // '') =~ m{^diff --git a/(.+?) b/}mg) {
        next if $seen{$path}++;
        next if $deleted{$path};
        next unless $git->data_entry_runtime_path($path);
        my ($blob, $code) = $self->_git_list($c, 'show', ":$path");
        if ($code) {
            return "Could not read staged data-entry file $path. Nothing has been committed yet.";
        }
        my $err = $git->data_entry_blob_error($path, $blob);
        return $err . ' Nothing has been committed yet.' if $err;
    }
    return undef;
}

sub _format_findings {
    my ($self, $view) = @_;
    my @l = map { sprintf('[%s] %s%s %s', $_->{severity} || 'note', $_->{file},
                          (length $_->{line} ? ":$_->{line}" : ''), $_->{issue}) } @{ $view->{findings} || [] };
    return join(' | ', @l);
}

sub _dashboard_commit_gate {
    my ($self, $c, $message) = @_;
    my ($diff) = $self->_git_list($c, 'diff', '--cached');
    $diff //= '';
    my $git = $self->git_service;
    my $blob_err = $self->_data_entry_staged_error($c, $diff);
    if ($blob_err) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_dashboard_commit_gate', $blob_err);
        return { proceed => 0, msg => $blob_err };
    }
    # Review and confirm against the code diff only. A data-entry rewrite
    # between clicks must not look like a new review.
    my $review_diff = $git->strip_data_entry_diff($diff);
    if ($review_diff !~ /\S/) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_dashboard_commit_gate',
            'data-entry files only; structural checks passed; reviewer not called');
        return { proceed => 1, note => 'Data-entry files only. Structural checks passed; not sent to the reviewer.' };
    }
    require Digest::SHA;
    my $sha = Digest::SHA::sha256_hex($review_diff);
    my $rv = $self->_reviewer_for($c);
    my $reason = $c->req->param('override_reason') // '';
    $reason =~ s/^\s+|\s+$//g;
    my $prev = eval { $self->_user_gate($c) };
    # Never reuse an unreviewed result: clicking Commit again retries the review (todo #2761).
    if ($prev && ref $prev eq 'HASH' && ($prev->{diff_sha} // '') eq $sha && $prev->{dashboard}
        && !$rv->gate_view($prev->{review})->{not_reviewed}) {
        my $view = $rv->gate_view($prev->{review});
        if ($view->{blocking}) {
            return { proceed => 0, msg => 'Still blocked by the reviewer: ' . $self->_format_findings($view)
                     . ' To commit anyway, type a reason (8+ characters) in "Commit anyway reason" and click Commit again.' }
                if length($reason) < 8;
            $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, '_dashboard_commit_gate',
                'commit anyway by ' . $self->_gate_user($c) . ': ' . $reason);
            eval { $rv->append_score({ at => time, source => 'commit_override', diff_sha => $sha, verdict => 'override',
                                       override => 1, override_by => $self->_gate_user($c), override_reason => $reason }) };
            return { proceed => 1, note => "Committed anyway over the reviewer's block (reason: $reason)." };
        }
        return { proceed => 1, note => 'Reviewed findings were confirmed.' };
    }
    my $res = eval { $rv->review($c, diff => $review_diff, files => [ $review_diff =~ m{^diff --git a/(.+?) b/}mg ],
                                 diff_sha => $sha, task => $message, source => 'commit_gate',
                                 repo_note => $self->_repo_module_note($c, $review_diff)) };
    $res = { ok => 0, failed => 1, reason => 'review call failed' . ($@ ? ": $@" : '') } if $@ || !$res;
    my $view = $rv->gate_view($res);
    $view->{findings} = $git->commit_findings_that_hold($view->{findings});
    $res->{blocking} = $view->{blocking};
    $self->_save_user_gate($c, { at => time, diff_sha => $sha, message => $message, review => $res, dashboard => 1 });
    # Fail closed (todo #2761): only an empty diff passes unreviewed.
    return { proceed => 1, note => $view->{warning} } if $view->{empty_diff};
    return { proceed => 0, msg => $view->{warning} . ' Click Commit again to retry the review. Nothing has been committed.' }
        if $view->{not_reviewed};
    if ($view->{blocking}) {
        return { proceed => 0, msg => 'Commit blocked by the reviewer (' . ($view->{model} || 'reviewer') . '): '
                 . $self->_format_findings($view)
                 . ' Fix it, or type a reason (8+ characters) in "Commit anyway reason" and click Commit again.' };
    }
    if (@{ $view->{findings} || [] }) {
        return { proceed => 0, msg => 'Reviewer findings (not blocking): ' . $self->_format_findings($view)
                 . ' Click Commit again to confirm. Nothing has been committed yet.' };
    }
    return { proceed => 1, note => 'Reviewer found no problems (' . ($view->{model} || 'reviewer') . ').' };
}

sub _repo_module_note {
    my ($self, $c, $diff) = @_;
    return '' unless defined $diff && length $diff;
    my %mod;
    for my $line (split /\n/, $diff) {
        next unless $line =~ /^\+/ && $line !~ /^\+\+\+/;
        while ($line =~ /^\+\s*(?:use|require)\s+([A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z0-9_]+)*)/g) {
            $mod{$1} = 1;
        }
    }
    return '' unless %mod;
    my $app = $self->_app_root($c);
    my (@have, @miss);
    for my $m (sort keys %mod) {
        # Core modules and pragmas (strict, warnings, lib, File::Temp, ...) are
        # not app files; listing them as "does not exist" only invents findings.
        next if eval { require Module::CoreList; Module::CoreList::is_core($m) ? 1 : 0 };
        (my $rel = $m) =~ s{::}{/}g;
        my $file = "$app/lib/$rel.pm";
        if (-f $file) { push @have, "$m ($file exists in the repository)" }
        else          { push @miss, "$m ($file does NOT exist in the repository)" }
    }
    return '' unless @have || @miss;
    my @parts;
    push @parts, 'Modules referenced by this diff that already exist: ' . join('; ', @have) . '.' if @have;
    push @parts, 'Modules referenced by this diff that do not exist yet: ' . join('; ', @miss) . '.' if @miss;
    push @parts, 'A module or file absent from the diff may already exist in the repository; do not report it as missing or uncommitted unless this list says it does not exist.';
    return join(' ', @parts);
}

sub _reviewer_for {
    my ($self, $c) = @_;
    require Comserv::Util::AI::CodeReviewer;
    return Comserv::Util::AI::CodeReviewer->new(root => $self->_app_root($c));
}

sub _diff_for_commit {
    my ($self, $c, $files) = @_;
    if ($files && @$files) {
        return $self->git_service->diff($c, paths => $files) // '';
    }
    return $self->git_service->diff($c, cached => 1) // '';
}

sub _review_for_commit {
    my ($self, $c, $message, $files) = @_;
    $files = [ grep { defined && !ref && length } @{ $files || [] } ];
    my $result = { success => 0, output => '' };
    unless (defined $message && length $message) {
        $result->{error_msg} = 'Commit message required before review.';
        return $result;
    }
    {
        my $cmv = Comserv::Util::CommitMessage::validate($message);
        unless ($cmv->{ok}) {
            $result->{error_msg} = 'Commit message rejected: ' . ($cmv->{reason} || 'invalid commit message');
            return $result;
        }
    }
    my $diff = eval { $self->_diff_for_commit($c, $files) };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_review_for_commit', "diff failed: $@");
        $result->{error_msg} = 'Could not read the diff. Nothing was committed.';
        return $result;
    }
    $diff //= '';
    # Structural checks on data-entry files (conflict markers, invalid JSON).
    # Same gate the dashboard runs, so both commit surfaces refuse the same junk.
    my $blob_err = $self->_data_entry_staged_error($c, $diff);
    if ($blob_err) {
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, '_review_for_commit', $blob_err);
        $result->{error_msg} = $blob_err;
        return $result;
    }
    # Review and confirm against the code diff only. App-rewritten data-entry
    # files (data/ai_trials/*.state.json) are re-staged while the review is on
    # screen; hashing them made _confirm_reviewed_commit refuse its own review
    # with "The diff changed after review." The dashboard path already strips
    # them (_dashboard_commit_gate) — this path must use the same hash.
    my $raw_diff = $diff;
    $diff = $self->git_service->strip_data_entry_diff($diff);
    require Digest::SHA;
    my $sha = Digest::SHA::sha256_hex($diff);
    my @paths = @$files ? @$files : ($diff =~ /^diff --git a\/(.+?) b\//mg);
    my @am;
    eval {
        require Comserv::Model::AI2::TaskTracker;
        my $author = Comserv::Model::AI2::TaskTracker->new(root => $self->_app_root($c))->author_for_paths(@paths);
        @am = @{ $author->{models} || [] } if $author;
        1;
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, '_review_for_commit',
            "author lookup failed: $@");
    }
    my $rv = $self->_reviewer_for($c);
    my $res = eval {
        $rv->review($c,
            diff => $diff, author_models => \@am, files => \@paths, diff_sha => $sha,
            task => $message, source => 'commit_gate',
            repo_note => $self->_repo_module_note($c, $diff));
    };
    if ($@ || !$res) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_review_for_commit',
            'review failed: ' . ($@ || 'no result'));
        $res = { ok => 0, failed => 1, reason => 'review call failed: ' . ($@ || 'no result') };
    }
    # Fail closed (todo #2761): no parsed review blocks; only an empty diff passes.
    $res->{blocking} = $rv->should_block($res) ? 1 : 0;
    $res->{not_reviewed} = $rv->gate_view($res)->{not_reviewed} ? 1 : 0;
    my $gate = {
        at => time, diff => substr($diff, 0, 60000), diff_sha => $sha,
        files => $files, paths => \@paths, message => $message,
        author_models => \@am, review => $res, preview => undef,
    };
    $self->_save_user_gate($c, $gate);
    $c->stash(commit_review => $gate);
    if ($diff !~ /\S/) {
        $result->{success_msg} = $raw_diff =~ /\S/
            ? 'Data-entry files only. Structural checks passed; not sent to the reviewer. Confirm to commit.'
            : 'No diff to review. Confirm only if that is what you meant.';
    } elsif ($res->{not_reviewed}) {
        $result->{error_msg} = $rv->gate_view($res)->{warning};
    } elsif ($res->{blocking}) {
        $result->{error_msg} = 'Review blocked this commit. Read the findings, ask the fixer, or override with a reason.';
    } else {
        $result->{success_msg} = 'Review finished. Confirm to commit. Nothing has been committed yet.';
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_review_for_commit',
        'sha=' . substr($sha, 0, 12) . ' blocking=' . $res->{blocking} . ' model=' . ($res->{model} // ''));
    return $result;
}

sub _confirm_reviewed_commit {
    my ($self, $c) = @_;
    my $gate = $self->_user_gate($c);
    my $result = { success => 0, output => '' };
    unless ($gate && ref $gate eq 'HASH' && $gate->{diff_sha}) {
        $result->{error_msg} = 'No review on file. Review the diff first.';
        return $result;
    }
    my $files = $gate->{files} || [];
    my $diff = eval { $self->_diff_for_commit($c, $files) } // '';
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_confirm_reviewed_commit', "diff failed: $@");
        $result->{error_msg} = 'Could not re-read the diff.';
        $c->stash(commit_review => $gate);
        return $result;
    }
    my $blob_err = $self->_data_entry_staged_error($c, $diff);
    if ($blob_err) {
        $result->{error_msg} = $blob_err;
        $c->stash(commit_review => $gate);
        return $result;
    }
    # Hash the code diff only, exactly as _review_for_commit hashed it. A
    # data-entry rewrite between Review and Confirm is not a new review.
    $diff = $self->git_service->strip_data_entry_diff($diff);
    require Digest::SHA;
    my $sha = Digest::SHA::sha256_hex($diff);
    if ($sha ne $gate->{diff_sha}) {
        $result->{error_msg} = 'The diff changed after review. Review it again before committing.';
        $c->stash(commit_review => $gate);
        return $result;
    }
    # Fail closed (todo #2761): an unreviewed diff cannot be confirmed or overridden.
    my $gv = $self->_reviewer_for($c)->gate_view($gate->{review} || {});
    if ($gv->{not_reviewed}) {
        $result->{error_msg} = $gv->{warning};
        $c->stash(commit_review => $gate);
        return $result;
    }
    my $reason = $c->req->param('override_reason') // '';
    $reason =~ s/^\s+|\s+$//g;
    if ($gate->{review}{blocking} && length($reason) < 8) {
        $result->{error_msg} = 'This diff is blocked. Override needs a reason of at least 8 characters, or ask the fixer.';
        $c->stash(commit_review => $gate);
        return $result;
    }
    if ($gate->{review}{blocking}) {
        eval {
            $self->_reviewer_for($c)->append_score({
                at => time,
                author_models => $gate->{author_models} || [],
                reviewer_model => $gate->{review}{model},
                source => 'commit_override',
                files => $gate->{paths} || [],
                correctness => ($gate->{review}{review} || {})->{correctness},
                security => ($gate->{review}{review} || {})->{security},
                quality => ($gate->{review}{review} || {})->{quality},
                verdict => 'override',
                high_findings => 0,
                diff_sha => $sha,
                override => 1,
                override_by => $self->_gate_user($c),
                override_reason => $reason,
            });
            1;
        };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_confirm_reviewed_commit',
                "override score failed: $@");
        }
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, '_confirm_reviewed_commit',
            'override by ' . $self->_gate_user($c) . ': ' . $reason);
    }
    if (@$files) {
        my $add = $self->execute_git_add($c, $files);
        unless ($add->{success}) {
            $c->stash(commit_review => $gate);
            return $add;
        }
    }
    my $commit = $self->execute_git_commit($c, $gate->{message});
    if ($commit->{success}) { $self->_save_user_gate($c, undef) }
    else { $c->stash(commit_review => $gate) }
    return $commit;
}

sub _ask_fixer {
    my ($self, $c) = @_;
    my $gate = $self->_user_gate($c);
    my $result = { success => 0, output => '' };
    unless ($gate && $gate->{diff}) {
        $result->{error_msg} = 'No reviewed diff to fix.';
        return $result;
    }
    my $findings = (($gate->{review} || {})->{review} || {})->{findings} || [];
    my $fix = eval {
        $self->_reviewer_for($c)->propose_fix($c,
            diff => $gate->{diff},
            findings => $findings,
            author_models => $gate->{author_models} || [],
            reviewer_model => $gate->{review}{model},
        );
    };
    if ($@ || !$fix) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_ask_fixer', 'fixer failed: ' . ($@ || 'no result'));
        $result->{error_msg} = 'Fixer did not run.';
        $c->stash(commit_review => $gate);
        return $result;
    }
    if (!$fix->{ok}) {
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, '_ask_fixer', $fix->{reason} // 'fixer skipped');
        $result->{error_msg} = $fix->{reason} // 'Fixer did not return a patch.';
        $c->stash(commit_review => $gate);
        return $result;
    }
    $gate->{preview} = $fix->{patch};
    $gate->{fixer_model} = $fix->{model};
    $self->_save_user_gate($c, $gate);
    $c->stash(commit_review => $gate);
    $result->{success_msg} = 'Fixer preview from ' . $fix->{model} . '. Nothing is written until you click Apply.';
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_ask_fixer', 'preview from ' . $fix->{model});
    return $result;
}

sub _apply_fixer {
    my ($self, $c) = @_;
    my $gate = $self->_user_gate($c);
    my $result = { success => 0, output => '' };
    unless ($gate && $gate->{preview}) {
        $result->{error_msg} = 'No fixer preview to apply.';
        return $result;
    }
    my $applied = eval { $self->git_service->apply_patch($c, $gate->{preview}) };
    if ($@ || !$applied || !$applied->{success}) {
        my $err = $@ || ($applied && ($applied->{error} || $applied->{output})) || 'apply failed';
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_apply_fixer', $err);
        $result->{error_msg} = "Patch was not applied: $err";
        $c->stash(commit_review => $gate);
        return $result;
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_apply_fixer',
        'applied preview from ' . ($gate->{fixer_model} // 'fixer'));
    $gate->{preview} = undef;
    $self->_save_user_gate($c, $gate);
    my $again = $self->_review_for_commit($c, $gate->{message}, $gate->{files} || []);
    $again->{success_msg} = 'Patch applied. ' . ($again->{success_msg} || $again->{error_msg} || 'Review it again before committing.');
    delete $again->{error_msg} if $again->{success_msg};
    return $again;
}

sub execute_git_commit {
    my ($self, $c, $message) = @_;
    my $result = { success => 0, output => '', message => $message };
    return $result unless $message;
    my $r = $self->git_service->commit($c, $message);
    $result->{output}  = $r->{output} . ($r->{error} // '');
    $result->{success} = $r->{success};
    if ($r->{success}) { $result->{success_msg} = "Commit created successfully"; }
    else               { $result->{error_msg}   = "Git commit operation failed: " . ($r->{error} || $r->{output}); }
    return $result;
}

=head2 execute_git_add_and_commit

Execute git add and commit in one operation

=cut

sub execute_git_add_and_commit {
    my ($self, $c, $files, $message) = @_;
    
    my $result = {
        success => 0,
        output => '',
        files => $files,
        message => $message
    };
    
    return $result unless $files && @$files && $message;
    
    try {
        # First add the files
        my $add_result = $self->execute_git_add($c, $files);
        $result->{output} .= $add_result->{output};
        
        if (!$add_result->{success}) {
            die "Add operation failed";
        }
        
        # Then commit
        my $commit_result = $self->execute_git_commit($c, $message);
        $result->{output} .= $commit_result->{output};
        
        if (!$commit_result->{success}) {
            die "Commit operation failed";
        }
        
        $result->{success} = 1;
        $result->{success_msg} = "Files added and committed successfully";
        
    } catch {
        my $error = $_;
        $result->{error_msg} = "Git add and commit operation failed: $error";
        $result->{output} .= "\nError: $error";
    };
    
    return $result;
}

=head2 get_recent_commits

Get list of recent commits

=cut

sub get_recent_commits {
    my ($self, $c) = @_;
    return $self->git_service->get_recent_commits($c, 10);
}

=head2 branch_management

Branch management interface for admins

=cut

sub branch_management :Path('/admin/branch_management') :Args(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'branch_management', 
        "Starting branch management interface");
    
    # Check admin access
    return unless $self->admin_auth->require_admin_access($c, 'branch_management');
    
    # Handle POST requests for branch operations
    if ($c->req->method eq 'POST') {
        my $action = $c->req->param('action');
        my $result = {};
        
        if ($action eq 'create_branch') {
            my $branch_name = $c->req->param('branch_name');
            my $source_branch = $c->req->param('source_branch') || 'main';
            # New Branch is one isolation action: create the git branch, add its
            # worktree, allocate/register its port, and return the launch command.
            $result = $self->git_service->create_worktree($c, $branch_name,
                { parent => $source_branch, label => $branch_name, url => '/planning/daily' });
            $self->logging->log_with_details($c, $result->{success} ? 'info' : 'error',
                __FILE__, __LINE__, 'create_worktree',
                "branch='" . ($branch_name // '') . "' parent='$source_branch' port="
                . ($result->{port} // '?')
                . ($result->{error} ? " error=$result->{error}" : ''));
        } elsif ($action eq 'delete_branch') {
            my $branch_name = $c->req->param('branch_name');
            $result = $self->delete_branch($c, $branch_name);
        } elsif ($action eq 'switch_branch') {
            my $branch_name = $c->req->param('branch_name');
            $result = $self->switch_branch($c, $branch_name);
        }
        
        # Store results in stash
        $c->stash(%$result) if $result;
    }
    
    # Get current branch and available branches
    my $current_branch = $self->get_current_branch($c);
    my $available_branches = $self->get_available_branches($c);
    my $local_branches = $self->get_local_branches($c);
    
    # Add information to stash
    $c->stash(
        current_branch => $current_branch,
        available_branches => $available_branches,
        local_branches => $local_branches
    );
    
    # Use the standard debug message system
    if ($c->session->{debug_mode}) {
        push @{$c->stash->{debug_msg}}, "Git controller branch_management view - Template: admin/branch_management.tt";
    }
    
    # Set the template
    $c->stash(template => 'admin/branch_management.tt');
}

=head2 get_local_branches

Get list of local Git branches

=cut

sub get_local_branches {
    my ($self, $c) = @_;
    return $self->git_service->get_local_branches($c);
}

=head2 create_branch

Create a new Git branch

=cut

sub create_branch {
    my ($self, $c, $branch_name, $source_branch) = @_;
    return $self->git_service->create_branch($c, $branch_name, $source_branch);
}

=head2 delete_branch

Delete a Git branch (both local and remote)

=cut

sub delete_branch {
    my ($self, $c, $branch_name) = @_;
    return $self->git_service->delete_branch($c, $branch_name);
}

=head2 switch_branch

Switch to a different Git branch

=cut

sub switch_branch {
    my ($self, $c, $branch_name) = @_;
    return $self->git_service->switch_branch($c, $branch_name);
}

=head2 register_external_repo

POST /admin/git/register_external_repo  (admin only)

Write one external repo into the shared registry
(~/.comserv/config/external_repos.json) so every Git page can list it.
Validates key, path (must be a git repo under the process home directory), label, and
optional hermes_port. CSRF uses the same token as Update-all. Does not
edit a checkout's worktrees.json and does not start or stop any server.

=cut

sub register_external_repo :Path('/admin/git/register_external_repo') :Args(0) {
    my ($self, $c) = @_;

    return unless $self->admin_auth->require_admin_access($c, 'git_dashboard');

    unless (($c->request->method || '') eq 'POST') {
        $c->flash->{error_msg} = 'Registering an external repo requires a POST.';
        $c->response->redirect($c->uri_for('/admin/git'));
        return;
    }
    unless ($self->_update_all_csrf_ok($c)) {
        $c->flash->{error_msg} = 'Security token expired. Reload the Git page and try again.';
        $c->response->redirect($c->uri_for('/admin/git'));
        return;
    }

    my $res = eval {
        $self->git_service->register_shared_external_repo({
            key         => $c->req->params->{key},
            repo        => $c->req->params->{repo} // $c->req->params->{path},
            label       => $c->req->params->{label},
            hermes_port => $c->req->params->{hermes_port},
        });
    };
    if (!$res) {
        my $err = $@ || 'unknown error';
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'git_dashboard',
            "register_external_repo died: $err");
        $c->flash->{error_msg} = 'Could not register the external repo; see the application log.';
        $c->response->redirect($c->uri_for('/admin/git'));
        return;
    }
    if ($res->{ok}) {
        $c->flash->{success_msg} = "Registered external repo '$res->{key}' in the shared registry.";
        $c->response->redirect($c->uri_for('/admin/git', { target => $res->{key} }));
        return;
    }
    $c->flash->{error_msg} = $res->{error} || 'Could not register the external repo.';
    $c->response->redirect($c->uri_for('/admin/git'));
}

=head2 worktree_list

GET /admin/git/worktrees
List git worktrees (main repo + each zenflow branch checkout) with branch, port,
and ahead/behind counts vs main. Drives the human review picker.

=cut

sub worktree_list :Path('/admin/git/worktrees') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');
    return unless $self->admin_auth->require_admin_access($c, 'git_worktrees');

    my $wts = $self->git_service->list_worktrees($c) || [];
    my $main_branch = 'main';
    for my $wt (@$wts) {
        next if $wt->{is_main};
        # ahead/behind of this worktree's branch vs main
        my $r = $self->git_service->_run($c, 'rev-list', '--left-right', '--count',
            "$main_branch...$wt->{branch}");
        if ($r->{success} && $r->{output} =~ /^(\d+)\s+(\d+)/) {
            $wt->{ahead}  = $1 + 0;
            $wt->{behind} = $2 + 0;
        }
        else {
            $wt->{ahead} = $wt->{behind} = 0;
        }
    }
    $c->response->body(encode_json({ success => 1, worktrees => $wts }));
}

=head2 review_diff

GET /admin/git/review/:branch
Return the unified diff of :branch vs main (context=8) for the human review panel.
Read-only.

=cut

sub review_diff :Path('/admin/git/review') :Args(1) {
    my ($self, $c, $branch) = @_;
    $c->response->content_type('application/json');
    return unless $self->admin_auth->require_admin_access($c, 'git_review');

    $branch //= '';
    if (!$branch || $branch eq 'main') {
        $c->response->body(encode_json({ success => 0, error => 'Select a worktree branch to review.' }));
        return;
    }
    my $diff = $self->git_service->diff_against_main($c, $branch, 8);
    $c->response->body(encode_json({ success => 1, branch => $branch, diff => $diff }));
}

=head2 test_gate

GET /admin/git/test_gate/:branch
Read-only: run script/test_gate.sh against the worktree checkout for :branch
and report pass/fail. Never merges. Drives the editor's "Run Tests" button so
it can probe the gate without triggering a merge.

=cut

sub test_gate :Path('/admin/git/test_gate') :Args(1) {
    my ($self, $c, $branch) = @_;
    $c->response->content_type('application/json');
    return unless $self->admin_auth->require_admin_access($c, 'git_review');

    $branch //= '';
    if (!$branch || $branch eq 'main') {
        $c->response->body(encode_json({ success => 0, error => 'Select a worktree branch to test.' }));
        return;
    }

    my $res = $self->git_service->run_test_gate($c, $branch);
    $c->response->body(encode_json({
        success => $res->{success} ? 1 : 0,
        branch  => $branch,
        stale   => $res->{stale} ? 1 : 0,
        output  => $res->{output},
        error   => $res->{error_msg},
    }));
}

=head2 _catch_up_note

After a successful land on main, fast-forward registered worktrees that have
nothing of their own. A catch-up failure must not turn a successful merge into
a failed response. Returns C<($output, $summary, $rows)>.

=cut

sub _catch_up_note {
    my ($self, $c, $output) = @_;
    my $cu = eval { $self->git_service->catch_up_registered_worktrees($c) };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'git_merge',
            "catch_up after main land died: $@");
        my $summary = "Branch catch-up failed: $@";
        return (($output // '') . "\n\n" . $summary, $summary, []);
    }
    my $summary = $cu->{summary} // '';
    my $out = $output // '';
    $out .= "\n\n" . $summary if length $summary;
    return ($out, $summary, $cu->{rows} || []);
}

=head2 update_all_from_main

POST /admin/git/update_all_from_main (admin-only, session CSRF token). Oct 31 2026 (Shanta).
Params: mode=preview|update, csrf. Brings main into every registered
worktree via Comserv::Util::Git->update_all_from_main (no stash, no force, no rebase; conflicts
aborted; no branch or port is special-cased). Returns JSON { success, rows, summary, restart_ports, dry_run }.

=cut

=head2 _merge_csrf_token / _merge_csrf_ok

Per-session CSRF token for POST /admin/git/merge, on the same pattern as
_update_all_csrf_token. Rendered into the Git dashboard's Merge card buttons
and into the planning page's attention panel (Planning.pm issues the identical
session key), echoed back as the C<csrf> param. Without it a one-click merge is
reachable by a cross-site form POST from any page the admin happens to visit.

=cut

sub _merge_csrf_token {
    my ($self, $c) = @_;
    my $t = $c->session->{git_merge_csrf};
    unless ($t) {
        require Digest::SHA;
        my $rand = '';
        if (open(my $fh, '<:raw', '/dev/urandom')) { read($fh, $rand, 32); close $fh }
        $t = Digest::SHA::sha256_hex($rand . time . $$ . rand());
        $c->session->{git_merge_csrf} = $t;
    }
    return $t;
}

sub _merge_csrf_ok {
    my ($self, $c) = @_;
    my $want = $c->session->{git_merge_csrf};
    my $got  = $c->req->params->{csrf};
    return 0 unless defined $want && length $want && defined $got && length($got) == length($want);
    my $diff = 0;
    $diff |= ord(substr($want, $_, 1)) ^ ord(substr($got, $_, 1)) for 0 .. length($want) - 1;
    return $diff == 0 ? 1 : 0;
}

sub _update_all_csrf_token {
    my ($self, $c) = @_;
    my $t = $c->session->{git_update_all_csrf};
    unless ($t) {
        require Digest::SHA;
        my $rand = '';
        if (open(my $fh, '<:raw', '/dev/urandom')) { read($fh, $rand, 32); close $fh }
        $t = Digest::SHA::sha256_hex($rand . time . $$ . rand());
        $c->session->{git_update_all_csrf} = $t;
    }
    return $t;
}

sub _update_all_csrf_ok {
    my ($self, $c) = @_;
    my $want = $c->session->{git_update_all_csrf};
    my $got  = $c->req->params->{csrf};
    return 0 unless defined $want && length $want && defined $got && length($got) == length($want);
    my $diff = 0;
    $diff |= ord(substr($want, $_, 1)) ^ ord(substr($got, $_, 1)) for 0 .. length($want) - 1;
    return $diff == 0 ? 1 : 0;
}

sub update_all_from_main :Path('/admin/git/update_all_from_main') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');
    # JSON endpoints must never answer an auth failure with a 302 redirect to
    # /user/login — fetch().json() then throws "Unexpected token '<'" on the
    # HTML login page and the card just says "Request failed". Same defect was
    # fixed in `merge` (2026-08-26); this action still had the redirect, which
    # is why Preview/Update silently failed on an expired admin session.
    unless ($self->admin_auth->check_admin_access($c, 'git_merge')) {
        $c->response->status(403);
        $c->response->body(encode_json({
            success => 0,
            error   => 'Administrator access required: your session expired. Sign in again, then reload the Git page.',
        }));
        return;
    }
    unless ($c->request->method =~ /^(?:POST|GET)$/) {
        $c->response->body(encode_json({ success => 0, error => 'POST required' }));
        return;
    }
    unless ($self->_update_all_csrf_ok($c)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge',
            'update_all_from_main: CSRF token missing or wrong');
        if (!$self->_wants_json($c)) {
            $c->session->{git_update_all_result} = {
                summary => 'Security token expired. The page was reloaded — try again.',
                rows    => [],
            };
            $c->response->redirect($c->uri_for('/admin/git'));
            return;
        }
        $c->response->body(encode_json({ success => 0, error => 'Security token expired. Reload the Git page and try again.' }));
        return;
    }
    my $mode = $c->req->param('mode') // 'preview';
    my $dry  = $mode eq 'update' ? 0 : 1;
    my $res = eval {
        $self->git_service->update_all_from_main($c, {
            dry_run      => $dry,
        });
    };
    if (!$res) {
        my $err = $@ || 'unknown error';
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'git_merge',
            "update_all_from_main died: $err");
        if (!$self->_wants_json($c)) {
            $c->session->{git_update_all_result} = { summary => "Update all failed: $err", rows => [] };
            $c->response->redirect($c->uri_for('/admin/git'));
            return;
        }
        $c->response->body(encode_json({ success => 0, error => 'Update all failed; see the application log.' }));
        return;
    }
    # A plain browser form submit gets a redirect + server-rendered rows, so the
    # button works with no JS at all. fetch() callers keep the JSON contract.
    unless ($self->_wants_json($c)) {
        $c->session->{git_update_all_result} = $res;
        $c->response->redirect($c->uri_for('/admin/git'));
        return;
    }
    $c->response->body(encode_json({ success => 1, %$res }));
}

# True when the caller is fetch()/XHR and expects JSON rather than a page.
sub _wants_json {
    my ($self, $c) = @_;
    my $accept = $c->req->header('Accept') // '';
    return 1 if $accept =~ m{json}i;
    my $xrw = $c->req->header('X-Requested-With') // '';
    return 1 if $xrw =~ m{XMLHttpRequest}i;
    return 0;
}

=head2 merge_to_main

POST /admin/git/merge_to_main
Human-gated: runs the worktree test gate, then merges :branch into main (--no-ff).
Refuses if tests fail or the branch is protected. On conflict, reports it.

=cut

sub merge_to_main :Path('/admin/git/merge_to_main') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');
    return unless $self->admin_auth->require_admin_access($c, 'git_merge');
    unless ($c->request->method eq 'POST') {
        $c->response->body(encode_json({ success => 0, error => 'POST required' }));
        return;
    }

    my $branch = $c->req->param('branch') // '';
    if (!$branch || $branch eq 'main') {
        $c->response->body(encode_json({ success => 0, error => 'A worktree branch is required.' }));
        return;
    }

    # Land the merge in the PRIMARY checkout (where main is checked out).
    # Never switch_branch('main') from a linked worktree — git refuses
    # ("already checked out at <primary>") and merging inside the worktree
    # is a no-op ("Already up to date"). main is already checked out in the
    # primary, so no branch switch is required or attempted.
    my $main_repo = $self->git_service->main_repo_path($c);
    unless ($main_repo) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'git_merge',
            'merge_to_main: could not resolve the primary repo (main checkout)');
        $c->response->body(encode_json({ success => 0, error => 'Could not resolve the primary repo (main checkout).' }));
        return;
    }

    my $gate = $self->git_service->run_test_gate($c, $branch, $main_repo);
    unless ($gate->{success}) {
        # Prefer the gate's own diagnostic (e.g. a stale worktree with no test
        # suite) over the generic "fix tests" message, which is misleading when
        # no test actually ran.
        my $msg = $gate->{error_msg}
            || "Test gate FAILED for '$branch' — merge blocked. Fix tests in the worktree first.";
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge',
            "merge_to_main: test gate FAILED for '$branch'");
        $c->response->body(encode_json({
            success => 0,
            stale   => $gate->{stale} ? 1 : 0,
            error   => $msg,
            detail  => $gate->{output},
        }));
        return;
    }

    my $res = $self->git_service->merge_branch($c, $branch, { repo => $main_repo });
    if (!$res->{success}) {
        my $level = $res->{conflict} || $res->{uncommitted} ? 'warn' : 'error';
        $self->logging->log_with_details($c, $level, __FILE__, __LINE__, 'git_merge',
            "merge_to_main failed branch='$branch' reason="
            . ($res->{reason} // 'unknown')
            . ' msg=' . ($res->{error_msg} // '')
            . ' detail=' . substr($res->{output} // '', 0, 500));
        $c->response->body(encode_json({
            success            => 0,
            conflict           => $res->{conflict} ? 1 : 0,
            uncommitted        => $res->{uncommitted} ? 1 : 0,
            reason             => $res->{reason},
            fix_hint           => $res->{fix_hint},
            conflict_files     => $res->{conflict_files} || [],
            uncommitted_files  => $res->{uncommitted_files} || [],
            checkout_path      => $res->{checkout_path},
            target_branch      => $res->{target_branch},
            error              => $res->{error_msg}
                || "Merge of '$branch' into main failed.",
            output             => $res->{output},
        }));
        return;
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'git_merge',
        "merge_to_main: merged '$branch' into main (success)");
    my ($out, $summary, $rows) = $self->_catch_up_note($c, $res->{output});
    $c->response->body(encode_json({
        success => 1,
        output  => $out,
        catch_up_summary => $summary,
        catch_up => $rows,
        error   => undef,
    }));
}

=head2 push_main

POST /admin/git/push_main
Human-driven push of main to origin (restores the deliberate GitHub push that
deploy.sh currently leaves disabled). Admin-only.

=cut

=head2 merge

POST /admin/git/merge (admin-gated git_merge)
General merge dispatcher for the dashboard Merge card. Params C<source> and
C<target> (one branch each). The server is the single source of truth for
direction safety:

  * Rejects source eq target.
  * main -> branch (source=main, target=branch):
      switch_branch(target), then merge_branch('main'). No test gate
      (we are updating a worktree, not main).
  * branch -> main (source=branch, target=main):
      - Guard: get_current_branch must eq source (the branch must be the
        active/checked-out one, mirroring PyCharm). Else error.
      - run_test_gate(source); block on failure.
      - switch to main (idempotent), then merge_branch(source).
  * On conflict -> { conflict=>1, output=>... } so the UI can offer Abort.
  * Returns { success, target, direction, conflict, error, output }.

All git goes through git_service (_run whitelist). Logged via log_with_details.

=cut

sub merge :Path('/admin/git/merge') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');
    # JSON endpoints must never answer an auth failure with a 302 redirect to
    # /user/login — the browser's fetch().json() would then throw
    # "JSON.parse: unexpected character at line 1 column 1" on the HTML login
    # page. Return a JSON 403 so the dashboard shows a readable message.
    unless ($self->admin_auth->check_admin_access($c, 'git_merge')) {
        $c->response->status(403);
        $c->response->body(encode_json({ success => 0, error => 'Administrator access required.' }));
        return;
    }
    unless ($c->request->method eq 'POST') {
        $c->response->body(encode_json({ success => 0, error => 'POST required' }));
        return;
    }

    my $source = $c->req->param('source') // '';
    my $target = $c->req->param('target') // '';

    # CSRF: a merge button is one click and it mutates a checkout. The admin
    # session alone does not prove the request came from our own page (a
    # cross-site form POST carries the cookie too), so require the per-session
    # token rendered onto the button. A stale page gets a readable reason.
    unless ($self->_merge_csrf_ok($c)) {
        $c->response->status(403);
        $c->response->body(encode_json({
            success => 0,
            error   => 'Merge token missing or expired - reload the page and click Merge again.',
        }));
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge',
            'merge: CSRF token missing or wrong');
        return;
    }

    unless ($source && $target) {
        $c->response->body(encode_json({ success => 0, error => 'Both source and target are required.' }));
        return;
    }
    if ($source eq $target) {
        $c->response->body(encode_json({ success => 0, error => 'Cannot merge a branch into itself.' }));
        return;
    }

    # The literal 'git' branch is reserved (collides with the command). The UI
    # should never offer it, but reject defensively — same guard as op=switch.
    if ($source eq 'git' || $target eq 'git') {
        $c->response->body(encode_json({ success => 0, error => "Branch 'git' is reserved and cannot be merged." }));
        return;
    }

    my $direction;
    my $res;

    # Both directions run INSIDE the branch's own worktree checkout:
    #   * A worktree branch is already checked out in its own worktree, so it
    #     cannot be checked out (switch_branch) in the main repo — git refuses
    #     ("already used by worktree"). The worktree checkout is already on the
    #     branch, so we run the merge there directly.
    #   * run_test_gate runs script/test_gate.sh in that same worktree, so the
    #     gate decision and the merge happen in the SAME tree (authoritative).
    my $wt_path = $self->git_service->worktree_checkout_path_for_branch($c, $target);

    if ($source eq 'main' && $target ne 'main') {
        $direction = 'main->branch';
        my $current = $self->get_current_branch($c) // '';
        # Prefer THIS checkout when we are already on the target (the 3d
        # worktree server). Do not require a worktree-list lookup, and never
        # treat the dropdown defaulting to main as the destination.
        my $dest = ($current eq $target)
            ? $self->git_service->repo_path($c)
            : $wt_path;
        unless (defined $dest && length $dest) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'git_merge',
                "main->branch: no checkout path for '$target'");
            $c->response->body(encode_json({
                success => 0,
                error   => "Branch '$target' is not checked out in any worktree; cannot merge main into it from the dashboard.",
            }));
            return;
        }
        # Fetch first, then use the service's guarded merge implementation. It
        # preflights MERGE_HEAD/unmerged index state before invoking git and
        # refuses a dirty tree (commit or stash first) instead of auto-stashing. The incoming
        # main range is not scanned here because that scan is both expensive
        # and wrong for files already present on main; the pre-merge hook still
        # blocks a newly introduced secret.
        my $fetch = $self->git_service->_run($c, 'fetch', 'origin', { repo => $dest });
        my $mr;
        if (!$fetch->{success}) {
            $mr = {
                success   => 0,
                output    => join("\n", grep { defined && length } $fetch->{output}, $fetch->{error}),
                error_msg => 'Could not fetch origin before updating the worktree.',
                reason    => 'fetch_failed',
                fix_hint  => 'Check the remote connection and repository state, then retry.',
            };
        }
        else {
            # The Git service owns preflight, stderr preservation, conflict
            # classification, and abort-safe recovery for this path too.
            $mr = $self->git_service->merge_branch($c, 'main', {
                repo              => $dest,
                autostash         => 0,   # 2026-11-19: never stash; refuse a dirty tree
                refuse_dirty      => 1,
                skip_secret_guard => 1,
            });
        }
        my $combined = join("\n", grep { defined && length }
            $fetch->{output}, $fetch->{error}, $mr->{output}, $mr->{error_msg});
        $res = {
            success   => $mr->{success} ? 1 : 0,
            output    => $combined,
            autostash => $mr->{autostash} ? 1 : 0,
            autostash_conflict => $mr->{autostash_conflict} ? 1 : 0,
            error_msg => $mr->{success} ? undef : $mr->{error_msg},
            reason    => $mr->{reason},
            fix_hint  => $mr->{fix_hint},
            uncommitted => $mr->{uncommitted} ? 1 : 0,
            conflict  => $mr->{conflict} ? 1 : 0,
            conflict_files => $mr->{conflict_files} || [],
            uncommitted_files => $mr->{uncommitted_files} || [],
        };
    }
    elsif ($source ne 'main' && $target eq 'main') {
        # branch -> main: merge the worktree branch's work into the main repo.
        #   - Gate: run the worktree test suite (authoritative for this branch).
        #   - Then merge the branch ref into the main repo (which is on 'main').
        #     We merge the branch by NAME, which is visible from the main repo
        #     (refs/heads/<branch>), so no worktree checkout is needed here.
        $direction = 'branch->main';
        my $main_repo = $self->git_service->main_repo_path($c);
        unless ($main_repo) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'git_merge',
                "merge: could not resolve primary repo for '$source' -> main");
            $c->response->body(encode_json({
                success => 0,
                error   => 'Could not resolve the primary repo (main checkout).',
            }));
            return;
        }
        my $gate = $self->git_service->run_test_gate($c, $source, $main_repo);
        unless ($gate->{success}) {
            my $msg = $gate->{error_msg}
                || "Test gate FAILED for '$source' — merge blocked. Fix tests in the worktree first.";
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge',
                "test gate FAILED for '$source' — merge blocked");
            $c->response->body(encode_json({
                success => 0,
                stale   => $gate->{stale} ? 1 : 0,
                error   => $msg,
                detail  => $gate->{output},
            }));
            return;
        }
        my $mr = $self->git_service->merge_branch($c, $source, { repo => $main_repo });
        $res = {
            success           => $mr->{success} ? 1 : 0,
            output            => $mr->{output} // '',
            error_msg         => $mr->{error_msg},
            conflict          => $mr->{conflict} ? 1 : 0,
            uncommitted       => $mr->{uncommitted} ? 1 : 0,
            reason            => $mr->{reason},
            fix_hint          => $mr->{fix_hint},
            conflict_files    => $mr->{conflict_files} || [],
            uncommitted_files => $mr->{uncommitted_files} || [],
            checkout_path     => $mr->{checkout_path},
            target_branch     => $mr->{target_branch},
        };
    }
    else {
        $c->response->body(encode_json({
            success => 0,
            error   => "Unsupported merge direction: source='$source', target='$target'.",
        }));
        return;
    }

    if (!$res->{success}) {
        my $level = ($res->{conflict} || $res->{uncommitted}
                     || ($res->{reason} // '') =~ /^(?:secret_guard|merge_in_progress|worktree_collision|missing_ref|autostash_conflict)$/)
            ? 'warn' : 'error';
        $self->logging->log_with_details($c, $level, __FILE__, __LINE__, 'git_merge',
            "merge failed direction=$direction source=$source target=$target"
            . " reason=" . ($res->{reason} // 'unknown')
            . " conflict=" . ($res->{conflict} ? 1 : 0)
            . " uncommitted=" . ($res->{uncommitted} ? 1 : 0)
            . " msg=" . ($res->{error_msg} // '')
            . " detail=" . substr($res->{output} // '', 0, 500));

        my $why = $res->{error_msg}
            // ($res->{conflict}
                ? "Merge conflict. Resolve, then retry (or abort)."
                : "Merge of '$source' into '$target' failed.");
        if ($res->{fix_hint} && CORE::index($why, $res->{fix_hint}) < 0) {
            $why .= "\n\nWhat to do: " . $res->{fix_hint};
        }

        $c->response->body(encode_json({
            success            => 0,
            conflict           => $res->{conflict} ? 1 : 0,
            uncommitted        => $res->{uncommitted} ? 1 : 0,
            reason             => $res->{reason},
            fix_hint           => $res->{fix_hint},
            target             => $target,
            direction          => $direction,
            conflict_files     => $res->{conflict_files} || [],
            uncommitted_files  => $res->{uncommitted_files} || [],
            checkout_path      => $res->{checkout_path},
            target_branch      => $res->{target_branch},
            error              => $why,
            output             => $res->{output},
            autostash          => $res->{autostash} ? 1 : 0,
            autostash_conflict => $res->{autostash_conflict} ? 1 : 0,
        }));
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__,
        'git_merge', "direction=$direction source=$source target=$target success=1");

    my $output = $res->{output};
    my $summary = '';
    my $rows = [];
    # Only when main actually moved. main->branch is a manual freshen of one
    # worktree; fanning out from there would hide a human merge inside an
    # automatic one. Never merge those branches back to main.
    if ($direction eq 'branch->main') {
        ($output, $summary, $rows) = $self->_catch_up_note($c, $output);
    }

    $c->response->body(encode_json({
        success   => 1,
        target    => $target,
        direction => $direction,
        conflict  => 0,
        autostash => $res->{autostash} ? 1 : 0,
        autostash_conflict => $res->{autostash_conflict} ? 1 : 0,
        error     => undef,
        output    => $output,
        catch_up_summary => $summary,
        catch_up  => $rows,
    }));
}

=head2 merge_abort

POST /admin/git/merge/abort (admin-gated git_merge)
Cancel a conflicted in-progress merge. Wraps git_service->merge_abort
(git merge --abort, flag already whitelisted in _run). Returns
{ success, output, error }.

=cut

sub merge_abort :Path('/admin/git/merge/abort') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');
    return unless $self->admin_auth->require_admin_access($c, 'git_merge');
    unless ($c->request->method eq 'POST') {
        $c->response->body(encode_json({ success => 0, error => 'POST required' }));
        return;
    }

    my $res = $self->git_service->merge_abort($c);
    $self->logging->log_with_details($c, $res->{success} ? 'info' : 'error', __FILE__, __LINE__,
        'git_merge_abort', "success=" . ($res->{success} // 0)
        . ' aborted=' . join(',', @{ $res->{aborted_repos} || [] }));

    $c->response->body(encode_json({
        success => $res->{success} ? 1 : 0,
        output  => $res->{output},
        error   => $res->{error_msg},
        message => $res->{success_msg},
        aborted_repos => $res->{aborted_repos} || [],
    }));
}

sub push_main :Path('/admin/git/push_main') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');
    return unless $self->admin_auth->require_admin_access($c, 'git_push');
    unless ($c->request->method eq 'POST') {
        $c->response->body(encode_json({ success => 0, error => 'POST required' }));
        return;
    }

    my $res = $self->git_service->push_main($c);
    $c->response->body(encode_json({
        success => $res->{success} ? 1 : 0,
        output  => $res->{output},
        error   => $res->{error_msg},
    }));
}

sub create_worktree :Path('/admin/git/create_worktree') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');
    return unless $self->admin_auth->require_admin_access($c, 'git_worktrees');
    unless ($c->request->method eq 'POST') {
        $c->response->body(encode_json({ success => 0, error => 'POST required' }));
        return;
    }

    my $p       = $c->req->params;
    my $branch  = $p->{branch}  // '';
    my $parent  = $p->{parent}  // 'main';
    my $label   = $p->{label}   // $branch;
    my $url     = $p->{url}     // '/planning/daily';

    unless ($branch) {
        $c->response->body(encode_json({ success => 0, error => 'branch is required' }));
        return;
    }

    my $res = $self->git_service->create_worktree($c, $branch,
        { parent => $parent, label => $label, url => $url });

    $self->logging->log_with_details($c, $res->{success} ? 'info' : 'error', __FILE__, __LINE__,
        'create_worktree', "branch='$branch' parent='$parent' port=" . ($res->{port} // '?') .
        ($res->{error} ? " error=$res->{error}" : ''));

    $c->response->body(encode_json({
        success => $res->{success} ? 1 : 0,
        branch  => $branch,
        port    => $res->{port},
        path    => $res->{path},
        cmd     => $res->{cmd},
        ($res->{error} ? (error => $res->{error}) : ()),
    }));
}

sub remove_worktree :Path('/admin/git/remove_worktree') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');
    return unless $self->admin_auth->require_admin_access($c, 'git_worktrees');
    unless ($c->request->method eq 'POST') {
        $c->response->body(encode_json({ success => 0, error => 'POST required' }));
        return;
    }

    my $p      = $c->req->params;
    my $branch = $p->{branch} // '';
    unless ($branch) {
        $c->response->body(encode_json({ success => 0, error => 'branch is required' }));
        return;
    }

    my $res = $self->git_service->remove_worktree($c, $branch);
    $self->logging->log_with_details($c, $res->{success} ? 'info' : 'error', __FILE__, __LINE__,
        'remove_worktree', "branch='$branch'" . ($res->{error} ? " error=$res->{error}" : ''));

    $c->response->body(encode_json({
        success => $res->{success} ? 1 : 0,
        branch  => $branch,
        ($res->{error} ? (error => $res->{error}) : ()),
    }));
}

__PACKAGE__->meta->make_immutable;

1;

=head1 AUTHOR

Development Team

=head1 COPYRIGHT

Copyright (c) 2025 Computer System Consulting

=cut
