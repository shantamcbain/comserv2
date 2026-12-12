package Comserv::Util::ProductLookup;
use strict;
use warnings;

# Barcode product lookup for the phone scan flow.
# A spool QR that is an http(s) URL to a filament datasheet PDF is read first.
# Its type and print settings are what an STL job needs. That URL is not sent
# to a product catalog.
# Otherwise: Open Food Facts, then Open Products Facts (non-food, same API, no
# key), then SearXNG. A miss tries the next catalog. No UPCitemdb, no API keys.
# The HTTP fetcher is injectable so tests never touch the network.
# A hit fills the same fields either catalog returns: name, brand, size,
# ingredients, description, image. It does not rewrite a row already stored.

use JSON::MaybeXS qw(encode_json decode_json);
use Comserv::Util::Logging;

my %CACHE;
my $SAVE_FAIL_LOGGED;

sub logging { Comserv::Util::Logging->instance }

sub reset_cache { %CACHE = (); return 1 }

# Split a label ingredient list on commas/semicolons, keeping parenthetical
# groups intact: "oat base (water, oats 10%), sea salt" stays two items.
sub split_ingredients {
    my ($class, $text) = @_;
    return [] unless defined $text && $text =~ /\S/;
    my @out;
    my ($buf, $depth) = ('', 0);
    for my $ch (split //, $text) {
        if ($ch eq '(') {
            $depth++;
            $buf .= $ch;
        } elsif ($ch eq ')') {
            $depth-- if $depth > 0;
            $buf .= $ch;
        } elsif (($ch eq ',' || $ch eq ';') && $depth == 0) {
            $buf =~ s/^\s+|\s+$//g;
            $buf =~ s/\.\s*$//;
            push @out, $buf if length $buf;
            $buf = '';
        } else {
            $buf .= $ch;
        }
    }
    $buf =~ s/^\s+|\s+$//g;
    $buf =~ s/\.\s*$//;
    push @out, $buf if length $buf;
    return \@out;
}

sub lookup {
    my ($class, $c, %args) = @_;
    my $raw = defined $args{barcode} ? $args{barcode} : '';
    $raw =~ s/^\s+|\s+$//g;
    my $barcode = $class->_barcode_key($raw);
    # The catalog language is part of the key: switching <Inventory>/catalog_language
    # must not keep serving results translated into the previous language.
    require Comserv::Util::TextTranslate;
    # Catalog ids are part of the key so a miss cached before a new source was
    # added is not served as if that source had already been tried.
    my $facts = join ',', map { $_->{id} } $class->_open_facts_catalogs;
    my $cache_key = length $barcode
        ? $barcode . '|' . Comserv::Util::TextTranslate->catalog_language($c) . '|' . $facts
        : '';
    my $save = $args{save} ? 1 : 0;
    my $now = time;

    if (length $cache_key && $CACHE{$cache_key}) {
        my $hit = $CACHE{$cache_key};
        if ($now - $hit->{at} < $hit->{ttl}) {
            my %copy = %{ $hit->{data} };
            $copy{cached} = 1;
            return \%copy;
        }
    }

    my $fetcher = $args{fetcher} || \&_default_fetch;
    my %errors;
    my @tried;
    my $found;
    # A URL is the spool datasheet, not a catalog barcode.
    my $pdf_url = $class->_is_http_url($raw);

    if ($pdf_url) {
        push @tried, 'filament_pdf';
        my $pdf = eval { $class->_from_filament_pdf($raw, $fetcher, $args{pdf_text}) };
        if ($@) {
            $errors{filament_pdf} = 'request_failed';
            $class->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'lookup',
                "filament PDF lookup failed: $@");
        } elsif ($pdf && $pdf->{error}) {
            $errors{filament_pdf} = $pdf->{error};
            $class->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'lookup',
                "filament PDF $pdf->{error}");
        } elsif ($pdf && $pdf->{found}) {
            $found = $pdf->{data};
        }
    }

    unless ($pdf_url) {
    for my $cat ($class->_open_facts_catalogs) {
        push @tried, $cat->{id};
        my $hit = eval { $class->_from_open_facts($barcode, $fetcher, $c, $cat) };
        if ($@) {
            $errors{$cat->{id}} = 'request_failed';
            $class->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'lookup',
                "$cat->{id} lookup failed for $barcode: $@");
            next;
        }
        if ($hit && $hit->{error}) {
            $errors{$cat->{id}} = $hit->{error};
            $class->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'lookup',
                "$cat->{id} $hit->{error} for $barcode");
            next;
        }
        if ($hit && $hit->{found}) {
            $found = $hit->{data};
            last;
        }
    }

    unless ($found) {
        push @tried, 'searxng';
        my $sx = eval { $class->_from_searxng($c, $barcode) };
        if ($@) {
            $errors{searxng} = 'request_failed';
            $class->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'lookup',
                "SearXNG lookup failed for $barcode: $@");
        } elsif ($sx && $sx->{error}) {
            $errors{searxng} = $sx->{error};
        } elsif ($sx && $sx->{found}) {
            $found = $sx->{data};
        }
    }
    }

    my $out;
    if ($found) {
        $out = { success => 1, found => 1, barcode => $barcode, cached => 0, %$found };
        $out->{saved_nutrient_id} = undef unless exists $out->{saved_nutrient_id};
        if ($save && $out->{source} && $out->{source} eq 'open_food_facts' && $class->_has_nutrients($out->{nutrients})) {
            $out->{saved_nutrient_id} = $class->_save_nutrient($c, $barcode, $out);
        }
        delete $out->{_nutriments};
        $out->{errors} = \%errors if %errors;
    } else {
        $out = {
            success => 1,
            found   => 0,
            barcode => $barcode,
            source  => undef,
            tried   => \@tried,
            cached  => 0,
        };
        $out->{errors} = \%errors if %errors;
    }

    $CACHE{$cache_key} = {
        at   => $now,
        ttl  => $out->{found} ? 24 * 3600 : 3600,
        data => { %$out, cached => 0 },
    } if length $barcode;
    return $out;
}

