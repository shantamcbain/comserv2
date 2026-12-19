package Comserv::Model::AI2::CodeRead;
# ONE brain for letting the AI2 Code Editor chat READ application source.
# Callers: AI2::Chat (agent_id=code) only. Privileged roles only.
# Paths are app-relative under $c->path_to('') and confined to allowlisted
# tops (lib/ root/ sql/ script/ t/). Secrets (.env, keys) are refused.
# v1 Controller::AI [READ_FILE:] lived in the fat AI.pm — this is the v2 port.
use Moose;
use namespace::autoclean -except => [qw(try catch finally)];
use Try::Tiny;
use Cwd qw(abs_path);
use Comserv::Util::Logging;
use Comserv::Util::EditorFile;
use Comserv::Util::AI2::ReaderLimits;

extends 'Catalyst::Model';

has 'logging' => (
    is      => 'ro',
    lazy    => 1,
    default => sub { Comserv::Util::Logging->instance },
);

my @ALLOWED_TOP = qw(lib root sql script t);

# How much source the editor may inject, and the outline we send instead of a
# blind head for a file over the cap, live in Comserv::Util::AI2::ReaderLimits
# (caps: data/ai_editor_reader.json, per model, defaults = the old hardcoded
# 48k/6/2/90k). These thin wrappers keep the model API stable: Chat.pm and the
# tests call $code_read->reader_caps / max_followups / total_prompt_chars.
sub default_caps        { Comserv::Util::AI2::ReaderLimits->defaults }
sub reader_caps         { Comserv::Util::AI2::ReaderLimits->caps($_[1], $_[2]) }
sub reader_config_path  { Comserv::Util::AI2::ReaderLimits->config_path($_[1]) }
sub parse_reader_config { Comserv::Util::AI2::ReaderLimits->parse_config($_[1]) }
sub _spec_key           { Comserv::Util::AI2::ReaderLimits->spec_key($_[1]) }

# Kept as methods so existing callers (Chat.pm) keep working; each accepts an
# optional $c + model so a per-model budget applies.
sub max_followups {
    my ($self, $c, $model) = @_;
    ($self->reader_caps($c, $model))->{max_follow};
}
sub max_files {
    my ($self, $c, $model) = @_;
    ($self->reader_caps($c, $model))->{max_files};
}
sub total_prompt_chars {
    my ($self, $c, $model) = @_;
    ($self->reader_caps($c, $model))->{total_prompt_chars};
}


