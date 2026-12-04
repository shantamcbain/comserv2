package FakeAppSecretsDbh;
# In-memory stand-in for the ency app_secrets table (todo #2856 tests).
# Understands only the SQL that Comserv::Util::AppSecret issues.
use strict;
use warnings;

sub new { bless { store => {}, meta => {}, writes => [], sql => [] }, shift }
sub prepare { my ($s, $sql) = @_; push @{ $s->{sql} }, $sql; FakeAppSecretsSth->new($s, $sql) }
sub do { 1 }
sub ping { 1 }

package FakeAppSecretsSth;
sub new { my ($c, $db, $sql) = @_; bless { db => $db, sql => $sql, rows => [] }, $c }
sub finish { 1 }
sub fetchrow_array { my $s = shift; my $r = shift @{ $s->{rows} } or return; @$r }
sub execute {
    my ($s, @b) = @_;
    my $db = $s->{db};
    my $st = $db->{store};
    my $sql = $s->{sql};
    if ($sql =~ /^\s*INSERT/i) {
        my ($k, $v, $d, $who) = @b;
        $st->{$k} = $v;
        $db->{meta}{$k} = { by => $who, desc => $d };
        push @{ $db->{writes} }, [$k, $who];
        return 1;
    }
    if ($sql =~ /^\s*UPDATE/i) {
        my ($v, $who, $k, $old) = @b;
        return '0E0' unless exists $st->{$k} && $st->{$k} eq $old;
        $st->{$k} = $v;
        $db->{meta}{$k}{by} = $who;
        push @{ $db->{writes} }, [$k, $who];
        return 1;
    }
    if ($sql =~ /LIKE 'ENC:%'/) {
        my @keys = @b ? @b : sort keys %$st;
        my %want = map { $_ => 1 } @keys;
        $s->{rows} = [ map { [$_, ($st->{$_} =~ /^ENC:/ ? 1 : 0), length($st->{$_}), '2026-11-30 08:00:00', $db->{meta}{$_}{by}] }
                       grep { $want{$_} && exists $st->{$_} } sort keys %$st ];
        return 1;
    }
    if ($sql =~ /SELECT secret_value FROM app_secrets WHERE secret_key = \?/) {
        $s->{rows} = exists $st->{$b[0]} ? [[ $st->{$b[0]} ]] : [];
        return 1;
    }
    if ($sql =~ /SELECT secret_key, secret_value FROM app_secrets WHERE secret_key IN/) {
        my %want = map { $_ => 1 } @b;
        $s->{rows} = [ map { [$_, $st->{$_}] } grep { $want{$_} } sort keys %$st ];
        return 1;
    }
    die "FakeAppSecretsDbh: unexpected SQL: $sql\n";
}

package FakeAppSecretsC;
# Minimal Catalyst $c: model('DBEncy')->storage->dbh
sub new { my ($c, $dbh) = @_; bless { dbh => $dbh }, $c }
sub model { $_[1] eq 'DBEncy' ? $_[0] : undef }
sub storage { $_[0] }
sub dbh { $_[0]{dbh} }

1;
