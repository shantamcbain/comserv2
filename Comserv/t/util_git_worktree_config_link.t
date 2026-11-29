use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use JSON::MaybeXS qw(encode_json decode_json);
use lib 'lib';
use Comserv::Util::Git;

# Never touch the live registry. The linker reads this override.
my $live = '/home/shanta/PycharmProjects/comserv2/Comserv/root/config/worktrees.json';
my @live_before = (stat $live)[7, 9];

my $root = tempdir(CLEANUP => 1);
my $canon_dir = File::Spec->catdir($root, 'primary', 'root', 'config');
mkdir File::Spec->catdir($root, 'primary');
mkdir File::Spec->catdir($root, 'primary', 'root');
mkdir $canon_dir or die $!;
my $canon = File::Spec->catfile($canon_dir, 'worktrees.json');
_write($canon, { branches => { a => { port => 1 } }, external_repos => {} });
$Comserv::Util::Git::WORKTREE_CONFIG_CANONICAL = $canon;

my $git = Comserv::Util::Git->new;
$git->{logging} = bless {}, 'TLog';

# 1) A directory symlink into the primary tree must not remove the canonical file.
my $alias = File::Spec->catfile($root, 'alias');
symlink File::Spec->catdir($root, 'primary'), $alias or die $!;
ok($git->_ensure_worktree_config_link(undef, $alias), 'symlinked checkout is already the canonical file');
ok(-f $canon && !-l $canon, 'canonical file still a regular file');
is(decode_json(_slurp($canon))->{branches}{a}{port}, 1, 'canonical contents unchanged');

