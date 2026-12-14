package Comserv::Util::AI2::ReaderLimits;
use strict;
use warnings;
use Cwd qw(abs_path);

our $VERSION = '0.01';

=head1 NAME

Comserv::Util::AI2::ReaderLimits - how much source the AI2 editor may inject

=head1 SYNOPSIS

    my $caps = Comserv::Util::AI2::ReaderLimits->caps($c, 'particle-ai/particle-1');
    # { max_chars => 120_000, max_files => 8, max_follow => 3, ... }

    my $key  = Comserv::Util::AI2::ReaderLimits->spec_key({ path => 'lib/X.pm', start => 10, end => 20 });

    my $block = Comserv::Util::AI2::ReaderLimits->outline_block($path, $content, $cap, $caps, '');

=head1 DESCRIPTION

The AI2 code editor pastes source files into its prompts. Those limits used to
be hardcoded in L<Comserv::Model::AI2::CodeRead>: 48,000 chars per file, 6 files,
2 follow-up rounds, 90,000 chars of total prompt. A 147k source file could
therefore only ever arrive as its first 48k and nobody could raise that without
editing Perl.

Limits now live in C<data/ai_editor_reader.json>, per model, with the old
numbers as the built-in defaults - so a model with no entry in that file behaves
exactly as before, and a large-context model can be given a bigger pane by
editing JSON:

    {
      "defaults": { "max_chars": 48000, "max_files": 6, "max_follow": 2,
                    "total_prompt_chars": 90000 },
      "by_model": { "particle-1": { "max_chars": 120000, "max_follow": 3,
                                    "total_prompt_chars": 200000 } }
    }

A C<by_model> key matches when the requested model id equals it or ends with
C</key>, so C<particle-1>, C<particle-ai/particle-1> and
C<openrouter/particle-ai/particle-1> all hit the same entry. Values are floored
so a typo cannot starve the reader.

=head1 SUBROUTINES

=head2 defaults

Built-in caps (the pre-2026-12-14 hardcoded numbers).

=cut

my %DEFAULT_CAPS = (
    max_chars           => 48_000,   # chars of ONE file injected per turn
    max_files           => 6,        # successful file reads per turn
    max_follow          => 2,        # follow-up LLM rounds per turn
    total_prompt_chars  => 90_000,   # whole editor prompt, user text included
    outline_head_lines  => 40,       # head lines shown beside an outline
    outline_max_entries => 400,      # declaration lines listed in an outline
);

my $CONFIG_REL = 'data/ai_editor_reader.json';
my %CACHE;    # config path => { mtime, base => {}, doc => {} }

sub defaults { +{ %DEFAULT_CAPS } }

=head2 config_path($c)

Absolute path of the reader config, or undef. C<$COMSERV_AI2_READER_CONFIG>
wins, so a test or a worktree can point at its own file.

=cut

sub config_path {
    my ($class, $c) = @_;
    my $env = $ENV{COMSERV_AI2_READER_CONFIG};
    return $env if $env && -f $env;
    return undef unless $c;
    my $root = eval { abs_path(q{}.$c->path_to(q{})) };
    return undef unless $root;
    my $abs = "$root/$CONFIG_REL";
    return -f $abs ? $abs : undef;
}

=head2 parse_config($path)

Returns C<($base_caps, $doc)>. Pure: no $c needed, usable in tests.

=cut

sub parse_config {
    my ($class, $path) = @_;
    return unless $path && -f $path;
    open my $fh, '<', $path or return;
    my $raw = do { local $/; <$fh> };
    close $fh;
    return unless defined $raw && length $raw;
    require JSON::PP;
    my $doc = eval { JSON::PP->new->relaxed->decode($raw) };
    return unless ref $doc eq 'HASH';
    my %caps = %DEFAULT_CAPS;
    my $merge = sub {
        my ($h) = @_;
        return unless ref $h eq 'HASH';
        for my $k (sort keys %DEFAULT_CAPS) {
            my $v = $h->{$k};
            next unless defined $v && $v =~ /^\d+$/;
            $caps{$k} = int $v;
        }
    };
    $merge->($doc->{defaults});
    return (\%caps, $doc);
}

=head2 caps($c, $model)

Effective caps for this request (file is cached by mtime, so an edit takes
effect on the next request without a restart).

=cut