sub _barcode_key {
    my ($class, $raw) = @_;
    return '' unless defined $raw && $raw =~ /\S/;
    # A datasheet URL is keyed on the whole URL. It never goes through the UPC
    # normaliser, so two different spool URLs cannot share one cache entry.
    return $raw if $class->_is_http_url($raw);
    require Comserv::Util::HealthKitchen;
    my $norm = Comserv::Util::HealthKitchen->new->normalize_upc($raw);
    return $norm if $norm;
    return $raw;
}

sub _off_url {
    my ($class, $barcode, $c, $cat) = @_;
    require Comserv::Util::TextTranslate;
    my $want = Comserv::Util::TextTranslate->catalog_language($c);
    my @fields = qw(product_name brands quantity ingredients_text generic_name lang nutriments image_front_url);
    # Ask for the catalog language's own copy when Open Food Facts has one, so a
    # non-English catalog does not have to translate text it already has.
    for my $base (qw(product_name ingredients_text generic_name)) {
        push @fields, "${base}_$want" if $want ne 'en';
    }
    my $host = $cat && $cat->{host} ? $cat->{host} : 'world.openfoodfacts.org';
    return 'https://' . $host . '/api/v2/product/' . $barcode
        . '.json?fields=' . join(',', @fields);
}

# Same product API, no key. Food first. Open Products Facts is the non-food
# catalog (household, hardware, filament when someone has entered a barcode).
# A not-found is not an error; the caller tries the next catalog.
sub _open_facts_catalogs {
    return (
        { id => 'open_food_facts',     host => 'world.openfoodfacts.org' },
        { id => 'open_products_facts', host => 'world.openproductsfacts.org' },
    );
}

