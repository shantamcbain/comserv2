package Comserv::Util::Opnsense;

use strict;
use warnings;
use JSON::MaybeXS qw(encode_json decode_json);
use LWP::UserAgent;
use HTTP::Request;
use MIME::Base64 qw(encode_base64);

sub _api_base_url {
    my ($host, $port) = @_;
    $port = int($port) if defined $port && $port ne '';
    $port ||= 8443;
    # OPNsense GUI/API listens on 8443; :443 often 301-redirects and breaks API auth.
    if ($port == 443 || $port == 80) {
        return "https://$host/api";
    }
    return "https://$host:$port/api";
}

# ---------------------------------------------------------------------------
# Config lives in the ency app_secrets table (todo #2856): shared across
# servers, never in git, never in ~/.comserv/secrets. The repo only carries
# config/infrastructure/opnsense.json.example with blank key/secret.
# Reads and writes go through Comserv::Util::AppSecret: the API key and
# secret are stored ENC:... (proxmox key); host/port/verify_ssl are not
# secrets and stay plaintext. A legacy plaintext key still loads.
# Row names: opnsense_host, opnsense_port, opnsense_verify_ssl,
# opnsense_api_key, opnsense_api_secret.
use Comserv::Util::AppSecret;

my @FIELDS  = qw(host port verify_ssl key secret);
my %IS_CRED = map { $_ => 1 } qw(key secret);
my %DB_KEYS = map { $_ => ($IS_CRED{$_} ? "opnsense_api_$_" : "opnsense_$_") } @FIELDS;
my %DB_DESC = (
    host       => 'OPNsense API host (not secret)',
    port       => 'OPNsense API port (not secret)',
    verify_ssl => 'OPNsense verify SSL flag (not secret)',
    key        => 'OPNsense API key (encrypted)',
    secret     => 'OPNsense API secret (encrypted)',
);
sub db_keys { return {%DB_KEYS} }

sub _dbh { return Comserv::Util::AppSecret::dbh_from($_[0]) }

# Returns the config hash from app_secrets, or {} if no DB handle / no rows.
# No file fallback: never reads ~/.comserv/secrets or the repo tree.
sub load_config {
    my ($h) = @_;
    my $dbh = _dbh($h) or return {};
    my %by_db = reverse %DB_KEYS;
    my $rows = eval { Comserv::Util::AppSecret::get_many($dbh, sort values %DB_KEYS) } or return {};
    my %cfg;
    for my $k (keys %$rows) {
        $cfg{ $by_db{$k} } = $rows->{$k} if exists $by_db{$k};
    }
    $cfg{port} = int($cfg{port}) if defined $cfg{port} && $cfg{port} =~ /^\d+$/;
    return \%cfg;
}

# Metadata for the admin page: is each credential stored, encrypted, and
# how long. Never returns values.
sub secret_status {
    my ($h) = @_;
    my $dbh = _dbh($h) or return {};
    my $rows = eval { Comserv::Util::AppSecret::status($dbh, $DB_KEYS{key}, $DB_KEYS{secret}) } || [];
    my %by_db = reverse %DB_KEYS;
    my %out = map { $_ => { present => 0, encrypted => 0 } } qw(key secret);
    for my $r (@$rows) {
        my $f = $by_db{ $r->{key} } or next;
        $out{$f} = { present => ($r->{length} ? 1 : 0), encrypted => $r->{encrypted},
                     updated_at => $r->{updated_at}, updated_by => $r->{updated_by} };
    }
    $out{all_encrypted} = ($out{key}{encrypted} && $out{secret}{encrypted}) ? 1 : 0;
    return \%out;
}

# True when a save would reuse a stored key against a different host
# (todo #2934): the posted host differs from the stored host, and the
# key or secret field is blank (blank keeps the stored credential).
# The controller must refuse and ask for both to be entered again.
# Leading/trailing space is ignored so a typo-trim is not a "change".
sub host_change_needs_reentry {
    my ($stored, $posted) = @_;
    $stored ||= {};
    $posted ||= {};
    my $old = defined $stored->{host} ? $stored->{host} : '';
    my $new = defined $posted->{host} ? $posted->{host} : '';
    $old =~ s/^\s+|\s+$//g;
    $new =~ s/^\s+|\s+$//g;
    return 0 unless length $old && $new ne $old;
    my $key    = defined $posted->{key}    ? $posted->{key}    : '';
    my $secret = defined $posted->{secret} ? $posted->{secret} : '';
    return (!length $key || !length $secret) ? 1 : 0;
}

# Upserts the config into app_secrets. Key and secret are encrypted.
# Blank key/secret leave the stored values alone (a blank password field
# must not wipe the credential). Dies when no DB handle is available or
# encryption fails; never writes a file.
# A host change with a blank key or secret must be refused by the
# caller (see host_change_needs_reentry) before this is invoked.
sub save_config {
    my ($h, $config, $who) = @_;
    my $dbh = _dbh($h) or die "No database handle for app_secrets; OPNsense config not saved\n";
    $config ||= {};
    $who = (defined $who && $who =~ /^[A-Za-z0-9_.@-]{1,80}$/) ? $who : 'admin';
    my @saved;
    for my $f (@FIELDS) {
        next unless exists $config->{$f};
        my $v = $config->{$f};
        $v = '' unless defined $v;
        next if $IS_CRED{$f} && $v eq '';
        Comserv::Util::AppSecret::set($dbh, $DB_KEYS{$f}, "$v",
            description => $DB_DESC{$f}, by => $who);
        push @saved, $DB_KEYS{$f};
    }
    return \@saved;
}

