#!/usr/bin/env perl
# auth_guard_check.pl - find Catalyst controller actions that are missing the
# auth/role guard their siblings use.  Plain core Perl, no CPAN deps.
#
# Why: AI2::load_file / save_file never called _ai2_require_editor_role while
# git_status / file_tree did, so an unauthenticated curl returned source code.
#
# USAGE (run from anywhere; --root points at the app dir to scan):
#   perl script/git/auth_guard_check.pl --all
#   perl script/git/auth_guard_check.pl --staged
#   perl script/git/auth_guard_check.pl --all --root ~/PycharmProjects/comserv2/Comserv
#   perl script/git/auth_guard_check.pl --all --json --fail-on=critical
#   perl script/git/auth_guard_check.pl --file lib/Comserv/Controller/AI2.pm
#
# OPTIONS
#   --all             scan every lib/Comserv/Controller/**/*.pm
#   --staged          only controllers in `git diff --cached`, and only actions
#                     whose lines changed (or are new)
#   --file=PATH       scan one controller (repeatable); path relative to --root
#   --root=DIR        app dir (contains lib/Comserv/Controller) or git repo root
#                     (default: the app dir this script lives in)
#   --allow=FILE      allowlist (default script/git/auth_guard_allow.txt next to
#                     this script).  Lines:  Controller::action  # reason
#                     e.g.  User::login # public login form.  Globs allowed (*).
#   --json            machine readable output
#   --min=LEVEL       hide findings below LEVEL (low|medium|high|critical)
#   --fail-on=LEVEL   exit 1 when a finding is at or above LEVEL
#   --quiet           print nothing when there are no findings
#
# HOW IT DECIDES (heuristic, tuned to this code base)
#   * Endpoint = sub with :Path/:Local/:Global/:Chained/:Args/:Regex/:LocalRegex.
#     :Private subs are not URL-reachable and are skipped (except auto/begin).
#   * Guard = call to a sub whose name looks like an auth/role check
#     (require_*, check_admin_access, check_user_roles, is_csc_admin,
#     user_exists, ...), a redirect to /user/login, status 401/403, or a detach
#     to access_denied/forbidden.  Same-file helper subs are followed 2 levels,
#     so an action that calls a helper that guards counts as guarded.
#   * A controller-level auto/begin that guards (here, in a parent namespace
#     controller such as Admin.pm for Admin/Git.pm, or in a parent class)
#     covers every action in the file.
#   * Basis for flagging an unguarded action:
#       dominant  - the file's most-used guard covers >= 50% of its endpoints
#       partial   - file has a guard but < 50% use it: only CRITICAL/HIGH shown
#       none      - file has no guard at all: only CRITICAL shown
#   * Severity of the unguarded action (action body + same-file helpers):
#       CRITICAL file read/write, path params, shell/git, secrets/credentials
#       HIGH     state change (DB write, POST handler, create/update/delete..)
#       MEDIUM   reads DB / admin-namespace data
#       LOW      everything else
#
# Exit: 0 ok (or findings below --fail-on), 1 findings >= --fail-on, 2 usage.
use strict;
use warnings;
use Getopt::Long qw(GetOptions);
use File::Spec;
use File::Basename qw(dirname basename);
use Cwd qw(abs_path);
use JSON::PP ();

my $SCRIPT_DIR = dirname(abs_path($0));
my %LEVEL = (low => 1, medium => 2, high => 3, critical => 4);
my @LEVEL_NAME = (undef, 'LOW', 'MEDIUM', 'HIGH', 'CRITICAL');

my %opt = (all => 0, staged => 0, json => 0, quiet => 0);
my @files_opt;
GetOptions(
    'all'        => \$opt{all},
    'staged'     => \$opt{staged},
    'file=s'     => \@files_opt,
    'root=s'     => \$opt{root},
    'allow=s'    => \$opt{allow},
    'json'       => \$opt{json},
    'min=s'      => \$opt{min},
    'fail-on=s'  => \$opt{fail_on},
    'quiet'      => \$opt{quiet},
    'help|h'     => sub { usage(0) },
) or usage(2);
usage(2) unless $opt{all} || $opt{staged} || @files_opt;
for my $k (qw(min fail_on)) {
    next unless defined $opt{$k};
    $opt{$k} = lc $opt{$k};
    die "bad level for --$k: $opt{$k}\n" unless $LEVEL{ $opt{$k} };
}

