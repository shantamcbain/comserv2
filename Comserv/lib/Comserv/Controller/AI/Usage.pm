package Comserv::Controller::AI::Usage;
use Moose;
use namespace::autoclean -except => [qw(try catch finally)];
use JSON qw(encode_json decode_json);
use Comserv::Util::Logging;
use Comserv::Model::AI2::UsageMonitor;

BEGIN { extends 'Catalyst::Controller' }

# namespace ai so Local names stay under /ai/*. Absolute Path() still used
# because the huge Controller::AI.pm already owns some of those names.
__PACKAGE__->config(namespace => 'ai');

# Explicit /ai/usage_* Paths so they register even when Controller::AI.pm
# (600k) failed to reload under -r. Do not duplicate these actions in AI.pm.
# Live JSON is also bridged from Controller::AI2::usage_live (/ai2/usage_live)
# because this file is new and the current :4006 process never loaded it.

has 'logging' => (
    is      => 'ro',
    lazy    => 1,
    default => sub { Comserv::Util::Logging->instance },
);

sub _is_operator {
    my ($self, $c) = @_;
    my $address  = $c->req->address // '';
    my $is_local = ($address eq '127.0.0.1' || $address eq '::1' || $address =~ /^192\.168\.1\./);
    my $roles    = $c->session->{roles} || [];
    $roles = [ split /,/, $roles ] unless ref $roles eq 'ARRAY';
    my $is_admin = grep { /^(admin|developer)$/i } @$roles;
    return ($is_local || $is_admin) ? 1 : 0;
}

sub _org {
    my ($self, $c) = @_;
    my $days    = $c->req->param('days') || 14;
    my $prov_f  = $c->req->param('provider') || '';
    my $site_f  = $c->req->param('site_id')  || '';
    my $model_f = $c->req->param('model') || '';
    return Comserv::Model::AI2::UsageMonitor->new->org_summary($c,
        days => $days, provider => $prov_f, site_id => $site_f, model => $model_f);
}

=head2 live

GET /ai/usage_live — JSON org summary (Hermes state.db + app ledger + agents).

=cut

sub live :Path('/ai/usage_live') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json; charset=utf-8');
    unless ($self->_is_operator($c) || $c->session->{user_id}) {
        $c->response->body(encode_json({ success => JSON::false, error => 'login required' }));
        return;
    }
    my $org = eval { $self->_org($c) };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'live', "$@");
        $c->response->body(encode_json({ success => JSON::false, error => 'summary failed' }));
        return;
    }
    # Model failover (AISYSTEM plan §5e) under org.fallover — admin/developer
    # sessions, or the LAN operator path with no logged-in user (the AI usage
    # monitor's daily eval). A logged-in member never gets it.
    if ($self->_can_see_fallover($c)) {
        $org->{fallover} = eval {
            Comserv::Model::AI2::UsageMonitor->new->fallover_summary($c, days => ($c->req->param('days') || 14));
        } || { errors => [ "fallover summary failed: " . ($@ || 'unknown') ] };
        # Health: guard switch, meter staleness, own SuperGrok estimate,
        # Ollama, stale-server preflight (org.health); unified usage stays
        # on the page only.
        $org->{health} = eval {
            my $h = Comserv::Model::AI2::UsageMonitor->new->ai_health($c, days => ($c->req->param('days') || 14));
            delete $h->{unified};
            delete $h->{estimator}{csrf} if ref $h->{estimator} eq 'HASH';
            $h;
        } || { errors => [ "ai_health failed: " . ($@ || 'unknown') ] };
    }
    $c->response->body(encode_json({ success => JSON::true, org => $org }));
}

=head2 pacing_json

GET /ai/usage_pacing_json - just the Super Grok pacing block (daily budget,
alerts, meter). Same access as /ai/usage_live. Read by
~/.hermes/scripts/supergrok_daily_guard.py every 5 min (the daily switch owner).

=cut

