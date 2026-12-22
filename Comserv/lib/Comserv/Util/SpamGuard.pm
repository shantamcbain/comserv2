package Comserv::Util::SpamGuard;
use strict;
use warnings;
use utf8;

# One shared spam guard for every public entry point that turns visitor text
# into mail or a HelpDesk ticket (CSC-20261012-0420):
#   - HelpDesk /HelpDesk/contact (all SiteNames incl. "none"/default)
#   - HelpDesk new ticket form
#   - AI2 HelpDeskTicketCreate and AI2 Actions create_helpdesk_ticket
# Content scoring is pure (no $c) and testable. Honeypot and submit-rate helpers
# are also here so Chat/Actions ticket create (HelpDeskTicketCreate) can fail-closed
# on the same session/IP limits as the public forms (todo #2490). Turnstile/math
# stay on the web form (HelpDesk::_spam_guard_fail).
#
#   looks_like_spam($subject, $body)            -> 1/0 known crypto/phish patterns
#   score($subject, $body, $email, $is_guest)   -> ($score, \@reasons)
#   verdict(subject=>, body=>, email=>, guest=>, threshold=>5) -> { score, reasons, quarantine }
#   learned_words_from_schema($schema) / apply_learned($verdict, $subject, $body, $learned, $threshold)
#                                             -> staff spam/not-spam marks tune the wording (see bottom)
#   clean_header($value)                        -> value with CR/LF/control chars removed
#   valid_email($email)                         -> 1/0
# Spam is QUARANTINED by callers (status 'quarantine', no mail, no webhook),
# never deleted, so staff can release a false positive at /HelpDesk/admin/quarantine.

our $DEFAULT_THRESHOLD = 5;

