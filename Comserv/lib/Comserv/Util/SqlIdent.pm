package Comserv::Util::SqlIdent;

use strict;
use warnings;

=head1 NAME

Comserv::Util::SqlIdent - single gate for SQL identifiers taken from a request

=head1 DESCRIPTION

This is the single place identifiers from a request may pass through; every DDL
builder in the app must call it before interpolating a table, column, index or
constraint name into a SQL string.

=head2 check

    my $safe = Comserv::Util::SqlIdent::check($name);

Returns C<$name> when it is a plain MySQL identifier, a one-level qualified name
(C<db.table>) or a comma-separated list of the above (C<pk_a, pk_b>), otherwise
returns undef. Backticks, spaces, quotes, newlines, C<#>, C<-->, C<;> and every
non-ASCII byte are rejected by construction. Each dot-separated component is
capped at 64 characters.

=head2 check_column_def

    my $safe = Comserv::Util::SqlIdent::check_column_def($name);

Forbids C<'> because a column name used in an ADD/MODIFY COLUMN clause is
immediately followed by a type/default that the name must not be able to break
out of.

=head2 quote_value

    my $sql_literal = Comserv::Util::SqlIdent::quote_value($dbh, $value);

Quotes a value (e.g. a column default) through the database handle, so it can
never terminate the surrounding SQL string. Undef becomes the empty string.

=head2 sql_literal

    my $expr = Comserv::Util::SqlIdent::sql_literal($dbh, $value);

Like C<quote_value>, but lets a small whitelist of SQL expressions through
unquoted (C<CURRENT_TIMESTAMP>, C<NOW()>, C<CURRENT_DATE>, C<CURRENT_TIME>,
C<NULL>). The string form C<\\'CURRENT_TIMESTAMP'> is normalised to
C<CURRENT_TIMESTAMP> first.

=cut

my $IDENT_RE = qr/\A[A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)?\z/;

sub check {
    my ($name) = @_;

    return undef unless defined $name;
    return undef if ref $name;
    return undef if $name eq '';

    # A caller may pass a comma-separated column list; whitespace after a comma is
    # tolerated, everything else must be an exact identifier.
    (my $flat = $name) =~ s/,\s+/,/g;

    for my $part (split /,/, $flat, -1) {
        return undef unless $part =~ $IDENT_RE;
        for my $component (split /\./, $part, -1) {
            return undef if length($component) > 64;
        }
    }

    return $name;
}

sub check_column_def {
    my ($name) = @_;

    my $safe = check($name);
    return undef unless defined $safe;
    return undef if $safe =~ /'/;    # a column name must not start a string literal

    return $safe;
}

sub quote_value {
    my ($dbh, $value) = @_;

    $value = '' unless defined $value;
    return $dbh->quote($value);
}

sub sql_literal {
    my ($dbh, $value) = @_;

    $value = '' unless defined $value;

    my $bare = $value;
    if ($bare =~ /\A\\?'(CURRENT_TIMESTAMP|CURRENT_DATE|CURRENT_TIME)'\z/i) {
        $bare = $1;
    }

    if ($bare =~ /\A(?:CURRENT_TIMESTAMP|CURRENT_DATE|CURRENT_TIME|NULL)\z/i) {
        return uc($bare);
    }
    return 'NOW()' if $bare =~ /\ANOW\(\)\z/i;

    return quote_value($dbh, $value);
}

1;
