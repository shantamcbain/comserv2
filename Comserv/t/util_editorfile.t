use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec;
use Cwd qw(abs_path);

use Comserv::Util::EditorFile;

package t::FakeC;
sub new {
    my ($class, $root) = @_;
    bless { root => $root }, $class;
}
sub path_to {
    my ($self, @parts) = @_;
    return $self->{root} unless @parts && defined $parts[0] && length $parts[0];
    return File::Spec->catdir($self->{root}, @parts);
}

package main;

my $parent = tempdir(CLEANUP => 1);
my $root   = File::Spec->catdir($parent, 'Comserv');
my $evil   = File::Spec->catdir($parent, 'Comserv-evil');
make_path(File::Spec->catdir($root, 'lib', 'Comserv'));
make_path($evil);
my $ok_file = File::Spec->catfile($root, 'lib', 'Comserv', 'Sample.pm');
open my $fh, '>', $ok_file or die $!;
print $fh "package Comserv::Sample;\n1;\n";
close $fh;
open my $efh, '>', File::Spec->catfile($evil, 'secret.txt') or die $!;
print $efh "outside\n";
close $efh;

my $c  = t::FakeC->new($root);
my $ef = Comserv::Util::EditorFile->new($c);
my $abs_root = abs_path($root);

is($ef->root, $abs_root, 'root is the canonical project directory');

# Normal app-relative path
{
    my $r = $ef->read_file($c, 'lib/Comserv/Sample.pm');
    ok($r->{content}, 'reads a normal app-relative path') or diag($r->{error});
    like($r->{content}, qr/package Comserv::Sample/, 'content is the sample file');
    is($r->{path}, abs_path($ok_file), 'success path is the real file');
}

# Leading Comserv/ repo-subdir prefix (the doubled-path case)
{
    my $r = $ef->read_file($c, 'Comserv/lib/Comserv/Sample.pm');
    ok($r->{content}, 'strips a leading Comserv/ prefix') or diag($r->{error});
    is($r->{path}, abs_path($ok_file), 'Comserv/ prefix resolves to the real file, not a nested Comserv/');
    ok(!-e File::Spec->catfile($root, 'Comserv', 'lib', 'Comserv', 'Sample.pm'),
        'did not look under a nested Comserv/ directory');
}

# Absolute path under the project root must not be joined again
{
    my $r = $ef->read_file($c, $ok_file);
    ok($r->{content}, 'accepts an absolute path already under the project root') or diag($r->{error});
    is($r->{path}, abs_path($ok_file), 'absolute path is not doubled onto the root');
}

# Absolute path under the repo parent with a Comserv/ prefix
{
    my $repo_style = File::Spec->catfile($parent, 'Comserv', 'lib', 'Comserv', 'Sample.pm');
    my $r = $ef->read_file($c, $repo_style);
    ok($r->{content}, 'maps a repo-root absolute path onto the app file') or diag($r->{error});
    is($r->{path}, abs_path($ok_file), 'repo-root absolute path is not doubled');
}

# Traversal and escapes
{
    my $r = $ef->read_file($c, 'lib/../Comserv-evil/secret.txt');
    is($r->{error}, 'Forbidden', 'rejects .. traversal in a relative path');
}
{
    my $r = $ef->read_file($c, '../Comserv-evil/secret.txt');
    is($r->{error}, 'Forbidden', 'rejects a path that starts with ..');
}
{
    my $r = $ef->read_file($c, File::Spec->catfile($evil, 'secret.txt'));
    is($r->{error}, 'Forbidden', 'rejects an absolute path outside the project root');
}
{
    # Old prefix match would allow "$root-evil/..." because it starts with $root
    my $r = $ef->read_file($c, $evil . '/secret.txt');
    is($r->{error}, 'Forbidden', 'rejects a prefix-sibling directory (root vs root-evil)');
}

# Missing but well-formed path
{
    my $r = $ef->read_file($c, 'lib/Comserv/NoSuchFile.pm');
    is($r->{error}, 'Not found', 'valid missing path is Not found, not Forbidden');
}

# Empty / junk
{
    my $r = $ef->read_file($c, '');
    is($r->{error}, 'Forbidden', 'empty path is Forbidden');
}
{
    my $r = $ef->read_file($c, "lib/Comserv/Sample.pm\0.txt");
    is($r->{error}, 'Forbidden', 'null byte in the path is Forbidden');
}

# Symlink that points outside the project root
{
    my $link = File::Spec->catfile($root, 'lib', 'escape.txt');
    symlink(File::Spec->catfile($evil, 'secret.txt'), $link) or die "symlink: $!";
    my $r = $ef->read_file($c, 'lib/escape.txt');
    is($r->{error}, 'Forbidden', 'rejects a symlink whose real path is outside the project root');
}

# Writes go to the real file, not a nested Comserv/ copy
{
    my $r = $ef->write_file($c, 'Comserv/lib/Comserv/Sample.pm', "package Comserv::Sample;\n# updated\n1;\n");
    ok($r->{success}, 'write with a Comserv/ prefix succeeds') or diag($r->{error});
    is($r->{path}, abs_path($ok_file), 'write updates the real file');
    my $txt = do { open my $tfh, '<', $ok_file or die $!; local $/; <$tfh> };
    like($txt, qr/# updated/, 'real file content was updated');
    ok(!-e File::Spec->catfile($root, 'Comserv', 'lib', 'Comserv', 'Sample.pm'),
        'write did not create a nested Comserv/ copy');
    ok(-e "$ok_file.bak", 'backup was written next to the real file');
}

# Write must not escape
{
    my $r = $ef->write_file($c, '../Comserv-evil/pwn.txt', "nope\n");
    ok(!$r->{success}, 'write refuses a path outside the project root');
    is($r->{error}, 'Forbidden', 'escaped write is Forbidden');
    ok(!-e File::Spec->catfile($evil, 'pwn.txt'), 'file outside the root was not created');
}

# New file under an existing directory
{
    my $r = $ef->write_file($c, 'lib/Comserv/New.txt', "hello\n");
    ok($r->{success}, 'can write a new file under an existing directory') or diag($r->{error});
    ok(-e File::Spec->catfile($root, 'lib', 'Comserv', 'New.txt'), 'new file exists under the project root');
}

# Write into a directory that does not exist is not allowed (parent abs_path fails)
{
    my $r = $ef->write_file($c, 'lib/missing-dir/New.txt', "hello\n");
    ok(!$r->{success}, 'write into a missing directory is refused');
}

# Dangling leaf symlink: -e is false, so a parent-only check would allow the
# write to follow the link outside the root.
{
    my $outside = File::Spec->catfile($evil, 'via-dangling.txt');
    my $link = File::Spec->catfile($root, 'lib', 'dangling.txt');
    symlink($outside, $link) or die "symlink: $!";
    ok(-l $link && !-e $link, 'fixture is a dangling symlink');
    my $r = $ef->write_file($c, 'lib/dangling.txt', "pwned\n");
    ok(!$r->{success}, 'write refuses a dangling leaf symlink');
    is($r->{error}, 'Forbidden', 'dangling symlink write is Forbidden');
    ok(!-e $outside, 'write did not create the symlink target outside the root');
}

done_testing;
