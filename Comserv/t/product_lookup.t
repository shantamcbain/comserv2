#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::MaybeXS qw(encode_json decode_json);

BEGIN {
    eval { require DBD::SQLite; 1 } or plan skip_all => 'DBD::SQLite not installed';
}

use Comserv::Util::Logging;
{
    no warnings 'redefine';
    *Comserv::Util::Logging::log_with_details = sub { 1 };
}

{
    package N::Schema; use base 'DBIx::Class::Schema';
    package N::Result::Food; use base 'DBIx::Class::Core';
    __PACKAGE__->table('hk_food_nutrient');
    __PACKAGE__->add_columns(
        id => { data_type => 'integer', is_auto_increment => 1 },
        map { $_ => { data_type => 'text', is_nullable => 1 } } qw(
            sitename name brand source source_ref inventory_item_id serving_size serving_unit
            calories protein_g carbs_g fat_g fiber_g sugar_g sodium_mg extra_json
        )
    );
    __PACKAGE__->set_primary_key('id');
}
N::Schema->register_class('HealthKitchen::FoodNutrient' => 'N::Result::Food');
my $schema = N::Schema->connect('dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 });
$schema->deploy;

{
    package PC;
    sub new { bless { stash => {}, schema => $schema }, shift }
    sub stash { $_[0]{stash} }
    sub model { bless { schema => $schema }, 'PM' }
    package PM;
    sub resultset { $_[0]{schema}->resultset($_[1]) }
}

require Comserv::Util::ProductLookup;
require Comserv::Model::AI2::Search;
my $fetches = 0;
my $off = {
    status => 1,
    product => {
        product_name => 'Oat drink',
        brands => 'Oatly',
        quantity => '1 l',
        ingredients_text => 'oat base (water, oats 10%), rapeseed oil, sea salt',
        image_front_url => 'https://images.openfoodfacts.org/oat.jpg',
        nutriments => {
            'energy-kcal_100g' => 46,
            proteins_100g => 1.0,
            carbohydrates_100g => 6.7,
            fat_100g => 1.5,
            fiber_100g => 0.8,
            sugars_100g => 4.0,
            sodium_100g => 0.04,
        },
    },
};
my $product = {
    status => 1,
    product => {
        product_name => 'PolyFlex TPU95',
        brands => 'Polymaker',
        quantity => '1 kg',
        generic_name => 'TPU filament',
        image_front_url => 'https://images.openproductsfacts.org/tpu.jpg',
    },
};

sub fetcher {
    my ($mode) = @_;
    return sub {
        my ($url) = @_;
        $fetches++;
        return { error => 'timeout' } if $mode eq 'timeout';
        return { status => 404, body => '{}' } if $mode eq 'miss';
        if ($mode eq 'products') {
            return { status => 404, body => '{}' } if !defined $url || $url =~ /openfoodfacts/;
            return { status => 200, body => encode_json($product) } if $url =~ /openproductsfacts/;
            return { status => 404, body => '{}' };
        }
        return { status => 200, body => encode_json($off) };
    };
}

my $c = PC->new;
ProductLookup_reset();

my $hit = Comserv::Util::ProductLookup->lookup($c, barcode => '7394376616037', fetcher => fetcher('hit'));
is($hit->{found}, 1, 'OFF hit found');
is($hit->{source}, 'open_food_facts', 'source');
is($hit->{name}, 'Oat drink', 'name');
is($hit->{brand}, 'Oatly', 'brand');
is($hit->{size_value}, 1, 'size value');
is($hit->{size_unit}, 'l', 'size unit');
is_deeply($hit->{ingredients}, ['oat base (water, oats 10%)', 'rapeseed oil', 'sea salt'], 'ingredients');
is($hit->{nutrients}{calories}, 46, 'calories');
is($hit->{nutrients}{sodium_mg}, 40, 'sodium mg');
is($fetches, 1, 'one fetch');

my $again = Comserv::Util::ProductLookup->lookup($c, barcode => '7394376616037', fetcher => fetcher('hit'));
is($again->{cached}, 1, 'second call is cached');
is($fetches, 1, 'cache did not fetch again');

ProductLookup_reset();
$fetches = 0;
{
    no warnings 'redefine';
    *Comserv::Model::AI2::Search::query = sub { return { success => 0, error => 'should not run' } };
}
my $things = Comserv::Util::ProductLookup->lookup($c, barcode => '4058075819573', save => 1, fetcher => fetcher('products'));
is($things->{found}, 1, 'products catalog hit after food miss');
is($things->{source}, 'open_products_facts', 'products source');
is($things->{name}, 'PolyFlex TPU95', 'products name');
is($things->{brand}, 'Polymaker', 'products brand');
is($things->{size}, '1 kg', 'products size same field');
is($things->{description}, 'TPU filament', 'products description same field');
is_deeply($things->{ingredients}, [], 'products ingredients same field');
ok(!defined $things->{saved_nutrient_id}, 'products hit does not write a food nutrient');
is($schema->resultset('HealthKitchen::FoodNutrient')->count, 0, 'no nutrient row from a non-food hit');
is($fetches, 2, 'food miss then products');

ProductLookup_reset();
$fetches = 0;
{
    no warnings 'redefine';
    *Comserv::Model::AI2::Search::query = sub {
        return { success => 1, results => [{ title => 'Oat page', url => 'https://example.test/oat', content => 'oat' }], engine => 'searxng' };
    };
}
my $fb = Comserv::Util::ProductLookup->lookup($c, barcode => '4006381333931', fetcher => fetcher('miss'));
is($fb->{found}, 1, 'OFF 404 falls back');
is($fb->{source}, 'searxng', 'searxng source');
is($fb->{name}, 'Oat page', 'searxng title');
is_deeply($fb->{ingredients}, [], 'searxng ingredients empty');

ProductLookup_reset();
{
    no warnings 'redefine';
    *Comserv::Model::AI2::Search::query = sub { return { success => 0, error => 'down' } };
}
my $none = Comserv::Util::ProductLookup->lookup($c, barcode => '0000000000000', fetcher => fetcher('miss'));
is($none->{found}, 0, 'all miss');
is_deeply($none->{tried}, ['open_food_facts', 'open_products_facts', 'searxng'], 'tried each catalog');

ProductLookup_reset();
my $to = Comserv::Util::ProductLookup->lookup($c, barcode => '1111111111116', fetcher => fetcher('timeout'));
is($to->{found}, 0, 'timeout is found 0');
is($to->{errors}{open_food_facts}, 'timeout', 'timeout recorded');
is($to->{errors}{open_products_facts}, 'timeout', 'products timeout still continues');

ProductLookup_reset();
$fetches = 0;
my $saved = Comserv::Util::ProductLookup->lookup($c,
    barcode => '7394376616037', save => 1, fetcher => fetcher('hit'));
ok($saved->{saved_nutrient_id}, 'nutrient id returned');
my $n = $schema->resultset('HealthKitchen::FoodNutrient')->count;
is($n, 1, 'one nutrient row');
Comserv::Util::ProductLookup->lookup($c, barcode => '7394376616037', save => 1, fetcher => fetcher('hit'));
is($schema->resultset('HealthKitchen::FoodNutrient')->count, 1, 'second save does not insert again');
is($fetches, 1, 'save path also cached');
my $row = $schema->resultset('HealthKitchen::FoodNutrient')->first;
is($row->source, 'open_food_facts', 'source stored');
is($row->source_ref, '7394376616037', 'source_ref is the barcode');

# Spool QR is a datasheet PDF. Do not send that URL to a product catalog.
ProductLookup_reset();
my $pdf_calls = 0;
my $sheet = <<'SHEET';
PolyFlex TPU95 is a thermoplastic polyurethane (TPU) based filament.
Polymaker PolyFlex TPU95
Density ISO1183 1.20 g/cm3 at 23C
Shore hardness ISO 7619-1 95A
Nozzle temperature 210-230°C
Build plate temperature 25-60°C
Printing Speed 30-50mm/s
Drying temp. and time 70°C/8H
Build surface treatment PC and Textured PEI
SHEET
my $pdf = Comserv::Util::ProductLookup->lookup($c,
    barcode  => 'https://example.test/PolyFlex_TPU95_TDS.pdf',
    fetcher  => sub {
        my ($url) = @_;
        $pdf_calls++;
        die "catalog called for a PDF URL: $url" if $url =~ /openfoodfacts|openproductsfacts/i;
        return { status => 200, content_type => 'application/pdf', raw => "%PDF-1.4\n", body => "%PDF-1.4\n" };
    },
    pdf_text => sub { return $sheet },
);
is($pdf->{found}, 1, 'datasheet PDF found');
is($pdf->{source}, 'filament_pdf', 'source is the PDF');
is($pdf->{filament_type}, 'TPU', 'type from the sheet');
is($pdf->{name}, 'PolyFlex TPU95', 'name from the sheet');
is($pdf->{brand}, 'Polymaker', 'brand from the sheet');
is($pdf->{filament_color}, '', 'color only when the sheet states it');
like($pdf->{description}, qr/Nozzle 210-230C/, 'nozzle setting for the STL');
like($pdf->{description}, qr/Bed 25-60C/, 'bed setting for the STL');
like($pdf->{description}, qr/Speed 30-50mm\/s/, 'speed for the STL');
like($pdf->{description}, qr/Shore 95A/, 'shore from the sheet');
is($pdf->{saved_nutrient_id}, undef, 'a filament PDF is not a food nutrient');
is($pdf_calls, 1, 'PDF URL is not sent to a catalog');
is($schema->resultset('HealthKitchen::FoodNutrient')->count, 1, 'PDF lookup writes no nutrient row');

ProductLookup_reset();
my $not_pdf = Comserv::Util::ProductLookup->lookup($c,
    barcode => 'https://example.test/not-a-sheet',
    fetcher => sub { return { status => 200, content_type => 'text/html', body => '<html>no</html>', raw => '<html>no</html>' } },
);
is($not_pdf->{found}, 0, 'a non-PDF URL is not a filament sheet');
is_deeply($not_pdf->{tried}, ['filament_pdf'], 'non-PDF URL skips catalogs');

ProductLookup_reset();
my $pis = <<"PIS";
PolyFlexTM TPU95
Nozzle temperature                     210\x{02DA}C - 230\x{02DA}C
Bed temperature                        25\x{02DA}C - 60\x{02DA}C
Nozzle speed                       20mm/s \x{2013} 40mm/s
shore hardness of 95A
Density                 ASTM D792      1.20 \x{2013} 1.24 (g/cm3 at 21.5 \x{00B0}C)
PIS
my $pis_calls = 0;
my $spool = 'https://polymaker.com/Download_File/PIS/English/PolyFlex_TPU95_PIS_EN.pdf';
my $pis_hit = Comserv::Util::ProductLookup->lookup($c,
    barcode  => $spool,
    fetcher  => sub {
        my ($asked) = @_;
        $pis_calls++;
        return { status => 404, body => 'missing', raw => '' } if $asked eq $spool;
        return { status => 200, content_type => 'application/pdf', raw => "%PDF-1.4\n", body => "%PDF-1.4\n" };
    },
    pdf_text => sub { return $pis },
);
is($pis_hit->{found}, 1, 'dead spool link falls back to the current PIS');
is($pis_hit->{filament_type}, 'TPU', 'PIS type');
is($pis_hit->{name}, 'PolyFlex TPU95', 'PIS name ignores the TM mark');
like($pis_hit->{description}, qr/Nozzle 210-230C/, 'PIS nozzle uses the ring-above degree mark');
like($pis_hit->{description}, qr/Bed 25-60C/, 'PIS bed temperature');
like($pis_hit->{description}, qr/Speed 20-40mm\/s/, 'PIS speed uses an en dash');
like($pis_hit->{description}, qr/Density 1.20-1.24 g\/cm3/, 'PIS density range');
is($pis_hit->{density_g_cm3}, '1.220', 'STL grams use the midpoint density');
is($pis_hit->{source_url}, $spool, 'source stays the scanned link');
is($pis_hit->{fetched_url}, 'https://polymaker.com/wp-content/tech-docs/PolyFlex_TPU95_PIS_EN_V1.1.pdf', 'fetched the current sheet');
is($pis_calls, 2, '404 then the current sheet');

# --- Reviewer follow-ups (2026-12-09): peer re-check, sockaddr, cache key,
# fixed pdftotext path, vendor gate. No network, no fork.
{
    require HTTP::Response;
    require Socket;
    my $PL = 'Comserv::Util::ProductLookup';
    my $peer = sub {
        my ($v) = @_;
        my $r = HTTP::Response->new(200);
        $r->header('Client-Peer' => $v) if defined $v;
        return $PL->_peer_reason($r);
    };
    is($peer->('127.0.0.1:80'), 'ipv4_loopback', 'peer: loopback refused');
    is($peer->('10.1.2.3:443'), 'ipv4_private', 'peer: private refused');
    is($peer->('169.254.169.254:80'), 'ipv4_linklocal', 'peer: metadata address refused');
    is($peer->('::1:80'), 'ipv6_loopback', 'peer: ipv6 loopback refused');
    is($peer->('::ffff:127.0.0.1:80'), 'ipv4_loopback', 'peer: mapped loopback refused');
    is($peer->('93.184.216.34:443'), '', 'peer: public address allowed');
    is($peer->(undef), 'no_peer', 'peer: missing header refused');
    is($peer->('junk'), 'bad_peer', 'peer: unreadable header refused');

    my ($err, @ai) = Socket::getaddrinfo('127.0.0.1', undef, { socktype => Socket::SOCK_STREAM() });
    my ($v6, $bytes) = $PL->_sockaddr_parts($ai[0]{addr});
    is($v6, 0, 'sockaddr: ipv4 family');
    is(Socket::inet_ntop(Socket::AF_INET(), $bytes), '127.0.0.1', 'sockaddr: ipv4 address');
    ($v6, $bytes) = $PL->_sockaddr_parts(Socket::pack_sockaddr_in6(0, Socket::inet_pton(Socket::AF_INET6(), '2001:db8::1')));
    is($v6, 1, 'sockaddr: ipv6 family');
    is(Socket::inet_ntop(Socket::AF_INET6(), $bytes), '2001:db8::1', 'sockaddr: ipv6 address');
    is(scalar(() = $PL->_sockaddr_parts('abc')), 0, 'sockaddr: garbage gives nothing');

    # Two URLs whose digits are the same must not share a cache key.
    isnt($PL->_barcode_key('https://a.example/1234567890128.pdf'),
         $PL->_barcode_key('https://b.example/1234567890128.pdf'), 'URL keys differ');
    is($PL->_barcode_key('https://a.example/x.pdf'), 'https://a.example/x.pdf', 'URL keyed on the whole URL');

    like($PL->_pdftotext_bin, qr{\A(?:/usr/bin|/bin|/usr/local/bin)/pdftotext\z|\A\z}, 'pdftotext only from fixed dirs');

    my $other = "Acme Filament\nPETG\nNozzle temperature 230 C\nPolyFlex Zed\n";
    my $m = $PL->_map_filament_pdf($other, 'https://acme.example/x.pdf');
    is($m->{name}, 'PETG', 'non-Polymaker sheet: name falls back to the type');
    is($m->{brand}, '', 'non-Polymaker sheet: no brand guessed');
    is($PL->_alternate_pdf_url('https://acme.example/Download_File/x.pdf'), '', 'no alternate URL for other vendors');

    my ($pub_ok, $pub_why) = $PL->url_is_public('http://127.0.0.1/sheet.pdf');
    ok(!$pub_ok, 'url_is_public refuses loopback');
    is($pub_why, 'ipv4_loopback', 'url_is_public names loopback');
    ($pub_ok, $pub_why) = $PL->url_is_public('http://10.1.2.3:8080/x');
    ok(!$pub_ok, 'url_is_public refuses a non-web port');
    is($pub_why, 'bad_port', 'url_is_public names the port');
    ($pub_ok, $pub_why) = $PL->url_is_public('http://10.1.2.3/x');
    ok(!$pub_ok, 'url_is_public refuses a private address');
    is($pub_why, 'ipv4_private', 'url_is_public names private');
}

sub ProductLookup_reset {
    Comserv::Util::ProductLookup->reset_cache;
}

done_testing;
