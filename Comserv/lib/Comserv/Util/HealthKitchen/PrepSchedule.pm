package Comserv::Util::HealthKitchen::PrepSchedule;
use strict;
use warnings;

# Pure. When a recipe cannot be finished inside its eat slot, this says when
# the make-record belongs. Overnight work is the previous evening, so day 1 of
# a plan still has a place to start it. No database, no writes.

our $OVERNIGHT_AT = '21:00';
our $MIN_LEAD     = 15;      # shorter work stays inside the eat slot
our $MAX_LEAD     = 180;

sub shift_date {
    my ( $class, $ymd, $days ) = @_;
    return undef unless defined $ymd && $ymd =~ /\A(\d{4})-(\d{2})-(\d{2})\z/;
    $days = int( $days // 0 );
    require Time::Local;
    my $t = Time::Local::timegm( 0, 0, 12, $3, $2 - 1, $1 ) + $days * 86400;
    my @g = gmtime($t);
    return sprintf '%04d-%02d-%02d', $g[5] + 1900, $g[4] + 1, $g[3];
}

# (HH:MM, day_delta). day_delta is negative when the result is the day before.
sub add_hm {
    my ( $class, $hm, $delta ) = @_;
    return ( '00:00', 0 ) unless defined $hm && $hm =~ /\A(\d{2}):(\d{2})\z/;
    my $t     = $1 * 60 + $2 + int( $delta // 0 );
    my $shift = 0;
    while ( $t < 0 )    { $t += 1440; $shift-- }
    while ( $t >= 1440 ) { $t -= 1440; $shift++ }
    return ( sprintf( '%02d:%02d', int( $t / 60 ), $t % 60 ), $shift );
}

sub spec_from_text {
    my ( $class, $text ) = @_;
    $text = defined $text ? substr( $text, 0, 4000 ) : '';
    return undef unless length $text;
    if ( $text =~ /overnight|night before|previous evening/i ) {
        return { kind => 'overnight', minutes => 20, label => 'Make the previous evening' };
    }
    my $mins = 0;
    $mins += $1 while $text =~ /(\d+)\s*min(?:ute)?s?\b/ig;
    $mins = $MAX_LEAD if $mins > $MAX_LEAD;
    return undef if $mins < $MIN_LEAD;
    return { kind => 'lead', minutes => $mins, label => "Start $mins min before" };
}

sub spec_for_template {
    my ( $class, $t ) = @_;
    return undef unless ref $t eq 'HASH';
    return $class->spec_from_text(
        join ' ', grep { defined && length } $t->{name}, $t->{desc}, $t->{description}, $t->{steps}, $t->{instructions}
    );
}

# { date, start, end, kind, minutes, label, note } or undef.
# note is the eat-slot sentence: where the make-record lives, not this slot.
sub place {
    my ( $class, $spec, $eat_date, $eat_start ) = @_;
    return undef unless ref $spec eq 'HASH';
    return undef unless defined $eat_date && $eat_date =~ /\A\d{4}-\d{2}-\d{2}\z/;
    return undef unless defined $eat_start && $eat_start =~ /\A(?:[01]\d|2[0-3]):[0-5]\d\z/;
    if ( ( $spec->{kind} // '' ) eq 'overnight' ) {
        my $mins = $spec->{minutes} || 20;
        my ($end) = $class->add_hm( $OVERNIGHT_AT, $mins );
        my $date = $class->shift_date( $eat_date, -1 ) or return undef;
        return {
            date => $date, start => $OVERNIGHT_AT, end => $end,
            kind => 'overnight', minutes => $mins,
            label => $spec->{label} || 'Make the previous evening',
            note  => "Make the previous evening ($date $OVERNIGHT_AT). This slot is for eating, not starting it.",
        };
    }
    return undef unless ( $spec->{kind} // '' ) eq 'lead';
    my $mins = int( $spec->{minutes} || 0 );
    return undef if $mins < $MIN_LEAD;
    my ( $start, $shift ) = $class->add_hm( $eat_start, -$mins );
    my $date = $class->shift_date( $eat_date, $shift ) or return undef;
    my ($end) = $shift == 0 ? $eat_start : ( $class->add_hm( $start, $mins ) )[0];
    $end = '23:59' if $end le $start;
    my $note = $date eq $eat_date
        ? "Start at $start ($mins min before this slot)."
        : "Start the previous evening ($date $start). This slot is for eating, not starting it.";
    return {
        date => $date, start => $start, end => $end,
        kind => 'lead', minutes => $mins,
        label => $spec->{label} || "Start $mins min before",
        note => $note,
    };
}

sub note_tag {
    my ( $class, $eat_date, $slot ) = @_;
    return '' unless defined $eat_date && $eat_date =~ /\A\d{4}-\d{2}-\d{2}\z/;
    $slot = 'meal' unless defined $slot && $slot =~ /\A[a-z]{1,12}\z/;
    return "hk_prep_for:$eat_date:$slot";
}

1;
