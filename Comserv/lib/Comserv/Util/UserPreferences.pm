package Comserv::Util::UserPreferences;

use strict;
use warnings;
use JSON qw(encode_json);
use Comserv::Util::Logging;

# Known keys — extend as new per-user settings are added.
our %ALLOWED_KEYS = (
    'calendar.site_colors'    => 'object',
    'calendar.fixed_lane_pct' => 'number',
    'ui.theme_override'       => 'string',
    'ui.timezone'             => 'string',   # IANA TZ; display via AppTime
    'ui.language'             => 'string',   # display language (Comserv::Util::UserLanguage)
    'dev_server.saved_commands' => 'object',
    'calendar.visible_sites'  => 'array',    # subset of the user's SiteNames shown on the calendar
    'healthkitchen.meal_slots' => 'object',  # { sitename => [ slot ] } (HealthKitchen::MealSlots)
    # HH:MM 24-hour America/Vancouver, or 'off' to disable. Default for
    # Shanta is 05:15 (about 1.5 h before her average first start). Stored
    # in the existing user_preference table; no new column.
    'planning.agenda_email_time' => 'string',
);

sub new { bless {}, shift }

sub logging { Comserv::Util::Logging->instance }

sub _schema {
    my ($self, $c) = @_;
    my $schema;
    eval { $schema = $c->model('DBEncy')->schema };
    return $schema;
}

sub table_available {
    my ($self, $c) = @_;
    my $schema = $self->_schema($c) or return 0;
    eval { $schema->source('UserPreference')->name; 1 } or return 0;
}