# ---------------------------------------------------------------------------
# Path hygiene. EditorFile concatenates root+rel and only prefix-matches the
# *string*, so "../" must be rejected here before open() resolves it.
# ---------------------------------------------------------------------------
sub sanitize_rel_path {
    my ($self, $rel) = @_;
    return '' unless defined $rel && !ref $rel;
    $rel =~ s/^\s+|\s+$//g;
    $rel =~ s/^["'`]+|["'`]+$//g;
    $rel =~ s/\\/\//g;
    return '' if $rel eq '' || $rel =~ /\0/;
    return '' if $rel =~ m{^/} || $rel =~ m{^[A-Za-z]:};
    return '' if $rel =~ m{(^|/)\.\.(?:/|$)};
    $rel =~ s{^\./+}{};
    # Editor vs git: some UIs prefix Comserv/
    $rel =~ s{^Comserv/}{};
    $rel =~ s#/+#/#g;
    $rel =~ s{^/+}{};
    return $rel;
}

sub default_app_paths {
    return (
        'lib/Comserv/Controller/AI2.pm',
        'lib/Comserv/Model/AI2/Chat.pm',
        'lib/Comserv/Model/AI2/CodeRead.pm',
        'lib/Comserv/Model/AI2/Router.pm',
    );
}

sub path_allowed {
    my ($self, $rel) = @_;
    $rel = $self->sanitize_rel_path($rel);
    return 0 unless $rel;
    my ($top) = split m{/}, $rel, 2;
    return 0 unless grep { $_ eq $top } @ALLOWED_TOP;
    return $rel;
}

sub is_secret {
    my ($self, $rel) = @_;
    $rel = $self->sanitize_rel_path($rel);
    return 1 unless $rel;
    my $base = $rel;
    $base =~ s{.*/}{};
    return 1 if $base =~ /^\.env/i;
    return 1 if $base =~ /(?:^|\.)(?:pem|p12|pfx|key)$/i;
    return 1 if $base =~ /credential/i;
    return 1 if $base =~ /secret/i;
    return 1 if $rel =~ m{(?:^|/)(?:\.ssh|secrets)(?:/|$)};
    return 1 if $base eq 'cookies.txt';
    # Nov 8 2026 (Code Guard): config / credential paths are never readable,
    # even by authorized readers.
    return 1 if $rel =~ m{(?:^|/)(?:config|keys?|\.ssh|secrets?)(?:/|$)}i;
    return 1 if $base =~ /\.(?:conf|cnf|ini|env|yml|yaml)$/i;
    return 1 if $base =~ /(?:key|password|passwd|token)/i;
    return 0;
}

sub parse_read_spec {
    my ($self, $raw) = @_;
    return unless defined $raw;
    my $spec = $raw;
    $spec =~ s/^\s+|\s+$//g;
    my ($path, $start, $end);
    if ($spec =~ /^(.+?):(\d+)-(\d+)\s*$/) {
        ($path, $start, $end) = ($1, int($2), int($3));
    }
    else {
        $path = $spec;
    }
    $path = $self->path_allowed($path);
    return unless $path;
    if (defined $start && defined $end) {
        ($start, $end) = ($end, $start) if $start > $end;
        $start = 1 if $start < 1;
    }
    return { path => $path, start => $start, end => $end };
}

sub extract_read_requests {
    my ($self, $text) = @_;
    return [] unless defined $text && length $text;
    my @raw;
    # Official form.
    while ($text =~ /\[READ_FILE:\s*([^\]]+)\]/gi) { push @raw, $1; }
    # Forms free models invent instead (eval #30): [LOAD_FILE: x], [OPEN_FILE: x],
    # [**read_file x**], [**load_file x**], and a bare [FILE: x] with no code under it.
    while ($text =~ /\[(?:LOAD|OPEN)_FILE:\s*([^\]]+)\]/gi) { push @raw, $1; }
    while ($text =~ /\[\*\*\s*(?:read_file|load_file|open_file)\s+([^\]*]+?)\s*\*\*\]/gi) { push @raw, $1; }
    while ($text =~ /\[FILE:\s*([^\]\s]+)\](?!\s*\((?:load failed|live|open-editor|disk))(?!\s*\n?\s*```)/gi) { push @raw, $1; }
    my @out;
    my %seen;
    for my $r (@raw) {
        my $spec = $self->parse_read_spec($r);
        next unless $spec;
        # Keyed by path AND range: two slices of one file are two requests, and
        # collapsing them here starved the reader before load_paths ever ran.
        my $key = $self->_spec_key($spec);
        next if $seen{$key}++;
        push @out, $spec;
        last if @out >= $self->default_caps->{max_files} * 4;   # load_paths applies the real cap
    }
    return \@out;
}

# Tool calls the editor cannot run (search, list_directory, run/shell). Free
# models print these and stop, so the user gets no answer (eval #30).
sub extract_unsupported_tools {
    my ($self, $text) = @_;
    return [] unless defined $text && length $text;
    my @hits;
    push @hits, $1 while $text =~ /\[\*\*\s*(search|list_directory|list_files|run_terminal|grep)\b[^\]]*\]/gi;
    push @hits, 'run' while $text =~ /\[run,\s*cwd=[^\]]*\]/gi;
    return \@hits;
}

sub extract_path_mentions {
    my ($self, $text) = @_;
    return [] unless defined $text && length $text;
    my @out;
    my %seen;
    while ($text =~ m{(?:^|[^A-Za-z0-9_./])((?:lib|root|sql|script|t)/[A-Za-z0-9_./-]+\.(?:pm|pl|tt|js|css|json|t|sql|inc))}g) {
        my $spec = $self->parse_read_spec($1);
        next unless $spec;
        my $key = $self->_spec_key($spec);
        next if $seen{$key}++;
        push @out, $spec;
        last if @out >= $self->default_caps->{max_files} * 4;   # load_paths applies the real cap
    }
    return \@out;
}

sub extract_git_requests {
    my ($self, $text) = @_;
    return [] unless defined $text && $text =~ /\[GIT:/i;
    my @out;
    while ($text =~ /\[GIT:\s*([^\]]+)\]/gi) {
        push @out, $1;
        last if @out >= 5;
    }
    return \@out;
}

# Safe limited git queries (no arbitrary commands, branch aware via cwd/git)
sub safe_git_query {
    my ($self, $req) = @_;
    $req = lc($req // '');
    $req =~ s/[^a-z0-9\s\-~^:\.\/]//g;  # sanitize
    return '' unless $req;

    my $out = '';
    eval {
        if ($req =~ /recent.*commit|log|history/) {
            $out = `git log --oneline -10 --decorate 2>/dev/null | head -20`;
        } elsif ($req =~ /diff|change/) {
            $out = `git diff --name-only HEAD~1 2>/dev/null | head -20`;
            $out .= "\n" . `git diff --stat HEAD~1 2>/dev/null | tail -5`;
        } elsif ($req =~ /branch|current/) {
            $out = `git branch --show-current 2>/dev/null`;
            $out .= `git log -1 --pretty=%h\ %s 2>/dev/null`;
        } else {
            $out = `git log --oneline -5 2>/dev/null`;
        }
        chomp $out;
        $out = substr($out, 0, 2000) if length($out) > 2000;
    };
    return $out || '(git query failed or no output)';
}

sub truncate_text {
    my ($self, $text, $limit) = @_;
    $limit ||= $self->default_caps->{max_chars};
    return $text unless defined $text && length($text) > $limit;
    return substr($text, 0, $limit) . "\n... [truncated at $limit chars of " . length($text)
        . "; request a slice with [READ_FILE: path:START-END]]\n";
}

sub format_file_block {
    my ($self, $path, $content, %opts) = @_;
    return '' unless $path && defined $content;
    my $note = $opts{source} ? " ($opts{source})" : '';
    my $caps = $opts{caps} || $self->default_caps;
    my $cap  = $caps->{max_chars} || $self->default_caps->{max_chars};
    return "[FILE: $path]$note\n```\n$content\n```\n[/FILE]" if length($content) <= $cap;
    # The model asked for this exact range: it already has the map, so plain
    # truncation with a pointer is right.
    if ($opts{sliced}) {
        my $body = substr($content, 0, $cap)
            . "\n... [slice cut at $cap chars of " . length($content)
            . "; request a smaller range]\n";
        return "[FILE: $path]$note\n```\n$body\n```\n[/FILE]";
    }
    return $self->_outline_block($path, $content, $cap, $caps, $note);
}

# A file too big to inject whole used to arrive as its first 48k: a blind head.
# The model cannot see where anything is and cannot ask for a slice it does not
# know exists, so it guesses. Send a navigable outline (declaration line
# numbers) plus a small head instead, and say how to request a slice.
# Big-file handling lives in ReaderLimits: a navigable outline (declaration
# line numbers + head) instead of a blind first-N-chars head.
sub _outline_block {
    my ($self, $path, $content, $cap, $caps, $note) = @_;
    return Comserv::Util::AI2::ReaderLimits->outline_block($path, $content, $cap, $caps, $note);
}

# Shared with the editor agent prompts in Model::AI2::Chat (todo #2924, E3):
# the editor routes each fenced block to the file named on its fence line.
sub block_label_rule {
    return "LABEL EVERY CODE BLOCK with the repo-relative path of the file it is for, in the fence line (```perl lib/Comserv/Controller/AI2.pm) or on a line \"File: lib/Comserv/Controller/AI2.pm\" directly above the block. To CHANGE AN EXISTING FILE of more than about 150 lines (or one you were not shown whole), give SEARCH/REPLACE hunks instead of the whole file: inside a block labelled with that file's path write <<<<<<< SEARCH, then the exact current lines to change copied unchanged (enough lines that they match only once), then =======, then the new lines, then >>>>>>> REPLACE (several hunks may share one block; a hunk is whole lines). For a NEW file, or an existing file under about 150 lines, give the whole file once, holding its COMPLETE new contents. Never use '...' or a comment to skip lines. A block with no path is NOT applied when the reply has more than one block. Put shell commands in ```bash blocks, never in a file block.";
}

