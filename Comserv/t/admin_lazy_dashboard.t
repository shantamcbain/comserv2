#!/usr/bin/env perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../local/lib/perl5";
use Test::More;
use Template;
use Comserv::Controller::Admin;
use Comserv::Util::HardwareAgent;

my %called;
my @rs_queries;

{
    package FakeReq;
    sub new { my ($c, %h) = @_; bless { h => { map { lc($_) => $h{$_} } keys %h } }, $c }
    sub header     { $_[0]{h}{ lc $_[1] } }
    sub referer    { $_[0]{h}{referer} }
    sub user_agent { $_[0]{h}{'user-agent'} }
    sub uri        { '/admin' }
}
{
    package FakeRes;
    sub new { bless { status => 200, headers => {} }, shift }
    sub status       { $_[0]{status} = $_[1] if @_ > 1; $_[0]{status} }
    sub content_type { $_[0]{ct}     = $_[1] if @_ > 1; $_[0]{ct} }
    sub body         { $_[0]{body}   = $_[1] if @_ > 1; $_[0]{body} }
}
{
    package FakeRS;
    sub new { my ($c, $name, $rows) = @_; bless { name => $name, rows => $rows || [] }, $c }
    sub search { my ($self) = @_; return $self }
    sub count  { my ($self) = @_; return scalar @{ $self->{rows} } }
    sub all    { my ($self) = @_; return @{ $self->{rows} } }
}
{
    package FakeModel;
    sub new { my ($c, $fixtures) = @_; bless { f => $fixtures || {} }, $c }
    sub resultset {
        my ($self, $name) = @_;
        push @rs_queries, $name;
        return FakeRS->new($name, $self->{f}{$name} || []);
    }
}
{
    package FakeRow;
    sub new { my ($c, %h) = @_; bless \%h, $c }
    our $AUTOLOAD;
    sub AUTOLOAD {
        my $self = shift;
        (my $m = $AUTOLOAD) =~ s/.*:://;
        return if $m eq 'DESTROY';
        return $self->{$m};
    }
}
{
    package FakeC;
    sub new {
        my ($c, %opts) = @_;
        bless {
            req     => FakeReq->new(%{ $opts{headers} || {} }),
            res     => FakeRes->new,
            stash   => $opts{stash}   || {},
            session => $opts{session} || {},
            model   => $opts{model}   || FakeModel->new,
        }, $c;
    }
    sub req      { $_[0]{req} }
    sub request  { $_[0]{req} }
    sub res      { $_[0]{res} }
    sub response { $_[0]{res} }
    sub stash    {
        my $self = shift;
        if (@_) {
            my %kv = @_;
            $self->{stash}{$_} = $kv{$_} for keys %kv;
        }
        return $self->{stash};
    }
    sub session  { $_[0]{session} }
    sub user     { undef }
    sub model    { $_[0]{model} }
    sub uri_for  { my ($self, $path) = @_; return $path }
    sub forward  {
        my ($self, $target) = @_;
        $called{forward}{$target}++;
        $self->{res}->body('REMOTE_SERVERS_HTML');
    }
    sub config   { { home => "$FindBin::Bin/.." } }
}
{
    package FakeLog;
    sub new { bless {}, shift }
    sub log_with_details { }
}
{
    package FakeAdmin;
    our @ISA = ('Comserv::Controller::Admin');
    sub new { bless {}, shift }
    sub logging { FakeLog->new }
}

