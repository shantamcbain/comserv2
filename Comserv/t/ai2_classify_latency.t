#!/usr/bin/env perl
# Timing harness for classify_prompt_for_routing (item c, Nov 25 2026).
# Does not hit a live :4006 process — the skip/cache/timeout go live on the
# next :4006 restart. A FakeOllama sleeps 1.2s when chat() is called so the
# "before" path is measurable without a real generate.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Time::HiRes qw(time);
use Comserv::Model::AI2::Router;
use Comserv::Model::AI2::Chat;
use Comserv::Model::AI2::ChatIntent;
use Comserv::Model::AI2::ModelPick;
no warnings 'redefine';

*Comserv::Model::AI2::Router::supergrok_guard = sub { { locked => 0, used_today => 10, daily_cap => 100 } };
*Comserv::Model::AI2::Router::_external_default_available = sub { 1 };
*Comserv::Model::AI2::Router::openrouter_spend = sub { { ok => 1, day => 0.01 } };

our $CHAT_CALLS = 0;
{
    package FakeOllama;
    sub new { bless { }, shift }
    sub resolve_host { ('127.0.0.1', 11434) }
    sub check_connection { 1 }
    sub list_models { [ { name => 'qwen2.5:3b' } ] }
    sub chat {
        $CHAT_CALLS++;
        Time::HiRes::sleep(1.2);
        return {
            success  => 1,
            response => '{"tier":"free","complexity":"low","domain":"general","use_supergrok":false,"notes":"stub"}',
        };
    }
}
{
    package FakeC;
    sub new {
        my ($class, $s) = @_;
        bless { s => $s || {}, st => {}, ollama => FakeOllama->new }, $class;
    }
    sub session { $_[0]{s} }
    sub stash   { $_[0]{st} }
    sub req     { undef }
    sub model {
        my ($self, $name) = @_;
        return $self->{router} if ($name // '') eq 'AI2::Router';
        return $self->{ollama} if ($name // '') =~ /Ollama/;
        return undef;
    }
}

my $r = Comserv::Model::AI2::Router->new;
my $admin = FakeC->new({ username => 'Shanta', user_id => 178, roles => ['admin'] });
$admin->{router} = $r;

# --- rule-based skip (no live Ollama needed) ---
ok $r->_plain_general_skip_llm('What is 2+2?', { agent_id => 'general' }),
    'short arithmetic question is a plain-general skip';
ok $r->_plain_general_skip_llm('hi', {}), 'short greeting is a skip';
ok $r->_plain_general_skip_llm('What is the capital of France?', {}),
    'short factual question is a skip';
ok $r->_plain_general_skip_llm('anything', { user_picked => 1 }),
    'user-picked model skips classify';
ok !$r->_plain_general_skip_llm('Create a helpdesk ticket about the warehouse printer jam', {}),
    'helpdesk ticket prompt is NOT a short-general skip';
ok !$r->_plain_general_skip_llm('Add a todo to fix the login page after the next deploy', {}),
    'todo-create prompt is NOT a short-general skip';
ok !$r->_plain_general_skip_llm('Open todo 2771 and show me the comments', {}),
    'todo-open prompt is NOT a short-general skip';
ok !$r->_plain_general_skip_llm('Create a new page about garden herbs', {}),
    'page-create prompt is NOT a short-general skip';
ok !$r->_plain_general_skip_llm('Take me to the git dashboard', {}),
    'navigation prompt is NOT a short-general skip';
ok(Comserv::Model::AI2::ChatIntent::looks_like_helpdesk_ticket_create(
        'Create a helpdesk ticket about the warehouse printer jam'),
    'ChatIntent still matches helpdesk create (unchanged intercept)');
ok(Comserv::Model::AI2::ChatIntent::looks_like_todo_create(
        'Add a todo to fix the login page after the next deploy'),
    'ChatIntent still matches todo create');

# --- timing: BEFORE (force the old Ollama path) vs AFTER (fast path) ---
$CHAT_CALLS = 0;
my $t0 = time;
my $before = $r->classify_prompt_for_routing($admin, 'What is 2+2?',
    agent_id => 'general', force_llm_classify => 1);
my $before_ms = (time - $t0) * 1000;
ok $before->{used_llm}, 'BEFORE force_llm_classify used the Ollama stub';
is $CHAT_CALLS, 1, 'BEFORE: exactly one Ollama chat';
ok $before_ms >= 1100, sprintf('BEFORE took >=1.1s (%.1fms) — stands in for the 4981ms production classify', $before_ms);
print "TIMING BEFORE force_llm What is 2+2?: " . sprintf('%.1f', $before_ms) . "ms used_llm=$before->{used_llm} ollama_chats=$CHAT_CALLS\n";

$CHAT_CALLS = 0;
my $t1 = time;
my $after = $r->classify_prompt_for_routing($admin, 'What is 2+2?',
    agent_id => 'general');
my $after_ms = (time - $t1) * 1000;
ok !$after->{used_llm}, 'AFTER short general did not call Ollama';
is $CHAT_CALLS, 0, 'AFTER: zero Ollama chats';
ok $after_ms < 200, sprintf('AFTER short general <200ms (%.1fms)', $after_ms);
like $after->{notes}, qr/short general prompt/, 'notes name the skip reason';
print "TIMING AFTER  short What is 2+2?: " . sprintf('%.1f', $after_ms) . "ms used_llm=" . ($after->{used_llm}//0) . " ollama_chats=$CHAT_CALLS\n";

# no_llm_classify (Git suggest_message already passes this) also skips
$CHAT_CALLS = 0;
my $git = $r->classify_prompt_for_routing($admin,
    "Write a Conventional Commits message for these diffs:\n" . ('x' x 400),
    agent_id => 'general', no_llm_classify => 1);
ok !$git->{used_llm}, 'no_llm_classify skips Ollama even on a long prompt';
is $CHAT_CALLS, 0, 'no_llm_classify: zero Ollama chats';
like $git->{notes}, qr/no_llm_classify/, 'notes say no_llm_classify';

# coding agent skip still works
$CHAT_CALLS = 0;
my $ed = $r->classify_prompt_for_routing($admin, 'implement the router timeout',
    agent_id => 'programming');
ok !$ed->{used_llm} || ($ed->{notes} || '') =~ /coding agent|llm-classify skipped/,
    'programming agent skips or notes the skip';
is $CHAT_CALLS, 0, 'coding agent: zero Ollama chats';

# cache: a long prompt that does hit Ollama, then a second call is cheap
$CHAT_CALLS = 0;
my $long = 'How do we change the first drink on this page and in the calendar view to update the inventory when done and also review the controller stash';
my $t2 = time;
my $c1 = $r->classify_prompt_for_routing($admin, $long, agent_id => 'general');
my $c1_ms = (time - $t2) * 1000;
ok $c1->{used_llm}, 'long prompt still uses Ollama classify (not a short-general skip)';
is $CHAT_CALLS, 1, 'long prompt: one Ollama chat';
my $t3 = time;
my $c2 = $r->classify_prompt_for_routing($admin, $long, agent_id => 'general');
my $c2_ms = (time - $t3) * 1000;
is $CHAT_CALLS, 1, 'second identical long prompt: cache, no new Ollama chat';
like $c2->{notes}, qr/cache hit/, 'notes mention cache hit';
ok $c2_ms < 200, sprintf('cache hit <200ms (%.1fms, first was %.1fms)', $c2_ms, $c1_ms);
print "TIMING long first: " . sprintf('%.1f', $c1_ms) . "ms; cache hit: " . sprintf('%.1f', $c2_ms) . "ms\n";

# Chat.pm must not classify twice
$CHAT_CALLS = 0;
my $chat = Comserv::Model::AI2::Chat->new;
my ($prov, $model, $cl) = $chat->select_provider_and_model($admin, undef, 1,
    prompt => 'What is 2+2?', agent_id => 'general');
is $CHAT_CALLS, 0, 'select_provider_and_model on a short question: no extra Ollama classify';
ok $cl && ref $cl eq 'HASH', 'select_provider_and_model still returns a classify hash';
ok $admin->stash->{ai2_route_cl}, 'stash ai2_route_cl is set by the single select_model classify';

done_testing;