# E7: the editor must not write code that turns certificate checking off.
sub tls_rule {
    return "Never disable TLS/SSL certificate or hostname verification in code you write (no verify_hostname => 0, SSL_verify_mode => 0 / SSL_VERIFY_NONE, curl -k, verify=False, rejectUnauthorized: false); if a certificate error blocks you, say so instead.";
}

sub editor_contract {
    return join("\n",
        "You can READ Comserv application source. The open editor buffer is a [FILE:] block when present.",
        "The server loads files from disk. NEVER say you lack filesystem access or ask the user to paste code.",
        "To load another file emit exactly: [READ_FILE: lib/Comserv/Controller/AI2.pm]",
        "Optional line slice: [READ_FILE: lib/Comserv/Controller/AI2.pm:100-200]",
        "Ask for several ranges in ONE reply, including several ranges of the SAME file; each is loaded. A file too large to inject whole arrives as an OUTLINE with line numbers — request the ranges you need from it.",
        "Only lib/, root/, sql/, script/, t/ — never .env, secrets, or credentials.",
        "For git (investigator mode): include [GIT: recent commits] or [GIT: diff HEAD~1] in your thinking; server will attach safe output.",
        "After files load, answer from the code. " . block_label_rule() . " " . tls_rule(),
    );
}

# Slice 1-indexed inclusive lines from a full file string.
sub _slice_lines {
    my ($self, $content, $start, $end) = @_;
    return $content unless $start;
    my @lines = split /(?<=\n)/, $content;
    my $total = scalar @lines;
    $end = $total if !$end || $end > $total;
    $start = $total if $start > $total;
    my $chunk = join '', @lines[$start-1 .. $end-1];
    return $chunk, $start, $end, $total;
}

