package Comserv::Util::DailyAgenda;

# Daily agenda grouping + email for My day data.
# Groups CalendarFeed::my_day_items into:
#   1. personal and HealthKitchen items
#   2. open blocking / priority work, grouped by worktree or project (max 4)
#   3. data entry (priority 6-7)
# The same structure is attached to GET /api/planning/my_day as `agenda`.
#
# Scheduling: maybe_run() is called from the health-primary hardware monitor
# tick (/admin/hardware_monitor/run, every 5 minutes; in production that is the
# comserv2-web-prod container on :5000) and from script/send_daily_agenda.pl
# --if-due (workstation cron fallback). It sends only inside a 90-minute window
# after the per-user send time (default 05:15 America/Vancouver) and only once
# per user per PT day. The sent-today marker lives in user_preferences (shared
# by every host on the same ENCY DB) plus a best-effort state file.

use strict;
use warnings;
use HTML::Entities qw(encode_entities);
use File::Path qw(make_path);
use File::Spec;
use Fcntl qw(O_CREAT O_EXCL O_WRONLY);
use DateTime;
use JSON qw(encode_json);

use Comserv::Util::Logging;
use constant DEFAULT_SEND_HM     => '05:15';
use constant DEFAULT_TZ          => 'America/Vancouver';
use constant SEND_WINDOW_MIN     => 90;
use constant MAX_WORK_GROUPS     => 4;
use constant DEFAULT_USERNAME    => 'shanta';
use constant DEFAULT_EMAIL       => 'shanta@computersystemconsulting.ca';
use constant PREF_SEND_TIME      => 'planning.agenda_email_time';

my $STATE_DIR = ($ENV{HOME} && $ENV{HOME} ne '/' ? $ENV{HOME} : '/home/shanta')
              . '/.comserv/state/daily_agenda';

sub default_send_hm { DEFAULT_SEND_HM }
sub max_work_groups { MAX_WORK_GROUPS }
sub send_window_min { SEND_WINDOW_MIN }
sub pref_key        { PREF_SEND_TIME }
sub state_dir       { $STATE_DIR }

# ---- classification --------------------------------------------------------

sub is_personal_or_hk {
    my ($class, $h) = @_;
    return 0 unless $h && ref $h eq 'HASH';
    return 1 if $h->{is_personal};
    return 1 if $h->{hk_slot};
    return 0;
}

sub is_data_entry_item {
    my ($class, $h) = @_;
    return 0 unless $h && ref $h eq 'HASH';
    my $p = $h->{priority};
    return 0 unless defined $p && $p ne '';
    $p = 0 + $p;
    return ($p >= 6 && $p <= 7) ? 1 : 0;
}

# Open blocking or priority work (P1-P5, or unset/0, or is_blocking).
# Data-entry and personal items are classified first and never reach here.
sub is_work_item {
    my ($class, $h) = @_;
    return 0 unless $h && ref $h eq 'HASH';
    return 1 if $h->{is_blocking};
    my $p = $h->{priority};
    return 1 if !defined $p || $p eq '';
    return (0 + $p) <= 5 ? 1 : 0;
}

sub group_key {
    my ($class, $h) = @_;
    return 'other' unless $h && ref $h eq 'HASH';
    my $wt = $h->{worktree};
    return _slug($wt) if defined $wt && length $wt;
    my $pn = $h->{project_name};
    return 'project:' . _slug($pn) if defined $pn && length $pn;
    my $pid = $h->{project_id};
    return "project_id:$pid" if defined $pid && "$pid" =~ /^\d+$/ && $pid > 0;
    return 'other';
}

sub group_label {
    my ($class, $h, $key) = @_;
    return $h->{worktree}     if $h && $h->{worktree};
    return $h->{project_name} if $h && $h->{project_name};
    return 'Other work'       if !$key || $key eq 'other';
    $key =~ s/^project://;
    $key =~ s/^project_id:/Project /;
    return $key;
}

sub _slug {
    my ($s) = @_;
    $s = '' unless defined $s;
    $s = lc $s;
    $s =~ s/^\s+|\s+$//g;
    $s =~ s/\s+/_/g;
    return $s;
}

# ---- worktree map ----------------------------------------------------------

sub project_worktree_map {
    my ($class) = @_;
    my %map;
    my $cfg = eval {
        require Comserv::Util::Git;
        Comserv::Util::Git->_worktree_config();
    } || {};
    my $branches = (ref $cfg eq 'HASH' && ref $cfg->{branches} eq 'HASH')
        ? $cfg->{branches} : {};
    for my $name (keys %$branches) {
        my $b = $branches->{$name} || {};
        my $pid = $b->{project_id};
        next unless defined $pid && "$pid" =~ /^\d+$/ && $pid > 0;
        $map{0 + $pid} = $b->{label} || $name;
    }
    return \%map;
}

sub worktree_for_project {
    my ($class, $project_id, $map, $schema) = @_;
    return unless defined $project_id && "$project_id" =~ /^\d+$/ && $project_id > 0;
    $map ||= $class->project_worktree_map;
    my $pid = 0 + $project_id;
    my $guard = 0;
    while ($pid && $guard++ < 12) {
        return $map->{$pid} if $map->{$pid};
        last unless $schema;
        my $row = eval { $schema->resultset('Project')->find($pid) } or last;
        my $parent = eval { $row->get_column('parent_id') };
        last unless defined $parent && "$parent" =~ /^\d+$/ && $parent > 0 && $parent != $pid;
        $pid = 0 + $parent;
    }
    return;
}

