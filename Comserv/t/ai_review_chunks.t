use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);
use JSON::PP qw(encode_json);
use Comserv::Util::AI::CodeReviewer;

# Code Guard, Dec 16 2026: the commit reviewer must cover every changed file of
# a large commit (it used to read the first 60k chars and drop the rest).
# The changelog fragment dated 2026-12-20 is the audit ship note, not this test.
# No network: the provider and usage model are local fakes.

package T::Q;
sub new { my ($c, @r) = @_; bless { q => [@r], calls => [] }, $c }
sub chat { my ($s, $c, %a) = @_; push @{ $s->{calls} }, \%a; my $r = shift @{ $s->{q} };
           ref $r eq 'HASH' ? $r : { success => 0, error => 'no scripted reply' } }
package T::U;
sub new { bless {}, shift }
# Name matches AI::Usage->log, which is what ReviewRun calls. The builtin
# log() is not used in this package; the method call is unambiguous.
sub log { 1 }
package main;

sub root_with {
    my (%cfg) = @_;
    my $d = tempdir(CLEANUP => 1);
    mkdir "$d/data" or die;
    open my $fh, '>', "$d/data/ai_reviewer.json" or die;
    print $fh encode_json({ enabled => 1, mode => 'block', primary => 'anthropic/claude-sonnet-5.5',
        alternate => 'openai/gpt-6-sol', prices => {}, max_tokens => 8000, free_models => [], %cfg });
    close $fh;
    open $fh, '>', "$d/data/ai_model_chains.json" or die; print $fh '{"chain_coding":[]}'; close $fh;
    return $d;
}
sub rep { my (%r) = @_; { success => 1, usage => { prompt_tokens => 10, completion_tokens => 5, cost => 0.001 },
          response => encode_json({ correctness => 5, security => 5, quality => 5, verdict => 'pass',
                                    summary => 'ok', findings => [], %r }) } }
sub file_diff {
    my ($name, $chars, $marker) = @_;
    my $body = '';
    my $n = 0;
    while (length($body) < $chars) {
        $body .= "@@ -" . ($n * 10 + 1) . ",0 +" . ($n * 10 + 1) . ",8 @@\n" . ("+my \$v$n = 1; # padding padding padding\n" x 8);
        $n++;
    }
    $body .= "+$marker\n" if $marker;
    return "diff --git a/$name b/$name\nindex 1..2 100644\n--- a/$name\n+++ b/$name\n$body";
}
sub run_it {
    my ($root, $diff, @replies) = @_;
    my $rv = Comserv::Util::AI::CodeReviewer->new(root => $root);
    my $q  = T::Q->new(@replies);
    my $r  = $rv->review(undef, diff => $diff, author_models => ['grok-4.7'], provider => $q, usage_model => T::U->new);
    return ($rv, $r, $q);
}
sub prompts { join "\n", map { $_->{messages}[1]{content} } @{ $_[0]->{calls} } }

# 1. small diff: one call, no parts note
{
    my ($rv, $r, $q) = run_it(root_with(), file_diff('lib/A.pm', 500), rep());
    ok($r->{ok}, 'small diff reviewed');
    is(scalar @{ $q->{calls} }, 1, 'one call');
    is($r->{parts}, 1, 'one part');
    unlike(prompts($q), qr/reviewed in \d+ parts/, 'no parts note');
}