sub _abs_under_root {
    my ($self, $c, $rel) = @_;
    $rel = $self->path_allowed($rel);
    return (undef, 'Path not allowed') unless $rel;
    return (undef, 'Refused (secret/credential path)') if $self->is_secret($rel);
    my $root = abs_path(''.$c->path_to(''));
    return (undef, 'No project root') unless $root && -d $root;
    my $joined = "$root/$rel";
    unless (-e $joined) {
        return (undef, "File not found: $rel");
    }
    my $abs = abs_path($joined);
    return (undef, "File not found: $rel") unless $abs;
    return (undef, 'Forbidden') unless $abs =~ /^\Q$root\E(?:\/|$)/;
    return ($rel, undef, $abs);
}

sub read_snippet {
    my ($self, $c, $spec, %opts) = @_;
    $spec = $self->parse_read_spec($spec) unless ref $spec eq 'HASH';
    return { error => 'Bad path' } unless $spec && $spec->{path};

    my ($rel, $err, $abs) = $self->_abs_under_root($c, $spec->{path});
    return { error => $err, path => $spec->{path} } if $err;

    my $ef = Comserv::Util::EditorFile->new($c);
    my $result = try {
        $ef->read_file($c, $rel);
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'read_snippet',
            "EditorFile read_file threw for $rel: $_");
        { error => "Read failed: $_" };
    };
    unless ($result && $result->{content}) {
        my $msg = ($result && $result->{error}) ? $result->{error} : 'Read failed';
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'read_snippet',
            "CodeRead miss $rel: $msg");
        return { error => $msg, path => $rel };
    }
    if ($result->{content} =~ /\0/) {
        return { error => 'Binary file refused', path => $rel };
    }
    my $content = $result->{content};
    my ($start, $end) = ($spec->{start}, $spec->{end});
    my $sliced = 0;
    my $total_lines;
    if ($start) {
        my ($chunk, $s, $e, $total) = $self->_slice_lines($content, $start, $end);
        $content    = $chunk;
        $total_lines = $total;
        $sliced     = 1;
        $rel = "$rel:$s-$e (of $total lines)";
    }
    return { path => $rel, content => $content, abs => $abs,
             sliced => $sliced, total_lines => $total_lines };
}

sub load_paths {
    my ($self, $c, $specs, %opts) = @_;
    $specs = [] unless ref $specs eq 'ARRAY';
    my $skip = $opts{skip} || {};
    my $caps = $opts{caps} || $self->reader_caps($c, $opts{model});
    my $max_files = $caps->{max_files} || $self->default_caps->{max_files};
    # Injection budget: a per-turn ceiling on the chars of source we paste into
    # the prompt. Without it a big-cap model asking for 8 whole files can build
    # a prompt far past the budget total_prompt_chars exists to protect.
    my $budget = $opts{budget};
    my $used   = 0;
    my @blocks;
    my @files;
    my $n     = 0;   # successful reads
    my $tried = 0;   # attempts, so a run of misses cannot loop forever
    for my $spec (@$specs) {
        last if $n >= $max_files;
        last if $tried >= $max_files * 3;
        my $parsed = ref $spec eq 'HASH' ? $spec : $self->parse_read_spec($spec);
        next unless $parsed;
        my $key = $self->_spec_key($parsed);
        next if $key && $skip->{$key};
        $skip->{$key} = 1 if $key;
        $tried++;
        my $got = $self->read_snippet($c, $parsed, caps => $caps);
        if ($got->{content}) {
            my $block = $self->format_file_block($got->{path}, $got->{content},
                caps => $caps, sliced => $got->{sliced});
            if (defined $budget && $budget > 0 && ($used + length $block) > $budget) {
                push @blocks, "[FILE: $parsed->{path}] not sent: this turn's "
                    . "$budget-char source budget is used up. Request fewer or "
                    . "narrower ranges.";
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__,
                    'load_paths', "reader budget $budget reached; skipped $parsed->{path}")
                    if $c;
                last;
            }
            $used += length $block;
            $n++;
            push @blocks, $block;
            push @files, $got->{path};
        }
        else {
            push @blocks, "[FILE: $parsed->{path}] (load failed: "
                . ($got->{error} // 'unknown') . ")";
        }
    }
    return {
        blocks     => join("\n\n", @blocks),
        files_read => \@files,
        skip       => $skip,
    };
}

