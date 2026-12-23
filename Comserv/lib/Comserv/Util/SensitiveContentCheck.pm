package Comserv::Util::SensitiveContentCheck;

use strict;
use warnings;

use JSON qw(decode_json);
use Comserv::Util::Logging;

our $DEFAULT_MODEL   = 'gemma4-64k:latest';
our $DEFAULT_TIMEOUT = 45;
our $MAX_AI_CHARS    = 14000;

# ============================================================================
# Shared sensitive-information checker for Page saves and Newsletter copy/save.
#
# 1. Fixed pattern pass runs first (always, even if AI is unavailable).
#    - Clear secrets (passwords, private keys, API keys/tokens, credential URIs,
#      JWTs, Bearer headers) -> severity => 'block' (never overridable).
#    - Internal infra (private IPs, .local/.internal hosts, dev ports, server
#      paths), personal contact info (emails, phones — beekeeping sites
#      legitimately publish contact details), commit hashes, and internal-note
#      markers -> severity => 'warn' (editor can review and knowingly override).
# 2. Local AI pass via Comserv::Model::AI2::Provider::Ollama (gemma4-64k:latest)
#    so draft text is never sent to a paid or external provider.
#    - Already-detected 'block' secrets are redacted before sending to Ollama.
#    - AI findings are capped at 'warn'. Only the pattern pass may block a save.
#    - If Ollama is unreachable or errors, pattern checks still apply and
#      ai_notice explains that the AI pass did not run.
# 3. Never logs raw matched sensitive values and never silently rewrites text.
# ============================================================================