sub pacing_json :Path('/ai/usage_pacing_json') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json; charset=utf-8');
    unless ($self->_is_operator($c) || $c->session->{user_id}) {
        $c->response->body(encode_json({ success => JSON::false, error => 'login required' }));
        return;
    }
    my $sp = eval { Comserv::Model::AI2::UsageMonitor->new->supergrok_pacing($c) };
    if (!$sp) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'pacing_json', "$@");
        $c->response->body(encode_json({ success => JSON::false, error => 'pacing failed' }));
        return;
    }
    # Oct 13 2026 (Shanta): Grok Bot usage next to Super Grok. Display only.
    my $gb = eval { $self->_grok_bot_pace($c) } || { ok => 0, line => 'Grok Bot: estimate failed' };
    $c->response->body(encode_json({ success => JSON::true, supergrok_pacing => $sp, grok_bot => $gb }));
}

sub _grok_bot_pace {
    my ($self, $c) = @_;
    require Comserv::Util::AI::UsageEstimator;
    my $root = $c->path_to('') . ''; $root =~ s{/$}{};
    my $est = eval { (grep { ($_->{consumer} // '') eq 'grok_bot' } @{ Comserv::Model::AI2::UsageMonitor->new->usage_estimator($c)->{consumers} || [] })[0] };
    my @rd = grep { $_->{consumer} eq 'grok_bot' } @{ Comserv::Util::AI::UsageEstimator::read_readings($root) };
    return Comserv::Util::AI::UsageEstimator::grok_bot_pace(est => $est, readings => \@rd);
}

sub _can_see_fallover {
    my ($self, $c) = @_;
    my $roles = $c->session->{roles} || [];
    $roles = [ split /,/, $roles ] unless ref $roles eq 'ARRAY';
    return 1 if grep { /^(admin|developer)$/i } @$roles;
    return 0 if $c->session->{user_id};
    return $self->_is_operator($c) ? 1 : 0;
}

=head2 ingest

POST /ai/usage_ingest — LAN/operator ingest (grok_bot / daily_eval / hermes).

=cut

sub ingest :Path('/ai/usage_ingest') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json; charset=utf-8');
    unless ($self->_is_operator($c)) {
        $c->response->body(encode_json({ success => JSON::false, error => 'operator / LAN only' }));
        return;
    }
    my $body = {};
    if (($c->req->content_type || '') =~ /json/i) {
        if (ref $c->req->body_data eq 'HASH') {
            $body = $c->req->body_data;
        }
        else {
            $body = eval { decode_json($c->req->body || '{}') } || {};
        }
    }
    $body = {} unless ref $body eq 'HASH';
    my %args;
    for my $k (qw(source request_type provider model prompt_tokens completion_tokens
                  total_tokens estimated_cost_usd status error_message user_id site_id evaluation)) {
        $args{$k} = $body->{$k} // $c->req->param($k);
    }
    $args{metadata} = $body->{metadata} if ref $body->{metadata} eq 'HASH';
    # Form posts (supergrok_daily_guard.py) send metadata as a JSON string.
    if (!$args{metadata} && defined(my $m = $c->req->param('metadata'))) {
        my $d = eval { decode_json($m) };
        $args{metadata} = $d if ref $d eq 'HASH';
    }
    my $r = Comserv::Model::AI2::UsageMonitor->new->ingest($c, %args);
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'ingest',
        "source=" . ($args{source}||'?') . " model=" . ($args{model}||'?') . " ok=" . ($r->{ok} ? 1 : 0));
    $c->response->body(encode_json({
        success => $r->{ok} ? JSON::true : JSON::false,
        error   => $r->{error},
        source  => $r->{source},
    }));
}

=head2 kill

POST /ai/usage_kill — kill/unkill a model (operator).

=cut

sub kill :Path('/ai/usage_kill') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json; charset=utf-8');
    unless ($self->_is_operator($c)) {
        $c->response->body(encode_json({ success => JSON::false, error => 'operator only' }));
        return;
    }
    require Comserv::Model::AI2::KillSwitch;
    my $ks = Comserv::Model::AI2::KillSwitch->new;
    my $action   = $c->req->param('action') || 'kill';
    my $provider = $c->req->param('provider') || '';
    my $model    = $c->req->param('model') || '';
    my $result;
    if ($action eq 'unkill') {
        $result = $ks->unkill($c, provider => $provider, model => $model);
    }
    else {
        $result = $ks->kill($c,
            provider => $provider,
            model    => $model,
            reason   => $c->req->param('reason') || 'other',
            notes    => $c->req->param('notes') || '',
            by       => $c->session->{username} || 'operator',
        );
    }
    $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'kill',
        "action=$action $provider/$model ok=" . ($result->{ok} ? 1 : 0));
    $c->response->body(encode_json({
        success => $result->{ok} ? JSON::true : JSON::false,
        error   => $result->{error},
        killed  => $result->{killed} || [],
    }));
}

