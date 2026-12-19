use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

BEGIN { use_ok('Comserv::Model::AI2::CodeRead'); }

my $m = Comserv::Model::AI2::CodeRead->new;
ok($m, 'CodeRead instantiates');

is($m->sanitize_rel_path('lib/Comserv/Controller/AI2.pm'),
   'lib/Comserv/Controller/AI2.pm', 'plain rel path');
is($m->sanitize_rel_path('Comserv/lib/Comserv/Controller/AI2.pm'),
   'lib/Comserv/Controller/AI2.pm', 'strips Comserv/ prefix');
is($m->sanitize_rel_path('../etc/passwd'), '', 'rejects ..');
is($m->sanitize_rel_path('/etc/passwd'), '', 'rejects absolute');
is($m->sanitize_rel_path("lib/foo\0.pm"), '', 'rejects null');

ok($m->path_allowed('lib/Comserv/Model/AI2/Chat.pm'), 'lib/ allowed');
ok($m->path_allowed('root/static/js/ai2editor/chat.js'), 'root/ allowed');
ok(!$m->path_allowed('etc/passwd'), 'etc/ refused');
ok(!$m->path_allowed('config/secrets.json'), 'config/ refused');

ok($m->is_secret('.env'), '.env is secret');
ok($m->is_secret('root/.env.production'), 'nested .env is secret');
ok($m->is_secret('lib/foo.pem'), 'pem is secret');
ok(!$m->is_secret('lib/Comserv/Controller/AI2.pm'), 'source is not secret');

my $tags = $m->extract_read_requests(
    "Need [READ_FILE: lib/Comserv/Controller/AI2.pm] and [READ_FILE: root/ai2/editor/editing_widget_popup.tt:10-20]"
);
is(scalar @$tags, 2, 'two READ_FILE tags');
is($tags->[0]{path}, 'lib/Comserv/Controller/AI2.pm', 'first path');
is($tags->[1]{start}, 10, 'slice start');
is($tags->[1]{end}, 20, 'slice end');

my $mentions = $m->extract_path_mentions(
    'Please look at lib/Comserv/Model/AI2/Chat.pm and also /etc/passwd and config/foo.json'
);
is(scalar @$mentions, 1, 'only allowlisted mention');
is($mentions->[0]{path}, 'lib/Comserv/Model/AI2/Chat.pm', 'mentioned Chat.pm');

my $block = $m->format_file_block('lib/Foo.pm', "package Foo;\n1;\n", source => 'open-editor');
like($block, qr/\[FILE: lib\/Foo\.pm\] \(open-editor\)/, 'open-editor marker');
like($block, qr/package Foo/, 'content included');

my ($sliced) = $m->_slice_lines("a\nb\nc\nd\n", 2, 3);
is($sliced, "b\nc\n", 'line slice 2-3');

ok($m->editor_contract =~ /READ_FILE/, 'contract mentions READ_FILE');

ok($m->detect_capability_prompt('What files on disk are you able read'),
    'capability: what files on disk are you able read');
ok($m->detect_capability_prompt('which files can you read'), 'capability: which files');
ok($m->detect_capability_prompt('Can you read the files?'), 'capability: punctuated');
ok($m->detect_capability_prompt('read the application code'), 'capability: read the application code');
ok($m->detect_capability_prompt('do you have filesystem access'), 'capability: filesystem access');
ok(!$m->detect_capability_prompt('please fix the login bug'), 'not capability: fix request');
ok(!$m->detect_capability_prompt('how do I add a todo'), 'not capability: how-to');

ok($m->detect_inspect_prompt('Please look at the code and tell me what you can see'),
    'inspect: look at the code / what you can see');
ok($m->detect_inspect_prompt('I want the code to be read and evaluated'),
    'inspect: read and evaluated');
my @defs = $m->default_app_paths;
is(scalar @defs, 4, 'default app paths for evaluate');
ok(!$m->detect_inspect_prompt('please fix the login bug'), 'not inspect: fix request');

is($m->first_lines("a\nb\nc\nd\n", 2), "a\nb\n... (truncated)", 'first_lines truncates');