sub _from_open_facts {
    my ($class, $barcode, $fetcher, $c, $cat) = @_;
    $cat ||= ($class->_open_facts_catalogs)[0];
    return { found => 0 } unless length $barcode;
    my $res = $fetcher->($class->_off_url($barcode, $c, $cat));
    return { error => 'timeout' } unless $res && ref $res eq 'HASH';
    return { error => $res->{error} } if $res->{error};
    my $status = $res->{status} // 0;
    return { error => 'timeout' } if $status == 0 && ($res->{message} // '') =~ /timeout|timed out/i;
    return { found => 0 } if $status == 404 || $status == 0;
    return { error => "http_$status" } if $status >= 400;
    my $data = eval { decode_json($res->{body} // '') };
    return { error => 'bad_json' } unless $data && ref $data eq 'HASH';
    return { found => 0 } unless ($data->{status} // 0) && ref $data->{product} eq 'HASH';
    return { found => 1, data => $class->_map_off($barcode, $data->{product}, $c, $cat) };
}

# Catalog text for a field, in the shop's catalog language (comserv.conf
# <Inventory>/catalog_language, default English).
#
# Order: the source's own copy of that language, then the product's language when
# it already matches the catalog, then a translation. Falls back to the original
# when translation is unavailable, so a field is never emptied.
sub _catalog_text {
    my ($class, $c, $p, $base) = @_;
    return '' unless ref $p eq 'HASH';
    require Comserv::Util::TextTranslate;
    my $want = Comserv::Util::TextTranslate->catalog_language($c);
    for my $key ("${base}_$want", "${base}_en") {
        my $v = $p->{$key};
        return $v if defined $v && $v =~ /\S/;
    }
    my $src = $p->{$base};
    return '' unless defined $src && $src =~ /\S/;
    my $lang = Comserv::Util::TextTranslate->normalize_lang($p->{lang});
    return $src if defined $p->{lang} && $lang eq $want;
    return $src if Comserv::Util::TextTranslate->in_language($src, $want);
    return $src unless $c;
    my $t = eval { Comserv::Util::TextTranslate->new(lang => $want)->to_language($c, $src) };
    if ($@ || !defined $t || $t !~ /\S/) {
        $class->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'translate',
            "Could not translate $base to $want (source lang=" . ($p->{lang} || '?') . '): ' . ($@ || 'empty'));
        return $src;
    }
    return $t;
}

sub _map_off {
    my ($class, $barcode, $p, $c, $cat) = @_;
    $cat ||= ($class->_open_facts_catalogs)[0];
    require Comserv::Util::HealthKitchen;
    my $hk = Comserv::Util::HealthKitchen->new;
    my $brand = $p->{brands};
    $brand = (split /\s*,\s*/, $brand, 2)[0] if defined $brand;
    $brand = undef if defined $brand && $brand !~ /\S/;
    my $qty = $p->{quantity};
    my ($sv, $su) = $hk->parse_size($qty // '');
    my $ings = $class->split_ingredients($class->_catalog_text($c, $p, 'ingredients_text'));
    my $nut = $class->_map_nutriments($p->{nutriments});
    return {
        name        => $class->_catalog_text($c, $p, 'product_name') || undef,
        brand       => $brand,
        size        => (defined $qty && $qty =~ /\S/) ? $qty : undef,
        size_value  => $sv,
        size_unit   => $su,
        ingredients => $ings,
        nutrients   => $nut,
        image_url   => $p->{image_front_url} || undef,
        source      => $cat->{id},
        source_url  => 'https://' . $cat->{host} . "/product/$barcode",
        description => $class->_catalog_text($c, $p, 'generic_name') || undef,
        saved_nutrient_id => undef,
        _nutriments => (ref $p->{nutriments} eq 'HASH' ? $p->{nutriments} : {}),
    };
}

sub _map_nutriments {
    my ($class, $n) = @_;
    return undef unless ref $n eq 'HASH' && %$n;
    my $cal = $n->{'energy-kcal_100g'};
    $cal = $n->{'energy-kcal'} if !defined $cal;
    if (!defined $cal && defined $n->{energy_100g}) {
        $cal = $n->{energy_100g} / 4.184;
    }
    my $sodium = $n->{sodium_100g};
    my $sodium_mg = defined $sodium ? $sodium * 1000 : undef;
    my $out = {
        per       => '100g',
        calories  => defined $cal ? 0 + $cal : undef,
        protein_g => defined $n->{proteins_100g} ? 0 + $n->{proteins_100g} : undef,
        carbs_g   => defined $n->{carbohydrates_100g} ? 0 + $n->{carbohydrates_100g} : undef,
        fat_g     => defined $n->{fat_100g} ? 0 + $n->{fat_100g} : undef,
        fiber_g   => defined $n->{fiber_100g} ? 0 + $n->{fiber_100g} : undef,
        sugar_g   => defined $n->{sugars_100g} ? 0 + $n->{sugars_100g} : undef,
        sodium_mg => defined $sodium_mg ? 0 + $sodium_mg : undef,
    };
    return $class->_has_nutrients($out) ? $out : undef;
}

sub _has_nutrients {
    my ($class, $n) = @_;
    return 0 unless ref $n eq 'HASH';
    for my $k (qw(calories protein_g carbs_g fat_g fiber_g sugar_g sodium_mg)) {
        return 1 if defined $n->{$k};
    }
    return 0;
}

sub _from_searxng {
    my ($class, $c, $barcode) = @_;
    return { found => 0 } unless length $barcode;
    require Comserv::Model::AI2::Search;
    my $r = Comserv::Model::AI2::Search->query($c, query => "$barcode product");
    return { error => ($r->{error} || 'failed') } unless $r && $r->{success};
    my $best;
    for my $hit (@{ $r->{results} || [] }) {
        next unless ref $hit eq 'HASH' && defined $hit->{title} && $hit->{title} =~ /\S/;
        $best = $hit;
        last;
    }
    return { found => 0 } unless $best;
    return {
        found => 1,
        data  => {
            name        => $best->{title},
            brand       => undef,
            size        => undef,
            size_value  => undef,
            size_unit   => undef,
            ingredients => [],
            nutrients   => undef,
            image_url   => undef,
            source      => 'searxng',
            source_url  => $best->{url} || undef,
            saved_nutrient_id => undef,
        },
    };
}

sub _save_nutrient {
    my ($class, $c, $barcode, $out) = @_;
    my $schema = eval { $c->model('DBEncy') };
    unless ($schema) {
        $class->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_save_nutrient',
            'No DBEncy model; nutrient not saved');
        return undef;
    }
    my $n = $out->{nutrients} || {};
    my $name = $out->{name} || $barcode || 'Unknown';
    my $extra = eval { encode_json($out->{_nutriments} || {}) } || '{}';
    my $id;
    my $ok = eval {
        my $rs = $schema->resultset('HealthKitchen::FoodNutrient');
        my $row = $rs->search({ source => 'open_food_facts', source_ref => $barcode })->first;
        my %data = (
            name         => $name,
            brand        => $out->{brand},
            source       => 'open_food_facts',
            source_ref   => $barcode,
            serving_size => 100,
            serving_unit => 'g',
            calories     => $n->{calories},
            protein_g    => $n->{protein_g},
            carbs_g      => $n->{carbs_g},
            fat_g        => $n->{fat_g},
            fiber_g      => $n->{fiber_g},
            sugar_g      => $n->{sugar_g},
            sodium_mg    => $n->{sodium_mg},
            extra_json   => $extra,
        );
        if ($row) {
            $row->update(\%data);
            $id = $row->id;
        } else {
            $row = $rs->create(\%data);
            $id = $row->id;
        }
        1;
    };
    unless ($ok) {
        $class->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_save_nutrient',
            "hk_food_nutrient upsert failed for $barcode: $@");
        $SAVE_FAIL_LOGGED++;
        return undef;
    }
    return $id;
}

# Why no host allowlist: filament vendors move their datasheets between hosts
# (and mirror them on CDNs) too often to keep a list current. The guard is the
# private-range block below plus a per-hop re-check on every redirect, so a URL
# from any host can still never reach a server inside our network.
# This name check runs before the fetch. LWP resolves the name again when it
# connects, so _peer_reason re-checks the address it really connected to.
# Returns (1) or (0, $reason).
# Public wrapper for controllers. Same decision the fetch uses, so a caller
# can refuse before lookup() instead of discovering the block from the result.
sub url_is_public {
    my ($class, $url) = @_;
    return $class->_guard_url($url);
}

sub _guard_url {
    my ($class, $url) = @_;
    return (0, 'unresolved') unless defined $url && length $url;
    # Loaded here, not at compile time, so the module still loads without Socket.
    require Socket;
    my ($scheme) = $url =~ m{\A(https?)://}i;
    return (0, 'bad_scheme') unless defined $scheme;
    $scheme = lc $scheme;
    my $rest = substr($url, length($scheme) + 3);
    $rest =~ s/[#?].*\z//s;
    my ($auth) = $rest =~ m{\A([^/]*)};
    $auth = '' unless defined $auth;
    return (0, 'userinfo') if $auth =~ /\@/;
    my ($host, $port);
    if ($auth =~ /\A\[([0-9A-Fa-f:.]+)\](?::(\d+))?\z/) {
        ($host, $port) = ($1, $2);
    } elsif ($auth =~ /\A([^:]+)(?::(\d+))?\z/) {
        ($host, $port) = ($1, $2);
    } else {
        return (0, 'bad_host');
    }
    $port = ($scheme eq 'https' ? 443 : 80) unless defined $port && length $port;
    # Non-web ports are how an SSRF probe reaches a database, redis or admin
    # panel; a datasheet link only ever needs http/https on the default ports.
    return (0, 'bad_port') unless $port =~ /\A0*(\d{1,5})\z/ && ($1 == 80 || $1 == 443);
    $host =~ s/\.\z//;
    return (0, 'bad_host') unless length $host;
    return (0, 'local_host') if lc $host eq 'localhost';

    # Resolve here and check EVERY returned address: one private answer is enough
    # to refuse, or a name with both a public and a 127.0.0.1 answer slips through.
    # A resolution failure refuses too; it must never fall through to the fetch.
    my ($err, @ai) = Socket::getaddrinfo($host, undef, { socktype => Socket::SOCK_STREAM() });
    return (0, 'unresolved') if $err;
    my $checked = 0;
    for my $ai (@ai) {
        my ($v6, $bytes) = $class->_sockaddr_parts($ai->{addr});
        next unless defined $bytes;
        $checked++;
        my $why = $class->_nonpublic_addr($bytes, $v6);
        return (0, $why) if $why;
    }
    # Nothing resolvable was left to judge: treat exactly like a failed lookup.
    return (0, 'unresolved') unless $checked;
    return (1);
}

# getaddrinfo hands back a packed sockaddr struct. Socket reads the family and
# the address out of it, so no byte offsets are assumed here. Returns
# ($is_v6, $raw_address_bytes), or an empty list for any other family.
sub _sockaddr_parts {
    my ($class, $addr) = @_;
    return unless defined $addr;
    my $family = eval { Socket::sockaddr_family($addr) };
    return unless defined $family;
    if ($family == Socket::AF_INET()) {
        my (undef, $ip) = eval { Socket::unpack_sockaddr_in($addr) };
        return (0, $ip) if defined $ip && length($ip) == 4;
    } elsif ($family == Socket::AF_INET6()) {
        my (undef, $ip) = eval { Socket::unpack_sockaddr_in6($addr) };
        return (1, $ip) if defined $ip && length($ip) == 16;
    }
    return;
}

# One resolved address (4 or 16 raw bytes) plus its family. Returns a reason when
# it is not a public unicast address, '' when it is. Byte math, not inet_ntop:
# that keeps a mapped address from ever being judged as an IPv6 literal.
sub _nonpublic_addr {
    my ($class, $bytes, $is_v6) = @_;
    return 'bad_addr' unless defined $bytes && length $bytes;
    if ($is_v6) {
        my @g = unpack('n8', $bytes);
        # IPv4-mapped ::ffff:a.b.c.d is really an IPv4 address; recheck it as one.
        if ($g[0] == 0 && $g[1] == 0 && $g[2] == 0 && $g[3] == 0 && $g[4] == 0 && $g[5] == 0xffff) {
            return $class->_nonpublic_addr(pack('C4', $g[6] >> 8, $g[6] & 0xff, $g[7] >> 8, $g[7] & 0xff), 0);
        }
        # ::/96 (IPv4-compatible, deprecated) and ::/128 (unspecified) are local.
        if ($g[0] == 0 && $g[1] == 0 && $g[2] == 0 && $g[3] == 0 && $g[4] == 0) {
            if ($g[5] == 0) {
                if ($g[6] == 0 && $g[7] == 0) { return 'ipv6_unspecified' }
                if ($g[6] == 0 && $g[7] == 1) { return 'ipv6_loopback' }
                return $class->_nonpublic_addr(pack('C4', $g[6] >> 8, $g[6] & 0xff, $g[7] >> 8, $g[7] & 0xff), 0);
            }
        }
        return 'ipv6_loopback'  if $g[0] == 0 && $g[1] == 0 && $g[2] == 0 && $g[3] == 0
                                && $g[4] == 0 && $g[5] == 0 && $g[6] == 0 && $g[7] == 1;
        return 'ipv6_private'   if ($g[0] & 0xfe00) == 0xfc00;              # fc00::/7
        return 'ipv6_linklocal' if ($g[0] & 0xffc0) == 0xfe80;              # fe80::/10
        return 'ipv6_multicast' if ($g[0] & 0xff00) == 0xff00;              # ff00::/8
        return '';
    }
    return 'bad_addr' unless length($bytes) == 4;
    my @o = unpack('C4', $bytes);
    return 'ipv4_unspecified' if $o[0] == 0;
    return 'ipv4_private'     if $o[0] == 10;
    return 'ipv4_loopback'    if $o[0] == 127;
    return 'ipv4_linklocal'   if $o[0] == 169 && $o[1] == 254;
    return 'ipv4_private'     if $o[0] == 172 && $o[1] >= 16 && $o[1] <= 31;
    return 'ipv4_private'     if $o[0] == 192 && $o[1] == 168;
    return 'ipv4_cgnat'       if $o[0] == 100 && $o[1] >= 64 && $o[1] <= 127;
    return 'ipv4_multicast'   if $o[0] >= 224;
    return '';
}

# LWP records the address it really connected to in the Client-Peer response
# header ("ip:port"). _guard_url judged the name before the fetch, but a DNS
# answer can change before LWP connects, so the connected address is judged
# again here. Returns '' for a public peer, else a reason. A missing or
# unreadable peer is refused. The response of a refused peer is discarded.
sub _peer_reason {
    my ($class, $res) = @_;
    my $peer = $res ? $res->header('Client-Peer') : undef;
    return 'no_peer' unless defined $peer && length $peer;
    return 'bad_peer' unless $peer =~ /\A(.+):\d+\z/;
    my $ip = $1;
    $ip =~ s/\A\[(.*)\]\z/$1/;
    require Socket;
    my $v6 = index($ip, ':') >= 0 ? 1 : 0;
    my $bytes = Socket::inet_pton($v6 ? Socket::AF_INET6() : Socket::AF_INET(), $ip);
    return 'bad_peer' unless defined $bytes;
    return $class->_nonpublic_addr($bytes, $v6);
}

sub _default_fetch {
    my ($url) = @_;
    # A logged-in user supplies this URL, so the server must not be talked into
    # fetching an internal host or a cloud metadata endpoint on their behalf.
    my ($ok, $why) = __PACKAGE__->_guard_url($url);
    return { error => 'blocked_url', message => "refused $why" } unless $ok;
    require LWP::UserAgent;
    require URI;
    my $ua = LWP::UserAgent->new(timeout => 6);
    $ua->agent('Comserv/1.0 (computersystemconsulting.ca)');
    # Redirects are followed here so every hop passes the guard; LWP following
    # one on its own would skip the check.
    $ua->max_redirect(0);
    # A datasheet is a few hundred KB; 8 MB is a ceiling on what pdftotext sees.
    $ua->max_size(8 * 1024 * 1024);
    # Runs for every hop as soon as the response header arrives, with the
    # address LWP connected to. Dying aborts the read; the reason is kept in
    # $peer_block so it is reported as a refusal and not as a network error.
    my $peer_block = '';
    $ua->add_handler(response_header => sub {
        my ($r) = @_;
        my $why = __PACKAGE__->_peer_reason($r);
        if ($why) {
            $peer_block = $why;
            die "blocked_peer\n";
        }
        return;
    });
    my $current = $url;
    my ($res, $hops) = (undef, 0);
    while (1) {
        $res = eval { $ua->get($current) };
        return { error => 'blocked_url', message => "refused $peer_block" } if $peer_block;
        if ($@) {
            my $err = $@;
            return { error => ($err =~ /timeout|timed out/i ? 'timeout' : 'request_failed') };
        }
        return { error => 'timeout' } unless $res;
        my $code = $res->code // 0;
        last unless $code >= 300 && $code < 400;
        return { error => 'request_failed' } if ++$hops > 4;
        my $loc = $res->header('Location');
        return { error => 'request_failed' } unless defined $loc && length $loc;
        # A malformed Location must not escape as an exception into the controller.
        my $abs = eval { URI->new_abs($loc, $current)->as_string };
        return { error => 'request_failed' } unless defined $abs && length $abs;
        $current = $abs;
        my ($hop_ok, $hop_why) = __PACKAGE__->_guard_url($current);
        return { error => 'blocked_url', message => "refused $hop_why" } unless $hop_ok;
    }
    my $msg = $res->can('status_line') ? ($res->status_line // '') : '';
    return { error => 'timeout' } if $msg =~ /timeout|timed out/i;
    # LWP stops a body past max_size with a 500 whose message is the only place
    # that says why; it can arrive in the status line or in the body.
    if (($res->code // 0) >= 500) {
        my $detail = $msg . ' ' . ($res->can('content') ? ($res->content // '') : '');
        return { error => 'too_large' } if $detail =~ /[Mm]aximum size/;
    }
    return {
        status       => $res->code,
        body         => $res->decoded_content // '',
        raw          => $res->content // '',
        content_type => ($res->can('content_type') ? ($res->content_type // '') : ''),
        message      => $res->message,
    };
}

# A spool QR is a URL to the datasheet PDF, not a product-catalog barcode.
sub _is_http_url {
    my ($class, $raw) = @_;
    return (defined $raw && $raw =~ m{\Ahttps?://\S+\z}i) ? 1 : 0;
}

sub _from_filament_pdf {
    my ($class, $url, $fetcher, $pdf_text) = @_;
    my $scanned = $url;
    my $res = $fetcher->($url);
    my $ok = $res && ref $res eq 'HASH' && !$res->{error} && ($res->{status} // 0) == 200;
    if (!$ok) {
        my $alt = $class->_alternate_pdf_url($url);
        if ($alt && $alt ne $url) {
            my $second = $fetcher->($alt);
            if ($second && ref $second eq 'HASH' && !$second->{error} && ($second->{status} // 0) == 200) {
                $res = $second;
                $url = $alt;
                $ok = 1;
            }
        }
    }
    return { error => 'request_failed' } unless $res && ref $res eq 'HASH';
    return { error => $res->{error} } if $res->{error};
    return { found => 0 } unless $ok;
    my $bytes = defined $res->{raw} && length $res->{raw} ? $res->{raw} : ($res->{body} // '');
    my $ctype = $res->{content_type} // '';
    my $is_pdf = $ctype =~ /pdf/i || $bytes =~ /\A%PDF/ || $url =~ /\.pdf(?:\?|\z)/i;
    return { found => 0 } unless $is_pdf;
    my $text = $pdf_text ? $pdf_text->($bytes) : $class->_pdf_text($bytes);
    return { error => 'pdf_text_unavailable' } unless defined $text && $text =~ /\S/;
    my $data = $class->_map_filament_pdf($text, $scanned);
    return { found => 0 } unless $data;
    $data->{fetched_url} = $url;
    return { found => 1, data => $data };
}

# Polymaker only. The spool QR still points at Download_File, which Polymaker
# now returns as 404, and the same filename is published under tech-docs with a
# version suffix. This is a guess for that one vendor: any other host returns ''
# so no second URL is tried, and a wrong guess is just a failed fetch.
sub _alternate_pdf_url {
    my ($class, $url) = @_;
    return '' unless defined $url && $url =~ m{\Ahttps?://(?:www\.)?polymaker\.com/.+/([^/?]+\.pdf)}i;
    my $name = $1;
    return '' if $name =~ /_V\d/i;
    $name =~ s/\.pdf$/_V1.1.pdf/i;
    return 'https://polymaker.com/wp-content/tech-docs/' . $name;
}

# Where pdftotext is, or '' when it is not installed. PATH is not consulted
# (an environment value is not trusted), so only these fixed directories are
# scanned, on each call; three stat calls cost nothing next to the fetch.
sub _pdftotext_bin {
    for my $dir (qw(/usr/bin /bin /usr/local/bin)) {
        my $cand = "$dir/pdftotext";
        return $cand if -f $cand && -x _;
    }
    return '';
}

# The PDF bytes come from a URL any logged-in user can choose, so this is an
# untrusted input. Run pdftotext as a plain argv list (never a shell, so a
# filename or PDF cannot inject a command), give it a hard 10s limit, and cap
# the output so a crafted PDF cannot exhaust memory. Any failure returns ''.
sub _pdf_text {
    my ($class, $bytes) = @_;
    return '' unless defined $bytes && length $bytes;
    my $bin = $class->_pdftotext_bin;
    return '' unless length $bin;
    require File::Temp;
    my $tmp = File::Temp->new(SUFFIX => '.pdf', UNLINK => 1);
    binmode $tmp;
    print {$tmp} $bytes;
    $tmp->flush;
    my $path = $tmp->filename;
    # stderr goes to /dev/null: a hostile PDF must not be able to write
    # pdftotext's complaints into the server log, and an unread stderr pipe
    # could fill and stall the child. open3 duplicates the descriptor named by
    # a ">&FD" string, so this lexical handle is private to this call.
    require IPC::Open3;
    require File::Spec;
    open(my $devnull, '>', File::Spec->devnull) or return '';
    my ($in, $fh);
    my $pid = eval { IPC::Open3::open3($in, $fh, '>&' . fileno($devnull), $bin, '-layout', $path, '-') };
    close $devnull;
    return '' unless $pid;
    close $in;
    binmode $fh;
    my $text = '';
    my $ok = eval {
        local $SIG{ALRM} = sub { die "pdftotext timeout\n" };
        alarm 10;
        my $buf;
        while (1) {
            my $n = sysread($fh, $buf, 65536);
            last unless defined $n && $n > 0;
            $text .= $buf;
            # A 4 MB text is already far past a datasheet; stop reading.
            last if length $text >= 4 * 1024 * 1024;
        }
        alarm 0;
        1;
    };
    alarm 0;
    if (!$ok) {
        kill 'KILL', $pid;
        waitpid($pid, 0);
        close $fh;
        return '';
    }
    close $fh;
    waitpid($pid, 0);
    $text = substr($text, 0, 4 * 1024 * 1024);
    return $text;
}

# Pull the fields an STL job can use. Color is set only when the sheet states it.
# "PC" in "PC and Textured PEI" is a build surface, not the material.
sub _map_filament_pdf {
    my ($class, $text, $url) = @_;
    return undef unless defined $text && $text =~ /\S/;
    my $head = substr($text, 0, 800);
    my $type = '';
    for my $t (qw(TPU PETG ABS ASA PLA Nylon PVA)) {
        if ($head =~ /\b\Q$t\E(?:\b|\d)/i) {
            $type = lc($t) eq 'nylon' ? 'Nylon' : uc $t;
            last;
        }
    }
    # Polymaker is recognised by its name in the sheet or by its own host.
    my $is_polymaker = ($text =~ /Polymaker/i
        || (defined $url && $url =~ m{\Ahttps?://(?:[A-Za-z0-9-]+\.)*polymaker\.com/}i)) ? 1 : 0;
    my $brand = $is_polymaker ? 'Polymaker' : '';
    my $name = '';
    # Product-name parsing exists for Polymaker PolyFlex sheets only. A sheet
    # from any other vendor gets the material type as its name.
    if ($is_polymaker
        && $text =~ /PolyFlex(?:TM|\x{2122})?\W{0,4}\s*([A-Z0-9][A-Za-z0-9.+-]*)/) {
        $name = "PolyFlex $1";
    }
    $name = $type unless length $name;
    my $nozzle = $class->_pdf_measure($text, 'Nozzle temperature')
        || $class->_pdf_measure($text, 'Printing temperature');
    my $bed    = $class->_pdf_measure($text, 'Bed temperature')
        || $class->_pdf_measure($text, 'Build plate temperature');
    my $speed  = $class->_pdf_measure($text, 'Nozzle speed')
        || $class->_pdf_measure($text, 'Printing Speed');
    my $dry    = $class->_pdf_measure($text, 'Drying temp');
    my $shore  = '';
    $shore = $1 if $text =~ /Shore hardness.{0,240}?(\d+\s*A)\b/s;
    $shore =~ s/\s+//g if $shore;
    my $density = '';
    my $density_g = '';
    my $flat = $text;
    $flat =~ s/\xE2\x80\x93/-/g;
    $flat =~ s/\xE2\x80\x94/-/g;
    $flat =~ s/\x{2013}|\x{2014}/-/g;
    if ($flat =~ /Density.{0,400}?(\d+\.\d+)\s*(?:-\s*(\d+\.\d+))?.{0,80}g\/cm3/s) {
        if ($2) {
            $density = "$1-$2 g/cm3";
            $density_g = sprintf('%.3f', ($1 + $2) / 2);
        } else {
            $density = "$1 g/cm3";
            $density_g = $1;
        }
    }
    my $color = '';
    # Only a labelled colour ("Color: Black") or a known colour name right after
    # the word counts. "Color changes with the batch" is prose, and taking the
    # next word as the spool colour would write junk into the job.
    my %stop = map { $_ => 1 } qw(and of the is a n changes may varies variation
        available option options code codes number family name type temperature range);
    my $known = join '|', qw(black white red green blue yellow orange purple pink
        grey gray silver gold brown clear natural transparent ivory beige bronze
        copper champagne olive teal navy cyan magenta violet);
    if ($text =~ /\bColou?rs?\s*:\s*([A-Za-z]{2,20})/i) {
        my $cword = $1;
        $color = $cword unless $stop{ lc $cword };
    }
    if (!length $color && $text =~ /\bColou?rs?\b[^\n]{0,40}?\b($known)\b/i) {
        $color = $1;
    }
    my @bits;
    push @bits, "Shore $shore" if $shore;
    push @bits, "Density $density" if $density;
    push @bits, "Nozzle $nozzle" if $nozzle;
    push @bits, "Bed $bed" if $bed;
    push @bits, "Speed $speed" if $speed;
    push @bits, "Drying $dry" if $dry;
    return undef unless $type || @bits;
    return {
        name               => $name,
        brand              => $brand,
        size               => '',
        size_value         => '',
        size_unit          => '',
        ingredients        => [],
        nutrients          => {},
        image_url          => '',
        source             => 'filament_pdf',
        source_url         => $url,
        description        => join('; ', @bits),
        filament_type      => $type,
        filament_color     => $color,
        density_g_cm3      => $density_g,
        saved_nutrient_id  => undef,
    };
}

sub _pdf_measure {
    my ($class, $text, $label) = @_;
    my $i = CORE::index(lc $text, lc $label);
    return '' if $i < 0;
    # Stay on this line. A datasheet puts the nozzle temp and the speed on one row.
    my $line = substr($text, $i, 500);
    $line =~ s/\n.*//s;
    my $norm = $line;
    $norm =~ s/\xC2\xB0//g;
    $norm =~ s/\xCB\x9A//g;
    $norm =~ s/\xE2\x80\x93/-/g;
    $norm =~ s/\xE2\x80\x94/-/g;
    $norm =~ s/\x{02DA}|\x{00B0}//g;
    $norm =~ s/\x{2013}|\x{2014}/-/g;
    # Speed is read only when the LABEL asks for speed. A mm/s token sitting on a
    # temperature row must not turn a temperature label into a speed string.
    if ($label =~ /Speed/i) {
        return "$1-$2mm/s" if $norm =~ /(\d+)\s*mm\/s\s*-\s*(\d+)\s*mm\/s/i;
        return "$1-$2mm/s" if $norm =~ /(\d+)\s*-\s*(\d+)\s*mm\/s/i;
    }
    if ($norm =~ /(\d+(?:\.\d+)?)\s*C\s*-\s*(\d+(?:\.\d+)?)\s*C(?:\/(\d+)\s*H)?/i) {
        my $out = "$1-$2C";
        $out .= "/$3H" if $3;
        return $out;
    }
    if ($norm =~ /(\d+(?:\.\d+)?)\s*-\s*(\d+(?:\.\d+)?)\s*C(?:\/(\d+)\s*H)?/i) {
        my $out = "$1-$2C";
        $out .= "/$3H" if $3;
        return $out;
    }
    if ($norm =~ /(\d+(?:\.\d+)?)\s*C(?:\/(\d+)\s*H)?/i) {
        my $out = "$1C";
        $out .= "/$2H" if $2;
        return $out;
    }
    return '';
}

1;