# First-turn context: open buffer + any files named in the user prompt.
sub prepare_turn {
    my ($self, $c, %args) = @_;
    return { page_context => '', user_files => '', files_read => [], skip => {}, denied => 1 }
        unless $self->authorized($c);
    my $prompt = $args{prompt} // '';
    my @files;
    my %skip;
    my $caps = $self->reader_caps($c, $args{model});

    my $open = $self->sanitize_rel_path($args{page_path} // '');
    my $open_content = $args{page_content};
    if ($open && !(defined $open_content && length $open_content)) {
        my $got = $self->read_snippet($c, { path => $open });
        if ($got && $got->{content}) {
            $open_content = $got->{content};
        }
        elsif ($got && $got->{error}) {
            $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__,
                'prepare_turn', "Open file $open not loaded: $got->{error}");
        }
    }
    my @file_blocks;
    my $inspect = $self->detect_inspect_prompt($prompt);

    # Evaluate/inspect: always load live disk sources first (not the Ace buffer).
    if ($inspect) {
        my $defs = $self->load_paths($c, [ $self->default_app_paths ],
            skip => \%skip, caps => $caps);
        push @file_blocks, $defs->{blocks} if $defs->{blocks};
        push @files, @{ $defs->{files_read} || [] };
    }

    if ($open && !$inspect && defined $open_content && length $open_content) {
        push @file_blocks, $self->format_file_block($open, $open_content,
            source => 'open-editor', caps => $caps);
        push @files, $open;
        $skip{ $self->_spec_key({ path => $open }) } = 1;
    }
    elsif ($open && $inspect && !$skip{ $self->_spec_key({ path => $open }) }) {
        my $got = $self->read_snippet($c, { path => $open }, caps => $caps);
        if ($got && $got->{content}) {
            push @file_blocks, $self->format_file_block($open, $got->{content},
                source => 'disk', caps => $caps);
            push @files, $open;
            $skip{ $self->_spec_key({ path => $open }) } = 1;
        }
    }

    my @reqs = @{ $self->extract_read_requests($prompt) };
    my @mentions = @{ $self->extract_path_mentions($prompt) };

    # Auto-load source for common admin pages when user mentions the URL or "fix the page".
    # This addresses cases where the AI editor is asked to fix a rendered page (e.g. /ai/usage)
    # but the user only loaded the post-hoc eval report instead of the actual .tt + controller.
    if ($prompt =~ m{/ai/usage|usage page|fix.*usage}i) {
        push @reqs, { path => 'root/ai/usage.tt' };
        push @reqs, { path => 'root/ai/usage_fallover_card.tt' };
        push @reqs, { path => 'root/ai/usage_health_card.tt' };
        push @reqs, { path => 'lib/Comserv/Controller/AI.pm', start => 12844, limit => 100 };  # usage sub
        push @reqs, { path => 'lib/Comserv/Model/AI2/UsageMonitor.pm', start => 1373, limit => 150 };  # fallover_summary
    }

    my $loaded = $self->load_paths($c, [ @reqs, @mentions ],
        skip => \%skip, caps => $caps,
        budget => $caps->{total_prompt_chars} - length($prompt));
    push @file_blocks, $loaded->{blocks} if $loaded->{blocks};
    push @files, @{ $loaded->{files_read} || [] };

    # Basic safe git support for investigator/research (branch-aware)
    my @git_reqs = @{ $self->extract_git_requests($prompt) };
    if (@git_reqs) {
        for my $req (@git_reqs) {
            my $git_out = $self->safe_git_query($req);
            if ($git_out) {
                push @file_blocks, "[GIT: $req]\n$git_out\n[/GIT]";
                push @files, "git:$req";
            }
        }
    }

    my $file_blob = join("\n\n", grep { defined && length } @file_blocks);
    return {
        page_context => $self->editor_contract,
        user_files   => $file_blob,
        files_read   => \@files,
        skip         => $loaded->{skip} || \%skip,
    };
}

# Hy3 (and other chat models) invent "I don't have filesystem access" if we
# send a capability question to the LLM. Same class as TodoCreate: intercept
# BEFORE the picker model. Testable without $c.
sub detect_capability_prompt {
    my ($self, $prompt) = @_;
    my $p = $prompt // '';
    $p =~ s/^\s+|\s+$//g;
    return 0 unless length $p;
    return 0 if $p =~ /\b(how do i|please fix|refactor|implement)\b/i;
    return 1 if $p =~ /\b(what|which)\s+files\b/i;
    return 1 if $p =~ /\bon disk\b/i && $p =~ /\b(read|able|access|see|open)\b/i;
    return 1 if $p =~ /\bable(?:\s+to)?\s+read\b/i;
    return 1 if $p =~ /\b(can|could|do|does|are|is)\s+you\b.*\b(read|access|see|open|look(?:\s+at)?)\b/i
        && $p =~ /\b(file|files|code|source|codebase|repo|application|disk)\b/i;
    return 1 if $p =~ /\bhave\s+(direct\s+)?filesystem\s+access\b/i;
    return 1 if $p =~ /\bhave\s+access\s+to\s+(the\s+)?(source|code|files|codebase)\b/i;
    return 1 if $p =~ /\b(read|show|list|load)\s+(the\s+)?(application\s+)?(files|code|source|codebase)\b/i;
    return 0;
}

