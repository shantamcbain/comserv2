package Comserv::Util::Git;

use strict;
use warnings;
use Try::Tiny;
use IPC::Run3 ();
use JSON::MaybeXS;   # imports decode_json/encode_json
use Cwd ();
use File::Copy qw(copy);
use Fcntl qw(LOCK_EX);

use Comserv::Util::Logging;

=head1 NAME

Comserv::Util::Git - Git subsystem service layer

=head1 DESCRIPTION

Single home for all low-level git execution in Comserv2. Extracted from
Comserv::Controller::Admin::Git (Phase C of the Git Subsystem Refactor Plan).

Design properties:

=over

=item * B<No shell.> Every git invocation goes through L</_run>, which uses
C<IPC::Run3> with an explicit argument list. Shell metacharacters in a filename,
branch name, or commit message can never be interpreted.

=item * B<No chdir.> C<git -C $repo> is used instead of changing the process
working directory, so a persistent Twiggy/Starman worker's cwd is never corrupted
(fixes the class of bug behind the static-asset 404s).

=item * B<Whitelisted.> C<_run> rejects any subcommand not in the allowed set and
any C<-flag> argument not in that subcommand's allow-list. Anything user-supplied
is passed positionally, after C<--> where git supports it.

=item * B<Uniform return.> Every public method returns
C<< { success => 0|1, exit_code => N, output => $stdout, error => $stderr, data => {...} } >>.
Methods never die on git failure (they die only on programmer error).

=back

Logging uses the standard helper; all public methods therefore take C<$c>.

=cut

# Allowed git subcommands. Anything else is refused by _run.
my %ALLOWED_SUBCMD = map { $_ => 1 } qw(
    status log rev-parse rev-list branch diff fetch pull push ls-files
    add commit stash checkout show restore rm merge worktree apply merge-tree
);

# Per-subcommand allow-list of flags (leading '-'). User values are NEVER flags.
my %ALLOWED_FLAGS = (
    status   => { map { $_ => 1 } qw(--porcelain --short -s --no-color) },
    log      => { map { $_ => 1 } qw(--oneline --no-color --stat -n --format --date) },
    'rev-parse' => { map { $_ => 1 } qw(--abbrev-ref --symbolic-full-name --short --verify --quiet --show-prefix --show-toplevel --git-common-dir) },
    'rev-list'  => { map { $_ => 1 } qw(--left-right --count) },
    branch   => { map { $_ => 1 } qw(-r -a -D -d --list --show-current --no-color --format) },
    diff     => { map { $_ => 1 } qw(--cached --stat --no-color --name-only -U --unified --no-index) },
    fetch    => { map { $_ => 1 } qw(--prune) },
    pull     => { map { $_ => 1 } qw(--ff-only) },
    push     => { map { $_ => 1 } qw(--set-upstream -u --delete) },
    'ls-files' => { map { $_ => 1 } qw(--error-unmatch --others --exclude-standard) },
    # -f is allowed for add ONLY because the dashboard stages paths it has already
    # validated against `git status --porcelain`. A tracked file can become matched
    # by a later .gitignore rule (e.g. data/ai_trials/*.state.json), and `git add`
    # then refuses it with "paths are ignored ... use -f" even though it is tracked.
    # Ignored UNTRACKED files never appear in porcelain, so -f cannot stage anything
    # the operator did not see and tick.
    add      => { map { $_ => 1 } qw(-f) },
    # --no-edit finishes a merge after runtime trial conflicts were dropped.
    commit   => { map { $_ => 1 } qw(-m --amend --no-edit) },
    stash    => { map { $_ => 1 } qw(push pop drop list -m) },
    checkout => { map { $_ => 1 } qw(-b) },
    show     => { map { $_ => 1 } qw(--no-color) },
    restore  => { map { $_ => 1 } qw(--staged) },
    rm       => { map { $_ => 1 } qw(--cached -r) },
    # Merge is human-gated (admin-only in the controller). Allowed flags keep it safe:
    # --no-ff (always create a merge commit when landing ON main), --no-commit
    # (review then commit), --abort (cancel a conflicted merge), --squash
    # (optional single-commit merge), --autostash (stash uncommitted WIP before
    # the merge and reapply it after — keeps the stash entry if reapplying
    # conflicts, so WIP is never lost).
    # --ff-only is ONLY for catch_up_registered_worktrees (main into a branch
    # that has no commits of its own). Never use it to land a branch on main,
    # and never pair it with --no-ff — that pairing is the ping-pong loop.
    merge    => { map { $_ => 1 } qw(--no-ff --no-commit --abort --squash --autostash --ff-only --no-edit) },
    # --no-edit: update_all_from_main only (never opens an editor in a web request).
    # Worktree is used by the isolation primitive (create_worktree / remove_worktree):
    # allow add, remove (with --force to clear a dirty checkout), list, prune.
    worktree => { map { $_ => 1 } qw(add remove list prune --porcelain --force) },
    apply    => { map { $_ => 1 } qw(--check) },
    # merge-tree: read-only merge preview for update_all_from_main (writes objects, never the worktree or refs).
    'merge-tree' => { map { $_ => 1 } qw(--write-tree --name-only --no-messages) },
);

sub new {
    my ($class, %args) = @_;
    my $self = {
        logging => $args{logging} || Comserv::Util::Logging->instance,
    };
    return bless $self, $class;
}

sub logging { $_[0]->{logging} }

=head2 repo_path($c)

Resolve the git repository root. Order: app config C<git_repo_path>, then
C<$ENV{COMSERV_GIT_REPO}>, then one level above the Catalyst app dir. Returns
undef if nothing resolves.

=cut

sub repo_path {
    my ($self, $c) = @_;
    my $path;
    $path = $c->config->{git_repo_path} if $c && $c->config->{git_repo_path};
    $path ||= $ENV{COMSERV_GIT_REPO};
    $path ||= $c->path_to('..')->stringify if $c;
    return $path;
}

=head2 main_repo_path($c)

Resolve the PRIMARY checkout — the working tree where C<main> is actually
checked out — so operations that mutate C<main> (merge_to_main) run there
instead of in a feature worktree.

A linked worktree cannot check out C<main> (git refuses: "already checked
out at <primary>"), and C<git merge --no-ff E<lt>branchE<gt>> inside the
feature worktree merges the branch into itself ("Already up to date").
We derive the primary from C<git rev-parse --git-common-dir> (shared
object db of a linked worktree) and fall back to L</repo_path>. Porcelain
C<git worktree list> is not used here: it can drop the path line after a
branch rename.

=cut

sub main_repo_path {
    my ($self, $c) = @_;
    my $repo = $self->repo_path($c);
    unless (defined $repo && length $repo) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'git_merge',
            'main_repo_path: could not resolve repo_path (no repo)');
        return undef;
    }
    my $r = $self->_run($c, 'rev-parse', '--git-common-dir');
    my $common = $r->{output} // '';
    $common =~ s/\s+\z//;
    if ($r->{success} && length $common) {
        $common = "$repo/$common" unless $common =~ m{^/};
        $common =~ s{/\.git\z}{};
        return $common if $common && -d $common;
    }
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge',
        'main_repo_path: git-common-dir failed; falling back to repo_path');
    return $repo;
}

=head2 worktree_checkout_dir($c, $branch)

Resolve the Catalyst app dir of the worktree that has C<$branch> checked
out. Uses the directory-scan resolver (robust when porcelain metadata is
stale after a rename). Returns undef if the branch has no worktree.

=cut

sub worktree_checkout_dir {
    my ($self, $c, $branch) = @_;
    return undef unless $branch && $branch ne 'main';
    my $git_root = $self->worktree_checkout_path_for_branch($c, $branch);
    unless ($git_root) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'test_gate',
            "worktree_checkout_dir: no checkout found for branch '$branch'");
        return undef;
    }
    return -d "$git_root/Comserv" ? "$git_root/Comserv" : $git_root;
}

=head2 resolve_target($c, $target)

Map a dashboard "target" selector to where git should actually run.

  target                 meaning
  -----                 -------
  '' / 'local'          run git on THIS app host (the default, legacy behavior)
  'workstation'         SSH into the dev workstation and run git there
  'production1'..       SSH into that monitored host and run git there

For a non-local target we need (a) the SSH destination and (b) the path to the
git repo ON that host. Both come from the TARGET_HOSTS table below, which is the
single source of truth for "which repo lives where". Add entries there to make
more hosts targetable.

Returns a hashref:
  { mode => 'local'|'ssh', repo => $path, host => $ip, user => $ssh_user,
    port => $port, label => $human }

Local mode returns mode 'local' and the normal repo_path(). SSH mode returns the
remote repo path and connection details. An unknown target returns C<{error}> and
no repo. Callers must refuse it. It never falls back to the Comserv checkout.

=cut

# repo_path ON each host + its SSH coordinates. Edit here to add a targetable host.
my %TARGET_HOSTS = (
    workstation => {
        label => 'Workstation (dev box)',
        host  => '192.168.1.199',
        user  => 'shanta',
        port  => 22,
        repo  => '/home/shanta/PycharmProjects/comserv2',
    },
    production1 => {
        label => 'Production 1',
        host  => '192.168.1.126',
        user  => 'ubuntu',
        port  => 22,
        repo  => '/home/shanta/PycharmProjects/comserv2',
    },
);

# A registered repo that is NOT a Comserv worktree. Key match is
# case-insensitive because resolve_target lowercases the selector value.
# Path comes from the merged shared registry plus any per-checkout
# worktrees.json entry — never from the browser.
sub external_repo {
    my ($self, $key) = @_;
    return undef unless defined $key && length $key;
    my $ext = eval { _merged_external_repos() } || {};
    return undef unless ref $ext eq 'HASH';
    for my $k (keys %$ext) {
        next unless lc($k) eq lc($key);
        my $spec = $ext->{$k};
        next unless ref $spec eq 'HASH';
        return {
            key         => lc($k),
            label       => $spec->{label} || $k,
            repo        => $spec->{repo} || '',
            hermes_port => int($spec->{hermes_port} || 0),
        };
    }
    return undef;
}

sub resolve_target {
    my ($self, $c, $target) = @_;
    $target = '' unless defined $target;
    $target = lc($target);

    # local / default
    return {
        mode  => 'local',
        repo  => $self->repo_path($c),
        host  => '', user => '', port => 22,
        label => 'Local (this app host)',
    } if $target eq '' || $target eq 'local';

    my $spec = $TARGET_HOSTS{$target}   # exact alias
            || $TARGET_HOSTS{lc $target}
            || undef;

    # also accept a raw IP if it matches a declared host
    unless ($spec) {
        for my $k (keys %TARGET_HOSTS) {
            if (($TARGET_HOSTS{$k}{host} // '') eq $target) {
                $spec = $TARGET_HOSTS{$k};
                $target = $k;
                last;
            }
        }
    }

    unless ($spec) {
        my $ext = $self->external_repo($target);
        if ($ext) {
            my $repo = $ext->{repo} || '';
            unless ($repo =~ m{^/} && -e "$repo/.git") {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_target',
                    "External repo '$ext->{key}' path missing or not a git checkout: $repo");
                return {
                    mode     => 'local',
                    repo     => undef,
                    host     => '', user => '', port => 22,
                    label    => $ext->{label},
                    key      => $ext->{key},
                    external => 1,
                    publish  => 0,
                    error    => 'external repo path missing',
                };
            }
            return {
                mode     => 'local',
                repo     => $repo,
                host     => '', user => '', port => 22,
                label    => $ext->{label},
                key      => $ext->{key},
                external => 1,
                publish  => 1,
            };
        }
        # UNKNOWN TARGET FAILS CLOSED. This used to fall back to the local repo, so
        # /admin/git?target=<typo-or-lost-registry-key> quietly showed -- and committed
        # to -- the Comserv checkout while the URL claimed another repo. An empty
        # an empty or stale `external_repos` in worktrees.json (that file is gitignored
        # and hand-edited) or a missing shared registry entry is the usual cause. Return
        # a target with NO repo so every op fails with this reason instead.
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'git_target',
            "Unknown git target '$target' — no %TARGET_HOSTS entry and no matching "
          . "external_repos key in the shared registry or root/config/worktrees.json; "
          . "refusing to fall back to the local repo");
        return {
            mode  => 'unknown',
            repo  => undef,
            host  => '', user => '', port => 22,
            label => "Unknown target '$target'",
            key   => $target,
            error => "Unknown git target '$target': register it under external_repos in "
                   . "~/.comserv/config/external_repos.json or root/config/worktrees.json "
                   . "(label, repo, hermes_port) or add a host row.",
        };
    }

    return {
        mode  => 'ssh',
        repo  => $spec->{repo},
        host  => $spec->{host},
        user  => $spec->{user},
        port  => $spec->{port} || 22,
        label => $spec->{label} // $target,
        key   => $target,
    };
}

=head2 list_targets($c)

The options for the dashboard target selector. Always includes Local first.

=cut