# 2) Private copy: missing branch is merged, conflicting port stays canonical, bytes are backed up.
my $app = File::Spec->catdir($root, 'wt', 'root', 'config');
mkdir File::Spec->catdir($root, 'wt');
mkdir File::Spec->catdir($root, 'wt', 'root');
mkdir $app or die $!;
my $priv = File::Spec->catfile($app, 'worktrees.json');
my $private_obj = {
    branches => { a => { port => 9 }, b => { port => 2 } },
    external_repos => { android => { label => 'Android' } },
    update_all_skip => ['ghost'],
};
_write($priv, $private_obj);
ok($git->_ensure_worktree_config_link(undef, File::Spec->catdir($root, 'wt')), 'private copy replaced');
is(readlink($priv), $canon, 'checkout now links the canonical file');
my $merged = decode_json(_slurp($canon));
is($merged->{branches}{a}{port}, 1, 'canonical port wins on conflict');
is($merged->{branches}{b}{port}, 2, 'missing branch row was merged');
is($merged->{external_repos}{android}{label}, 'Android', 'missing external repo was merged');
is_deeply($merged->{update_all_skip}, ['ghost'], 'missing top-level key was merged');
like(_slurp($canon), qr/\n\s+"/, 'merged registry is pretty, not one line');
my $bak_dir = "$ENV{HOME}/.comserv/worktree-config-backups";
my @baks = glob("$bak_dir/*wt-" . '*' . ".json");
ok(@baks, 'private bytes copied outside the checkout') or diag $bak_dir;
my $kept = decode_json(_slurp($baks[-1]));
is($kept->{branches}{a}{port}, 9, 'backup still has the private port');

# 3) Invalid JSON is left in place. Canonical file is not rewritten for this case.
my $bad_app = File::Spec->catdir($root, 'bad');
mkdir $bad_app or die $!;
mkdir File::Spec->catdir($bad_app, 'root') or die $!;
mkdir File::Spec->catdir($bad_app, 'root', 'config') or die $!;
my $bad = File::Spec->catfile($bad_app, 'root', 'config', 'worktrees.json');
_write_raw($bad, "not json\n");
my $canon_mtime = (stat $canon)[9];
ok(!$git->_ensure_worktree_config_link(undef, $bad_app), 'invalid private JSON refused');
ok(-f $bad && !-l $bad, 'invalid private file still a regular file');
is((stat $canon)[9], $canon_mtime, 'canonical mtime unchanged after a refused merge');

# 4) A correct absolute symlink is left alone.
ok($git->_ensure_worktree_config_link(undef, File::Spec->catdir($root, 'wt')), 'second call is a no-op');
is(readlink($priv), $canon, 'link target unchanged');

# 5) A correct relative symlink is not unlinked and recreated.
my $rel_dir = File::Spec->catdir($root, 'rel', 'root', 'config');
mkdir File::Spec->catdir($root, 'rel');
mkdir File::Spec->catdir($root, 'rel', 'root');
mkdir $rel_dir or die $!;
my $rel = File::Spec->catfile($rel_dir, 'worktrees.json');
my $rel_target = '../../../primary/root/config/worktrees.json';
symlink $rel_target, $rel or die $!;
ok($git->_ensure_worktree_config_link(undef, File::Spec->catdir($root, 'rel')), 'relative link accepted');
is(readlink($rel), $rel_target, 'relative link text was not rewritten');

# 6) Restore decision. copy() must not run when dest is any symlink.
my $missing = File::Spec->catfile($root, 'missing.json');
is(Comserv::Util::Git::_registry_link_failure_action($missing, $canon), 'restore',
    'missing name is restored');
my $regular = File::Spec->catfile($root, 'regular.json');
_write_raw($regular, "{}\n");
is(Comserv::Util::Git::_registry_link_failure_action($regular, $canon), 'restore',
    'regular file is restored');
is(Comserv::Util::Git::_registry_link_failure_action($priv, $canon), 'already',
    'link to the canonical file is not a restore target');
my $wrong = File::Spec->catfile($root, 'wrong.json');
symlink $regular, $wrong or die $!;
is(Comserv::Util::Git::_registry_link_failure_action($wrong, $canon), 'leave',
    'symlink to another file is not copied through');
my $dangling = File::Spec->catfile($root, 'dangling.json');
symlink File::Spec->catfile($root, 'no-such-target.json'), $dangling or die $!;
is(Comserv::Util::Git::_registry_link_failure_action($dangling, $canon), 'leave',
    'dangling symlink is not copied through');

# 7) Canonical path comes from the env var or the checkout, not a hardcoded home path.
{
    local $Comserv::Util::Git::WORKTREE_CONFIG_CANONICAL;
    local $ENV{COMSERV_WORKTREES_JSON} = $canon;
    local $ENV{COMSERV_GIT_REPO};
    is(Comserv::Util::Git::_canonical_worktree_config_path(), $canon, 'COMSERV_WORKTREES_JSON wins');
}
{
    local $Comserv::Util::Git::WORKTREE_CONFIG_CANONICAL;
    local $ENV{COMSERV_WORKTREES_JSON};
    local $ENV{COMSERV_GIT_REPO};
    my $derived = Comserv::Util::Git::_canonical_worktree_config_path();
    is($derived, $live, 'derived path is this checkout registry');
    ok(-f $derived && !-l $derived, 'derived path is a regular file');
}
my $src = _slurp('lib/Comserv/Util/Git.pm');
unlike($src, qr/return '\/home\/shanta\/PycharmProjects/, 'no hardcoded home path return');

# A worktree .git file must resolve to the primary root, not the worktree.
my $fake = File::Spec->catdir($root, 'fake');
my $fake_git = File::Spec->catdir($fake, 'primary', '.git', 'worktrees', 'wt');
mkdir $fake or die $!;
mkdir File::Spec->catdir($fake, 'primary') or die $!;
mkdir File::Spec->catdir($fake, 'primary', '.git') or die $!;
mkdir File::Spec->catdir($fake, 'primary', '.git', 'worktrees') or die $!;
mkdir $fake_git or die $!;
my $fake_app = File::Spec->catdir($fake, 'wt', 'Comserv', 'lib', 'Comserv', 'Util');
mkdir File::Spec->catdir($fake, 'wt');
mkdir File::Spec->catdir($fake, 'wt', 'Comserv');
mkdir File::Spec->catdir($fake, 'wt', 'Comserv', 'lib');
mkdir File::Spec->catdir($fake, 'wt', 'Comserv', 'lib', 'Comserv');
mkdir $fake_app or die $!;
my $fake_pm = File::Spec->catfile($fake_app, 'Git.pm');
_write_raw($fake_pm, "package Fake;\n");
_write_raw(File::Spec->catfile($fake, 'wt', '.git'), "gitdir: $fake_git\n");
is(Comserv::Util::Git::_primary_repo_root($fake_pm), File::Spec->catdir($fake, 'primary'),
    'worktree gitdir resolves to the primary root');

my @live_after = (stat $live)[7, 9];
is_deeply(\@live_after, \@live_before, 'live registry untouched');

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

package TLog;
sub log_with_details { 1 }
