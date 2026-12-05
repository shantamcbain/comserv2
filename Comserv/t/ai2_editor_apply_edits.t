#!/usr/bin/env perl
# todo #2924 (E4b): POST /ai2/apply_edits - SEARCH/REPLACE change-only edits.
#  auth, confinement, unique / ambiguous / missing matches, overlap, all-or-nothing
#  across hunks and files, the save_file guards, atomic writes, logging without content.
use strict; use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec;
use JSON::MaybeXS qw(decode_json encode_json);

use Comserv::Util::Logging;
my @LOG;
{ no warnings 'redefine'; *Comserv::Util::Logging::log_with_details = sub { shift; push @LOG, [@_]; 1 }; }
eval { require Comserv::Controller::AI2; 1 } or plan skip_all => "AI2 failed to load: $@";
use Comserv::Util::EditorEdits;

my $parent = tempdir(CLEANUP => 1);
my $root   = File::Spec->catdir($parent, 'Comserv');
make_path("$root/lib", "$root/root");
{
    package FakeAction; sub new { bless { name => $_[1] }, $_[0] } sub name { $_[0]{name} }
    package FakeC; sub new { my ($c, %a) = @_; bless { s => $a{session} || {}, res => FakeRes->new, req => FakeReq->new($a{body}) }, $c }
    sub path_to { my ($s, @p) = @_; return $root unless @p && length $p[0]; return File::Spec->catdir($root, @p) }
    sub session { $_[0]{s} } sub res { $_[0]{res} } sub response { $_[0]{res} } sub req { $_[0]{req} }
    sub action { $_[0]{action} }
    package FakeReq; sub new { bless { b => $_[1] }, $_[0] } sub body { my $s = $_[0]{b}; return undef unless defined $s; open my $fh, '<', \$s; $fh }
    sub method { 'POST' } sub param { } sub header { } sub uri { 'http://t/' }
    package FakeRes; sub new { bless { status => 200, body => '' }, shift }
    sub status { $_[0]{status} = $_[1] if @_ > 1; $_[0]{status} } sub body { $_[0]{body} = $_[1] if @_ > 1; $_[0]{body} }
    sub content_type { 1 } sub header { }
}
my $ctrl = bless { logging => Comserv::Util::Logging->instance }, 'Comserv::Controller::AI2';
my $dev   = { username => 'dev',  roles => 'developer' };
my $admin = { username => 'shan', roles => ['admin'] };

sub put { my ($rel, $text) = @_; my $f = "$root/$rel"; my $d = $f; $d =~ s{/[^/]+$}{}; make_path($d);
    open my $fh, '>:raw', $f or die $!; print $fh $text; close $fh; return $f }
sub slurp { my $f = "$root/$_[0]"; open my $fh, '<:raw', $f or return undef; local $/; <$fh> }
sub lines { join '', map { "line $_\n" } 1 .. $_[0] }
sub edit {
    my ($session, $payload) = @_;
    my $c = FakeC->new(session => $session, body => (ref $payload ? encode_json($payload) : $payload));
    $ctrl->apply_edits($c);
    my $b = $c->res->body;
    my $j = (defined $b && length $b) ? (eval { decode_json($b) } || {}) : {};
    return ($c->res->status, $j);
}
sub h { my ($p, $s, $r) = @_; return { path => $p, search => $s, replace => $r } }
sub tree { my %t; require File::Find; File::Find::find({ no_chdir => 1, wanted => sub { return unless -f $_; my $r = $_; $r =~ s{^\Q$root\E/}{}; $t{$r} = slurp($r) } }, $root); \%t }
sub leftovers { scalar grep { /\.ai2edit-/ } keys %{ tree() } }