sub new {
    my ($class, $config) = @_;
    $config ||= {};
    my $host = $config->{host} or return undef;
    my $port = int($config->{port}) || 8443;
    return bless {
        host       => $host,
        port       => $port,
        key        => $config->{key}    || '',
        secret     => $config->{secret} || '',
        verify_ssl => $config->{verify_ssl} ? 1 : 0,
        base       => _api_base_url($host, $port),
        auth       => 'Basic ' . encode_base64(($config->{key} || '') . ':' . ($config->{secret} || ''), ''),
    }, $class;
}

sub configured {
    my ($self) = @_;
    return $self->{host} && $self->{key} && $self->{secret};
}

sub _ua {
    my ($self) = @_;
    return $self->{ua} if $self->{ua};
    my $ua = LWP::UserAgent->new(timeout => 20);
    $ua->requests_redirectable([ 'GET', 'HEAD', 'POST', 'PUT', 'DELETE' ]);
    $ua->max_redirect(5);
    $ua->ssl_opts(
        verify_hostname => $self->{verify_ssl} ? 1 : 0,
        SSL_verify_mode  => $self->{verify_ssl} ? 1 : 0,
    );
    $self->{ua} = $ua;
    return $ua;
}

# Pick API base URL: 401/200 = reachable API; 301 on :443 usually means use 8443.
sub _ensure_api_base {
    my ($self) = @_;
    return $self->{base} if $self->{base_verified};

    my @ports = ($self->{port});
    push @ports, 8443 unless grep { $_ == 8443 } @ports;
    push @ports, 443   unless grep { $_ == 443 } @ports;

    my %seen;
    @ports = grep { !$seen{$_}++ } @ports;

    for my $port (@ports) {
        my $base = _api_base_url($self->{host}, $port);
        my $url  = "$base/core/firmware/status";
        my $req  = HTTP::Request->new(GET => $url);
        $req->header(Authorization => $self->{auth});
        my $res = $self->_ua->request($req);
        my $code = $res->code || 0;
        if ($code == 200 || $code == 401 || $code == 403) {
            $self->{base}          = $base;
            $self->{port}          = $port;
            $self->{base_verified} = 1;
            return $base;
        }
    }

    $self->{base_verified} = 1;
    return $self->{base};
}

sub api_request {
    my ($self, $method, $path, $body) = @_;
    $self->_ensure_api_base;
    $path =~ s{^/}{};
    my $url = "$self->{base}/$path";
    my $req = HTTP::Request->new(uc($method) => $url);
    $req->header(Authorization => $self->{auth});
    # OPNsense rejects GET with Content-Type: application/json ("Invalid JSON syntax").
    if (defined $body) {
        $req->header('Content-Type' => 'application/json');
        $req->content(encode_json($body));
    }
    my $res = $self->_ua->request($req);
    my $code = $res->code || 0;
    my $ok   = $res->is_success;
    if ($code == 401) {
        $ok = 0;
    }
    my $line = $res->status_line;
    if ($code == 301 || $code == 302) {
        $line .= ' — wrong HTTPS port? Try 8443 in Comserv OPNsense settings (not 443).';
    } elsif ($code == 401) {
        $line = '401 Unauthorized — check API Key and API Secret (not web login password).';
    }
    return {
        ok     => $ok,
        status => $code,
        line   => $line,
        raw    => $res->decoded_content,
        json   => eval { decode_json($res->decoded_content) },
    };
}

