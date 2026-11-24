#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON;
use Comserv::Util::SpamGuard;

BEGIN {
    use_ok('Comserv::Model::AI2::HelpDeskTicketCreate');
}

# /ai2/chat: guests reach HelpDeskTicketCreate; todo intercepts stay logged-in-only.
my $ai2 = do {
    local $/;
    open my $fh, '<', "$FindBin::Bin/../lib/Comserv/Controller/AI2.pm" or die $!;
    <$fh>;
};
ok($ai2 =~ /my \$hd_hit = \(!\$skip_role_prompt && !\$editor_skip_writes\) && eval/,
    '/ai2/chat ticket intercept is not guest-gated');
ok($ai2 =~ /if \(!\$is_guest_chat && !\$skip_role_prompt && !\$editor_skip_writes\) \{\s*\$todo_hit = eval/s,
    '/ai2/chat todo intercept stays logged-in-only');

# Legacy /ai/action create_helpdesk_ticket must go through the brain, not an inline insert.
my $ai = do {
    local $/;
    open my $fh, '<', "$FindBin::Bin/../lib/Comserv/Controller/AI.pm" or die $!;
    <$fh>;
};
my $start = index($ai, "if (\$action_name eq 'create_helpdesk_ticket') {");
ok($start >= 0, 'legacy /ai/action still has create_helpdesk_ticket');
my $rest = substr($ai, $start);
my $next = index($rest, "if (\$action_name eq '", 10);
my $block = $next > 0 ? substr($rest, 0, $next) : $rest;
like($block, qr/HelpDeskTicketCreate/, 'legacy path requires HelpDeskTicketCreate');
like($block, qr/create_from_params/, 'legacy path calls create_from_params');
unlike($block, qr/SupportTicket/, 'legacy path no longer inline-creates SupportTicket');
like($block, qr/subject required/, 'legacy path still returns subject-required shape');

# Same brain the legacy action now calls: honeypot fail-closed, no real ticket/notify.
{
    package local::FakeReq;
    sub new { my ($c, %p) = @_; bless { params => { %p }, address => '203.0.113.50' }, $c }
    sub params  { $_[0]{params} }
    sub address { $_[0]{address} }
    sub header  { undef }

    package local::FakeC;
    sub new {
        my ($c, %a) = @_;
        bless {
            session => $a{session} || { username => 'cscdeveloper', email => 'dev@example.com', SiteName => 'CSC' },
            stash   => { SiteName => 'CSC' },
            req     => $a{req} || local::FakeReq->new(website => ''),
        }, $c;
    }
    sub session { $_[0]{session} }
    sub stash   { $_[0]{stash} }
    sub req     { $_[0]{req} }
}

my $brain = Comserv::Model::AI2::HelpDeskTicketCreate->new;
my $created = 0;
my $notify  = 0;
no warnings 'redefine';
local *Comserv::Model::AI2::HelpDeskTicketCreate::_schema = sub { die "DB should not be reached on honeypot" };
local *Comserv::Util::HelpDeskWebhook::notify_ticket_change = sub { $notify++; return 1; };
local *Comserv::Util::SpamGuard::record_submit = sub { return 1; };

# Simulate the controller: $brain->create_from_params($c, $params)
my $hp = $brain->create_from_params(
    local::FakeC->new(req => local::FakeReq->new(website => 'http://bot.example')),
    { subject => 'Printer is jammed', description => 'Need help', category => 'General' },
);
ok($hp && !$hp->{success}, 'legacy wiring: honeypot does not create');
like($hp->{error} // '', qr/Submission failed/i, 'legacy wiring: shared honeypot message');
is($notify, 0, 'legacy wiring: honeypot does not notify');

my $missing = $brain->create_from_params(
    local::FakeC->new,
    { subject => '', description => 'Need help' },
);
ok($missing && !$missing->{success} && ($missing->{field} || '') eq 'subject',
    'legacy wiring: empty subject is need-clarify/subject (mapped to "subject required")');

done_testing();