sub caps {
    my ($class, $c, $model) = @_;
    my $path = $class->config_path($c);
    return $class->defaults unless $path;
    my $mtime = (stat $path)[9] || 0;
    my $cfg = $CACHE{$path};
    if (!$cfg || $cfg->{mtime} != $mtime) {
        my ($base, $doc) = $class->parse_config($path);
        $cfg = { mtime => $mtime, base => ($base || $class->defaults), doc => ($doc || {}) };
        $CACHE{$path} = $cfg;
    }
    my %caps = %{ $cfg->{base} };
    my $m = $model // '';
    my $by = $cfg->{doc}{by_model};
    if (length $m && ref $by eq 'HASH') {
        for my $key (sort keys %$by) {
            my $hit = $by->{$key};
            next unless ref $hit eq 'HASH';
            next unless $m eq $key || $m =~ m{/\Q$key\E$};
            for my $k (sort keys %DEFAULT_CAPS) {
                my $v = $hit->{$k};
                next unless defined $v && $v =~ /^\d+$/;
                $caps{$k} = int $v;
            }
        }
    }
    # Floors: a typo in the config must not starve or wedge the reader.
    $caps{max_chars}           = 4_000  if $caps{max_chars} < 4_000;
    $caps{max_files}           = 1      if $caps{max_files} < 1;
    $caps{max_follow}          = 0      if $caps{max_follow} < 0;
    $caps{total_prompt_chars}  = 20_000 if $caps{total_prompt_chars} < 20_000;
    $caps{outline_head_lines}  = 5      if $caps{outline_head_lines} < 5;
    $caps{outline_max_entries} = 20     if $caps{outline_max_entries} < 20;
    return \%caps;
}

=head2 spec_key($spec)

Identity of a read request for skip/dedupe. It MUST include the range: the old
key was the bare path, so the 2nd..nth slice of ONE file was silently dropped
for the rest of the conversation and the model re-requested it forever.

=cut

sub spec_key {
    my ($class, $spec) = @_;
    return '' unless $spec && defined $spec->{path} && length $spec->{path};
    my $key = lc $spec->{path};
    return $key unless $spec->{start};
    return $key . ':' . int($spec->{start}) . '-'
        . (defined $spec->{end} && $spec->{end} ? int($spec->{end}) : '');
}

=head2 outline_block($path, $content, $cap, $caps, $note)

A file too big to inject whole used to arrive as its first 48k: a blind head.
The model cannot see where anything is and cannot ask for a slice it does not
know exists, so it guesses. This returns a navigable outline (declaration line
numbers) plus a small head, and says how to request a slice. Always <= $cap.

=cut

sub outline_block {
    my ($class, $path, $content, $cap, $caps, $note) = @_;
    $note = '' unless defined $note;
    my @lines = split /(?<=\n)/, $content;
    my $total = scalar @lines;
    my $chars = length $content;
    my $max_e = $caps->{outline_max_entries} || $DEFAULT_CAPS{outline_max_entries};

    my @decl;
    my $n = 0;
    for my $l (@lines) {
        $n++;
        next unless $l =~ /^(?:package|sub|__END__|__DATA__)\b/
                 || $l =~ /^(?:class|def|function|const|export)\s/;
        my $t = $l;
        $t =~ s/\s+$//;
        $t = substr($t, 0, 110) if length($t) > 110;
        push @decl, sprintf('%6d: %s', $n, $t);
        last if @decl >= $max_e;
    }

    my $head_n = $caps->{outline_head_lines} || $DEFAULT_CAPS{outline_head_lines};
    $head_n = $total if $head_n > $total;
    my $head = join '', @lines[0 .. ($head_n - 1)];

    my $hdr = "[FILE: $path]$note (OUTLINE)\n"
        . "This file is $total lines / $chars chars — larger than the $cap-char read cap, "
        . "so what follows is an OUTLINE of its declarations plus the first $head_n lines, "
        . "NOT the whole file.\n"
        . "Request any part of it as [READ_FILE: $path:START-END] "
        . "(several ranges of this same file may be requested in one reply).\n";
    my $tail = "```\n[/FILE]";
    my $decl_txt = @decl
        ? "Declarations (line: source):\n" . join("\n", @decl) . "\n"
        : "(no package/sub declarations recognised — request ranges by line number)\n";
    if (@decl >= $max_e) {
        $decl_txt .= "... outline stops at $max_e declarations of $total lines\n";
    }
    my $head_txt = "--- first $head_n lines ---\n```\n$head\n";

    my $out = $hdr . $decl_txt . $head_txt . $tail;
    # Fit inside the cap: drop declaration lines from the end, then head lines.
    while (length($out) > $cap && @decl) {
        pop @decl;
        $decl_txt = @decl
            ? "Declarations (line: source):\n" . join("\n", @decl) . "\n"
            : "(no declarations listed — request ranges by line number)\n";
        $out = $hdr . $decl_txt . $head_txt . $tail;
        last if !@decl;
    }
    if (length($out) > $cap) {
        my $h = join '', @lines[0 .. ($head_n > 40 ? 11 : 2)];
        $head_txt = "--- first lines ---\n```\n$h\n";
        $out = $hdr . $decl_txt . $head_txt . $tail;
    }
    $out = substr($out, 0, $cap) . "\n... [outline cut at $cap chars]\n" if length($out) > $cap;
    return $out;
}

1;
