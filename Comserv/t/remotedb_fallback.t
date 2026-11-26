use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

# Same-server-only fallback for RemoteDB::select_connection (todo 2836).
# No network: test_connection is mocked.
use_ok('Comserv::Model::RemoteDB');

sub cfg {
    return {
        db_production_mysql => { host => '192.168.1.20', port => '3307', database => 'ency', db_type => 'mysql',
                                 priority => 1, server_group => 'db-server-1', username => 'app', password => 'x' },
        db_production_mysql_admin => { host => '192.168.1.20', port => '3307', database => 'ency', db_type => 'mysql',
                                 priority => 2, server_group => 'db-server-1', username => 'adm', password => 'x' },
        # legacy .198 server's ZeroTier route: stale schema, must never be chosen
        zerotier_ency => { host => '172.30.161.222', port => 3306, database => 'ency', db_type => 'mariadb',
                           priority => 3, server_group => 'db-server-dev', network => 'zerotier' },
        db_dev_mysql  => { host => '192.168.1.198', port => 3306, database => 'ency', db_type => 'mysql', priority => 10 },
        local_ency    => { host => 'localhost', port => 3306, database => 'ency', db_type => 'mariadb', priority => 5, server_group => 'localhost' },
        sqlite_ency   => { db_type => 'sqlite', database_path => 'x.db', priority => 9 },
        backup_ency   => { host => 'YOUR_BACKUP_HOST', port => 3306, database => 'ency', db_type => 'mariadb', priority => 7 },
        _template_info => { description => 'x' },
    };
}

sub model {
    my ($config, $alive) = @_;
    my $m = Comserv::Model::RemoteDB->new();
    $m->config($config);
    no warnings 'redefine';
    my @tried;
    local *Comserv::Model::RemoteDB::test_connection = sub { my ($s, $n) = @_; push @tried, $n; $alive->{$n} ? 1 : 0 };
    return ($m, \@tried);
}

sub run_select {
    my ($config, $alive) = @_;
    my $m = Comserv::Model::RemoteDB->new();
    $m->config($config);
    my @tried;
    no warnings 'redefine';
    local *Comserv::Model::RemoteDB::test_connection = sub { push @tried, $_[1]; $alive->{$_[1]} ? 1 : 0 };
    my $r = eval { $m->select_connection('ency') };
    return ($r, $@, \@tried);
}

# --- plan: only the same server is eligible
{
    my $m = Comserv::Model::RemoteDB->new();
    my $plan = $m->plan_candidates(cfg(), 'ency');
    is($plan->{primary}, 'db_production_mysql', 'primary is the highest-priority eligible connection');
    is_deeply($plan->{eligible}, [qw(db_production_mysql db_production_mysql_admin)], 'only same-server connections are eligible');
    my %why = map { $_->{name} => $_->{reason} } @{ $plan->{rejected} };
    like($why{zerotier_ency}, qr/different server/, '.222 rejected as a different server');
    like($why{db_dev_mysql},  qr/different server/, '.198 rejected as a different server');
    like($why{local_ency},    qr/different server/, 'localhost rejected as a different server');
    like($why{backup_ency},   qr/placeholder/i,     'placeholder host rejected');
    ok(!exists $why{sqlite_ency}, 'sqlite is not a candidate at all');
}

# --- disabled flag
{
    my $c = cfg();
    $c->{db_production_mysql_admin}{disabled} = JSON::true();
    my $plan = Comserv::Model::RemoteDB->new->plan_candidates($c, 'ency');
    is_deeply($plan->{eligible}, ['db_production_mysql'], 'disabled:true removes a connection');
    $c = cfg(); $c->{db_production_mysql}{disabled} = 1;
    $plan = Comserv::Model::RemoteDB->new->plan_candidates($c, 'ency');
    is($plan->{primary}, 'db_production_mysql_admin', 'a disabled primary is skipped; next eligible becomes primary');
}

# --- explicit alias: .20 reached through its ZeroTier address
{
    my $c = cfg();
    $c->{db_production_mysql_zt} = { host => '172.30.9.20', port => '3307', database => 'ency', db_type => 'mysql',
                                     priority => 2, network => 'zerotier', same_server_as => 'db_production_mysql' };
    my $m = Comserv::Model::RemoteDB->new;
    my $plan = $m->plan_candidates($c, 'ency');
    ok((grep { $_ eq 'db_production_mysql_zt' } @{ $plan->{eligible} }), 'same_server_as alias is eligible');
    $m->config($c); $m->_inherit_same_server_settings($c);
    is($c->{db_production_mysql_zt}{username}, 'app', 'alias inherits credentials from its target');

    my ($r, $err, $tried) = run_select($c, { db_production_mysql_zt => 1 });
    is($r->{connection_name}, 'db_production_mysql_zt', 'falls back to .20 via ZeroTier when LAN is down');
    is(Comserv::Model::RemoteDB->selection_warning('ency') =~ /db_production_mysql_zt \(172\.30\.9\.20:3307, zerotier\)/ ? 1 : 0, 1,
       'warning names the connection and host');
    unlike(Comserv::Model::RemoteDB->selection_warning('ency'), qr/password|x\b=/i, 'warning has no secrets');
}

# --- primary answers: no warning
{
    my ($r) = run_select(cfg(), { db_production_mysql => 1, zerotier_ency => 1 });
    is($r->{connection_name}, 'db_production_mysql', 'primary used when it answers');
    is(Comserv::Model::RemoteDB->selection_warning('ency'), undef, 'no warning on the primary');
}

# --- the 2026-11-25 incident: prod down, stale .222 up => must die, never use .222
{
    my ($r, $err, $tried) = run_select(cfg(), { zerotier_ency => 1, db_dev_mysql => 1, local_ency => 1 });
    ok(!$r, 'no connection returned');
    like($err, qr/Failed to find working connection/, 'dies loudly');
    like($err, qr/zerotier_ency/, 'error names the refused connection');
    ok(!(grep { /zerotier_ency|db_dev_mysql|local_ency/ } @$tried), 'refused connections were never even tried');
}

# --- LAN admin credentials on the same server remain a valid fallback
{
    my ($r) = run_select(cfg(), { db_production_mysql_admin => 1 });
    is($r->{connection_name}, 'db_production_mysql_admin', 'same host:port fallback still works');
}

done_testing();
