#!/usr/bin/env perl
# todo #2924 (E4, E7): save_file / create_file guards.
#  elision markers are refused; a big shrink or a lost header needs confirm_shrink;
#  turning TLS verification off needs ack_insecure_tls. Refusals touch nothing.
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
use Comserv::Util::EditorFile;
eval { require Comserv::Controller::AI2; 1 } or plan skip_all => "AI2 failed to load: $@";

my $parent = tempdir(CLEANUP => 1);
my $root   = File::Spec->catdir($parent, 'Comserv');
make_path("$root/lib", "$root/root");
{
    package FakeC; sub new { bless { s => $_[1] || {}, body => $_[2], res => FakeRes->new, req => FakeReq->new($_[2]) }, $_[0] }
    sub path_to { my ($s, @p) = @_; return $root unless @p && length $p[0]; return File::Spec->catdir($root, @p) }
    sub session { $_[0]{s} } sub res { $_[0]{res} } sub response { $_[0]{res} } sub req { $_[0]{req} }
    package FakeReq; sub new { bless { b => $_[1] }, $_[0] } sub body { my $s = $_[0]{b}; return undef unless defined $s; open my $fh, '<', \$s; $fh }
    sub method { 'POST' } sub param { } sub header { } sub uri { 'http://t/' }
    package FakeRes; sub new { bless { status => 200, body => '' }, shift }
    sub status { $_[0]{status} = $_[1] if @_ > 1; $_[0]{status} } sub body { $_[0]{body} = $_[1] if @_ > 1; $_[0]{body} }
    sub content_type { 1 } sub header { }
}
my $ef = Comserv::Util::EditorFile->new(FakeC->new);
sub put { my ($rel, $text) = @_; my $f = "$root/$rel"; my $d = $f; $d =~ s{/[^/]+$}{}; make_path($d);
    open my $fh, '>:utf8', $f or die $!; print $fh $text; close $fh; return $f }
sub slurp { my $f = "$root/$_[0]"; open my $fh, '<:utf8', $f or return undef; local $/; <$fh> }
sub lines { join '', map { "line $_\n" } 1 .. $_[0] }

