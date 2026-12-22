#!/usr/bin/env perl
# Todo #2744: every /ai2/chat early return (GitFix, CodeRead, HelpDesk, Todo,
# Page, Invoice, Scheduler, Photo, FocusTune, plus Chat::process early returns)
# must persist both the user prompt and the returned reply via persist_exchange
# and return conversation_id / title / created_at to the client.
use strict;
use warnings;
use Test::More;
use JSON qw(decode_json encode_json);
use FindBin;
use lib "$FindBin::Bin/../lib";

use Comserv::Model::AI2::Chat;
use Comserv::Controller::AI2;

{
    package MockLog;
    sub new { bless {}, shift }
    sub log_with_details { 1 }
}

{
    package MockConvRow;
    sub new { my ($c, %a) = @_; bless \%a, $c }
    sub id       { $_[0]->{id} }
    sub user_id  { $_[0]->{user_id} }
    sub metadata { $_[0]->{metadata} }
}

{
    package MockRS;
    sub new { my ($c, $store, $name) = @_; bless { store => $store, name => $name }, $c }
    sub create {
        my ($self, $row) = @_;
        my $list = ($self->{store}{ $self->{name} } ||= []);
        my %copy = %$row;
        $copy{id} = scalar(@$list) + 1;
        push @$list, \%copy;
        return MockConvRow->new(%copy) if $self->{name} eq 'AiConversation';
        return \%copy;
    }
    sub find {
        my ($self, $id) = @_;
        my $list = $self->{store}{ $self->{name} } || [];
        for my $r (@$list) {
            return MockConvRow->new(%$r) if $r->{id} == $id;
        }
        return undef;
    }
}

{
    package MockSchema;
    sub new { my ($c, $store) = @_; bless { store => $store }, $c }
    sub resultset { my ($self, $name) = @_; MockRS->new($self->{store}, $name) }
}

{
    package MockDBEncy;
    sub new { my ($c, $store) = @_; bless { schema => MockSchema->new($store) }, $c }
    sub schema { $_[0]->{schema} }
}

{
    package MockReq;
    sub new { my ($c, $body) = @_; bless { body => $body }, $c }
    sub content_type { 'application/json' }
    sub content      { $_[0]->{body} }
    sub body         { $_[0]->{body} }
    sub address      { '127.0.0.1' }
}

{
    package MockRes;
    sub new { bless { body => '', ct => '' }, shift }
    sub content_type { my ($s, $v) = @_; $s->{ct} = $v if defined $v; $s->{ct} }
    sub body         { my ($s, $v) = @_; $s->{body} = $v if defined $v; $s->{body} }
    sub status       { my ($s, $v) = @_; $s->{status} = $v if defined $v; $s->{status} }
}

