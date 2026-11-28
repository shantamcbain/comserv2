use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

use_ok('Comserv::Util::CommitMessage') or BAIL_OUT('Cannot load CommitMessage');

my $CM = 'Comserv::Util::CommitMessage';

sub V { $CM->can('validate')->(@_) }
sub N { $CM->can('normalize')->(@_) }

# --- hardcoded excerpts of the two garbage commits (work without git history)
my $excerpt_c51797 = join("\n",
    '+package Comserv::Model::AI2::DailyPlanContext;',
    '+# Phase 1 (todo #2840): server-side Daily Planning context for POST /ai2/chat',
    '+# when context=daily_plan. Read-only. The client may send a date; it must not',
    '+# send the todo list -- any client "todos" field is ignored.',
    '+#',
    '+# Prefer CalendarFeed::my_day_items when present (todo #2841, may land in',
    '+# this worktree). Else CalendarFeed::feed_sites + our loader. Else',
    '+# user_site_roles + the Todo model. Overdue items are added by this',
    '+# module because my_day_items is the day\'s scheduled list only.',
    '+#',
    '+# Owner: cathy',
    '+# Last Modified: 2023-04-05',
    '+',
    '+use Moose;',
    '+use namespace::autoclean;',
);
my $excerpt_5dfcc = join("\n",
    'It looks like you\'ve provided a detailed patch for a module in the Comserv project, specifically focusing on the AI classification and routing logic. Here\'s a summary of the key changes and additions:',
    '',
    '### Key Changes and Additions:',
    '',
    '1. **In-Process LLM-Classify Cache**:',
    '   - Added a cache mechanism to store LLM classification results in memory.',
    '   - The cache is cleared after a certain time (`$_LLM_CL_TTL`).',
    '   - The cache key is constructed from the agent, phase, and the first 400 characters of the prompt.',
    '',
    '2. **Plain General Prompt Skip**:',
    '   - Added a function `_plain_general_skip_llm` to skip LLM classification for short, clearly general prompts.',
    '   - This function checks if the prompt is too short or too long, and if it matches certain patterns (e.g., "take me to", "go to", "navigate to").',
    '',
    '3. **Classification Prompt Handling**:',
    '   - Modified the `_classify_prompt_for_routing` function to handle LLM classification differently based on the prompt length and context.',
    '   - If the prompt is short and clearly general, it skips LLM classification.',
);

ok(!V($excerpt_c51797)->{ok}, 'hardcoded c51797fd9 excerpt fails validate');
ok(!V($excerpt_5dfcc)->{ok}, 'hardcoded 5dfcc48d7 excerpt fails validate');
like(V($excerpt_c51797)->{reason}, qr/\S/, 'c51797 excerpt has a reason');
like(V($excerpt_5dfcc)->{reason}, qr/preamble/i, '5dfcc excerpt is a preamble');

SKIP: {
    my $sha = 'c51797fd9';
    my $msg = _git_message($sha);
    skip "sha $sha not in this repo", 1 unless defined $msg;
    ok(!V($msg)->{ok}, "live commit $sha fails validate");
}
SKIP: {
    my $sha = '5dfcc48d7';
    my $msg = _git_message($sha);
    skip "sha $sha not in this repo", 1 unless defined $msg;
    ok(!V($msg)->{ok}, "live commit $sha fails validate");
}

ok(!V("+foo\n-bar\n\@\@ -1,3 +1,4 \@\@\ndiff --git a/x b/x\nindex 123..456")->{ok},
    'diff-line message fails');
ok(!V("```\nfix(git): fine\n\n- a bullet\n```")->{ok}, 'fenced message fails');
ok(!V('x' x 73)->{ok}, 'subject of 73 characters fails');
ok(!V("fix(git): short subject\n- bullet with no blank line")->{ok},
    'body without a blank line after the subject fails');
ok(!V('a' x 1201)->{ok}, 'message longer than 1200 characters fails');
ok(!V("sub foo {")->{ok}, 'sub foo { fails');
ok(!V("my \$x = 1;")->{ok}, 'my assignment fails');
ok(!V("use strict;")->{ok}, 'use strict fails');
ok(!V("def f():")->{ok}, 'def line fails');
ok(!V("import os")->{ok}, 'import line fails');
ok(!V('')->{ok}, 'empty fails');
ok(!V("   \n\t")->{ok}, 'whitespace only fails');
ok(!V("Here is the commit message:\n\nfix(git): hi\n\n- a bullet")->{ok},
    'Here is preamble fails');
ok(!V("Sure, this updates the parser\n\n- a bullet")->{ok}, 'Sure preamble fails');

my $good = <<'MSG';
fix(git): validate commit message drafts

