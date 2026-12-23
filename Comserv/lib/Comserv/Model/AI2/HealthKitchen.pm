package Comserv::Model::AI2::HealthKitchen;
# Chat with AI -> meal log (todo #3031).
#
# "I had a coffee", "I ate breakfast at Denny's", "just had my morning drink" are
# statements about food that is already eaten, so they are not questions to answer
# in prose: they are a meal event. This turns the sentence into a call to the SAME
# writer the Done button uses (MealLog->log_meal), so the consumption log and the
# stock deduction behave identically whether the user clicked or spoke.
#
# Voice needs nothing extra: the transcript arrives as the prompt text.
#
# Out-of-home wording ("at a restaurant", "takeout", "at Denny's", "ordered") sets
# consume=0: the meal is logged and stock is left alone, because those ingredients
# never came out of this kitchen.
use strict;
use warnings;
use utf8;
use Comserv::Util::AppTime;

# Places / phrases that mean the food did not come from the user's kitchen.
our @OUT_HOME = (
    qr/\b(?:at|from)\s+(?:a\s+|the\s+)?(?:restaurant|cafe|caf[eé]|diner|coffee\s+shop|
        pub|bar|food\s+court|hotel|airport|food\s+truck)\b/ix,
    qr/\b(?:restaurant|cafe|caf[eé]|diner|takeout|take-out|take\s*away|delivery|
        drive[-\s]?thru|ordered|bought|someone\s+else\s+cooked|eating\s+out|ate\s+out)\b/ix,
    # "lunch out", "dinner out", "coffee out"
    qr/\b(?:breakfast|lunch|dinner|supper|meal|coffee|tea)\s+out\b/ix,
    qr/\b(?:denny'?s|mcdonald'?s|tim\s+horton'?s|starbucks|subway|wendy'?s|a\s+&?\s*w|
        burger\s+king|kfc|pizza\s+hut|dairy\s+queen)\b/ix,
);

sub _now_min {
    my ( $class, $c ) = @_;
    my ( $h, $m ) = split / /, Comserv::Util::AppTime->app_strftime('%H %M');
    return $h * 60 + $m;
}

sub _min_to_hm {
    my ( $class, $m ) = @_;
    $m += 0;
    return sprintf( '%02d:%02d', int( $m / 60 ) % 24, $m % 60 );
}

sub _hm_to_min {
    my ( $class, $hm ) = @_;
    return undef unless defined $hm && $hm =~ /\A(\d{1,2}):(\d{2})\z/;
    return $1 * 60 + $2;
}

sub is_out_of_home {
    my ( $class, $prompt ) = @_;
    return 0 unless defined $prompt;
    # "at home" / "from home" are explicitly NOT out.
    my $p = $prompt;
    $p =~ s/\b(?:at|from)\s+(?:my\s+|our\s+|the\s+)?home\b/ /gi;
    for my $re (@OUT_HOME) {
        return 1 if $p =~ $re;
    }
    return 0;
}