{
    package MockCtx;
    sub new {
        my ($c, %a) = @_;
        bless {
            session => $a{session} || { username => 'Shanta', user_id => 42, roles => ['admin', 'developer'], SiteName => 'CSC' },
            stash   => {},
            req     => MockReq->new($a{body} // '{}'),
            res     => MockRes->new,
            models  => $a{models} || {},
            config  => $a{config} || {},
        }, $c;
    }
    sub session  { $_[0]->{session} }
    sub stash    { $_[0]->{stash} }
    sub req      { $_[0]->{req} }
    sub request  { $_[0]->{req} }
    sub res      { $_[0]->{res} }
    sub response { $_[0]->{res} }
    sub config   { $_[0]->{config} }
    sub model {
        my ($self, $name) = @_;
        return $self->{models}{$name};
    }
}

{
    package StubGitFix;
    sub new { bless {}, shift }
    sub try_chat_fix {
        my ($self, $c, %a) = @_;
        return {
            handled          => 1,
            success          => 1,
            response         => 'GitFix diagnosis: path was outside allowlist.',
            model            => 'router-gitfix',
            provider         => 'ai2-gitfix',
            git_fix_proposal => 1,
        };
    }
}

{
    package StubCodeRead;
    sub new { bless {}, shift }
    sub try_chat_read {
        my ($self, $c, %a) = @_;
        return {
            handled    => 1,
            success    => 1,
            response   => 'CodeRead loaded lib/Comserv/Controller/AI2.pm.',
            model      => '(code-read)',
            provider   => 'ai2-coderead',
            files_read => ['lib/Comserv/Controller/AI2.pm'],
        };
    }
}

{
    package StubHelpDesk;
    sub new { bless {}, shift }
    sub try_chat_create {
        my ($self, $c, %a) = @_;
        return {
            handled       => 1,
            success       => 1,
            response      => 'Created HelpDesk ticket #999.',
            model         => '(helpdesk-ticket-create)',
            provider      => 'ai2-helpdesk',
            ticket_action => { id => 999 },
        };
    }
}

{
    package StubTodoCreate;
    sub new { bless {}, shift }
    sub try_chat_create {
        my ($self, $c, %a) = @_;
        return {
            handled     => 1,
            success     => 1,
            response    => 'Created todo #3100.',
            model       => '(todo-create)',
            provider    => 'ai2-todo',
            todo_action => { record_id => 3100 },
        };
    }
}

{
    package StubNoop;
    sub new { bless {}, shift }
    sub try_chat_create   { return { handled => 0 } }
    sub try_chat_read     { return { handled => 0 } }
    sub try_chat_fix      { return { handled => 0 } }
    sub try_chat_schedule { return { handled => 0 } }
}

my $ctrl = bless { logging => MockLog->new }, 'Comserv::Controller::AI2';

# 1. Direct unit test of Controller::AI2::_persist_early_chat
{
    my %store;
    my $chat = Comserv::Model::AI2::Chat->new(logging => MockLog->new);
    my $c = MockCtx->new(models => {
        DBEncy      => MockDBEncy->new(\%store),
        'AI2::Chat' => $chat,
    });

    my $payload = $ctrl->_persist_early_chat($c, {
        success  => 1,
        response => 'Early reply text.',
        model    => '(router-gitfix)',
        provider => 'ai2-gitfix',
        thinking => ['gitfix step'],
    },
        prompt    => 'Rejected unsafe or unknown path(s): foo.txt',
        agent_id  => 'programming',
        phase     => 'analyze',
        page_path => 'root/admin/git/index.tt',
    );

    ok($payload->{conversation_id}, '_persist_early_chat sets conversation_id on payload');
    ok($payload->{created_at}, '_persist_early_chat sets created_at on payload');
    is(scalar(@{ $store{AiConversation} || [] }), 1, 'created 1 conversation');
    is(scalar(@{ $store{AiMessage} || [] }), 2, 'created 2 ai_messages (user + assistant)');
    is($store{AiMessage}[0]{role}, 'user', 'row 0 is user');
    is($store{AiMessage}[0]{content}, 'Rejected unsafe or unknown path(s): foo.txt', 'user prompt saved');
    is($store{AiMessage}[1]{role}, 'assistant', 'row 1 is assistant');
    is($store{AiMessage}[1]{content}, 'Early reply text.', 'assistant reply saved');

    # FocusTune picks fallback (no response key)
    my $ft = $ctrl->_persist_early_chat($c, {
        success         => 1,
        picks           => [ { type => 'todo', record_id => 2744, why => 'high impact' } ],
        note            => 'Advisory only',
        agent_id        => 'focustune',
        provider        => 'ai2-focustune',
        conversation_id => $payload->{conversation_id},
    },
        prompt   => 'what are my top 5 todos?',
        agent_id => 'focustune',
    );
    is($ft->{conversation_id}, $payload->{conversation_id}, 'FocusTune appends to same conversation');
    is(scalar(@{ $store{AiMessage} }), 4, 'now 4 ai_messages');
    like($store{AiMessage}[3]{content}, qr/2744/, 'FocusTune picks serialized as assistant content');

    # Error-only fallback (no response key)
    my $err = $ctrl->_persist_early_chat($c, {
        success         => 0,
        error           => 'Select a model',
        agent_id        => 'focustune',
        provider        => 'ai2-focustune',
        conversation_id => $payload->{conversation_id},
    },
        prompt   => 'top 5 todos please',
        agent_id => 'focustune',
    );
    is(scalar(@{ $store{AiMessage} }), 6, 'error early return also saved both rows');
    is($store{AiMessage}[5]{content}, '[Error] Select a model', 'error text saved as assistant reply');
}

# 2. End-to-end Controller::AI2::chat() early returns: GitFix, CodeRead, HelpDesk, TodoCreate
my @e2e_cases = (
    {
        name   => 'GitFix early return',
        body   => { prompt => 'Rejected unsafe or unknown path(s): bad.txt', agent_id => 'programming', phase => 'analyze' },
        models => {
            'AI2::GitFix' => StubGitFix->new,
            'AI2::CodeRead' => StubNoop->new,
        },
        expect_reply => 'GitFix diagnosis: path was outside allowlist.',
    },
    {
        name   => 'CodeRead early return',
        body   => { prompt => 'can you read the files in lib/Comserv/Controller/AI2.pm', agent_id => 'programming', phase => 'analyze' },
        models => {
            'AI2::CodeRead' => StubCodeRead->new,
            'AI2::GitFix'   => StubNoop->new,
        },
        expect_reply => 'CodeRead loaded lib/Comserv/Controller/AI2.pm.',
    },
    {
        name   => 'HelpDeskTicketCreate early return',
        body   => { prompt => 'create a helpdesk ticket for login error', agent_id => 'general' },
        models => {
            'AI2::HelpDeskTicketCreate' => StubHelpDesk->new,
        },
        expect_reply => 'Created HelpDesk ticket #999.',
    },
    {
        name   => 'TodoCreate early return',
        body   => { prompt => 'create a todo to test early return persist', agent_id => 'general' },
        models => {
            'AI2::HelpDeskTicketCreate' => StubNoop->new,
            'AI2::TodoCreate'           => StubTodoCreate->new,
        },
        expect_reply => 'Created todo #3100.',
    },
);

for my $case (@e2e_cases) {
    my %store;
    my $chat = Comserv::Model::AI2::Chat->new(logging => MockLog->new);
    my $c = MockCtx->new(
        body   => encode_json($case->{body}),
        models => {
            DBEncy      => MockDBEncy->new(\%store),
            'AI2::Chat' => $chat,
            %{ $case->{models} },
        },
    );
    $ctrl->chat($c);
    my $json = eval { decode_json($c->res->body) };
    ok($json && $json->{success}, "$case->{name}: HTTP JSON returned success");
    ok($json->{conversation_id}, "$case->{name}: response includes saved conversation_id");
    is(scalar(@{ $store{AiMessage} || [] }), 2, "$case->{name}: persisted both user and assistant ai_messages");
    is($store{AiMessage}[0]{role}, 'user', "$case->{name}: user row saved");
    is($store{AiMessage}[0]{content}, $case->{body}{prompt}, "$case->{name}: user prompt matches");
    is($store{AiMessage}[1]{role}, 'assistant', "$case->{name}: assistant row saved");
    is($store{AiMessage}[1]{content}, $case->{expect_reply}, "$case->{name}: assistant reply matches");
}

# 3. Direct unit test of Model::AI2::Chat::_persist_early_return
{
    my %store;
    my $chat = Comserv::Model::AI2::Chat->new(logging => MockLog->new);
    my $c = MockCtx->new(models => { DBEncy => MockDBEncy->new(\%store) });
    my $res = $chat->_persist_early_return($c, {
        prompt   => 'confirm draft page',
        agent_id => 'page_newsletter_helper',
    }, {
        success  => 1,
        response => 'Draft page created.',
        model    => '(editor-tools)',
        provider => 'ai2-editor-tools',
        thinking => ['Handled by editor tools (no LLM)'],
    });
    ok($res->{conversation_id}, 'Chat::_persist_early_return sets conversation_id');
    is(scalar(@{ $store{AiMessage} || [] }), 2, 'Chat::_persist_early_return saved both rows');
    is($store{AiMessage}[0]{content}, 'confirm draft page', 'user row saved');
    is($store{AiMessage}[1]{content}, 'Draft page created.', 'assistant row saved');
}

# 4. Static wiring guard: ensure early returns in AI2.pm and Chat.pm stay wired
{
    open my $fh, '<', "$FindBin::Bin/../lib/Comserv/Controller/AI2.pm" or die $!;
    local $/;
    my $src = <$fh>;
    close $fh;
    my @calls = ($src =~ /_persist_early_chat\s*\(/g);
    cmp_ok(scalar(@calls), '>=', 10, 'Controller::AI2::chat wires all 10 early-return sites through _persist_early_chat');
}
{
    open my $fh, '<', "$FindBin::Bin/../lib/Comserv/Model/AI2/Chat.pm" or die $!;
    local $/;
    my $src = <$fh>;
    close $fh;
    my @calls = ($src =~ /_persist_early_return\s*\(/g);
    cmp_ok(scalar(@calls), '>=', 9, 'Model::AI2::Chat::process wires all 9 early-return sites through _persist_early_return');
}

done_testing;
