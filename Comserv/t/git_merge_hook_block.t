use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);
use Cwd qw(getcwd);

# A merge whose content applies but whose MERGE COMMIT is refused by a hook
# (the Comserv commit-gate) used to leave MERGE_HEAD behind. The next merge then
# failed with "You have not concluded your merge", and the dashboard hid Abort
# because it only revealed it on conflicts — a checkout with no way out
# (2026-12-14, aisystem -> main). merge_branch now classifies that case as
# commit_blocked and rolls the half-merge back; merge_target_state reports the
# state the Abort button keys off.
{
    package FakePath;
    sub new { bless {}, shift }
    sub stringify { $ENV{COMSERV_GIT_REPO} }

    package FakeReq;
    sub new { bless {}, shift }
    sub param { undef }

    package FakeC;
    sub new { bless { stash => {}, session => {} }, shift }
    sub config  { {} }
    sub path_to { FakePath->new }
    sub stash   { $_[0]->{stash} }
    sub session { $_[0]->{session} }
    sub req     { FakeReq->new }
}

my $have_git = system('git --version >/dev/null 2>&1') == 0;
plan skip_all => 'git unavailable' unless $have_git;

use_ok('Comserv::Util::Git') or BAIL_OUT('Cannot load Comserv::Util::Git');

my $dir = tempdir(CLEANUP => 1);

sub g {
    my @a = @_;
    my $rc = system('git', '-C', $dir, @a);
    return $rc;
}

g('init', '-q', '-b', 'main');
# This machine sets core.hooksPath globally (~/.git-hooks, which is where
# commit-gate lives), which makes a repo's own .git/hooks/scripts invisible.
# Point this throwaway repo at its own hooks dir so the fake gate runs.
g('config', 'core.hooksPath', "$dir/.git/hooks");
g('config', 'user.email', 'test@example.invalid');
g('config', 'user.name', 'Merge Gate Test');
open my $fh, '>', "$dir/a.txt" or die $!;
print $fh "base\n";
close $fh;
g('add', 'a.txt');
g('commit', '-q', '-m', 'base');
g('checkout', '-q', '-b', 'feat');
open $fh, '>', "$dir/b.txt" or die $!;
print $fh "feature\n";
close $fh;
g('add', 'b.txt');
g('commit', '-q', '-m', 'feature work');
g('checkout', '-q', 'main');

# A hook that refuses the merge commit exactly the way commit-gate does.
my $hook = "$dir/.git/hooks/pre-merge-commit";
open $fh, '>', $hook or die "cannot write $hook: $!";
print $fh "#!/bin/sh\n"
    . "echo 'commit-gate: BLOCKED (pre-merge-commit). Only commits/merges made through the '\n"
    . "echo 'Comserv Git page are allowed (Shanta rule).'\n"
    . "exit 1\n";
close $fh;
chmod 0755, $hook;

local $ENV{COMSERV_GIT_REPO} = $dir;
my $git = Comserv::Util::Git->new;
isa_ok($git, 'Comserv::Util::Git');
my $c = FakeC->new;

my $before = $git->merge_target_state($c, $dir);
ok($before->{success}, 'merge_target_state works on a clean checkout');
is($before->{merge_in_progress}, 0, 'no merge in progress before the attempt');

my $was_cwd = getcwd();
my $res = $git->merge_branch($c, 'feat', { repo => $dir, skip_secret_guard => 1 });

is($res->{success}, 0, 'merge is reported as failed');
is($res->{reason}, 'commit_blocked', 'failure is classified as commit_blocked, not a generic merge_failed');
ok($res->{aborted}, 'the hook-blocked half-merge was rolled back automatically');
is($res->{merge_in_progress}, 0, 'no merge left in progress after the rollback');
ok(!-e "$dir/.git/MERGE_HEAD", 'MERGE_HEAD is gone, so a retry cannot hit "not concluded"');
ok(-e "$dir/a.txt", 'target worktree still has its own file');
ok(!-e "$dir/b.txt", 'the incoming branch content was rolled back out of the worktree');
like($res->{error_msg} // '', qr/refused by a git hook/, 'message names the cause: a hook refused the commit');
like($res->{error_msg} // '', qr/commit-gate: BLOCKED/, 'message quotes the hook text so the operator sees it');
is(getcwd(), $was_cwd, 'merge_branch did not change the process cwd');

my $after = $git->merge_target_state($c, $dir);
is($after->{merge_in_progress}, 0, 'merge_target_state agrees the checkout is clean again');

# ---------------------------------------------------------------------------
# merge_abort must clear the checkout the merge actually ran in, not just the
# one this server happens to run from. A branch -> main merge commits in the
# PRIMARY checkout while the request is served from a linked worktree; aborting
# repo_path() alone reported "No merge was in progress" and left MERGE_HEAD in
# the primary, so every retry was refused as nested/incomplete (2026-12-14).
# ---------------------------------------------------------------------------
my $wt = "$dir-wt";
my $rc = system('git', '-c', 'core.hooksPath=', '-C', $dir, 'worktree', 'add', '-q', $wt, 'feat');
is($rc, 0, 'linked worktree created for the abort test');

# Leave a real half-merge in the PRIMARY checkout: content applies, the hook
# refuses the merge commit, so MERGE_HEAD survives.
system('git', '-c', "core.hooksPath=$dir/.git/hooks", '-C', $dir, 'merge', '--no-ff', 'feat');
ok(-e "$dir/.git/MERGE_HEAD", 'a hook-blocked merge left MERGE_HEAD in the primary checkout');

# The server now runs from the linked worktree (repo_path), like :4006 does.
local $ENV{COMSERV_GIT_REPO} = $wt;
my $wt_git = Comserv::Util::Git->new;
my $abort = $wt_git->merge_abort($c);

is($abort->{success}, 1, 'merge_abort succeeds even though the half-merge is not in repo_path()');
ok(!-e "$dir/.git/MERGE_HEAD", 'MERGE_HEAD in the PRIMARY checkout was cleared');
is_deeply([ grep { $_ eq $dir } @{ $abort->{aborted_repos} || [] } ], [$dir],
    'the report names the primary checkout that was aborted');
like($abort->{output} // '', qr/aborted/i, 'output says what happened');

my $again = $wt_git->merge_abort($c);
is($again->{success}, 1, 'a second abort is still successful (idempotent)');
is($again->{output}, 'No merge was in progress.', 'second abort reports that nothing was in progress');

system('git', '-c', 'core.hooksPath=', '-C', $dir, 'worktree', 'remove', '--force', $wt);

done_testing();