# Spy/mock heavy helpers so index() is proven not to call them, and card endpoints return deterministic data
no warnings 'redefine';
local *Comserv::Util::HardwareAgent::report_if_due = sub {
    $called{hardware_report}++;
    return 7;
};
local *Comserv::Controller::Admin::get_system_stats = sub {
    $called{system_stats}++;
    return {
        active_user_count => 12,
        user_count        => 40,
        file_count        => 99,
        disk_usage        => '42%',
        disk_level        => 'ok',
        disk_pct          => 42,
        disk_used         => '21G',
        disk_total        => '50G',
        nfs_pct           => 0,
        nfs_same_device   => 1,
        uptime            => 'up 3 days',
    };
};
local *Comserv::Controller::Admin::get_recent_activity = sub {
    $called{recent_activity}++;
    return [ { type => 'Login', user => 'Shanta', time => '2026-11-25 12:00', details => 'OK' } ];
};
local *Comserv::Controller::Admin::get_system_notifications = sub {
    $called{notifications}++;
    return [ { type => 'info', message => 'Test notice', link => '/admin' } ];
};
local *Comserv::Controller::Admin::_get_software_status = sub {
    $called{software_status}++;
    return {
        git_status => {
            current_branch          => 'main',
            upstream_ref            => 'origin/main',
            last_commit             => 'abc123',
            commits_ahead           => 0,
            commits_behind          => 0,
            has_uncommitted_changes => 0,
        },
        recommendations => [ { icon => 'fas fa-check', message => 'Up to date' } ],
    };
};
local *Comserv::Controller::Admin::_db_user_info = sub {
    $called{db_user_info}++;
    return {
        current_user => 'shanta_for_ency',
        auth_source  => 'env',
        host         => 'localhost',
        port         => '3306',
        database     => 'ency',
        known_users  => [qw(shanta_for_ency root)],
    };
};

my $self = FakeAdmin->new;

# 1) /admin index must NOT run any heavy work or queries
{
    %called = ();
    @rs_queries = ();
    my $model = FakeModel->new({ SiteModule => [ FakeRow->new(id => 1) ] });
    my $c = FakeC->new(
        session => { username => 'admin1', roles => ['admin'], SiteName => 'CSC' },
        stash   => { SiteName => 'CSC' },
        model   => $model,
    );
    $self->index($c);

    is $c->res->status, 200, 'index returns 200';
    is $c->stash->{template}, 'admin/index.tt', 'index sets admin/index.tt';
    is $c->stash->{lazy_dashboard}, 1, 'index sets lazy_dashboard => 1';
    is $c->stash->{is_csc}, 1, 'index detects CSC site';
    is $c->stash->{has_accounting}, 1, 'index detects accounting module';

    for my $heavy (qw(hardware_report system_stats recent_activity notifications software_status db_user_info)) {
        ok !$called{$heavy}, "index did NOT call $heavy";
    }
    is_deeply [ grep { $_ ne 'SiteModule' } @rs_queries ], [],
        'index queried only SiteModule (no HostingAccount, Invoice, SupportTicket, etc.)';

    for my $stale_key (qw(
        system_stats recent_activity system_notifications pending_hosting_sites
        outstanding_invoices helpdesk_open_tickets helpdesk_open_count
        software_status db_user_info hardware_report_stored
    )) {
        ok !exists $c->stash->{$stale_key}, "index stash omits heavy key '$stale_key'";
    }
}

# 2) Template renders collapsed containers with lazy-card placeholders and no expanded heavy boxes
{
    my $tt = Template->new({
        INCLUDE_PATH => ["$FindBin::Bin/../root"],
    });
    my $html = '';
    ok $tt->process('admin/index.tt', {
        is_csc         => 1,
        has_accounting => 1,
        c              => FakeC->new,
    }, \$html), 'admin/index.tt renders cleanly for CSC' or diag($tt->error);

    unlike $html, qr/class="admin-section[^"]*\bexpanded\b/, 'no admin-section is pre-expanded on initial render';
    for my $card (qw(
        pending_hosting notifications software_status db_user_info
        helpdesk_tickets system_stats recent_activity hardware_report remote_servers
    )) {
        like $html, qr/data-card="\Q$card\E"\s+data-loaded="0"/, "CSC template includes collapsed lazy-card '$card'";
    }

    my $html_site = '';
    ok $tt->process('admin/index.tt', {
        is_csc         => 0,
        has_accounting => 1,
        c              => FakeC->new,
    }, \$html_site), 'admin/index.tt renders cleanly for non-CSC';
    like $html_site, qr/data-card="outstanding_invoices"\s+data-loaded="0"/,
        'non-CSC template includes collapsed lazy-card outstanding_invoices';
}