- Reject diff lines and preambles before they reach the box.
- Keep dash-space bullets, including "- use the new helper".
- Fall back to a template when the model will not comply.
Refs: todo #2842
MSG
ok(V($good)->{ok}, 'conventional message with dash-space bullets passes')
    or diag(V($good)->{reason});
ok(V('Fix typo')->{ok}, 'short one-line subject passes')
    or diag(V('Fix typo')->{reason});
ok(V("fix(git): use the helper")->{ok}, 'subject that mentions use but does not start with it passes');
ok(!V("- call foo();")->{ok}, 'bullet whose text ends with ; fails');
ok(V("chore(git): note\n\n- use the new helper")->{ok}, 'prose bullet starting with use passes')
    or diag(V("chore(git): note\n\n- use the new helper")->{reason});

# template_message
my $docs = $CM->can('template_message')->(
    name_status => "M\tComserv/root/Documentation/changelog/entries/x.inc\n"
                 . "M\tDocumentation/guides/y.tt\n",
    changelog => [{
        path => 'x.inc',
        text => '<h3>2026-11-28 — Git commit drafts</h3><p class="doc-body">why</p>',
    }],
);
ok(V($docs)->{ok}, 'docs-only template passes') or diag(V($docs)->{reason});
like($docs, qr/^docs\(/, 'docs-only template uses docs type');
like($docs, qr/Git commit drafts/, 'template title comes from the changelog h3');
unlike($docs, qr/2026-11-28/, 'date prefix is stripped from the title');
ok(length($CM->can('extract_subject')->($docs)) <= 72, 'docs template subject <= 72');

my $ns25 = join("\n", map { "M\tlib/File$_.pm" } 1 .. 25);
my $many = $CM->can('template_message')->(name_status => $ns25);
ok(V($many)->{ok}, '25-file template passes') or diag(V($many)->{reason});
my @file_bullets = grep { /\([AMDR]\)\s*$/ } split /\n/, $many;
ok(@file_bullets <= 10, '25-file template has at most 10 file bullets')
    or diag("got " . scalar(@file_bullets));
like($many, qr/^- and 15 more files/m, '25-file template names the remainder');
ok(length($CM->can('extract_subject')->($many)) <= 72, 'many-file subject <= 72');

my $weird = $CM->can('template_message')->(
    name_status => "M\tsub foo;.pm\nA\tmy \$x = 1;\nD\t```bad```.pm\n",
);
ok(V($weird)->{ok}, 'weird file names still produce a valid template')
    or diag(V($weird)->{reason} . "\n$weird");
unlike($weird, qr/```/, 'backticks are stripped from template paths');

my $notodo = $CM->can('template_message')->(name_status => "M\tlib/Foo.pm\n");
ok(V($notodo)->{ok}, 'template with no todo passes');
unlike($notodo, qr/Refs:/, 'no Refs footer without a todo');
like($notodo, qr/update 1 file/, 'title falls back to the file count');

my $long_title = 'word ' x 40;
my $long_sub = $CM->can('template_message')->(
    name_status => "M\tlib/Foo.pm\n",
    changelog => [{ text => "<h3>2026-11-28 — $long_title</h3>" }],
);
my $subj = $CM->can('extract_subject')->($long_sub);
ok(length($subj) <= 72, 'template subject is cut at a word boundary to <= 72')
    or diag("len=" . length($subj) . " [$subj]");
ok(V($long_sub)->{ok}, 'truncated-subject template still passes')
    or diag(V($long_sub)->{reason});
ok($subj !~ /\S$/ || $subj =~ /\s\S+$/, 'truncated subject ends on a word boundary')
    or diag($subj);

my $with_todo = $CM->can('template_message')->(
    name_status => "A\tlib/New.pm\n",
    todo => { id => 2842, title => 'Git page AI commit message' },
);
like($with_todo, qr/Refs: todo #2842/, 'template footer uses the todo id');
like($with_todo, qr/^feat\(/, 'an added file with no other hint is feat');
ok(V($with_todo)->{ok}, 'template with todo passes') or diag(V($with_todo)->{reason});

# build_context budget and shape
my @files;
my $ns_huge = '';
for my $i (1 .. 200) {
    my $diff = "diff --git a/lib/F$i.pm b/lib/F$i.pm\nindex 123..456\n--- a/lib/F$i.pm\n+++ b/lib/F$i.pm\n";
    $diff .= "@@ -1,1 +1,1 @@\n";
    for my $n (1 .. 250) {
        $diff .= " CTXLINE-SHOULD-NOT-APPEAR $i $n\n";
        $diff .= "+CHG-$i-$n\n";
        $diff .= "-DEL-$i-$n\n";
    }
    push @files, { path => "lib/F$i.pm", diff => $diff };
    $ns_huge .= "M\tlib/F$i.pm\n";
}
my $ctx = $CM->can('build_context')->(
    name_status => $ns_huge,
    stat        => '200 files changed',
    files       => \@files,
    todo        => { id => 2842, title => 'Git page AI commit message' },
    changelog   => [{ path => 'x.inc', text => '<h3>Title</h3><p>changelog-sentinel-text</p>' }],
    scope       => 'working-tree changes',
    budget      => 12000,
);
ok(defined $ctx && length($ctx) <= 12000, 'build_context stays within 12000')
    or diag('len=' . length($ctx // ''));
like($ctx, qr/Linked todo #2842/, 'context contains the todo line');
like($ctx, qr/changelog-sentinel-text/, 'context contains changelog text');
like($ctx, qr/\[\.\.\. \d+ more changed lines omitted\]/, 'cut file bodies carry the omitted marker');
unlike($ctx, qr/CTXLINE-SHOULD-NOT-APPEAR/, 'diff context lines are not included');

my $in_file = 0;
my $changed = 0;
my $max_changed = 0;
for my $line (split /\n/, $ctx) {
    if ($line =~ /^### /) {
        $max_changed = $changed if $changed > $max_changed;
        $changed = 0;
        $in_file = 1;
        next;
    }
    next unless $in_file;
    $changed++ if $line =~ /^[+-]/;
}
$max_changed = $changed if $changed > $max_changed;
ok($max_changed <= 40, 'no file section has more than 40 changed lines')
    or diag("max=$max_changed");

# todo id + normalize
is($CM->can('todo_id_from_text')->('see todo #2842 please'), '2842', 'todo #N');
is($CM->can('todo_id_from_text')->('todo 99'), '99', 'todo N');
is($CM->can('todo_id_from_text')->('branch feature-#2842-x'), '2842', 'hash id of 3-6 digits');
is($CM->can('todo_id_from_text')->('no numbers here'), undef, 'no id');
is($CM->can('todo_id_from_text')->('#12'), undef, 'hash id needs 3-6 digits');

my $long = 'b' x 3000;
is(length(N($long)), 3000, 'normalize does not truncate a 3000-char message');
ok(!V(N($long))->{ok}, 'normalized 3000-char message still fails validate');

my $wrapped = "```\nfix(git): hi\n\n- a bullet\n```";
my $norm = N($wrapped);
unlike($norm, qr/```/, 'normalize strips one wrapping fence');
is(length(N($long)), 3000, 'fence strip does not truncate other messages');
ok(V($norm)->{ok}, 'unwrapped good message passes') or diag(V($norm)->{reason});

my $crlf = "fix(git): hi\r\n\r\n- a bullet\r\n";
unlike(N($crlf), qr/\r/, 'normalize converts CRLF');
ok(V(N($crlf))->{ok}, 'CRLF conventional message passes after normalize');

my $prompt = $CM->can('build_prompt')->(context => 'CTXBLOCK', todo_id => 2842);
like($prompt, qr/CTXBLOCK/, 'prompt includes the context');
like($prompt, qr/Refs: todo #2842/, 'prompt asks for the todo footer');
like($prompt, qr/ONLY the commit message/, 'prompt forbids a preamble');
my $strict = $CM->can('build_prompt')->(
    context => 'CTXBLOCK', strict => 1, reject_reason => 'diff line in message', todo_id => 2842,
);
like($strict, qr/diff line in message/, 'strict prompt names the reject reason');
like($strict, qr/fix\(git\):/, 'strict prompt includes an example');

# Wrapped human prose must not be mistaken for code (found replaying Nov 2026 history).
my $wrapped_prose = "feat(ai): one form-fill path through Chat with AI\n\nAdd and edit forms post to /ai2/chat and use the shared model selector.\nEncyclopedia and Health Kitchen records use the ency agent. Other forms\nuse the agent that matches the page.\n";
ok(V($wrapped_prose)->{ok}, 'wrapped prose line starting with "use" passes');
my $semi = "fix(x): tidy\n\nResult extra and comment were hard-coded blank; ARRAY/HASH attributes (size => [10, 2], enum extra) rendered as empty cells;\nundeclared nullable was a blank cell.\n";
ok(V($semi)->{ok}, 'prose line ending in a semicolon passes');
ok(!V("fix(x): tidy\n\nuse strict;\n")->{ok}, 'short "use strict;" line still fails');
ok(!V("fix(x): tidy\n\nmy \$x = join(', ', map { \$_ } \@files);\n")->{ok}, 'real code line still fails');

done_testing();

sub _git_message {
    my ($sha) = @_;
    my $pid = open my $fh, '-|', 'git', '-C', "$FindBin::Bin/..", 'log', '-1', '--format=%B', $sha;
    return undef unless $pid;
    local $/;
    my $out = <$fh> // '';
    close $fh;
    return undef if $?;
    return undef unless $out =~ /\S/;
    return $out;
}