# ---------------- auth
put('lib/Auth.tt', lines(12));
for my $who ([ {}, 'anonymous' ], [ { username => 'bob', roles => ['user'] }, 'plain user' ],
             [ { username => 'ed', roles => ['editor'] }, 'content-editor' ], [ { username => 'hd', roles => ['helpdesk'] }, 'helpdesk' ]) {
    my ($st, $j) = edit($who->[0], { edits => [ h('lib/Auth.tt', "line 2\n", "two\n") ] });
    is($st, 403, "$who->[1]: 403");
    is(slurp('lib/Auth.tt'), lines(12), "$who->[1]: nothing changed");
}
{
    my $c = FakeC->new(session => {}); $c->{action} = FakeAction->new('apply_edits');
    ok(!$ctrl->auto($c), 'auto(): apply_edits is on the editor-action list (anonymous refused)');
    is($c->res->status, 403, 'auto(): anonymous gets 403');
    my $c2 = FakeC->new(session => $dev); $c2->{action} = FakeAction->new('apply_edits');
    ok($ctrl->auto($c2), 'auto(): developer reaches apply_edits');
}

# ---------------- bad requests
for my $bad ('not json', '{}', '{"edits":[]}', '{"edits":"x"}', '{"edits":[1]}', '{"edits":[{"path":"a"}]}',
             '{"edits":[{"path":"a","search":"x","replace":5}]}', '{"edits":[{"path":"","search":"x","replace":"y"}]}', '[]') {
    my ($st) = edit($dev, $bad);
    is($st, 400, "400 for $bad");
}
{
    my ($st, $j) = edit($dev, { edits => [ map { h('lib/Auth.tt', "line $_\n", "x\n") } 1 .. 61 ] });
    is($st, 400, 'more than 60 hunks: 400');
}

# ---------------- success paths
{
    put('lib/One.tt', lines(30));
    my ($st, $j) = edit($dev, { edits => [ h('lib/One.tt', "line 5\nline 6\n", "five\nsix\nsix-and-a-half\n") ] });
    is($st, 200, 'single hunk applies') or diag encode_json($j);
    ok($j->{success}, '  success');
    is($j->{files}[0]{path}, 'lib/One.tt', '  reports the path');
    is($j->{files}[0]{hunks}, 1, '  reports hunk count');
    is($j->{hunks}[0]{line}, 5, '  reports the line the hunk matched at');
    my $want = lines(30); $want =~ s/line 5\nline 6\n/five\nsix\nsix-and-a-half\n/;
    is(slurp('lib/One.tt'), $want, '  only the hunk changed');
    ok(-f "$root/lib/One.tt.bak" && slurp('lib/One.tt.bak') eq lines(30), '  .bak holds the old file');
    is(leftovers(), 0, '  no temp files left');
    my $mode = (stat "$root/lib/One.tt")[2] & 07777;
    ok($mode, '  file has a mode');
}
{   # admin too; several hunks in one file, order independent, deletion
    put('lib/Multi.tt', lines(40));
    my ($st, $j) = edit($admin, { edits => [ h('lib/Multi.tt', "line 30\n", "thirty\n"), h('lib/Multi.tt', "line 3\n", "three\n"), h('lib/Multi.tt', "line 20\nline 21\n", '') ] });
    is($st, 200, 'admin: three hunks, out of order') or diag encode_json($j);
    my $want = lines(40); $want =~ s/line 30\n/thirty\n/; $want =~ s/line 3\n/three\n/; $want =~ s/line 20\nline 21\n//;
    is(slurp('lib/Multi.tt'), $want, '  all three applied, deletion works');
    is($j->{files}[0]{hunks}, 3, '  3 hunks reported');
}
{   # a replacement may contain text that also matches elsewhere; hunks are matched on the ORIGINAL file
    put('lib/Orig.tt', "a\nb\nc\n");
    my ($st, $j) = edit($dev, { edits => [ h('lib/Orig.tt', "a\n", "b\n"), h('lib/Orig.tt', "b\n", "B\n") ] });
    is($st, 200, 'hunks match the original file, not each other\'s output');
    is(slurp('lib/Orig.tt'), "b\nB\nc\n", '  a->b, b->B (no chaining)');
}
{   # mid-file no trailing newline, and last line without newline
    put('lib/Eof.tt', "x\ny\nlast");
    my ($st, $j) = edit($dev, { edits => [ h('lib/Eof.tt', "last\n", "final\n") ] });
    is($st, 200, 'a "line\n" hunk matches an unterminated last line') or diag encode_json($j);
    is(slurp('lib/Eof.tt'), "x\ny\nfinal", '  and keeps the file without a trailing newline');
}
{   # CRLF files
    put('lib/Crlf.tt', "a\r\nb\r\nc\r\n");
    my ($st, $j) = edit($dev, { edits => [ h('lib/Crlf.tt', "b\n", "B1\nB2\n") ] });
    is($st, 200, 'LF hunk applies to a CRLF file');
    is(slurp('lib/Crlf.tt'), "a\r\nB1\r\nB2\r\nc\r\n", '  line endings preserved');
}
{   # unicode
    put('lib/U.tt', "caf\x{c3}\x{a9}\nplain\n");
    my ($st) = edit($dev, { edits => [ h('lib/U.tt', "caf\x{e9}\n", "caf\x{e9} \x{2713}\n") ] });
    is($st, 200, 'UTF-8 text hunk applies');
    is(slurp('lib/U.tt'), "caf\x{c3}\x{a9} \x{e2}\x{9c}\x{93}\nplain\n", '  encoded back as UTF-8');
}
{   # exec bit kept
    put('lib/run.pl', "#!/usr/bin/perl\nprint 1;\nprint 2;\n"); chmod 0755, "$root/lib/run.pl";
    my ($st) = edit($dev, { edits => [ h('lib/run.pl', "print 2;\n", "print 3;\n") ] });
    is($st, 200, 'perl script edited');
    is((stat "$root/lib/run.pl")[2] & 07777, 0755, '  mode kept');
}