sub usage {
    my ($rc) = @_;
    print {$rc ? *STDERR : *STDOUT} "usage: auth_guard_check.pl (--all | --staged | --file=PATH) [--root=DIR] [--allow=FILE] [--json] [--min=LEVEL] [--fail-on=LEVEL] [--quiet]\n";
    exit $rc;
}

# ----------------------------------------------------------------- roots
my $app_root = resolve_app_root($opt{root} // File::Spec->catdir($SCRIPT_DIR, '..', '..'));
my $ctl_dir  = "$app_root/lib/Comserv/Controller";
die "auth_guard_check: no controller dir at $ctl_dir\n" unless -d $ctl_dir;

sub resolve_app_root {
    my ($d) = @_;
    $d = abs_path($d) // die "auth_guard_check: bad --root $d\n";
    return $d if -d "$d/lib/Comserv/Controller";
    return "$d/Comserv" if -d "$d/Comserv/lib/Comserv/Controller";
    die "auth_guard_check: $d is not a Comserv app dir (no lib/Comserv/Controller)\n";
}

# ----------------------------------------------------------------- patterns
# Sub names that look like an authorisation guard ...
my $GUARD_NAME = qr/require|owned_by|ownership|authenticat|workstation_allowed|post_guard|admin_session|local_ok|is_\w*operator|validate_from_request|validate_token|verify_(?:token|signature|hmac)|check|ensure|assert|_auth|role|is_\w*admin|is_csc_admin|check_user_roles|user_exists|logged_in|forbidden|is_\w*(?:editor|staff|developer|devops|owner)|authoriz/i;
# ... minus names that merely look similar (module checks, DB column ensures, ...).
my $NOT_GUARD = qr/module|connection|column|table|duplicate|infrastructure|checkout|scanned|schema|health|syntax|site_?name|part_theme|classify|available|^load_|_load_|^get_|_get_|^build_|_build_|^parse_|_parse_|resolve|rank|tier|role_name|current_server|(?:^|_)log_|error|prompt|exists_in|publicly|break|nav_|submenu_column|^_?ensure_(?!.*(?:admin|login|auth|user|access|role|session|editor))|_ensure_(?!.*(?:admin|login|auth|user|access|role|session|editor))|status_|worktree|permission_denied_msg|roles_list/i;
my %AMBIGUOUS = map { $_ => 1 } qw(role roles check required check_ check_session_id);

# Inline guard idioms inside a body.  A bare 401/403 is only a guard when the
# code just above it talks about the user/session/role/token; a 403 for a
# path-traversal or "not found" reject is not an auth check.
my $AUTH_CONTEXT = qr/session|user_exists|->\s*user\b|\broles?\b|admin|logged|auth|token|api_?key|bearer|password|editor|developer|permission/i;
my @INLINE_ALWAYS = (
    [ 'login_redirect', qr/redirect\s*\([^;]*\/user\/login/ ],
    [ 'login_redirect', qr/redirect\s*\([^;]*['"]\/?login['"]/ ],
    [ 'access_denied',  qr/detach\s*\(\s*['"][^'"]*(?:access_denied|forbidden|login|unauthori[sz]ed)/i ],
    [ 'access_denied',  qr/forward\s*\(\s*['"][^'"]*(?:access_denied|forbidden)/i ],
    # session gate: unless ($c->session->{username}) / if (!$c->session->{roles})
    [ 'session_gate',   qr/(?:\bunless\s*\(\s*|\bif\s*\(\s*!\s*)\$c\s*->\s*session\s*->\s*\{\s*(?:username|user_id|roles|is_admin|is_csc_admin)\s*\}/ ],
    # role flag gate: unless ($is_admin) / if (!$is_editor) / unless ($can_edit)
    [ 'role_var_gate',  qr/(?:\bunless\s*\(\s*|\bif\s*\(\s*!\s*)\$(?:can\b|(?:is_|can_|has_)?(?:admin|editor|developer|csc_admin|staff|owner|logged_in|authorized|authenticated|allowed|access|permitted)\w*)\s*\)/ ],
    # loopback-only gate: req->address compared with 127.x / ::1
    [ 'loopback_gate',  qr/(?:\baddress\b|\$addr\w*)[^;]{0,120}(?:127\.|::1)|loopback only/i ],
    # login gate on a user id: unless ($user_id) / unless ($is_local || $user_id)
    [ 'login_var_gate', qr/\bunless\s*\(\s*(?:\$\w+\s*\|\|\s*)?\$(?:user_id|logged_in)\s*\)/ ],
    # role grep gate: unless (grep { $_ eq 'admin' } @$roles) / if (!grep {...admin...})
    [ 'role_grep_gate', qr/(?:\bunless\s*\(\s*|\bif\s*\(\s*!\s*)\(?\s*grep\s*\{[^}]*(?:admin|developer|editor|csc|staff)/i ],
    # && $is_editor / $is_admin && ... inside a condition
    [ 'role_var_cond',  qr/\b(?:if|unless)\s*\([^)]*(?:&&\s*\$is_(?:admin|editor|csc_admin|developer)\b|\$is_(?:admin|editor|csc_admin|developer)\s*&&)/ ],
    # token auth: Authorization / X-...-Token header is read
    [ 'token_header',   qr/req(?:uest)?\s*->\s*header\s*\(\s*['"](?:Authorization|X-[\w-]*(?:Token|Key|Secret|Signature|Auth)[\w-]*)['"]/i ],
);
my $RE_STATUS_40X = qr/(?:res(?:ponse)?\s*->\s*status\s*\(\s*40[13]\s*\)|\bstatus\s*=>\s*40[13]\b)/;

my $RE_CRIT_FILE = qr/\bopen\s*\(?\s*(?:my\s+)?[\$\w]+\s*,|\bopendir\b|\bunlink\b|\brename\s*\(|\bmkdir\b|\brmtree\b|\bmake_path\b|File::Copy|File::Slurp|\bread_file\b|\bwrite_file\b|->slurp\b|->spew\b|\bPath::Tiny\b|\bpath\s*\(\s*\$|\bpath_to\s*\(\s*\$|param\s*\(\s*['"](?:path|file|filename|filepath|file_path|rel_path|dir|directory)['"]/;
my $RE_CRIT_EXEC = qr/\bsystem\s*\(|\bexec\s*\(|\bqx\b|\breadpipe\b|open\s*\([^)]*['"]-\||open\s*\([^)]*\|\s*['"]|IPC::|Util::Git\b|\bgit_service\b|->run_git\b|\bgit\s+(?:status|commit|push|merge|checkout|worktree|diff|log)\b|Net::SSH|\bssh_exec\b|docker\s+exec|->ssh\b/;
my $RE_CRIT_SECRET = qr/app_secrets|AppSecret|\bsecrets?\b|credential|api_?key|api_?token|encryption_key|private_key|ssh_key|passphrase|\.comserv\/keys|oauth_token|access_token|config\s*->\s*\{[^}]*(?:pass|secret|token|key|cred)/i;
my $RE_HIGH = qr/->\s*(?:create|update|delete|insert|update_or_create|find_or_create|populate|txn_do|delete_all|update_all|set_column|store_column)\s*\(|dbh\s*->\s*do\b|\bdo\s*\(\s*['"]\s*(?:INSERT|UPDATE|DELETE|REPLACE|ALTER|DROP)|req\s*->\s*method\s*(?:eq|==|=~)\s*\/?['"]?POST|\bis_post\b|send_?mail|send_email|Mail::/i;
my $RE_HIGH_NAME = qr/^(?:create|update|delete|remove|save|add|set|toggle|import|upload|run|execute|deploy|restart|start|stop|kill|reset|purge|clear|submit|post|edit|do_)/;
my $RE_MED = qr/resultset\s*\(|->\s*search\s*\(|->\s*find\s*\(|->\s*single\s*\(|->\s*all\b|->\s*count\b|selectall/;

my $ENDPOINT_ATTR = qr/\b(?:Path|Local|Global|Chained|Args|Regex|LocalRegex|Index|Default)\b/;

# ----------------------------------------------------------------- allowlist
my $allow_file = $opt{allow} // "$SCRIPT_DIR/auth_guard_allow.txt";
my @allow;    # [ regex, text, reason ]
if (-f $allow_file) {
    open my $afh, '<', $allow_file or die "auth_guard_check: cannot read $allow_file: $!\n";
    while (my $l = <$afh>) {
        chomp $l;
        next if $l =~ /^\s*(?:#|$)/;
        my ($pat, $why) = split /\s*#\s*/, $l, 2;
        $pat =~ s/^\s+|\s+$//g;
        next unless length $pat;
        $pat =~ s/^Comserv::Controller:://;
        my $re = join '.*', map { quotemeta } split /\*/, $pat, -1;
        push @allow, [ qr/^$re$/, $pat, $why // '' ];
    }
    close $afh;
}
sub allowed_by {
    my ($ctl, $action) = @_;
    my $name = "$ctl\::$action";
    for my $a (@allow) { return $a if $name =~ $a->[0] }
    return;
}

# ----------------------------------------------------------------- file list
my @targets;    # [ relpath, \%changed_lines_or_undef ]
if (@files_opt) {
    push @targets, [ $_, undef ] for @files_opt;
}
if ($opt{all}) {
    my @all;
    find_pm($ctl_dir, \@all);
    push @targets, map { [ File::Spec->abs2rel($_, $app_root), undef ] } sort @all;
}
if ($opt{staged}) {
    my $gitroot = qx(git -C '$app_root' rev-parse --show-toplevel 2>/dev/null);
    chomp $gitroot;
    die "auth_guard_check: --staged needs a git checkout at $app_root\n" unless length $gitroot;
    my $names = qx(git -C '$gitroot' diff --cached --name-only --diff-filter=ACMR 2>/dev/null);
    for my $n (split /\n/, $names) {
        my $abs = "$gitroot/$n";
        next unless $abs =~ m{^\Q$app_root\E/(lib/Comserv/Controller/.+\.pm)$};
        my $rel = $1;
        my $diff = qx(git -C '$gitroot' diff --cached -U0 --no-color -- '$n' 2>/dev/null);
        my %changed;
        while ($diff =~ /^\@\@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? \@\@/mg) {
            my ($s, $c) = ($1, defined $2 ? $2 : 1);
            $changed{$_} = 1 for $s .. ($s + $c - 1);
            $changed{$s} = 1 if $c == 0;
        }
        push @targets, [ $rel, \%changed ];
    }
}

sub find_pm {
    my ($dir, $out) = @_;
    opendir my $dh, $dir or return;
    for my $e (sort readdir $dh) {
        next if $e =~ /^\./;
        my $p = "$dir/$e";
        if (-d $p) { find_pm($p, $out) }
        elsif ($e =~ /\.pm$/) { push @$out, $p }
    }
    closedir $dh;
}

# ----------------------------------------------------------------- parsing
my %PARSE_CACHE;

sub parse_controller {
    my ($rel) = @_;
    return $PARSE_CACHE{$rel} if $PARSE_CACHE{$rel};
    my $abs = File::Spec->file_name_is_absolute($rel) ? $rel : "$app_root/$rel";
    open my $fh, '<', $abs or return;
    my @lines = <$fh>;
    close $fh;
    # blank POD and whole-line comments, keep line numbering
    my $in_pod = 0;
    for my $i (0 .. $#lines) {
        if ($lines[$i] =~ /^=(\w+)/) { $in_pod = $1 eq 'cut' ? 0 : 1; $lines[$i] = "\n"; next }
        if ($in_pod) { $lines[$i] = "\n"; next }
        if ($lines[$i] =~ /^__(?:END|DATA)__\b/) { splice @lines, $i; last }
        $lines[$i] = "\n" if $lines[$i] =~ /^\s*#/;
    }
    my $text = join '', @lines;

    my ($pkg) = $text =~ /^\s*package\s+([\w:]+)/m;
    $pkg //= 'Unknown';
    (my $short = $pkg) =~ s/^Comserv::Controller:://;
    my @parents;
    while ($text =~ /^\s*(?:extends\s+|use\s+parent\s+(?:-norequire\s*,\s*)?|use\s+base\s+(?:-norequire\s*,\s*)?)['"q( ]*([\w:]+)/mg) {
        push @parents, $1 if $1 =~ /^Comserv::Controller::/;
    }

    my %subs;
    my @order;
    # line start offsets for fast line lookup
    my @off = (0);
    while ($text =~ /\n/g) { push @off, pos($text) }
    my $line_of = sub {
        my ($pos) = @_;
        my ($lo, $hi) = (0, $#off);
        while ($lo < $hi) { my $mid = int(($lo + $hi + 1) / 2); if ($off[$mid] <= $pos) { $lo = $mid } else { $hi = $mid - 1 } }
        return $lo + 1;
    };

    while ($text =~ /^([ \t]*)sub[ \t]+(\w+)([^{;]*?)\{/mg) {
        my ($indent, $name, $attrs) = ($1, $2, $3);
        my $start_pos = $-[0];
        my $body_pos  = $+[0];
        my $start = $line_of->($start_pos);
        # end = first closing brace at the same indent
        my $re_close = qr/^\Q$indent\E\}/m;
        my $end_pos;
        # one-line sub: braces balance before the end of the line
        my $eol = index($text, "\n", $body_pos);
        $eol = length $text if $eol < 0;
        my $rest = substr($text, $body_pos, $eol - $body_pos);
        my $depth = 1;
        my $one_line;
        for my $i (0 .. length($rest) - 1) {
            my $ch = substr($rest, $i, 1);
            if    ($ch eq '{') { $depth++ }
            elsif ($ch eq '}') { if (--$depth == 0) { $one_line = $body_pos + $i + 1; last } }
        }
        pos($text) = $body_pos;
        if (defined $one_line) { $end_pos = $one_line }
        elsif ($text =~ /$re_close/g) { $end_pos = $+[0] }
        else { $end_pos = length $text }
        pos($text) = $body_pos;    # continue scanning inside; nested subs are rare
        my $body = substr($text, $body_pos, $end_pos - $body_pos);
        my $end  = $line_of->($end_pos);
        $attrs =~ s/\s+/ /g;
        next if exists $subs{$name};
        $subs{$name} = {
            name => $name, attrs => $attrs, start => $start, end => $end, body => $body,
            endpoint => ($attrs =~ $ENDPOINT_ATTR && $attrs !~ /\bPrivate\b/) ? 1 : 0,
            private_attr => ($attrs =~ /\bPrivate\b/) ? 1 : 0,
        };
        push @order, $name;
        # skip past this sub so helper regexes do not re-match inside it
        pos($text) = $end_pos;
    }
    return $PARSE_CACHE{$rel} = {
        rel => $rel, pkg => $pkg, short => $short, parents => \@parents,
        subs => \%subs, order => \@order,
    };
}

# ----------------------------------------------------------------- guard analysis
sub is_guard_name {
    my ($n) = @_;
    return 0 if $AMBIGUOUS{$n};
    return 0 unless $n =~ $GUARD_NAME;
    return 0 if $n =~ $NOT_GUARD;
    return 1;
}

# direct guards in one body: returns list of names ("inline:..." for idioms)
sub direct_guards {
    my ($body) = @_;
    my %g;
    while ($body =~ /(?:->|\b)(\w+)\s*\(/g) {
        my $n = $1;
        $g{$n} = 1 if is_guard_name($n);
    }
    # bare calls like $c->user_exists / $c->user->... used without parens
    $g{user_exists} = 1 if $body =~ /->\s*user_exists\b/;
    for my $ig (@INLINE_ALWAYS) {
        $g{ 'inline:' . $ig->[0] } = 1 if $body =~ $ig->[1];
    }
    while ($body =~ /$RE_STATUS_40X/g) {
        my $from = $-[0] > 350 ? $-[0] - 350 : 0;
        my $ctx  = substr($body, $from, $-[0] - $from);
        if ($ctx =~ $AUTH_CONTEXT) { $g{'inline:status_40x'} = 1; last }
    }
    return \%g;
}

# calls to same-file subs from a body
sub local_calls {
    my ($file, $body) = @_;
    my %c;
    while ($body =~ /(?:\$self->|\$class->|&|\bforward\s*\(\s*['"]|\bgo\s*\(\s*['"]|\bdetach\s*\(\s*['"])(\w+)/g) {
        $c{$1} = 1 if exists $file->{subs}{$1};
    }
    return [ keys %c ];
}

# reach (depth<=2) -> { guards => {name=>1}, text => combined body text }
sub reach {
    my ($file, $name) = @_;
    my $self_sub = $file->{subs}{$name};
    my %seen = ($name => 1);
    my @frontier = ($name);
    my %guards;
    my $text = '';
    for my $depth (0 .. 2) {
        my @next;
        for my $n (@frontier) {
            my $s = $file->{subs}{$n} or next;
            my $g = direct_guards($s->{body});
            $guards{$_} = 1 for keys %$g;
            # a guard-named helper is not itself "work": don't mix its body into severity text
            $text .= "\n" . $s->{body} unless $depth > 0 && is_guard_name($n);
            for my $c (@{ local_calls($file, $s->{body}) }) {
                next if $seen{$c}++;
                push @next, $c;
            }
        }
        @frontier = @next;
        last unless @frontier;
    }
    return { guards => \%guards, text => $text };
}

# Does an auto/begin in this file (or in a parent namespace / parent class) guard everything?
my %AUTO_CACHE;
sub auto_guard_for {
    my ($file) = @_;
    my $key = $file->{rel};
    return $AUTO_CACHE{$key} if exists $AUTO_CACHE{$key};
    $AUTO_CACHE{$key} = undef;    # recursion guard
    my $found;
    for my $hook (qw(auto begin)) {
        my $s = $file->{subs}{$hook} or next;
        my $r = reach($file, $hook);
        my @g = sort keys %{ $r->{guards} };
        if (@g) { $found = "$file->{short}::$hook (" . join(', ', @g) . ')'; last }
    }
    # parent namespaces: Admin::Git is covered by Admin.pm's auto (Catalyst runs auto per namespace level)
    unless ($found) {
        my @seg = split /::/, $file->{short};
        pop @seg;
        while (@seg && !$found) {
            my $prel = "lib/Comserv/Controller/" . join('/', @seg) . ".pm";
            if (-f "$app_root/$prel") {
                my $p = parse_controller($prel);
                $found = auto_guard_for($p) if $p;
            }
            pop @seg;
        }
    }
    # parent class
    unless ($found) {
        for my $par (@{ $file->{parents} }) {
            (my $prel = $par) =~ s{::}{/}g;
            $prel = "lib/$prel.pm";
            next unless -f "$app_root/$prel";
            my $p = parse_controller($prel);
            $found = auto_guard_for($p) if $p;
            last if $found;
        }
    }
    return $AUTO_CACHE{$key} = $found;
}

# ----------------------------------------------------------------- Root::auto path gates
# Root.pm's auto often protects whole URL prefixes ("LAYER 0: require admin for
# debug|setup|admin|log|proxmox|..."). Collect every
#   if ($c->req->path =~ m{REGEX}) { ... guard ... }
# block in Root::auto whose body guards (login redirect / role check / 403), and
# treat actions whose URL matches REGEX as guarded by Root.
my @ROOT_GATES;    # [ qr, text, offset ]
my @ROOT_EXEMPT;   # [ qr, text, offset ]
sub load_root_gates {
    my $rel = 'lib/Comserv/Controller/Root.pm';
    return unless -f "$app_root/$rel";
    my $root = parse_controller($rel) or return;
    my $auto = $root->{subs}{auto} or return;
    my $body = $auto->{body};
    while ($body =~ /\bif\s*\(\s*\$c\s*->\s*req(?:uest)?\s*->\s*path\s*=~\s*m\{(.+?)\}(i?)\s*\)\s*\{/g) {
        my ($rx, $ci) = ($1, $2);
        my $after = pos($body);
        # block text = up to the matching closing brace (simple depth count)
        my ($depth, $i) = (1, $after);
        while ($i < length($body) && $depth > 0) {
            my $ch = substr($body, $i, 1);
            $depth++ if $ch eq '{';
            $depth-- if $ch eq '}';
            $i++;
        }
        my $block = substr($body, $after, $i - $after);
        my $re = eval { $ci ? qr/$rx/i : qr/$rx/ } or next;
        my $g = direct_guards($block);
        if (%$g) { push @ROOT_GATES, [ $re, $rx, $-[0] ]; next }
        # "return 1" early exit placed before a gate exempts those paths from it
        push @ROOT_EXEMPT, [ $re, $rx, $-[0] ] if $block =~ /^\s*return\s+1\s*;\s*$/m;
    }
}
sub root_gate_for {
    my ($url) = @_;
    return unless defined $url && $url =~ m{^/};
    (my $path = $url) =~ s{^/}{};
    for my $g (@ROOT_GATES) {
        next unless $path =~ $g->[0];
        return if grep { $_->[2] < $g->[2] && $path =~ $_->[0] } @ROOT_EXEMPT;
        return $g->[1];
    }
    return;
}

# ----------------------------------------------------------------- severity
sub classify {
    my ($file, $name, $text) = @_;
    my (@why, $level);
    my $bump = sub { my ($l, $w) = @_; $level = $l if !defined $level || $l > $level; push @why, $w };

    if ($text =~ $RE_CRIT_FILE)   { $bump->(4, 'reads/writes files or takes a path param') }
    if ($text =~ $RE_CRIT_EXEC)   { $bump->(4, 'runs shell/git/ssh') }
    if ($text =~ /^[^'"\n]*`[^`\n]+`/m) { $bump->(4, 'runs shell (backticks)') }
    if ($text =~ $RE_CRIT_SECRET) { $bump->(4, 'touches secrets/credentials') }
    if ($text =~ $RE_HIGH)        { $bump->(3, 'changes state (DB write / POST / mail)') }
    if ($name =~ $RE_HIGH_NAME) {
        my $code_lines = () = $text =~ /^\s*\S/mg;    # tiny stash-only stubs (form pages) are not state changes
        $bump->(3, 'name implies state change') if $code_lines >= 10;
    }
    if ($text =~ $RE_MED || $file->{rel} =~ m{/Controller/Admin(?:/|\.pm)})
                                  { $bump->(2, 'reads DB / admin-area data') }
    $level //= 1;
    push @why, 'no sensitive pattern' unless @why;
    return ($level, \@why);
}

# url for display
sub action_url {
    my ($file, $s) = @_;
    my $ns = lc join '/', split /::/, $file->{short};
    my $a = $s->{attrs};
    if ($a =~ /\bPath\s*\(\s*['"]([^'"]*)['"]\s*\)/) {
        my $p = $1;
        return $p =~ m{^/} ? $p : "/$ns/$p";
    }
    return "/$ns" if $a =~ /\bPath\b(?!\s*\()/;
    return "/$ns/$s->{name}" if $a =~ /\bLocal\b/;
    return "/$s->{name}" if $a =~ /\bGlobal\b/;
    return "(chained)" if $a =~ /\bChained\b/;
    return "/$ns/$s->{name}";
}

# ----------------------------------------------------------------- scan
my @findings;
my %stats = (files => 0, actions => 0, allowed => 0, root_gated => 0);
load_root_gates();

for my $t (@targets) {
    my ($rel, $changed) = @$t;
    my $file = parse_controller($rel) or next;
    $stats{files}++;

    my @eps = grep { $_->{endpoint} } map { $file->{subs}{$_} } @{ $file->{order} };
    $stats{actions} += @eps;
    next unless @eps;

    my $auto = auto_guard_for($file);

    # per-endpoint reach + guards
    my %R;
    for my $s (@eps) { $R{ $s->{name} } = reach($file, $s->{name}) }

    # chained: an ancestor in the chain that guards covers its children
    my %guarded_by_chain;
    for my $s (@eps) {
        next unless $s->{attrs} =~ /\bChained\s*\(\s*['"]([^'"]+)['"]/;
        my $parent = $1;
        $parent =~ s{^.*/}{};
        my $hops = 0;
        while ($parent && $hops++ < 8 && exists $file->{subs}{$parent}) {
            my $pr = $R{$parent} // reach($file, $parent);
            if (%{ $pr->{guards} }) { $guarded_by_chain{ $s->{name} } = $parent; last }
            my $ps = $file->{subs}{$parent};
            last unless $ps->{attrs} =~ /\bChained\s*\(\s*['"]([^'"]+)['"]/;
            $parent = $1;
            $parent =~ s{^.*/}{};
        }
    }
    # CaptureArgs subs that only exist to be chain parents are not endpoints themselves
    @eps = grep { !($_->{attrs} =~ /\bCaptureArgs\b/ && $_->{attrs} !~ /\bArgs\b/) } @eps;

    my %count;
    my $guarded_n = 0;
    for my $s (@eps) {
        my $g = $R{ $s->{name} }{guards};
        if (%$g || $guarded_by_chain{ $s->{name} }) { $guarded_n++ }
        $count{$_}++ for keys %$g;
    }
    my ($dominant) = sort {
        (($a =~ /^inline:/) <=> ($b =~ /^inline:/))    # real guard subs beat idioms
            || $count{$b} <=> $count{$a}
            || $a cmp $b
    } keys %count;
    my $coverage = @eps ? $guarded_n / @eps : 0;

    my $basis;
    if ($auto)                  { $basis = 'auto' }
    elsif (!$dominant)          { $basis = 'none' }
    elsif ($coverage >= 0.5)    { $basis = 'dominant' }
    else                        { $basis = 'partial' }
    next if $basis eq 'auto';

    # staged: if auto/begin lines changed, every action is re-evaluated
    my $recheck_all = 0;
    if ($changed) {
        for my $h (qw(auto begin)) {
            my $s = $file->{subs}{$h} or next;
            $recheck_all = 1 if grep { $changed->{$_} } $s->{start} .. $s->{end};
        }
    }

    for my $s (@eps) {
        my $name = $s->{name};
        next if $name =~ /^(?:auto|begin|end)$/;
        next if %{ $R{$name}{guards} } || $guarded_by_chain{$name};
        if ($changed && !$recheck_all) {
            next unless grep { $changed->{$_} } $s->{start} .. $s->{end};
        }
        if (root_gate_for(action_url($file, $s))) { $stats{root_gated}++; next }
        my ($level, $why) = classify($file, $name, $R{$name}{text});
        next if $basis eq 'none'    && $level < 4;
        next if $basis eq 'partial' && $level < 3;
        if (my $al = allowed_by($file->{short}, $name)) { $stats{allowed}++; next }
        push @findings, {
            severity   => $LEVEL_NAME[$level],
            level      => $level,
            controller => $file->{pkg},
            file       => $file->{rel},
            action     => $name,
            line       => $s->{start},
            url        => action_url($file, $s),
            basis      => $basis,
            expected_guard => $dominant // '',
            guarded_actions => "$guarded_n/" . scalar(@eps),
            why        => $why,
        };
    }
}

@findings = sort { $b->{level} <=> $a->{level} || $a->{file} cmp $b->{file} || $a->{line} <=> $b->{line} } @findings;
if (defined $opt{min}) { @findings = grep { $_->{level} >= $LEVEL{ $opt{min} } } @findings }

# ----------------------------------------------------------------- output
if ($opt{json}) {
    my %sum = map { $_ => 0 } qw(CRITICAL HIGH MEDIUM LOW);
    $sum{ $_->{severity} }++ for @findings;
    my $out = {
        root => $app_root, mode => ($opt{staged} ? 'staged' : $opt{all} ? 'all' : 'file'),
        files_scanned => $stats{files}, endpoints_scanned => $stats{actions}, allowlisted => $stats{allowed}, root_gated => $stats{root_gated},
        summary => \%sum,
        findings => [ map { my %h = %$_; delete $h{level}; \%h } @findings ],
    };
    print JSON::PP->new->canonical->pretty->encode($out);
}
else {
    if (@findings) {
        print "auth-guard-check: " . scalar(@findings) . " controller action(s) missing the auth/role guard their file uses\n";
        for my $f (@findings) {
            printf "  [%-8s] %s::%s  (%s:%d)  %s\n", $f->{severity}, $f->{controller}, $f->{action}, $f->{file}, $f->{line}, $f->{url};
            printf "             basis=%s guard=%s (%s guarded) why: %s\n", $f->{basis}, $f->{expected_guard} || '-', $f->{guarded_actions}, join('; ', @{ $f->{why} });
        }
        print "  Fix: call the file's guard first (e.g. `return unless \$self->_require_admin(\$c);`), or add a reason line to script/git/auth_guard_allow.txt if intentionally public.\n";
    }
    elsif (!$opt{quiet}) {
        printf "auth-guard-check: OK - %d controller file(s), %d endpoint(s), no unguarded actions%s\n",
            $stats{files}, $stats{actions}, $stats{allowed} ? " ($stats{allowed} allowlisted)" : '';
    }
}

if (defined $opt{fail_on}) {
    my $th = $LEVEL{ $opt{fail_on} };
    exit 1 if grep { $_->{level} >= $th } @findings;
}
exit 0;
