package Comserv::Util::ConsignmentCountVision;

# Photo -> count text for a consignment placement.
#
# Engine order (decided 2026-11-05):
#   1. LOCAL ollama vision model (qwen2.5vl:7b, llava:7b as alternate) - free,
#      private, no per-photo cost.
#   2. Grok multimodal via $c->model('Grok') - the same content-parts call that
#      Chat-with-AI already uses in Controller/AI.pm, so no new plumbing.
#
# This module ONLY produces text + a counts map. It never writes inventory:
# a human confirms the text on the verify screen and the apply step does the
# writes. Logging goes through Comserv::Util::Logging::log_with_details.

use strict;
use warnings;
use MIME::Base64 qw(encode_base64);
use JSON qw(encode_json decode_json);
use JSON::PP ();
use LWP::UserAgent;
use HTTP::Request;
use Comserv::Util::Logging;
use Comserv::Util::ConsignmentCount qw(parse_text format_text normalise_colour);
use Comserv::Util::VisionRead;
use parent -norequire, 'Comserv::Util::VisionRead';

sub new {
    my ($class, %args) = @_;
    # Engine settings and defaults (model, timeout, keep_alive, cpu_retry, grok...)
    # come from Comserv::Util::VisionRead; these four keep the count's behaviour.
    # Model choice measured 2026-11-30 on the real co-op photo: the 7B encoder needs
    # ~4.9 GiB and this 8 GB GPU is shared with the desktop, so it is only half
    # resident and dies mid-encode with a bare "unexpected EOF". The 3B fits whole,
    # so it leads and the 7B is the fallback rather than the other way round.
    return Comserv::Util::VisionRead::new($class,
        model          => 'qwen2.5vl:3b',
        fallback_model => 'qwen2.5vl:7b',
        num_predict    => 500,
        system_prompt  => 'You count physical objects in photos and reply with JSON only.',
        tmp_prefix     => 'consignment_count',
        log_tag        => 'ConsignmentCountVision',
        %args,
    );
}

sub _log {
    my ($self, $c, $level, $msg) = @_;
    eval {
        $self->{logging}->log_with_details($c, $level, __FILE__, __LINE__,
            'ConsignmentCountVision', $msg);
    };
    return;
}

# analyse($c, image_path => ..., image_b64 => ..., mime => ..., item_name => ...,
#           colours => [qw(blue yellow red green)], location_name => ...)
# -> { ok, counts => {blue=>2,...}, raw_text => "2 blue, 2 yellow, 1 red, 0 green",
#      confidence, engine, error }
sub analyse {
    my ($self, $c, %args) = @_;

    my $colours = $args{colours};
    $colours = [qw(blue yellow red green)] unless ref $colours eq 'ARRAY' && @$colours;

    my ($b64, $mime) = $self->_image_payload(%args);
    unless ($b64) {
        return { ok => 0, error => 'No image supplied (image_path or image_b64 required)' };
    }
    $mime ||= 'image/jpeg';

    my $prompt = $self->_build_prompt(%args, colours => $colours);

    my $res = $self->_engine_chain($c, $b64, $mime, $prompt, %args);
    return $res unless $res->{ok};

    my $counts = $self->_extract_counts($res->{text}, $colours);
    unless ($counts) {
        return { ok => 0, engine => $res->{engine}, error => 'Model did not return usable counts',
                 raw_model_text => $res->{text} };
    }

    # A requested colour the model left out is reported as 0 only when the model
    # explicitly listed zero; otherwise it stays missing so the verify screen shows
    # it as a gap rather than a silent zero.
    # A local VL model on CPU sometimes comes back with nothing usable (all zeros,
    # confidence 0) - measured on the real coop photo 2026-11-05. Only then do we
    # spend a cloud call: the photo->text step must not silently return "empty store".
    if ($self->{attempt_grok} && $c && _counts_unusable($counts) && !$args{no_cloud}) {
        $self->_log($c, 'warn', "local vision returned no usable counts (" . format_text($counts, $colours)
            . "); retrying via Grok vision");
        my $g = $self->_grok_vision($c, $b64, $mime, $prompt);
        if ($g->{ok}) {
            my $gcounts = $self->_extract_counts($g->{text}, $colours);
            if ($gcounts && !_counts_unusable($gcounts)) {
                $counts = $gcounts;
                $res    = $g;
            }
        }
    }

    my $raw_text = format_text($counts, $colours);

    # A tally the model summed itself is the unreliable case. Measured on the real
    # co-op photo (2026-11-30): the 7B said "1 red, 2 green" where there were 2 red and
    # 3 green, and the 3B said one of each. Only an enumerated list is counted by us,
    # so when the model skipped the list the screen must say "guess", not 0.8.
    my $confidence = $res->{confidence};
    my $notes      = $res->{notes} // '';
    unless (_enumerated($res->{text})) {
        $confidence = 0.3 if !defined $confidence || $confidence > 0.3;
        $notes = join(' ', grep { length } $notes,
            'The model returned a total instead of listing each lid, so treat this as a guess and check every colour.');
    }

    return {
        ok         => 1,
        counts     => $counts,
        raw_text   => $raw_text,
        confidence => $confidence,
        engine     => $res->{engine},
        notes      => $notes,
    };
}