sub validate_value {
    my ($self, $key, $value) = @_;
    return 0 unless exists $ALLOWED_KEYS{$key};

    if ($key eq 'calendar.site_colors') {
        return 0 unless ref $value eq 'HASH';
        for my $site (keys %$value) {
            return 0 if length($site) > 64;
            return 0 unless ($value->{$site} // '') =~ /^#[0-9A-Fa-f]{6}$/;
        }
        return 1;
    }

    if ($key eq 'calendar.visible_sites') {
        return 0 unless ref $value eq 'ARRAY' && @$value <= 100;
        for my $s (@$value) {
            return 0 unless defined $s && !ref $s && $s =~ /^[A-Za-z0-9_.\- ]{1,64}$/;
        }
        return 1;
    }

    if ($key eq 'healthkitchen.meal_slots') {
        require Comserv::Util::HealthKitchen::MealSlots;
        return Comserv::Util::HealthKitchen::MealSlots->valid_pref($value) ? 1 : 0;
    }
    if ($key eq 'calendar.fixed_lane_pct') {
        my $n = $value;
        $n = 0 + $n if defined $n;
        return defined $n && $n >= 8 && $n <= 45;
    }

    if ($key eq 'ui.theme_override') {
        return 1 if !defined $value || $value eq '';
        return $value =~ /^[a-zA-Z0-9_-]{1,64}$/;
    }

    if ($key eq 'ui.timezone') {
        return 1 if !defined $value || $value eq '';
        require Comserv::Util::AppTime;
        return Comserv::Util::AppTime->is_valid_tz($value) ? 1 : 0;
    }

    # Display language: any code TextTranslate knows, in any regional form.
    # 'fr-CA' / 'fr_CA' normalise to 'fr'; an unknown code ('xx') is rejected
    # rather than silently stored, because it would render nothing.
    # The shape check comes FIRST: normalize_lang() maps anything unusable to
    # 'en', so without it 'french' or 'fr2' would be accepted as English.
    if ($key eq 'ui.language') {
        return 1 if !defined $value || $value eq '';
        return 0 if ref $value;
        (my $code = $value) =~ s/^\s+|\s+$//g;   # "fr\n" is still the code fr
        return 0 unless $code =~ /^[a-zA-Z]{2}(?:[-_][a-zA-Z]{2,4})?$/;
        require Comserv::Util::TextTranslate;
        return Comserv::Util::TextTranslate->is_supported(
            Comserv::Util::TextTranslate->normalize_lang($code)) ? 1 : 0;
    }

    if ($key eq 'planning.agenda_email_time') {
        return 1 if !defined $value || $value eq '';
        return 0 if ref $value;
        (my $hm = $value) =~ s/^\s+|\s+$//g;
        return 1 if lc($hm) eq 'off';
        return $hm =~ /^(?:[01]?\d|2[0-3]):[0-5]\d$/ ? 1 : 0;
    }

    return 0;
}

sub get_all {
    my ($self, $c, $user_id) = @_;
    return {} unless $user_id;

    if (my $cached = $c->stash->{_user_prefs_cache}) {
        return $cached->{prefs} if ($cached->{uid} // '') eq $user_id;
    }

    my %prefs;
    return \%prefs unless $self->table_available($c);

    eval {
        my $schema = $self->_schema($c) or die "no schema\n";
        my $rs = $schema->resultset('UserPreference')->search(
            { user_id => $user_id },
            { order_by => 'pref_key' },
        );
        while (my $row = $rs->next) {
            $prefs{ $row->pref_key } = $row->decoded_value;
        }
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
            'get_all', "Could not load user preferences: $@");
    }

    $c->stash->{_user_prefs_cache} = { uid => $user_id, prefs => \%prefs };
    return \%prefs;
}

sub get {
    my ($self, $c, $user_id, $key) = @_;
    return unless $user_id && $key && exists $ALLOWED_KEYS{$key};
    my $all = $self->get_all($c, $user_id);
    return $all->{$key};
}

sub set_many {
    my ($self, $c, $user_id, $incoming) = @_;
    return { ok => 0, error => 'Login required' } unless $user_id;
    return { ok => 0, error => 'Invalid payload' }
        unless $incoming && ref $incoming eq 'HASH' && keys %$incoming;

    return { ok => 0, error => 'Preferences table not available — run schema compare' }
        unless $self->table_available($c);

    my @errors;
    my $schema = $self->_schema($c);
    my $rs     = $schema->resultset('UserPreference');

    eval {
        for my $key (sort keys %$incoming) {
            unless (exists $ALLOWED_KEYS{$key}) {
                push @errors, "Unknown preference: $key";
                next;
            }
            my $val = $incoming->{$key};

            if ($key eq 'ui.theme_override' && (!defined $val || $val eq '')) {
                $rs->search({ user_id => $user_id, pref_key => $key })->delete;
                next;
            }

            if ($key eq 'ui.timezone' && (!defined $val || $val eq '')) {
                $rs->search({ user_id => $user_id, pref_key => $key })->delete;
                next;
            }

            # Empty ui.language = "use the catalog language" -> drop the row so a
            # later catalog_language change is picked up with no stale preference.
            if ($key eq 'ui.language') {
                if (!defined $val || $val eq '') {
                    $rs->search({ user_id => $user_id, pref_key => $key })->delete;
                    next;
                }
                # Store the canonical code, never 'fr-CA'.
                $val = Comserv::Util::TextTranslate->normalize_lang($val);
            }

            if ($key eq 'calendar.site_colors' && ref $val eq 'HASH' && !keys %$val) {
                $rs->search({ user_id => $user_id, pref_key => $key })->delete;
                next;
            }

            unless ($self->validate_value($key, $val)) {
                push @errors, "Invalid value for $key";
                next;
            }

            if ($key eq 'ui.theme_override') {
                my $themes = eval { $c->model('ThemeConfig')->get_all_themes($c) } || {};
                unless ($val eq 'default' || (ref $themes eq 'HASH' && exists $themes->{$val})) {
                    push @errors, "Unknown theme: $val";
                    next;
                }
            }

            my $row = $rs->find_or_create({ user_id => $user_id, pref_key => $key });
            $row->set_encoded_value($val);
            $row->update;
        }
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
            'set_many', "Failed saving user preferences: $@");
        return { ok => 0, error => 'Save failed' };
    }

    delete $c->stash->{_user_prefs_cache};
    my $prefs = $self->get_all($c, $user_id);

    return {
        ok     => @errors ? 0 : 1,
        prefs  => $prefs,
        errors => \@errors,
        ( @errors ? (error => join('; ', @errors)) : () ),
    };
}

1;