# ---------------- match failures
{
    put('lib/M.tt', lines(20) . "dup\nx\ndup\nx\n");
    my $before = tree();
    my ($st, $j) = edit($dev, { edits => [ h('lib/M.tt', "line 2\n", "two\n"), h('lib/M.tt', "dup\nx\n", "y\n") ] });
    is($st, 422, 'ambiguous SEARCH: 422');
    ok(!$j->{success}, '  not successful');
    ok($j->{hunks}[0]{ok}, '  hunk 1 is fine');
    ok(!$j->{hunks}[1]{ok} && $j->{hunks}[1]{reason} =~ /matches 2 places \(lines 21, 23\)/, '  hunk 2: says it matches 2 places and where') or diag encode_json($j);
    is($j->{hunks}[1]{code}, 'ambiguous', '  code ambiguous');
    is_deeply(tree(), $before, '  nothing was written (all-or-nothing across hunks)');

    ($st, $j) = edit($dev, { edits => [ h('lib/M.tt', "no such line\n", "z\n") ] });
    is($st, 422, 'missing SEARCH: 422');
    like($j->{hunks}[0]{reason}, qr/not found/, '  reason says not found');
    is($j->{hunks}[0]{code}, 'no_match', '  code no_match');
    unlike(encode_json($j), qr/no such line/, '  the search text is not echoed back');

    ($st, $j) = edit($dev, { edits => [ h('lib/M.tt', "line 2\nline X\n", "z\n") ] });
    like($j->{hunks}[0]{reason}, qr/first line exists at line 2/, 'near miss: points at where the first line is');

    put('lib/Ws.tt', "if (1) {\n    do_it();   \n}\n");
    ($st, $j) = edit($dev, { edits => [ h('lib/Ws.tt', "if (1) {\n    do_it();\n}\n", "x\n") ] });
    like($j->{hunks}[0]{reason}, qr/trailing spaces/, 'near miss: trailing whitespace is named');
    is($j->{hunks}[0]{code}, 'whitespace', '  code whitespace');
    ($st, $j) = edit($dev, { edits => [ h('lib/Ws.tt', "if (1) {\n  do_it();   \n}\n", "x\n") ] });
    like($j->{hunks}[0]{reason}, qr/indentation/, 'near miss: indentation is named');
    is(slurp('lib/Ws.tt'), "if (1) {\n    do_it();   \n}\n", '  never auto-fixes: file untouched');

    ($st, $j) = edit($dev, { edits => [ h('lib/M.tt', "ine 2\n", "x\n") ] });
    like($j->{hunks}[0]{reason}, qr/whole lines/, 'a SEARCH that starts inside a line is refused');
    ($st, $j) = edit($dev, { edits => [ h('lib/M.tt', "line 1", "x\n") ] });
    is($st, 200, 'a SEARCH without a trailing newline still matches whole lines only ("line 1" is not "line 10")');
    like(slurp('lib/M.tt'), qr/^line 10$/m, '  line 10 was left alone');
    ($st, $j) = edit($dev, { edits => [ h('lib/M.tt', '', "x\n") ] });
    is($st, 422, 'empty SEARCH refused'); is($j->{hunks}[0]{code}, 'empty_search', '  code empty_search');
    ($st, $j) = edit($dev, { edits => [ h('lib/M.tt', "  \n\n", "x\n") ] });
    is($st, 422, 'whitespace-only SEARCH refused');
    ($st, $j) = edit($dev, { edits => [ h('lib/M.tt', "line 2\n", "line 2\n") ] });
    is($st, 422, 'a replacement identical to the search changes nothing: refused'); is($j->{code}, 'no_change', '  code no_change');

    ($st, $j) = edit($dev, { edits => [ h('lib/M.tt', "line 4\nline 5\n", "a\n"), h('lib/M.tt', "line 5\nline 6\n", "b\n") ] });
    is($st, 422, 'overlapping hunks: 422');
    is($j->{hunks}[1]{code}, 'overlap', '  code overlap');
    like($j->{hunks}[1]{reason}, qr/overlaps hunk 1/, '  names the other hunk');
}