# "look at the code / tell me what you can see" — inspect, not a yes/no capability.
sub detect_inspect_prompt {
    my ($self, $prompt) = @_;
    my $p = $prompt // '';
    $p =~ s/^\s+|\s+$//g;
    return 0 unless length $p;
    return 1 if $p =~ /\btell me what you (can\s+)?see\b/i;
    return 1 if $p =~ /\bwhat (do you|can you) see\b/i;
    return 1 if $p =~ /\b(look at|look over|review|evaluate|inspect|analyse|analyze)\b/i
        && $p =~ /\b(code|file|files|source|this)\b/i;
    return 1 if $p =~ /\bread.{0,30}\bevaluat/i;
    return 1 if $p =~ /\bevaluat.{0,30}\b(code|file|source)\b/i;
    return 1 if $p =~ /\bwhat (is|are) in (the|this) (file|code|editor)\b/i;
    return 0;
}

sub _is_privileged {
    my ($self, $c) = @_;
    return 0 unless $c && $c->can('session');
    my $roles = eval { $c->session->{roles} } || [];
    $roles = [ split(/\s*,\s*/, $roles) ] unless ref $roles;
    # Nov 8 2026: parenthesised; "grep {..} @$roles ? 1 : 0" grepped (1)/(0) and was always false.
    return (grep { $_ =~ /^(admin|developer|editor)$/i } @$roles) ? 1 : 0;
}

# authorized($c): the only callers allowed to read server source (logged in +
# admin/developer/editor). Enforced inside prepare_turn / follow_up_context /
# related_context so a caller bug cannot bypass it.
sub authorized {
    my ($self, $c) = @_;
    return ($self->_logged_in($c) && $self->_is_privileged($c)) ? 1 : 0;
}

sub _logged_in {
    my ($self, $c) = @_;
    return 0 unless $c && $c->can('session');
    my $u = eval { $c->session->{username} } || '';
    return 0 if !$u || lc($u) eq 'guest';
    return 1;
}

# Returns a chat-shaped hash (handled=>1) or undef to fall through to the LLM.
sub try_chat_read {
    my ($self, $c, %args) = @_;
    my $prompt = $args{prompt} // '';
    my $cap = $self->detect_capability_prompt($prompt);
    my $ins = $self->detect_inspect_prompt($prompt);
    return unless $cap || $ins;

    unless ($self->_logged_in($c)) {
        return {
            handled    => 1,
            success    => 1,
            response   => 'Log in to read application source from the editor chat.',
            model      => '(code-read)',
            provider   => 'ai2-coderead',
            files_read => [],
        };
    }

    # Inspect/evaluate always falls through: Chat.pm loads the open file or
    # default lib/ sources into the USER message and Hy3 reviews them.
    return if $ins;

    my $open = $self->sanitize_rel_path($args{page_path} // '') || '';

    my $outline = eval { $self->list_app_outline($c) };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'try_chat_read', "list_app_outline threw: $@");
        $outline = '(outline failed)';
    }

    my $reply = "Yes. Live read of Comserv source on this server (not Hy3 guessing).\n"
        . "Allowed paths: lib/, root/, sql/, script/, t/. Secrets (.env, keys) are refused.\n"
        . "Currently open: " . ($open ? $open : '(no file open in the editor)') . "\n\n"
        . "Application outline:\n$outline\n\n"
        . "To have the model evaluate code, say \"evaluate the code\" or name a path "
        . "such as lib/Comserv/Model/AI2/Chat.pm";

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'try_chat_read',
        'Code-read agent handled capability prompt (no LLM)');

    return {
        handled    => 1,
        success    => 1,
        response   => $reply,
        model      => '(code-read)',
        provider   => 'ai2-coderead',
        files_read => [],
    };
}

sub first_lines {
    my ($self, $text, $n) = @_;
    $n ||= 40;
    return '' unless defined $text && length $text;
    my @lines = split /\n/, $text, $n + 1;
    my $more = @lines > $n;
    pop @lines if $more;
    my $out = join("\n", @lines);
    $out .= "\n... (truncated)" if $more;
    return $out;
}