sub looks_like_spam {
    my ($class, $subject, $body) = @_;
    my $text = join(' ', map { defined $_ ? $_ : '' } ($subject, $body));
    # Normalize lookalikes used by BMASTER-20260901-6247 class spam
    $text =~ s/\x{2116}/No./g;  # №
    $text = lc($text);
    $text =~ s/\s+/ /g;

    # Crypto/phishing patterns (CSC-20260830-2900, BMASTER-20260901-6247, WEAVERBECK-20260902-0936)
    my @patterns = (
        qr/graph\.org/i,
        qr/coinbase/i,
        qr/\bbitcoin\b/i,
        qr/bitcoin[\s\-_]?mining/i,
        qr/cloud.?mining/i,                 # Cloud-Mining-08-27 etc. (WEAVERBECK-20260902-0936)
        qr/one.?message.?for.?you/i,        # ONE MESSAGE for you (WEAVERBECK spam)
        qr/open\s*[-=]*>+/i,               # OPEN ->>> graph.org
        qr/\bbtc\b/i,
        qr/you.?have.?a.?new.?bitcoin/i,
        qr/wallet.?transfer/i,
        qr/claim.?your.?crypto/i,
        qr/hs=[0-9a-f]{16,}/i,
        qr/no\.\s*[a-z]?\d{3,}/i,          # Transfer No. V8998 / № V8998
        qr/transfer\s+(?:no\.?|n[o0]\.?|#)\s*[a-z]?\d+/i,
        qr/next\s*-*>+/i,                  # NEXT ->> graph.org
        qr/open\s*[⚡]/i,
    );
    for my $re (@patterns) {
        return 1 if $text =~ $re;
    }
    # Extreme link density / short-link spam
    my $links = () = $text =~ m{https?://}g;
    return 1 if $links >= 3 && length($text) < 400;
    # Bare graph.org / shortener without scheme still counts as a link bait
    my $bare = () = $text =~ m{\b[\w\-]+\.(?:org|com|net|io)/\S+}g;
    return 1 if $bare >= 1 && $text =~ /(?:coinbase|bitcoin|mining|transfer|wallet|cloud)/i;

    # Link-only / promo profile detection (CSC-20260911-6270)
    my @urls;
    while ($text =~ m{(?:https?://|www\.)\S+}g) {
        push @urls, $&;
    }
    if (@urls) {
        my $stripped = $text;
        for my $u (@urls) {
            my $q = quotemeta($u);
            $stripped =~ s/$q//g;
        }
        $stripped =~ s/\s+/ /g;
        $stripped =~ s/^\s+|\s+$//g;
        my $remain = length($stripped);
        return 1 if $remain < 40;
        if ($remain < 80 && $text =~ /(?:profile|follow me|check out my|visit my|subscribe|followers|promo|discount)/) {
            return 1;
        }
        my $url_len = 0;
        $url_len += length($_) for @urls;
        my $tlen = length($text);
        return 1 if $tlen > 0 && ($url_len / $tlen) >= 0.55;
    }
    return 0;
}

sub score {
    my ($class, $subject, $body, $email, $is_guest) = @_;
    my $text = join ' ', map { $_ // '' } ($subject, $body);
    my ($score, @why) = (0);
    my $add = sub { my ($n, $r) = @_; $score += $n; push @why, $r };

    $add->(10, 'known_spam_pattern') if $class->looks_like_spam($subject, $body);
    my $links = () = $text =~ m{https?://}gi;
    $add->($links >= 3 ? 3 : $links, "links=$links") if $links;
    $add->(2, 'shortener') if $text =~ m{\b(?:bit\.ly|tinyurl\.com|t\.me|graph\.org|telegra\.ph|rb\.gy|cutt\.ly)\b}i;
    # Blog-paste / anonymous-publish sites used for lure links (CSC-20261012-0420)
    $add->(2, 'paste_site') if $text =~ m{\b(?:pastebin\.com|paste\.ee|rentry\.(?:co|org)|justpaste\.it|teletype\.in|write\.as|telegra\.ph|graph\.org|controlc\.com|dpaste\.\w+|hastebin\.com)\b}i;
    # Prize / lottery lure wording (#88 BMASTER-20261221-5235): only with 2+ different
    # prize terms, +2 per term, capped at PRIZE_CAP.
    my ($prize_pts, $prize_hits) = $class->prize_score($text);
    $add->($prize_pts, 'prize=' . join(',', @$prize_hits)) if $prize_pts;
    my @kw = ($text =~ /\b(crypto|bitcoin|btc|usdt|wallet|airdrop|casino|viagra|cialis|seo services|backlinks?|guest post|loan offer|forex|investment opportunity|telegram|whatsapp me|binance|metamask)\b/gi);
    $add->(scalar(@kw) * 2 > 6 ? 6 : scalar(@kw) * 2, 'keywords=' . join(',', map { lc } @kw)) if @kw;
    if ($is_guest) {
        # Guests posting links: CSC-20261012-0420 promo subject + one paste-site link.
        # +3 alone (with links=1 -> 4) stays under the default threshold 5, so a real
        # guest who pastes one normal link still gets through.
        $add->(3, 'guest_link') if $links;
        $add->(1, 'guest_no_email') unless defined $email && $email =~ /\@/;
        $add->(1, 'disposable_email') if defined $email && $email =~ /\@(?:mailinator|guerrillamail|10minutemail|tempmail|yopmail|sharklasers)\./i;
    }
    my $letters = () = $text =~ /[A-Za-z]/g;
    my $caps    = () = $text =~ /[A-Z]/g;
    $add->(1, 'mostly_caps') if $letters > 30 && $caps / $letters > 0.6;
    $add->(1, 'cyrillic_mix') if $text =~ /\p{Cyrillic}/ && $text =~ /[A-Za-z]{4}/;
    $add->(1, 'html_markup') if $text =~ /<a\s+href|\[url=/i;
    return ($score, \@why);
}

sub verdict {
    my ($class, %a) = @_;
    my $th = defined $a{threshold} ? $a{threshold} : $DEFAULT_THRESHOLD;
    my ($score, $why) = $class->score($a{subject}, $a{body}, $a{email}, $a{guest});
    return { score => $score, reasons => $why, quarantine => ($score >= $th ? 1 : 0) };
}

# Header-injection guard: anything that ends up in a mail header (name, email,
# subject) loses CR, LF, NUL and other control chars, and is capped in length.
sub clean_header {
    my ($class, $v, $max) = @_;
    return '' unless defined $v;
    $v =~ s/[\r\n]+/ /g;
    $v =~ s/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]//g;
    $v =~ s/\s+/ /g;
    $v =~ s/^\s+|\s+$//g;
    $max ||= 200;
    $v = substr($v, 0, $max) if length($v) > $max;
    return $v;
}

sub valid_email {
    my ($class, $e) = @_;
    return 0 unless defined $e && length($e) <= 254;
    return 0 if $e =~ /[\r\n\s<>,;"]/;
    return $e =~ /^[A-Za-z0-9._%+'-]+\@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}$/ ? 1 : 0;
}


# Honeypot field name used by public HelpDesk / contact forms (`website`).
# Chat rarely sends it; if a bot fills it, fail closed (no ticket).
sub honeypot_filled {
    my ($class, $value) = @_;
    return 1 if defined $value && $value ne '';
    return 0;
}

# Same session key and IP rate files as HelpDesk public forms so both paths
# share one budget (3 submits / session / hour, 5 / IP / hour).
our $PUBLIC_RATE_SESSION_KEY = 'hd_public_submits';
our $PUBLIC_RATE_DIR         = '/tmp/comserv_hd_public_rate';
our $SESSION_RATE_PER_HOUR   = 3;
our $IP_RATE_PER_HOUR        = 5;

sub _sanitize_ip {
    my ($class, $ip) = @_;
    $ip = defined $ip ? "$ip" : 'unknown';
    $ip =~ s/[^0-9a-fA-F.:]/_/g;
    $ip = 'unknown' if $ip eq '';
    return $ip;
}

sub _client_ip {
    my ($class, $c) = @_;
    return 'unknown' unless $c;
    my $ip = eval {
        require Comserv::Util::ClientIP;
        Comserv::Util::ClientIP->from_c($c);
    };
    return $class->_sanitize_ip($ip) if defined $ip && $ip ne '';
    my $addr = eval { $c->req->address } || 'unknown';
    return $class->_sanitize_ip($addr);
}

sub session_rate_exceeded {
    my ($class, $c) = @_;
    return 0 unless $c && eval { $c->can('session') };
    my $now  = time();
    my $list = eval { $c->session->{$PUBLIC_RATE_SESSION_KEY} } || [];
    return 0 unless ref $list eq 'ARRAY';
    my @recent = grep { defined $_ && ($_ > $now - 3600) } @$list;
    return @recent >= $SESSION_RATE_PER_HOUR ? 1 : 0;
}

sub ip_rate_exceeded {
    my ($class, $c) = @_;
    my $ip   = $class->_client_ip($c);
    my $file = "$PUBLIC_RATE_DIR/$ip";
    return 0 unless -f $file;
    my $now = time();
    my $fh;
    open $fh, '<', $file or return 0;
    my $count = 0;
    while (my $line = <$fh>) {
        $line =~ s/^\s+|\s+$//g;
        next unless $line =~ /^\d+$/;
        $count++ if ($line + 0) > ($now - 3600);
    }
    close $fh;
    return $count >= $IP_RATE_PER_HOUR ? 1 : 0;
}

# Returns an error message when the shared honeypot or rate guard trips, else ''.
# $c may be a real Catalyst context or a test stub with session() / req().
sub submit_guard_error {
    my ($class, $c) = @_;
    return '' unless $c;
    my $hp = eval { $c->req->params->{website} };
    $hp = '' unless defined $hp;
    if ($class->honeypot_filled($hp)) {
        return 'Submission failed. Please try again.';
    }
    if ($class->session_rate_exceeded($c) || $class->ip_rate_exceeded($c)) {
        return 'Too many submissions. Please wait before trying again.';
    }
    return '';
}

sub record_submit {
    my ($class, $c) = @_;
    return unless $c && eval { $c->can('session') };
    my $now  = time();
    my $list = eval { $c->session->{$PUBLIC_RATE_SESSION_KEY} } || [];
    $list = [] unless ref $list eq 'ARRAY';
    push @$list, $now;
    @$list = grep { defined $_ && ($_ > $now - 3600) } @$list;
    $c->session->{$PUBLIC_RATE_SESSION_KEY} = $list;

    my $dir = $PUBLIC_RATE_DIR;
    unless (-d $dir) {
        mkdir $dir, 0700 or return;
    }
    my $ip   = $class->_client_ip($c);
    my $file = "$dir/$ip";
    my $fh;
    open $fh, '>>', $file or return;
    print {$fh} "$now\n";
    close $fh;
    return 1;
}


# ---- Learning from staff spam / not-spam marks (Shanta, Dec 22 2026) ----
# Staff mark tickets "spam" or "not spam" on /HelpDesk/admin/quarantine (and
# "Mark spam" on a ticket's staff page). The marks live on the tickets
# themselves (status 'spam' + metadata spam_feedback), so no new table.
# Words that show up in tickets marked spam add a little to the score of new
# submissions; words from tickets marked not spam count against them.
# Safety: common and short words are ignored, a word needs to appear in at
# least 2 spam tickets and beat its not-spam count by 2, each learned word is
# worth +1, and learned words together add at most LEARNED_CAP (3), which is
# below the quarantine threshold (5), so learned words alone never quarantine.
# A single learned word adds nothing: at least 2 different learned words must
# appear, so a guest with one ordinary link (score 4) is not quarantined by
# one learned word.
# Any failure while learning adds nothing and never blocks a submission.

our $LEARNED_CAP       = 3;
our $LEARNED_MIN_SPAM  = 2;   # distinct spam tickets a word must appear in
our $LEARNED_MIN_NET   = 2;   # spam tickets minus not-spam tickets, at least
our $LEARNED_CACHE_TTL = 60;  # seconds

# Prize / lottery lure wording (#88 BMASTER-20261221-5235). Points only when at
# least 2 different prize terms appear (one word such as "prize" is common in
# real messages, and a guest with one ordinary link already scores 4). Then +2
# per distinct term, at most PRIZE_CAP (+3) in total.
our $PRIZE_CAP = 3;
my @PRIZE_TERMS = (
    [ winner         => qr/\bwinners?\b/ ],
    [ you_won        => qr/\byou(?:'|\x{2019})?(?:ve|\s+have)\s+(?:won|been\s+selected)\b|\byou\s+won\b/ ],
    [ prize          => qr/\bprizes?\b/ ],
    [ awarded        => qr/\bawarded\b/ ],
    [ lottery        => qr/\blotter(?:y|ies)\b/ ],
    [ congratulations => qr/\bcongratulations\b|\bcongrats\b/ ],
    [ claim_your     => qr/\bclaim\s+(?:your|the|this)\b/ ],
);

sub prize_score {
    my ($class, $text) = @_;
    $text = lc($text // '');
    my @hit = map { $_->[0] } grep { $text =~ $_->[1] } @PRIZE_TERMS;
    my $pts = @hit >= 2 ? @hit * 2 : 0;
    $pts = $PRIZE_CAP if $pts > $PRIZE_CAP;
    return ($pts, \@hit);
}

my %STOP = map { $_ => 1 } qw(
    about above after again against also although always among another anyone anything around
    because been before being below between both cannot could does doing done down during each
    either else even ever every from further have having here hers herself himself however into
    itself just many more most much must myself only other others ought ours ourselves over same
    shall should since some such than that their theirs them themselves then there these they
    this those though through thus under until upon very were what whatever when whenever where
    whether which while whom whose will with within without would your yours yourself
    hello thanks thank please regards best dear http https www com net info mail email message
    subject ticket helpdesk contact website site page click link links reply sent
);

# Distinct candidate words of a ticket: lower-case letter words, 4+ chars,
# not common words. URLs, emails and numbers are dropped.
sub learn_tokens {
    my ($class, $text) = @_;
    $text = lc($text // '');
    $text =~ s{(?:https?://|www\.)\S+}{ }g;
    $text =~ s{\S+\@\S+}{ }g;
    my (%seen, @out);
    while ($text =~ /([a-z]{4,})/g) {
        my $w = $1;
        next if $STOP{$w} || $seen{$w}++;
        push @out, $w;
    }
    return \@out;
}

# learn_words(\@spam_texts, \@ham_texts) -> { word => { weight, spam, ham } }
sub learn_words {
    my ($class, $spam_texts, $ham_texts) = @_;
    my (%s, %h);
    for my $t (@{ $spam_texts || [] }) { $s{$_}++ for @{ $class->learn_tokens($t) } }
    for my $t (@{ $ham_texts  || [] }) { $h{$_}++ for @{ $class->learn_tokens($t) } }
    my %learned;
    for my $w (keys %s) {
        my ($sc, $hc) = ($s{$w}, $h{$w} || 0);
        next if $sc < $LEARNED_MIN_SPAM;
        next if $sc - $hc < $LEARNED_MIN_NET;
        $learned{$w} = { weight => 1, spam => $sc, ham => $hc };
    }
    return \%learned;
}

# Classify one ticket row for learning: 'spam', 'ham' or ''.
# examples: array of { status, subject, description, metadata (hash or json) }
sub label_example {
    my ($class, $status, $meta) = @_;
    $meta = {} unless ref $meta eq 'HASH';
    return 'spam' if ($status // '') eq 'spam';
    my $fb = $meta->{spam_feedback};
    my $label = ref $fb eq 'HASH' ? ($fb->{label} // '') : ($fb // '');
    return 'ham' if $label eq 'not_spam';
    my $qr = $meta->{quarantine_review};
    return 'ham' if ref $qr eq 'HASH' && ($qr->{action} // '') eq 'release';
    return '';
}

sub learn_from_examples {
    my ($class, $examples) = @_;
    my (@spam, @ham);
    for my $e (@{ $examples || [] }) {
        my $meta = $e->{metadata};
        if (!ref $meta) {
            require JSON;
            $meta = eval { JSON->new->decode($meta || '{}') } || {};
        }
        my $label = $class->label_example($e->{status}, $meta);
        next unless $label;
        my $text = join ' ', ($e->{subject} // ''), ($e->{description} // '');
        push @spam, $text if $label eq 'spam';
        push @ham,  $text if $label eq 'ham';
    }
    my $learned = $class->learn_words(\@spam, \@ham);
    return ($learned, { spam_tickets => scalar(@spam), ham_tickets => scalar(@ham) });
}

my ($LEARN_CACHE, $LEARN_CACHE_AT, $LEARN_STATS) = (undef, 0, {});

sub clear_learned_cache { ($LEARN_CACHE, $LEARN_CACHE_AT) = (undef, 0); return 1 }

# Read the staff marks from the tickets table. Read-only. Returns {} on any error.
sub learned_words_from_schema {
    my ($class, $schema, %opt) = @_;
    return $LEARN_CACHE if $LEARN_CACHE && !$opt{fresh} && (time - $LEARN_CACHE_AT) < $LEARNED_CACHE_TTL;
    my ($learned, $stats) = ({}, {});
    my $ok = eval {
        die "no schema\n" unless $schema;
        my @rows = $schema->resultset('SupportTicket')->search(
            { -or => [
                { status   => 'spam' },
                { metadata => { -like => '%spam_feedback%' } },
                { metadata => { -like => '%quarantine_review%' } },
            ] },
            { columns => [qw(status subject description metadata)], rows => 5000 },
        )->all;
        my @ex = map { { status => $_->status, subject => $_->subject,
                         description => $_->description, metadata => $_->metadata } } @rows;
        ($learned, $stats) = $class->learn_from_examples(\@ex);
        1;
    };
    return {} unless $ok;   # never cache or raise a failure
    ($LEARN_CACHE, $LEARN_CACHE_AT, $LEARN_STATS) = ($learned, time, $stats);
    return $learned;
}

sub learned_cap { return $LEARNED_CAP }
sub prize_cap { return $PRIZE_CAP }
sub default_threshold { return $DEFAULT_THRESHOLD }

sub learned_stats { return { %{ $LEARN_STATS || {} } } }

# learned_bonus($subject, $body, $learned) -> ($points, \@hit_words)
sub learned_bonus {
    my ($class, $subject, $body, $learned) = @_;
    return (0, []) unless ref $learned eq 'HASH' && keys %$learned;
    my @hit;
    for my $w (@{ $class->learn_tokens(join ' ', ($subject // ''), ($body // '')) }) {
        my $e = $learned->{$w} or next;
        push @hit, $w;
    }
    my $add = 0;
    # One learned word alone adds nothing (see header note).
    if (@hit >= 2) {
        $add += (ref $learned->{$_} eq 'HASH' ? ($learned->{$_}{weight} || 1) : ($learned->{$_} || 1)) for @hit;
    }
    $add = $LEARNED_CAP if $add > $LEARNED_CAP;
    return ($add, \@hit);
}

# Add the learned-word bonus to a verdict hash and recompute quarantine.
sub apply_learned {
    my ($class, $v, $subject, $body, $learned, $threshold) = @_;
    return $v unless ref $v eq 'HASH';
    $threshold = $DEFAULT_THRESHOLD unless defined $threshold;
    my ($add, $hits) = eval { $class->learned_bonus($subject, $body, $learned) };
    return $v unless $add;
    $v->{score} += $add;
    push @{ $v->{reasons} ||= [] }, "learned=$add:" . join(',', @$hits);
    $v->{quarantine} = 1 if $v->{score} >= $threshold;
    return $v;
}

1;