# eval #30: invented file-request forms are honoured; fake tools get a nudge.
{
    my $r = $m->extract_read_requests("[LOAD_FILE: lib/Comserv/Model/AI2/Chat.pm]\n[**read_file root/ai/usage.tt**]\nLet's load it.[FILE: root/ai/eval/detail.tt]");
    is_deeply([ map { $_->{path} } @$r ],
        ['lib/Comserv/Model/AI2/Chat.pm', 'root/ai/usage.tt', 'root/ai/eval/detail.tt'],
        'alternate read forms parsed');
    my $r2 = $m->extract_read_requests("[FILE: root/x.tt]\n```\ncode\n```\n[FILE: root/y.tt] (load failed: nope)");
    is(scalar @$r2, 0, 'real FILE blocks and failed loads are not re-requested');
    my $t = $m->extract_unsupported_tools('[**search** query:"quota" source:workspace] [**list_directory /workspace/aisystem**] [run, cwd=/x, request=git status]');
    is(scalar @$t, 3, 'fake tool calls detected');
    my $fu = $m->follow_up_context(undef, '[**list_directory /workspace**]', {});
    like($fu->{user_message}, qr/do not exist here/, 'nudge sent for fake tools');
    my $sk = { __tool_nudge => 1 };
    ok(!$m->follow_up_context(undef, '[**list_directory /workspace**]', $sk), 'nudge only once');
}