sub list_app_outline {
    my ($self, $c) = @_;
    my $root = eval { abs_path('' . $c->path_to('')) };
    unless ($root && -d $root) {
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__,
            'list_app_outline', 'No project root for code outline');
        return '(project root not available)';
    }
    my @out;
    my @dirs = (
        'lib',
        'lib/Comserv',
        'lib/Comserv/Controller',
        'lib/Comserv/Model',
        'lib/Comserv/Model/AI2',
        'root/static/js',
        'root/static/js/ai2editor',
        't',
    );
    for my $rel (@dirs) {
        my $dir = "$root/$rel";
        next unless -d $dir;
        my $dh;
        unless (opendir $dh, $dir) {
            $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__,
                'list_app_outline', "opendir $rel failed: $!");
            next;
        }
        my @kids = sort grep { $_ ne '.' && $_ ne '..' && $_ !~ /^\./ } readdir $dh;
        closedir $dh;
        my $cap = 14;
        my $shown = @kids > $cap ? [ @kids[0 .. $cap - 1] ] : \@kids;
        my $tail = @kids > $cap ? sprintf(', … (%d more)', @kids - $cap) : '';
        push @out, "$rel/  " . join(', ', @$shown) . $tail;
    }
    return @out ? join("\n", @out) : '(no allowlisted dirs found)';
}

# Nov 8 2026: curated "how this page behaves" code for page questions. Fixed
# server-side list (never derived from page/template text, which is untrusted).
# Each entry: [path, anchor regex, lines before, lines after]; the window is
# found at read time so it does not drift with line numbers.
my @TODO_CARD_ACTIONS = (
    [ 'root/todo/todo_card.tt',                      qr/data-start-btn/,             5,  50 ],
    [ 'root/static/js/planning/daily-plan-utils.js', qr/function startWorkTodoCard/, 30, 110 ],
    [ 'root/todo/day.tt',                            qr/function lockDay/,           3,  50 ],
    [ 'lib/Comserv/Controller/Todo.pm',              qr/^sub open_log /,             2, 170 ],
);
our %PAGE_EXTRA = (
    'todo/day'      => [ @TODO_CARD_ACTIONS ],
    'todo'          => [ @TODO_CARD_ACTIONS ],
    'planning/daily'=> [ @TODO_CARD_ACTIONS ],
    'healthkitchen' => [ @TODO_CARD_ACTIONS ],
);

# page_extra_specs($route) -> list of [path, re, before, after] for a route.
sub page_extra_specs {
    my ($self, $route) = @_;
    $route //= ''; $route =~ s{^/+|/+$}{}g; $route = lc $route;
    for my $k (sort { length($b) <=> length($a) } keys %PAGE_EXTRA) {
        next unless $route eq $k || index($route, "$k/") == 0;
        return @{ $PAGE_EXTRA{$k} };
    }
    return ();
}

# page_extra_context($c, $route, skip => {}) -> { blocks, files_read }. Authorized only.
sub page_extra_context {
    my ($self, $c, $route, %o) = @_;
    return { blocks => '', files_read => [] } unless $self->authorized($c);
    my $skip = $o{skip} || {};
    my $caps = $self->reader_caps($c, $o{model});
    my (@blocks, @files);
    for my $e ($self->page_extra_specs($route)) {
        my ($path, $re, $before, $after) = @$e;
        next if $self->is_secret($path) || $skip->{lc "$path#$re"}++;
        my ($rel, $err, $abs) = $self->_abs_under_root($c, $path);
        next if $err || !$abs;
        open my $fh, '<', $abs or next;
        my $n = 0; my $hit;
        while (my $l = <$fh>) { $n++; if ($l =~ $re) { $hit = $n; last } }
        close $fh;
        next unless $hit;
        my $s = $hit - $before; $s = 1 if $s < 1;
        my $got = $self->read_snippet($c, { path => $rel, start => $s, end => $hit + $after },
            caps => $caps);
        next unless $got && $got->{content};
        push @blocks, $self->format_file_block($rel, $got->{content},
            source => 'page-behaviour', caps => $caps, sliced => 1);
        push @files, "$rel:$s-" . ($hit + $after);
    }
    return { blocks => join("\n\n", @blocks), files_read => \@files };
}

