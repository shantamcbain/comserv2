#!/usr/bin/env perl
use strict;
use warnings;
use utf8;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec;
use Cwd qw(abs_path);
use Fcntl qw(O_CREAT O_WRONLY);

use Comserv::Util::Handoffs;

ok(Comserv::Util::Handoffs::roles_allowed([qw(admin)]), 'admin allowed');
ok(Comserv::Util::Handoffs::roles_allowed('developer'), 'developer allowed');
ok(Comserv::Util::Handoffs::roles_allowed('editor,user'), 'editor allowed in list');
ok(!Comserv::Util::Handoffs::roles_allowed([qw(user)]), 'plain user refused');
ok(!Comserv::Util::Handoffs::roles_allowed([]), 'empty roles refused');
ok(!Comserv::Util::Handoffs::roles_allowed(undef), 'undef roles refused');

ok(Comserv::Util::Handoffs::name_ok('2026-11-27-todo-2840-standing-agent-rules.md'), 'valid name');
ok(!Comserv::Util::Handoffs::name_ok('../2026-11-27-todo-2840-x.md'), 'name with .. refused');
ok(!Comserv::Util::Handoffs::name_ok('2026-11-27-todo-2840-x.md/../../etc/passwd'), 'slash in name refused');
ok(!Comserv::Util::Handoffs::name_ok('README.md'), 'README is not a handoff name');
ok(!Comserv::Util::Handoffs::name_ok('2026-11-27-todo-2840-x.txt'), 'non-md refused');

my $dir = tempdir(CLEANUP => 1);
my $h = Comserv::Util::Handoffs->new(dir => $dir);

# list sort: date, then todo number, latest first
sub write_md {
    my ($name, $body, $mtime) = @_;
    my $path = File::Spec->catfile($dir, $name);
    open my $fh, '>', $path or die $!;
    print $fh $body;
    close $fh;
    utime($mtime, $mtime, $path) if $mtime;
    return $path;
}

write_md('2026-11-26-todo-100-older.md', "# Older\n\n## Worktree and branch\n- Branch: aisystem\n", 1000);
write_md('2026-11-27-todo-10-small.md',  "# Small id\n\n## Worktree and branch\n- Branch: other\n", 2000);
write_md('2026-11-27-todo-2840-later.md', "# Later todo\n\n## Worktree and branch\n- Worktree: /home/shanta/.comserv/worktrees/aisystem/Comserv\n- Branch: aisystem\n", 3000);

my $list = $h->list;
is(scalar @$list, 3, 'lists three valid handoffs');
is($list->[0]{name}, '2026-11-27-todo-2840-later.md', 'latest date then higher todo id first');
is($list->[1]{name}, '2026-11-27-todo-10-small.md', 'same date, lower todo id second');
is($list->[2]{name}, '2026-11-26-todo-100-older.md', 'earlier date last');
is($list->[0]{title}, 'Later todo', 'title from first heading');

# path escape: .. and a file outside
my $outside = File::Spec->catfile($dir, '..', 'secret.md');
# actually write outside the temp handoffs dir
my $parent = abs_path($dir);
$outside = File::Spec->catfile($parent, '..', 'handoff-secret-test.md');
# stay inside tempdir's parent - tempdir is unique; write sibling
my $evil_dir = tempdir(CLEANUP => 1);
my $evil = File::Spec->catfile($evil_dir, 'secret.md');
open my $efh, '>', $evil or die $!;
print $efh "SECRET\n";
close $efh;

my ($real, $err) = $h->resolve('../secret.md');
ok(!$real, 'resolve refuses .. name');
is($err, 'invalid', '.. name is invalid');

($real, $err) = $h->read_file('2026-11-27-todo-2840-../x.md');
ok(!$real, 'crafted name with .. refused');
is($err, 'invalid', 'crafted .. error is invalid');

# symlink out
my $link_name = '2026-11-27-todo-1-escape.md';
my $link = File::Spec->catfile($dir, $link_name);
symlink($evil, $link) or die "symlink: $!";
($real, $err) = $h->resolve($link_name);
ok(!$real, 'symlink out is refused');
is($err, 'forbidden', 'symlink out error is forbidden');
my ($data, $rerr) = $h->read_file($link_name);
ok(!$data, 'read of symlink-out refused');
is($rerr, 'forbidden', 'read symlink-out is forbidden');

# size cap
my $big_name = '2026-11-27-todo-2-big.md';
my $big = File::Spec->catfile($dir, $big_name);
open my $bfh, '>', $big or die $!;
print $bfh 'x' x (Comserv::Util::Handoffs::MAX_BYTES() + 1);
close $bfh;
($real, $err) = $h->resolve($big_name);
ok(!$real, 'oversize file refused');
is($err, 'too_large', 'oversize error is too_large');

# good read
($data, $rerr) = $h->read_file('2026-11-27-todo-2840-later.md');
ok($data && !$rerr, 'reads a valid handoff') or diag($rerr);
like($data->{content}, qr/Worktree and branch/, 'content includes heading');

# worktree matching
ok(Comserv::Util::Handoffs::matches_worktree($data->{content}, 'aisystem', 'aisystem'),
    'matches worktree path and branch in heading');
ok(!Comserv::Util::Handoffs::matches_worktree($data->{content}, 'schema', 'schema'),
    'does not match a different worktree');
my $other = write_md('2026-11-27-todo-3-nohead.md', "Goal\n\nJust mentions aisystem in passing.\n", 4000);
($data, $rerr) = $h->read_file('2026-11-27-todo-3-nohead.md');
ok($data, 'reads file with no worktree heading');
ok(!Comserv::Util::Handoffs::matches_worktree($data->{content}, 'aisystem', 'aisystem'),
    'without the heading, a passing mention does not match');

is(Comserv::Util::Handoffs::worktree_from_cwd('/home/shanta/.comserv/worktrees/aisystem/Comserv'),
    'aisystem', 'cwd worktree parse');

my $latest = $h->latest_for_worktree('aisystem', 'aisystem');
ok($latest, 'latest_for_worktree finds one');
is($latest->{name}, '2026-11-27-todo-2840-later.md', 'latest matching is the later aisystem file, not the older one');


# stays_under: realpath confinement reused by AI::get_page_doc (todo #2896)
my $confine = tempdir(CLEANUP => 1);
my $inside_dir = File::Spec->catdir($confine, 'Documentation');
make_path($inside_dir);
my $inside = File::Spec->catfile($inside_dir, 'ok.tt');
open my $infh, '>', $inside or die $!;
print $infh "ok";
close $infh;
my $outside2 = File::Spec->catfile(tempdir(CLEANUP => 1), 'secret.txt');
open my $ofh, '>', $outside2 or die $!;
print $ofh "secret";
close $ofh;
is(Comserv::Util::Handoffs::stays_under($inside, $inside_dir), abs_path($inside),
    'stays_under: file under the root is allowed');
ok(!Comserv::Util::Handoffs::stays_under($outside2, $inside_dir),
    'stays_under: file outside the root is refused');
my $escape_link = File::Spec->catfile($inside_dir, 'escape.tt');
symlink $outside2, $escape_link or die "symlink: $!";
ok(!Comserv::Util::Handoffs::stays_under($escape_link, $inside_dir),
    'stays_under: symlink that escapes the root is refused');

done_testing;