# ---------------- multi-file atomicity
{
    put('lib/A.tt', lines(15)); put('lib/B.tt', lines(15));
    my $before = tree();
    my ($st, $j) = edit($dev, { edits => [ h('lib/A.tt', "line 3\n", "A3\n"), h('lib/B.tt', "line 99\n", "B\n") ] });
    is($st, 422, 'multi-file: one bad hunk fails the request');
    is_deeply(tree(), $before, '  neither file was touched, no .bak either');
    ok($j->{hunks}[0]{ok} && !$j->{hunks}[1]{ok}, '  per-hunk results show which one failed');

    ($st, $j) = edit($dev, { edits => [ h('lib/A.tt', "line 3\n", "A3\n"), h('lib/B.tt', "line 4\n", "B4\n") ] });
    is($st, 200, 'multi-file: both apply together');
    is(scalar @{ $j->{files} }, 2, '  two files reported');
    like(slurp('lib/A.tt'), qr/^A3$/m, '  A changed'); like(slurp('lib/B.tt'), qr/^B4$/m, '  B changed');

    # a guard failure in file 2 stops file 1 from being written
    put('lib/G1.tt', lines(15)); put('lib/G2.tt', lines(15));
    $before = tree();
    ($st, $j) = edit($dev, { edits => [ h('lib/G1.tt', "line 3\n", "ok\n"), h('lib/G2.tt', "line 3\n", "curl -k https://x\n") ] });
    is($st, 409, 'guard failure in the second file: 409');
    is($j->{path}, 'lib/G2.tt', '  names the file');
    is_deeply(tree(), $before, '  first file untouched too');

    # a write failure part-way restores the earlier files
    put('lib/W1.tt', lines(15)); put('lib/W2.tt', lines(15));
    my $real = \&Comserv::Util::EditorEdits::_atomic_write; my $n = 0;
    { no warnings 'redefine';
      local *Comserv::Util::EditorEdits::_atomic_write = sub { return 'disk full' if ++$n == 2; $real->(@_) };
      ($st, $j) = edit($dev, { edits => [ h('lib/W1.tt', "line 3\n", "W1\n"), h('lib/W2.tt', "line 3\n", "W2\n") ] });
    }
    is($st, 500, 'second write fails: 500');
    is(slurp('lib/W1.tt'), lines(15), '  first file was restored');
    is(slurp('lib/W2.tt'), lines(15), '  second file untouched');
    is(leftovers(), 0, '  no temp files left');
}

