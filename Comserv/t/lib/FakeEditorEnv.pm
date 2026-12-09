package FakeEditorEnv;
# AF-11 test fixtures: an in-memory Page table and a fake Catalyst context, so the
# REAL Pages / Newsletter / PageCreate / EditorTools code runs with no database.
use strict;
use warnings;
use File::Temp qw(tempdir);
use File::Spec;

{
    package FakeEditorEnv::Row;
    our $AUTOLOAD;
    my $ID = 100;
    sub new { my ($c, %a) = @_; $a{id} //= ++$ID; $a{updated_at} //= '2026-12-01 10:00:00'; bless { %a }, $c }
    sub AUTOLOAD { my $s = shift; (my $n = $AUTOLOAD) =~ s/.*:://; return if $n eq 'DESTROY'; $s->{$n} = shift if @_; return $s->{$n} }
    sub can { my ($s, $n) = @_; return exists $s->{$n} ? sub { $_[0]{$n} } : UNIVERSAL::can($s, $n) }
    sub update { my ($s, $h) = @_; @$s{keys %$h} = values %$h; $s }
    sub get_column { $_[0]{ $_[1] } }
}
{
    package FakeEditorEnv::RS;
    sub new { my ($c, $rows, $db, $name) = @_; bless { rows => $rows, db => $db, name => $name, i => 0 }, $c }
    sub _match {
        my ($row, $cond) = @_;
        return 1 unless ref $cond eq 'HASH';
        for my $k (keys %$cond) {
            next if $k =~ /^-/;                       # -or etc: not modelled, accept
            next if $k =~ /\./;                       # joins: not modelled
            my $v = $cond->{$k};
            my $have = $row->{$k};
            if (ref $v eq 'HASH' && $v->{-in})   { return 0 unless defined $have && grep { $_ eq $have } @{ $v->{-in} }; next }
            if (ref $v)                          { next }
            return 0 unless defined $have && "$have" eq "$v";
        }
        return 1;
    }
    sub search { my ($s, $cond) = @_; FakeEditorEnv::RS->new([ grep { _match($_, $cond) } @{ $s->{rows} } ], $s->{db}, $s->{name}) }
    sub next   { my $s = shift; return $s->{rows}[ $s->{i}++ ] }
    sub single { $_[0]{rows}[0] }
    sub first  { $_[0]{rows}[0] }
    sub all    { @{ $_[0]{rows} } }
    sub count  { scalar @{ $_[0]{rows} } }
    sub find   { my ($s, $id) = @_; (grep { defined $_->{id} && $_->{id} eq $id } @{ $s->{db}{ $s->{name} } })[0] }
    sub create {
        my ($s, $h) = @_;
        die "duplicate page\n" if $s->{name} eq 'Page' && grep { $_->{sitename} eq $h->{sitename} && $_->{page_code} eq $h->{page_code} } @{ $s->{db}{Page} };
        my $r = FakeEditorEnv::Row->new(%$h);
        push @{ $s->{db}{ $s->{name} } }, $r;
        push @{ $s->{db}{_created} }, $r;
        return $r;
    }
}
{
    package FakeEditorEnv::DB;
    sub new { bless { Page => [], _created => [] }, shift }
    sub resultset { my ($s, $n) = @_; $s->{$n} ||= []; FakeEditorEnv::RS->new($s->{$n}, $s, $n) }
}
{
    package FakeEditorEnv::Req;
    sub new { bless { params => {} }, shift }
    sub method { 'POST' } sub params { $_[0]{params} } sub param { $_[0]{params}{ $_[1] } }
    sub base { 'https://test.example/' } sub address { '203.0.113.9' }
}
{
    package FakeEditorEnv::Res;
    sub new { bless {}, shift }
    sub redirect { $_[0]{redirect} = $_[1] if @_ > 1; $_[0]{redirect} }
    sub status { 200 } sub body { } sub content_type { }
}
{
    package FakeEditorEnv::C;
    sub new {
        my ($c, %a) = @_;
        my $root = $a{root} || File::Temp::tempdir(CLEANUP => 1);
        bless { session => $a{session} || {}, stash => { SiteName => ($a{site} // 'CSC') },
                db => $a{db} || FakeEditorEnv::DB->new, req => FakeEditorEnv::Req->new,
                controllers => $a{controllers} || {}, root => $root }, $c;
    }
    sub session { $_[0]{session} } sub stash { $_[0]{stash} } sub req { $_[0]{req} } sub request { $_[0]{req} }
    sub flash { $_[0]{flash} ||= {} }
    sub res { $_[0]{res} ||= FakeEditorEnv::Res->new } sub response { $_[0]->res }
    sub uri_for { my $s = shift; return join '/', map { s{^/}{}r } @_ }
    sub view { 'View::TT' } sub forward { my ($s, @a) = @_; push @{ $s->{forwarded} }, \@a; 1 }
    sub model { my ($s, $n) = @_; return $s->{db} if $n eq 'DBEncy'; die "no model $n\n" }
    sub controller { my ($s, $n) = @_; return $s->{controllers}{$n} || die "no controller $n\n" }
    sub path_to { my $s = shift; File::Spec->catfile($s->{root}, @_) }
    sub db { $_[0]{db} }
}

# A logged-in context for $site. %roles maps site name => [roles].
sub ctx {
    my (%a) = @_;
    require Comserv::Controller::Pages; require Comserv::Controller::Newsletter; require Comserv::Util::Logging;
    my $log = Comserv::Util::Logging->instance;
    my %ctl = (
        Pages      => bless({ logging => $log }, 'Comserv::Controller::Pages'),
        Newsletter => bless({ logging => $log }, 'Comserv::Controller::Newsletter'),
    );
    my $c = FakeEditorEnv::C->new(
        site => $a{site} // 'CSC', db => $a{db}, controllers => \%ctl,
        session => $a{guest} ? {} : { username => $a{username} // 'ed', user_id => $a{user_id} // 77,
                                      roles => $a{session_roles} // ['user'], SiteName => $a{site} // 'CSC', site_id => 5 },
    );
    $c->{roles_by_site} = $a{roles} || {};
    return $c;
}

sub install_lookup {
    no warnings 'once';
    require Comserv::Util::AI::EditorAccess;
    $Comserv::Util::AI::EditorAccess::ROLE_LOOKUP = sub { my ($c, $site) = @_; return $c->{roles_by_site}{$site} || [] };
}

sub page {
    my (%a) = @_;
    return FakeEditorEnv::Row->new(
        sitename => 'CSC', menu => 'main', status => 'active', roles => 'public', share_with => '',
        description => '', keywords => '', body => '<p>x</p>', created_by => 'x', %a,
    );
}

1;