=head2 page

GET /ai/usage_org — HTML monitor on the satellite controller (not the 600k AI.pm).
/ai/usage stays on Controller::AI until that process is replaced; this path is
the migrated home.

=cut

sub page :Path('/ai/usage_org') :Args(0) {
    my ($self, $c) = @_;
    my $username = $c->session->{username} || 'Guest';
    my $site_id  = $c->session->{SiteID};
    my $roles    = $c->session->{roles} || [];
    $roles = [ split /,/, $roles ] unless ref $roles eq 'ARRAY';
    my $is_admin = grep { /^admin$/i } @$roles;
    my $days   = $c->req->param('days') || 14;
    my $prov_f = $c->req->param('provider') || '';
    my $site_f = $c->req->param('site_id')  || ($is_admin ? '' : $site_id);
    my $model_f= $c->req->param('model') || '';
    my $org = eval { $self->_org($c) };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'page', "$@");
        $org = { errors => ['summary failed'], totals => {}, hermes => {}, agents => [] };
    }
    my $ledger_monitor;
    my $eval_summary;
    if ($is_admin) {
        $ledger_monitor = eval {
            # Honor the requested window. This was pinned to 14 days, which is
            # why no view could show less than two weeks.
            Comserv::Model::AI2::UsageMonitor->new->ledger_summary($c, days => $days);
        };
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'page',
            "Ledger monitor failed: $@") if $@;
        $eval_summary = eval {
            require Comserv::Model::AI2::EvalReports;
            Comserv::Model::AI2::EvalReports->new->latest_summary($c);
        };
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'page',
            "Eval summary failed: $@") if $@;
    }
    my $ai_health = $is_admin ? eval { Comserv::Model::AI2::UsageMonitor->new->ai_health($c, days => $days, pacing_jobs => ($c->req->param("pacing_jobs") ? 1 : 0)) } : undef;
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'page', "ai_health failed: $@") if $is_admin && $@;
    my @providers = qw(ollama grok supergrok openrouter openai hermes xai-oauth opencode-free);
    my @sites;
    if ($is_admin) {
        eval {
            @sites = map { { id => $_->id, name => $_->name || 'Site '.$_->id } }
                     $c->model('DBEncy')->schema->resultset('Site')->search({}, { rows => 50, order_by => 'name' })->all;
        };
    }
    $c->stash(
        template         => 'ai/usage.tt',
        page_title       => 'AI Usage & Activity Monitor',
        org              => $org,
        provider_status  => {},
        filters          => { days => $days, provider => $prov_f, site_id => $site_f, model => $model_f },
        providers        => \@providers,
        sites            => \@sites,
        is_admin         => $is_admin ? 1 : 0,
        current_site     => $site_id,
        username         => $username,
        ledger_monitor   => $ledger_monitor,
        eval_summary     => $eval_summary,
        ai_health        => $ai_health,
    );
}


=head2 reading

POST /ai/usage_reading — admin-only manual usage reading (consumer, value,
used/left, timestamp, source) for the usage estimator. Stored as spoken in
data/ai_usage_readings.jsonl (no new table). CSRF: session ai_eval_csrf.

=cut