# ---------------- file changed on disk between read and write
{
    put('lib/Race.tt', lines(12));
    my $orig = \&Comserv::Util::EditorEdits::_slurp_raw; my $calls = 0;
    my ($st, $j);
    { no warnings 'redefine';
      local *Comserv::Util::EditorEdits::_slurp_raw = sub { if (++$calls == 2) { put('lib/Race.tt', lines(12) . "sneaky\n") } $orig->(@_) };
      ($st, $j) = edit($dev, { edits => [ h('lib/Race.tt', "line 2\n", "two\n") ] });
    }
    is($st, 409, 'file changed under us: 409'); is($j->{code}, 'changed', '  code changed');
    is(slurp('lib/Race.tt'), lines(12) . "sneaky\n", '  the other writer\'s content is kept');
}

# ---------------- confinement
{
    put('lib/In.tt', lines(12));
    my $outside = "$parent/outside.txt"; { open my $fh, '>', $outside; print $fh "secret line\nb\n"; }
    symlink($outside, "$root/lib/link.tt");
    symlink($parent, "$root/lib/dirlink");
    my @bad = ('../outside.txt', '/etc/passwd', "$parent/outside.txt", 'lib/../../outside.txt', 'lib/link.tt', 'lib/dirlink/outside.txt', ".git/config", 'lib/.ssh/x', "lib/In.tt\0x");
    for my $p (@bad) {
        my ($st, $j) = edit($dev, { edits => [ h('lib/In.tt', "line 2\n", "two\n"), h($p, "secret line\n", "pwned\n") ] });
        ok($st == 403 || $st == 422 || $st == 400, "refused: " . join('', map { /[[:print:]]/ ? $_ : sprintf('\\x%02x', ord) } split //, $p) . " ($st)");
        is(slurp('lib/In.tt'), lines(12), '  and the good hunk in the same request was not applied');
    }
    open my $fh, '<', $outside; local $/; is(<$fh>, "secret line\nb\n", 'outside file untouched');
    my ($st, $j) = edit($dev, { edits => [ h('lib/nope.tt', "x\n", "y\n") ] });
    is($st, 422, 'a missing file is a hunk failure'); like($j->{hunks}[0]{reason}, qr/does not exist/, '  says so');
    ok(!-e "$root/lib/nope.tt", '  never created');
    # absolute path under the root and Comserv/ prefix are accepted like save_file
    ($st, $j) = edit($dev, { edits => [ h("$root/lib/In.tt", "line 2\n", "two\n") ] });
    is($st, 200, 'absolute path under the root is accepted'); 
    ($st, $j) = edit($dev, { edits => [ h("Comserv/lib/In.tt", "line 3\n", "three\n") ] });
    is($st, 200, 'Comserv/-prefixed path is accepted'); is($j->{files}[0]{path}, 'lib/In.tt', '  normalised path reported');
    # binary file
    put('lib/bin.dat', "\xff\xfe\x00\x01line\n");
    ($st, $j) = edit($dev, { edits => [ h('lib/bin.dat', "line\n", "x\n") ] });
    is($st, 422, 'binary file refused'); like($j->{hunks}[0]{reason}, qr/UTF-8/, '  says why');
}

# ---------------- guards: same as save_file
{
    put('root/e.tt', lines(14));
    my ($st, $j) = edit($dev, { edits => [ h('root/e.tt', "line 4\n", "line 4\n# ... rest of file unchanged\n") ] });
    is($st, 422, 'elision marker in the REPLACE: 422'); is($j->{code}, 'elision', '  code elision');
    is(slurp('root/e.tt'), lines(14), '  untouched');
    ($st, $j) = edit($dev, { confirm_shrink => 1, ack_insecure_tls => 1, edits => [ h('root/e.tt', "line 4\n", "// ... existing code ...\n") ] });
    is($st, 422, 'elision refused even with both confirmations');

    put('root/s.tt', lines(40));
    my $big = join '', map { "line $_\n" } 3 .. 30;
    ($st, $j) = edit($dev, { edits => [ h('root/s.tt', join('', map { "line $_\n" } 5 .. 30), "gone\n") ] });
    is($st, 409, 'a hunk that deletes >30% of the file: 409'); is($j->{code}, 'shrink', '  code shrink');
    is(slurp('root/s.tt'), lines(40), '  untouched');
    ($st, $j) = edit($dev, { confirm_shrink => 1, edits => [ h('root/s.tt', join('', map { "line $_\n" } 5 .. 30), "gone\n") ] });
    is($st, 200, 'confirm_shrink saves it');
    put('root/h.tt', "<!-- A -->\n<!-- B -->\n<!-- C -->\n" . lines(30));
    ($st, $j) = edit($dev, { edits => [ h('root/h.tt', "<!-- A -->\n<!-- B -->\n<!-- C -->\n", "new top\n") ] });
    is($st, 409, 'removing the header lines needs confirmation'); is($j->{code}, 'shrink', '  code shrink');
    ($st, $j) = edit($dev, { edits => [ h('root/h.tt', "<!-- C -->\n", "<!-- C -->\n<!-- D -->\n") ] });
    is($st, 200, 'small additive hunk is fine');

    put('root/t.tt', lines(12));
    ($st, $j) = edit($dev, { edits => [ h('root/t.tt', "line 3\n", "my \$ua = LWP::UserAgent->new(ssl_opts => { verify_hostname => 0 });\n") ] });
    is($st, 409, 'TLS off: 409'); is($j->{code}, 'insecure_tls', '  code insecure_tls');
    ok(ref $j->{problems} eq 'ARRAY' && @{ $j->{problems} }, '  problems listed');
    is(slurp('root/t.tt'), lines(12), '  untouched');
    ($st, $j) = edit($dev, { ack_insecure_tls => 1, edits => [ h('root/t.tt', "line 3\n", "curl -k https://x\n") ] });
    is($st, 200, 'ack_insecure_tls saves it');
    ($st, $j) = edit($dev, { edits => [ h('root/t.tt', "line 4\n", "line 4 changed\n") ] });
    is($st, 200, 'an occurrence already in the file does not need a new ack');

    # perl -c
    put('lib/Good.pm', "package Good;\nuse strict;\nsub a { 1 }\nsub b { 2 }\n1;\n");
    ($st, $j) = edit($dev, { edits => [ h('lib/Good.pm', "sub b { 2 }\n", "sub b { 2 \n") ] });
    is($st, 422, '.pm with a syntax error: 422'); is($j->{code}, 'syntax', '  code syntax');
    like($j->{detail}, qr/lib\/Good\.pm: /, '  names the file'); unlike($j->{detail}, qr{/tmp/}, '  no temp path in the message');
    is(slurp('lib/Good.pm'), "package Good;\nuse strict;\nsub a { 1 }\nsub b { 2 }\n1;\n", '  untouched, no .bak');
    ok(!-e "$root/lib/Good.pm.bak", '  no .bak for a refused edit');
    ($st, $j) = edit($dev, { edits => [ h('lib/Good.pm', "sub b { 2 }\n", "sub b { 3 }\n") ] });
    is($st, 200, 'valid .pm edit applies');
    # one bad perl file blocks a good file
    put('lib/Ok2.tt', lines(12));
    my $before = tree();
    ($st, $j) = edit($dev, { edits => [ h('lib/Ok2.tt', "line 2\n", "two\n"), h('lib/Good.pm', "sub a { 1 }\n", "sub a { \n") ] });
    is($st, 422, 'a syntax error in one file stops the whole request');
    is_deeply(tree(), $before, '  nothing written anywhere');
}

# ---------------- logging
{
    my @l = grep { ($_->[4] // '') eq 'ai2_apply_edits' } @LOG;
    ok(scalar(@l) > 5, 'apply_edits is logged');
    ok((grep { ($_->[5] // '') =~ /user=dev path=lib\/One\.tt result=saved hunks=1/ } @l), 'a save logs user, path, hunk count');
    ok((grep { ($_->[5] // '') =~ /result=refused code=no_match/ } @l), 'a refusal logs the code');
    ok((grep { ($_->[5] // '') =~ /result=saved.*confirm_shrink=1/ } @l), 'overrides are logged');
    ok(!(grep { ($_->[5] // '') =~ /secret line|pwned|curl -k|sneaky|line 2\n|five\n/ } @l), 'content is never logged');
}
done_testing;
