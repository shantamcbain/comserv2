use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use File::Path qw(make_path);
use JSON::MaybeXS qw(encode_json decode_json);
use Cwd ();
use lib 'lib';
use Comserv::Util::Git;

# Never touch the live registries.
my $live_wt = '/home/shanta/PycharmProjects/comserv2/Comserv/root/config/worktrees.json';
my $live_shared = ($ENV{HOME} // '/home/shanta') . '/.comserv/config/external_repos.json';
my @wt_before = -e $live_wt ? ((stat $live_wt)[7, 9]) : (-1, -1);
my @shared_before = -e $live_shared ? ((stat $live_shared)[7, 9]) : (-1, -1);

my $root = tempdir(CLEANUP => 1);
my $canon_dir = File::Spec->catdir($root, 'primary', 'root', 'config');
make_path($canon_dir) or die $!;
my $canon = File::Spec->catfile($canon_dir, 'worktrees.json');
my $shared = File::Spec->catfile($root, 'external_repos.json');

_write($canon, {
    base_dir => File::Spec->catdir($root, 'worktrees'),
    branches => { demo => { port => 4123, label => 'Demo branch' } },
    external_repos => {
        openbafang => { label => 'Local OpenBafang', repo => '/tmp/does-not-need-to-exist', hermes_port => 1 },
    },
});
_write($shared, {
    android => {
        label => 'Shared Android',
        repo  => '/tmp/shared-android',
        hermes_port => 9190,
    },
    openbafang => {
        label => 'Shared OpenBafang',
        repo  => '/tmp/shared-openbafang',
        hermes_port => 9120,
    },
});

$Comserv::Util::Git::WORKTREE_CONFIG_CANONICAL = $canon;
$Comserv::Util::Git::EXTERNAL_REPOS_REGISTRY   = $shared;
Comserv::Util::Git::_reset_worktree_config_cache();

# Union: android comes from shared; openbafang local label/repo wins.
my $merged = Comserv::Util::Git::_merged_external_repos();
is($merged->{android}{label}, 'Shared Android', 'shared key is visible');
is($merged->{android}{hermes_port}, 9190, 'shared hermes_port kept');
is($merged->{openbafang}{label}, 'Local OpenBafang', 'per-checkout wins on key clash');
is($merged->{openbafang}{repo}, '/tmp/does-not-need-to-exist', 'per-checkout repo wins');
ok(!exists $merged->{branches}, 'shared/local merge does not import branches');

my $git = Comserv::Util::Git->new;
my $android = $git->external_repo('ANDROID');
ok($android, 'external_repo is case-insensitive');
is($android->{key}, 'android', 'external_repo key is lowercased');
is($android->{label}, 'Shared Android', 'external_repo reads the merged registry');
is($android->{hermes_port}, 9190, 'external_repo hermes_port from shared');

my $targets = $git->list_targets(undef);
my %tby = map { $_->{key} => $_ } @$targets;
ok($tby{android}, 'list_targets includes shared android');
ok($tby{openbafang}, 'list_targets includes local openbafang');
like($tby{openbafang}{label}, qr/Local OpenBafang/, 'list_targets uses the winning local label');

my $list = $git->build_worktree_list;
my %lby = map { $_->{name} => $_ } @$list;
ok($lby{main}, 'build_worktree_list still starts with main');
is($lby{demo}{port}, 4123, 'per-checkout branch port unchanged');
ok($lby{android}, 'build_worktree_list includes shared android');
is($lby{android}{external}, 1, 'android row is marked external');
ok($lby{openbafang}, 'build_worktree_list includes openbafang');
like($lby{openbafang}{label}, qr/Local OpenBafang/, 'build_worktree_list uses the winning local label');

# Missing shared file is fail-soft: local entries remain, no exception.
{
    my $missing = File::Spec->catfile($root, 'no-such-external-repos.json');
    local $Comserv::Util::Git::EXTERNAL_REPOS_REGISTRY = $missing;
    my $only = Comserv::Util::Git::_merged_external_repos();
    ok(!exists $only->{android}, 'missing shared file adds no android');
    is($only->{openbafang}{label}, 'Local OpenBafang', 'local entry survives a missing shared file');
}

# Bad JSON is fail-soft.
{
    my $bad = File::Spec->catfile($root, 'bad-external-repos.json');
    _write_raw($bad, "not json\n");
    local $Comserv::Util::Git::EXTERNAL_REPOS_REGISTRY = $bad;
    my $only = eval { Comserv::Util::Git::_merged_external_repos() };
    is($@, '', 'bad shared JSON does not die');
    ok($only && !exists $only->{android}, 'bad shared JSON is treated as empty');
    is($only->{openbafang}{label}, 'Local OpenBafang', 'local entry survives bad shared JSON');
}

# Wrapped { external_repos => { ... } } shape is accepted.
{
    my $wrapped = File::Spec->catfile($root, 'wrapped-external-repos.json');
    _write($wrapped, { external_repos => { extra => { label => 'Wrapped', repo => '/tmp/wrapped' } } });
    local $Comserv::Util::Git::EXTERNAL_REPOS_REGISTRY = $wrapped;
    my $got = Comserv::Util::Git::_merged_external_repos();
    is($got->{extra}{label}, 'Wrapped', 'wrapped external_repos object is unwrapped');
}

# register_shared_external_repo validation + successful write.
my $allow = File::Spec->catdir($root, 'allowed');
make_path($allow) or die $!;
my $repo_dir = File::Spec->catdir($allow, 'sample');
make_path($repo_dir) or die $!;
_run_git($repo_dir, 'init');

my $reg_file = File::Spec->catfile($root, 'register-target.json');
$Comserv::Util::Git::EXTERNAL_REPOS_REGISTRY   = $reg_file;
$Comserv::Util::Git::EXTERNAL_REPOS_ALLOWED_ROOT = $allow;

my $bad_key = $git->register_shared_external_repo({
    key => 'Android App', label => 'Nope', repo => $repo_dir,
});
ok(!$bad_key->{ok}, 'invalid key is rejected');
like($bad_key->{error}, qr/Key must be/i, 'invalid key message');

my $bad_path = $git->register_shared_external_repo({
    key => 'sample', label => 'Sample', repo => '/etc',
});
ok(!$bad_path->{ok}, 'path outside allowed root is rejected');

my $not_git = File::Spec->catdir($allow, 'notgit');
make_path($not_git) or die $!;
my $no_git = $git->register_shared_external_repo({
    key => 'sample', label => 'Sample', repo => $not_git,
});
ok(!$no_git->{ok}, 'non-git path is rejected');
like($no_git->{error}, qr/git repository/i, 'non-git message');

my $ok = $git->register_shared_external_repo({
    key => 'Sample',
    label => '  Sample repo  ',
    repo => $repo_dir,
    hermes_port => 9333,
});
ok($ok->{ok}, 'valid registration succeeds') or diag($ok->{error});
is($ok->{key}, 'sample', 'registered key is lowercased');
is($ok->{label}, 'Sample repo', 'label is trimmed');
is($ok->{hermes_port}, 9333, 'hermes_port stored');
is($ok->{repo}, Cwd::realpath($repo_dir), 'repo is the real path');
ok(-f $reg_file, 'shared registry file was created');
my $written = decode_json(_slurp($reg_file));
is($written->{sample}{label}, 'Sample repo', 'shared file contains the new key');
is($written->{sample}{hermes_port}, 9333, 'shared file stores hermes_port');

# Registered key is visible through the merger when local has no override.
Comserv::Util::Git::_reset_worktree_config_cache();
my $after = Comserv::Util::Git::_merged_external_repos();
is($after->{sample}{label}, 'Sample repo', 'new shared key is merged in');

# Default allowed root is $ENV{HOME}, not a hardcoded username path.
{
    local $Comserv::Util::Git::EXTERNAL_REPOS_ALLOWED_ROOT;
    local $ENV{HOME} = '/tmp/not-shanta';
    is(Comserv::Util::Git::_external_repos_allowed_root(), '/tmp/not-shanta',
        'allowed root defaults to HOME when the override is unset');
}

my $bad_label = $git->register_shared_external_repo({
    key => 'sample',
    label => 'Bad <script>',
    repo => $repo_dir,
});
ok(!$bad_label->{ok}, 'label with angle brackets is rejected');
like($bad_label->{error}, qr/Label contains invalid characters/, 'angle-bracket label message');
my $after_label = decode_json(_slurp($reg_file));
is($after_label->{sample}{label}, 'Sample repo', 'rejected HTML label was not written');
ok(index(_slurp($reg_file), 'Bad <script>') < 0, 'registry file does not contain the rejected label');

my @wt_after = -e $live_wt ? ((stat $live_wt)[7, 9]) : (-1, -1);
my @shared_after = -e $live_shared ? ((stat $live_shared)[7, 9]) : (-1, -1);
is_deeply(\@wt_after, \@wt_before, 'live worktrees.json untouched');
is_deeply(\@shared_after, \@shared_before, 'live shared registry untouched by the test');

done_testing();

sub _write {
    my ($path, $obj) = @_;
    open my $fh, '>', $path or die "write $path: $!";
    print $fh encode_json($obj);
    close $fh;
}
sub _write_raw {
    my ($path, $raw) = @_;
    open my $fh, '>', $path or die "write $path: $!";
    print $fh $raw;
    close $fh;
}
sub _slurp {
    my ($path) = @_;
    open my $fh, '<', $path or die "read $path: $!";
    local $/;
    my $s = <$fh>;
    close $fh;
    return $s;
}
sub _run_git {
    my ($dir, @args) = @_;
    my $rc = system('git', '-C', $dir, @args, '--quiet');
    # git init --quiet is supported; if a hook prints, ignore.
    # Some git versions want init -q before other args.
    if ($rc != 0 && $args[0] eq 'init') {
        $rc = system('git', '-C', $dir, 'init', '-q');
    }
    die "git @args failed in $dir (rc=$rc)" if $rc != 0;
}