# 2. the Dec 5 case: 176k-char commit, critical line near 155k must reach a reviewer
{
    my $diff = file_diff('lib/A.pm', 60000) . file_diff('lib/B.pm', 50000) . file_diff('root/x.md', 20000)
             . file_diff('script/git/weekly_code_audit.py', 40000, 'shell=isinstance(cmd, str)');
    ok(length($diff) > 160000, 'big diff built (' . length($diff) . ' chars)');
    # Chunk count depends on packing. Script more replies than the expected
    # parts so an extra chunk is not a 'no scripted reply' failure. The
    # security=2 reply is second; the merge keeps the lowest score either way.
    my ($rv, $r, $q) = run_it(root_with(max_diff_chars => 60000),
        $diff, rep(), rep(security => 2, findings => [{ file => 'w.py', line => 48, severity => 'high', reason => 'shell' }]),
        rep(), rep(), rep(), rep(), rep(), rep(), rep(), rep(), rep(), rep());
    ok($r->{ok}, 'big diff reviewed');
    ok($r->{parts} >= 3, "split into $r->{parts} parts");
    is(scalar @{ $q->{calls} }, $r->{parts}, 'one call per part');
    like(prompts($q), qr/shell=isinstance/, 'line past 60k reached the reviewer');
    like(prompts($q), qr/part 1 of \d+/, 'parts note present');
    unlike(prompts($q), qr/diff cut at/, 'nothing silently cut');
    is($r->{review}{security}, 2, 'merged review keeps the lowest score');
    is(scalar(grep { $_->{severity} eq 'high' } @{ $r->{review}{findings} }), 1, 'findings merged');
    ok($rv->should_block($r), 'block mode still blocks on the high finding');
    is_deeply($r->{files_not_reviewed}, [], 'no file left unreviewed');
    my @md_part = grep { $_->{messages}[1]{content} =~ m{^diff --git a/root/x\.md}m } @{ $q->{calls} };
    is($md_part[0], $q->{calls}[-1], 'docs file reviewed last');
}

# 3. over the chunk cap: unreviewed files are named, not dropped
{
    my $diff = file_diff('lib/A.pm', 25000) . file_diff('lib/B.pm', 25000) . file_diff('lib/C.pm', 25000);
    my ($rv, $r, $q) = run_it(root_with(max_diff_chars => 30000, max_review_chunks => 2), $diff, rep(), rep());
    ok($r->{ok}, 'capped review ok');
    is(scalar @{ $q->{calls} }, 2, 'only 2 calls (cap)');
    is_deeply($r->{files_not_reviewed}, ['lib/C.pm'], 'C.pm reported as not reviewed');
    ok((grep { ($_->{reason} // '') =~ /^NOT REVIEWED/ && $_->{file} =~ /C\.pm/ } @{ $r->{review}{findings} }), 'NOT REVIEWED finding');
    is($r->{review}{verdict}, 'warn', 'verdict warn');
    ok(!$rv->should_block($r), 'not blocked just for size');
    my $v = $rv->gate_view($r);
    like($v->{warning}, qr/NOT reviewed.*lib\/C\.pm/, 'gate view names the file');
}

# 4. one file bigger than a chunk is split at hunks, header repeated
{
    my $rv = Comserv::Util::AI::CodeReviewer->new(root => root_with(max_diff_chars => 30000));
    my $p = $rv->diff_chunks(file_diff('lib/Big.pm', 70000));
    ok(@{ $p->{chunks} } >= 3, 'big file split into ' . scalar(@{ $p->{chunks} }) . ' chunks');
    ok(!(grep { $_->{text} !~ /^diff --git a\/lib\/Big\.pm/ } @{ $p->{chunks} }), 'each chunk has the file header');
    ok(!(grep { length($_->{text}) > 30000 } @{ $p->{chunks} }), 'no chunk over the limit');
    is_deeply($p->{partial}, [], 'nothing cut');
}

# 5. a part that no model can review fails the whole review (fail closed)
{
    my $diff = file_diff('lib/A.pm', 25000) . file_diff('lib/B.pm', 25000);
    my ($rv, $r, $q) = run_it(root_with(max_diff_chars => 30000), $diff, rep(), { success => 0, error => 'HTTP 500' });
    ok(!$r->{ok}, 'failed part fails the review');
    like($r->{reason}, qr/^part 2 of 2: all reviewer models failed/, 'reason names the part');
    ok($rv->should_block($r), 'blocked');
}

done_testing;