sub reading :Path('/ai/usage_reading') :Args(0) {
    my ($self, $c) = @_;
    my $roles = $c->session->{roles} || [];
    $roles = [ split /,/, $roles ] unless ref $roles eq 'ARRAY';
    my $back = '/ai/usage';
    unless ($c->session->{username} && grep { /^admin$/i } @$roles) {
        $c->response->status(403);
        $c->response->body('Admin only');
        return;
    }
    unless ($c->req->method eq 'POST') {
        $c->response->status(405);
        $c->response->body('POST only');
        return;
    }
    my $want = $c->session->{ai_eval_csrf} // '';
    my $got  = $c->req->body_params->{csrf_token} // '';
    unless (length $want && length $got && $got eq $want) {
        $c->response->status(403);
        $c->response->body('Bad or missing CSRF token — reload /ai/usage and try again');
        return;
    }
    require Comserv::Util::AI::UsageEstimator;
    my %p = map { ($_ => scalar $c->req->body_params->{$_}) } qw(consumer value kind at reset_at reset_in_hours source note);
    my ($rd, $err) = Comserv::Util::AI::UsageEstimator::make_reading(%p, entered_by => $c->session->{username});
    my $root = $c->path_to('') . '';
    $root =~ s{/$}{};
    $err ||= Comserv::Util::AI::UsageEstimator::append_reading($root, $rd) if $rd;
    $self->logging->log_with_details($c, $err ? 'warn' : 'info', __FILE__, __LINE__, 'reading',
        $err ? "reading rejected: $err" : "reading $rd->{consumer}=$rd->{value} $rd->{kind} at $rd->{at_pt} by " . ($c->session->{username} // '?'));
    require URI::Escape;
    $c->response->redirect($back . ($err ? '?reading_error=' . URI::Escape::uri_escape($err) : '?reading=saved') . '#usage-estimator');
}

=head2 pacing_toggle

POST /ai/usage_pacing_toggle - admin-only Super Grok auto-queue switch
(data/supergrok_pacing.json, default OFF). CSRF: session ai_eval_csrf.

=cut

sub pacing_toggle :Path('/ai/usage_pacing_toggle') :Args(0) {
    my ($self, $c) = @_;
    my $roles = $c->session->{roles} || [];
    $roles = [ split /,/, $roles ] unless ref $roles eq 'ARRAY';
    unless ($c->session->{username} && grep { /^admin$/i } @$roles) {
        $c->response->status(403); $c->response->body('Admin only'); return;
    }
    unless ($c->req->method eq 'POST') {
        $c->response->status(405); $c->response->body('POST only'); return;
    }
    my $want = $c->session->{ai_eval_csrf} // '';
    my $got  = $c->req->body_params->{csrf_token} // '';
    unless (length $want && length $got && $got eq $want) {
        $c->response->status(403); $c->response->body('Bad or missing CSRF token - reload /ai/usage and try again'); return;
    }
    my $on  = ($c->req->body_params->{auto_queue} // '') eq '1' ? 1 : 0;
    my $err = Comserv::Model::AI2::UsageMonitor->new->set_auto_queue($c, $on, $c->session->{username});
    $self->logging->log_with_details($c, $err ? 'warn' : 'info', __FILE__, __LINE__, 'pacing_toggle',
        $err ? "auto-queue toggle failed: $err" : 'Super Grok auto-queue ' . ($on ? 'ON' : 'OFF') . ' by ' . $c->session->{username});
    $c->response->redirect('/ai/usage?pacing=' . ($err ? 'error' : 'saved') . '#supergrok-pacing');
}


=head2 auto_reading

POST /ai/usage_auto - grok.com usage add-on (Firefox Dev Edition) posts the
Super Grok Build/Chat % and Grok Bot % it read. Loopback only, JSON body, and
header X-Comserv-Grokcom: 1 (forces a CORS preflight, so web pages cannot
send it; the add-on can). Hands the numbers to script/firefox-grokcom-usage/
native_host.py so the files written are the same as the native path.
Oct 14 2026.

=cut

sub auto_reading :Path('/ai/usage_auto') :Args(0) {
    my ($self, $c) = @_;
    my $res = $c->response;
    $res->content_type('application/json');
    my $addr = $c->req->address // '';
    unless ($addr =~ /^(?:127\.|::1$|::ffff:127\.)/) {
        $res->status(403); $res->body('{"ok":false,"error":"loopback only"}'); return;
    }
    unless ($c->req->method eq 'POST' && ($c->req->header('X-Comserv-Grokcom') // '') eq '1') {
        $res->status(405); $res->body('{"ok":false,"error":"POST with X-Comserv-Grokcom: 1 only"}'); return;
    }
    require JSON::MaybeXS;
    my $raw = '';
    # FD-leak fix 2026-10-16: HTTP::Body buffers each POST into a /tmp File::Temp
    # that stayed open (1008 of 1023 FDs were add-on posts). Read, then close+unlink.
    if (my $fh = $c->req->body) {
        if (ref $fh) {
            local $/; seek($fh, 0, 0); $raw = <$fh> // '';
            my $fn = eval { "$fh" =~ m{^/} ? "$fh" : $fh->filename };
            close $fh;
            unlink $fn if defined $fn && $fn =~ m{^/tmp/};
        } else { $raw = $fh; }
    }
    my $msg = eval { JSON::MaybeXS::decode_json($raw) };
    unless (ref $msg eq 'HASH') {
        my $why = '';
        if ($@) {
            $why = "$@";
            $why =~ s/\s+/ /g;
            $why =~ s/[^\x20-\x7e]//g;
            $why = substr($why, 0, 120);
            $why = " $why" if length $why;
        }
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'auto_reading',
            "grokcom add-on post rejected: bad json$why");
        $res->status(400); $res->body('{"ok":false,"error":"bad json"}'); return;
    }
    my %clean;
    for my $k (qw(build chat bot)) {
        my $v = $msg->{$k};
        $clean{$k} = (defined $v && $v =~ /^\d{1,3}(?:\.\d+)?$/ && $v <= 100) ? 0 + $v : undef;
    }
    for my $k (qw(bot_reset supergrok_reset at reason)) {
        my $v = $msg->{$k};
        if (!defined $v || ref $v) { $clean{$k} = undef; next; }
        my $s = "$v";
        $s =~ s/[^\x20-\x7e]//g;
        $clean{$k} = substr($s, 0, 80);
    }
    # 1.4.9: the add-on posts this instead of numbers when grok.com is a login
    # wall or the Usage panel never appeared. Epoch seconds, not an ISO string.
    if (defined $msg->{status} && !ref $msg->{status} && $msg->{status} eq 'needs_login') {
        $clean{status} = 'needs_login';
        if (defined $msg->{at} && !ref $msg->{at} && $msg->{at} =~ /^\d{9,12}$/) {
            $clean{at} = 0 + $msg->{at};
        }
    }
    my $root = $c->path_to('') . ''; $root =~ s{/$}{};
    my $host = "$root/script/firefox-grokcom-usage/native_host.py";
    require IPC::Open2;
    my $json = JSON::MaybeXS::encode_json(\%clean);
    my $out = '';
    my $ok = eval {
        my $pid = IPC::Open2::open2(my $rd, my $wr, '/usr/bin/python3', $host);
        binmode $wr; binmode $rd;
        print {$wr} pack('V', length $json) . $json; close $wr;
        local $/; my $buf = <$rd> // ''; close $rd; waitpid($pid, 0);
        $out = length($buf) > 4 ? substr($buf, 4) : '{"ok":false,"error":"no reply"}';
        1;
    };
    my $host_err = $@;
    unless ($ok) {
        $out = '{"ok":false,"error":"host failed"}';
        $host_err = '' unless defined $host_err;
        $host_err =~ s/\s+/ /g;
        $host_err =~ s/[^\x20-\x7e]//g;
        $host_err = substr($host_err, 0, 120);
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'auto_reading',
            "grokcom native host failed: $host_err");
    }
    my $needs_login = ($clean{status} // '') eq 'needs_login';
    my $at_log = (defined $clean{at} && $clean{at} =~ /^\d{9,12}$/) ? $clean{at} : '?';
    $self->logging->log_with_details($c, $needs_login ? 'warn' : 'info', __FILE__, __LINE__, 'auto_reading',
        $needs_login
            ? "grokcom add-on needs_login at $at_log"
                . " - log in to grok.com; last Build/Chat/Bot numbers kept. host reply: $out"
            : "grokcom add-on post $json -> $out");
    $res->body($out);
}

__PACKAGE__->meta->make_immutable;
1;