# 2026-12-14 (todo #3037): the reader starved itself. Keying reads by path
# alone dropped every 2nd..nth slice of the SAME file, in extract_read_requests
# and again in load_paths, so a 2742-line controller could never be reviewed.
{
    my $k_whole = $m->_spec_key({ path => 'lib/Comserv/Util/AI/HermesOverrunGuard.pm' });
    my $k_a = $m->_spec_key({ path => 'lib/Comserv/Util/AI/HermesOverrunGuard.pm', start => 1905, end => 2034 });
    my $k_b = $m->_spec_key({ path => 'lib/Comserv/Util/AI/HermesOverrunGuard.pm', start => 1508, end => 1538 });
    isnt($k_a, $k_b, 'two ranges of one file have different keys');
    isnt($k_a, $k_whole, 'a slice is not the whole file');
    is($k_a, lc('lib/comserv/util/ai/hermesoverrunguard.pm:1905-2034'), 'key is lowercased path + range');

    my $many = $m->extract_read_requests(join "\n",
        '[READ_FILE: lib/Comserv/Util/AI/HermesOverrunGuard.pm:1905-2034]',
        '[READ_FILE: lib/Comserv/Util/AI/HermesOverrunGuard.pm:1508-1538]',
        '[READ_FILE: lib/Comserv/Util/AI/HermesOverrunGuard.pm:483-505]',
    );
    is(scalar @$many, 3, 'three ranges of one file survive extraction');
    is($many->[1]{start}, 1508, 'second range kept');

    # load_paths must load all three, then skip them on the next turn.
    { package T_FakeReader; our @ISA = ('Comserv::Model::AI2::CodeRead');
      our @CALLS;
      sub read_snippet {
          my ($self, $c, $spec, %o) = @_;
          push @CALLS, $spec->{path} . ':' . ($spec->{start} // '');
          return { path => $spec->{path}, content => "x\n", sliced => ($spec->{start} ? 1 : 0) };
      }
      sub reader_caps { $main::CAPS_FIXTURE }
    }
    local $main::CAPS_FIXTURE = { %{ $m->default_caps } };
    my $fake = T_FakeReader->new;
    my @specs = (
        { path => 'lib/Comserv/Util/AI/HermesOverrunGuard.pm', start => 1905, end => 2034 },
        { path => 'lib/Comserv/Util/AI/HermesOverrunGuard.pm', start => 1508, end => 1538 },
        { path => 'lib/Comserv/Util/AI/HermesOverrunGuard.pm', start => 483,  end => 505 },
    );
    my $first = $fake->load_paths(undef, \@specs);
    is(scalar @{ $first->{files_read} }, 3, 'all three slices of one file load in one turn');
    my $second = $fake->load_paths(undef, \@specs, skip => $first->{skip});
    is(scalar @{ $second->{files_read} }, 0, 'already-loaded slices are skipped next turn');
    @T_FakeReader::CALLS = ();

    # A different range of a file already loaded still loads.
    my $third = $fake->load_paths(undef,
        [ { path => 'lib/Comserv/Util/AI/HermesOverrunGuard.pm', start => 2169, end => 2195 } ],
        skip => $first->{skip});
    is(scalar @{ $third->{files_read} }, 1, 'new range of an already-read file still loads');

    # Budget: too many big reads in one turn stop with a marker, not a runaway prompt.
    my $bud = $fake->load_paths(undef,
        [ map { { path => "lib/Comserv/F$_.pm", start => 1, end => 2 } } 1 .. 8 ],
        caps => { %{ $m->default_caps }, max_files => 8 }, budget => 100);
    like($bud->{blocks}, qr/source budget is used up/, 'budget stop is announced to the model');
    cmp_ok(scalar @{ $bud->{files_read} }, '<', 8, 'budget stops before every read lands');
}

# 2026-12-14: caps come from data/ai_editor_reader.json, per model, with the old
# hardcoded numbers as defaults.
{
    my $d = $m->default_caps;
    is($d->{max_chars}, 48000, 'default max_chars is the old cap');
    ok($m->max_followups > 0, 'max_followups still answers with no $c');
    is($m->total_prompt_chars, 90000, 'default total prompt cap');

    my $cfg = "$FindBin::Bin/../data/ai_editor_reader.json";
    ok(-f $cfg, 'reader config file exists');
    my ($base) = $m->parse_reader_config($cfg);
    is($base->{max_chars}, 48000, 'config defaults keep 48k');

    local $ENV{COMSERV_AI2_READER_CONFIG} = $cfg;
    is($m->reader_caps(undef, 'some/model-x')->{max_chars}, 48000, 'unlisted model keeps 48k');
    is($m->reader_caps(undef, 'particle-ai/particle-1')->{max_chars}, 120000,
        'particle-1 gets the bigger file cap');
    is($m->reader_caps(undef, 'openrouter/particle-ai/particle-1')->{max_follow}, 3,
        'full provider-prefixed id matches the bare key');
    is($m->total_prompt_chars(undef, 'particle-ai/particle-1'), 200000,
        'per-model total prompt cap');

    # Bad values are floored, not obeyed.
    my $bad = "/tmp/ai_editor_reader_bad_$$.json";
    open my $bh, '>', $bad or die $!;
    print $bh '{"by_model":{"tiny":{"max_chars":10,"max_files":0,"total_prompt_chars":1}}}';
    close $bh;
    local $ENV{COMSERV_AI2_READER_CONFIG} = $bad;
    my $c2 = $m->reader_caps(undef, 'x/tiny');
    is($c2->{max_chars}, 4000, 'silly low max_chars floored to 4000');
    is($c2->{max_files}, 1, 'max_files floored to 1');
    is($c2->{total_prompt_chars}, 20000, 'total prompt floored to 20k');
    unlink $bad;
}

# 2026-12-14: a file over the cap arrives as a navigable OUTLINE, not a blind head.
{
    my $big = "package Foo;\nuse strict;\n" . ("my \$pad = 1;   # filler line\n" x 120)
        . "sub alpha {\n  return 1;\n}\n"
        . ("# padding\n" x 120)
        . "sub omega {\n  return 2;\n}\n1;\n";
    ok(length($big) > 4000, 'fixture is bigger than the caps used here');
    my $caps = { %{ $m->default_caps }, max_chars => 4000, outline_head_lines => 10 };

    my $block = $m->format_file_block('lib/Foo.pm', $big, caps => $caps);
    like($block, qr/\(OUTLINE\)/, 'outline marker present');
    like($block, qr/sub alpha/, 'outline lists declarations');
    like($block, qr/sub omega/, 'outline lists later declarations');
    like($block, qr/READ_FILE: lib\/Foo\.pm:START-END/, 'outline says how to request a slice');
    like($block, qr/^\s*\d+:/m, 'outline carries line numbers');
    cmp_ok(length($block), '<=', 4000, 'outline fits inside the cap');
    unlike($block, qr/filler line\n(?:.*filler line\n){20}/s, 'outline is not a blind 4k head');

    # A slice that is itself too big is truncated with a marker, never outlined.
    my $slice = $m->format_file_block('lib/Foo.pm:1-999 (of 999 lines)', $big,
        caps => $caps, sliced => 1);
    unlike($slice, qr/\(OUTLINE\)/, 'requested slice is not turned into an outline');
    like($slice, qr/slice cut at 4000 chars/, 'slice truncation is announced');

    # Small files are unchanged.
    my $small = $m->format_file_block('lib/Small.pm', "package Small;\n1;\n", caps => $caps);
    like($small, qr/package Small/, 'small file still sent whole');
    unlike($small, qr/OUTLINE/, 'small file not outlined');
}

like($m->editor_contract, qr/OUTLINE/, 'contract tells the model big files arrive as an outline');
like($m->editor_contract, qr/several ranges/, 'contract invites several ranges per reply');

done_testing();