sub enrich_items {
    my ($class, $items, %opts) = @_;
    return [] unless $items && ref $items eq 'ARRAY';
    my $map = $opts{worktree_map} || $class->project_worktree_map;
    for my $it (@$items) {
        next unless $it && ref $it eq 'HASH';
        next if defined $it->{worktree} && length $it->{worktree};
        my $wt = $class->worktree_for_project($it->{project_id}, $map, $opts{schema});
        $it->{worktree} = $wt if defined $wt && length $wt;
    }
    return $items;
}

# ---- grouping --------------------------------------------------------------

sub build {
    my ($class, $items, %opts) = @_;
    $items = [] unless $items && ref $items eq 'ARRAY';
    $class->enrich_items($items, %opts) unless $opts{no_enrich};

    my $full = $opts{full} ? 1 : 0;
    my (@personal, @data_entry, @work, @other);
    for my $it (@$items) {
        next unless $it && ref $it eq 'HASH';
        if ($class->is_personal_or_hk($it)) {
            push @personal, $it;
        }
        elsif ($class->is_data_entry_item($it)) {
            push @data_entry, $it;
        }
        elsif ($class->is_work_item($it)) {
            push @work, $it;
        }
        else {
            push @other, $it;    # P8+ someday / recurring residue
        }
    }

    my (@order, %groups);
    for my $it (@work) {
        my $key = $class->group_key($it);
        if (!$groups{$key}) {
            push @order, $key;
            $groups{$key} = {
                key          => $key,
                label        => $class->group_label($it, $key),
                worktree     => $it->{worktree},
                project_id   => $it->{project_id},
                project_name => $it->{project_name},
                items        => [],
            };
        }
        my $g = $groups{$key};
        $g->{worktree}     ||= $it->{worktree};
        $g->{project_name} ||= $it->{project_name};
        $g->{project_id}   ||= $it->{project_id};
        $g->{label} = $class->group_label($it, $key) if $it->{worktree} || $it->{project_name};
        push @{ $g->{items} }, $it;
    }

    my @work_groups = map { $groups{$_} } @order;
    my $overflow = 0;
    if (!$full && @work_groups > MAX_WORK_GROUPS) {
        $overflow     = @work_groups - MAX_WORK_GROUPS;
        @work_groups  = @work_groups[ 0 .. MAX_WORK_GROUPS - 1 ];
    }

    my $site_domains = ref $opts{site_domains} eq 'HASH' ? $opts{site_domains}
                     : $class->site_domain_map($opts{schema});

    return {
        site_domains          => $site_domains,
        personal              => \@personal,
        work_groups           => \@work_groups,
        work_overflow_groups  => $overflow,
        data_entry            => \@data_entry,
        # full => 1 (My day page and the agenda email): no 4-group cap and the
        # P8+ items are kept in `other`, so nothing the day list holds is
        # dropped. full => 0 (legacy short form, API default): capped, and
        # `other` stays empty so P8+ remains omitted.
        other                 => ($full ? \@other : []),
        full                  => $full,
    };
}

# ---- links / rendering -----------------------------------------------------

# Public base for links in the agenda email (CD-32, todo #2992 follow-up).
# Same rule as NextcloudCalDAV::public_base_url (todo #2892): the existing
# COMSERV_PUBLIC_BASE_URL when it is a valid http(s) URL, else the public app.
# A workstation, LAN or port-bearing base is refused so email links open from
# any device anywhere.
our $DEFAULT_PUBLIC_BASE_URL = 'https://computersystemconsulting.ca';
our $NEXTCLOUD_CALENDAR_URL  = 'https://cloud.computersystemconsulting.ca/apps/calendar/';