# Did the model actually enumerate the lids, or just hand back a total?
sub _enumerated {
    my $text = ref $_[0] ? $_[1] : $_[0];   # callable as a method or a plain sub
    return 0 unless defined $text && length $text;
    my ($json) = $text =~ /(\{.*\})/s;
    return 0 unless $json;
    my $d = eval { decode_json($json) };
    return 0 unless ref $d eq 'HASH';
    my $items = $d->{items};
    return (ref $items eq 'ARRAY' && @$items) ? 1 : 0;
}

# Re-parse edited text from the verify screen (no model involved).
sub from_text {
    my ($self, $c, $text, $colours) = @_;
    my $counts = parse_text($text, colours => $colours);
    return { ok => 1, counts => $counts, raw_text => format_text($counts, $colours), engine => 'manual' };
}

# _image_payload, _downscale, _which, _pick_num_gpu, _gpu_free_mib, _ollama_vision,
# _grok_vision and _confidence_from live in Comserv::Util::VisionRead (inherited).

sub _build_prompt {
    my ($self, %args) = @_;
    my $colours = join(', ', @{ $args{colours} });
    my $item    = $args{item_name}   || 'items';
    my $where   = $args{location_name} || 'a storage container';
    # NOTE: never put the maintained quantities in the prompt. Measured 2026-11-05:
    # with the target in context the model echoed it back ("2 red, 2 green" on a photo
    # holding 1 red and no green). The target belongs on the verify screen, not here.
    #
    # Ask for an ENUMERATION, one entry per lid, and let _extract_counts tally it. A
    # small VL model's own sum is the weak step: on the co-op photo (2026-11-30) a 7B
    # counted "1 red, 2 green" where there were 2 red and 3 green, while listing the
    # lids correctly is a task it does not have to add up.
    return <<"END";
You are counting the physical contents of $where. The items are $item.

Look at the photo and list EVERY coloured lid you can see, one JSON entry per lid, with its colour. The colours in use are: $colours.

Rules:
- One entry per lid. Ten lids means ten entries. Never summarise.
- Count only the COLOURED lids that are standing or lying in the container.
- Ignore white or bare-metal mesh lids, and ignore anything still sealed inside plastic packaging.
- Never guess a lid you cannot see, and never add entries to reach a tidy quantity.
- If part of a lid is hidden behind another lid, it still counts as one lid.
- If the photo is unclear, list what you can and give a low confidence.

Reply with JSON only, exactly this shape:
{"items":[{"colour":"red"},{"colour":"blue"}],"counts":{"blue":0,"yellow":0,"red":0,"green":0},"confidence":0.0,"notes":"short reason"}
Use the colour names given above as the keys, spelled identically. counts is your own tally of items and may be left empty. No prose outside the JSON.
END
}

# Pull the first JSON object out of whatever the model said, then fall back to
# plain text parsing ("2 blue, 2 yellow, 1 red, 0 green").
sub _extract_counts {
    my ($self, $text, $colours) = @_;
    return undef unless defined $text && length $text;

    my $json;
    if ($text =~ /(\{.*\})/s) {
        $json = eval { decode_json($1) };
    }
    if (ref $json eq 'HASH') {
        # An enumeration ("items") is the more trustworthy signal: count the listed
        # entries ourselves instead of trusting a hand-summed total.
        if (ref $json->{items} eq 'ARRAY' && @{ $json->{items} }) {
            my %from_items;
            for my $it (@{ $json->{items} }) {
                my $col = normalise_colour( ref $it ? ($it->{colour} // $it->{color} // '') : $it );
                next unless _known_for($col, $colours);
                $from_items{$col}++;
            }
            if (%from_items) {
                my @base = _norm_list($colours);
                my %counts = map { $_ => 0 } @base;
                $counts{$_} = $from_items{$_} for keys %from_items;
                return \%counts;
            }
        }
        my $raw = $json->{counts} || $json->{colours} || $json->{result} || $json;
        if (ref $raw eq 'HASH') {
            my %counts;
            for my $k (keys %$raw) {
                my $col = normalise_colour($k);
                next unless length $col;
                my $v = $raw->{$k};
                next unless defined $v && $v =~ /^\d{1,3}$/;
                $counts{$col} = $v + 0;
            }
            return \%counts if %counts;
        }
    }

    my $parsed = parse_text($text, colours => $colours);
    return (ref $parsed eq 'HASH' && %$parsed) ? $parsed : undef;
}

sub _counts_unusable {
    my ($counts) = @_;
    return 1 unless ref $counts eq 'HASH' && %$counts;
    my $sum = 0;
    $sum += $_ for values %$counts;
    return $sum > 0 ? 0 : 1;
}

sub _norm_list {
    my ($list) = @_;
    return () unless ref $list eq 'ARRAY';
    return grep { length } map { normalise_colour($_) } @$list;
}

sub _known_for {
    my ($col, $colours) = @_;
    return 0 unless defined $col && length $col;
    my @want = _norm_list($colours);
    return 1 unless @want;
    for my $c (@want) { return 1 if $c eq $col }
    return 0;
}

1;