# ---------------- E4: elision markers
for my $m ('# ... rest of file unchanged', '// ... existing code ...', '/* ... rest of the code ... */', '<!-- ... unchanged ... -->',
           '    ...', '# existing code here', '// rest of the file unchanged', '# [...]', '# ... other methods unchanged') {
    put('lib/E.tt', lines(12));
    my $r = $ef->write_file(FakeC->new, 'lib/E.tt', lines(12) . "$m\n");
    ok(!$r->{success} && ($r->{code} // '') eq 'elision' && $r->{status} == 422, "elision refused: $m");
    is(slurp('lib/E.tt'), lines(12), '  file untouched');
    ok(!-e "$root/lib/E.tt.bak", '  no backup made for a refused write');
}
{
    my $r = $ef->create_file(FakeC->new, 'lib/NewElide.tt', "<p>a</p>\n# ... rest of file unchanged\n");
    ok(!$r->{success} && $r->{code} eq 'elision', 'create_file refuses elision too');
    ok(!-e "$root/lib/NewElide.tt", '  nothing created');
}
{   # legit text is not flagged
    my $ok = "my \$s = 'wait...';\nprint \"Loading...\\n\";\n# a normal comment about the rest of the page\nmy \@x = (1, 2, 3);\n";
    put('lib/Ok.tt', "x\n");
    my $r = $ef->write_file(FakeC->new, 'lib/Ok.tt', $ok);
    ok($r->{success}, 'normal text containing "..." and "rest of" is not flagged') or diag encode_json($r);
    # a marker already on disk is not blamed on the new text
    put('lib/Had.tt', lines(3) . "// ... existing code ...\n");
    $r = $ef->write_file(FakeC->new, 'lib/Had.tt', lines(3) . "// ... existing code ...\nmore\n");
    ok($r->{success}, 'a marker line that is already in the file is allowed');
}

# ---------------- E4: shrink guard
{
    put('root/big.tt', lines(40));
    my $r = $ef->write_file(FakeC->new, 'root/big.tt', lines(20));
    ok(!$r->{success} && $r->{code} eq 'shrink' && $r->{status} == 409 && $r->{error} eq 'Confirmation required', '40 -> 20 lines needs confirmation');
    like($r->{detail}, qr/from 40 to 20 lines/, '  says how big the change is');
    is(slurp('root/big.tt'), lines(40), '  file untouched');
    ok(!-e "$root/root/big.tt.bak", '  no backup on refusal');
    $r = $ef->write_file(FakeC->new, 'root/big.tt', lines(20), confirm_shrink => 1);
    ok($r->{success}, 'confirm_shrink => 1 saves it');
    is(slurp('root/big.tt'), lines(20), '  written');

    put('root/ok.tt', lines(40));
    $r = $ef->write_file(FakeC->new, 'root/ok.tt', lines(30));
    ok($r->{success}, 'a 25% loss is allowed without confirmation');

    put('root/edge.tt', lines(40));
    $r = $ef->write_file(FakeC->new, 'root/edge.tt', lines(27));
    ok(!$r->{success} && $r->{code} eq 'shrink', '32.5% loss is refused (over the 30% line)');

    put('root/small.tt', lines(8));
    $r = $ef->write_file(FakeC->new, 'root/small.tt', "x\n");
    ok($r->{success}, 'files under 10 lines can be rewritten freely');

    put('root/head.tt', "<!-- header A -->\n<!-- header B -->\n<!-- header C -->\n" . lines(30));
    $r = $ef->write_file(FakeC->new, 'root/head.tt', lines(33));
    ok(!$r->{success} && $r->{code} eq 'shrink' && (grep { /header/ } @{ $r->{problems} }), 'same length but the header lines are gone: confirmation needed');
    $r = $ef->write_file(FakeC->new, 'root/head.tt', "<!-- header A -->\n<!-- header B -->\n<!-- header C -->\nnew\n" . lines(29));
    ok($r->{success}, 'header kept: fine');
    put('root/head2.tt', "package X;\nuse strict;\n" . lines(30));
    $r = $ef->write_file(FakeC->new, 'root/head2.tt', "package Y;\nuse strict;\n" . lines(30));
    ok($r->{success}, 'changing one of the first lines is not "losing the header"');
}

# ---------------- E7: TLS verification off
my @tls = (
    q{ssl_opts => { verify_hostname => 0 }}, q{$ua->ssl_opts(verify_hostname => 0);}, q{SSL_verify_mode => 0x00},
    q{SSL_verify_mode => SSL_VERIFY_NONE}, q{$ENV{PERL_LWP_SSL_VERIFY_HOSTNAME} = 0;}, q{{ rejectUnauthorized: false }},
    q{process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0'}, q{curl -k https://x}, q{curl -sSLk https://x}, q{curl --insecure https://x},
    q{wget --no-check-certificate https://x}, q{requests.get(u, verify=False)}, q{InsecureSkipVerify: true},
    q{curl_setopt($c, CURLOPT_SSL_VERIFYPEER, false);}, q{ssl_verify => 0},
);
for my $t (@tls) {
    my $r;
    put('root/t.tt', "hello\n");
    $r = $ef->write_file(FakeC->new, 'root/t.tt', "hello\n$t\n");
    ok(!$r->{success} && ($r->{code} // '') eq 'insecure_tls' && $r->{status} == 409, "TLS off needs ack: $t") or diag encode_json($r);
    is(slurp('root/t.tt'), "hello\n", '  file untouched');
}
{
    my $r = $ef->write_file(FakeC->new, 'root/t.tt', "hello\nverify_hostname => 0\n", ack_insecure_tls => 1);
    ok($r->{success}, 'ack_insecure_tls => 1 saves it');
    $r = $ef->write_file(FakeC->new, 'root/t.tt', "hello\nverify_hostname => 0\nmore\n");
    ok($r->{success}, 'an occurrence already in the file does not need a new ack');
    $r = $ef->write_file(FakeC->new, 'root/t.tt', "hello\nverify_hostname => 0\nverify_hostname => 0\n");
    ok(!$r->{success} && $r->{code} eq 'insecure_tls', 'a NEW occurrence does');
    $r = $ef->create_file(FakeC->new, 'root/new_tls.tt', "curl -k https://x\n");
    ok(!$r->{success} && $r->{code} eq 'insecure_tls' && $r->{status} == 409, 'create_file needs the ack too');
    ok(!-e "$root/root/new_tls.tt", '  nothing created');
    $r = $ef->create_file(FakeC->new, 'root/new_tls.tt', "curl -k https://x\n", ack_insecure_tls => 1);
    ok($r->{success}, 'create_file with the ack works');
    for my $good (q{verify_hostname => 1}, q{curl -sS https://x}, q{curl --key k.pem --cert c.pem https://x}, q{SSL_verify_mode => SSL_VERIFY_PEER}, q{verify=True}) {
        put('root/g.tt', "x\n");
        $r = $ef->write_file(FakeC->new, 'root/g.tt', "x\n$good\n");
        ok($r->{success}, "not flagged: $good") or diag encode_json($r);
    }
}
# findings helpers
is_deeply([Comserv::Util::EditorFile->insecure_tls_findings('', "ok\n")], [], 'no findings on clean text');
is_deeply([Comserv::Util::EditorFile->elision_findings('', "ok\n")], [], 'no elision on clean text');

# ---------------- controller: flags + status codes + logging
my $ctrl = bless { logging => Comserv::Util::Logging->instance }, 'Comserv::Controller::AI2';
my $dev = { username => 'dev', roles => 'developer' };
sub save {
    my ($method, $payload) = @_;
    my $c = FakeC->new($dev, encode_json($payload));
    $ctrl->$method($c);
    my $j = eval { decode_json($c->res->body) } || {};
    return ($c->res->status, $j);
}
{
    put('root/c.tt', lines(40));
    my ($st, $j) = save('save_file', { path => 'root/c.tt', content => lines(10) });
    is($st, 409, 'save_file: shrink -> 409');
    is($j->{code}, 'shrink', '  code=shrink in the JSON');
    ok(ref $j->{problems} eq 'ARRAY' && @{ $j->{problems} }, '  problems listed');
    is(slurp('root/c.tt'), lines(40), '  untouched');
    ($st, $j) = save('save_file', { path => 'root/c.tt', content => lines(10), confirm_shrink => 1 });
    is($st, 200, 'save_file: confirm_shrink in the body saves it');
    ($st, $j) = save('save_file', { path => 'root/c.tt', content => "a\n# ... rest of file unchanged\n", confirm_shrink => 1, ack_insecure_tls => 1 });
    is($st, 422, 'save_file: elision is refused even with both confirmations');
    is($j->{code}, 'elision', '  code=elision');
    put('root/c.tt', lines(5));
    ($st, $j) = save('save_file', { path => 'root/c.tt', content => "a\ncurl -k https://x\n" });
    is($st, 409, 'save_file: TLS off -> 409');
    is($j->{code}, 'insecure_tls', '  code=insecure_tls');
    ($st, $j) = save('save_file', { path => 'root/c.tt', content => "a\ncurl -k https://x\n", ack_insecure_tls => 1 });
    is($st, 200, 'save_file: ack_insecure_tls saves');
    ($st, $j) = save('create_file', { path => 'root/c2.tt', content => "a\nverify=False\n" });
    is($st, 409, 'create_file: TLS off -> 409');
    ($st, $j) = save('create_file', { path => 'root/c2.tt', content => "a\nverify=False\n", ack_insecure_tls => 1 });
    is($st, 200, 'create_file: ack saves');
    my @l = grep { ($_->[4] // '') eq 'ai2_editor_write' } @LOG;
    ok((grep { ($_->[5] // '') =~ /result=refused code=shrink/ } @l), 'a refused shrink is logged');
    ok((grep { ($_->[5] // '') =~ /result=saved.*confirm_shrink=1/ } @l), 'an override is logged');
    ok((grep { ($_->[5] // '') =~ /ack_insecure_tls=1/ } @l), 'a TLS acknowledgement is logged');
    ok(!(grep { ($_->[5] // '') =~ /curl -k|line 1\n/ } @l), 'content is never logged');
}
done_testing;