sub public_base_url {
    my $b = $ENV{COMSERV_PUBLIC_BASE_URL};
    $b = $DEFAULT_PUBLIC_BASE_URL
        unless defined $b && $b =~ m{\Ahttps?://[^\s"'<>/]+(?:/[^\s"'<>]*)?\z};
    $b = $DEFAULT_PUBLIC_BASE_URL
        if $b =~ m{\Ahttps?://(?:workstation\.local|localhost|127\.|10\.|192\.168\.|172\.(?:1[6-9]|2\d|3[01])\.)}i
        || $b =~ m{\Ahttps?://[^/]+:\d+};
    $b =~ s{/+\z}{};
    return $b;
}

# Food and HealthKitchen links: COMSERV_FOOD_HK_BASE_URL, else the Shanta
# row in the site-domain map (built from sitedomains). No personal host
# is hardcoded. With neither set, use the same public base as other links.
sub food_hk_base_url {
    my ($class, $map) = @_;
    my $env = $ENV{COMSERV_FOOD_HK_BASE_URL};
    if (defined $env && $env =~ m{\Ahttps://([^\s/]+)}i) {
        my $host = $1;
        if (public_domain_ok($host)) {
            $env =~ s{/+\z}{};
            return $env;
        }
    }
    return $map->{shanta} if ref $map eq 'HASH' && $map->{shanta};
    return public_base_url();
}

# A sitedomain value that can serve public HTTPS links. Rejects local, LAN,
# ZeroTier and dev names, bare IPs, ports, and malformed entries.
sub public_domain_ok {
    my $d = $_[-1];    # callable as function or class method
    return 0 unless defined $d;
    $d = lc $d;
    $d =~ s/\A\s+|\s+\z//g;
    $d =~ s{\Ahttps?://}{};
    $d =~ s{/.*\z}{};
    return 0 unless $d =~ /\A[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+\z/;
    return 0 if $d =~ /\A[\d.]+\z/;                       # bare IP
    return 0 unless $d =~ /\.[a-z]{2,}\z/;                 # real public TLD
    return 0 if $d =~ /\.(?:local|lan|zero|loca|workstation|localhost|internal|test|invalid|example)\z/;
    return 0 if $d =~ /(?:\A|\.)(?:workstation|localhost)\./;
    return 0 if $d =~ /\A(?:dev|staging|test)\./;
    return 1;
}

# Pick one public domain for a site: prefer the one whose first label is the
# SiteName (Shanta -> shanta.weaverbeck.com), else the shortest (CSC ->
# computersystemconsulting.ca, BMaster -> beemaster.ca). Undef if none.
sub pick_site_domain {
    my ($class, $sitename, $domains) = @_;
    my @ok;
    for my $d (@{ $domains || [] }) {
        next unless public_domain_ok($d);
        my $n = lc $d; $n =~ s/\A\s+|\s+\z//g; $n =~ s{\Ahttps?://}{}; $n =~ s{/.*\z}{};
        push @ok, $n unless grep { $_ eq $n } @ok;
    }
    return undef unless @ok;
    my $sn = lc($sitename // ''); $sn =~ s/\A\s+|\s+\z//g;
    my @pref = grep { (split /\./, $_)[0] eq $sn } @ok;
    my @pool = @pref ? @pref : @ok;
    @pool = sort { length($a) <=> length($b) || $a cmp $b } @pool;
    return $pool[0];
}

# SiteName (lower-case) -> https://public-domain, built once per agenda from
# sites + sitedomain (two queries, no N+1). Sites with no public domain are
# left out so links fall back to the CSC public base.
sub site_domain_map {
    my ($class, $schema) = @_;
    my %map;
    return \%map unless $schema;
    my $ok = eval {
        my (%name, %doms);
        for my $st ($schema->resultset('Site')->all) {
            my $id = $st->get_column('id');
            my $nm = $st->get_column('name');
            $name{$id} = $nm if defined $id && defined $nm;
        }
        for my $d ($schema->resultset('SiteDomain')->all) {
            my $sid = $d->get_column('site_id');
            my $dom = $d->get_column('domain');
            push @{ $doms{$sid} }, $dom if defined $sid && defined $dom;
        }
        for my $id (keys %name) {
            my $site = $name{$id};
            my $key  = lc $site; $key =~ s/\A\s+|\s+\z//g;
            my $pick = $class->pick_site_domain($site, $doms{$id} || []);
            $map{$key} = "https://$pick" if $pick;
        }
        1;
    };
    unless ($ok) {
        my $err = $@ || 'unknown';
        # _log eval-wraps Logging. A logger that dies on a missing context
        # must not replace this failure; the caller still gets an empty map.
        $class->_log(undef, 'error', "site_domain_map failed: $err");
        return {};
    }
    return \%map;
}

# Personal meal or HealthKitchen todo. A meal slot always counts. A personal
# item counts when the subject is a HealthKitchen task or names a meal.
# Broad drink words (tea, coffee, plate) are not meals: "tea with Pat" and
# "Plate appointment" stay on the item's own site.
sub is_food_or_hk {
    my ($class, $it) = @_;
    return 0 unless $it && ref $it eq 'HASH';
    return 1 if $it->{hk_slot};
    # Dec 21 2026 (Shanta): ENCY owns the HealthKitchen plugin. ENCY todos without a
    # meal slot are plugin/coding work (e.g. 3002 "HealthKitchen: clarification queue
    # on the daily page ...", 2473 "KnowledgeRecall for healthkitchen agent") and keep
    # their own site host. Only personal meal/food items go to the user's HK site.
    my $site = lc($it->{sitename} // ''); $site =~ s/\A\s+|\s+\z//g;
    return 0 if $site eq 'ency';
    return 0 unless $it->{is_personal};    # coding/work/data-entry buckets keep their site
    my $s = $it->{subject} // '';
    return 1 if $s =~ /\A\s*health\s*kitchen\s*:/i;
    # A meeting that only mentions a meal ("Dinner meeting with client")
    # stays on the item's own site. "Lunch" and "Buy groceries" still match.
    return 0 if $s =~ /\b(?:meeting|appointment|client|standup|interview)\b/i;
    return 1 if $s =~ /\b(breakfast|lunch|dinner|supper|snack|pantry|recipe|groceries|grocery)\b/i;
    return 0;
}

sub item_base_url {
    my ($it, $map) = @_;
    return __PACKAGE__->food_hk_base_url($map) if __PACKAGE__->is_food_or_hk($it);
    my $site = lc($it->{sitename} // ''); $site =~ s/\A\s+|\s+\z//g;
    return $map->{$site} if $site ne '' && $map && $map->{$site};
    return public_base_url();
}

sub planning_links {
    my ($class, $map) = @_;
    my $b = public_base_url();
    my $hk = $class->food_hk_base_url($map);
    return [
        { label => 'Daily Planning',     href => "$b/planning/daily" },
        { label => 'My day',             href => "$b/planning/my_day" },
        { label => 'HealthKitchen',      href => "$hk/healthkitchen" },
        { label => 'Nextcloud calendar', href => $NEXTCLOUD_CALENDAR_URL },
    ];
}

# "#N short title": the Secretary agenda's link label.
sub _item_label {
    my ($it) = @_;
    my $subj = $it->{subject} || '(no subject)';
    $subj =~ s/\s+/ /g;
    my $id = $it->{record_id};
    return (defined $id && "$id" =~ /\A\d+\z/ && $id > 0) ? "#$id $subj" : $subj;
}

sub sort_footer {
    return 'Sorted by Comserv rules (personal first, then time, sort order, todo id); no AI model used for sorting.';
}

sub _item_href {
    my ($it, $map) = @_;
    my $id = $it->{record_id};
    # Todos link to their public page: Shanta's site for food / HealthKitchen,
    # else the todo's own SiteName public domain, else the CSC public base.
    return item_base_url($it, $map) . "/todo/details?record_id=$id"
        if defined $id && "$id" =~ /\A\d+\z/ && $id > 0;
    my $url = $it->{url} || '';
    return $url if $url =~ m{\Ahttps?://}i && $url !~ m{workstation\.local|:\d+};
    return item_base_url($it, $map) . $url if $url =~ m{\A/};
    return '';
}

sub _item_line {
    my ($it) = @_;
    my $time = $it->{time_lbl} || '';
    my $site = $it->{sitename} || '';
    my $bits = [];
    push @$bits, $time if $time;
    push @$bits, _item_label($it);
    push @$bits, "($site)" if $site;
    if ($it->{hk_slot}) {
        my $st = $it->{hk_done} ? 'done' : ($it->{hk_started} ? 'started' : 'not started');
        push @$bits, "[HealthKitchen $it->{hk_slot} $st]";
    }
    return join(' ', @$bits);
}

sub _text_item {
    my ($it, $map) = @_;
    my $href = _item_href($it, $map);
    return _item_line($it) . ($href ? " <$href>" : '');
}

sub render_text {
    my ($class, $agenda, %opts) = @_;
    $agenda ||= {};
    my $date_lbl = $opts{date_label} || $opts{date} || '';
    my @out;
    push @out, $date_lbl ? "Your Comserv agenda — $date_lbl" : 'Your Comserv agenda';
    push @out, '';

    push @out, '1. Personal and HealthKitchen';
    push @out, '--------------------------';
    my $pers = $agenda->{personal} || [];
    if (@$pers) {
        push @out, '- ' . _text_item($_, $agenda->{site_domains}) for @$pers;
    } else {
        push @out, '(none)';
    }
    push @out, '';

    my $groups = $agenda->{work_groups} || [];
    push @out, '2. Parallel coding projects by worktree';
    push @out, '--------------------------';
    if (@$groups) {
        for my $g (@$groups) {
            push @out, ($g->{label} || $g->{key} || 'Work') . ':';
            push @out, '  - ' . _text_item($_, $agenda->{site_domains}) for @{ $g->{items} || [] };
        }
        my $ov = $agenda->{work_overflow_groups} || 0;
        push @out, "($ov more work group" . ($ov == 1 ? '' : 's') . " not shown; cap is 4)"
            if $ov;
    } else {
        push @out, '(none)';
    }
    push @out, '';

    push @out, '3. Data entry';
    push @out, '----------';
    my $de = $agenda->{data_entry} || [];
    if (@$de) {
        push @out, '- ' . _text_item($_, $agenda->{site_domains}) for @$de;
    } else {
        push @out, '(none)';
    }
    push @out, '';

    if ($agenda->{full}) {
        push @out, '4. Fixed-time, due today and other (P8 and lower)';
        push @out, '--------------------';
        my $ot = $agenda->{other} || [];
        if (@$ot) {
            push @out, '- ' . _text_item($_, $agenda->{site_domains}) for @$ot;
        } else {
            push @out, '(none)';
        }
        push @out, '';
    }

    push @out, 'Links';
    push @out, '-----';
    for my $l (@{ $class->planning_links($agenda->{site_domains}) }) {
        push @out, '- ' . $l->{label} . ': ' . $l->{href};
    }
    push @out, '';
    push @out, sort_footer();
    return join("\n", @out) . "\n";
}

sub render_html {
    my ($class, $agenda, %opts) = @_;
    $agenda ||= {};
    my $date_lbl = encode_entities($opts{date_label} || $opts{date} || '');
    my $esc_line = sub {
        my ($it) = @_;
        my $href = _item_href($it, $agenda->{site_domains});
        my $text = encode_entities(_item_line($it));
        return $href
            ? qq{<a href="} . encode_entities($href) . qq{">$text</a>}
            : $text;
    };
    my $list = sub {
        my ($items) = @_;
        $items ||= [];
        return '<p style="margin:0 0 1em;color:#666">(none)</p>' unless @$items;
        my $html = "<ul>\n";
        for my $it (@$items) {
            $html .= '  <li>' . $esc_line->($it) . "</li>\n";
        }
        $html .= "</ul>\n";
        return $html;
    };

    my $html = qq{<div style="font-family:Georgia,serif;font-size:16px;line-height:1.4;color:#222">\n};
    $html .= '<h1 style="font-size:1.25em">Your Comserv agenda';
    $html .= " — $date_lbl" if $date_lbl;
    $html .= "</h1>\n";

    $html .= "<h2 style=\"font-size:1.1em\">1. Personal and HealthKitchen</h2>\n";
    $html .= $list->($agenda->{personal});

    $html .= "<h2 style=\"font-size:1.1em\">2. Parallel coding projects by worktree</h2>\n";
    my $groups = $agenda->{work_groups} || [];
    if (@$groups) {
        for my $g (@$groups) {
            my $lab = encode_entities($g->{label} || $g->{key} || 'Work');
            $html .= "<h3 style=\"font-size:1em;margin-bottom:0.3em\">$lab</h3>\n";
            $html .= $list->($g->{items});
        }
        my $ov = $agenda->{work_overflow_groups} || 0;
        if ($ov) {
            my $s = $ov == 1 ? 'group' : 'groups';
            $html .= "<p style=\"color:#666\">$ov more work $s not shown (cap is 4).</p>\n";
        }
    } else {
        $html .= '<p style="margin:0 0 1em;color:#666">(none)</p>';
    }

    $html .= "<h2 style=\"font-size:1.1em\">3. Data entry</h2>\n";
    $html .= $list->($agenda->{data_entry});

    if ($agenda->{full}) {
        $html .= "<h2 style=\"font-size:1.1em\">4. Fixed-time, due today and other (P8 and lower)</h2>\n";
        $html .= $list->($agenda->{other});
    }

    $html .= "<h2 style=\"font-size:1.1em\">Links</h2>\n<ul>\n";
    for my $l (@{ $class->planning_links($agenda->{site_domains}) }) {
        my $lab  = encode_entities($l->{label});
        my $href = encode_entities($l->{href});
        $html .= qq{  <li><a href="$href">$lab</a></li>\n};
    }
    $html .= "</ul>\n";
    $html .= '<p style="font-size:0.85em;color:#666">' . encode_entities(sort_footer()) . "</p>\n</div>\n";
    return $html;
}

sub date_label {
    my ($class, $ymd) = @_;
    return '' unless $ymd && $ymd =~ /^(\d{4})-(\d{2})-(\d{2})$/;
    my $dt = eval { DateTime->new(year => $1, month => $2, day => $3, time_zone => DEFAULT_TZ) };
    return $ymd unless $dt;
    return $dt->strftime('%A, %B %d, %Y');
}

sub subject_for {
    my ($class, $ymd, %opts) = @_;
    my $label = $class->date_label($ymd);
    my $subj  = $label ? "Your Comserv agenda — $label" : 'Your Comserv agenda';
    $subj = '[TEST] ' . $subj if $opts{test};
    return $subj;
}

# ---- send time / window ----------------------------------------------------

sub parse_hm {
    my ($class, $value) = @_;
    return unless defined $value;
    $value =~ s/^\s+|\s+$//g;
    return if $value eq '' || lc($value) eq 'off';
    return unless $value =~ /^([01]?\d|2[0-3]):([0-5]\d)$/;
    return sprintf('%02d:%02d', $1, $2);
}

sub hm_to_minutes {
    my ($class, $hm) = @_;
    my $norm = $class->parse_hm($hm);
    return unless defined $norm;
    $norm =~ /^(\d{2}):(\d{2})$/;
    return $1 * 60 + $2;
}

sub now_pt {
    return DateTime->now(time_zone => DEFAULT_TZ);
}

sub today_ymd_pt {
    my ($class, $now) = @_;
    $now ||= $class->now_pt;
    return $now->ymd;
}

sub now_minutes_pt {
    my ($class, $now) = @_;
    $now ||= $class->now_pt;
    return $now->hour * 60 + $now->minute;
}

# True when $now is in [send_hm, send_hm + 90 minutes) in America/Vancouver.
sub in_send_window {
    my ($class, $send_hm, $now) = @_;
    my $send_m = $class->hm_to_minutes($send_hm);
    return 0 unless defined $send_m;
    my $now_m  = $class->now_minutes_pt($now);
    my $delta  = $now_m - $send_m;
    $delta += 24 * 60 if $delta < 0;
    return ($delta >= 0 && $delta < SEND_WINDOW_MIN) ? 1 : 0;
}

sub send_hm_for_user {
    my ($class, $user, %opts) = @_;
    my $pref;
    if (exists $opts{pref}) {
        $pref = $opts{pref};
    }
    elsif ($opts{c} && $user && $user->{user_id}) {
        $pref = eval {
            require Comserv::Util::UserPreferences;
            Comserv::Util::UserPreferences->new->get($opts{c}, $user->{user_id}, PREF_SEND_TIME);
        };
    }
    if (defined $pref && !ref $pref) {
        (my $stripped = $pref) =~ s/^\s+|\s+$//g;
        return if lc($stripped) eq 'off';
        my $parsed = $class->parse_hm($pref);
        return $parsed if defined $parsed;
        # Invalid value: fall through to the username default.
    }
    # Default 05:15 only for Shanta (about 1.5 h before her 6:47 AM average start).
    # Other users opt in by setting planning.agenda_email_time.
    my $un = lc($user->{username} // '');
    return DEFAULT_SEND_HM if $un eq DEFAULT_USERNAME;
    return;
}

# ---- sent-today marker -----------------------------------------------------
#
# Why this is more than a file: the production container runs as user
# `comserv` and /home/comserv/.comserv is root-owned and read-only there, so a
# home-directory file can never be written. The marker therefore lives in the
# existing user_preferences table (pref_key planning.agenda_email_last_sent,
# no schema change) and is shared by every host that talks to the same ENCY
# database: the prod container tick and the workstation cron cannot double
# send. A best-effort file marker is kept as a second store.
#
# Flow in maybe_run: claim (state "claimed") BEFORE sending, then mark "sent"
# after success, or release the claim on failure so the next 5-minute tick
# retries. A claim older than CLAIM_STALE_SEC (a crashed send) is ignored.
# If no store can be written at all, nothing is sent (never spam every tick).

use constant MARKER_PREF     => 'planning.agenda_email_last_sent';
use constant CLAIM_STALE_SEC => 20 * 60;

sub marker_pref { MARKER_PREF }

sub _state_dirs {
    my ($class) = @_;
    my @d;
    push @d, File::Spec->catdir($ENV{COMSERV_STATE_DIR}, 'daily_agenda')
        if $ENV{COMSERV_STATE_DIR};
    push @d, $STATE_DIR;
    push @d, '/tmp/comserv/state/daily_agenda';
    my %seen;
    return grep { !$seen{$_}++ } @d;
}

sub _state_path {
    my ($class, $user_id, $ymd, $dir) = @_;
    $user_id = 'unknown' unless defined $user_id && "$user_id" =~ /^\d+$/;
    $ymd = $class->today_ymd_pt unless $ymd && $ymd =~ /^\d{4}-\d{2}-\d{2}$/;
    return File::Spec->catfile($dir || $STATE_DIR, "sent.$user_id.$ymd");
}

sub _state_fresh {
    my ($class, $state, $ts) = @_;
    return 1 if defined $state && $state eq 'sent';
    return 0 unless defined $state && $state eq 'claimed';
    return (time - ($ts || 0)) < CLAIM_STALE_SEC ? 1 : 0;
}

sub _marker_row {
    my ($class, $schema, $user_id) = @_;
    return unless $schema && $user_id;
    return eval {
        $schema->resultset('UserPreference')
               ->search({ user_id => $user_id, pref_key => MARKER_PREF }, { rows => 1 })->first;
    };
}

# Does any store say today's agenda was sent (or is being sent right now)?
sub already_sent {
    my ($class, $user_id, $ymd, %o) = @_;
    $ymd = $class->today_ymd_pt unless $ymd && $ymd =~ /^\d{4}-\d{2}-\d{2}$/;
    if (my $row = $class->_marker_row($o{schema}, $user_id)) {
        my $v = eval { $row->decoded_value };
        return 1 if ref $v eq 'HASH' && ($v->{date} // '') eq $ymd
                 && $class->_state_fresh($v->{state}, $v->{ts});
    }
    for my $dir ($class->_state_dirs) {
        my $path = $class->_state_path($user_id, $ymd, $dir);
        next unless -e $path;
        my ($state, $ts) = ('sent', 0);
        if (open my $fh, '<', $path) {
            my $line = <$fh>; close $fh;
            ($state, $ts) = ($1, $2) if defined $line && $line =~ /^(sent|claimed)\s+(\d+)/;
        }
        return 1 if $class->_state_fresh($state, $ts);
    }
    return 0;
}

# Write a marker. Not the claim path: this overwrites. Used after a send won.
sub _write_marker {
    my ($class, $user_id, $ymd, $state, %o) = @_;
    my $stored = 0;
    my $now    = time;
    my $payload = { date => $ymd, state => $state, ts => $now,
        at => $class->now_pt->strftime('%Y-%m-%d %H:%M:%S %Z') };
    if (my $schema = $o{schema}) {
        my $ok = eval {
            my $rs  = $schema->resultset('UserPreference');
            my $row = $rs->find_or_create({ user_id => $user_id, pref_key => MARKER_PREF });
            $row->set_encoded_value($payload);
            $row->update;
            1;
        };
        $stored++ if $ok;
    }
    for my $dir ($class->_state_dirs) {
        my $path = $class->_state_path($user_id, $ymd, $dir);
        eval { make_path($dir, { mode => 0700 }) };
        if (open my $fh, '>', $path) {
            print {$fh} "$state $now ", $class->now_pt->strftime('%Y-%m-%d %H:%M:%S %Z'), "\n";
            close $fh;
            eval { chmod 0600, $path };
            $stored++;
            last;
        }
    }
    return $stored;
}

# 1 = this host holds the claim, 0 = another host already does, -1 = store down.
# The insert carries the claimed value, so the unique key (user_id, pref_key)
# decides the winner in one statement. The loser does not overwrite a live claim.
sub _claim_db {
    my ($class, $user_id, $ymd, $schema) = @_;
    return -1 unless $schema && $user_id;
    my $rs = eval { $schema->resultset('UserPreference') } or return -1;
    my $now = time;
    my $payload = { date => $ymd, state => 'claimed', ts => $now,
        at => $class->now_pt->strftime('%Y-%m-%d %H:%M:%S %Z') };
    my $created = eval {
        $rs->create({
            user_id    => $user_id,
            pref_key   => MARKER_PREF,
            pref_value => encode_json($payload),
        });
        1;
    };
    return 1 if $created;

    # Take over a stale claim only. The re-read runs inside a transaction when the
    # schema supports one, so the FOR UPDATE lock is held across the check and the
    # write; outside a transaction the lock would be released at statement end and
    # protect nothing. If the schema has no txn_do the unique key is still the
    # real defence: only the host whose create() succeeded ever reaches here.
    my $takeover = sub {
        my $row = eval {
            $rs->search({ user_id => $user_id, pref_key => MARKER_PREF },
                        { rows => 1, for => 'update' })->first;
        };
        return -1 unless $row;
        my $v = eval { $row->decoded_value };
        return 0 if ref $v eq 'HASH' && ($v->{date} // '') eq $ymd
                 && $class->_state_fresh($v->{state}, $v->{ts});
        my $ok = eval { $row->set_encoded_value($payload); $row->update; 1 };
        return $ok ? 1 : -1;
    };
    my $won = eval {
        $schema->can('txn_do') ? $schema->txn_do($takeover) : $takeover->();
    };
    return defined $won ? $won : -1;
}

# O_EXCL so a second process on this host cannot also claim the file.
sub _claim_file {
    my ($class, $user_id, $ymd) = @_;
    my $now = time;
    for my $dir ($class->_state_dirs) {
        eval { make_path($dir, { mode => 0700 }) };
        my $path = $class->_state_path($user_id, $ymd, $dir);
        if (sysopen my $fh, $path, O_CREAT | O_EXCL | O_WRONLY, 0600) {
            print {$fh} "claimed $now ", $class->now_pt->strftime('%Y-%m-%d %H:%M:%S %Z'), "\n";
            close $fh;
            return 1;
        }
        next unless -e $path;
        my ($state, $ts) = ('sent', 0);
        if (open my $fh, '<', $path) {
            my $line = <$fh>; close $fh;
            ($state, $ts) = ($1, $2) if defined $line && $line =~ /^(sent|claimed)\s+(\d+)/;
        }
        return 0 if $class->_state_fresh($state, $ts);
        unlink $path;
        if (sysopen my $fh, $path, O_CREAT | O_EXCL | O_WRONLY, 0600) {
            print {$fh} "claimed $now ", $class->now_pt->strftime('%Y-%m-%d %H:%M:%S %Z'), "\n";
            close $fh;
            return 1;
        }
    }
    return -1;
}

# Returns:
#   >0    this caller won the claim (1 or 2 stores updated)
#   0     another host or worker already holds a fresh claim / sent today
#   undef neither marker store is writable (do not send; log error)
sub claim_send {
    my ($class, $uid, $ymd, %o) = @_;
    my $db = $o{schema} ? $class->_claim_db($uid, $ymd, $o{schema}) : -1;
    return 0 if $db == 0;
    my $file = $class->_claim_file($uid, $ymd);
    return 0     if $db < 0 && $file == 0;
    return undef if $db < 0 && $file < 0;
    # DB claim won, but the file store already has a fresh claim. Another
    # worker owns the send. Drop the DB claim so it does not stay 'claimed'
    # for the rest of the stale window, and do not send.
    if ($db > 0 && $file == 0) {
        $class->release_claim($uid, $ymd, %o);
        return 0;
    }
    return ($db > 0 ? 1 : 0) + ($file > 0 ? 1 : 0);
}
sub mark_sent { my ($class, $uid, $ymd, %o) = @_; return $class->_write_marker($uid, $ymd, 'sent', %o) }

# Failed send: forget the claim so the next tick can retry.
sub release_claim {
    my ($class, $user_id, $ymd, %o) = @_;
    if (my $row = $class->_marker_row($o{schema}, $user_id)) {
        my $v = eval { $row->decoded_value };
        eval { $row->delete } if ref $v eq 'HASH' && ($v->{state} // '') eq 'claimed';
    }
    for my $dir ($class->_state_dirs) {
        my $path = $class->_state_path($user_id, $ymd, $dir);
        next unless -e $path;
        my $state = '';
        if (open my $fh, '<', $path) { my $l = <$fh>; close $fh; $state = $1 if defined $l && $l =~ /^(\w+)/ }
        unlink $path if $state eq 'claimed';
    }
    return 1;
}

# ---- load day + send -------------------------------------------------------

sub load_user_day {
    my ($class, $schema, $user, $date, %opts) = @_;
    require Comserv::Util::CalendarFeed;
    my $visible = $opts{visible};
    return Comserv::Util::CalendarFeed->my_day_items(
        $schema,
        user    => $user,
        scope   => undef,
        visible => $visible,
        date    => $date,
    );
}

sub build_for_user {
    my ($class, $schema, $user, $date, %opts) = @_;
    my $out = eval {
        $class->load_user_day($schema, $user, $date, %opts);
    } || { date => $date, sites => [], items => [] };
    my $items = [ map { { %$_ } } @{ $out->{items} || [] } ];
    # Short form unless the caller asks. My day passes full => 1, and
    # send_agenda does too. Other callers keep the capped agenda.
    my $full   = $opts{full} ? 1 : 0;
    my $site_domains = $class->site_domain_map($schema);
    my $agenda = $class->build(
        $items, schema => $schema, site_domains => $site_domains, full => $full,
    );
    return {
        date     => $out->{date} || $date,
        sites    => $out->{sites} || [],
        items    => $items,
        agenda   => $agenda,
        username => $user->{username},
    };
}

sub recipient_email {
    my ($class, $user) = @_;
    my $email = $user && $user->{email};
    return $email if $email && $email =~ /^[^@\s]+@[^@\s]+$/;
    my $un = lc($user->{username} // '');
    return DEFAULT_EMAIL if $un eq DEFAULT_USERNAME;
    return;
}

# Site whose SMTP settings the agenda uses. Order: stash/session (a real web
# request), then the CSC site row by name. Returns undef when none is found.
sub resolve_site_id {
    my ($class, $c, $schema) = @_;
    my $id = eval { $c->stash->{site_id} } || eval { $c->session->{site_id} };
    return $id if $id;
    my $row = eval {
        ($schema || $c->model('DBEncy'))->resultset('Site')->find({ name => 'CSC' });
    };
    return $row ? $row->id : undef;
}

sub send_agenda {
    my ($class, $c, %opts) = @_;
    my $user    = $opts{user} or return { ok => 0, error => 'no user' };
    my $to      = $opts{to} || $class->recipient_email($user);
    return { ok => 0, error => 'no recipient email' } unless $to;
    my $date    = $opts{date} || $class->today_ymd_pt;
    my $schema  = $opts{schema} || eval { $c->model('DBEncy') };
    return { ok => 0, error => 'no schema' } unless $schema;

    # The email asks for the full form. build_for_user stays short unless told.
    my $day = $opts{day} || $class->build_for_user(
        $schema, $user, $date, %opts, (exists $opts{full} ? () : (full => 1)),
    );
    my $agenda = $day->{agenda};
    my $label  = $class->date_label($date);
    my $html   = $class->render_html($agenda, date => $date, date_label => $label);
    my $text   = $class->render_text($agenda, date => $date, date_label => $label);
    my $subj   = $class->subject_for($date, test => $opts{test} ? 1 : 0);

    if ($opts{preview_path}) {
        if (open my $fh, '>', $opts{preview_path}) {
            print {$fh} $html;
            close $fh;
        }
    }
    if ($opts{dry_run}) {
        return { ok => 1, dry_run => 1, to => $to, subject => $subj, html => $html, text => $text, day => $day };
    }

    # The health tick is a bare curl with no session and no site, and SMTP
    # settings are per site in the DB, so resolve the CSC site explicitly.
    my $site_id = $opts{site_id} || $class->resolve_site_id($c, $schema);
    return { ok => 0, error => 'no site_id for SMTP config', to => $to, subject => $subj }
        unless $site_id;

    my $ok = eval {
        $c->model('Mail')->send_email(
            $c, $to, $subj, $html,
            $site_id,
            {
                html      => 1,
                text_body => $text,
                leader_name => 'Comserv Planning',
                reply_to    => 'csc@computersystemconsulting.ca',
            },
        );
    };
    if ($@ || !$ok) {
        my $err = $@ || ($c && $c->stash->{debug_msg}) || 'send_email failed';
        $err =~ s/\s+at\s+\S+\s+line\s+\d+.*//s;
        return { ok => 0, error => $err, to => $to, subject => $subj };
    }
    $class->mark_sent($user->{user_id}, $date, schema => $schema) unless $opts{test} || $opts{no_mark};
    return { ok => 1, to => $to, subject => $subj, date => $date };
}

# Users who should receive the agenda: Shanta (default 05:15) plus anyone
# who has set planning.agenda_email_time to a clock time (not "off").
sub candidate_users {
    my ($class, $schema, $c) = @_;
    my @users;
    my $seen = {};
    my $add = sub {
        my ($row) = @_;
        return unless $row;
        my $id = eval { $row->id } || eval { $row->get_column('id') };
        return unless $id && !$seen->{$id}++;
        push @users, {
            user_id  => $id,
            username => scalar(eval { $row->get_column('username') } || ''),
            email    => scalar(eval { $row->get_column('email') } || ''),
            roles    => scalar(eval { $row->get_column('roles') } || ''),
        };
    };
    my $rs = eval { $schema->resultset('User') } or return [];
    my $shanta = eval {
        $rs->search(\[ 'LOWER(username) = ?', DEFAULT_USERNAME ], { rows => 1 })->first;
    };
    $add->($shanta) if $shanta;

    if ($c && eval { require Comserv::Util::UserPreferences; 1 }) {
        my $prefs = eval {
            $schema->resultset('UserPreference')->search({ pref_key => PREF_SEND_TIME });
        };
        if ($prefs) {
            while (my $row = $prefs->next) {
                my $uid = eval { $row->user_id } or next;
                my $val = eval { $row->decoded_value };
                next unless $class->parse_hm($val);
                my $u = eval { $rs->find($uid) } or next;
                $add->($u);
            }
        }
    }
    return \@users;
}

sub _log {
    my ($class, $c, $level, $msg) = @_;
    eval {
        require Comserv::Util::Logging;
        Comserv::Util::Logging->instance->log_with_details($c, $level, __FILE__, __LINE__, 'daily_agenda', $msg);
    };
}

# Called from the health-primary tick (/admin/hardware_monitor/run): the prod
# container on :5000, or any dev server that is health primary. Also called by
# script/send_daily_agenda.pl --if-due. Never dies to the caller.
sub maybe_run {
    my ($class, $c, %opts) = @_;
    my $out = eval { $class->_maybe_run($c, %opts) };
    return $out if $out;
    return { skipped => 1, reason => ($@ ? "error: $@" : 'unknown') };
}

sub _maybe_run {
    my ($class, $c, %opts) = @_;
    return { skipped => 1, reason => 'no context' } unless $c;
    unless ($opts{force_primary}) {
        require Comserv::Util::HealthPrimary;
        my ($ok, $why) = Comserv::Util::HealthPrimary->decide($c);
        return { skipped => 1, reason => "not health primary ($why)" } unless $ok;
    }
    my $schema = eval { $c->model('DBEncy') };
    return { skipped => 1, reason => 'no schema' } unless $schema;

    my $now  = $opts{now} || $class->now_pt;
    my $date = $opts{date} || $class->today_ymd_pt($now);
    my $users = $opts{users} || $class->candidate_users($schema, $c);
    my @sent;
    my @skipped;
    for my $user (@$users) {
        my %hm_opts = (c => $c);
        $hm_opts{pref} = $opts{pref} if exists $opts{pref};
        my $hm = $class->send_hm_for_user($user, %hm_opts);
        unless ($hm) {
            push @skipped, { username => $user->{username}, reason => 'no send time' };
            next;
        }
        unless ($opts{force} || $class->in_send_window($hm, $now)) {
            push @skipped, { username => $user->{username}, reason => "outside window ($hm)" };
            next;
        }
        if (!$opts{force} && $class->already_sent($user->{user_id}, $date, schema => $schema)) {
            push @skipped, { username => $user->{username}, reason => 'already sent today' };
            next;
        }
        # Claim first so a second tick or host cannot send at the same time.
        # A real (non-test) send needs at least one working marker store.
        my $claimed = $opts{test} ? 1
                    : $class->claim_send($user->{user_id}, $date, schema => $schema);
        unless ($claimed) {
            if (defined $claimed) {
                push @skipped, { username => $user->{username}, reason => 'already claimed by another worker/host' };
            } else {
                push @skipped, { username => $user->{username}, reason => 'no marker store writable; not sending' };
                $class->_log($c, 'error', "Daily agenda NOT sent for $user->{username}: no marker store (user_preferences and state dir both unwritable)");
            }
            next;
        }
        my $res = $class->send_agenda($c, user => $user, date => $date, schema => $schema,
                                      test => $opts{test}, no_mark => 1);
        if ($res->{ok}) {
            $class->mark_sent($user->{user_id}, $date, schema => $schema) unless $opts{test};
            push @sent, $res;
            $class->_log($c, 'info', "Sent daily agenda to $res->{to} subject=$res->{subject}");
        } else {
            $class->release_claim($user->{user_id}, $date, schema => $schema) unless $opts{test};
            push @skipped, { username => $user->{username}, reason => $res->{error} };
            $class->_log($c, 'error', "Daily agenda send FAILED for $user->{username} to " . ($res->{to} // '?') . ": " . ($res->{error} // 'unknown') . " (will retry on the next tick inside the window)");
        }
    }
    return { skipped => (@sent ? 0 : 1), sent => \@sent, not_sent => \@skipped, date => $date };
}

1;