# Follow-up: if the model asked for files, load them for a second LLM turn.
sub follow_up_context {
    my ($self, $c, $reply, $skip, %opts) = @_;
    $skip ||= {};
    # Code Guard: only authorized readers get files loaded; the fake-tool nudge
    # below reads nothing, so it stays available.
    my $need = $self->authorized($c) ? $self->extract_read_requests($reply // '') : [];
    my $caps = $self->reader_caps($c, $opts{model});
    my $loaded = @$need
        ? $self->load_paths($c, $need, skip => $skip, caps => $caps,
            budget => $caps->{total_prompt_chars})
        : {};
    if ($loaded->{blocks}) {
        my $user = "Loaded files you requested:\n\n"
            . $loaded->{blocks}
            . "\n\nContinue with the original request. Do not re-request files already loaded.";
        return {
            user_message => $user,
            files_read   => $loaded->{files_read} || [],
            skip         => $loaded->{skip} || $skip,
        };
    }
    my $tools = $self->extract_unsupported_tools($reply // '');
    if (@$tools && !$skip->{__tool_nudge}++) {
        return {
            user_message => "The tools you tried (" . join(', ', @$tools) . ") do not exist here; nothing ran. "
                . "The only tool is [READ_FILE: path] for files under lib/, root/, sql/, script/, t/. "
                . "Now answer the original request directly from the files already in this conversation. "
                . "Do not print tool calls or describe what you would do next.",
            files_read   => [],
            skip         => $skip,
        };
    }
    return;
}

__PACKAGE__->meta->make_immutable;
# 2026-10-15: "how the code works" context for the AI Editor. For an open .tt,
# find the controller sub that renders it; add Site.pm when the ask is about a
# site setting; add the AI chat/widget route when the ask is about chat.
# Pure (no $c): $root is the app root; returns [ {path,start,end}, ... ].
sub related_specs {
    my ($self, $root, $prompt, $open) = @_;
    $prompt //= ''; $open //= '';
    my @out;
    my $_sub_window = sub {
        my ($rel, $want_line) = @_;
        my $abs = "$root/$rel";
        open my $fh, '<', $abs or return;
        my @lines = <$fh>; close $fh;
        my $s = $want_line;
        $s-- while $s > 1 && $lines[$s-1] !~ /^sub\s/;
        my $e = $want_line;
        $e++ while $e < @lines && $lines[$e] !~ /^sub\s/;
        $e = $s + 150 if $e - $s > 150;
        push @out, { path => $rel, start => $s, end => $e };
    };
    if ($open =~ m{^root/(.+\.tt)$}) {
        my $tpl = $1;
        my $dir = "$root/lib/Comserv/Controller";
        my @pm;
        if (opendir(my $dh, $dir)) {
            my @todo = ($dir);
            while (my $d = shift @todo) {
                opendir(my $h, $d) or next;
                for my $f (readdir $h) {
                    next if $f =~ /^\./;
                    my $p = "$d/$f";
                    if (-d $p) { push @todo, $p; next }
                    push @pm, $p if $f =~ /\.pm$/;
                }
                closedir $h;
            }
            closedir $dh;
        }
        my $hits = 0;
        for my $p (sort @pm) {
            open my $fh, '<', $p or next;
            my $ln = 0;
            while (my $l = <$fh>) {
                $ln++;
                if (index($l, $tpl) >= 0 && $l =~ /template|\.tt/) {
                    (my $rel = $p) =~ s{^\Q$root\E/}{};
                    $_sub_window->($rel, $ln);
                    $hits++;
                    last;
                }
            }
            close $fh;
            last if $hits >= 2;
        }
    }
    if ($prompt =~ /\b(site\s*name|sitename|site\s+setting|site\s+config|support\s+address|mail_from|site_config)\b/i) {
        push @out, { path => 'lib/Comserv/Model/Schema/Ency/Result/Site.pm' };
    }
    if ($prompt =~ /\bchat\b/i) {
        my $rel = 'lib/Comserv/Controller/AI.pm';
        if (open my $fh, '<', "$root/$rel") {
            my $ln = 0;
            while (my $l = <$fh>) {
                $ln++;
                if ($l =~ /^sub widget\b/) { close $fh; $_sub_window->($rel, $ln); last }
            }
        }
    }
    return \@out;
}

# Load related_specs within a char budget (total editor prompt cap 90K).
sub related_context {
    my ($self, $c, %args) = @_;
    return { blocks => '', files_read => [] } unless $self->authorized($c);
    my $budget = $args{budget} // 0;
    return { blocks => '', files_read => [] } if $budget < 2000;
    my $root = eval { abs_path(q{}.$c->path_to(q{})) };
    return { blocks => q{}, files_read => [] } unless $root && -d $root;
    my $specs = $self->related_specs($root, $args{prompt}, $args{open} // '');
    my $caps = $self->reader_caps($c, $args{model});
    my @blocks; my @files;
    for my $s (@$specs) {
        # Bare path (pre-existing callers pass lc paths) or the ranged key.
        next if $args{skip} && ($args{skip}{lc $s->{path}} || $args{skip}{ $self->_spec_key($s) });
        my $got = $self->read_snippet($c, $s, caps => $caps);
        next unless $got && $got->{content};
        my $b = $self->format_file_block($got->{path}, $got->{content},
            source => 'related', caps => $caps, sliced => $got->{sliced});
        last if length($b) > $budget;
        $budget -= length $b;
        push @blocks, $b; push @files, $got->{path};
    }
    return { blocks => join("\n\n", @blocks), files_read => \@files };
}


1;