sub api_post { my ($s, $p, $b) = @_; return $s->api_request('POST', $p, $b // {}) }
sub api_get  { my ($s, $p) = @_;     return $s->api_request('GET',  $p) }

sub _selected {
    my ($v) = @_;
    return '' unless defined $v;
    return $v unless ref $v eq 'HASH';
    for my $k (keys %$v) {
        my $node = $v->{$k};
        return $k if ref $node eq 'HASH' && ($node->{selected} // 0);
    }
    return '';
}

sub _rows {
    my ($data) = @_;
    return [] unless ref $data eq 'HASH';
    return $data->{rows} if ref $data->{rows} eq 'ARRAY';
    return [];
}

sub fetch_status {
    my ($self) = @_;
    my %status;
    my @reads = (
        [ firmware   => 'core/firmware/info',                       'GET' ],
        [ interfaces => 'interfaces/overview/interfacesInfo',      'GET' ],
        [ dhcp       => 'dhcpv4/leases/searchLease',               'POST', { current => 1, rowCount => 500 } ],
        [ firewall   => 'firewall/filter/searchRule',              'POST', { current => 1, rowCount => 200 } ],
        [ nat        => 'firewall/source_nat/searchRule',         'POST', { current => 1, rowCount => 200 } ],
        [ unbound    => 'unbound/service/status',                   'GET' ],
        [ dns_hosts  => 'unbound/settings/searchHostOverride',      'POST', { current => 1, rowCount => 200 } ],
    );
    for my $r (@reads) {
        my ($key, $path, $method, $body) = @$r;
        my $res = $method eq 'GET'
            ? $self->api_get($path)
            : $self->api_post($path, $body);
        if ($res->{ok} && ref $res->{json} eq 'HASH') {
            my $data = $res->{json};
            if ($key eq 'interfaces') {
                my @rows;
                for my $iface (@{ _rows($data) }) {
                    my $cfg = ref $iface->{config} eq 'HASH' ? $iface->{config} : {};
                    my $ipv4 = $cfg->{ipaddr} // '';
                    if (!$ipv4 && ref $iface->{addresses} eq 'ARRAY' && @{ $iface->{addresses} }) {
                        ($ipv4) = $iface->{addresses}[0]{ipaddr} =~ m{^([^/]+)};
                    }
                    push @rows, {
                        identifier => $iface->{device} // $cfg->{identifier} // '',
                        descr      => $cfg->{descr} // $iface->{device} // '',
                        ipaddr     => $ipv4,
                        ipv6       => $cfg->{ipaddrv6} // '',
                        status     => $iface->{status} // 'unknown',
                    };
                }
                $status{interfaces} = { rows => \@rows, total => scalar @rows };
            } elsif ($key eq 'firmware' && ref $data eq 'HASH' && $data->{product_version}) {
                $status{firmware} = {
                    product_version => $data->{product_version},
                    product_id      => $data->{product_id},
                    rows            => [],
                    raw             => $data,
                };
            } elsif ($key eq 'unbound' && ref $data eq 'HASH' && defined $data->{status}) {
                $status{unbound} = {
                    status => $data->{status},
                    rows   => [],
                    raw    => $data,
                };
            } else {
                $status{$key} = {
                    rows  => _rows($data),
                    total => $data->{total} // scalar(_rows($data)),
                    raw   => $data,
                };
            }
        } else {
            $status{$key} = { error => $res->{line} || 'request failed', rows => [] };
        }
    }
    return \%status;
}

sub search_nat_rules {
    my ($self) = @_;
    my $res = $self->api_post('firewall/source_nat/searchRule', { current => 1, rowCount => 500 });
    return { error => $res->{line} } unless $res->{ok};
    return { rows => _rows($res->{json}), total => $res->{json}{total} };
}

sub add_port_forward {
    my ($self, $opts) = @_;
    $opts ||= {};
    my $rule = {
        enabled          => '1',
        interface        => $opts->{interface}        || 'wan',
        ipprotocol       => 'inet',
        protocol         => $opts->{protocol}          || 'TCP',
        source           => 'any',
        sourceport       => '',
        destination      => $opts->{destination}      || 'wan:ip',
        destinationport  => $opts->{external_port}    || $opts->{local_port} || '3001',
        target           => $opts->{target_ip}        || '192.168.1.199',
        local_port       => $opts->{local_port}        || '3001',
        descr            => $opts->{description}      || 'Comserv dev (API)',
        natreflection    => 'disable',
    };
    my $res = $self->api_post('firewall/source_nat/addRule', { rule => $rule });
    return { success => 0, error => $res->{line} } unless $res->{ok};
    return { success => 1, uuid => $res->{json}{uuid}, result => $res->{json} };
}

sub apply_nat {
    my ($self) = @_;
    my $res = $self->api_post('firewall/source_nat/apply', {});
    return $res->{ok} ? { success => 1 } : { success => 0, error => $res->{line} };
}

sub apply_filter {
    my ($self) = @_;
    my $res = $self->api_post('firewall/filter/apply', {});
    return $res->{ok} ? { success => 1 } : { success => 0, error => $res->{line} };
}

# Host-only policy route. Does not change the system default gateway.
# Places a quick LAN pass above "Default allow LAN to any rule" so the
# gateway is actually selected. Undo is disable_policy_route.
# Description alone never selects a rule. That default allow text is
# reserved. Placement failure disables a rule only when this call created it.

sub _ipv4_ok {
    my ($ip) = @_;
    return 0 unless defined $ip && !ref $ip;
    return 0 unless $ip =~ /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/;
    return 0 if grep { $_ > 255 } ($1, $2, $3, $4);
    return 1;
}

sub _policy_descr_ok {
    my ($descr) = @_;
    return 0 unless defined $descr && !ref $descr;
    return 0 if length($descr) < 1 || length($descr) > 80;
    return 0 if $descr =~ /[^\x20-\x7e]/;
    return 0 if $descr eq 'Default allow LAN to any rule';
    return 1;
}

sub _policy_iface_ok {
    my ($iface) = @_;
    return 0 unless defined $iface && !ref $iface;
    return $iface =~ /^(?:lan|opt\d+)$/ ? 1 : 0;
}

sub _sort_strictly_before {
    my ($mine, $tgt) = @_;
    return 0 if !defined $mine || !defined $tgt;
    $mine = "$mine";
    $tgt  = "$tgt";
    return 0 if $mine eq '' || $tgt eq '';
    return 0 if $mine !~ /^-?\d+$/ || $tgt !~ /^-?\d+$/;
    return ($mine + 0) < ($tgt + 0) ? 1 : 0;
}

sub _net_label {
    my ($v) = @_;
    return '' unless defined $v;
    return $v unless ref $v;
    return _selected($v) if ref $v eq 'HASH';
    return '';
}

sub _our_policy_rule {
    my ($row, $descr, $alias, $protected_uuid) = @_;
    return 0 unless ref $row eq 'HASH';
    my $d = $row->{description} // '';
    return 0 if $d ne $descr;
    return 0 if !_policy_descr_ok($d);
    return 0 if $protected_uuid && ($row->{uuid} // '') eq $protected_uuid;
    my $src = lc(_net_label($row->{source_net}));
    return 0 unless length($alias) && $src eq lc($alias);
    return 1;
}

sub ensure_policy_route {
    my ($self, $opts) = @_;
    $opts ||= {};
    my $ip    = $opts->{ip}          || '';
    my $gw    = $opts->{gateway}     || '';
    my $alias = $opts->{alias}       || 'NEXTCLOUD_VM';
    my $descr = $opts->{description} || 'nextcloud VM 100 via cable modem';
    my $iface = $opts->{interface}   || 'lan';

    return { success => 0, error => 'ip must be an IPv4 address' }
        unless _ipv4_ok($ip);
    return { success => 0, error => 'gateway name required' }
        unless $gw =~ /^[A-Za-z][A-Za-z0-9_]{0,31}$/;
    return { success => 0, error => 'alias name invalid' }
        unless $alias =~ /^[A-Za-z][A-Za-z0-9_]{0,31}$/;
    return { success => 0, error => 'description rejected' }
        unless _policy_descr_ok($descr);
    return { success => 0, error => 'interface must be lan or optN' }
        unless _policy_iface_ok($iface);

    my $listed = $self->api_get('routing/settings/searchGateway');
    return { success => 0, error => 'gateway list: ' . ($listed->{line} // 'failed') }
        unless $listed->{ok};
    my ($known) = grep { ($_->{name} // '') eq $gw && !($_->{disabled} // 0) }
        @{ _rows($listed->{json}) };
    return { success => 0, error => "gateway $gw is not an enabled OPNsense gateway" }
        unless $known;

    my $alias_res = $self->_ensure_firewall_alias($alias, 'host', $ip, $descr);
    return { success => 0, error => 'alias: ' . ($alias_res->{error} // 'failed') }
        unless $alias_res->{success};

    my $rules = $self->api_post('firewall/filter/searchRule', { current => 1, rowCount => 500 });
    return { success => 0, error => 'searchRule: ' . ($rules->{line} // 'failed') }
        unless $rules->{ok};
    my @rows = @{ _rows($rules->{json}) };
    my ($target) = grep {
        ($_->{enabled} // '') eq '1'
        && lc($_->{interface} // '') eq 'lan'
        && ($_->{description} // '') eq 'Default allow LAN to any rule'
    } @rows;
    return { success => 0, error => 'Default allow LAN to any rule not found; nothing changed' }
        unless $target && $target->{uuid};

    my $rule = {
        enabled         => '1',
        action          => 'pass',
        quick           => '1',
        interface       => $iface,
        direction       => 'in',
        ipprotocol      => 'inet',
        protocol        => 'any',
        source_net      => $alias,
        destination_net => 'any',
        gateway         => $gw,
        description     => $descr,
    };
    my @same = grep { ($_->{description} // '') eq $descr } @rows;
    if (grep { ($_->{uuid} // '') eq ($target->{uuid} // '') } @same) {
        return { success => 0, error => 'description matches the default LAN allow rule; nothing changed' };
    }
    my ($existing) = grep { _our_policy_rule($_, $descr, $alias, $target->{uuid}) } @rows;
    if (@same && !$existing) {
        return { success => 0, error => 'description matches a rule that is not this policy route; nothing changed' };
    }

    my $legacy = (($target->{legacy} // '') eq '1')
        || (($target->{uuid} // '') !~ /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i);

    my ($uuid, $created) = ('', 0);
    if ($existing && $existing->{uuid}) {
        $uuid = $existing->{uuid};
        if ($legacy) {
            unless (_sort_strictly_before($existing->{sort_order}, $target->{sort_order})) {
                return {
                    success => 0,
                    error   => 'existing rule is not above the default LAN allow; not changed',
                    uuid    => $uuid,
                };
            }
        } else {
            my $moved = $self->api_post("firewall/filter/moveRuleBefore/$uuid/$target->{uuid}", {});
            unless ($moved->{ok}) {
                return {
                    success => 0,
                    error   => 'moveRuleBefore: ' . ($moved->{line} // 'failed') . '; existing rule not changed',
                    uuid    => $uuid,
                };
            }
        }
        my $set = $self->api_post("firewall/filter/setRule/$uuid", { rule => $rule });
        return { success => 0, error => 'setRule: ' . ($set->{line} // 'failed'), uuid => $uuid }
            unless $set->{ok};
    } else {
        my $add = $self->api_post('firewall/filter/addRule', { rule => $rule });
        return { success => 0, error => 'addRule: ' . ($add->{line} // 'failed') }
            unless $add->{ok};
        $uuid = $add->{json}{uuid} || '';
        $created = 1;
        return { success => 0, error => 'addRule returned no uuid' } unless $uuid;
    }

    my $placed = '';
    if ($created && $legacy) {
        # Default LAN allow is a legacy rule. moveRuleBefore only accepts MVC
        # uuids and returns 500 for that target. A new MVC rule is already
        # sequenced in the same priority group, ahead of that legacy sort.
        my $again = $self->api_post('firewall/filter/searchRule', { current => 1, rowCount => 500 });
        my ($mine) = grep { ($_->{uuid} // '') eq $uuid } @{ _rows($again->{json}) };
        my $mine_sort = $mine->{sort_order} // '';
        my $tgt_sort  = $target->{sort_order} // '';
        unless (_sort_strictly_before($mine_sort, $tgt_sort)) {
            $self->api_post("firewall/filter/setRule/$uuid", { rule => { %$rule, enabled => '0' } });
            return {
                success => 0,
                error   => "rule sort '$mine_sort' is not above '$tgt_sort'; new rule left disabled",
                uuid    => $uuid,
            };
        }
        $placed = "$mine_sort before legacy $tgt_sort";
    } elsif ($created) {
        my $moved = $self->api_post("firewall/filter/moveRuleBefore/$uuid/$target->{uuid}", {});
        if (!$moved->{ok}) {
            $self->api_post("firewall/filter/setRule/$uuid", { rule => { %$rule, enabled => '0' } });
            return {
                success => 0,
                error   => 'moveRuleBefore: ' . ($moved->{line} // 'failed') . '; new rule left disabled',
                uuid    => $uuid,
            };
        }
        $placed = 'moveRuleBefore';
    } else {
        $placed = $legacy ? 'already above legacy allow' : 'moveRuleBefore';
    }

    my $apply = $self->apply_filter;
    unless ($apply->{success}) {
        # Saved config would keep an enabled rule that the running firewall
        # never loaded. Disable it so a later apply does not turn it on.
        my $off = $self->api_post("firewall/filter/setRule/$uuid", {
            rule => { %$rule, enabled => '0' },
        });
        my $note = ($off->{ok}) ? 'rule left disabled' : 'disable also failed';
        return {
            success => 0,
            error   => 'apply: ' . ($apply->{error} // 'failed') . "; $note",
            uuid    => $uuid,
        };
    }

    my $back = $self->api_get("firewall/filter/getRule/$uuid");
    my $got  = {};
    if ($back->{ok} && ref $back->{json} eq 'HASH') {
        $got = ref $back->{json}{rule} eq 'HASH' ? $back->{json}{rule} : $back->{json};
    }
    return {
        success                   => 1,
        uuid                      => $uuid,
        created                   => $created,
        alias                     => $alias,
        ip                        => $ip,
        gateway                   => _selected($got->{gateway}),
        source_net                => $got->{source_net} // '',
        enabled                   => $got->{enabled} // '',
        description               => $got->{description} // $descr,
        interface                 => _selected($got->{interface}) || $got->{interface} || '',
        placed                    => $placed,
        default_gateway_unchanged => 1,
    };
}

sub disable_policy_route {
    my ($self, $opts) = @_;
    $opts ||= {};
    my $descr = $opts->{description} || 'nextcloud VM 100 via cable modem';
    my $alias = $opts->{alias} || 'NEXTCLOUD_VM';
    return { success => 0, error => 'description rejected' } unless _policy_descr_ok($descr);
    return { success => 0, error => 'alias name invalid' }
        unless $alias =~ /^[A-Za-z][A-Za-z0-9_]{0,31}$/;
    my $rules = $self->api_post('firewall/filter/searchRule', { current => 1, rowCount => 500 });
    return { success => 0, error => 'searchRule: ' . ($rules->{line} // 'failed') }
        unless $rules->{ok};
    my @rows = @{ _rows($rules->{json}) };
    my ($protected) = grep {
        ($_->{enabled} // '') eq '1'
        && lc($_->{interface} // '') eq 'lan'
        && ($_->{description} // '') eq 'Default allow LAN to any rule'
    } @rows;
    my ($existing) = grep {
        _our_policy_rule($_, $descr, $alias, $protected ? $protected->{uuid} : '')
    } @rows;
    return { success => 0, error => 'policy route rule not found' } unless $existing && $existing->{uuid};
    my $set = $self->api_post("firewall/filter/setRule/$existing->{uuid}", {
        rule => { enabled => '0', description => $descr },
    });
    return { success => 0, error => 'setRule: ' . ($set->{line} // 'failed') } unless $set->{ok};
    my $apply = $self->apply_filter;
    return { success => 0, error => 'apply: ' . ($apply->{error} // 'failed'), uuid => $existing->{uuid} }
        unless $apply->{success};
    return { success => 1, uuid => $existing->{uuid}, enabled => '0', description => $descr };
}

sub add_host_override {
    my ($self, $opts) = @_;
    $opts ||= {};
    my $host = {
        enabled  => '1',
        hostname => $opts->{hostname} || 'workstation',
        domain   => $opts->{domain}   || 'zero.computersystemconsulting.ca',
        server   => $opts->{ip}        || '172.30.131.126',
        descr    => $opts->{description} || 'Comserv dev workstation (API)',
    };
    my $res = $self->api_post('unbound/settings/addHostOverride', { host => $host });
    return { success => 0, error => $res->{line} } unless $res->{ok};
    return { success => 1, uuid => $res->{json}{uuid}, result => $res->{json} };
}

sub reconfigure_unbound {
    my ($self) = @_;
    my $res = $self->api_post('unbound/service/reconfigure', {});
    return $res->{ok} ? { success => 1 } : { success => 0, error => $res->{line} };
}

sub set_nat_rule_enabled {
    my ($self, $uuid, $enabled) = @_;
    return { success => 0, error => 'uuid required' } unless $uuid;
    # OPNsense 26.x: enable/disable via del/add or edit in UI; setRule not exposed on source_nat.
    my $res = $self->api_post('firewall/source_nat/setRule', {
        uuid => $uuid,
        rule => { enabled => $enabled ? '1' : '0' },
    });
    return $res->{ok} ? { success => 1 } : { success => 0, error => $res->{line} };
}

sub _haproxy_search {
    my ($self, $endpoint) = @_;
    my $res = $self->api_post("haproxy/settings/$endpoint", { current => 1, rowCount => 500 });
    return { error => $res->{line} } unless $res->{ok};
    return { rows => _rows($res->{json}), total => $res->{json}{total} };
}

sub _haproxy_find_row {
    my ($rows, $name) = @_;
    return unless defined $name && $name ne '';
    for my $r (@{ $rows || [] }) {
        return $r if ref $r eq 'HASH' && ($r->{name} // '') eq $name;
    }
    return;
}

sub _haproxy_post_named {
    my ($self, $action, $entity_key, $payload, $name) = @_;
    my $search_map = {
        add_server    => 'search_servers',
        set_server    => 'search_servers',
        add_backend   => 'search_backends',
        set_backend   => 'search_backends',
        add_acl       => 'searchAcls',
        set_acl       => 'searchAcls',
        add_action    => 'searchActions',
        set_action    => 'searchActions',
        add_frontend  => 'search_frontends',
        set_frontend  => 'search_frontends',
    };
    my $search_ep = $search_map->{$action};
    if ($action =~ /^set_/ && $search_ep) {
        my $found = $self->_haproxy_search($search_ep);
        my $row   = _haproxy_find_row($found->{rows}, $name);
        if ($row && $row->{uuid}) {
            my $res = $self->api_post("haproxy/settings/$action/$row->{uuid}", { $entity_key => $payload });
            return $res->{ok}
                ? { success => 1, uuid => $row->{uuid}, updated => 1, result => $res->{json} }
                : { success => 0, error => $res->{line} };
        }
    }
    my $res = $self->api_post("haproxy/settings/$action", { $entity_key => $payload });
    return $res->{ok}
        ? { success => 1, uuid => $res->{json}{uuid}, created => 1, result => $res->{json} }
        : { success => 0, error => $res->{line} };
}

sub reconfigure_haproxy {
    my ($self) = @_;
    my $res = $self->api_post('haproxy/service/reconfigure', {});
    return $res->{ok} ? { success => 1 } : { success => 0, error => $res->{line} };
}

sub fetch_haproxy_status {
    my ($self) = @_;
    my %out;
    my $svc = $self->api_get('haproxy/service/status');
    $out{service} = $svc->{ok} ? ($svc->{json} || {}) : { error => $svc->{line} };
    for my $key (qw(servers backends frontends acls actions)) {
        my $ep = {
            servers    => 'search_servers',
            backends   => 'search_backends',
            frontends  => 'search_frontends',
            acls       => 'searchAcls',
            actions    => 'searchActions',
        }->{$key};
        my $data = $self->_haproxy_search($ep);
        $out{$key} = $data->{error} ? { error => $data->{error}, rows => [] } : $data;
    }
    return \%out;
}

sub _ensure_firewall_alias {
    my ($self, $name, $type, $content, $descr) = @_;
    my $res = $self->api_post('firewall/alias/searchItem', { current => 1, rowCount => 500 });
    return { success => 0, error => $res->{line} } unless $res->{ok};
    my ($existing) = grep { ($_->{name} // '') eq $name } @{ _rows($res->{json}) };
    if ($existing && ($existing->{content} // '') eq $content) {
        return { success => 1, uuid => $existing->{uuid}, unchanged => 1 };
    }
    if ($existing) {
        my $set = $self->api_post("firewall/alias/setItem/$existing->{uuid}", {
            alias => {
                enabled     => '1',
                name        => $name,
                type        => $type,
                content     => $content,
                description => $descr,
            },
        });
        return $set->{ok}
            ? { success => 1, uuid => $existing->{uuid}, updated => 1 }
            : { success => 0, error => $set->{line} };
    }
    my $add = $self->api_post('firewall/alias/addItem', {
        alias => {
            enabled     => '1',
            name        => $name,
            type        => $type,
            content     => $content,
            description => $descr,
        },
    });
    return $add->{ok}
        ? { success => 1, uuid => $add->{json}{uuid}, created => 1 }
        : { success => 0, error => $add->{line} };
}

sub _ensure_firewall_pass_rule {
    my ($self, $descr, $rule) = @_;
    my $res = $self->api_post('firewall/filter/searchRule', { current => 1, rowCount => 500 });
    return { success => 0, error => $res->{line} } unless $res->{ok};
    my ($existing) = grep { ($_->{descr} // '') eq $descr } @{ _rows($res->{json}) };
    if ($existing && ($existing->{enabled} // '') eq '1') {
        return { success => 1, uuid => $existing->{uuid}, unchanged => 1 };
    }
    if ($existing) {
        my $set = $self->api_post("firewall/filter/setRule/$existing->{uuid}", { rule => { %$rule, enabled => '1' } });
        return $set->{ok}
            ? { success => 1, uuid => $existing->{uuid}, updated => 1 }
            : { success => 0, error => $set->{line} };
    }
    my $add = $self->api_post('firewall/filter/addRule', { rule => { %$rule, enabled => '1', descr => $descr } });
    return $add->{ok}
        ? { success => 1, uuid => $add->{json}{uuid}, created => 1 }
        : { success => 0, error => $add->{line} };
}

sub set_host_override_ip {
    my ($self, $opts) = @_;
    $opts ||= {};
    my $host   = $opts->{hostname} || '';
    my $domain = $opts->{domain}   || '';
    my $ip     = $opts->{ip}       || '';
    return { success => 0, error => 'hostname, domain, and ip required' }
        unless length $host && $domain && $ip;

    my $status = $self->fetch_status;
    my @rows = ref $status->{dns_hosts} eq 'HASH'
        ? @{ $status->{dns_hosts}{rows} || [] } : ();
    my ($existing) = grep {
        ($_->{hostname} // '') eq $host && ($_->{domain} // '') eq $domain
    } @rows;

    if ($existing && ($existing->{server} // '') eq $ip) {
        return { success => 1, unchanged => 1, uuid => $existing->{uuid} };
    }
    if ($existing && $existing->{uuid}) {
        my $res = $self->api_post("unbound/settings/setHostOverride/$existing->{uuid}", {
            host => {
                enabled  => '1',
                hostname => $host,
                domain   => $domain,
                server   => $ip,
                descr    => $opts->{description} || "Comserv gateway: $host.$domain",
            },
        });
        if ($res->{ok}) {
            $self->reconfigure_unbound;
            return { success => 1, updated => 1, uuid => $existing->{uuid} };
        }
        return { success => 0, error => $res->{line} };
    }
    return $self->add_host_override($opts);
}

# dev.csc: Unbound → gateway :80, HAProxy → workstation :3001 (no port in browser URL).
sub ensure_dev_csc_gateway {
    my ($self, $opts) = @_;
    $opts ||= {};
    my $gateway_ip   = $opts->{gateway_ip}   || '192.168.1.1';
    my $backend_ip   = $opts->{backend_ip}   || '192.168.1.199';
    my $backend_port = $opts->{backend_port} || 3001;
    my $fqdn         = $opts->{fqdn}         || 'dev.computersystemconsulting.ca';
    my $domain       = $opts->{domain}       || 'computersystemconsulting.ca';
    my @steps;

    my $names = {
        server    => 'WorkstationDev3001',
        backend   => 'Comserv_Dev_Backend',
        acl       => 'DevCSC_host',
        action    => 'DevCSC_use_backend',
        frontend  => 'Comserv_Dev_HTTP',
        port_alias => 'ComservDevPort3001',
    };

    my $alias = $self->_ensure_firewall_alias(
        $names->{port_alias}, 'port', "$backend_port",
        'Comserv dev Starman (HAProxy backend)',
    );
    push @steps, $alias->{unchanged}
        ? 'Firewall alias ComservDevPort3001 already present.'
        : ($alias->{success} ? 'Firewall alias ComservDevPort3001 saved.' : "Firewall alias failed: $alias->{error}");
    return { success => 0, error => $alias->{error}, steps => \@steps } unless $alias->{success};

    for my $spec (
        {
            descr => 'Comserv HAProxy → workstation :3001',
            rule  => {
                action           => 'pass',
                quick            => '1',
                interface        => 'lan',
                direction        => 'out',
                ipprotocol       => 'inet',
                protocol         => 'TCP',
                source_net       => '(self)',
                destination_net  => 'workstation',
                destination_port => $names->{port_alias},
            },
        },
        {
            descr => 'LAN → workstation Comserv dev :3001',
            rule  => {
                action           => 'pass',
                quick            => '1',
                interface        => 'lan',
                direction        => 'in',
                ipprotocol       => 'inet',
                protocol         => 'TCP',
                source_net       => 'any',
                destination_net  => 'workstation',
                destination_port => $names->{port_alias},
            },
        },
    ) {
        my $fw = $self->_ensure_firewall_pass_rule($spec->{descr}, $spec->{rule});
        push @steps, $fw->{unchanged}
            ? "Firewall rule \"$spec->{descr}\" already present."
            : ($fw->{success} ? "Firewall rule \"$spec->{descr}\" saved." : "Firewall rule failed: $fw->{error}");
        return { success => 0, error => $fw->{error}, steps => \@steps } unless $fw->{success};
    }
    my $apply_fw = $self->apply_filter;
    push @steps, $apply_fw->{success} ? 'Firewall rules applied.' : "Firewall apply: $apply_fw->{error}";

    my $srv = $self->_haproxy_post_named(set_server => 'server', {
        enabled     => '1',
        name        => $names->{server},
        description => "Comserv dev Starman :$backend_port",
        address     => $backend_ip,
        port        => "$backend_port",
        mode        => 'active',
        type        => 'static',
    }, $names->{server});
    push @steps, $srv->{success}
        ? "HAProxy server $names->{server} → $backend_ip:$backend_port."
        : "HAProxy server failed: $srv->{error}";
    return { success => 0, error => $srv->{error}, steps => \@steps } unless $srv->{success};
    my $server_uuid = $srv->{uuid};

    my $be = $self->_haproxy_post_named(set_backend => 'backend', {
        enabled            => '1',
        name               => $names->{backend},
        description        => "$fqdn → workstation :$backend_port",
        mode               => 'http',
        algorithm          => 'roundrobin',
        linkedServers      => $server_uuid,
        healthCheckEnabled => '0',
        forwardFor         => '1',
        persistence        => '',
    }, $names->{backend});
    push @steps, $be->{success}
        ? "HAProxy backend $names->{backend} linked to $names->{server}."
        : "HAProxy backend failed: $be->{error}";
    return { success => 0, error => $be->{error}, steps => \@steps } unless $be->{success};
    my $backend_uuid = $be->{uuid};

    my $acl = $self->_haproxy_post_named(set_acl => 'acl', {
        name        => $names->{acl},
        description => $fqdn,
        expression  => 'hdr',
        hdr         => $fqdn,
        caseSensitive => '0',
    }, $names->{acl});
    push @steps, $acl->{success}
        ? "HAProxy ACL $names->{acl} for Host $fqdn."
        : "HAProxy ACL failed: $acl->{error}";
    return { success => 0, error => $acl->{error}, steps => \@steps } unless $acl->{success};
    my $acl_uuid = $acl->{uuid};

    my $act = $self->_haproxy_post_named(set_action => 'action', {
        enabled     => '1',
        name        => $names->{action},
        description => "Route $fqdn to workstation :$backend_port",
        testType    => 'if',
        operator    => 'and',
        type        => 'use_backend',
        linkedAcls  => $acl_uuid,
        use_backend => $backend_uuid,
    }, $names->{action});
    push @steps, $act->{success}
        ? "HAProxy action $names->{action} (use_backend)."
        : "HAProxy action failed: $act->{error}";
    return { success => 0, error => $act->{error}, steps => \@steps } unless $act->{success};
    my $action_uuid = $act->{uuid};

    my $fe = $self->_haproxy_post_named(set_frontend => 'frontend', {
        enabled       => '1',
        name          => $names->{frontend},
        description   => "LAN HTTP for $fqdn (no :$backend_port in URL)",
        bind          => "$gateway_ip:80,0.0.0.0:80",
        mode          => 'http',
        defaultBackend => '',
        forwardFor    => '1',
        linkedActions => $action_uuid,
    }, $names->{frontend});
    push @steps, $fe->{success}
        ? "HAProxy frontend $names->{frontend} on $gateway_ip:80."
        : "HAProxy frontend failed: $fe->{error}";
    return { success => 0, error => $fe->{error}, steps => \@steps } unless $fe->{success};

    my $hap = $self->reconfigure_haproxy;
    push @steps, $hap->{success} ? 'HAProxy reconfigured.' : "HAProxy reconfigure: $hap->{error}";
    return { success => 0, error => $hap->{error}, steps => \@steps } unless $hap->{success};

    my $dns = $self->set_host_override_ip({
        hostname    => 'dev',
        domain      => $domain,
        ip          => $gateway_ip,
        description => 'Comserv dev via gateway HAProxy → workstation :3001',
    });
    push @steps, $dns->{unchanged}
        ? "Unbound dev.$domain already → $gateway_ip."
        : ($dns->{success} ? "Unbound dev.$domain → $gateway_ip (gateway HAProxy)." : "Unbound failed: $dns->{error}");
    return { success => 0, error => $dns->{error}, steps => \@steps } unless $dns->{success};

    return {
        success      => 1,
        steps        => \@steps,
        gateway_url  => "http://$fqdn/",
        backend_url  => "http://$backend_ip:$backend_port/",
        note         => 'Workstation must allow TCP :3001 from the gateway (192.168.1.1). '
                      . 'On the workstation run: sudo script/open_dev3001_for_gateway.sh',
    };
}


# ---------------------------------------------------------------------------
# API key rotation (todo #2856). Endpoints verified against OPNsense core
# docs (development/api/core/auth.html) and Auth/Api/UserController.php:
#   GET  auth/user/search_api_key        rows: username, key, id (= base64 key)
#   POST auth/user/add_api_key/<user>    {result:"ok", key, secret, hostname}
#   POST auth/user/del_api_key/<id>      {result:"deleted"|"not found"}
# Upstream marks search/del_api_key "remove for 27.1" (moving to
# auth/user_api_key); if delete fails the old key must be removed in the GUI.
# Order: find the owner of the current key, create a new key, prove the new
# key works, save it encrypted (via $opts{save}), then delete the old key
# with the NEW key. A failure before save deletes the new key again.
# Return values carry no key or secret.
sub _api_key_rows {
    my ($self) = @_;
    my $r = $self->api_get('auth/user/search_api_key');
    return (undef, $r->{line} || 'search_api_key failed') unless $r->{ok} && ref $r->{json} eq 'HASH';
    return (_rows($r->{json}), undef);
}

sub _del_api_key {
    my ($self, $id) = @_;
    return 0 unless defined $id && length $id;
    # The id is base64 (often ends in '='). Pre-escaping it and then handing the
    # string to HTTP::Request encodes '%' a second time, so OPNsense base64-decodes
    # the wrong bytes and answers "not found" while the key is still live.
    require URI;
    my $u = URI->new($self->{base});
    my @seg = $u->path_segments;
    push @seg, qw(auth user del_api_key), $id;
    $u->path_segments(@seg);
    my $req = HTTP::Request->new(POST => $u);
    $req->header(Authorization => $self->{auth}) if $self->{auth};
    $req->header('Content-Type' => 'application/json');
    $req->content('{}');
    my $res = eval { $self->_ua->request($req) };
    return 0 unless $res && $res->is_success;
    my $json = eval { decode_json($res->decoded_content // '') };
    return (ref $json eq 'HASH' && ($json->{result} // '') eq 'deleted') ? 1 : 0;
}

sub rotate_api_key {
    my ($self, %opts) = @_;
    my $save = $opts{save};
    return { ok => 0, stage => 'args', error => 'No save step given; refusing to create a key that would not be stored.' }
        unless ref $save eq 'CODE';
    return { ok => 0, stage => 'args', error => 'OPNsense API is not configured.' } unless $self->configured;

    my $old_key = $self->{key};
    my ($rows, $err) = $self->_api_key_rows;
    return { ok => 0, stage => 'find', error => "Could not list API keys: $err" } unless $rows;
    my ($mine) = grep { ref $_ eq 'HASH' && defined $_->{key} && $_->{key} eq $old_key } @$rows;
    return { ok => 0, stage => 'find', error => 'The stored API key was not found in OPNsense, so its owner is unknown. Nothing was changed.' }
        unless $mine && defined $mine->{username} && length $mine->{username};
    my $user   = $mine->{username};
    require MIME::Base64;
    my $old_id = (defined $mine->{id} && length $mine->{id}) ? $mine->{id} : MIME::Base64::encode_base64($old_key, '');

    require URI::Escape;
    my $add = $self->api_post('auth/user/add_api_key/' . URI::Escape::uri_escape($user), {});
    my $aj  = ref $add->{json} eq 'HASH' ? $add->{json} : {};
    return { ok => 0, stage => 'create', user => $user, error => 'OPNsense did not create a new API key (' . ($add->{line} || 'no reply') . '). Nothing was changed.' }
        unless $add->{ok} && ($aj->{result} // '') eq 'ok' && $aj->{key} && $aj->{secret};
    my %new = (key => $aj->{key}, secret => $aj->{secret});
    my $new_id = MIME::Base64::encode_base64($new{key}, '');

    my $client = (ref $self)->new({
        host => $self->{host}, port => $self->{port}, verify_ssl => $self->{verify_ssl}, %new,
    });
    $client->{ua} = $self->{ua} if $self->{ua};
    @{$client}{qw(base base_verified)} = @{$self}{qw(base base_verified)};

    my ($check) = $client->_api_key_rows;
    unless ($check && grep { ref $_ eq 'HASH' && ($_->{key} // '') eq $new{key} } @$check) {
        my $undone = $self->_del_api_key($new_id);
        return { ok => 0, stage => 'verify', user => $user, new_key_removed => $undone,
                 error => 'The new key did not work, so it was ' . ($undone ? 'deleted again' : 'NOT deleted (remove it in the OPNsense GUI)') . '. The old key is unchanged.' };
    }

    my $saved = eval { $save->({%new}); 1 };
    unless ($saved) {
        my $undone = $self->_del_api_key($new_id);
        return { ok => 0, stage => 'save', user => $user, new_key_removed => $undone,
                 error => 'The new key could not be saved to the database, so it was ' . ($undone ? 'deleted again' : 'NOT deleted (remove it in the OPNsense GUI)') . '. The old key is unchanged.' };
    }

    my $deleted = $client->_del_api_key($old_id);
    return {
        ok          => 1,
        user        => $user,
        old_deleted => $deleted,
        message     => $deleted
            ? "New API key for $user saved encrypted and working. The old key was deleted in OPNsense."
            : "New API key for $user saved encrypted and working, but the old key was NOT deleted. Delete it in OPNsense: System > Access > Users, edit $user, API keys.",
    };
}

1;