sub list_targets {
    my ($self, $c) = @_;
    my @out = ({ key => 'local', label => 'Local (this app host)' });
    for my $k (sort keys %TARGET_HOSTS) {
        push @out, { key => $k, label => $TARGET_HOSTS{$k}{label} // $k };
    }
    my $ext = eval { _merged_external_repos() } || {};
    if (ref $ext eq 'HASH') {
        for my $k (sort keys %$ext) {
            my $spec = $ext->{$k};
            next unless ref $spec eq 'HASH';
            push @out, {
                key   => lc($k),
                label => ($spec->{label} || $k) . ' (external repo)',
            };
        }
    }
    return \@out;
}

=head2 _ssh_exec_git($c, $tinfo, @argv)

Run a (whitelisted) git argv on a remote host via sshpass + ssh. Each argv
element is single-shell-quoted so filenames/branches/commit messages with spaces
or metacharacters are passed verbatim. Returns the same uniform hash as _run.

Requires the shared credentials file (~/.comserv/secrets/ssh_credentials.json)
to carry the SSH password for the destination. If absent, the call fails closed
with a clear error (no command is sent).

=cut

sub _ssh_exec_git {
    my ($self, $c, $tinfo, @argv) = @_;

    my $result = { success => 0, exit_code => -1, output => '', error => '', data => {} };

    my $creds_path = "$ENV{HOME}/.comserv/secrets/ssh_credentials.json";
    $creds_path = '/home/shanta/.comserv/secrets/ssh_credentials.json' unless $ENV{HOME};
    unless (-f $creds_path) {
        $result->{error} = "SSH credentials file not found ($creds_path). Cannot reach $tinfo->{host}.";
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_ssh', $result->{error});
        return $result;
    }
    open my $cf, '<', $creds_path or do {
        $result->{error} = "Cannot open SSH credentials file: $!";
        return $result;
    };
    local $/;
    my $json = <$cf>;
    close $cf;
    my $creds = eval { decode_json($json) };
    my $password = $creds && ref $creds eq 'HASH' ? ($creds->{ssh_password} // '') : '';
    unless (length $password) {
        $result->{error} = "No ssh_password in credentials file for $tinfo->{host}. Save credentials via Test Connection first.";
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_ssh', $result->{error});
        return $result;
    }

    # Build the git command and embed it in a single shell-quoted token on the
    # remote. We wrap the WHOLE command in one layer of single quotes on the
    # remote, which preserves spaces in filenames/branches/messages automatically;
    # the only escaping needed is for embedded single quotes (e.g. in a commit
    # message). This avoids the nested-quoting trap of quoting each argv element.
    my $remote_cmd = 'git -C ' . $tinfo->{repo} . ' ' . join(' ', @argv);
    my $esc = q{'\''};   # literal 4 chars: ' \ ' '  (the shell single-quote escape)
    $remote_cmd =~ s/'/$esc/g;

    local $ENV{SSHPASS} = $password;
    my $ssh = "sshpass -e ssh -p $tinfo->{port} -o ConnectTimeout=10 "
            . "-o StrictHostKeyChecking=no $tinfo->{user}\@$tinfo->{host} "
            . "'$remote_cmd' 2>&1";
    my $out = `$ssh`;
    my $code = $? >> 8;

    $result->{exit_code} = $code;
    $result->{output}    = defined $out ? $out : '';
    $result->{success}   = ($code == 0) ? 1 : 0;
    # Name the host AND the remote repo: several targets share a host, and a
    # bare "ssh host git merge ... failed" cannot be placed either.
    my $where = $self->_log_where($tinfo, $tinfo->{repo}, 0);
    $self->logging->log_with_details($c, $result->{success} ? 'info' : 'error',
        __FILE__, __LINE__, 'git_ssh',
        "[$where] ssh $tinfo->{host} git " . join(' ', @argv) . " -> exit=$code");
    return $result;
}

=head2 _checkout_branch($repo)

Best-effort branch name of the checkout at C<$repo>, for log context only.
Returns 'detached' on a detached HEAD, 'unknown' when the path is not a git
checkout. Never dies and never logs — it must be safe to call from the failure
path of another git command.

=cut

sub _checkout_branch {
    my ($self, $repo) = @_;
    return 'unknown' unless defined $repo && length $repo && -e "$repo/.git";
    my ($out, $err) = ('', '');
    eval { IPC::Run3::run3([ 'git', '-C', $repo, 'rev-parse', '--abbrev-ref', 'HEAD' ], \undef, \$out, \$err); 1 }
        or return 'unknown';
    my $b = $out // '';
    $b =~ s/\s+\z//;
    return 'detached' if !length $b || $b eq 'HEAD';
    return $b;
}

=head2 _log_where($tinfo, $repo, $resolve_branch)

Short "which checkout" tag prefixed to every C<git_run>/C<git_ssh> log line, so
a failure in the log says WHICH branch/worktree/repo it happened in instead of
four indistinguishable "git merge ... failed" rows (that ambiguity is exactly
what made a dirty-worktree refusal unreadable in the health panel, 2026-11-04).

Local: C<branch=git-dev worktree=git repo=/home/x/.comserv/worktrees/git/Comserv>
Remote: C<host=workstation(192.168.1.20) user=shanta repo=/path/on/that/host>
C<worktree=> is only added when the repo lives under a worktrees base dir.
C<$resolve_branch> is false for successful commands: the extra C<rev-parse> is
only worth running when something actually went wrong.

=cut

sub _log_where {
    my ($self, $tinfo, $repo, $resolve_branch) = @_;
    $tinfo //= {};
    $repo  //= '';
    if (($tinfo->{mode} // 'local') eq 'ssh') {
        return sprintf('host=%s(%s) user=%s repo=%s',
            ($tinfo->{label} // 'remote'), ($tinfo->{host} // '?'),
            ($tinfo->{user} // '?'), $repo);
    }
    my @parts;
    push @parts, 'branch=' . $self->_checkout_branch($repo) if $resolve_branch;
    if ($repo =~ m{/worktrees/([^/]+)/[^/]+\z}) { push @parts, "worktree=$1"; }
    push @parts, "repo=$repo";
    return join(' ', @parts);
}

=head2 _run($c, @argv, \%opts)

The one command runner. C<@argv> is the git subcommand plus its arguments (no
'git', no '-C', no shell). Enforces the whitelist, runs via IPC::Run3 with
C<git -C $repo>, captures stdout+stderr separately, and returns the uniform hash.

C<%opts> may carry a C<target> key (dashboard "run git on host X" selector).
With no target (or 'local') the command runs on this app host. With a remote
target the whitelisted argv is sent over SSH to that host and run against the
repo path declared for it (see L</resolve_target>). Every public method in this
class passes its C<$c>-level target through, so the entire subsystem is
target-aware from a single choke point.

=cut

sub _run {
    my ($self, $c, @argv) = @_;

    # opts may be the last positional (hashref) for readability
    my %opts;
    if (@argv && ref $argv[-1] eq 'HASH') {
        %opts = %{ pop @argv };
    }

    my $result = { success => 0, exit_code => -1, output => '', error => '', data => {} };

    my $tinfo;
    if ($opts{repo}) {
        # Explicit repository path override (local mode). Used when the caller
        # needs git to run inside a specific checkout (e.g. a branch worktree)
        # rather than the resolved default repo. Bypasses resolve_target but
        # still goes through the same argv whitelist below.
        $tinfo = { mode => 'local', repo => $opts{repo}, host => '', user => '', port => 22, label => 'explicit' };
    }
    else {
        $tinfo = $self->resolve_target($c, $opts{target});
    }

    # If the caller didn't pass an explicit target, honor the one bound for this
    # request (set once by _bind_target from the dashboard's target selector).
    # This lets the whole subsystem route to a remote host with a single line of
    # controller code rather than threading target through every public method.
    # ONLY the stashed binding counts: a raw `target` request param is a BRANCH on
    # some endpoints (POST /admin/git/merge uses source=main&target=<branch>), and
    # reading it here resolved a branch name as a host target. With unknown targets
    # now failing closed that would turn every merge into "repository path could not
    # be resolved"; before it silently fell back to local. _bind_target is the one
    # and only binding point.
    unless ($opts{target} || $opts{repo}) {
        my $req_target = $c->stash->{git_target};
        $tinfo = $self->resolve_target($c, $req_target) if defined $req_target;
    }

    # An unresolvable target must never run git anywhere: report the reason and stop.
    if (my $terr = $tinfo->{error}) {
        $result->{error} = $terr;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'git_run',
            "target error: $terr (refused '" . ($argv[0] // '') . "')");
        return $result;
    }

    if ($tinfo->{mode} eq 'ssh') {
        # Re-validate argv through the same whitelist on the way out, then ship.
        my $subcmd = $argv[0] // '';
        unless ($ALLOWED_SUBCMD{$subcmd}) {
            $result->{error} = "Refused: '$subcmd' is not an allowed git subcommand";
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_run',
                $result->{error});
            return $result;
        }
        return $self->_ssh_exec_git($c, $tinfo, @argv);
    }

    my $repo = $tinfo->{repo};
    unless (defined $repo && length $repo) {
        $result->{error} = 'Repository path could not be resolved';
        return $result;
    }

    # Prod Docker images are code-only (no .git). Root::auto used to call
    # current_branch_and_commit on every request; git then exited 128 with
    # empty output and we logged ERROR → 10k+ audit todos per bot probe.
    # Worktrees have .git as a *file* pointing at the main repo; -e covers both.
    # Caller (get_current_branch) treats success=0 as 'unknown'; no log here —
    # this is the expected baked-image state, not a failure. (Audit trail:
    # a real git failure after this check still logs below.)
    unless (-e "$repo/.git") {
        $result->{error} = 'Not a git checkout';
        return $result;
    }

    my $subcmd = $argv[0] // '';
    unless ($ALLOWED_SUBCMD{$subcmd}) {
        $result->{error} = "Refused: '$subcmd' is not an allowed git subcommand";
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_run',
            $result->{error});
        return $result;
    }

    # Reject any -flag not explicitly allowed for this subcommand. A '--' marker
    # ends flag scanning: everything after it is a positional argument.
    my $flags_ok = $ALLOWED_FLAGS{$subcmd} || {};
    my $after_ddash = 0;
    for my $i (1 .. $#argv) {
        my $a = $argv[$i];
        next unless defined $a;
        if ($a eq '--') { $after_ddash = 1; next; }
        next if $after_ddash;
        if ($a =~ /^-/) {
            # git log accepts a bare numeric count like "-10" (shorthand for -n 10).
            next if $subcmd eq 'log' && $a =~ /^-\d+$/;
            # allow "-n5" style joined value for log
            (my $base = $a) =~ s/^(-\w|--[a-z-]+).*$/$1/;
            unless ($flags_ok->{$a} || $flags_ok->{$base}) {
                $result->{error} = "Refused: flag '$a' is not allowed for git $subcmd";
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_run',
                    $result->{error});
                return $result;
            }
        }
    }

    my ($out, $err) = ('', '');
    my $ran = try {
        IPC::Run3::run3([ 'git', '-C', $repo, @argv ], \undef, \$out, \$err);
        1;
    } catch {
        $result->{error} = "git execution failed: $_";
        0;
    };
    return $result unless $ran;

    my $code = $? >> 8;
    $result->{exit_code} = $code;
    $result->{output}    = defined $out ? $out : '';
    $result->{error}     = defined $err ? $err : '';
    # aikido-local-scanner prints this alone on stderr for a CLEAN commit scan.
    # It is not a failure. Strip it only when it is the entire stderr of a
    # commit, so other commands and mixed hook messages are left intact.
    if ($subcmd eq 'commit' && $result->{error} =~ /\A\s*No secrets detected in staged files\.?\s*\z/) {
        $result->{error} = '';
    }
    $result->{success}   = ($code == 0) ? 1 : 0;

    # Log level: a non-zero exit is usually an error, but some expected/graceful
    # conditions legitimately exit non-zero and are handled by the caller:
    #   * `rev-parse --abbrev-ref --symbolic-full-name @{u}` exits 128 with
    #     "fatal: no upstream configured for branch '...'" when a branch simply
    #     has no tracking branch. get_tracking_info() treats that as
    #     upstream => undef (a normal dashboard state), so logging it as ERROR
    #     just creates noise / false error-audit todos. Demote such known-benign
    #     "no upstream" results to info so real failures still stand out.
    #   * The same is true for `rev-list --left-right --count @{u}...HEAD`.
    # Detect this structurally (the argv asks about @{u}) as well as by message
    # text, because git's wording varies by version/locale and a text-only match
    # silently stops working after a git upgrade.
    my $combined   = ($result->{output} // '') . "\n" . ($result->{error} // '');
    my $asks_upstream = grep { defined $_ && /\@\{u(pstream)?\}/ } @argv;
    # Linked worktrees cannot check out a branch already used elsewhere
    # (typical: `git checkout main` from planning/aisystem → exit 128,
    # "already used by worktree"). Callers must refuse first; if one still
    # hits git, do not spawn an ERROR audit todo — the refusal is expected.
    my $checkout_collision = ($subcmd eq 'checkout')
        && $combined =~ /already used by worktree|already checked out/i;
    # `git branch --show-current` exits 128 with empty stdout when there is no
    # HEAD / no checkout (detached missing, empty repo, or image without git
    # metadata that somehow still ran). get_current_branch() already maps that
    # to 'unknown'. Logging it as ERROR flooded the audit panel.
    my $show_current_empty = ($subcmd eq 'branch')
        && (grep { defined $_ && $_ eq '--show-current' } @argv)
        && $code == 128
        && (($result->{output} // '') =~ /^\s*$/);
    # pre-merge-commit / secret_guard.sh refusal. Expected policy block, not a
    # git failure. Logging it as ERROR spawned audit todos whose only text was
    # "Created autostash" because the BLOCKED lines are on stderr.
    my $secret_guard_block = $combined =~ /secret-guard:|junk-guard:|pre-merge-commit:|^\s*BLOCKED:/m;
    # catch_up uses --ff-only and already records a refusal as a skipped/failed
    # row. "Not possible to fast-forward" is that refusal, not a broken git.
    my $ff_only_refused = ($subcmd eq 'merge')
        && (grep { defined $_ && $_ eq '--ff-only' } @argv)
        && $combined =~ /Not possible to fast-forward|unable to fast-forward/i;
    # A merge CONFLICT is an expected, user-resolvable outcome. merge_branch()
    # already classifies it (reason=conflict, conflict_files, fix_hint) and logs
    # at 'warn'; _run double-logged the same command at ERROR, which spawned the
    # git_run audit todos of 2026-10-31/11-01 (2646/2647) purely as noise.
    # Keep 'warn' so the merge is still visible in the log, not an audit todo.
    my $merge_conflict = ($subcmd eq 'merge')
        && $combined =~ /CONFLICT|Automatic merge failed/i;
    # A merge refused because THIS checkout has uncommitted edits to files the
    # merge would touch. Expected and already classified by the caller
    # (update_all_from_main -> skipped_local_changes, merge_branch -> uncommitted*),
    # and the branch is named in the log prefix. Logging it at ERROR put four
    # indistinguishable rows in the health panel for worktrees that needed a
    # commit, not a git fix (2026-11-04). 'warn' keeps it visible in the log/DB
    # without spawning an error-audit todo for a normal dirty worktree.
    my $merge_local_changes = ($subcmd eq 'merge')
        && $combined =~ /would be overwritten by merge|Please commit your changes or stash them before you merge/i;
    # `git merge --abort` exits 128 with "There is no merge to abort
    # (MERGE_HEAD missing)" on some git versions when there is nothing to undo.
    # merge_abort() is deliberately idempotent, so this is not a failure.
    my $abort_noop = ($subcmd eq 'merge')
        && (grep { defined $_ && $_ eq '--abort' } @argv)
        && $combined =~ /There is no merge to abort|MERGE_HEAD missing/i;
    # `git commit -- <path>` with that file still in the worktree is a no-op
    # ("no changes added to commit", exit 1). The caller classifies it. Do not
    # spawn an error-audit todo for a commit that recorded nothing.
    my $commit_noop = ($subcmd eq 'commit')
        && $combined =~ /no changes added to commit|nothing to commit|nothing added to commit/i;
    # `rev-parse --verify --quiet <ref>` is an EXISTENCE PROBE: "the ref is not
    # there" is signalled by exit 1 with empty stdout AND empty stderr. Callers
    # (get_available_branches, catch_up) already branch on that. Logging the
    # answer "no" as ERROR spawned audit todo 2650 every time a worktree asked
    # about an origin branch it had never fetched. An exit that carries a
    # message (e.g. "fatal: not a git repository") still logs at error.
    my $ref_probe_absent = ($subcmd eq 'rev-parse')
        && (grep { defined $_ && $_ eq '--verify' } @argv)
        && $code == 1
        && (($result->{output} // '') =~ /^\s*$/)
        && (($result->{error}  // '') =~ /^\s*$/);
    # `merge-tree --write-tree` exits 1 to say "this merge would conflict". That is
    # the answer update_all_from_main asked for (row skipped_conflict), not a failure.
    my $merge_tree_conflict = ($subcmd eq 'merge-tree') && $code == 1;
    my $benign   = !$result->{success}
                && ( $asks_upstream
                  || $merge_tree_conflict
                  || $checkout_collision
                  || $show_current_empty
                  || $secret_guard_block
                  || $ff_only_refused
                  || $merge_conflict
                  || $abort_noop
                  || $ref_probe_absent
                  || $combined =~ /no upstream configured|does not have an upstream|no such branch/i );
    my $level    = $result->{success}       ? 'info'
                 : $secret_guard_block      ? 'warn'
                 : $ff_only_refused         ? 'warn'
                 : $merge_conflict          ? 'warn'
                 : $merge_local_changes     ? 'warn'
                 : $commit_noop             ? 'warn'
                 : $benign                  ? 'info'
                 :                            'error';
    my $shown = ($result->{output} // '');
    $shown .= "\n" . $result->{error} if length($result->{error} // '');
    # Name the checkout on every line. Without it, "git merge --no-ff --no-edit
    # main -> exit=2" is identical for every worktree being bulk-updated, so the
    # log/health panel cannot say which branch is dirty.
    my $where = $self->_log_where($tinfo, $repo, $result->{success} ? 0 : 1);
    $self->logging->log_with_details($c, $level, __FILE__, __LINE__, 'git_run',
        "[$where] git " . join(' ', @argv) . " -> exit=$code out=" . substr($shown, 0, 500));

    return $result;
}

# ---------------------------------------------------------------------------
# Read-only helpers
# ---------------------------------------------------------------------------

=head2 get_current_branch($c)

Returns the current branch name, or 'unknown'.

=cut

sub get_current_branch {
    my ($self, $c) = @_;
    my $r = $self->_run($c, 'branch', '--show-current');
    my $branch = $r->{output};
    chomp $branch if defined $branch;
    return ($r->{success} && length $branch) ? $branch : 'unknown';
}

=head2 current_branch_and_commit($c)

Returns a hashref C<{ branch => $branch, commit => $short_sha }> for the
LIVE checkout of the resolved repo. Unlike the build-time stamp in
C<version.json>, this always reflects the branch/worktree the app is actually
running from, so the global header can't lie about which branch a developer is
on. Returns C<undef> on any failure so callers can fall back to the build stamp.

=cut

sub current_branch_and_commit {
    my ($self, $c) = @_;
    my $branch = $self->get_current_branch($c);
    return undef if !defined $branch || $branch eq '' || $branch eq 'unknown';

    my $r = $self->_run($c, 'rev-parse', '--short', 'HEAD');
    my $commit = $r->{success} ? $r->{output} : '';
    chomp $commit if defined $commit;
    $commit = '' unless defined $commit;

    return { branch => $branch, commit => $commit };
}

=head2 get_available_branches($c)

Fetch and return an arrayref of remote branch names (origin/*), main first,
master/HEAD excluded. Falls back to ['main'].

=cut

sub get_available_branches {
    my ($self, $c) = @_;

    $self->_run($c, 'fetch', 'origin');
    my $r = $self->_run($c, 'branch', '-r', '--no-color');

    my @branches;
    my %excluded = (master => 1, master2 => 1, HEAD => 1);
    for my $line (split /\n/, $r->{output}) {
        $line =~ s/^\s+|\s+$//g;
        $line =~ s/\x1b\[[0-9;]*m//g;
        if ($line =~ m{^origin/(.+)$}) {
            my $name = $1;
            next if $excluded{$name} || $name =~ /^HEAD\s*->/;
            push @branches, $name;
        }
    }

    @branches = sort {
        return -1 if $a eq 'main' && $b ne 'main';
        return  1 if $b eq 'main' && $a ne 'main';
        return $a cmp $b;
    } @branches;

    @branches = ('main') unless @branches;
    return \@branches;
}

=head2 get_local_branches($c)

Arrayref of local branch names (current-branch asterisk stripped).

=cut

sub get_local_branches {
    my ($self, $c) = @_;
    my $r = $self->_run($c, 'branch', '--no-color');
    my @branches;
    for my $line (split /\n/, $r->{output}) {
        $line =~ s/^\s*\*?\s*//;
        $line =~ s/^\s+|\s+$//g;
        $line =~ s/\x1b\[[0-9;]*m//g;
        next if !$line || $line =~ /^\(.*\)$/;
        # 'git' is a reserved word (it collides with the git command itself) and
        # can never be checked out or merged — skip it everywhere so it can't be
        # offered in the UI or validated as a real branch.
        next if $line eq 'git';
        push @branches, $line;
    }
    return \@branches;
}

=head2 get_branch_details($c)

Rich per-branch metadata for the dashboard branch card. Uses a single
C<git for-each-ref> so it's one cheap call regardless of branch count.

Returns an arrayref of hashrefs, current branch first, each:
  { name, is_current, last_commit_date (YYYY-MM-DD), last_commit_relative,
    last_commit_subject, upstream (or ''), removable (0 for protected/current) }

=cut

sub get_branch_details {
    my ($self, $c) = @_;

    my $current = $self->get_current_branch($c);
    my %protected = (main => 1, master => 1, Production => 1);

    # Field-separated, one line per branch. %(committerdate:short) = YYYY-MM-DD.
    my $fmt = '%(refname:short)%09%(committerdate:short)%09%(committerdate:relative)%09%(upstream:short)%09%(contents:subject)';
    my $r = $self->_run($c, 'branch', '--no-color', '--format', $fmt);

    my @rows;
    for my $line (split /\n/, $r->{output}) {
        next unless length $line;
        my ($name, $date, $rel, $upstream, $subject) = split /\t/, $line, 5;
        next unless defined $name && length $name;
        my $is_current = ($name eq $current) ? 1 : 0;
        push @rows, {
            name                 => $name,
            is_current           => $is_current,
            last_commit_date     => $date    // '',
            last_commit_relative => $rel     // '',
            last_commit_subject  => $subject // '',
            upstream             => $upstream // '',
            removable            => ($is_current || $protected{$name}) ? 0 : 1,
        };
    }

    # Current branch first, then most-recently-committed.
    @rows = sort {
        $b->{is_current} <=> $a->{is_current}
            || ($b->{last_commit_date} cmp $a->{last_commit_date})
    } @rows;

    return \@rows;
}

=head2 get_recent_commits($c, $count)

Arrayref of { hash, message } for the last $count (default 10) commits.

=cut

sub get_recent_commits {
    my ($self, $c, $count) = @_;
    $count = 10 unless $count && $count =~ /^\d+$/;
    my $r = $self->_run($c, 'log', '--oneline', "-$count");
    my $commits = [];
    return $commits unless $r->{success};
    for my $line (split /\n/, $r->{output}) {
        if ($line =~ /^([a-f0-9]+)\s+(.+)$/) {
            push @$commits, { hash => $1, message => $2 };
        }
    }
    return $commits;
}

=head2 get_git_stash_list($c)

Arrayref of { ref, index, message }.

=cut

sub get_git_stash_list {
    my ($self, $c, $opts) = @_;
    my $r = $self->_run($c, 'stash', 'list');
    my $stashes = [];
    return $stashes unless $r->{success};
    for my $line (split /\n/, $r->{output}) {
        if ($line =~ /^(stash\@\{(\d+)\}):\s*(.+)$/) {
            my ($ref, $idx, $msg) = ($1, $2, $3);
            my ($sb) = $msg =~ /^(?:WIP on|On) ([^:]+):/;
            push @$stashes, { ref => $ref, index => $idx, message => $msg, branch => $sb // '' };
        }
    }
    # 2026-11-19: the stash list is shared by every worktree. Show only the
    # stashes made on the branch this page is bound to, so Stash Pop can never
    # apply another branch's changes here. index stays the real stash@{N}.
    return $stashes if $opts && $opts->{all};
    my $cur = $self->get_current_branch($c);
    return [ grep { $_->{branch} eq $cur } @$stashes ];
}

# Refuse to pop/drop a stash that was not made on the bound branch.
sub _stash_belongs_here {
    my ($self, $c, $index) = @_;
    my ($s) = grep { $_->{index} == $index } @{ $self->get_git_stash_list($c, { all => 1 }) };
    return { success => 0, error => "stash\@{$index} does not exist." } unless $s;
    my $cur = $self->get_current_branch($c);
    return { success => 0, error => "stash\@{$index} was made on '" . ($s->{branch} || 'unknown')
        . "', not on '$cur'. Switch the Git page to that branch to pop or drop it." }
        unless $s->{branch} eq $cur;
    return;
}

=head2 get_git_status($c)

Parsed working-tree status: { has_changes, staged_files, modified_files,
untracked_files, output }.

=cut

sub get_git_status {
    my ($self, $c) = @_;

    my $status = {
        has_changes     => 0,
        staged_files    => [],
        modified_files  => [],
        untracked_files => [],
        file_label      => {},
        output          => '',
    };

    my $r = $self->_run($c, 'status', '--porcelain');
    $status->{output} = $r->{output};
    return $status unless $r->{success} && length $r->{output};

    $status->{has_changes} = 1;
    for my $line (split /\n/, $r->{output}) {
        if ($line =~ /^(.)(.) (.+)$/) {
            my ($staged, $modified, $file) = ($1, $2, $3);
            # A rename is "old -> new". The checkbox and every later git
            # pathspec need the destination. Keep the arrow string as a label.
            my $path = $file;
            if ($file =~ / -> /) {
                $path = (split / -> /, $file)[-1];
                $path =~ s/^"(.*)"\z/$1/;
                $status->{file_label}{$path} = $file;
            }
            # Untracked ("??") is its own bucket — don't also count it as staged/modified.
            if ($staged eq '?' && $modified eq '?') {
                push @{ $status->{untracked_files} }, $path;
                next;
            }
            push @{ $status->{staged_files} },   $path if $staged   ne ' ';
            push @{ $status->{modified_files} }, $path if $modified ne ' ';
        }
    }
    return $status;
}

=head2 get_tracking_info($c)

Ahead/behind vs the branch's integration base.

This project does NOT use a GitHub-style push/pull workflow per branch.
Worktrees are *linked* to the main (PyCharm) repo's .git, so a branch in a
worktree IS the same ref as that branch in the PyCharm repo — the AI commits
in the worktree, the user verifies and commits, then merges into `main`.

We therefore compute the relationship in three layers:

  1. GitHub upstream (@{u}) if it exists — the classic ahead/behind.
  2. PRIMARY checkout (`main`/`master`) with no @{u}: compare against
     `origin/<branch>` anyway. Port 3001 is that checkout; admin push to
     origin must not disappear just because `branch.main.merge` was unset
     (filter-repo drops it). Worktrees do not get this path.
  3. FALLBACK for every other branch with no @{u} (the local-merge case):
     compare against `main` using a local-only `rev-list --count` (no fetch).
     "is my branch behind main?" so the branch can be updated before new work.

Returns { upstream, upstream_configured, ahead, behind, base, base_ahead,
base_behind }. `upstream_configured` is true only for a real @{u}. The
`base*` fields describe the relationship to `main` regardless of GitHub.

=cut

sub get_tracking_info {
    my ($self, $c) = @_;
    my $info = {
        upstream             => undef,
        upstream_configured  => 0,  # 1 only when @{u} is actually set
        ahead                => 0,
        behind               => 0,
        base                 => undef,   # integration base we fell back to (e.g. 'main')
        base_ahead           => 0,       # commits in branch not in base
        base_behind          => 0,       # commits in base not in branch (branch is stale)
    };

    # --- Layer 1: GitHub-style upstream if configured -------------------
    my $r = $self->_run($c, 'rev-parse', '--abbrev-ref', '--symbolic-full-name', '@{u}');
    my $upstream = $r->{output};
    chomp $upstream if defined $upstream;
    if ($r->{success} && $upstream && $upstream !~ /fatal|no upstream/i) {
        $info->{upstream} = $upstream;
        $info->{upstream_configured} = 1;
        my $cr = $self->_run($c, 'rev-list', '--left-right', '--count', '@{u}...HEAD');
        my $counts = $cr->{output};
        chomp $counts if defined $counts;
        if ($counts && $counts =~ /^(\d+)\s+(\d+)$/) {
            $info->{behind} = $1;
            $info->{ahead}  = $2;
        }
        return $info;
    }

    # External repo (not a Comserv worktree): publish the checked-out branch
    # to that repo's own origin, the same way main publishes. Do not compare
    # it to Comserv main.
    my $ext_key = ($c && $c->stash) ? ($c->stash->{git_target} // '') : '';
    my $ext = $self->external_repo($ext_key);
    if ($ext && $ext->{repo} && -e "$ext->{repo}/.git") {
        my $current = $self->get_current_branch($c);
        if (defined $current && length $current && $current ne 'unknown') {
            my $origin_ref = "origin/$current";
            $info->{upstream} = $origin_ref;
            $info->{external} = 1;
            my $has = $self->_run($c, 'rev-parse', '--verify', '--quiet', "refs/remotes/$origin_ref");
            if ($has->{success} && length($has->{output} // '')) {
                my $cr = $self->_run($c, 'rev-list', '--left-right', '--count', "$origin_ref...HEAD");
                my $counts = $cr->{output};
                chomp $counts if defined $counts;
                if ($counts && $counts =~ /^(\d+)\s+(\d+)$/) {
                    $info->{behind} = $1;
                    $info->{ahead}  = $2;
                }
            }
            else {
                $info->{publish_new} = 1;
            }
            return $info;
        }
    }

    # --- Layer 2: primary checkout publishes to origin even with no @{u} --
    # :3001 is main. Hiding Push because branch.main.merge is unset made the
    # git page look like there was nothing to send, while origin/main was behind.
    my $current = $self->get_current_branch($c);
    if (defined $current && ($current eq 'main' || $current eq 'master')) {
        my $origin_ref = "origin/$current";
        my $has = $self->_run($c, 'rev-parse', '--verify', '--quiet', "refs/remotes/$origin_ref");
        $info->{upstream} = $origin_ref;
        if ($has->{success} && length($has->{output} // '')) {
            my $cr = $self->_run($c, 'rev-list', '--left-right', '--count', "$origin_ref...HEAD");
            my $counts = $cr->{output};
            chomp $counts if defined $counts;
            if ($counts && $counts =~ /^(\d+)\s+(\d+)$/) {
                $info->{behind} = $1;
                $info->{ahead}  = $2;
            }
        }
        return $info;
    }

    # --- Layer 3: local-merge fallback vs integration base -----------------
    # Pick a base branch: `main` if it exists, else `master`, else the repo's
    # first existing local branch that is not the current branch.
    my $base;
    for my $cand (qw(main master)) {
        my $br = $self->_run($c, 'rev-parse', '--verify', '--quiet', $cand);
        if ($br->{success} && length($br->{output} // '')) {
            $base = $cand;
            last;
        }
    }
    return $info unless defined $base;          # no base to compare against
    return $info if defined $current && $current eq $base;  # already on base (layer 2 returned)

    $info->{base} = $base;
    my $cr = $self->_run($c, 'rev-list', '--left-right', '--count', "$base...HEAD");
    my $counts = $cr->{output};
    chomp $counts if defined $counts;
    if ($counts && $counts =~ /^(\d+)\s+(\d+)$/) {
        # left  = commits only in $base (branch is BEHIND $base -> stale)
        # right = commits only in HEAD (branch is AHEAD of $base -> unmerged work)
        $info->{base_behind} = $1;
        $info->{base_ahead}  = $2;
    }
    return $info;
}

=head2 diff($c, %opts)

Return a diff string. Options: cached => 1 (staged diff), paths => [\@files]
(diff only those files against HEAD), stat => 1 (--stat summary). With no options,
diffs the working tree against HEAD.

=cut

sub diff {
    my ($self, $c, %opts) = @_;
    my @argv = ('diff');
    push @argv, '--stat'   if $opts{stat};
    push @argv, '--cached' if $opts{cached};
    push @argv, 'HEAD'     if !$opts{cached};
    if ($opts{paths} && @{ $opts{paths} }) {
        push @argv, '--', @{ $opts{paths} };
    }
    my $r = $self->_run($c, @argv);
    return $r->{output};
}

# ---------------------------------------------------------------------------
# Write helpers (paths/messages always positional)
# ---------------------------------------------------------------------------

=head2 stage($c, \@paths) / unstage($c, \@paths)

Stage or unstage specific files. Returns the uniform hash.

=cut

sub stage {
    my ($self, $c, $paths) = @_;
    return { success => 0, error => 'No files given' } unless $paths && @$paths;
    return $self->_run($c, 'add', '--', @$paths);
}

sub unstage {
    my ($self, $c, $paths) = @_;
    return { success => 0, error => 'No files given' } unless $paths && @$paths;
    return $self->_run($c, 'restore', '--staged', '--', @$paths);
}

=head2 secret_guard($c, $repo, @mode_args)

Run the shared secret guard (Comserv/script/git/secret_guard.sh, falling back to
~/.git-hooks/secret-guard.sh) against the staged index of $repo (default: the
request's resolved local repo). Optional @mode_args are passed to the script,
e.g. ('--merge', $branch) to scan what a merge would bring in. Returns C<{ ok => 1 }> when clean or when the
target is remote (the remote host's own hooks apply), else
C<{ ok => 0, output => $redacted_report }>. Never prints secret values — the
script reports file names / rule ids only.

=cut

sub secret_guard {
    my ($self, $c, $repo, @mode_args) = @_;
    unless ($repo) {
        my $req_target = ($c && $c->stash->{git_target})
                      // ($c && $c->req ? $c->req->param('target') : undef);
        my $t = $self->resolve_target($c, $req_target);
        return { ok => 1, skipped => 'remote' } if ($t->{mode} // '') ne 'local';
        $repo = $t->{repo};
    }
    return { ok => 0, output => 'secret guard: no repository resolved' }
        unless defined $repo && length $repo;
    my @cand = ("$repo/Comserv/script/git/secret_guard.sh",
                ($ENV{HOME} ? "$ENV{HOME}/.git-hooks/secret-guard.sh" : ()));
    my ($script) = grep { -x $_ } @cand;
    return { ok => 0, output => 'secret guard script not found; refusing to commit '
                              . '(expected Comserv/script/git/secret_guard.sh)' }
        unless $script;
    require IPC::Run3;
    my $out = '';
    IPC::Run3::run3([ 'bash', $script, @mode_args, $repo ], \undef, \$out, \$out);
    my $code = $? >> 8;
    my $res = $code == 0 ? { ok => 1, output => $out } : { ok => 0, output => $out };
    if (!$res->{ok}) {
        my $report_ok = eval {
            require Comserv::Util::GitGuardReport;
            $res->{hits} = Comserv::Util::GitGuardReport->enrich($out);
            $res->{remediation} = Comserv::Util::GitGuardReport->text_for($res->{hits});
            1;
        };
        if (!$report_ok) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'secret_guard',
                "guard report failed: $@");
            $res->{hits} = [];
            $res->{remediation} = '';
        }
    }
    return $res;
}

=head2 junk_patterns($repo)

Read <repo>/.commit-junk-patterns (glob per line, "!" exempts, # comments).
Returns ( \@block_globs, \@exempt_globs ). Falls back to backup-copy globs.

=head2 junk_files($c, \@paths, $repo)

Return the subset of @paths (repo-relative) that match the junk patterns:
backup copies and app runtime data that must not be committed. Same rules as
the junk guard in Comserv/script/git/secret_guard.sh ("*" also matches "/").

=cut

sub _glob_to_re {
    my ($g) = @_;
    my $re = join '', map { $_ eq '*' ? '.*' : $_ eq '?' ? '.' : quotemeta($_) }
                      split /(\*|\?)/, $g;
    return qr/\A$re\z/;
}

sub junk_patterns {
    my ($self, $repo) = @_;
    my (@pat, @not);
    my $file = (defined $repo && length $repo) ? "$repo/.commit-junk-patterns" : '';
    if ($file && -f $file && open(my $fh, '<', $file)) {
        while (my $l = <$fh>) {
            $l =~ s/#.*//; $l =~ s/^\s+|\s+$//g;
            next unless length $l;
            if ($l =~ s/^!//) { push @not, $l } else { push @pat, $l }
        }
        close $fh;
    } else {
        @pat = ('*.bak', '*.bak-*', '*~', '*.orig');
    }
    return ([ map { _glob_to_re($_) } @pat ], [ map { _glob_to_re($_) } @not ]);
}

sub junk_files {
    my ($self, $c, $paths, $repo) = @_;
    return [] unless $paths && @$paths;
    unless (defined $repo && length $repo) {
        my $req_target = ($c && $c->stash->{git_target})
                      // ($c && $c->req ? $c->req->param('target') : undef);
        my $t = $self->resolve_target($c, $req_target);
        $repo = ($t->{mode} // '') eq 'local' ? $t->{repo} : $self->main_repo_path($c);
    }
    my ($pat, $not) = $self->junk_patterns($repo);
    my %seen;
    my @hits = grep {
        my $p = $_;
        defined $p && length $p && !$seen{$p}++
            && (grep { $p =~ $_ } @$pat) && !(grep { $p =~ $_ } @$not)
    } @$paths;
    return \@hits;
}

=head2 staged_junk($c)

Junk files (see junk_files) among the staged additions/modifications.

=cut

sub staged_junk {
    my ($self, $c) = @_;
    my $r = $self->_run($c, 'diff', '--cached', '--name-only', '--diff-filter=ACMR');
    my @staged = grep { length } split /\n/, ($r->{output} // '');
    return $self->junk_files($c, \@staged);
}

=head2 commit($c, $message)

Commit staged changes with $message. Returns the uniform hash.

=cut

sub commit {
    my ($self, $c, $message) = @_;
    return { success => 0, error => 'Commit message required' }
        unless defined $message && length $message;
    # Junk guard: refuse staged backup copies / app runtime data (same rules as the hook).
    my $junk = eval { $self->staged_junk($c) } || [];
    if (@$junk) {
        return { success => 0, exit_code => 1, junk_files => $junk,
                 error => "Commit refused: backup copies / app runtime data are staged: "
                        . join(', ', @$junk) . ". Use 'Untrack + gitignore' on the Git page, or run: "
                        . join(' && ', map { "git rm --cached -- '$_'" } @$junk)
                        . " and add them to .gitignore." };
    }
    # Secret guard: refuse key files / raw keys / gitleaks hits. Never --no-verify.
    my $guard = $self->secret_guard($c);
    return { success => 0, exit_code => 1, output => $guard->{output} // q{},
             hits => $guard->{hits} || [],
             error => (($guard->{output} // '') =~ /py-security refused/
                       ? "Commit refused by the code security check: new critical shell/code injection in a staged Python file (not a secret). "
                         . "Fix the CODE-BLOCKED line(s) below and retry. "
                       : "Commit refused by secret guard (possible key/secret staged). ")
                    . "Unstage the flagged file(s) and retry. "
                    . "Only the primary DB key belongs in the env; other keys belong in the database.\n"
                    . ($guard->{remediation} || $guard->{output} // q{}) }
        unless $guard->{ok};
    return $self->_run($c, 'commit', '-m', $message);
}

=head2 apply_patch($c, $patch_text)

Check then apply a unified diff. Refuses path traversal. Does not commit.

=cut

sub apply_patch {
    my ($self, $c, $patch_text) = @_;
    return { success => 0, error => 'empty patch' } unless defined $patch_text && $patch_text =~ /\S/;
    return { success => 0, error => 'unsafe patch path' }
        if $patch_text =~ m{(?:^|\n)(?:diff --git|---|\+\+\+) [ab]/(\.\./|/)}
        || $patch_text =~ m{(?:^|\n)(?:diff --git|---|\+\+\+) [ab]/[^\n]*\.git};
    my $repo = $self->repo_path($c);
    return { success => 0, error => 'Repository path could not be resolved' } unless $repo;
    # Worktrees have .git as a file, so do not write the patch under .git/.
    my $dir = $ENV{TMPDIR} || '/tmp';
    my $file = "$dir/comserv-fixer-$$.patch";
    open my $fh, '>', $file or return { success => 0, error => "cannot write patch: $!" };
    print $fh $patch_text;
    close $fh;
    my $check = $self->_run($c, 'apply', '--check', '--', $file);
    unless ($check->{success}) {
        unlink $file;
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'apply_patch',
            'patch check failed: ' . ($check->{error} || $check->{output} || 'unknown'));
        return { success => 0, error => 'Patch does not apply: ' . ($check->{error} || $check->{output}) };
    }
    my $applied = $self->_run($c, 'apply', '--', $file);
    unlink $file;
    unless ($applied->{success}) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'apply_patch',
            'patch apply failed: ' . ($applied->{error} || $applied->{output} || 'unknown'));
    }
    return $applied;
}

=head2 push_to_origin($c, %opts)

Push to origin. opts: branch (required), set_upstream => 0|1.

=cut

sub push_to_origin {
    my ($self, $c, %opts) = @_;
    my $branch = $opts{branch} or return { success => 0, error => 'Branch required' };

    # --- enforce HUMAN ADMIN only for publish to origin ---
    my $primary = '/home/shanta/PycharmProjects/comserv2';
    my $top = $self->repo_path($c) // '';
    unless ($top && $top eq $primary) {
        return {
            success => 0,
            error   => "Push refused: Only the primary checkout can publish to origin.",
            output  => '',
        };
    }
    unless ($branch eq 'main' || $branch eq 'master') {
        return {
            success => 0,
            error   => "Push refused: Can only push 'main' or 'master' from origin.",
            output  => '',
        };
    }
    # Check for admin environment and server ancestry
    unless (exists $ENV{COMSERV_ADMIN_PUSH} && $ENV{COMSERV_ADMIN_PUSH} == 1) {
        return {
            success => 0,
            error   => "Push refused: GitHub publish must be approved via admin page (set COMSERV_ADMIN_PUSH=1).",
            output  => '',
        };
    }
    # verify parent process chain contains comserv_server.pl
    my $pid = $$;
    my $found = 0;
    for (my $i = 0; $i < 12 && $pid > 1; $i++) {
        my $cmd = `tr '\0' ' ' < /proc/$pid/cmdline 2>/dev/null`;
        if ($cmd =~ /comserv_server.pl/) { $found = 1; last; }
        $pid = `awk '/^PPid:/ { print $2 }' /proc/$pid/status 2>/dev/null`;
    }
    unless ($found) {
        return {
            success => 0,
            error   => "Push refused: Admin server process not in the chain.",
            output  => '',
        };
    }
    # All checks passed — delegate to the real push
    my @argv = ('push');
    push @argv, '--set-upstream' if $opts{set_upstream};
    push @argv, 'origin', $branch;
    return $self->_run($c, @argv);
}

=head2 rm($c, \@paths)

git rm tracked files (recoverable via history).

=cut

sub rm {
    my ($self, $c, $paths) = @_;
    return { success => 0, error => 'No files given' } unless $paths && @$paths;
    return $self->_run($c, 'rm', '--', @$paths);
}

=head2 stash_push($c, \@paths, $message)

Stash selected files (or all changes if \@paths empty), with optional message.

=cut

sub stash_push {
    my ($self, $c, $paths, $message) = @_;
    my @argv = ('stash', 'push');
    push @argv, '-m', $message if defined $message && length $message;
    push @argv, '--', @$paths if $paths && @$paths;
    return $self->_run($c, @argv);
}

=head2 stash_pop($c, $index) / stash_drop($c, $index)

Pop or drop a stash by index (default 0).

=cut

sub stash_pop {
    my ($self, $c, $index) = @_;
    $index = 0 unless defined $index && $index =~ /^\d+$/;
    if (my $refuse = $self->_stash_belongs_here($c, $index)) { return $refuse; }
    return $self->_run($c, 'stash', 'pop', "stash\@{$index}");
}

sub stash_drop {
    my ($self, $c, $index) = @_;
    $index = 0 unless defined $index && $index =~ /^\d+$/;
    if (my $refuse = $self->_stash_belongs_here($c, $index)) { return $refuse; }
    return $self->_run($c, 'stash', 'drop', "stash\@{$index}");
}

=head2 pull($c, $branch)

Pull origin/$branch (default main), auto-stashing local theme_mappings.json
changes and reapplying them afterward. Returns (success, output, warning) to
match the legacy execute_git_pull contract used by callers.

=cut

sub pull {
    my ($self, $c, $branch) = @_;
    my $output  = '';
    my $success = 0;
    my $warning;

    my $app_dir = $self->repo_path($c);
    my $current = $self->get_current_branch($c);
    $branch ||= $current;
    $branch = 'main' if !$branch || $branch eq 'unknown';

    # Refuse BEFORE stash/fetch/checkout. `git checkout main` from a linked
    # worktree is exit 128 and used to spawn an ERROR audit todo.
    if ($current ne $branch) {
        if (my $why = $self->_checkout_collision_reason($c, $branch)) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_pull',
                "refused pull of '$branch' from checkout $current: $why");
            return (0, "Error: $why\n", undef);
        }
    }

    my $theme_file = "$app_dir/Comserv/root/static/config/theme_mappings.json";
    my $has_theme_changes = 0;

    if (-f $theme_file) {
        my $st = $self->_run($c, 'status', '--porcelain', '--', $theme_file);
        if ($st->{output} && $st->{output} =~ /^\s*M/) {
            $has_theme_changes = 1;
            $output .= "Detected local changes in theme_mappings.json\n";
            my $backup_file = "$theme_file.backup." . time();
            if (copy($theme_file, $backup_file)) {
                $output .= "Created backup: $backup_file\n";
            } else {
                $output .= "Warning: Could not create backup of theme_mappings.json\n";
            }
            my $sp = $self->stash_push($c, [$theme_file],
                'Auto-stash theme_mappings.json before pull');
            $output .= "Stashed changes: $sp->{output}\n";
        }
    }

    $output .= "Fetching latest changes...\n";
    $output .= $self->_run($c, 'fetch', 'origin')->{output};

    $current = $self->get_current_branch($c);
    if ($current ne $branch) {
        $output .= "Switching to branch '$branch'...\n";
        my $co = $self->_run($c, 'checkout', $branch);
        $output .= $co->{output};
        if (!$co->{success}) {
            $output .= "Error: Failed to switch to branch '$branch'\n";
            return (0, $output, undef);
        }
    }

    $output .= "Pulling changes from origin/$branch...\n";
    my $pr = $self->_run($c, 'pull', 'origin', $branch);
    $output .= $pr->{output};

    if ($pr->{success}) {
        $success = 1;
        $output .= "Git pull completed successfully.\n";
        if ($has_theme_changes) {
            $output .= "Attempting to reapply theme_mappings.json changes...\n";
            my $pop = $self->stash_pop($c);
            $output .= $pop->{output};
            $warning = "Git pull successful, but could not automatically reapply "
                . "theme_mappings.json changes. Please check the backup file and resolve manually."
                unless $pop->{success};
        }
    } else {
        $output .= "Error: Git pull failed\n";
    }

    return ($success, $output, $warning);
}

=head2 create_branch($c, $branch_name, $source_branch)

Create $branch_name from origin/$source_branch (default main) and push it.
Returns the legacy result hash (success, output, error_msg/success_msg).

=cut

sub create_branch {
    my ($self, $c, $branch_name, $source_branch) = @_;
    my $result = { success => 0, output => '', action => 'create_branch' };

    if (!$branch_name || $branch_name !~ m{^[a-zA-Z0-9_\-/]+$}) {
        $result->{error_msg} = "Invalid branch name. Use only letters, numbers, underscores, hyphens, and forward slashes.";
        return $result;
    }
    $source_branch ||= 'main';

    $result->{output} .= "Fetching latest changes...\n";
    $result->{output} .= $self->_run($c, 'fetch', 'origin')->{output};

    my $local = $self->_run($c, 'branch', '--list', $branch_name);
    if ($local->{output} =~ /\S/) {
        $result->{error_msg} = "Branch '$branch_name' already exists locally.";
        return $result;
    }
    my $remote = $self->_run($c, 'branch', '-r', '--list', "origin/$branch_name");
    if ($remote->{output} =~ /\S/) {
        $result->{error_msg} = "Branch '$branch_name' already exists on remote.";
        return $result;
    }

    $result->{output} .= "Creating branch '$branch_name' from '$source_branch'...\n";
    my $cr = $self->_run($c, 'checkout', '-b', $branch_name, "origin/$source_branch");
    $result->{output} .= $cr->{output};
    if (!$cr->{success}) {
        $result->{error_msg} = "Failed to create branch '$branch_name'";
        return $result;
    }

    $result->{output} .= "Branch '$branch_name' created locally. Do not push to origin; worktree is for testing only.\n";
    $result->{success}     = 1;
    $result->{success_msg} = "Branch '$branch_name' created locally. Use 'hermes chat -w' to test, then switch to main to verify.";
    return $result;
}

=head2 delete_branch($c, $branch_name)

Delete a local + remote branch. Refuses protected branches.

=cut

sub delete_branch {
    my ($self, $c, $branch_name) = @_;
    my $result = { success => 0, output => '', action => 'delete_branch' };

    if (!$branch_name) {
        $result->{error_msg} = "Branch name is required.";
        return $result;
    }
    if ($branch_name eq 'main' || $branch_name eq 'master' || $branch_name eq 'Production') {
        $result->{error_msg} = "Cannot delete protected branch '$branch_name'.";
        return $result;
    }

    my $current = $self->get_current_branch($c);
    if ($current eq $branch_name) {
        if (my $why = $self->_checkout_collision_reason($c, 'main')) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_delete_branch',
                "refused checkout of main before deleting '$branch_name': $why");
            $result->{error_msg} = "Cannot delete the currently checked-out worktree branch (would need to switch to main). Remove the worktree first.";
            return $result;
        }
        $result->{output} .= "Switching to main branch before deletion...\n";
        my $co = $self->_run($c, 'checkout', 'main');
        $result->{output} .= $co->{output};
        if (!$co->{success}) {
            $result->{error_msg} = "Failed to switch to main branch";
            return $result;
        }
    }

    # Local branch: delete only if it actually exists, so we don't raise a
    # spurious "branch not found" error on an already-deleted / no-op delete.
    my $local = $self->_run($c, 'branch', '--list', $branch_name);
    if ($local->{output} =~ /\S/) {
        $result->{output} .= "Deleting local branch '$branch_name'...\n";
        $result->{output} .= $self->_run($c, 'branch', '-D', $branch_name)->{output};
    }
    else {
        $result->{output} .= "Local branch '$branch_name' not found — skipping local delete.\n";
    }

    # Remote branch: only `push --delete` when origin/$branch_name exists.
    # Pushing --delete for a branch that was never pushed (or already deleted)
    # returns exit=1 with empty output and raises a false ERROR audit todo.
    my $remote = $self->_run($c, 'branch', '-r', '--list', "origin/$branch_name");
    if ($remote->{output} =~ /\S/) {
        $result->{output} .= "Deleting remote branch '$branch_name'...\n";
        $result->{output} .= $self->_run($c, 'push', 'origin', '--delete', $branch_name)->{output};
    }
    else {
        $result->{output} .= "Remote branch 'origin/$branch_name' not found — skipping remote delete.\n";
    }

    $result->{success}     = 1;
    $result->{success_msg} = "Branch '$branch_name' deleted successfully.";
    return $result;
}

=head2 _checkout_collision_reason($c, $branch_name)

Return an error string if this checkout cannot C<git checkout $branch_name>
because another linked worktree already has that branch (including C<main>
in the primary). Undef means checkout is allowed. Used by switch/pull/delete
so a doomed checkout never runs (and never logs ERROR at git_run).

=cut

sub _checkout_collision_reason {
    my ($self, $c, $branch_name) = @_;
    return unless defined $branch_name && length $branch_name;

    my $here = $self->repo_path($c) // '';
    my $base = $self->worktree_base_dir // '';
    if (($branch_name eq 'main' || $branch_name eq 'master')
            && $base && $here =~ /\Q$base\E/) {
        return "Cannot switch to '$branch_name' in a worktree: it is already checked out in the primary repo. Stay on this worktree's branch.";
    }
    my $other = $self->worktree_checkout_path_for_branch($c, $branch_name);
    if (defined $other && length $other) {
        my $here_abs  = eval { Cwd::abs_path($here) }  || $here;
        my $other_abs = eval { Cwd::abs_path($other) } || $other;
        if ($other_abs ne $here_abs) {
            return "Branch '$branch_name' is already checked out at $other. Open that worktree's server — do not switch this checkout.";
        }
    }
    return;
}

=head2 switch_branch($c, $branch_name)

Switch to $branch_name, auto-stashing uncommitted changes, creating the local
branch from origin if needed, then pulling. Returns the legacy result hash.

=cut

sub switch_branch {
    my ($self, $c, $branch_name) = @_;
    my $result = { success => 0, output => '', action => 'switch_branch' };

    if (!$branch_name) {
        $result->{error_msg} = "Branch name is required.";
        return $result;
    }

    # Linked worktrees cannot steal each other's branch, and cannot check out
    # main (already checked out in the primary). Refuse BEFORE stashing so a
    # doomed switch never hides the user's dirty files.
    if (my $why = $self->_checkout_collision_reason($c, $branch_name)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_switch',
            "refused switch to '$branch_name': $why");
        $result->{error_msg} = $why;
        return $result;
    }

    $result->{output} .= "Fetching latest changes...\n";
    $result->{output} .= $self->_run($c, 'fetch', 'origin')->{output};

    my $st = $self->_run($c, 'status', '--porcelain');
    if ($st->{output}) {
        $result->{output} .= "Warning: You have uncommitted changes:\n$st->{output}\n";
        $result->{output} .= "Stashing changes before branch switch...\n";
        my $sp = $self->stash_push($c, [], "Auto-stash before branch switch to $branch_name");
        $result->{output} .= $sp->{output};
    }

    $result->{output} .= "Switching to branch '$branch_name'...\n";
    my $co = $self->_run($c, 'checkout', $branch_name);
    $result->{output} .= $co->{output};
    if (!$co->{success}) {
        $result->{output} .= "Local branch not found, creating from remote...\n";
        my $cb = $self->_run($c, 'checkout', '-b', $branch_name, "origin/$branch_name");
        $result->{output} .= $cb->{output};
        if (!$cb->{success}) {
            $result->{error_msg} = "Failed to switch to or create branch '$branch_name'";
            return $result;
        }
    }

    $result->{output} .= "Pulling latest changes for branch '$branch_name'...\n";
    $result->{output} .= $self->_run($c, 'pull', 'origin', $branch_name)->{output};

    $result->{success}     = 1;
    $result->{success_msg} = "Successfully switched to branch '$branch_name'.";
    return $result;
}

=head2 list_worktrees($c)

Return an arrayref of worktree entries for the repo:
  { path, branch, is_main, port }
Port is derived from the configured worktree layout (~/.comserv/worktrees/<branch>/Comserv)
using the same port map the dashboard uses (BranchServerControl / _planning_tab.tt).
Main repo (no configured worktree path in its path) is reported as is_main => 1.

=cut

sub list_worktrees {
    my ($self, $c) = @_;

    my $repo = $self->repo_path($c) // return [];
    my $r = $self->_run($c, 'worktree', 'list', '--porcelain');
    my @rows;
    return \@rows unless $r->{success};

    # git worktree list --porcelain emits, per worktree:
    #   <worktree-path>
    #   HEAD <sha>
    #   branch refs/heads/<name>     (or "detached")
    my ($path, $branch);
    for my $line (split /\n/, $r->{output}) {
        if ($line =~ /^(\S.*)$/) {
            $path  = $1;  $branch = undef;
        }
        elsif ($line =~ /^branch\s+refs\/heads\/(.+)$/) {
            $branch = $1;
        }
        elsif ($line eq '' && defined $path) {
            push @rows, _worktree_row($path, $branch);
            $path = undef;
        }
    }
    push @rows, _worktree_row($path, $branch) if defined $path;
    return \@rows;
}

=head2 worktree_checkout_path_for_branch($c, $branch)

Resolve the on-disk checkout path where $branch is currently checked out, so
git operations can run directly in that tree instead of trying to check the
branch out elsewhere (which fails for worktree branches — a branch already
checked out in another worktree cannot be checked out in the main repo).

Returns the path string, or undef if the branch is not currently checked out
in any worktree (e.g. a local-only branch with no worktree).

=cut

sub _read_worktree_head_branch {
    my ($dir) = @_;
    my $dotgit = "$dir/.git";
    return undef unless -f $dotgit;
    my $line = eval {
        open my $fh, '<', $dotgit or die $!;
        local $/ = "\n";
        scalar <$fh>;
    };
    return undef unless defined $line && $line =~ /^gitdir:\s*(.+?)\s*$/;
    my $gitdir = $1;
    $gitdir = "$dir/$gitdir" unless $gitdir =~ m{^/};
    my $head_file = "$gitdir/HEAD";
    return undef unless -f $head_file;
    my $head = eval {
        open my $fh, '<', $head_file or die $!;
        local $/ = "\n";
        scalar <$fh>;
    };
    return $1 if defined $head && $head =~ m{^ref:\s*refs/heads/(.+?)\s*$};
    return undef;
}

sub worktree_checkout_map {
    my ($self, $c) = @_;
    my %map;
    my $cfg  = eval { _worktree_config() } // { base_dir => "$ENV{HOME}/.comserv/worktrees" };
    my $base = $cfg->{base_dir} // "$ENV{HOME}/.comserv/worktrees";
    if ($base && -d $base) {
        if (opendir(my $dh, $base)) {
            my @entries = sort grep { $_ ne '.' && $_ ne '..' && -e "$base/$_/Comserv/.git" } readdir($dh);
            closedir($dh);
            for my $name (@entries) {
                my $dir = "$base/$name/Comserv";
                my $b   = _read_worktree_head_branch($dir);
                if (!defined $b || !length $b) {
                    $b = $self->_run($c, 'branch', '--show-current', { repo => $dir })->{output};
                    chomp $b if defined $b;
                }
                $map{$b} //= $dir if defined $b && length $b;
            }
        }
    }
    return \%map;
}

sub worktree_checkout_path_for_branch {
    my ($self, $c, $branch) = @_;
    return undef unless defined $branch && length $branch;

    # Primary strategy: single-pass scan of the worktree base directory,
    # reading .git->gitdir->HEAD without spawning git when HEAD is symbolic.
    my $map = $self->worktree_checkout_map($c);
    return $map->{$branch} if $map && $map->{$branch};

    # Fallback: trust list_worktrees (works for well-formed worktree metadata).
    my $wts = $self->list_worktrees($c) or return undef;
    for my $wt (@$wts) {
        next unless $wt->{branch} && $wt->{branch} eq $branch;
        return $wt->{path} if $wt->{path} && -d $wt->{path};
    }
    return undef;
}

sub _worktree_row {
    my ($path, $branch) = @_;
    my $cfg     = _worktree_config();
    my $base    = $cfg->{base_dir} // '';
    my $is_main = ($base && $path =~ m{\Q$base\E})
               || ($path !~ m{worktrees[/\\]});
    my $wt_branch;
    if ($base && $path =~ m{\Q$base\E[/\\]([^/\\]+)}) {
        $wt_branch = $1;
    }
    elsif ($path =~ m{worktrees[/\\]([^/\\]+)[/\\]Comserv}) {
        $wt_branch = $1;   # fallback for any legacy worktree dirs still on disk
    }
    return {
        path     => $path,
        branch   => $branch // ($wt_branch // 'detached'),
        is_main  => $is_main ? 1 : 0,
        port     => $is_main ? 3001 : _worktree_port($wt_branch // ''),
    };
}

# Tests set this to a temp file. Production leaves it unset.
our $WORKTREE_CONFIG_CANONICAL;

# Shared external-repo registry (android, OpenBafangTool, ...). Tests set this
# to a temp file. Production reads $HOME/.comserv/config/external_repos.json.
# Not an environment key: a missing file is fail-soft and is not required.
our $EXTERNAL_REPOS_REGISTRY;

# Tests may point this at a temp directory. The default is the process home
# directory ($ENV{HOME}), overridable by $EXTERNAL_REPOS_ALLOWED_ROOT.
our $EXTERNAL_REPOS_ALLOWED_ROOT;

# One path for the excluded registry. An env var wins, then the primary
# checkout derived from this file's git dir. No home-directory constant: on
# another host that constant would miss and every checkout would keep a
# private file.
sub _canonical_worktree_config_path {
    return $WORKTREE_CONFIG_CANONICAL
        if defined $WORKTREE_CONFIG_CANONICAL && length $WORKTREE_CONFIG_CANONICAL;
    if (defined $ENV{COMSERV_WORKTREES_JSON} && length $ENV{COMSERV_WORKTREES_JSON}) {
        return $ENV{COMSERV_WORKTREES_JSON};
    }
    if (defined $ENV{COMSERV_GIT_REPO} && length $ENV{COMSERV_GIT_REPO}) {
        return "$ENV{COMSERV_GIT_REPO}/Comserv/root/config/worktrees.json";
    }
    my $root = _primary_repo_root();
    return "$root/Comserv/root/config/worktrees.json" if $root;
    my $file = eval { Cwd::abs_path(__FILE__) } || __FILE__;
    $file =~ s{lib/Comserv/Util/Git\.pm$}{root/config/worktrees.json};
    return $file;
}

# Primary git root for this checkout. A worktree's .git is a file pointing at
# <primary>/.git/worktrees/<name>. A primary checkout's .git is a directory.
# $file is for tests. Production uses this module's own path, made absolute so
# a relative use-lib load still finds the checkout.
sub _primary_repo_root {
    my ($file) = @_;
    $file = __FILE__ unless defined $file && length $file;
    if ($file !~ m{^/}) {
        my $abs = eval { Cwd::abs_path($file) };
        $file = $abs if $abs;
    }
    my ($app) = $file =~ m{^(.*)/lib/Comserv/Util/Git\.pm$};
    return unless $app;
    my $parent = eval { Cwd::abs_path("$app/..") };
    $parent = "$app/.." unless $parent;
    my $git = "$parent/.git";
    return $parent if -d $git;
    return unless -f $git;
    open my $fh, '<', $git or return;
    my $line = <$fh> // '';
    close $fh;
    return unless $line =~ /^gitdir:\s*(\S+)/;
    my $gitdir = $1;
    $gitdir = "$parent/$gitdir" unless $gitdir =~ m{^/};
    return $1 if $gitdir =~ m{^(.*)/\.git(?:/worktrees/[^/]+)?/?$};
    return;
}

# True when both paths name the same file, including through a directory symlink.
# A worktree path that resolves into the primary tree IS the canonical file.
sub _same_registry_file {
    my ($left, $right) = @_;
    return 0 unless defined $left && defined $right && length $left && length $right;
    return 1 if $left eq $right;
    return 0 unless -e $left && -e $right;
    my $real_left  = eval { Cwd::realpath($left) };
    my $real_right = eval { Cwd::realpath($right) };
    return 1 if defined $real_left && defined $real_right && $real_left eq $real_right;
    return 0;
}

# The registry is excluded from git so a merge cannot see it. Every checkout
# must read and write the same file, or Develop Servers drifts (the Android row
# is external_repos.android on the primary file only). Prefer that primary path
# when it exists. A missing primary falls back to the file beside this module.
sub _worktree_config_path {
    my $canonical = _canonical_worktree_config_path();
    return $canonical if -e $canonical && !-l $canonical;
    my $file = __FILE__;
    $file =~ s{lib/Comserv/Util/Git\.pm$}{root/config/worktrees.json};
    return $file;
}

# Cached worktree config loaded from root/config/worktrees.json. This is the
# single source of truth for the worktree base dir + branch->port map, replacing
# the old hardcoded .zenflow layout. There is NO static fallback: a branch not in
# the JSON has port 0. Deleted ports stay deleted so they can be reused.
my $_wt_config;
my $_wt_config_mtime;
sub _worktree_config {
    my $file = _worktree_config_path();
    # Re-read when the file is missing OR newer than the cached copy. The module-level
    # cache is shared across all requests in a worker, and a multi-worker Catalyst server
    # has several independent caches. Without this, one worker keeps serving a stale port
    # map while another worker (or an external process) writes a new branch+port to the
    # JSON — the next create_worktree then allocates a port that is ALREADY taken, causing
    # two worktrees to collide on the same port (observed: a new branch was handed 4004,
    # the port already claimed by `planning`). The file is the single source of truth; the
    # cache must never outlive the file.
    my $mtime = (stat($file))[9];
    if ($_wt_config && defined $_wt_config_mtime && defined $mtime
            && $mtime == $_wt_config_mtime && -f $file) {
        return $_wt_config;
    }
    if (-f $file) {
        eval {
            my $raw = do { local $/; open my $fh, '<', $file or die $!; <$fh> };
            my $j = decode_json($raw);
            $j->{base_dir} =~ s{^~([/\\]|$)}{$ENV{HOME}$1} if $j->{base_dir};
            $_wt_config      = $j;
            $_wt_config_mtime = $mtime;
        };
        return $_wt_config if $_wt_config;
    }
    $_wt_config       = { base_dir => "$ENV{HOME}/.comserv/worktrees", branches => {} };
    $_wt_config_mtime = undef;
    return $_wt_config;
}

sub _reset_worktree_config_cache {
    undef $_wt_config;
    undef $_wt_config_mtime;
}

sub worktree_base_dir { return _worktree_config()->{base_dir}; }

# Fresh, cache-bypassing read of worktrees.json used by the PORT-ALLOCATION path
# (next_free_port / create_worktree). The cached _worktree_config() is fine for UI
# builders (staleness there is cosmetic), but the allocator must NEVER trust a cached
# map: two create_worktree calls inside the same 1-second mtime window (or across
# workers) would otherwise both read a stale port set and hand out the same port.
# This reads the file straight from disk every time.
sub _worktree_json_fresh {
    my $file = _worktree_config_path();
    return { base_dir => "$ENV{HOME}/.comserv/worktrees", branches => {} } unless -f $file;
    my $j = eval {
        my $raw = do { local $/; open my $fh, '<', $file or die $!; <$fh> };
        decode_json($raw);
    };
    return $j if $j && ref $j eq 'HASH';
    return { base_dir => "$ENV{HOME}/.comserv/worktrees", branches => {} };
}

# Path of the machine-wide external repo registry. Missing is fine (fail-soft).
sub _external_repos_registry_path {
    return $EXTERNAL_REPOS_REGISTRY
        if defined $EXTERNAL_REPOS_REGISTRY && length $EXTERNAL_REPOS_REGISTRY;
    my $home = $ENV{HOME} // '';
    return unless length $home;
    return "$home/.comserv/config/external_repos.json";
}

sub _external_repos_allowed_root {
    return $EXTERNAL_REPOS_ALLOWED_ROOT
        if defined $EXTERNAL_REPOS_ALLOWED_ROOT && length $EXTERNAL_REPOS_ALLOWED_ROOT;
    my $home = $ENV{HOME};
    return $home if defined $home && length $home;
    return '';
}

# Fail-soft: missing, unreadable, or invalid JSON becomes {}. Accepts a flat
# { key => { repo, label, hermes_port? } } object, or the same object wrapped
# as { external_repos => { ... } }.
sub _shared_external_repos {
    my $file = _external_repos_registry_path();
    return {} unless defined $file && length $file && -f $file;
    my $j = eval {
        my $raw = do { local $/; open my $fh, '<', $file or die $!; <$fh> };
        decode_json($raw);
    };
    return {} unless $j && ref $j eq 'HASH';
    if (exists $j->{external_repos} && ref $j->{external_repos} eq 'HASH') {
        my $has_direct = 0;
        for my $k (keys %$j) {
            next if $k eq 'external_repos';
            next unless ref $j->{$k} eq 'HASH';
            if (exists $j->{$k}{repo} || exists $j->{$k}{label}) {
                $has_direct = 1;
                last;
            }
        }
        $j = $j->{external_repos} unless $has_direct;
    }
    my %out;
    for my $k (keys %$j) {
        next unless defined $k && $k =~ /^[a-z0-9_-]+$/;
        next unless ref $j->{$k} eq 'HASH';
        $out{$k} = $j->{$k};
    }
    return \%out;
}

sub _local_external_repos {
    my $cfg = eval { _worktree_config() } || {};
    my $ext = $cfg->{external_repos};
    return {} unless $ext && ref $ext eq 'HASH';
    return $ext;
}

# Shared first, then per-checkout entries. A per-checkout key wins on clash.
# Branches and ports stay in worktrees.json and are not read from the shared file.
sub _merged_external_repos {
    my $shared = _shared_external_repos();
    my $local  = _local_external_repos();
    return { %$shared, %$local };
}

=head2 register_shared_external_repo(\%spec)

Admin helper: validate and write one external repo into the shared registry
file. C<key> must match C<[a-z0-9_-]>. C<repo> (or C<path>) must exist, be a
git checkout, and stay under the allowed root (the process home directory
C<$ENV{HOME}>, overridable by C<$EXTERNAL_REPOS_ALLOWED_ROOT>).
C<label> is required. C<hermes_port> is optional. Does not edit worktrees.json.
Returns C<{ ok =E<gt> 1, key, repo, label, hermes_port? }> or C<{ ok =E<gt> 0, error =E<gt> ... }>.

=cut

sub register_shared_external_repo {
    my ($self, $args) = @_;
    $args = {} unless $args && ref $args eq 'HASH';

    my $key = defined $args->{key} ? lc($args->{key}) : '';
    $key =~ s/^\s+|\s+$//g;
    unless ($key =~ /^[a-z0-9_-]+$/) {
        return { ok => 0, error => 'Key must be lowercase letters, digits, underscore or hyphen.' };
    }

    my $label = defined $args->{label} ? $args->{label} : '';
    $label =~ s/^\s+|\s+$//g;
    return { ok => 0, error => 'Label is required.' } unless length $label;
    return { ok => 0, error => 'Label is too long.' } if length $label > 120;
    return { ok => 0, error => 'Label contains invalid characters.' } if $label =~ /[\x00-\x1f<>]/;

    my $repo = defined $args->{repo} ? $args->{repo}
             : defined $args->{path} ? $args->{path}
             : '';
    $repo =~ s/^\s+|\s+$//g;
    my $root = _external_repos_allowed_root();
    $root =~ s{/+$}{};
    # An empty root makes index($repo, "/") == 0 and would allow every absolute path.
    return { ok => 0, error => 'Allowed root is not configured.' } unless length $root;
    unless (length $repo && $repo =~ m{^/} && $repo !~ m{/\.\.(?:/|$)}
            && ($repo eq $root || index($repo, "$root/") == 0)) {
        return { ok => 0, error => "Path must be an absolute path under $root." };
    }
    my $real = eval { Cwd::realpath($repo) };
    unless ($real && -d $real && ($real eq $root || index($real, "$root/") == 0)) {
        return { ok => 0, error => "Path does not exist or is not a directory under $root." };
    }
    unless (-e "$real/.git") {
        return { ok => 0, error => 'Path is not a git repository.' };
    }

    my $port;
    my $hp = $args->{hermes_port};
    if (defined $hp && $hp ne '') {
        unless ($hp =~ /^\d+$/ && $hp >= 1 && $hp <= 65535) {
            return { ok => 0, error => 'hermes_port must be an integer 1-65535.' };
        }
        $port = int($hp);
    }

    my $file = _external_repos_registry_path();
    return { ok => 0, error => 'Shared registry path is not configured.' }
        unless defined $file && length $file;

    my $dir = $file;
    $dir =~ s{/[^/]+$}{};
    if (length $dir && !-d $dir) {
        require File::Path;
        my $ok_dir = eval { File::Path::make_path($dir); 1 };
        return { ok => 0, error => "Cannot create registry directory $dir: $@" }
            unless $ok_dir && -d $dir;
    }

    my $entry  = { repo => $real, label => $label };
    $entry->{hermes_port} = $port if defined $port;

    # Lock a sibling, not the registry file. _write_registry_file renames a
    # temp into place, so a flock on $file would stick to the old inode.
    my $lock = $file . '.lock';
    open my $lfh, '>>', $lock or do {
        my $err = $!;
        $self->_ext_repo_log("Cannot lock shared registry: $err");
        return { ok => 0, error => "Cannot lock shared registry: $err" };
    };
    unless (flock($lfh, LOCK_EX)) {
        my $err = $!;
        close $lfh;
        $self->_ext_repo_log("Cannot lock shared registry: $err");
        return { ok => 0, error => "Cannot lock shared registry: $err" };
    }

    my $shared = _shared_external_repos();
    $shared->{$key} = $entry;

    my $ok = eval { _write_registry_file($file, $shared); 1 };
    my $write_err = $@;
    close $lfh;
    unless ($ok) {
        # Caller flashes $error. This log is what the audit trail sees.
        $self->_ext_repo_log("Failed to write shared registry: $write_err");
        return { ok => 0, error => "Failed to write shared registry: $write_err" };
    }

    my $out = { ok => 1, key => $key, repo => $real, label => $label };
    $out->{hermes_port} = $port if defined $port;
    return $out;
}

# Lock/write failures are returned to the admin flash. The audit trail only
# sees log_with_details, so those failures are logged here. $c is not in scope.
# The eval guards the logger only: a logging failure must not replace the
# error this method returns to the caller.
sub _ext_repo_log {
    my ($self, $msg) = @_;
    eval {
        return unless $self && $self->can('logging');
        my $log = $self->logging;
        return unless $log;
        $log->log_with_details(undef, 'error', __FILE__, __LINE__,
            'register_shared_external_repo', $msg);
    };
}

# Build the worktree/develop-server registry for UI surfaces (the planning tab's
# "Branch Servers" panel, the Git dashboard's "Develop Servers" card, etc.). This is
# the SINGLE canonical builder — the planning tab and the Git dashboard must both call
# it so they can never drift apart. Returns [ { name, port, label, url, cmd }, ... ]
# with `main` first (port 3001), then every branch from root/config/worktrees.json
# sorted by name. `cmd` is the one launch form used everywhere:
#   cd <base_dir>/<branch>/Comserv/Comserv && CATALYST_DEBUG=1 COMSERV_NO_HEALTH_LOG=1 perl script/comserv_server.pl -p <port> -r
=head2 worktree_branches()

Public view of C<root/config/worktrees.json>: C<{ base_dir => ..., branches => { <key> => { port, label, ... } } }>.
C<build_worktree_list> carries only the display fields (name/port/label/url/cmd); callers that have to find each
checkout ON DISK — e.g. Planning's C</planning/branch_sync> endpoint behind the Branch Servers card's Refresh
button — need the registry key and the base dir. Read-only, never dies on a malformed file.

=cut

sub worktree_branches {
    my ($self) = @_;
    my $cfg  = eval { _worktree_config() } || {};
    my $base = $cfg->{base_dir} // ($ENV{HOME} ? "$ENV{HOME}/.comserv/worktrees" : '');
    return { base_dir => $base, branches => ($cfg->{branches} // {}) };
}

# BranchServerControl (per-branch start/stop/restart) consumes the same path/port, so
# the list, the launch command, and the running server all agree.
sub build_worktree_list {
    my ($self) = @_;
    # Read only. Replacing a private registry is a write. It runs from
    # create_worktree, not from every page that lists servers.
    my @list;

    my $base = eval { worktree_base_dir() } // "$ENV{HOME}/.comserv/worktrees";
    push @list, {
        name  => 'main',
        port  => 3001,
        label => 'MAIN',
        url   => '/planning/daily',
        cmd   => 'cd /home/shanta/PycharmProjects/comserv2/Comserv && CATALYST_DEBUG=1 perl script/comserv_server.pl -p 3001 -r',
        # Isolated dashboard for main. Do not use `hermes chat -w`.
        hermes_cmd => 'cd /home/shanta/PycharmProjects/comserv2 && hermes dashboard --isolated --host 0.0.0.0 --port 9119 --no-open --skip-build',
        hermes_port => 9119,
        hermes_cwd => '/home/shanta/PycharmProjects/comserv2',
    };

    my $cfg = eval { _worktree_config() } // { branches => {} };
    my $branches = $cfg->{branches} // {};
    for my $name (sort keys %$branches) {
        my $b = $branches->{$name} // {};
        my $hp = eval {
            require Comserv::Util::BranchServerControl;
            Comserv::Util::BranchServerControl->new->hermes_port_for($name, $b->{port} // 0);
        } || (9100 + int(($b->{port} // 0) % 100));
        push @list, {
            name  => $name,
            port  => $b->{port} // 0,
            label => $b->{label} // $name,
            url   => $b->{url}   // '/planning/daily',
            cmd   => "cd $base/$name/Comserv/Comserv && CATALYST_DEBUG=1 COMSERV_NO_HEALTH_LOG=1 perl script/comserv_server.pl -p "
                   . ($b->{port} // 0) . ' -r',
            # Branch Hermes: isolated dashboard in the worktree git root so
            # .hermes.md loads and 9119 (main) is not reused. No hermes -w.
            hermes_port => $hp,
            hermes_cmd => "cd $base/$name/Comserv && hermes dashboard --isolated --host 0.0.0.0 --port $hp --no-open --skip-build",
            hermes_cwd => "$base/$name/Comserv",
            project_id => $b->{project_id} // undef,
            host       => $b->{host} // undef,
            sitename   => $b->{sitename} // undef,
            origin     => ($b->{host} && $b->{port})
                ? ("http://" . $b->{host} . ":" . $b->{port})
                : undef,
        };
    }

    # Repos that are not Comserv checkouts. No Catalyst port, no server cmd.
    # The row is a git + Hermes target only. Files stay in their own tree.
    # Union of the shared registry and this checkout's worktrees.json
    # (per-checkout wins on a key clash).
    my $ext = eval { _merged_external_repos() } || {};
    if (ref $ext eq 'HASH') {
        for my $name (sort keys %$ext) {
            my $b = $ext->{$name} || {};
            next unless ref $b eq 'HASH';
            my $repo = $b->{repo} || '';
            next unless $repo =~ m{^/};
            my $live = '';
            if (-e "$repo/.git" && open my $fh, '-|', 'git', '-C', $repo, 'branch', '--show-current') {
                $live = <$fh> // '';
                close $fh;
                chomp $live;
            }
            my $label = $b->{label} || $name;
            $label .= " · $live" if $live;
            my $hp = int($b->{hermes_port} || 0);
            push @list, {
                name        => lc($name),
                port        => 0,
                label       => $label,
                url         => '/admin/git?target=' . lc($name),
                cmd         => $repo,
                external    => 1,
                repo        => $repo,
                hermes_port => $hp,
                hermes_cwd  => $repo,
                hermes_cmd  => "cd '$repo' && hermes dashboard --isolated --host 0.0.0.0 --port $hp --no-open --skip-build",
                git_target  => lc($name),
            };
        }
    }
    return \@list;
}

# NOTE: the old hardcoded WORKTREE_PORTS hash has been REMOVED. The single source
# of truth for branch->port is root/config/worktrees.json. A deleted/non-JSON port
# must NEVER be resurrected from a static map (user rule: removed ports stay removed
# so they can be reused). If a branch is not in the JSON, its port is 0.

=head2 next_free_port($c)

Scan upward from the configured floor (port_start, default 4000) for the first
port not already assigned to a branch in worktrees.json. Port 4000 itself is
treated as occupied if anything is listening there; the caller's JSON is the
authority for what is taken. Returns the first free integer > floor.

=cut

sub next_free_port {
    my ($self_or_c) = @_;
    # Read the file fresh (never the cache) so concurrent writers can't collide.
    my $cfg  = _worktree_json_fresh();
    my $floor = $cfg->{port_start} // 4000;
    $floor = 4000 if $floor !~ /^\d+$/ || $floor < 4000;
    # Port 4000 is occupied by a live instance; never hand it out. The first
    # usable port is one above the floor (your rule: first available AFTER 4000).
    my $start = $floor < 4001 ? 4001 : $floor;
    my %taken;
    if ($cfg->{branches}) {
        for my $b (keys %{ $cfg->{branches} }) {
            my $p = $cfg->{branches}{$b}{port};
            $taken{$p} = 1 if $p && $p =~ /^\d+$/;
        }
    }
    my $p = $start;
    $p++ while $taken{$p};   # first port >= start not already in the JSON
    return $p;
}

=head2 create_worktree($c, $branch, \%opts)

The isolation primitive. In one call:
  1. create the branch from $opts{parent} (default 'main') if it does not exist,
  2. git worktree add <base_dir>/<branch>/Comserv <branch>,
  3. assign the next free port (next_free_port),
  4. append { port, label, url } to root/config/worktrees.json,
  5. return { success, branch, port, path, cmd }.

The branch-servers list reads the JSON, so it refreshes automatically.
Never renames or deletes an existing branch.

=cut

sub create_worktree {
    my ($self, $c, $branch, $opts) = @_;
    $opts //= {};
    my $res = { success => 0, action => 'create_worktree', branch => $branch };

    unless ($branch && $branch =~ /^[A-Za-z0-9._\/-]+$/) {
        $res->{error} = 'A valid branch name is required.';
        return $res;
    }
    my $cfg    = _worktree_config();
    my $base   = $cfg->{base_dir} // "$ENV{HOME}/.comserv/worktrees";
    my $wt_dir = "$base/$branch/Comserv";
    my $parent = $opts->{parent} // 'main';

    # 1) branch (create from parent if missing)
    my $have = $self->_run($c, 'branch', '--list', '--no-color', $branch);
    if (!$have->{success} || $have->{output} !~ /\b\Q$branch\E\b/) {
        my $cr = $self->_run($c, 'branch', $branch, $parent);
        unless ($cr->{success}) {
            $res->{error} = "Failed to create branch '$branch' from '$parent': " . ($cr->{error} // $cr->{output});
            return $res;
        }
    }

    # 2) worktree add
    if (-d $wt_dir) {
        $res->{error} = "Worktree dir already exists: $wt_dir";
        return $res;
    }
    my $ar = $self->_run($c, 'worktree', 'add', $wt_dir, $branch);
    unless ($ar->{success}) {
        $res->{error} = "git worktree add failed: " . ($ar->{error} // $ar->{output});
        return $res;
    }

    # Per-worktree git identity (author/committer label for this bot). Non-fatal.
    # Mapping: root/config/bot_identities.json (default "<branch> bot <branch@workstation.local>").
    eval { require Comserv::Util::BotIdentity; Comserv::Util::BotIdentity->apply($wt_dir, $branch) }
        or do { $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'create_worktree',
                    "Could not set per-worktree git identity for '$branch'") };

    # The registry is excluded from git, so the new checkout does not receive it.
    # Link it at the file that checkout's app reads. A private regular copy is
    # merged (missing rows only) and copied aside, then replaced with a symlink.
    $self->_ensure_worktree_config_link($c, "$wt_dir/Comserv");
    # Sibling checkouts are healed here, on the write that already touches the
    # registry. build_worktree_list must not do this.
    $self->_repair_all_worktree_config_links($c);

    # 3) port + 4) persist to JSON
    # next_free_port already skips every port claimed in the current JSON. But between
    # reading the config and writing it back, another request (on a different worker)
    # could claim the same port. To be safe, re-read the live JSON right before writing
    # and, if our chosen port was taken in the meantime, pick the next free one again.
    # We then MERGE our branch into the current on-disk map (rather than overwriting the
    # whole file) so a concurrent writer's new branch is not lost.
    my $port = $self->next_free_port($c);
    my $label = $opts->{label} // $branch;
    my $url   = $opts->{url}   // '/planning/daily';

    my $live = _worktree_json_fresh();
    if ($live->{branches} && $live->{branches}{$branch}) {
        # existing entry (e.g. re-run) — keep its port
        $port = $live->{branches}{$branch}{port};
    }
    elsif ($live->{branches}) {
        my %taken = map { $_ => 1 }
            grep { defined && /^\d+$/ }
            map { $live->{branches}{$_}{port} } keys %{ $live->{branches} };
        $port = 4001 if $port !~ /^\d+$/ || $port < 4001;
        $port++ while $taken{$port};
    }
    $live->{branches} //= {};
    $live->{branches}{$branch} = { port => $port, label => $label, url => $url };
    unless (_save_worktree_config($self, $live)) {
        $res->{error} = 'Failed to write worktrees.json';
        return $res;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_worktree',
        "Created worktree branch='$branch' parent='$parent' port=$port path=$wt_dir");

    $res->{success} = 1;
    $res->{port}    = $port;
    $res->{path}    = $wt_dir;
    # The Catalyst app lives one level deeper: the worktree checkout is the
    # comserv2 repo, and the app dir is <wt_dir>/Comserv (where script/ lives).
    my $app_dir = "$wt_dir/Comserv";
    $res->{cmd}     = "cd $app_dir && CATALYST_DEBUG=1 COMSERV_NO_HEALTH_LOG=1 perl script/comserv_server.pl -p $port -r";
    return $res;
}

=head2 remove_worktree($c, $branch)

Inverse of create_worktree (user rule 3): remove the worktree checkout, delete
the branch from git, and drop the JSON entry so its port is freed for reuse.
main is never touched.

=cut

sub remove_worktree {
    my ($self, $c, $branch) = @_;
    my $res = { success => 0, action => 'remove_worktree', branch => $branch };
    return $res->{error} = 'Refusing to remove main.' if $branch eq 'main';

    my $cfg    = _worktree_config();
    my $base   = $cfg->{base_dir} // "$ENV{HOME}/.comserv/worktrees";
    my $wt_dir = "$base/$branch/Comserv";

    # remove the checkout
    if (-d $wt_dir) {
        my $rr = $self->_run($c, 'worktree', 'remove', $wt_dir, '--force');
        unless ($rr->{success}) {
            $res->{error} = "worktree remove failed: " . ($rr->{error} // $rr->{output});
            return $res;
        }
    }
    # delete the branch
    my $br = $self->_run($c, 'branch', '-D', $branch);
    unless ($br->{success}) {
        $res->{error} = "branch delete failed: " . ($br->{error} // $br->{output});
        # still try to drop the JSON entry below
    }
    # free the port
    if ($cfg->{branches} && $cfg->{branches}{$branch}) {
        delete $cfg->{branches}{$branch};
        _save_worktree_config($self, $cfg);
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'remove_worktree',
        "Removed worktree branch='$branch' dir=$wt_dir");
    $res->{success} = 1;
    return $res;
}

# Point a checkout at the one excluded registry the primary tree already reads.
# worktrees.json is not in git, so a merge cannot carry it and must not see it.
# A private regular file is how branches drifted. Missing rows are copied into
# the canonical file first (canonical wins on a conflict). The private bytes are
# copied aside, then the name becomes a symlink. A path that is the canonical
# file (same string or same realpath, including a directory symlink) is never
# removed. unlink() is used only on a symlink, which removes the link, not the
# target. open() follows the symlink, so a later save writes the shared registry.
# Returns 1 when this checkout reads the canonical file.
sub _ensure_worktree_config_link {
    my ($self, $c, $app_dir) = @_;
    return 0 unless $app_dir;
    my $canonical = _canonical_worktree_config_path();
    return 0 unless -e $canonical && !-l $canonical;
    my $dest = "$app_dir/root/config/worktrees.json";
    # Same file via a symlinked checkout directory. Do not unlink it.
    return 1 if _same_registry_file($dest, $canonical);
    # A correct link, including a relative target, is left alone. Resolve a
    # relative target against the link's directory, never against cwd.
    return 1 if _link_points_at($dest, $canonical);
    unless (-d "$app_dir/root/config") {
        $self->_wt_cfg_log($c, 'warn', "worktrees.json link skipped: $app_dir/root/config missing");
        return 0;
    }
    if (-e $dest && !-l $dest) {
        return 0 unless $self->_absorb_private_worktree_config($c, $dest, $canonical);
        my $backup = $self->_copy_private_registry_aside($c, $app_dir, $dest);
        return 0 unless $backup;
        unless (unlink $dest) {
            $self->_wt_cfg_log($c, 'warn',
                "worktrees.json private copy kept; backup is $backup; unlink failed: $dest: $!");
            return 0;
        }
        unless (symlink $canonical, $dest) {
            my $err = $!;
            my $action = _registry_link_failure_action($dest, $canonical);
            # copy() follows a symlink. If another worker already linked $dest
            # at the canonical file, copying the backup here would overwrite
            # that registry with the stale private copy.
            if ($action eq 'restore') {
                copy($backup, $dest);
                $self->_wt_cfg_log($c, 'warn',
                    "worktrees.json link failed, private copy restored: $dest: $err");
                return 0;
            }
            if ($action eq 'already') {
                $self->_wt_cfg_log($c, 'info', "worktrees.json link already present: $dest");
                return 1;
            }
            $self->_wt_cfg_log($c, 'warn',
                "worktrees.json link failed; dest left untouched: $dest: $err");
            return 0;
        }
        $self->_wt_cfg_log($c, 'info',
            "replaced private worktrees.json with symlink: $dest (backup $backup)");
        return 1;
    }
    if (-l $dest) {
        unless (unlink $dest) {
            $self->_wt_cfg_log($c, 'warn', "worktrees.json wrong link not replaced: $dest: $!");
            return 0;
        }
    }
    unless (symlink $canonical, $dest) {
        $self->_wt_cfg_log($c, 'warn', "worktrees.json link failed: $dest -> $canonical: $!");
        return 0;
    }
    return 1;
}

sub _wt_cfg_log {
    my ($self, $c, $level, $msg) = @_;
    eval {
        return unless $self && $self->can('logging');
        my $log = $self->logging;
        return unless $log;
        $log->log_with_details($c, $level, __FILE__, __LINE__, 'wt_cfg_link', $msg);
    };
}

# 1 when $link's target is the canonical file. A relative target is resolved
# from the directory that holds the link, not from the process cwd.
sub _link_points_at {
    my ($link, $canonical) = @_;
    return 0 unless defined $link && -l $link;
    my $target = readlink $link;
    return 0 unless defined $target && length $target;
    return 1 if $target eq $canonical;
    my $abs = $target;
    unless ($abs =~ m{^/}) {
        my $dir = $link;
        $dir =~ s{/[^/]+$}{};
        $abs = "$dir/$target";
    }
    return _same_registry_file($abs, $canonical);
}

# What to do after symlink() fails. Restore only when the name is missing or is
# a regular file. A symlink, including a dangling one (-e is false, -l is true),
# is never a copy target: copy() would follow it into the canonical file.
sub _registry_link_failure_action {
    my ($dest, $canonical) = @_;
    return 'already' if _link_points_at($dest, $canonical);
    return 'restore' if !-l $dest;
    return 'leave';
}

# Copy missing keys from a private registry into the canonical file.
# Canonical wins when both have the key. Returns 0 when the private file is
# not a JSON object. The caller must leave that file in place.
sub _absorb_private_worktree_config {
    my ($self, $c, $private, $canonical) = @_;
    my $raw = do {
        local $/;
        open my $in, '<', $private or do {
            $self->_wt_cfg_log($c, 'warn', "worktrees.json private copy unreadable: $private: $!");
            return 0;
        };
        <$in>;
    };
    my $priv = eval { decode_json($raw // '') };
    unless ($priv && ref $priv eq 'HASH') {
        $self->_wt_cfg_log($c, 'warn',
            "worktrees.json private copy is not a JSON object; left in place: $private");
        return 0;
    }
    my $added = eval {
        open my $fh, '+<', $canonical or die "open $canonical: $!";
        flock($fh, LOCK_EX) or die "lock $canonical: $!";
        my $disk_raw = do { local $/; <$fh> };
        my $disk = decode_json($disk_raw // '');
        die "canonical registry is not a JSON object" unless $disk && ref $disk eq 'HASH';
        my $n = _merge_registry_missing($disk, $priv);
        if ($n) {
            _write_registry_file($canonical, $disk);
            $_wt_config       = undef;
            $_wt_config_mtime = undef;
        }
        close $fh or die "close $canonical: $!";
        $n;
    };
    if ($@) {
        $self->_wt_cfg_log($c, 'warn',
            "refusing to replace private worktrees.json; merge failed: $private: $@");
        return 0;
    }
    $self->_wt_cfg_log($c, 'info', "merged $added registry key(s) from $private") if $added;
    return 1;
}

# Stable key order, pretty, same bytes _save_worktree_config writes.
sub _encode_registry {
    my ($obj) = @_;
    return JSON::MaybeXS->new->canonical->pretty->utf8->encode($obj);
}

# Temp file in the same directory, then rename. A crash leaves the previous
# registry intact. close is checked so a short write is not renamed into place.
sub _write_registry_file {
    my ($path, $obj) = @_;
    my $tmp = $path . '.tmp.' . $$;
    open my $out, '>', $tmp or die "open $tmp: $!";
    print $out _encode_registry($obj) or die "write $tmp: $!";
    close $out or die "close $tmp: $!";
    rename $tmp, $path or do {
        my $err = $!;
        unlink $tmp;
        die "rename $tmp to $path: $err";
    };
    return 1;
}

# Missing branch names, external_repos names, and top-level keys are copied.
# An existing key is left as the canonical value. Returns how many keys were added.
sub _merge_registry_missing {
    my ($disk, $priv) = @_;
    my $n = 0;
    for my $k (keys %$priv) {
        if (!exists $disk->{$k}) {
            $disk->{$k} = $priv->{$k};
            $n++;
            next;
        }
        next unless ref($disk->{$k}) eq 'HASH' && ref($priv->{$k}) eq 'HASH';
        for my $name (keys %{ $priv->{$k} }) {
            next if exists $disk->{$k}{$name};
            $disk->{$k}{$name} = $priv->{$k}{$name};
            $n++;
        }
    }
    return $n;
}

# Private bytes go outside every checkout so a later select-all cannot commit them.
sub _copy_private_registry_aside {
    my ($self, $c, $app_dir, $dest) = @_;
    my $dir = ($ENV{HOME} && length $ENV{HOME})
        ? "$ENV{HOME}/.comserv/worktree-config-backups"
        : '/tmp/comserv-worktree-config-backups';
    mkdir $dir unless -d $dir;
    unless (-d $dir) {
        $self->_wt_cfg_log($c, 'warn', "worktrees.json backup dir missing: $dir");
        return;
    }
    my $label = $app_dir;
    $label =~ s{^/}{};
    $label =~ s{/}{_}g;
    my $backup = "$dir/$label-" . time . "-$$.json";
    unless (copy($dest, $backup)) {
        $self->_wt_cfg_log($c, 'warn', "worktrees.json backup failed: $dest -> $backup: $!");
        return;
    }
    return $backup;
}

# Heal every checkout under the worktree base. Idempotent. A correct symlink is
# a stat and a return, no write. Does not call _worktree_config (that would
# recurse if a reader ever called this). A failed checkout is logged; the loop
# continues so one bad dir does not hide the rest.
sub _repair_all_worktree_config_links {
    my ($self, $c) = @_;
    my $base = $ENV{HOME} ? "$ENV{HOME}/.comserv/worktrees" : '';
    return 1 unless $base && -d $base;
    opendir my $dh, $base or return 0;
    my @names = readdir $dh;
    closedir $dh;
    my $ok = 1;
    for my $name (@names) {
        next if $name eq '.' || $name eq '..';
        my $app = "$base/$name/Comserv/Comserv";
        $app = "$base/$name/Comserv" unless -d "$app/root/config";
        next unless -d "$app/root/config";
        my $linked = eval { $self->_ensure_worktree_config_link($c, $app) };
        if ($@ || !$linked) {
            $ok = 0;
            $self->_wt_cfg_log($c, 'warn',
                "worktrees.json link not healed: $app" . ($@ ? ": $@" : ''));
        }
    }
    return $ok ? 1 : 0;
}

# Write the in-memory worktree config back to root/config/worktrees.json and
# clear the cache so the next read picks up the change. Returns 1 on success.
sub _save_worktree_config {
    my ($self, $cfg) = @_;
    my $file = _worktree_config_path();

    # Never let a caller erase keys it does not own. worktrees.json is gitignored and
    # hand-edited, so a dropped key has no history to restore from. Callers own
    # base_dir/branches (create_worktree/remove_worktree); everything else registered
    # on disk — external_repos (git+Hermes targets that are not Comserv worktrees) and
    # update_all_skip — is copied back unless the caller changed it explicitly.
    if (ref $cfg eq 'HASH') {
        my $disk = eval { _worktree_json_fresh() } || {};
        for my $k (sort keys %$disk) {
            next if exists $cfg->{$k};
            $cfg->{$k} = $disk->{$k};
        }
    }

    my $ok = eval {
        _write_registry_file($file, $cfg);
        1;
    };
    if ($ok) { $_wt_config = $cfg; }
    else {
        my $err = $@;
        if ($self && $self->can('logging')) {
            $self->logging->log_with_details(undef, 'warn', __FILE__, __LINE__, 'wt_cfg',
                "worktrees.json write failed: $err");
        }
    }
    return $ok ? 1 : 0;
}

sub _worktree_port {
    my ($branch) = @_;
    my $cfg = _worktree_config();
    if ($cfg->{branches} && $cfg->{branches}{$branch}) {
        return $cfg->{branches}{$branch}{port} // 0;
    }
    return 0;   # no static fallback — only the JSON knows ports
}

=head2 diff_against_main($c, $branch, $context)

Return the unified diff of $branch vs main (three-dot range main...$branch) with
$context lines of context per hunk (default 5). Used by the human review panel so
admins see exactly what the AI changed before merging.

=cut

sub diff_against_main {
    my ($self, $c, $branch, $context) = @_;
    $context //= 5;
    $context = 5 if $context !~ /^\d+$/ || $context < 0 || $context > 50;

    my $r = $self->_run($c, 'diff', "-U$context", 'main...' . $branch);
    return $r->{output} // '';
}

=head2 merge_branch($c, $branch)

Human-gated merge of $branch into the current branch (expected to be main) using
--no-ff so a merge commit is always created (auditable). Caller must have already
verified the branch is non-protected and tests are green. On conflict, --abort is
NOT auto-run here; the controller reports the conflict and offers abort.

Optional C<{ repo => $path, autostash => 1, skip_secret_guard => 1 }> options
allow the main-to-worktree dashboard path to use the same guarded merge
implementation without scanning the whole main history for secrets.

=cut

sub merge_branch {
    my ($self, $c, $branch, $opts) = @_;
    my $result = { success => 0, output => '', action => 'merge_branch' };

    $opts //= {};
    my $repo = $opts->{repo};   # optional explicit checkout (primary repo for merge_to_main)
    my $run_opts = $repo ? { repo => $repo } : {};
    my $checkout_label = $repo // 'this checkout';
    my $use_autostash = $opts->{autostash} ? 1 : 0;

    if (!$branch) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge',
            'merge_branch: branch name is required');
        $result->{error_msg} = "Branch name is required.";
        $result->{reason}    = 'missing_branch';
        return $result;
    }

    # Target branch must come from the checkout we merge INTO (main_repo when
    # landing a worktree branch), not the request's default worktree path.
    my $cur_r = $self->_run($c, 'branch', '--show-current', $run_opts);
    my $current = $cur_r->{output} // '';
    $current =~ s/\s+\z//;
    $current = 'unknown' unless length $current;
    $result->{target_branch} = $current;
    $result->{checkout_path} = $repo if $repo;

    if (($branch eq 'main'   && $current eq 'main')
     || ($branch eq 'master' && $current eq 'master')
     || ($branch eq 'Production' && $current eq 'Production')) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge',
            "merge_branch: refusing to merge protected branch '$branch' into itself");
        $result->{error_msg} = "Refusing to merge a protected branch into itself.";
        $result->{reason}    = 'protected_self_merge';
        return $result;
    }

    # Pre-flight dirty status so we can name files even when git is terse, and
    # so the browser can tell the user to fix MAIN (not the worktree) when the
    # merge target is the primary checkout.
    # See error-audit for uncommitted_on_main (2026-09-01 / 3d -> main): main
    # must be clean on primary; this preflight + conditional warn log prevents
    # spurious ERROR todos. CODER_READY for similar precondition cases.
    my $st = $self->_run($c, 'status', '--porcelain', $run_opts);
    my $st_out = join("\n", grep { defined && length }
        $st->{output}, $st->{error});
    my @dirty;
    for my $line (split /\n/, $st_out // '') {
        next unless $line =~ /\S/;
        # porcelain: XY PATH or XY ORIG -> PATH
        my $path = $line;
        $path =~ s/^\s*[0-9A-Za-z?!. ]{1,2}\s+//;
        $path =~ s/^.* -> //;   # renames
        $path =~ s/\s+\z//;
        push @dirty, $path if length $path;
    }
    my %seen_d; @dirty = grep { !$seen_d{$_}++ } @dirty;
    $result->{uncommitted_files} = \@dirty if @dirty;

    # Never invoke a second merge while the target is already mid-merge or has
    # unmerged index entries. Git's wording for this state varies ("unmerged
    # files", "unmerged paths", or "You have not concluded your merge");
    # checking the repository state before invoking git avoids the generic
    # exit=2 audit todo and gives the operator the actual recovery action.
    my $target_state = $self->merge_target_state($c, $repo);
    unless ($target_state->{success}) {
        $result->{reason}    = 'target_state_unavailable';
        $result->{error_msg} = $target_state->{error_msg}
            || "Cannot inspect merge state for $checkout_label.";
        $result->{fix_hint}  = 'Verify the target checkout exists and is readable, then retry.';
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'git_merge',
            "merge_branch: target state unavailable repo=" . ($repo // 'default')
            . " detail=" . ($result->{error_msg} // ''));
        return $result;
    }
    if ($target_state->{merge_in_progress} || @{ $target_state->{unmerged_files} || [] }) {
        my @files = @{ $target_state->{unmerged_files} || [] };
        $result->{reason}         = 'merge_in_progress';
        $result->{conflict}       = 1;
        $result->{conflict_files} = \@files if @files;
        $result->{error_msg} = @files
            ? "Cannot start merge of '$branch': the target checkout already has an unresolved merge "
              . "involving " . join(', ', @files) . '.'
            : "Cannot start merge of '$branch': the target checkout already has a merge in progress.";
        $result->{fix_hint} =
            'Resolve and commit the existing merge, or use Merge Abort on the target checkout, then retry.';
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge',
            "merge_branch: refused nested/incomplete merge branch='$branch' repo="
            . ($repo // 'default') . " files=" . join(',', @files));
        return $result;
    }

    # 2026-11-19 (Shanta approved): main->branch no longer auto-stashes. A stash
    # left behind on conflict is shared by every worktree and was later popped
    # into the wrong branch (42 stranded autostash entries). Refuse a dirty
    # target instead, the same way "Update all from main" skips one.
    # Untracked files do not count: git itself refuses if one would be overwritten.
    my @tracked_dirty = map { my $l = $_; $l =~ s/^\s*[0-9A-Za-z.!? ]{1,2}\s+//; $l =~ s/^.* -> //; $l }
                        grep { /\S/ && !/^\?\?/ } split /\n/, ($st->{output} // '');
    # Trial snapshots are rewritten in every checkout. A dirty copy must not
    # refuse the merge, and a tracked copy on main is re-added on the next sync.
    # Untrack keeps the file on disk.
    if (grep { $self->data_entry_runtime_path($_) } @tracked_dirty) {
        my $u = $self->commit_untrack_runtime_trials($c, $repo);
        unless ($u->{success}) {
            $result->{uncommitted} = 1;
            $result->{reason}    = 'uncommitted';
            $result->{error_msg} = "Could not untrack runtime trial state before merge: " . ($u->{error} || '');
            $result->{fix_hint}  = 'Retry Merge. If it still refuses, tick Comserv/data/ai_trials/*.state.json, Untrack + gitignore, commit. A "No secrets detected" line is a clean scan, not the reason.';
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge', $result->{error_msg});
            return $result;
        }
        @tracked_dirty = grep { !$self->data_entry_runtime_path($_) } @tracked_dirty;
    }
    my $merging_main = ($branch eq 'main' || $branch eq 'master');
    my $on_main = ($current eq 'main' || $current eq 'master');
    if ($merging_main || $on_main) {
        my $main_repo = $on_main ? $repo : $self->main_repo_path($c);
        if ($main_repo || $on_main) {
            my $u = $self->commit_untrack_runtime_trials($c, $main_repo);
            unless ($u->{success}) {
                $result->{uncommitted} = 1;
                $result->{reason}    = 'uncommitted_on_main';
                $result->{error_msg} = "Could not untrack runtime trial state on main: " . ($u->{error} || '');
                $result->{fix_hint}  = 'Retry Merge. If it still refuses, on :3001 /admin/git tick Comserv/data/ai_trials/*.state.json, Untrack + gitignore, commit. A "No secrets detected" line is a clean scan, not the reason.';
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge', $result->{error_msg});
                return $result;
            }
        }
    }
    if ($opts->{refuse_dirty} && @tracked_dirty) {
        my @dirty = @tracked_dirty;
        $result->{uncommitted} = 1;
        $result->{reason}      = 'uncommitted';
        $result->{error_msg}   = "Merge not started: $checkout_label has uncommitted changes ("
            . join(', ', @dirty[0 .. ($#dirty > 11 ? 11 : $#dirty)]) . ($#dirty > 11 ? ' ...' : '')
            . "). Commit or stash first, then retry Merge main.";
        $result->{fix_hint}    = "Commit (or Stash) the changes in $checkout_label on the Git page, then retry.";
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'git_merge',
            "merge_branch: refused dirty target branch='$branch' repo=" . ($repo // 'default')
            . " dirty=" . scalar(@dirty));
        return $result;
    }

    # Secret guard on the incoming merge diff (merge-base..branch). Refuse on a hit.
    unless ($opts->{skip_secret_guard}) {
        my $guard = $self->secret_guard($c, $repo, '--merge', $branch);
        unless ($guard->{ok}) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge',
                "merge_branch: secret guard refused merging '$branch' into $current");
            $result->{error_msg} = "Merge refused by secret guard: '$branch' would bring in a key/secret file. "
                                 . "Only the primary DB key belongs in the env; other keys belong in the database.\n"
                                 . ($guard->{remediation} || $guard->{output} // q{});
            $result->{output}    = $guard->{output} // q{};
            $result->{hits}      = $guard->{hits} || [];
            $result->{reason}    = 'secret_guard';
            return $result;
        }
    }

    my @merge_argv = ('merge', '--no-ff');
    push @merge_argv, '--autostash' if $use_autostash;
    push @merge_argv, $branch;
    my $trial_keep = $self->snapshot_runtime_trials($repo);
    my $r = $self->_run($c, @merge_argv, $run_opts);
    # CRITICAL: git prints almost all merge failures on stderr. _run keeps
    # stdout/stderr separate — reading only {output} produced the useless UI
    # message "Merge of 'helpdesk' failed" with no reason.
    my $out = join("\n", grep { defined && length }
        $r->{output}, $r->{error});
    $result->{output}    = $out;
    $result->{exit_code} = $r->{exit_code};
    $result->{autostash} = ($out =~ /Created autostash|Applied autostash/i) ? 1 : 0;
    $result->{autostash_conflict} = $use_autostash && $out =~ /Applying autostash resulted in conflicts|Could not reapply autostash|stash.*conflict/i
        ? 1 : 0;

    if ($r->{success}) {
        $result->{success}     = 1;
        $result->{success_msg} = "Merged '$branch' into $current"
            . ($repo ? " at $repo" : '') . '.';
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'git_merge',
            "merge_branch: merged '$branch' into $current"
            . ($repo ? " (repo=$repo)" : '') . ' (success)');
        $self->restore_runtime_trial_snapshots($c, $repo, $trial_keep);
        return $result;
    }

    # --- Classify failure for the browser + detailed log ---
    my $is_main_target = ($current eq 'main' || $current eq 'master'
        || (defined $repo && length $repo && $repo eq ($self->main_repo_path($c) // '')));

    if ($result->{autostash_conflict}) {
        $result->{reason}    = 'autostash_conflict';
        $result->{conflict}  = 1;
        $result->{error_msg} =
            "Git merged '$branch' into $current but could not reapply the target checkout's local work. "
          . "Those changes remain in the stash.";
        $result->{fix_hint} =
            'Resolve the autostash conflict in the target checkout, then use Stash Pop if needed.';
    }
    elsif ($out =~ /already used by worktree|already checked out/i) {
        $result->{reason}    = 'worktree_collision';
        $result->{error_msg} =
            "Git refused the merge because a branch is already checked out in another worktree. "
          . "Do not switch this checkout to main from a linked worktree — merge '$branch' "
          . "into the primary main checkout instead.";
        $result->{fix_hint} =
            "Use the primary repo Git dashboard (usually :3001 /admin/git) and merge "
          . "'$branch' → main there. Never run git checkout main inside a worktree.";
    }
    elsif ($out =~ /CONFLICT|Automatic merge failed/) {
        my $fin = $self->finish_merge_if_only_runtime_trials($c, $repo);
        if ($fin->{committed}) {
            $result->{success} = 1;
            $result->{output} = "Merge of '$branch' into $current completed. "
                . "Untracked runtime trial state (kept on disk): "
                . join(', ', @{$fin->{dropped} || []});
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'git_merge', $result->{output});
            $self->restore_runtime_trial_snapshots($c, $repo, $trial_keep);
            return $result;
        }
        if ($fin->{applied} && !@{$fin->{remaining} || []}) {
            $result->{conflict}  = 1;
            $result->{reason}    = 'conflict';
            $result->{error_msg} = "Trial state was untracked, but the merge commit was refused: "
                . ($fin->{error} || 'unknown') . " Commit the merge from the Git page, or abort.";
            $result->{fix_hint}  = "Commit the merge on the Git page (the trial files are already untracked), or Abort.";
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge', $result->{error_msg});
            $self->restore_runtime_trial_snapshots($c, $repo, $trial_keep);
            return $result;
        }
        $result->{conflict} = 1;
        $result->{reason}   = 'conflict';
        my @files = $out =~ /Merge conflict in ([^\s]+)/g;
        my %seenf; @files = grep { !$seenf{$_}++ } @files;
        $result->{conflict_files} = \@files if @files;
        $result->{error_msg} = @files
            ? "Merge conflict merging '$branch' into $current — conflicting files: "
              . join(', ', @files)
              . '. Resolve, commit, or abort the merge.'
            : "Merge conflict merging '$branch' into $current. Resolve in the target checkout, then commit (or abort).";
        $result->{fix_hint} = $is_main_target
            ? "Open the main checkout, resolve conflicts, commit the merge (or Abort on the Git dashboard)."
            : "Resolve conflicts in the worktree for $current, then commit or abort.";
    }
    elsif ($out =~ /Please commit or stash|local changes.*would be overwritten|untracked working tree files.*would be overwritten/i
        || (@dirty && $out !~ /\S/)) {
        # Prefer the dirty list when git blocked on WIP, or when porcelain shows
        # dirty and git gave us no stderr/stdout (do not assume WIP for every
        # failure while the tree happens to be dirty).
        $result->{uncommitted} = 1;
        $result->{reason}      = $is_main_target ? 'uncommitted_on_main' : 'uncommitted';
        my $file_bit = @dirty
            ? (' Dirty files: ' . join(', ', @dirty[0 .. ($#dirty > 11 ? 11 : $#dirty)])
               . ($#dirty > 11 ? ' …' : '') . '.')
            : '';
        if ($is_main_target) {
            $result->{error_msg} =
                "Cannot merge '$branch' into main: the main checkout has uncommitted changes"
              . ($repo ? " at $repo" : '')
              . ".$file_bit Commit or stash them on main, then retry the merge.";
            $result->{fix_hint} =
                "Go to the main branch server (typically http://workstation.local:3001/admin/git), "
              . "commit or stash the dirty files on main, then retry merging '$branch' into main. "
              . "Do not try to clean main from this worktree.";
        }
        else {
            $result->{error_msg} =
                "Merge blocked by uncommitted changes in $checkout_label.$file_bit "
              . "Commit or stash first, then retry.";
            $result->{fix_hint} =
                "Commit or stash WIP in $checkout_label, then retry.";
        }
    }
    elsif ($out =~ /not something we can merge|bad revision|unknown revision|invalid reference/i) {
        $result->{reason}    = 'missing_ref';
        $result->{error_msg} =
            "Cannot merge '$branch': git does not see that branch/ref from "
          . "$checkout_label ($current).";
        $result->{fix_hint} =
            "Confirm the branch exists (linked worktrees share refs). Fetch origin if needed, then retry.";
    }
    elsif ($out =~ /You have not concluded your merge|Merge with strategy|unmerged paths|unmerged files|index\.lock/i) {
        $result->{reason}    = 'merge_in_progress';
        $result->{conflict}  = 1 if $out =~ /unmerged|not concluded/i;
        $result->{error_msg} =
            "Cannot start merge of '$branch': the target checkout already has a merge "
          . "(or lock) in progress.";
        $result->{fix_hint} =
            "On the target checkout, finish the in-progress merge or use Merge Abort, then retry.";
    }
    elsif ($out =~ /commit-gate: BLOCKED|pre-merge-commit/i) {
        # The merge content applied cleanly but the *merge commit* was refused by
        # a git hook (commit-gate). Git leaves MERGE_HEAD behind, so the next
        # merge dies with "You have not concluded your merge" — and the dashboard
        # used to hide Abort here because it only revealed on conflicts, leaving
        # no way out of the half-merge. Roll it back: nothing was committed.
        my $first = '';
        for my $line (split /\n/, $out) {
            next unless defined $line && $line =~ /\S/;
            next if $line =~ /^\s*hint:/i;
            $first = $line;
            last;
        }
        $first =~ s/^\s+//;
        my $aborted = 0;
        if (_worktree_merge_in_progress($repo)) {
            my $a = $self->_run($c, 'merge', '--abort',
                (defined $repo && length $repo) ? { repo => $repo } : {});
            $aborted = $a->{success} ? 1 : 0;
            $self->logging->log_with_details($c, $aborted ? 'warn' : 'error',
                __FILE__, __LINE__, 'git_merge',
                "merge commit refused by hook; merge --abort "
                . ($aborted ? 'ok' : 'FAILED: ' . join(' ', grep { defined && length } $a->{output}, $a->{error})));
        }
        $result->{reason}            = 'commit_blocked';
        $result->{merge_in_progress} = _worktree_merge_in_progress($repo) ? 1 : 0;
        $result->{aborted}           = $aborted;
        $result->{error_msg} = "Merge of '$branch' into $current was applied but its merge commit "
            . "was refused by a git hook, so it was rolled back"
            . ($aborted ? '' : ' (the rollback also failed — use Abort merge)')
            . ": $first";
        $result->{fix_hint} = 'Fix the hook\'s cause (the text above names it), then retry the merge.';
        $self->restore_runtime_trial_snapshots($c, $repo, $trial_keep);
    }
    else {
        $result->{reason} = 'merge_failed';
        # A failed merge can still leave MERGE_HEAD behind; tell the UI so it can
        # offer Abort instead of leaving the checkout wedged (2026-12-14).
        $result->{merge_in_progress} = _worktree_merge_in_progress($repo) ? 1 : 0;
        my $first = '';
        for my $line (split /\n/, $out) {
            next unless defined $line && $line =~ /\S/;
            next if $line =~ /^\s*hint:/i;
            $first = $line;
            last;
        }
        $first =~ s/^\s+//;
        $result->{error_msg} = length $first
            ? "Merge of '$branch' into $current failed: $first"
            : "Merge of '$branch' into $current failed (exit "
              . ($r->{exit_code} // '?') . ').';
        $result->{fix_hint} =
            "See the detail below and the server log (git_merge). Fix the reported cause, then retry.";
    }

    # Always attach porcelain dirty list when we have it and reason is WIP-ish
    $result->{uncommitted} = 1 if @dirty && ($result->{reason} // '') =~ /uncommitted/;

    my $log_line = "merge_branch FAILED branch='$branch' into='$current'"
        . ($repo ? " repo=$repo" : '')
        . " reason=" . ($result->{reason} // 'unknown')
        . ($result->{conflict} ? ' conflict=1' : '')
        . ($result->{uncommitted} ? ' uncommitted=1' : '')
        . " exit=" . ($r->{exit_code} // '?')
        . " msg=" . ($result->{error_msg} // '')
        . " detail=" . substr($out // '', 0, 800);

    # Use 'warn' (not 'error') for expected precondition blockers so they do
    # not auto-create error-audit todos. A commit-gate refusal is one of
    # those: the merge commit was blocked on purpose and the half-merge is
    # rolled back above. Real failures and unexpected errors remain at 'error'.
    my $log_level = 'error';
    if (($result->{reason} // '') =~ /^(uncommitted|uncommitted_on_main|worktree_collision|merge_in_progress|missing_ref|autostash_conflict|commit_blocked)$/
        || $result->{conflict}) {
        $log_level = 'warn';
    }
    $self->logging->log_with_details($c, $log_level, __FILE__, __LINE__, 'git_merge', $log_line);
    $self->restore_runtime_trial_snapshots($c, $repo, $trial_keep);

    return $result;
}

=head2 merge_target_state($c, $repo)

Inspect the target checkout before starting a merge. A merge is not a safe
operation when C<MERGE_HEAD> exists or the index contains unmerged entries;
returning that state explicitly prevents a second merge from producing a
misleading generic Git failure.

=cut

sub merge_target_state {
    my ($self, $c, $repo) = @_;
    $repo ||= $self->repo_path($c);
    return {
        success    => 0,
        error_msg  => 'The merge target checkout could not be resolved.',
        unmerged_files => [],
    } unless defined $repo && length $repo;

    my $st = $self->_run($c, 'status', '--porcelain', { repo => $repo });
    return {
        success       => 0,
        error_msg     => 'Could not inspect the merge target checkout: '
                       . join(' ', grep { defined && length } $st->{output}, $st->{error}),
        repo          => $repo,
        unmerged_files => [],
    } unless $st->{success};

    my @unmerged;
    for my $line (split /\n/, $st->{output} // '') {
        if ($line =~ /^(?:DD|AU|UD|UA|DU|AA|UU)\s+(.*)$/) {
            push @unmerged, $1;
        }
    }
    return {
        success          => 1,
        repo             => $repo,
        merge_in_progress => _worktree_merge_in_progress($repo) ? 1 : 0,
        unmerged_files   => \@unmerged,
    };
}

=head2 merge_abort($c)

Cancel a conflicted in-progress merge via C<git merge --abort> (flag already
whitelisted in C<_run>). Returns { success, output }. If there is nothing to
abort, git exits cleanly and we report success with the (empty) output rather
than raising a false error.

=cut

=head2 merge_abort($c, %opts)

Abort a half-finished merge. The merge that needs aborting is NOT necessarily in
the checkout this server runs from: a branch -> main merge runs in the PRIMARY
checkout (L</main_repo_path>), while C<repo_path($c)> is only the worktree that
served the request. Aborting just C<repo_path> answered "No merge was in
progress" while MERGE_HEAD stayed in the main checkout, so every retry was
refused as "nested/incomplete merge" with no way out (2026-12-14). Sweep every
checkout this dashboard can see, and report exactly what was aborted.

Returns { success, success_msg | error_msg, output, aborted_repos }.

=cut

sub merge_abort {
    my ($self, $c, %opts) = @_;
    my $result = { success => 0, output => '', action => 'merge_abort' };

    my (@candidates, %seen);
    for my $cand ($opts{repo}, $self->repo_path($c), scalar $self->main_repo_path($c)) {
        next unless defined $cand && length $cand;
        next if $seen{$cand}++;
        next unless -d $cand;
        push @candidates, $cand;
    }
    unless (@candidates) {
        $result->{error_msg} = 'Could not resolve any checkout to abort a merge in.';
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'git_merge_abort', 'no candidate checkouts resolved');
        return $result;
    }

    my (@aborted, @failed);
    for my $repo (@candidates) {
        my $state = $self->merge_target_state($c, $repo);
        my $in_progress = ($state->{merge_in_progress} ? 1 : 0)
            || (@{ $state->{unmerged_files} || [] } ? 1 : 0);
        next unless $in_progress;

        # Git versions differ: some return 0 and some 128 for `merge --abort`;
        # judge by repository state, not by the exit code alone.
        my $r = $self->_run($c, 'merge', '--abort', { repo => $repo });
        my $after = $self->merge_target_state($c, $repo);
        my $still = ($after->{merge_in_progress} ? 1 : 0)
            || (@{ $after->{unmerged_files} || [] } ? 1 : 0);
        if ($r->{success} || !$still) {
            push @aborted, $repo;
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                'git_merge_abort', "aborted half-merge in $repo");
        }
        else {
            my $why = join(' ', grep { defined && length } $r->{output}, $r->{error});
            push @failed, "$repo: $why";
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
                'git_merge_abort', "merge --abort FAILED in $repo: $why");
        }
    }

    $result->{aborted_repos} = \@aborted;
    if (@failed) {
        $result->{error_msg} = 'Merge abort failed: ' . join('; ', @failed);
        $result->{output}    = $result->{error_msg};
    }
    elsif (@aborted) {
        $result->{success}     = 1;
        $result->{success_msg} = 'Merge aborted in ' . join(', ', @aborted) . '.';
        $result->{output}      = $result->{success_msg};
    }
    else {
        $result->{success}     = 1;
        $result->{success_msg} = 'No merge was in progress.';
        $result->{output}      = $result->{success_msg};
    }
    return $result;
}

=head2 run_test_gate($c, $branch)

Run script/test_gate.sh against the worktree checkout for $branch so the merge is
blocked unless tests are green. Returns { success, output }. The worktree checkout
path is derived from the standard layout; falls back to the repo root if unknown.

=cut

sub run_test_gate {
    my ($self, $c, $branch, $repo_override) = @_;
    my $repo = $repo_override // $self->repo_path($c);
    unless (defined $repo && length $repo) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'test_gate',
            'run_test_gate: could not resolve a repo path (no repo)');
        return { success => 0, output => 'no repo' };
    }

    # App dir is one level under the git root (<root>/Comserv). Worktree
    # checkouts are <base>/<branch>/Comserv (git root) with the app at
    # <base>/<branch>/Comserv/Comserv.
    my $app_dir_for = sub {
        my $root = shift;
        return -d "$root/Comserv" ? "$root/Comserv" : $root;
    };

    # Resolve the checkout we actually test via directory scan (not a
    # string-built path that can land one directory too high/low). For main
    # we use the app dir of $repo. Falls back to app_dir_for($repo) if the
    # branch has no worktree.
    my $checkout;
    if ($branch && $branch ne 'main') {
        $checkout = $self->worktree_checkout_dir($c, $branch);
    }
    $checkout = $app_dir_for->($repo) unless $checkout && -d $checkout;
    my $wt_dir = $checkout;

    # DIRTY-CHECKOUT GUARD: a merge gate run against a checkout with uncommitted
    # changes tests code the branch ref does NOT contain — the merge would land
    # different code than the gate approved. Fail EARLY with an explicit message
    # instead of a confusing downstream error (real 2026-08-22 case: uncommitted
    # changes in main's tree made the gate fail with a misleading script-path
    # error, and nothing pointed at the dirty tree as the cause).
    {
        my $st = $self->_run($c, 'status', '--porcelain', { repo => $wt_dir });
        my @dirty = grep { length } split /\n/, ($st->{output} // '');
        if (@dirty) {
            my $n = scalar @dirty;
            my $preview = join('; ', map { s/^\S+\s+//r } @dirty[0 .. ($n > 3 ? 2 : $n - 1)]);
            my $msg = "Test gate REFUSED: checkout '$wt_dir' has $n uncommitted change(s) "
                    . "($preview...). The gate would test code that is not committed to "
                    . "the branch being merged. Commit (or stash) the changes first, then re-run the gate.";
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'test_gate',
                "run_test_gate: dirty checkout for '$branch' — $n uncommitted changes");
            return { success => 0, dirty => 1, output => $msg };
        }
    }

    # The gate MUST run the canonical script shipped with the RUNNING app (the
    # one with this fix), NOT a per-worktree copy. Worktree copies are divergent
    # and can stale-false-pass (e.g. prove with zero existing test files exits 0,
    # so "no tests ran" looked like green). The only per-branch difference is
    # COMSERV_DIR, which tells the script WHICH checkout to test. Never fall back
    # to another repo's or the worktree's own script.
    my $app_script = ($c && $c->path_to('script'))
        ? $c->path_to('script')->stringify . '/test_gate.sh'
        : $app_dir_for->($repo) . '/script/test_gate.sh';
    my $script = $app_script;
    unless (-f $script) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'test_gate',
            "run_test_gate: test_gate.sh not found at $script");
        return { success => 0, output => "test_gate.sh not found at $script" };
    }

    # Pass the *target checkout* explicitly so the gate tests the branch being
    # merged (COMSERV_DIR honored by the script) and not the repo the script
    # file happens to live in.
    local $ENV{COMSERV_DIR} = $wt_dir;

    my $out = `bash "$script" --fast 2>&1`;
    my $code = $? >> 8;
    my $res = { success => ($code == 0 ? 1 : 0), output => $out // '' };

    # exit 2 from the script means a harness problem or a stale worktree with no
    # test suite (not a real test failure). Make that distinction explicit so the
    # UI doesn't show a misleading "fix tests" message for an un-mergeable branch.
    if ($code == 2) {
        $res->{stale} = 1;
        $res->{error_msg} = "Test gate could not run for '$branch': the worktree has no test suite. "
                          . "Update the branch from main (merge main into it) so it gains the tests, then re-run.";
    }
    return $res;
}

=head2 push_main($c)

Explicit, human-driven push of the current branch (expected main) to origin.
This restores the deliberate GitHub push that deploy.sh currently leaves disabled.

=cut

sub push_main {
    my ($self, $c) = @_;
    my $result = { success => 0, output => '', action => 'push_main' };

    my $branch = $self->get_current_branch($c);
    my $r = $self->_run($c, 'push', 'origin', $branch);
    $result->{output} = $r->{output};
    if ($r->{success}) {
        $result->{success}     = 1;
        $result->{success_msg} = "Pushed '$branch' to origin.";
    }
    else {
        $result->{error_msg} = "Push of '$branch' failed (see output).";
    }
    return $result;
}

=head2 catch_up_registered_worktrees($c, \%opts)

After main moves, fast-forward every registered worktree that has nothing of
its own. This is the only automatic main-into-branch update.

Rules (do not relax these):

=over

=item * Only keys in C<worktrees.json>. Not historical branches, not C<-bk>, not C<hermes/*>.

=item * C<git merge --ff-only main> inside that worktree. Never C<--no-ff>. A fast-forward moves the branch pointer and does not create a commit, so it cannot start the ping-pong loop.

=item * Skip a dirty tree. Do not autostash. Uncommitted agent work stays put.

=item * Skip a branch that is ahead of main. Those need a human freshen; a blind merge can conflict.

=item * Never merge any of these branches back to main from here.

=back

C<$opts->{dry_run}> classifies without moving refs. Returns
C<{ rows => [...], summary => $text }>. A row action is one of
C<fast_forwarded>, C<would_ff>, C<uptodate>, C<skipped_dirty>,
C<skipped_diverged>, C<missing>, C<failed>, C<skipped>.

=cut

sub catch_up_registered_worktrees {
    my ($self, $c, $opts) = @_;
    $opts //= {};
    my $dry = $opts->{dry_run} ? 1 : 0;

    my $cfg = eval { _worktree_config() } // {};
    my $base = $cfg->{base_dir} // "$ENV{HOME}/.comserv/worktrees";
    my $branches = $cfg->{branches} // {};
    my @rows;

    for my $key (sort keys %$branches) {
        my $dir = "$base/$key/Comserv";
        my $row = { key => $key, path => $dir, action => 'skipped' };

        unless (-e "$dir/.git") {
            $row->{action} = 'missing';
            $row->{reason} = 'no checkout';
            push @rows, $row;
            next;
        }

        my $b = $self->_run($c, 'branch', '--show-current', { repo => $dir });
        my $branch = $b->{output} // '';
        $branch =~ s/\s+\z//;
        $row->{branch} = $branch;
        if (!$b->{success} || !length $branch
                || $branch eq 'main' || $branch eq 'master') {
            $row->{reason} = 'not a feature branch';
            push @rows, $row;
            next;
        }

        # A merge already in flight must not be touched. ff-only would fail
        # and a later abort would be the wrong recovery. Read the worktree
        # gitdir file — do not `rev-parse MERGE_HEAD`. A missing MERGE_HEAD
        # exits non-zero and _run would file an error-audit todo per branch.
        if (_worktree_merge_in_progress($dir)) {
            $row->{action} = 'skipped';
            $row->{reason} = 'merge already in progress';
            push @rows, $row;
            next;
        }

        my $st = $self->_run($c, 'status', '--porcelain', { repo => $dir });
        unless ($st->{success}) {
            $row->{action} = 'failed';
            $row->{reason} = 'could not read worktree status';
            push @rows, $row;
            next;
        }
        my $dirty = $st->{output} // '';
        $dirty =~ s/\s+\z//;
        if (length $dirty) {
            my @files;
            for my $line (split /\n/, $dirty) {
                next unless $line =~ /\S/;
                my $path = $line;
                $path =~ s/^\s*[0-9A-Za-z?!. ]{1,2}\s+//;
                $path =~ s/^.* -> //;
                $path =~ s/\s+\z//;
                push @files, $path if length $path;
                last if @files >= 8;
            }
            $row->{action} = 'skipped_dirty';
            $row->{reason} = 'uncommitted changes';
            $row->{files}  = \@files;
            push @rows, $row;
            next;
        }

        my $ahead_r  = $self->_run($c, 'rev-list', '--count', 'main..HEAD', { repo => $dir });
        my $behind_r = $self->_run($c, 'rev-list', '--count', 'HEAD..main', { repo => $dir });
        unless ($ahead_r->{success} && $behind_r->{success}) {
            $row->{action} = 'failed';
            $row->{reason} = 'could not compare to main';
            push @rows, $row;
            next;
        }
        my ($ahead, $behind) = ($ahead_r->{output} // '0', $behind_r->{output} // '0');
        $ahead  =~ s/\D//g;
        $behind =~ s/\D//g;
        $row->{ahead}  = (length $ahead  ? $ahead  : 0) + 0;
        $row->{behind} = (length $behind ? $behind : 0) + 0;

        if ($row->{ahead} > 0) {
            $row->{action} = 'skipped_diverged';
            $row->{reason} = 'has commits not in main';
            push @rows, $row;
            next;
        }
        if ($row->{behind} == 0) {
            $row->{action} = 'uptodate';
            push @rows, $row;
            next;
        }
        if ($dry) {
            $row->{action} = 'would_ff';
            push @rows, $row;
            next;
        }

        my $m = $self->_run($c, 'merge', '--ff-only', 'main', { repo => $dir });
        if ($m->{success}) {
            $row->{action} = 'fast_forwarded';
        }
        else {
            $row->{action} = 'failed';
            $row->{reason} = join(' ', grep { defined && length }
                $m->{error}, $m->{output});
            $row->{reason} =~ s/\s+/ /g;
            $row->{reason} = substr($row->{reason}, 0, 240);
            if (_worktree_merge_in_progress($dir)) {
                $self->_run($c, 'merge', '--abort', { repo => $dir });
                $row->{reason} .= ' (aborted incomplete merge)';
            }
        }
        push @rows, $row;
    }

    my %n;
    $n{$_->{action}}++ for @rows;
    my $summary = sprintf(
        'Branch catch-up: %d fast-forwarded, %d already current, %d skipped (unique commits), %d skipped (uncommitted), %d missing, %d failed.',
        $n{fast_forwarded} || 0,
        $n{uptodate}       || 0,
        $n{skipped_diverged} || 0,
        $n{skipped_dirty}  || 0,
        $n{missing}        || 0,
        $n{failed}         || 0,
    );
    if ($dry) {
        $summary .= sprintf(' Dry run: %d would fast-forward.', $n{would_ff} || 0);
    }
    my @detail;
    for my $r (@rows) {
        next if ($r->{action} // '') eq 'uptodate';
        my $name = $r->{branch} || $r->{key};
        my $bit = "$name: $r->{action}";
        $bit .= " — $r->{reason}" if $r->{reason};
        $bit .= " ($r->{behind} behind)" if $r->{behind};
        if ($r->{files} && @{$r->{files}}) {
            $bit .= ' [' . join(', ', @{$r->{files}}) . ']';
        }
        push @detail, $bit;
    }
    $summary .= "\n" . join("\n", @detail) if @detail;

    my $level = ($n{failed} || 0) ? 'warn' : 'info';
    $self->logging->log_with_details($c, $level, __FILE__, __LINE__, 'git_merge',
        ($dry ? 'catch_up dry_run: ' : 'catch_up: ') . $summary);

    return { rows => \@rows, summary => $summary };
}

=head2 update_all_from_main($c, \%opts)

The Git page's "Update all branches from main" button. Rewritten 2026-11-18 (Shanta: "fix update button"):
the old version retried a refused merge with C<--autostash>, and every collision left a file marked
conflicted plus a stash entry behind (Api.pm stuck as UU in 10 worktrees, 41 autostash entries).
Now nothing is stashed and nothing is left half merged.

=over

=item * B<Which worktrees.> Every worktree C<git worktree list --porcelain> reports, plus every key in
root/config/worktrees.json (port/label come from there). The main checkout, detached and prunable
worktrees are skipped. The only opt-out is C<update_all_skip> (keys or branch names) in worktrees.json.

=item * B<Preflight, per branch, before git touches the tree> (dry run and real run do the same checks):
unmerged entries -> C<skipped_dirty>; C<git merge-tree --write-tree HEAD main> reports conflicts ->
C<skipped_conflict> with the files (left for a human; rerere records the fix when it is resolved by hand);
uncommitted edits to a file main changes -> C<skipped_dirty> (each file noted "= main, safe to discard" or
"differs from main"); untracked files main would overwrite -> C<skipped_untracked> (each noted
"identical to main, safe to delete" or "differs from main"). Uncommitted edits to files main does NOT change
do not block: git keeps them as they are.

=item * B<Merge only when preflight is clean.> No commits of its own: C<merge --ff-only main>; otherwise
C<merge --no-ff --no-edit main>. Any failure: C<merge --abort>, row C<error>. Never stash, force, reset or rebase.

=item * B<Rows.> C<{ key, branch, path, app_dir, port, before_sha, after_sha, status, files, file_notes, reason,
ahead, behind }>; status is updated | up_to_date | skipped_dirty | skipped_untracked | skipped_conflict |
skipped | missing | error (dry run: would_update instead of updated). C<action> mirrors C<status> for old callers,
C<pre_merge_commit>/C<post_merge_commit> mirror the SHAs (undo: C<git reset --hard before_sha> by a human).

=back

Options: C<dry_run>, C<config> (instead of worktrees.json), C<main_repo> (where to run C<git worktree list>;
default repo_path($c)), C<port_listening> (tests). Returns { rows, summary, restart_ports, dry_run }.

=cut

sub _port_listening_local {
    my ($port) = @_;
    return 0 unless defined $port && $port =~ /^\d+\z/;
    my $ok = 0;
    eval {
        require IO::Socket::INET;
        my $sock = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'tcp', Timeout => 1);
        if ($sock) { $ok = 1; close $sock }
    };
    return $ok;
}

sub _lines { my ($t) = @_; $t //= ''; return grep { /\S/ } split /\n/, $t }

sub _trim { my ($s) = @_; $s //= ''; $s =~ s/^\s+|\s+\z//g; return $s }

# Path from a `status --porcelain` line (drops the XY code, rename source and C-quoting).
sub _porcelain_path {
    my ($line) = @_;
    (my $p = $line) =~ s/^.{2}\s//;
    $p =~ s/^.* -> //;
    $p =~ s/\s+\z//;
    $p =~ s/^"(.*)"\z/$1/;
    return $p;
}

# Git blob id of a file on disk (what `git hash-object --no-filters` prints), or undef.
sub _blob_id_of_file {
    my ($file) = @_;
    return undef if !defined $file || -l $file || !-f $file;
    open(my $fh, '<:raw', $file) or return undef;
    my $data = do { local $/; <$fh> };
    close $fh;
    $data //= '';
    require Digest::SHA;
    return Digest::SHA::sha1_hex('blob ' . length($data) . "\0" . $data);
}

# 1 when $dir/$path is byte-identical to main:$path.
sub _same_as_main {
    my ($self, $c, $dir, $path) = @_;
    my $want = $self->_run($c, 'rev-parse', '--verify', '--quiet', "main:$path", { repo => $dir });
    return 0 unless $want->{success};
    my $have = _blob_id_of_file("$dir/$path");
    return (defined $have && $have eq _trim($want->{output})) ? 1 : 0;
}

# Every worktree to consider: `git worktree list --porcelain` UNION worktrees.json.
# The old loop only walked worktrees.json and assumed <base>/<key>/Comserv, so 10
# worktrees made by hand or by other tools were never updated (290-641 commits behind).
sub _update_all_targets {
    my ($self, $c, $cfg, $main_repo) = @_;
    my $base     = $cfg->{base_dir} // "$ENV{HOME}/.comserv/worktrees";
    my $branches = $cfg->{branches} // {};
    $base =~ s{/+\z}{};
    my (@t, %seen_path);

    my %json_dir;   # resolved checkout dir -> key
    for my $key (keys %$branches) {
        for my $d ("$base/$key/Comserv", "$base/$key") {
            if (-e "$d/.git") { $json_dir{$d} = $key; last }
        }
    }

    my $repo = $main_repo;
    $repo //= eval { $self->repo_path($c) };
    ($repo) = grep { -e "$_/.git" } map {; ("$base/$_/Comserv", "$base/$_") } sort keys %$branches
        unless defined $repo && -e "$repo/.git";
    if (defined $repo && -e "$repo/.git") {
        my $wl = $self->_run($c, 'worktree', 'list', '--porcelain', { repo => $repo });
        my $first = 1;
        for my $block (split /\n\s*\n/, ($wl->{output} // '')) {
            my %w;
            for my $l (split /\n/, $block) {
                if    ($l =~ /^worktree (.+)$/)       { $w{path} = $1 }
                elsif ($l =~ m{^branch refs/heads/(.+)$}) { $w{branch} = $1 }
                elsif ($l =~ /^detached/)              { $w{detached} = 1 }
                elsif ($l =~ /^bare/)                  { $w{bare} = 1 }
                elsif ($l =~ /^prunable/)              { $w{prunable} = 1 }
            }
            next unless $w{path};
            my $is_main_checkout = $first; $first = 0;   # git lists the main working tree first
            next if $is_main_checkout || $w{bare};
            (my $p = $w{path}) =~ s{/+\z}{};
            my $key = $json_dir{$p};
            if (!defined $key) {
                if    ($p =~ m{^\Q$base\E/([^/]+)}) { $key = $1 }          # <base>/<key>[/Comserv]
                elsif ($p =~ m{([^/]+)/Comserv\z})   { $key = $1 }          # elsewhere, .../<key>/Comserv
                else                                 { ($key) = $p =~ m{([^/]+)\z} }
            }
            $seen_path{$p} = 1;
            push @t, { key => $key, path => $p, git_branch => $w{branch}, detached => $w{detached},
                       prunable => $w{prunable}, source => 'git worktree list' };
        }
    }
    my %seen_key = map { ($_->{key} => 1) } @t;
    for my $key (sort keys %$branches) {
        next if $seen_key{$key};
        my ($d) = grep { -e "$_/.git" } ("$base/$key/Comserv", "$base/$key");
        next if $d && $seen_path{$d};
        push @t, { key => $key, path => ($d // "$base/$key/Comserv"), source => 'worktrees.json' };
    }
    for my $t (@t) {
        my $ent = $branches->{ $t->{key} };
        $t->{port} = ref $ent eq 'HASH' ? $ent->{port} : $ent;
        $t->{app_dir} = -d "$t->{path}/Comserv" ? "$t->{path}/Comserv" : $t->{path};
    }
    return sort { lc($a->{key}) cmp lc($b->{key}) || $a->{path} cmp $b->{path} } @t;
}

sub update_all_from_main {
    my ($self, $c, $opts) = @_;
    $opts //= {};
    my $dry  = $opts->{dry_run} ? 1 : 0;
    my $cfg  = $opts->{config} || (eval { _worktree_config() } // {});
    my %listed = map { ($_ => 1) } @{ ref $cfg->{update_all_skip} eq 'ARRAY' ? $cfg->{update_all_skip} : [] };
    my $listening = $opts->{port_listening} || \&_port_listening_local;
    my @rows;
    my $main_repo = $opts->{main_repo} || $self->main_repo_path($c);
    my $main_untrack = { paths => [], committed => 0, success => 1 };
    if ($main_repo) {
        $main_untrack = $dry
            ? { paths => $self->tracked_runtime_trial_paths($c, $main_repo), committed => 0, success => 1 }
            : $self->commit_untrack_runtime_trials($c, $main_repo);
        unless ($main_untrack->{success}) {
            my $why = 'Update all stopped: could not untrack runtime trial state on main: ' . ($main_untrack->{error} || '');
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge', $why);
            return { rows => [], summary => $why, restart_ports => [], dry_run => $dry };
        }
    }

    for my $t ($self->_update_all_targets($c, $cfg, $opts->{main_repo})) {
        my $dir = $t->{path};
        my $row = { key => $t->{key}, port => $t->{port}, path => $dir, app_dir => $t->{app_dir},
                    source => $t->{source}, status => 'skipped', files => [] };
        push @rows, $row;
        my $set = sub { my ($st, $why, $files, $notes) = @_;
                        $row->{status} = $st; $row->{reason} = $why if defined $why;
                        $row->{files} = $files if $files; $row->{file_notes} = $notes if $notes; };

        if ($t->{prunable}) { $set->('skipped', 'worktree folder is gone (prunable)'); next }
        if ($t->{detached}) { $set->('skipped', 'detached HEAD, not a branch'); next }
        unless (-e "$dir/.git") { $set->('missing', 'no checkout at this path'); next }

        my $b = $self->_run($c, 'branch', '--show-current', { repo => $dir });
        my $branch = _trim($b->{output});
        $row->{branch} = $branch;
        if ($listed{ $t->{key} } || (length $branch && $listed{$branch})) {
            $set->('skipped', 'in update_all_skip (worktrees.json)'); next;
        }
        if (!$b->{success} || !length $branch || $branch eq 'main' || $branch eq 'master') {
            $set->('skipped', 'not a feature branch'); next;
        }

        my $head     = $self->_run($c, 'rev-parse', 'HEAD', { repo => $dir });
        my $ahead_r  = $self->_run($c, 'rev-list', '--count', 'main..HEAD', { repo => $dir });
        my $behind_r = $self->_run($c, 'rev-list', '--count', 'HEAD..main', { repo => $dir });
        unless ($head->{success} && $ahead_r->{success} && $behind_r->{success}) {
            $set->('error', 'could not compare to main'); next;
        }
        $row->{before_sha} = _trim($head->{output});
        ($row->{ahead}  = $ahead_r->{output})  =~ s/\D//g; $row->{ahead}  = ($row->{ahead}  || 0) + 0;
        ($row->{behind} = $behind_r->{output}) =~ s/\D//g; $row->{behind} = ($row->{behind} || 0) + 0;

        my $st = $self->_run($c, 'status', '--porcelain', { repo => $dir });
        my (@unmerged, @dirty, @untracked);
        for my $line (_lines($st->{output})) {
            my $p = _porcelain_path($line);
            next unless length $p;
            if    ($line =~ /^(?:UU|AA|DD|AU|UA|DU|UD) /) { push @unmerged, $p }
            elsif ($line =~ /^\?\? /)                     { push @untracked, $p }
            else                                          { push @dirty, $p }
        }
        my @runtime_dirty = grep { $self->data_entry_runtime_path($_) } @dirty;
        if (@runtime_dirty && !$dry) {
            my $u = $self->commit_untrack_runtime_trials($c, $dir);
            unless ($u->{success}) {
                $set->('error', 'could not untrack runtime trial state: ' . ($u->{error} || ''), \@runtime_dirty);
                next;
            }
            @dirty = grep { !$self->data_entry_runtime_path($_) } @dirty;
        }
        $row->{tree} = (@unmerged || @dirty) ? scalar(@unmerged + @dirty) . ' uncommitted' : 'tree clean';

        if (_worktree_merge_in_progress($dir)) {
            $set->('skipped_dirty', 'a merge is already in progress here; finish or abort it first', \@unmerged); next;
        }
        if (@unmerged) {
            $set->('skipped_dirty', 'files are still marked conflicted (unmerged); resolve them first', \@unmerged); next;
        }
        if ($row->{behind} == 0) {
            $set->('up_to_date', $row->{ahead} ? "$row->{ahead} commit(s) main does not have - nothing to merge" : 'nothing to merge');
            next;
        }

        # What would the merge produce? Nothing is written to the worktree.
        my $mt = $self->_run($c, 'merge-tree', '--write-tree', '--name-only', '--no-messages', 'HEAD', 'main', { repo => $dir });
        my @mt = _lines($mt->{output});
        my $tree = shift(@mt) // '';
        if (($mt->{exit_code} // -1) == 1) {
            my %u; my @cf = grep { !$u{$_}++ } map { _trim($_) } @mt;
            my @real = grep { !$self->data_entry_runtime_path($_) } @cf;
            if (@real) {
                $set->('skipped_conflict', 'main and this branch change the same lines; resolve in this worktree (git rerere records the fix)', \@cf);
                next;
            }
            # Only trial snapshots. The merge below drops them; the disk copy stays.
        }
        elsif (!$mt->{success} || $tree !~ /^[0-9a-f]{40,64}\z/) {
            $set->('error', 'merge-tree failed: ' . substr(_trim($mt->{error} || $mt->{output}), 0, 200)); next;
        }

        my $ch = $self->_run($c, 'diff', '--name-only', 'HEAD', $tree, { repo => $dir });
        unless ($ch->{success}) { $set->('error', 'could not list the files main changes'); next }
        my %changes = map { (_trim($_) => 1) } _lines($ch->{output});

        if (my @hit = grep { $changes{$_} } @dirty) {
            my %notes = map { ($_ => $self->_same_as_main($c, $dir, $_) ? 'same as main - safe to discard' : 'differs from main - commit or discard it') } @hit;
            $set->('skipped_dirty', 'uncommitted edits to files main changes', \@hit, \%notes); next;
        }
        if (my @hit = grep { $changes{$_} } @untracked) {
            my %notes = map { ($_ => $self->_same_as_main($c, $dir, $_) ? 'identical to main - safe to delete' : 'differs from main - keep or move it') } @hit;
            $set->('skipped_untracked', 'untracked files main would overwrite', \@hit, \%notes); next;
        }
        $row->{kept_uncommitted} = [ @dirty[0 .. ($#dirty < 19 ? $#dirty : 19)] ] if @dirty;
        $row->{will_restart} = $listening->($t->{port}) ? 1 : 0;

        if ($dry) { $set->('would_update', $row->{ahead} ? 'clean - would merge (merge commit)' : 'clean - would fast-forward'); next }

        my @m = $row->{ahead} ? ('merge', '--no-ff', '--no-edit', 'main') : ('merge', '--ff-only', 'main');
        my $trial_keep = $self->snapshot_runtime_trials($dir);
        my $m = $self->_run($c, @m, { repo => $dir });
        if ($m->{success}) {
            $self->restore_runtime_trial_snapshots($c, $dir, $trial_keep);
            $row->{after_sha} = _trim($self->_run($c, 'rev-parse', 'HEAD', { repo => $dir })->{output});
            $set->('updated', $row->{ahead} ? 'merged main (merge commit)' : 'fast-forwarded to main');
            next;
        }
        my $out = join("\n", grep { defined && length } $m->{output}, $m->{error});
        if ($out =~ /CONFLICT|Automatic merge failed/) {
            my $fin = $self->finish_merge_if_only_runtime_trials($c, $dir);
            if ($fin->{committed}) {
                $self->restore_runtime_trial_snapshots($c, $dir, $trial_keep);
                $row->{after_sha} = _trim($self->_run($c, 'rev-parse', 'HEAD', { repo => $dir })->{output});
                $set->('updated', 'merged main; untracked runtime trial state (kept on disk)');
                next;
            }
        }
        $row->{will_restart} = 0;
        my $why = $out =~ /secret-guard:|junk-guard:|pre-merge-commit:|^\s*BLOCKED:/m
            ? 'secret/junk guard refused the merge (not bypassed)'
            : 'merge failed: ' . substr(join(' ', split /\s+/, $out), 0, 240);
        if (_worktree_merge_in_progress($dir)) {
            my $ab = $self->_run($c, 'merge', '--abort', { repo => $dir });
            $why .= $ab->{success} ? ' (aborted, branch unchanged)' : ' (ABORT FAILED - check this worktree)';
        }
        $self->restore_runtime_trial_snapshots($c, $dir, $trial_keep);
        $set->('error', $why);
    }

    for my $r (@rows) {
        $r->{action}            = $r->{status};
        $r->{pre_merge_commit}  = $r->{before_sha} if $r->{before_sha};
        $r->{post_merge_commit} = $r->{after_sha}  if $r->{after_sha};
        $r->{needs_manual}      = 1 if $r->{status} =~ /^(?:skipped_dirty|skipped_untracked|skipped_conflict|error)\z/;
    }

    my %n; $n{ $_->{status} }++ for @rows;
    my @restart = map { $_->{port} } grep { $_->{will_restart} } @rows;
    my $summary = join(', ', map { "$n{$_} $_" } sort keys %n);
    $summary = ($dry ? 'Preview (nothing changed): ' : 'Update all from main: ') . $summary;
    $summary .= '. Nothing to merge: every branch already contains local main'
        unless grep { $n{$_} } qw(updated would_update error skipped_dirty skipped_untracked skipped_conflict missing);
    $summary .= '. Will auto-restart (-r): ' . join(', ', map { ":$_" } @restart) if @restart && $dry;
    $summary .= '. Auto-restarted (-r): '    . join(', ', map { ":$_" } @restart) if @restart && !$dry;
    if ($main_untrack && @{$main_untrack->{paths} || []}) {
        $summary .= $main_untrack->{committed}
            ? '. Untracked trial state on main (kept on disk)'
            : '. Preview: would untrack trial state on main';
    }
    if (my @attention = grep { $_->{needs_manual} } @rows) {
        $summary .= '. Needs attention: ' . join('; ', map {
            my $f = @{ $_->{files} || [] } ? ' [' . join(', ', @{ $_->{files} }[0 .. ($#{ $_->{files} } < 9 ? $#{ $_->{files} } : 9)]) . (@{ $_->{files} } > 10 ? ', ...' : '') . ']' : '';
            sprintf('%s%s (:%s) %s%s', $_->{key}, ($_->{branch} ? "=$_->{branch}" : ''), ($_->{port} // '?'), $_->{status}, $f);
        } @attention);
    }
    # No automatic restart: the operator restarts what they choose. -r watchers reload on their own.
    $self->logging->log_with_details($c,
        (grep { $n{$_} } qw(error skipped_conflict skipped_dirty skipped_untracked)) ? 'warn' : 'info',
        __FILE__, __LINE__, 'git_merge', $summary);
    return { rows => \@rows, summary => $summary, restart_ports => \@restart, dry_run => $dry };
}

# App-written trial records. A commit of these is data entry (spend, timestamp,
# task log), not a code change. Low reviewer notes on them must not hold the
# first commit. Medium/high findings, and any finding on another file, still hold.
sub data_entry_runtime_path {
    my ($self, $path) = @_;
    return 0 unless defined $path && length $path;
    $path =~ s{\\}{/}g;
    return $path =~ m{(?:^|/)data/ai_trials/[^/]+\.(?:state\.json|tasks\.jsonl)\z} ? 1 : 0;
}

# Tracked trial snapshots. Ignore rules do not apply until these leave the index.
# Returns the repo-relative paths still tracked. Does not change the index.
sub tracked_runtime_trial_paths {
    my ($self, $c, $repo) = @_;
    my $run = (defined $repo && length $repo) ? { repo => $repo } : {};
    my $ls = $self->_run($c, 'ls-files', '--', 'Comserv/data/ai_trials', $run);
    return [] unless $ls->{success};
    return [ grep { $self->data_entry_runtime_path($_) } _lines($ls->{output}) ];
}

# Drop tracked trial snapshots from the index and commit that deletion only.
# The files stay on disk (the app rewrites them). No-op when none are tracked.
# On commit refusal the tree is unchanged.
#
# Do not `git rm --cached` and then `git commit -- <paths>` while the files
# are still on disk. A path-limited commit is `git commit --only`: git rebuilds
# those paths from the worktree, drops the staged deletion, and exits 1 with
# "no changes added to commit". Rename each file to a sibling in the same
# directory, commit the absence, rename it back. Same-directory rename keeps
# mode, owner, and mtime, and a crash leaves the file next to its path rather
# than only in a temp dir. The next call renames a leftover aside file back
# before committing. Other staged files stay staged.
sub commit_untrack_runtime_trials {
    my ($self, $c, $repo) = @_;
    my $run = (defined $repo && length $repo) ? { repo => $repo } : {};
    my $paths = $self->tracked_runtime_trial_paths($c, $repo);
    return { success => 1, paths => [], committed => 0 } unless @$paths;

    my $root = $repo;
    if (!defined $root || !length $root || !-d $root) {
        my $top = $self->_run($c, 'rev-parse', '--show-toplevel', $run);
        $root = $top->{success} ? ($top->{output} // '') : '';
        $root =~ s/\s+\z//;
    }
    unless (defined $root && length $root && -d $root) {
        my $err = 'could not resolve checkout to untrack trial state';
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge',
            "commit_untrack_runtime_trials: $err");
        return { success => 0, paths => $paths, committed => 0, error => $err };
    }

    my @held;
    my $fail;
    for my $rel (@$paths) {
        if ($rel =~ m{\A/} || $rel =~ m{(^|/)\.\.(/|\z)}) {
            $fail = "refusing to move a path outside the checkout: $rel";
            last;
        }
        my $dest  = "$root/$rel";
        my $aside = "$dest.untrack-aside";
        if (!-e $dest && -f $aside) {
            unless (rename $aside, $dest) {
                $fail = "could not restore leftover aside file for $rel: $!";
                last;
            }
        }
        next unless -f $dest;
        if (-e $aside) {
            $fail = "aside file already exists for $rel";
            last;
        }
        unless (rename $dest, $aside) {
            $fail = "could not move $rel aside: $!";
            last;
        }
        push @held, { dest => $dest, aside => $aside, rel => $rel };
    }

    my $restore = sub {
        for my $h (@held) {
            if (-e $h->{dest}) {
                unlink $h->{aside} if -f $h->{aside};
                next;
            }
            unless (rename $h->{aside}, $h->{dest}) {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge',
                    "commit_untrack_runtime_trials: could not restore $h->{rel}: $!");
            }
        }
    };

    if ($fail) {
        $restore->();
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge',
            "commit_untrack_runtime_trials: $fail");
        return { success => 0, paths => $paths, committed => 0, error => $fail };
    }

    my $cm = $self->_run($c, 'commit', '-m',
        'untrack AI trial state (runtime snapshots were blocking merges)',
        '--', @$paths, $run);
    $restore->();
    unless ($cm->{success}) {
        my $err = $cm->{output} || $cm->{error} || 'untrack commit refused';
        $err =~ s/\s+\z//;
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge',
            "commit_untrack_runtime_trials: commit refused: $err");
        return { success => 0, paths => $paths, committed => 0, error => $err };
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'git_merge',
        'untracked runtime trial state (kept on disk): ' . join(', ', @$paths));
    return { success => 1, paths => $paths, committed => 1 };
}

# Copy live trial files aside. A merge of the untrack commit deletes the
# worktree copy on any checkout that still tracked them.
sub snapshot_runtime_trials {
    my ($self, $repo) = @_;
    return [] unless defined $repo && length $repo;
    my $src_dir = "$repo/Comserv/data/ai_trials";
    return [] unless -d $src_dir;
    my $keep = ($ENV{TMPDIR} || '/tmp') . '/ai-trials-keep-' . $$ . '-' . int(rand(1_000_000));
    mkdir $keep or return [];
    opendir my $dh, $src_dir or return [];
    my @saved;
    for my $name (readdir $dh) {
        next unless $name =~ /\.(?:state\.json|tasks\.jsonl)\z/;
        my $dest = "$src_dir/$name";
        next unless -f $dest;
        my $tmp = "$keep/$name";
        next unless copy($dest, $tmp);
        push @saved, { rel => "Comserv/data/ai_trials/$name", dest => $dest, tmp => $tmp, keep => $keep };
    }
    closedir $dh;
    return \@saved;
}

# Put the pre-merge copy back when the merge dropped the path from the index.
# A still-tracked file is left alone (a failed merge must not overwrite it).
sub restore_runtime_trial_snapshots {
    my ($self, $c, $repo, $saved) = @_;
    return unless $saved && @$saved;
    my %tracked = map { $_ => 1 } @{ $self->tracked_runtime_trial_paths($c, $repo) };
    my $keep;
    for my $s (@$saved) {
        $keep = $s->{keep};
        if (!$tracked{ $s->{rel} } && -f $s->{tmp}) {
            copy($s->{tmp}, $s->{dest});
        }
        unlink $s->{tmp} if -f $s->{tmp};
    }
    rmdir $keep if $keep;
}

# A merge that conflicted only on trial snapshots: keep the deletion, finish the merge.
# Real conflicts are left for the operator. Disk copies of the trial files stay.
sub finish_merge_if_only_runtime_trials {
    my ($self, $c, $repo) = @_;
    my $run = (defined $repo && length $repo) ? { repo => $repo } : {};
    my $st = $self->_run($c, 'status', '--porcelain', $run);
    my (@runtime, @other);
    for my $line (_lines($st->{output})) {
        next unless $line =~ /^(?:UU|AA|DD|AU|UA|DU|UD) /;
        my $p = _porcelain_path($line);
        next unless length $p;
        if ($self->data_entry_runtime_path($p)) { push @runtime, $p }
        else { push @other, $p }
    }
    return { applied => 0, dropped => [], remaining => \@other } unless @runtime;
    my $rm = $self->_run($c, 'rm', '--cached', '--', @runtime, $run);
    unless ($rm->{success}) {
        my $err = $rm->{error} || $rm->{output} || 'git rm --cached failed';
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge',
            "finish_merge_if_only_runtime_trials: $err");
        return { applied => 0, dropped => [], remaining => [ @runtime, @other ], error => $err };
    }
    if (@other) {
        return { applied => 1, dropped => \@runtime, remaining => \@other, committed => 0 };
    }
    my $cm = $self->_run($c, 'commit', '--no-edit', $run);
    unless ($cm->{success}) {
        my $err = $cm->{error} || $cm->{output} || 'merge commit refused';
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'git_merge',
            "finish_merge_if_only_runtime_trials: $err");
        return { applied => 1, dropped => \@runtime, remaining => [], committed => 0, error => $err };
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'git_merge',
        'merge completed after untracking runtime trial state: ' . join(', ', @runtime));
    return { applied => 1, dropped => \@runtime, remaining => [], committed => 1 };
}

# Drop data-entry hunks so the reviewer and the confirm hash see only code.
# A later timestamp rewrite must not look like a new review.
sub strip_data_entry_diff {
    my ($self, $diff) = @_;
    return '' unless defined $diff && length $diff;
    my @keep;
    for my $part (split /(?=^diff --git )/m, $diff) {
        next unless $part =~ /\S/;
        if ($part =~ m{^diff --git a/(.+?) b/}) {
            next if $self->data_entry_runtime_path($1);
        }
        push @keep, $part;
    }
    return join '', @keep;
}

# Low notes on a data-entry file are churn. Anything else still stops the commit.
sub commit_findings_that_hold {
    my ($self, $findings) = @_;
    my @hold;
    for my $f (@{ $findings || [] }) {
        next unless ref $f eq 'HASH';
        my $sev  = lc($f->{severity} || '');
        my $file = $f->{file} || '';
        next if $sev eq 'low' && $self->data_entry_runtime_path($file);
        push @hold, $f;
    }
    return \@hold;
}

# Structural problems in a data-entry blob. These are real errors and must
# still refuse the commit even though the file is not sent to the reviewer.
# Returns an error string, or undef when the blob is safe to commit.
sub data_entry_blob_error {
    my ($self, $path, $content) = @_;
    return undef unless $self->data_entry_runtime_path($path);
    $content = '' unless defined $content;
    return "Data-entry file $path has merge conflict markers" if $content =~ /^<{7}(?: |$)/m;
    if ($path =~ /\.json\z/) {
        my $ok = eval { JSON::MaybeXS::decode_json($content); 1 };
        return "Data-entry file $path is not valid JSON" if !$ok;
    }
    elsif ($path =~ /\.jsonl\z/) {
        my $n = 0;
        for my $line (split /\n/, $content) {
            next unless $line =~ /\S/;
            $n++;
            my $ok = eval { JSON::MaybeXS::decode_json($line); 1 };
            return "Data-entry file $path line $n is not valid JSON" if !$ok;
        }
    }
    return undef;
}

# True when $dir (a worktree checkout) has MERGE_HEAD. A linked worktree's
# .git is a file ("gitdir: <path>"), and MERGE_HEAD lives in that gitdir.
sub _worktree_merge_in_progress {
    my ($dir) = @_;
    return 0 unless defined $dir && length $dir;
    my $git = "$dir/.git";
    return 0 unless -e $git;
    my $gitdir = $git;
    if (-f $git) {
        open my $fh, '<', $git or return 0;
        my $line = <$fh> // '';
        close $fh;
        if ($line =~ /^gitdir:\s*(.+?)\s*$/) {
            $gitdir = $1;
            $gitdir = "$dir/$gitdir" unless $gitdir =~ m{^/};
        }
    }
    return -f "$gitdir/MERGE_HEAD" ? 1 : 0;
}

1;

=head1 AUTHOR

Comserv2 Development Team

=head1 COPYRIGHT

Copyright (c) 2026 Computer System Consulting

=cut