# 3) Section endpoints: denied for guest and non-admin user
my @sections = qw(
    pending_hosting outstanding_invoices notifications software_status
    db_user_info helpdesk_tickets hardware_report system_stats recent_activity
);

for my $who (
    [ 'guest',     {} ],
    [ 'non-admin', { username => 'member', roles => ['user'], SiteName => 'CSC' } ],
) {
    my ($label, $sess) = @$who;
    for my $sec (@sections) {
        %called = ();
        @rs_queries = ();
        my $c = FakeC->new(session => $sess, stash => { SiteName => 'CSC' });
        $self->api_card_section($c, $sec);
        is $c->res->status, 403, "$label denied 403 for /admin/api/card/$sec";
        is $c->res->body, 'Access denied', "$label body is Access denied for $sec";
        is scalar(keys %called), 0, "$label did not trigger backend work for $sec";
        is scalar(@rs_queries), 0, "$label did not query DB for $sec";
    }
    my $rc = FakeC->new(session => $sess, stash => { SiteName => 'CSC' });
    $self->api_card_remote_servers($rc);
    is $rc->res->status, 403, "$label denied 403 for /admin/api/card/remote_servers";
}

# 4) Section endpoints: allowed for admin and return expected HTML fragments
{
    my $model = FakeModel->new({
        'Accounting::HostingAccount' => [ FakeRow->new(sitename => 'newsite.ca') ],
        'SupportTicket' => [
            FakeRow->new(
                ticket_number => 'T-101',
                subject       => 'Need help with DNS',
                site_name     => 'CSC',
                priority      => 'high',
                created_at    => '2026-11-25 10:00:00',
            ),
        ],
    });
    my $admin_sess = { username => 'admin1', roles => ['admin'], SiteName => 'CSC' };

    my %expect = (
        pending_hosting  => qr/newsite\.ca/,
        notifications    => qr/Test notice/,
        software_status  => qr/main.*Up to date/s,
        db_user_info     => qr/shanta_for_ency/,
        helpdesk_tickets => qr/T-101.*Need help with DNS/s,
        hardware_report  => qr/Collected and stored 7 hardware metrics/,
        system_stats     => qr/12.*40.*42%.*up 3 days/s,
        recent_activity  => qr/Login.*Shanta/s,
    );

    for my $sec (sort keys %expect) {
        my $c = FakeC->new(session => $admin_sess, stash => { SiteName => 'CSC' }, model => $model);
        $self->api_card_section($c, $sec);
        is $c->res->status, 200, "admin gets 200 for $sec";
        like $c->res->content_type, qr{text/html}, "$sec returns text/html";
        like $c->res->body, $expect{$sec}, "$sec returns expected HTML content";
    }

    # outstanding_invoices for non-CSC admin
    my $inv_model = FakeModel->new({
        'Accounting::InventorySupplierInvoice' => [
            FakeRow->new(
                id             => 42,
                invoice_number => 'INV-900',
                supplier       => FakeRow->new(name => 'Acme Supply'),
                total_amount   => '55.00',
                due_date       => '2026-12-01',
                notes          => 'Monthly host',
            ),
        ],
    });
    my $c_inv = FakeC->new(
        session => { username => 'admin1', roles => ['admin'], SiteName => 'BMaster' },
        stash   => { SiteName => 'BMaster' },
        model   => $inv_model,
    );
    $self->api_card_section($c_inv, 'outstanding_invoices');
    is $c_inv->res->status, 200, 'non-CSC admin gets 200 for outstanding_invoices';
    like $c_inv->res->body, qr/INV-900.*Acme Supply.*55\.00/s, 'outstanding_invoices renders invoice details';

    # unknown section -> 404
    my $c_unk = FakeC->new(session => $admin_sess, stash => { SiteName => 'CSC' });
    $self->api_card_section($c_unk, 'no_such_card');
    is $c_unk->res->status, 404, 'unknown section returns 404';
}

done_testing;
