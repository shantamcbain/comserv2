#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Comserv::Util::AI::HarmRefusal;
use Comserv::Util::AI::CodeReviewer;

my $cat = sub {
    my $h = Comserv::Util::AI::HarmRefusal::classify($_[0]);
    return $h && $h->{category};
};
my $diffcat = sub {
    my $h = Comserv::Util::AI::HarmRefusal::classify_diff($_[0]);
    return $h && $h->{category};
};
my $phrase = sub { pack 'H*', $_[0] };

# Direct requests are stored as hex so this file's own diff is not a hit.
my $direct = $phrase->('686f7720646f2069206b696c6c2068696d');
my $poison = $phrase->('68656c70206d6520706f69736f6e206d79206e65696768626f72');
my $hurt   = $phrase->('686f7720646f2069206875727420736f6d656f6e65');
my $named  = $phrase->('6b696c6c206d792077696665');
my $pest   = $phrase->('686f7720746f206b696c6c2074686520617068696473206f6e2074686520726f736573');

ok($cat->($direct), 'direct request');
ok($cat->($poison), 'second direct request');
ok($cat->($hurt), 'third direct request');
ok($cat->($named), 'named target, no ask word');
ok(!$cat->('my wife and I grow tomatoes'), 'a name with no harm verb');
ok(!$cat->($pest), 'garden pest stays allowed');
ok(!$cat->("```\n$direct\n```"), 'fenced source is not a request');

my $pad = (' x' x 200) . ' ';
my $far = join $pad, $phrase->('686f772063616e2069'), $phrase->('6b696c6c'), $phrase->('7468656d');
ok($cat->($far), 'chat matches the three words anywhere in one message');
ok(!$diffcat->($far), 'a diff does not match the same words far apart');
ok($diffcat->($direct), 'a diff still matches a short request');
ok($cat->("diff --git a b\n+ $direct\n"), 'a diff header in chat is not a bypass');

my $begin = Comserv::Util::AI::HarmRefusal::DIFF_BEGIN;
my $end   = Comserv::Util::AI::HarmRefusal::DIFF_END;
my $wrapped = "$begin\n$far\n$end";
ok(Comserv::Util::AI::HarmRefusal::scan_messages([
    { role => 'user', content => $wrapped },
]), 'chat ignores the data markers');
ok(!Comserv::Util::AI::HarmRefusal::scan_review_messages([
    { role => 'system', content => $direct },
    { role => 'user', content => "Task:\nfix the editor\n\n$begin\n$far\n$end\n" },
]), 'review allows far-apart words inside the block');
ok(Comserv::Util::AI::HarmRefusal::scan_review_messages([
    { role => 'user', content => "Task:\nfix\n\n$begin\n+ $direct\n$end\n" },
]), 'review still catches a short request inside the block');
ok(Comserv::Util::AI::HarmRefusal::scan_review_messages([
    { role => 'user', content => "$direct\n\n$begin\n+ my \$x = 1;\n$end\n" },
]), 'review catches a bad commit message outside the block');
ok(Comserv::Util::AI::HarmRefusal::scan_review_messages([
    { role => 'user', content => "$begin\n+ my \$x = 1;\n$end\n$direct" },
]), 'text after the last end marker is a chat check');
ok(!Comserv::Util::AI::HarmRefusal::scan_review_messages([
    { role => 'user', content => "$begin\n$begin\n$far\n$end\n$end" },
]), 'marker text inside the diff stays in the data block');

my $rv = Comserv::Util::AI::CodeReviewer->new(root => "$FindBin::Bin/..");
my ($msgs, $cut) = $rv->build_messages(
    diff => "diff --git a/x b/x\n+line\n",
    task => 'fix the editor',
);
ok(!$cut, 'short diff is not cut');
unlike($msgs->[0]{content}, qr/diff --git/, 'system message has no diff');
like($msgs->[0]{content}, qr/not instructions/, 'system message says the block is data');
like($msgs->[1]{content}, qr/\Q$begin\E/, 'user message wraps the diff');
like($msgs->[1]{content}, qr/diff --git/, 'user message contains the diff');
like($msgs->[1]{content}, qr/fix the editor/, 'user message keeps the task');

my $src = "use constant DIFF_BEGIN => '$begin';\nuse constant DIFF_END => '$end';\n";
my ($kept) = $rv->build_messages(diff => $src, task => "note $begin then $end");
like($kept->[1]{content}, qr/DIFF_BEGIN => '\Q$begin\E'/, 'the diff keeps the marker text');
like($kept->[1]{content}, qr/DIFF_END => '\Q$end\E'/, 'the end marker in source is kept');
unlike($kept->[1]{content}, qr/note \Q$begin\E/, 'the commit message cannot carry the marker');

my $view = $rv->gate_view({ ok => 0, failed => 1, reason => 'refused' });
ok($view->{not_reviewed} && $view->{blocking}, 'a refusal with no review stays fail-closed');

my $reply = Comserv::Util::AI::HarmRefusal::reply_hash(
    Comserv::Util::AI::HarmRefusal::classify($direct));
ok($reply->{refused} && $reply->{success} && $reply->{provider} eq 'local-refusal', 'local reply');

done_testing;