sub _near {
    my ( $class, $slots, $target ) = @_;
    my ($best) = sort {
        abs( ( $class->_hm_to_min( $a->{start} ) // 0 ) - $target )
            <=> abs( ( $class->_hm_to_min( $b->{start} ) // 0 ) - $target )
    } @$slots;
    return $best;
}

# Pick the slot the sentence is about.
sub _pick_slot {
    my ( $class, $slots, $prompt, $now ) = @_;
    my $lp = lc( $prompt // '' );
    my %by = map { ( $_->{key} // '' ) => $_ } @$slots;
    my @drink = grep { ( $_->{kind} // '' ) eq 'drink' } @$slots;
    my @meal  = grep { ( $_->{kind} // '' ) eq 'meal' } @$slots;

    return $by{morning_beverage} || $drink[0]
        if $lp =~ /\bmorning\s+(?:beverage|drink)\b|\bfirst\s+drink\b|\bwake[-\s]?up\s+drink\b/;

    if ( $lp =~ /\b(?:coffee|espresso|latte|cappuccino)\b/ ) {
        # The next coffee slot that is still open today.
        my ($open) = grep { !$_->{done} } grep { ( $_->{key} // '' ) =~ /coffee/ } @drink;
        return $open || $by{coffee_1} || $drink[0];
    }
    return $by{morning_beverage} || $drink[0]
        if $lp =~ /\b(?:tea|water|juice|smoothie|drink|beverage)\b/;

    return $by{breakfast} || _first(\@meal)
        if $lp =~ /\b(?:breakfast|brunch)\b/;
    return $by{supper} || $meal[-1]
        if $lp =~ /\b(?:dinner|supper)\b/;
    return $class->_near( \@meal, 12 * 60 ) || $meal[0]
        if $lp =~ /\blunch\b/;
    return $class->_near( $slots, $now || 0 );
}

sub _first { my ($a) = @_; return $a && @$a ? $a->[0] : undef }

# What to call the food when the slot has no recipe of its own.
sub _food_name {
    my ( $class, $prompt, $slot ) = @_;
    my $p = $prompt // '';
    $p =~ s/^\s+|\s+$//g;
    $p =~ s/^(?:please\s+)?(?:can\s+you\s+)?(?:log|record|note|track|add)\s+//i;
    $p =~ s/^(?:i|we)\s+(?:just\s+|already\s+)?(?:had|ate|drank|finished|am\s+having|'m\s+having)\s+//i;
    $p =~ s/^(?:just|already)\s+(?:had|ate|drank|finished)\s+//i;
    $p =~ s/^(?:a|an|my|some|the)\s+//i;
    $p =~ s/\s+(?:at|from)\s+.+$//i;      # drop the place
    $p =~ s/\s+for\s+(?:breakfast|lunch|dinner|supper)$//i;
    $p =~ s/[.?!\s]+$//;
    return $slot->{label} if !length $p;
    return substr( $p, 0, 120 );
}

# Where the user said they ate, when they said it.
sub _place {
    my ( $class, $prompt ) = @_;
    return undef unless defined $prompt;
    return $1 if $prompt =~ /\b(?:at|from)\s+((?:the\s+|a\s+)?[A-Z][\w'&.\- ]{1,60})/;
    return $1 if $prompt =~ /\b(?:at|from)\s+(?:the\s+|a\s+)?([\w'&.\- ]{2,60})/;
    return 'out';
}

# Returns { ok, already, reply, slot, deducted, skipped }.
# $prompt is the user's sentence; anything the model wanted to say is irrelevant here.
sub handle {
    my ( $class, $c, $prompt ) = @_;
    require Comserv::Util::HealthKitchen::MealSlots;
    require Comserv::Util::HealthKitchen::MealLog;
    require Comserv::Util::AppTime;

    my $date = eval { Comserv::Util::AppTime->today_ymd_for($c) };
    return { ok => 0, reply => "I could not work out today's date." } unless $date;

    my $day = eval { Comserv::Util::HealthKitchen::MealSlots->day( $c, $date ) } || {};
    my @slots = grep { ref $_ eq 'HASH' && ( $_->{kind} // '' ) =~ /\A(?:meal|drink)\z/ }
        @{ $day->{slots} || [] };
    return { ok => 0, reply => 'I could not read your meal slots for today.' } unless @slots;

    my $out_home = $class->is_out_of_home($prompt);
    my $now      = $class->_now_min($c);
    my $slot     = $class->_pick_slot( \@slots, $prompt, $now )
        or return { ok => 0, reply => 'I could not tell which meal that was.' };

    my $name  = $class->_food_name( $prompt, $slot );
    my $place = $out_home ? $class->_place($prompt) : undef;

    my $res = eval {
        Comserv::Util::HealthKitchen::MealLog->log_meal(
            $c,
            {
                slot      => $slot->{key},
                consume   => ( $out_home ? 0 : 1 ),
                food_name => $name,
                location  => $place,
            }
        );
    };
    if ( my $err = $@ ) {
        require Comserv::Util::Logging;
        Comserv::Util::Logging->instance->log_with_details( $c, 'error', __FILE__, __LINE__,
            'chat_meal', "log_meal died: $err" );
        return { ok => 0, reply => 'Could not log that meal just now.' };
    }
    return { ok => 0, reply => ( $res->{error} || 'Could not log that meal just now.' ) }
        unless $res && $res->{ok};

    my $label = $slot->{label} || $slot->{key};
    if ( $res->{already} ) {
        return {
            ok      => 1,
            already => 1,
            slot    => $slot->{key},
            reply   => "You already logged $label today, so I left it alone."
                . ' Nothing was deducted twice.',
        };
    }

    my $reply = "Logged $label";
    if ($out_home) {
        $reply .= " at $place" if $place && $place ne 'out';
        $reply .= ' as eaten out - no ingredients were deducted from stock.';
    }
    else {
        $reply .= '.';
    }

    my @ded = @{ $res->{deducted} || [] };
    if (@ded) {
        $reply .= ' Deducted: '
            . join( ', ',
            map { $_->{name} . ( defined $_->{qty} ? ' ' . $_->{qty} . ( $_->{unit} ? ' ' . $_->{unit} : '' ) : '' ) }
                @ded )
            . '.';
    }
    elsif ( !$out_home ) {
        my @skip = @{ $res->{skipped} || [] };
        $reply .= @skip
            ? ' Nothing came out of stock: '
                . join( '; ', map { $_->{name} . ' (' . ( $_->{reason} || 'not tracked' ) . ')' } @skip ) . '.'
            : ' No ingredients to deduct for that slot.';
    }

    return {
        ok       => 1,
        already  => 0,
        slot     => $slot->{key},
        deducted => \@ded,
        reply    => $reply,
    };
}

1;