sub check {
    my ($class, $c, %opts) = @_;

    my $fields = $opts{fields};
    if (!$fields || ref($fields) ne 'HASH') {
        $fields = { body => ($opts{text} // '') };
    }

    my $sitename = $opts{sitename} // '';
    my $skip_ai  = $opts{skip_ai}  ? 1 : 0;
    my $model    = $opts{model}    || $DEFAULT_MODEL;
    my $timeout  = $opts{ai_timeout} || $DEFAULT_TIMEOUT;

    my @findings;
    my %scrubbed_fields;

    for my $field (sort keys %$fields) {
        my $raw = $fields->{$field};
        next unless defined $raw && length $raw;

        my ($field_findings, $scrubbed) = $class->_scan_patterns($field, $raw);
        push @findings, @$field_findings;
        $scrubbed_fields{$field} = $scrubbed;
    }

    my $ai_ran    = 0;
    my $ai_status = 'skipped';
    my $ai_notice = '';

    my $combined_for_ai = join(
        "\n\n",
        map  { "[$_]\n" . $scrubbed_fields{$_} }
        grep { defined $scrubbed_fields{$_} && $scrubbed_fields{$_} =~ /\S/ }
        sort keys %scrubbed_fields
    );

    if (!$skip_ai && length $combined_for_ai) {
        my $ai_res = $class->_run_ai_pass(
            $c,
            text      => $combined_for_ai,
            sitename  => $sitename,
            model     => $model,
            timeout   => $timeout,
            ai_runner => $opts{ai_runner},
        );
        $ai_ran    = $ai_res->{ai_ran}    ? 1 : 0;
        $ai_status = $ai_res->{ai_status} // 'error';
        $ai_notice = $ai_res->{ai_notice} // '';
        if ($ai_res->{findings} && ref($ai_res->{findings}) eq 'ARRAY') {
            push @findings, @{ $ai_res->{findings} };
        }
    } elsif ($skip_ai) {
        $ai_status = 'skipped';
        $ai_notice = 'AI sensitive-information check was skipped. Pattern checks were still applied.';
    } else {
        $ai_ran    = 1;
        $ai_status = 'empty';
    }

    @findings = $class->_dedupe_findings(\@findings);

    my $block_count  = scalar grep { ($_->{severity} // '') eq 'block' } @findings;
    my $warn_count   = scalar grep { ($_->{severity} // '') eq 'warn'  } @findings;
    my $blocked      = $block_count > 0 ? 1 : 0;
    my $has_warnings = $warn_count > 0  ? 1 : 0;

    my $summary = _build_summary($block_count, $warn_count, $ai_ran, $ai_notice);

    # Log only counts and categories — NEVER matched sensitive values or excerpts.
    if ($c && ($blocked || $has_warnings || !$ai_ran)) {
        my %cats;
        $cats{ $_->{category} // 'other' }++ for @findings;
        my $cat_str = join(',', map { "$_:$cats{$_}" } sort keys %cats) || 'none';
        eval {
            Comserv::Util::Logging->instance->log_with_details(
                $c, ($blocked ? 'warn' : 'info'), __FILE__, __LINE__, 'sensitive_content_check',
                "sitename=$sitename blocked=$block_count warnings=$warn_count ai_ran=$ai_ran ai_status=$ai_status categories=$cat_str"
            );
        };
    }

    return {
        ok           => (!$blocked && !$has_warnings) ? 1 : 0,
        blocked      => $blocked,
        has_warnings => $has_warnings,
        block_count  => $block_count,
        warn_count   => $warn_count,
        findings     => \@findings,
        ai_ran       => $ai_ran,
        ai_status    => $ai_status,
        ai_model     => $model,
        ai_notice    => $ai_notice,
        summary      => $summary,
    };
}

sub can_save {
    my ($class, $result, $confirm_warnings) = @_;
    return (1, undef) unless $result && ref($result) eq 'HASH';
    if ($result->{blocked}) {
        return (0, 'Blocked: sensitive secrets or credentials were detected. Remove them before saving.');
    }
    if ($result->{has_warnings} && !$confirm_warnings) {
        return (0, 'Review required: potential sensitive or internal content was detected. Review the warnings and confirm to save anyway.');
    }
    return (1, undef);
}

sub _build_summary {
    my ($blocks, $warns, $ai_ran, $ai_notice) = @_;
    my @parts;
    push @parts, "$blocks blocking secret(s) detected" if $blocks;
    push @parts, "$warns warning(s) to review"         if $warns;
    push @parts, 'No sensitive content detected'       if !$blocks && !$warns;
    push @parts, $ai_notice if !$ai_ran && $ai_notice;
    return join('. ', @parts) . '.';
}

sub _redact_token {
    my ($val) = @_;
    return '[REDACTED]' unless defined $val && length $val;
    if (length($val) <= 8) {
        return '[REDACTED]';
    }
    return substr($val, 0, 4) . '...[REDACTED]';
}

sub _safe_excerpt {
    my ($text, $start, $len, $mask_secret) = @_;
    my $ctx_before = 24;
    my $ctx_after  = 24;
    my $s = $start - $ctx_before;
    $s = 0 if $s < 0;
    my $match_str = substr($text, $start, $len);
    my $before    = substr($text, $s, $start - $s);
    my $after_pos = $start + $len;
    my $after     = $after_pos < length($text) ? substr($text, $after_pos, $ctx_after) : '';

    my $shown = $mask_secret ? _redact_token($match_str) : $match_str;
    $shown = substr($shown, 0, 60) . '...' if length($shown) > 63;

    my $ex = ($s > 0 ? '...' : '') . $before . $shown . $after . ($after_pos + $ctx_after < length($text) ? '...' : '');
    $ex =~ s/[\r\n\t]+/ /g;
    $ex =~ s/\s{2,}/ /g;
    return $ex;
}

sub _scan_patterns {
    my ($class, $field, $text) = @_;
    my @findings;
    my $scrubbed = $text;

    # ---- BLOCK rules (clear secrets / credentials — never overridable) ----
    my @block_rules = (
        {
            category => 'private_key',
            reason   => 'Private cryptographic key block detected.',
            regex    => qr/-----BEGIN\s+(?:RSA\s+|EC\s+|DSA\s+|OPENSSH\s+|PGP\s+)?PRIVATE\s+KEY-----/i,
        },
        {
            category => 'api_token',
            reason   => 'GitHub personal/app access token detected.',
            regex    => qr/\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b|\bgithub_pat_[A-Za-z0-9_]{20,}\b/,
        },
        {
            category => 'api_token',
            reason   => 'AWS access key ID detected.',
            regex    => qr/\bAKIA[0-9A-Z]{16}\b/,
        },
        {
            category => 'api_token',
            reason   => 'Slack token detected.',
            regex    => qr/\bxox[baprs]-[A-Za-z0-9-]{10,}\b/,
        },
        {
            category => 'api_token',
            reason   => 'Stripe live API key detected.',
            regex    => qr/\b[sr]k_live_[A-Za-z0-9]{16,}\b/,
        },
        {
            category => 'api_token',
            reason   => 'API secret key (OpenAI/Anthropic/xAI style) detected.',
            regex    => qr/\b(?:sk-(?:proj-|ant-)?|xai-)[A-Za-z0-9_-]{20,}\b/,
        },
        {
            category => 'api_token',
            reason   => 'JSON Web Token (JWT) detected.',
            regex    => qr/\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b/,
        },
        {
            category => 'credential',
            reason   => 'Authorization Bearer token header detected.',
            regex    => qr/\bAuthorization\s*:\s*Bearer\s+[A-Za-z0-9._~+\/-]{12,}=*/i,
        },
        {
            category => 'credential',
            reason   => 'Embedded credentials in connection URI detected.',
            regex    => qr/\b(?:mysql|mariadb|postgres(?:ql)?|mongodb(?:\+srv)?|redis|amqp|smtp|smtps|ftp|sftp|https?):\/\/[^\s\/:@]{1,64}:[^\s\/@]{4,128}\@[^\s\/]+/i,
        },
        {
            category => 'credential',
            reason   => 'Hardcoded password, secret, or API key assignment detected.',
            regex    => qr/(?<![A-Za-z0-9_])(?:db_?pass(?:word)?|mysql_?pass(?:word)?|root_?pass(?:word)?|sudo_?pass(?:word)?|smtp_?pass(?:word)?|api_?key|apikey|api_?secret|client_?secret|access_?token|auth_?token|secret_?key|private_?key|signing_?key|encryption_?key|password|passwd)\s*(?:=|:)\s*['"]?(?!\s*(?:your[_-]|changeme|placeholder|example|<|\$\{?|\*|\[REDACTED\]))[A-Za-z0-9_!@#\$\%^&*+=~\/.-]{8,}['"]?/i,
        },
    );

    for my $rule (@block_rules) {
        while ($text =~ /$rule->{regex}/g) {
            my $start = $-[0];
            my $len   = $+[0] - $-[0];
            push @findings, {
                severity => 'block',
                source   => 'pattern',
                category => $rule->{category},
                reason   => $rule->{reason},
                excerpt  => _safe_excerpt($text, $start, $len, 1),
                field    => $field,
            };
        }
        $scrubbed =~ s/$rule->{regex}/[REDACTED_SECRET]/g;
    }

    # ---- WARN rules (internal details, contacts, notes — editor can override) ----
    my @warn_rules = (
        {
            category => 'internal_ip',
            reason   => 'Private or loopback IP address detected (may expose internal network topology).',
            regex    => qr/\b(?:192\.168\.\d{1,3}\.\d{1,3}|10\.\d{1,3}\.\d{1,3}\.\d{1,3}|172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}|127\.0\.0\.1)(?::\d{2,5})?\b/,
        },
        {
            category => 'internal_host',
            reason   => 'Internal hostname or local dev port detected.',
            regex    => qr/\b(?:[A-Za-z0-9-]+\.(?:local|internal|lan|home\.arpa)|localhost)(?::\d{2,5})?\b/i,
        },
        {
            category => 'internal_port',
            reason   => 'Internal service/dev port number in host/URL detected.',
            regex    => qr/(?:https?:\/\/)?[A-Za-z0-9.-]+:(?:3001|3306|3307|4006|4009|4015|5000|5432|6379|8080|11434)\b/i,
        },
        {
            category => 'server_path',
            reason   => 'Server or workstation filesystem path detected.',
            regex    => qr/(?:(?<![A-Za-z0-9])~\/\.[A-Za-z0-9._\/-]+|(?<![A-Za-z0-9:])\/(?:home|root|etc|var|opt|srv|workspace|cursor)\/[A-Za-z0-9._\/-]+|\b[A-Za-z]:\\Users\\[^\s"'<>]+)/,
        },
        {
            category => 'personal_contact',
            reason   => 'Email address detected (confirm this contact should be public).',
            regex    => qr/\b[A-Za-z0-9._%+-]+\@(?!example\.(?:com|org|net)\b)[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/i,
        },
        {
            category => 'personal_contact',
            reason   => 'Phone number detected (confirm this contact should be public).',
            regex    => qr/(?<!\d)(?:\+?1[-.\s]?)?\(?\d{3}\)?[-.\s]\d{3}[-.\s]\d{4}(?!\d)/,
        },
        {
            category => 'commit_hash',
            reason   => 'Git commit hash reference detected (usually internal developer detail).',
            regex    => qr/\b[0-9a-f]{40}\b|\b(?:commit|sha|rev)\s+[0-9a-f]{7,12}\b/i,
        },
        {
            category => 'internal_note',
            reason   => 'Internal note or unpublished draft marker detected.',
            regex    => qr/(?:\b(?:INTERNAL\s+NOTE|DO\s+NOT\s+PUBLISH|EDITOR\s+ONLY|STAFF\s+ONLY|ADMIN\s+ONLY|PAGE_URL_TBD)\b|\b(?:TODO|FIXME|XXX)\s*:|\[\s*TBD\s*\]|<!--\s*(?:internal|editor|staff|todo|note)\b[^>]*-->|^\s*(?:Internal\s+)?Sources\s*:)/im,
        },
    );

    for my $rule (@warn_rules) {
        while ($text =~ /$rule->{regex}/g) {
            my $start = $-[0];
            my $len   = $+[0] - $-[0];
            push @findings, {
                severity => 'warn',
                source   => 'pattern',
                category => $rule->{category},
                reason   => $rule->{reason},
                excerpt  => _safe_excerpt($text, $start, $len, 0),
                field    => $field,
            };
        }
    }

    return (\@findings, $scrubbed);
}

sub _run_ai_pass {
    my ($class, $c, %opts) = @_;
    my $text     = $opts{text}     // '';
    my $sitename = $opts{sitename} // '';
    my $model    = $opts{model}    || $DEFAULT_MODEL;
    my $timeout  = $opts{timeout}  || $DEFAULT_TIMEOUT;

    if (length($text) > $MAX_AI_CHARS) {
        $text = substr($text, 0, $MAX_AI_CHARS) . "\n...[truncated for AI review]";
    }

    my $system_prompt = <<'PROMPT';
You are a sensitive-information reviewer for a multi-site publishing and newsletter CMS.
Analyze the provided draft content for information that should NOT accidentally be published in a public page or newsletter.

Return ONLY valid JSON with this exact shape:
{"findings":[{"severity":"warn","category":"...","reason":"...","excerpt":"...","field":"..."}]}

Rules:
- severity is always "warn". A separate pattern pass already blocks secrets, and your findings must stay overridable. Do not use "block".
- Flag internal infrastructure (private IPs, internal hostnames/ports, server file paths), internal staff/editor notes, unpublished draft reminders, private personal information, or public contact details (emails, phone numbers, physical addresses). Beekeeping and community sites often publish contact details, so those are warnings, not secrets.
- If the content is normal public-facing documentation, app UI routes (like /pages/create or /mail/newsletter), or user-facing feature explanations with no sensitive information, return {"findings":[]}.
- Do NOT rewrite the content. Keep excerpts short (under 80 chars). Return JSON only, with no markdown fences or extra commentary.
PROMPT

    my $user_prompt = "Site: " . ($sitename || 'unknown') . "\n\nContent to review:\n" . $text;

    my $messages = [
        { role => 'system', content => $system_prompt },
        { role => 'user',   content => $user_prompt },
    ];

    my $resp;
    if ($opts{ai_runner} && ref($opts{ai_runner}) eq 'CODE') {
        $resp = eval { $opts{ai_runner}->($messages, $model, $timeout) };
        if ($@) {
            return {
                ai_ran    => 0,
                ai_status => 'error',
                ai_notice => 'AI sensitive-information check failed to run; pattern checks were still applied.',
                findings  => [],
            };
        }
    } else {
        my $provider;
        if ($c && eval { $c->can('model') }) {
            $provider = eval { $c->model('AI2::Provider::Ollama') };
        }
        if (!$provider) {
            eval {
                require Comserv::Model::AI2::Provider::Ollama;
                $provider = Comserv::Model::AI2::Provider::Ollama->new();
            };
        }
        if (!$provider) {
            return {
                ai_ran    => 0,
                ai_status => 'unavailable',
                ai_notice => 'Local Ollama AI provider is unavailable; pattern checks were still applied.',
                findings  => [],
            };
        }

        my %chat_args = (
            messages => $messages,
            model    => $model,
            timeout  => $timeout,
        );
        my ($rhost, $rport, $reachable) = eval { $provider->resolve_host($c) };
        if (!$reachable && eval { $provider->check_connection($c, '127.0.0.1', $rport || 11434) }) {
            $chat_args{host} = '127.0.0.1';
            $chat_args{port} = $rport || 11434;
        }
        $resp = eval { $provider->chat($c, %chat_args) };
        if ($@ || !$resp || ref($resp) ne 'HASH') {
            return {
                ai_ran    => 0,
                ai_status => 'error',
                ai_notice => 'Local Ollama AI check did not complete; pattern checks were still applied.',
                findings  => [],
            };
        }
    }

    unless ($resp->{success}) {
        my $why = $resp->{unreachable}
            ? 'Local Ollama is unreachable'
            : 'Local Ollama AI check returned an error';
        return {
            ai_ran    => 0,
            ai_status => ($resp->{unreachable} ? 'unavailable' : 'error'),
            ai_notice => "$why; pattern checks were still applied.",
            findings  => [],
        };
    }

    my $raw = $resp->{response} // '';
    my $parsed = _parse_ai_json($raw);
    if (!$parsed || ref($parsed) ne 'HASH' || ref($parsed->{findings}) ne 'ARRAY') {
        return {
            ai_ran    => 0,
            ai_status => 'parse_error',
            ai_notice => 'Local Ollama returned an unreadable response; pattern checks were still applied.',
            findings  => [],
        };
    }

    my @ai_findings;
    for my $f (@{ $parsed->{findings} }) {
        next unless ref($f) eq 'HASH';
        # LLM output is non-deterministic. A false "block" would permanently
        # stop a save, so every AI finding is stored as a confirmable warning.
        # Pattern rules remain the only source of severity 'block'.
        my $sev = 'warn';
        my $cat = lc($f->{category} // 'ai_review');
        my $reason  = $f->{reason}  // 'Flagged by AI sensitive-information review.';
        my $excerpt = $f->{excerpt} // '';
        $excerpt =~ s/[\r\n\t]+/ /g;
        $excerpt = substr($excerpt, 0, 100) . '...' if length($excerpt) > 103;

        push @ai_findings, {
            severity => $sev,
            source   => 'ai',
            category => $cat,
            reason   => $reason,
            excerpt  => $excerpt,
            field    => $f->{field} // 'body',
        };
    }

    return {
        ai_ran    => 1,
        ai_status => 'ok',
        ai_notice => '',
        findings  => \@ai_findings,
    };
}

sub _parse_ai_json {
    my ($raw) = @_;
    return undef unless defined $raw && length $raw;
    my $clean = $raw;
    $clean =~ s/\A\s*\x60{3}(?:json)?\s*//i;
    $clean =~ s/\s*\x60{3}\s*\z//;
    my $parsed = eval { decode_json($clean) };
    return $parsed if $parsed && ref($parsed) eq 'HASH';

    # Fallback: extract first JSON object block
    if ($clean =~ /(\{.*\})/s) {
        $parsed = eval { decode_json($1) };
        return $parsed if $parsed && ref($parsed) eq 'HASH';
    }
    return undef;
}

sub _dedupe_findings {
    my ($class, $findings) = @_;
    my %seen;
    my @out;
    for my $f (@$findings) {
        my $key = join('|',
            $f->{severity} // '',
            $f->{category} // '',
            $f->{field}    // '',
            lc($f->{excerpt} // ''),
        );
        next if $seen{$key}++;
        push @out, $f;
    }
    # Sort blocks before warnings
    @out = sort {
        (($b->{severity} eq 'block') <=> ($a->{severity} eq 'block'))
            || (($a->{source} // '') cmp ($b->{source} // ''))
    } @out;
    return @out;
}

1;

