package Comserv::Util::CommitMessage;

use strict;
use warnings;

=head1 NAME

Comserv::Util::CommitMessage - pure commit-message checks and prompt builders

=head1 DESCRIPTION

No Catalyst, no database. The Git dashboard calls these to reject diff dumps,
preambles and code, and to fall back to a deterministic template that always
passes C<validate>.

=cut

my $SUBJECT_MAX = 72;
my $TOTAL_MAX   = 1200;
my $CHANGED_MAX = 40;
my $FILE_BODY_MAX = 40;
my $BULLET_MAX  = 10;

sub validate {
    my ($msg) = @_;
    my $fail = sub { return { ok => 0, reason => $_[0] } };

    return $fail->('empty message') unless defined $msg && $msg =~ /\S/;

    my $text = $msg;
    $text =~ s/\r\n/\n/g;
    $text =~ s/\r/\n/g;

    return $fail->('longer than 1200 characters') if length($text) > $TOTAL_MAX;
    return $fail->('contains a code fence') if $text =~ /```/;
    return $fail->('looks like a preamble') if _preamble($text);

    my @lines = split /\n/, $text, -1;
    pop @lines while @lines && $lines[-1] eq '';
    return $fail->('empty message') unless @lines;

    my $subject = $lines[0];
    $subject =~ s/[ \t]+$//;
    return $fail->('subject is empty') unless $subject =~ /\S/;
    return $fail->('subject is longer than 72 characters') if length($subject) > $SUBJECT_MAX;
    return $fail->('subject must contain a letter') unless $subject =~ /[A-Za-z]/;
    return $fail->('diff line in message') if _diff_line($subject);
    return $fail->('subject looks like code') if _code_like($subject);

    if (@lines > 1) {
        return $fail->('blank line required after the subject')
            unless $lines[1] =~ /^[ \t]*$/;
    }

    for my $i (2 .. $#lines) {
        my $line = $lines[$i];
        next if $line =~ /^[ \t]*$/;
        return $fail->('diff line in message') if _diff_line($line);
        if ($line =~ /^[ \t]*- (.*)$/) {
            return $fail->('bullet looks like code') if _ends_code($1);
            next;
        }
        return $fail->('line looks like code') if _code_like($line);
    }

    # A body that is only file names has no why line. A subject-only
    # message (no body) is still allowed.
    if (@lines > 2) {
        my @body;
        for my $i (2 .. $#lines) {
            my $line = $lines[$i];
            next if $line =~ /^[ \t]*$/;
            next if $line =~ /^Refs:\s*todo\s*#?\d+\s*$/i;
            push @body, $line;
        }
        if (@body && _body_is_file_list(\@body)) {
            return $fail->('body is only a file list');
        }
    }

    return { ok => 1, reason => '' };
}

# Repair mild format mistakes so a useful draft is not thrown away:
# insert a missing blank line after the subject, and trim a subject that
# is only slightly over 72 characters (73-110). Longer first lines are
# left for validate to reject.
sub repair_message {
    my ($msg) = @_;
    $msg = normalize($msg);
    return $msg unless $msg =~ /\S/;
    my @lines = split /\n/, $msg, -1;
    return $msg unless @lines;
    my $subject = $lines[0];
    $subject =~ s/[ \t]+$//;
    if (length($subject) > $SUBJECT_MAX && length($subject) <= 110
        && $subject =~ /[A-Za-z]/
        && !_preamble($subject)
        && !_diff_line($subject)
        && !_code_like($subject)) {
        $lines[0] = _fit72($subject);
    }
    if (@lines > 1 && $lines[1] !~ /^[ \t]*$/) {
        splice @lines, 1, 0, '';
    }
    my $out = join("\n", @lines);
    $out =~ s/\n+\z//;
    return $out;
}

# Returns { ok, message, reason, repaired }. Never returns an unvalidated draft.
sub accept_draft {
    my ($raw) = @_;
    unless (defined $raw && $raw =~ /\S/) {
        return { ok => 0, reason => 'empty message', message => '', repaired => 0 };
    }
    my $orig = normalize($raw);
    my $msg  = repair_message($orig);
    my $v    = validate($msg);
    return {
        ok       => $v->{ok} ? 1 : 0,
        reason   => $v->{reason} // '',
        message  => $msg,
        repaired => ($msg ne $orig) ? 1 : 0,
    };
}

# The strict retry prompt used to carry a literal worked example. Cheap coders
# echoed it verbatim, so the message box filled with a fictional task ("health
# alerts on the dashboard", _health_alert_notifications) that had nothing to do
# with the diff, and the commit reviewer then graded the real files against that
# example and blocked. Two guards: the prompt shows only the SHAPE of a message,
# and any draft that repeats the old example's identifiers when the diff has
# none is refused here.
my @EXAMPLE_TOKENS = (
    '_health_alert_notifications',
    '_get_system_notifications',
    'show health alerts on the dashboard',
    'show open health alerts on the dashboard',
    'danger banners appear on the admin dashboard',
);

sub echoes_example {
    my ($msg, $context) = @_;
    return 0 unless defined $msg && length $msg;
    $context = '' unless defined $context;
    for my $tok (@EXAMPLE_TOKENS) {
        next unless index($msg, $tok) >= 0;
        return 1 if index($context, $tok) < 0;
    }
    return 0;
}

sub extract_subject {
    my ($msg) = @_;
    $msg = normalize($msg // '');
    my ($first) = split /\n/, $msg, 2;
    $first //= '';
    $first =~ s/[ \t]+$//;
    return $first;
}

sub normalize {
    my ($msg) = @_;
    return '' unless defined $msg;
    $msg =~ s/\r\n/\n/g;
    $msg =~ s/\r/\n/g;
    # One wrapping fence only, and only when it wraps the whole message.
    if ($msg =~ /\A[ \t]*```[A-Za-z0-9_-]*[ \t]*\n(.*)\n```[ \t]*\z/s) {
        $msg = $1;
    }
    $msg =~ s/[ \t]+$//mg;
    $msg =~ s/\A\n+//;
    $msg =~ s/\n+\z//;
    $msg =~ s/\A[ \t]+//;
    $msg =~ s/[ \t]+\z//;
    return $msg;
}

sub todo_id_from_text {
    my ($text) = @_;
    return undef unless defined $text && length $text;
    if ($text =~ /todo\s*#?\s*(\d+)/i) {
        return $1;
    }
    if ($text =~ /#(\d{3,6})\b/) {
        return $1;
    }
    return undef;
}

sub build_context {
    my (%a) = @_;
    my $budget = $a{budget};
    $budget = 12000 unless defined $budget && $budget =~ /^\d+$/ && $budget > 0;

    my @head;
    if (defined $a{scope} && length $a{scope}) {
        push @head, 'Scope: ' . _one_line($a{scope});
    }
    if (ref $a{todo} eq 'HASH' && defined $a{todo}{id} && $a{todo}{id} =~ /(\d+)/) {
        my $title = _one_line($a{todo}{title} // '');
        push @head, "Linked todo #$1: $title";
    }
    if (ref $a{changelog} eq 'ARRAY') {
        for my $e (@{ $a{changelog} }) {
            next unless ref $e eq 'HASH';
            my $plain = _plain_changelog($e->{text} // '');
            next unless length $plain;
            my $label = _one_line($e->{path} // 'changelog');
            push @head, "Changelog $label:\n$plain";
        }
    }
    if (defined $a{name_status} && $a{name_status} =~ /\S/) {
        push @head, "Name-status:\n" . $a{name_status};
    }
    if (defined $a{stat} && $a{stat} =~ /\S/) {
        push @head, "Stat:\n" . $a{stat};
    }

    my $header = join("\n\n", @head);
    my $files = ref $a{files} eq 'ARRAY' ? $a{files} : [];

    my (@body, @names);
    my $n = 0;
    for my $f (@$files) {
        next unless ref $f eq 'HASH' && defined $f->{path} && length $f->{path};
        $n++;
        my $path = $f->{path};
        my $diff = $f->{diff};
        if ($n > $FILE_BODY_MAX || !defined $diff || !length $diff || _omit_body($path, $diff)) {
            push @names, $path;
            next;
        }
        push @body, $f;
    }

    my $names_block = _names_block(\@names);
    my $fixed = $header;
    if (length $names_block) {
        $fixed .= (length $fixed ? "\n\n" : '') . $names_block;
    }
    ($fixed, $names_block) = _fit_fixed($fixed, $header, \@names, $budget) if length($fixed) > $budget;

    my $remain = $budget - length($fixed);
    $remain -= 2 if length($fixed) && @body;
    $remain = 0 if $remain < 0;
    my $share = @body ? int($remain / @body) : 0;

    my @sections;
    my $spent = 0;
    for my $f (@body) {
        my $left = $remain - $spent;
        last if $left < 8;
        my $allow = $share < $left ? $share : $left;
        my $sec = _file_section($f->{path}, $f->{diff}, $allow);
        next unless length $sec;
        my $gap = @sections ? 1 : 0;
        last if $spent + $gap + length($sec) > $remain;
        push @sections, $sec;
        $spent += $gap + length($sec);
    }

    my $out = $fixed;
    if (@sections) {
        $out .= (length($out) ? "\n\n" : '') . join("\n", @sections);
    }
    return $out if length($out) <= $budget;
    # Should not happen. Drop file sections rather than cut a line in half.
    return length($fixed) <= $budget ? $fixed : _hard_fit($fixed, $budget);
}

sub build_prompt {
    my (%a) = @_;
    my $context = $a{context} // '';
    my $todo_id = $a{todo_id};
    if (!defined $todo_id && ref $a{todo} eq 'HASH') {
        $todo_id = $a{todo}{id};
    }
    my $footer = (defined $todo_id && $todo_id =~ /^(\d+)$/)
        ? "End with this exact footer line: Refs: todo #$1"
        : 'Do not add a Refs footer.';

    my $rules = <<'RULES';
The subject (72 characters or fewer, imperative mood, e.g. "fix(admin): show health alerts on the dashboard") must say what changed in behaviour, not which files were touched.
After the subject, a blank line is required.
Then 2-4 bullets, each starting with "- " (dash, space):
- Why: the bug, the missing behaviour, or the linked todo. Use the todo title, the changelog text, and comments or todo references in the diff.
- What the user will notice.
- Any risk, only if the context states one. Do not invent a risk.
A short per-file summary is fine after those lines. A bare list of file names is not a valid message.
Use the context: linked todo title and description, changelog entry text, hunk headers, and added or changed sub/function names.
Do NOT quote the diff. No code. No backticks. No code fences. No preamble such as "Here is". Output ONLY the commit message.
RULES

    if ($a{strict}) {
        my $why = $a{reject_reason};
        $why = 'it did not follow the rules' unless defined $why && length $why;
        $why =~ s/[\r\n]+/ /g;
        return <<"PROMPT";
The previous output was rejected because: $why
$rules
$footer
Shape only. Every word below is a placeholder; do not reuse any of it:
type(scope): what changed in behaviour

- Why: the defect or the missing behaviour, and the todo reference.
- Notice: what the user will see differently.
- Risk: only if the context states one.
$footer

Context:
$context
PROMPT
    }

    return <<"PROMPT";
Write a Conventional Commits message for this Perl/Catalyst change.
$rules
$footer

Context:
$context
PROMPT
}

sub template_message {
    my (%a) = @_;
    my @rows = _parse_name_status($a{name_status});
    if (!@rows && ref $a{files} eq 'ARRAY') {
        for my $f (@{ $a{files} }) {
            next unless ref $f eq 'HASH' && length($f->{path} // '');
            my $letter = $f->{status} // 'M';
            $letter = substr($letter, 0, 1);
            $letter = 'M' unless $letter =~ /^[AMDR]$/;
            push @rows, { path => $f->{path}, letter => $letter };
        }
    }

    my $todo_id;
    if (ref $a{todo} eq 'HASH' && defined $a{todo}{id} && $a{todo}{id} =~ /^(\d+)$/) {
        $todo_id = $1;
    }
    elsif (defined $a{todo_id} && $a{todo_id} =~ /^(\d+)$/) {
        $todo_id = $1;
    }
    if (!$todo_id) {
        my $blob = '';
        if (ref $a{changelog} eq 'ARRAY') {
            $blob .= join "\n", map { ref $_ eq 'HASH' ? ($_->{text} // '') : '' } @{ $a{changelog} };
        }
        if (ref $a{files} eq 'ARRAY') {
            $blob .= join "\n", map {
                ref $_ eq 'HASH' ? (($_->{path} // '') . "\n" . ($_->{diff} // '')) : ''
            } @{ $a{files} };
        }
        $blob .= "\n" . ($a{name_status} // '');
        $todo_id = todo_id_from_text($blob);
    }
    if ($todo_id) {
        $a{todo} = {} unless ref $a{todo} eq 'HASH';
        $a{todo}{id} = $todo_id unless defined $a{todo}{id};
    }

    my $title = _pick_title({ %a, _rows => \@rows }, scalar @rows);
    my $type  = _guess_type(
        join(' ', $title, _why_line(\%a, \@rows), _all_comments(\%a, \@rows)),
        \@rows,
    );

    my $scope = _scope_of(map { $_->{path} } @rows);
    my $subject = _fit72("$type($scope): $title");
    $subject = _fit72("$type($scope): update files") if _code_like($subject) || _diff_line($subject);
    $subject = 'chore(repo): update files' unless $subject =~ /[A-Za-z]/ && length($subject) <= $SUBJECT_MAX;

    my $msg = _assemble($subject, \@rows, $todo_id, \%a);
    return $msg if validate($msg)->{ok};

    # Weird paths can still poison a bullet. Drop to a subject-only message.
    $msg = $subject;
    $msg .= "\nRefs: todo #$todo_id" if defined $todo_id;
    return $msg if validate($msg)->{ok};
    return 'chore(repo): update files';
}

sub _assemble {
    my ($subject, $rows, $todo_id, $a) = @_;
    $a ||= {};
    my @bullets;
    my $why    = _why_line($a, $rows);
    my $notice = _notice_line($a, $rows);
    my $risk   = _risk_line($a);
    push @bullets, "- Why: $why" if $why;
    push @bullets, "- Notice: $notice" if $notice;
    push @bullets, "- Risk: $risk" if $risk;
    if (!@bullets) {
        # validate rejects a bare file list, so always keep one why line.
        my $fallback = $why || _one_line($a->{todo}{title} // '') || _title_from_diffs($a, $rows);
        $fallback = 'update the listed files' unless $fallback && $fallback =~ /[A-Za-z]/;
        push @bullets, "- Why: $fallback.";
    }

    my $n = @$rows;
    my $show = $n > $BULLET_MAX ? $BULLET_MAX : $n;
    my %file_of;
    if (ref $a->{files} eq 'ARRAY') {
        for my $f (@{ $a->{files} }) {
            next unless ref $f eq 'HASH' && length($f->{path} // '');
            $file_of{ $f->{path} } = $f;
        }
    }
    for my $i (0 .. $show - 1) {
        my $row = $rows->[$i];
        my $f = $file_of{ $row->{path} } || {};
        my $sum = _file_summary($row->{path}, $f->{diff}, $row->{letter});
        $sum = _safe_path($row->{path}) unless $sum && $sum =~ /[A-Za-z]/;
        push @bullets, "- $sum";
    }
    if ($n > $BULLET_MAX) {
        push @bullets, '- and ' . ($n - $BULLET_MAX) . ' more files';
    }
    my $msg = $subject;
    $msg .= "\n\n" . join("\n", @bullets) if @bullets;
    $msg .= "\nRefs: todo #$todo_id" if defined $todo_id;
    return $msg;
}

sub _preamble {
    my ($msg) = @_;
    return 1 if $msg =~ /you(?:'|’)ve provided/i;
    my $s = $msg;
    $s =~ s/^\s+//;
    return 1 if $s =~ /^(?:here is\b|here['’]s\b|it looks like\b|you(?:'|’)ve provided|you have provided|sure\b|certainly\b|i['’]ve\b|okay\b|ok,)/i;
    return 0;
}

sub _diff_line {
    my ($line) = @_;
    return 0 unless defined $line;
    my @cands = ($line);
    (my $trim = $line) =~ s/^\s+//;
    push @cands, $trim if $trim ne $line;
    for my $cand (@cands) {
        return 1 if $cand =~ /^\+/;
        return 1 if $cand =~ /^@@/;
        return 1 if $cand =~ /^diff --git\b/;
        return 1 if $cand =~ /^index /;
        return 1 if $cand eq '---';
        return 1 if $cand =~ /^--- (?:a\/|b\/|\/dev\/null)\b/;
        return 1 if $cand =~ /^-[^\s]/;
    }
    return 0;
}

# A wrapped English sentence (6+ words, mostly plain words) is prose, even when it
# ends in ';' or starts with a word such as "use". Real code has sigils and
# operators, so it fails this test. Found by replaying the Nov 2026 history:
# human messages like "use the agent that matches the page." were being rejected.
sub _prose {
    my ($text) = @_;
    return 0 unless defined $text;
    my @tok = grep { length } split /\s+/, $text;
    return 0 if @tok < 6;
    my $plain = grep { /\A[A-Za-z][A-Za-z'-]*[,;.:]?\z/ } @tok;
    return ($plain / @tok >= 0.65) ? 1 : 0;
}

sub _code_like {
    my ($line) = @_;
    return 0 unless defined $line;
    my $t = $line;
    $t =~ s/^\s+//;
    $t =~ s/\s+$//;
    return 0 unless length $t;
    return 0 if _prose($t);
    return 1 if $t =~ /[;{]\z/;
    return 1 if $t =~ /^(?:package|use|sub|my|our|def|import|class|function|return)(?:\s|;)/;
    return 1 if $t =~ /^\}(?:\s|;)/;
    return 0;
}

sub _ends_code {
    my ($text) = @_;
    $text //= '';
    $text =~ s/\s+$//;
    return 0 if _prose($text);
    return $text =~ /[;{]\z/ ? 1 : 0;
}

sub _one_line {
    my ($s) = @_;
    $s //= '';
    $s =~ s/[\r\n\t]+/ /g;
    $s =~ s/\s+/ /g;
    $s =~ s/^\s+|\s+$//g;
    return $s;
}

sub _plain_changelog {
    my ($text) = @_;
    $text //= '';
    $text =~ s{</(?:p|div|h[1-6]|li|tr|section)\s*>}{\n}gi;
    $text =~ s{<(?:br|p|div|h[1-6]|li|tr|section)\b[^>]*>}{\n}gi;
    $text =~ s/<[^>]+>//g;
    $text =~ s/&nbsp;/ /g;
    $text =~ s/&amp;/&/g;
    $text =~ s/&lt;/</g;
    $text =~ s/&gt;/>/g;
    $text =~ s/\r\n/\n/g;
    $text =~ s/[ \t]+$//mg;
    $text =~ s/\A\s+|\s+\z//g;
    return $text if length($text) <= 1500;
    my $cut = substr($text, 0, 1500);
    $cut =~ s/\n[^\n]*\z// if $cut =~ /\n/;
    $cut =~ s/\s+\z//;
    return $cut . "\n[... changelog text truncated]";
}

sub _omit_body {
    my ($path, $diff) = @_;
    $path //= '';
    return 1 if $path =~ m{(?:^|/)(?:package-lock\.json|yarn\.lock|composer\.lock|Cargo\.lock)$}i;
    return 1 if $path =~ /\.(?:png|jpe?g|gif|webp|ico|pdf|zip|gz|tgz|woff2?|ttf|eot|so|dylib|pyc|min\.js|min\.css|lock)$/i;
    return 0 unless defined $diff;
    return 1 if $diff =~ /^(?:Binary files |GIT binary patch)/m;
    return 1 if length($diff) > 100_000;
    return 0;
}

sub _names_block {
    my ($names) = @_;
    return '' unless $names && @$names;
    return "Other files (names only):\n" . join("\n", map { '- ' . _one_line($_) } @$names);
}

sub _fit_fixed {
    my ($fixed, $header, $names, $budget) = @_;
    # Prefer keeping the header (scope, todo, changelog). Shrink the name list.
    my @keep;
    my $block = '';
    for my $p (@$names) {
        my $line = '- ' . _one_line($p);
        my $trial = @keep
            ? $block . "\n" . $line
            : "Other files (names only):\n$line";
        my $joined = length($header) ? "$header\n\n$trial" : $trial;
        my $more = @$names - (@keep + 1);
        my $mark = $more > 0 ? "\n[... $more more files omitted]" : '';
        last if length($joined) + length($mark) > $budget;
        push @keep, $p;
        $block = $trial;
    }
    my $omitted = @$names - @keep;
    if ($omitted > 0 && length $block) {
        $block .= "\n[... $omitted more files omitted]";
    }
    my $out = $header;
    if (length $block && (length($header) ? length($header) + 2 : 0) + length($block) <= $budget) {
        $out .= (length($out) ? "\n\n" : '') . $block;
    }
    elsif (length($header) > $budget) {
        $out = _hard_fit($header, $budget);
    }
    return ($out, $block);
}

sub _hard_fit {
    my ($text, $budget) = @_;
    return $text if length($text) <= $budget;
    my $mark = "\n[... context truncated]";
    my $room = $budget - length($mark);
    return $mark if $room < 1;
    my $cut = substr($text, 0, $room);
    $cut =~ s/\n[^\n]*\z// if $cut =~ /\n/;
    return $cut . $mark;
}

sub _file_section {
    my ($path, $diff, $allow) = @_;
    return '' if !defined $allow || $allow < 8;
    my @hunks;
    my @changed;
    for my $line (split /\n/, $diff // '') {
        if ($line =~ /^@@/) {
            push @hunks, $line;
            next;
        }
        next if $line =~ /^ /;
        next if $line =~ /^\+\+\+/ || $line =~ /^---/ || $line =~ /^diff --git/ || $line =~ /^index /;
        push @changed, $line if $line =~ /^[+-]/;
    }
    my $total = scalar @changed;
    my $marker_for = sub {
        my ($shown) = @_;
        my $left = $total - $shown;
        return '' if $left <= 0;
        return "[... $left more changed lines omitted]";
    };

    my $base = '### ' . _one_line($path);
    my $full_mark = $marker_for->(0);
    if ($total > 0 && length($base) + 1 + length($full_mark) > $allow && length($base) + 1 + length($marker_for->($total > $CHANGED_MAX ? $CHANGED_MAX : 0)) > $allow) {
        return '' if length($base) + 1 + length($full_mark) > $allow;
    }

    my @out = ($base);
    my $len = length($base);
    for my $h (@hunks) {
        my $reserve = length($marker_for->(0)) + 1;
        last if $len + 1 + length($h) + $reserve > $allow;
        push @out, $h;
        $len += 1 + length($h);
    }
    my $shown = 0;
    for my $c (@changed) {
        last if $shown >= $CHANGED_MAX;
        my $next_shown = $shown + 1;
        my $mark = $marker_for->($next_shown);
        my $need = 1 + length($c) + (length($mark) ? 1 + length($mark) : 0);
        last if $len + $need > $allow;
        push @out, $c;
        $len += 1 + length($c);
        $shown = $next_shown;
    }
    if ($shown < $total) {
        my $mark = $marker_for->($shown);
        if ($len + 1 + length($mark) <= $allow) {
            push @out, $mark;
        }
        elsif ($shown == 0 && length($base) + 1 + length($mark) <= $allow) {
            return $base . "\n" . $mark;
        }
        else {
            return '' unless $shown < $total;
            # A section without the omitted marker would hide a cut. Refuse it.
            return '' if $shown > 0 && $len + 1 + length($mark) > $allow;
        }
    }
    return join("\n", @out);
}

sub _parse_name_status {
    my ($text) = @_;
    my @rows;
    for my $line (split /\n/, $text // '') {
        next unless $line =~ /\S/;
        my @f = split /\t/, $line;
        next if @f < 2;
        my $st = $f[0];
        my $letter = substr($st, 0, 1);
        $letter = 'M' unless $letter =~ /^[AMDR]$/;
        push @rows, { path => $f[-1], letter => $letter, status => $st };
    }
    return @rows;
}

sub _pick_title {
    my ($a, $nfiles) = @_;
    if (ref $a->{changelog} eq 'ARRAY') {
        for my $e (@{ $a->{changelog} }) {
            next unless ref $e eq 'HASH';
            my $h = _h3_title($e->{text} // '');
            return $h if defined $h && $h =~ /[A-Za-z]/;
        }
    }
    if (ref $a->{todo} eq 'HASH' && ($a->{todo}{title} // '') =~ /[A-Za-z]/) {
        return _one_line($a->{todo}{title});
    }
    my $from_diff = _title_from_diffs($a, $a->{_rows});
    return $from_diff if $from_diff;
    # When called from template_message we can also look at files directly.
    $from_diff = _title_from_diffs($a, undef);
    return $from_diff if $from_diff;
    $nfiles ||= 0;
    return "update $nfiles file(s)";
}

sub _h3_title {
    my ($text) = @_;
    return undef unless defined $text && $text =~ m{<h3\b[^>]*>(.*?)</h3>}is;
    my $h = $1;
    $h =~ s/<[^>]+>//g;
    $h =~ s/&amp;/&/g;
    $h =~ s/&nbsp;/ /g;
    $h =~ s/&mdash;/ - /g;
    $h =~ s/&ndash;/ - /g;
    # Date prefix, then a separator (hyphen, em dash, or its UTF-8 bytes).
    $h =~ s/^\s*\d{4}-\d{2}-\d{2}\s+\S+\s+//;
    $h = _one_line($h);
    return length $h ? $h : undef;
}

sub _guess_type {
    my ($title, $rows) = @_;
    my @paths = map { $_->{path} } @$rows;
    if (@paths && !grep { $_ !~ m{Documentation|changelog|(?:^|/)docs/|\.md$}i } @paths) {
        return 'docs';
    }
    if (@paths && !grep { $_ !~ m{(?:^|/)t/|\.t$} } @paths) {
        return 'test';
    }
    if (($title // '') =~ /\b(fix|bug|reject|broken|unseen|missing)\b/i
        || ($title // '') =~ /never reached|did not reach|doesn't reach/i) {
        return 'fix';
    }
    if (grep { m{(?:^|/)[^/]*fix[^/]*$}i } @paths) {
        return 'fix';
    }
    if (grep { ($_->{letter} // '') eq 'A' } @$rows) {
        return 'feat';
    }
    return 'chore';
}

sub _scope_of {
    my (@paths) = @_;
    return 'repo' unless @paths;
    my %n;
    my @order;
    for my $p (@paths) {
        my $a = _area($p);
        if (!$n{$a}++) {
            push @order, $a;
        }
    }
    my $i = 0;
    my %ord = map { $_ => $i++ } @order;
    my ($best) = sort { $n{$b} <=> $n{$a} || $ord{$a} <=> $ord{$b} } @order;
    $best = lc($best // 'repo');
    $best =~ s/[^a-z0-9_-]//g;
    return length $best ? $best : 'repo';
}

sub _area {
    my ($path) = @_;
    $path //= '';
    return 'docs' if $path =~ m{Documentation|changelog|(?:^|/)docs/}i;
    return 'ai2'  if $path =~ /AI2/i;
    return 'git'  if $path =~ m{git-dashboard|(?:^|/)Git\.pm$|(?:^|/)Admin/Git}i;
    return 'admin' if $path =~ /AdminDashboard/i;
    return 'util' if $path =~ m{/Util/}i;

    return 'test' if $path =~ m{(?:^|/)t/} || $path =~ /\.t$/;
    return 'root' if $path =~ m{(?:^|/)root/}i;
    for my $seg (split m{/}, $path) {
        next if $seg eq '' || $seg =~ /^(?:Comserv|lib|Controller|Model|Admin|static|js)$/i;
        $seg =~ s/\.[^.]+$//;
        $seg = lc $seg;
        $seg =~ s/[^a-z0-9_-]//g;
        return $seg if length $seg;
    }
    return 'app';
}

sub _fit72 {
    my ($s) = @_;
    $s = _one_line($s);
    return 'update files' unless $s =~ /[A-Za-z]/;
    return $s if length($s) <= $SUBJECT_MAX;
    my $cut = substr($s, 0, $SUBJECT_MAX);
    if ($cut =~ /\s/) {
        $cut =~ s/\s+\S*$//;
        $cut =~ s/[\s,;:.\-]+$//;
    }
    $cut =~ s/\s+$//;
    # Do not leave a dangling preposition or article.
    while ($cut =~ /\s(?:the|a|an|of|for|from|to|and|or|with|on|at|in|by|as|into|than|then)$/i) {
        $cut =~ s/\s+\S+$//;
        $cut =~ s/[\s,;:.\-]+$//;
    }
    if (!length $cut || $cut !~ /[A-Za-z]/) {
        $cut = substr($s, 0, $SUBJECT_MAX);
        $cut =~ s/\s+$//;
    }
    return $cut;
}

sub _safe_path {
    my ($p) = @_;
    $p = _one_line($p // '');
    $p =~ s/`+//g;
    $p =~ s/[;{}]+//g;
    $p =~ s/^\++//;
    $p =~ s/^-+//;
    $p =~ s/^\s+|\s+$//g;
    $p = 'file' unless length $p;
    $p = substr($p, 0, 80) if length($p) > 80;
    return $p;
}


sub _body_is_file_list {
    my ($lines) = @_;
    return 0 unless $lines && @$lines;
    for my $line (@$lines) {
        return 0 unless _path_only_bullet($line);
    }
    return 1;
}

sub _path_only_bullet {
    my ($line) = @_;
    $line = '' unless defined $line;
    $line =~ s/^\s+|\s+$//g;
    return 0 unless $line =~ s/^-\s+//;
    return 1 if $line =~ /^and \d+ more files?\.?$/i;
    $line =~ s/\s*\(([AMDR])\)\s*$//;
    return 0 if $line =~ /\s/;
    return 1 if $line =~ m{/} || $line =~ /\.[A-Za-z0-9]{1,8}$/;
    return 0;
}

sub _todo_blob {
    my ($a) = @_;
    my @bits;
    if (ref $a->{todo} eq 'HASH') {
        push @bits, $a->{todo}{title} // '', $a->{todo}{description} // '';
    }
    if (ref $a->{changelog} eq 'ARRAY') {
        for my $e (@{ $a->{changelog} }) {
            next unless ref $e eq 'HASH';
            push @bits, _plain_changelog($e->{text} // '');
        }
    }
    return join("\n", grep { defined && /\S/ } @bits);
}

sub _changelog_field {
    my ($text, $name) = @_;
    return '' unless defined $text && length $name;
    if ($text =~ /(?:^|\n)\s*\Q$name\E\s*[.:]\s*(.+?)(?=(?:\n\s*(?:What|Why|Files|Risk|Notice)\s*[.:])|\z)/is) {
        my $v = _one_line($1);
        $v =~ s/^<[^>]+>//;
        return $v if $v =~ /[A-Za-z]/;
    }
    return '';
}

sub _comment_text {
    my ($t) = @_;
    $t //= '';
    $t =~ s/^\s+//;
    my $c;
    if ($t =~ m{^(?:#|//)\s*(.*)$}) {
        $c = $1;
    }
    elsif ($t =~ m{^/\*\s*(.*?)\s*\*/\s*$}) {
        $c = $1;
    }
    else {
        return;
    }
    $c =~ s/^#\s*//;
    $c = _one_line($c);
    return unless $c =~ /[A-Za-z]/;
    return if $c =~ /^(?:Owner|Last Modified|vim:|Copyright|use strict|use warnings)/i;
    return $c;
}

# Join consecutive added comment lines so wrapped comments stay one thought.
sub _comments_from_diff {
    my ($diff) = @_;
    my @out;
    my $buf = '';
    my $flush = sub {
        return unless $buf =~ /[A-Za-z]/;
        push @out, $buf;
        $buf = '';
    };
    for my $line (split /\n/, $diff // '') {
        unless ($line =~ /^\+/ && $line !~ /^\+\+\+/) {
            $flush->();
            next;
        }
        (my $t = $line) =~ s/^\+//;
        my $c = _comment_text($t);
        if (!defined $c) {
            $flush->();
            next;
        }
        if (!length $buf) {
            $buf = $c;
            next;
        }
        # Continuation of a wrapped comment: previous line did not end a
        # sentence, or this line starts mid-phrase (lowercase / closing paren).
        if ($buf !~ /[.!?]["')\]]?\s*$/ || $c =~ /^(?:[a-z]|[)\],])/ ) {
            $buf .= " $c";
        }
        else {
            $flush->();
            $buf = $c;
        }
    }
    $flush->();
    return @out;
}

sub _subs_from_diff {
    my ($diff) = @_;
    my (%added, %removed, @hunk, %hunk_seen);
    for my $line (split /\n/, $diff // '') {
        if ($line =~ /^@@/) {
            if ($line =~ /\bsub\s+(\w+)/ || $line =~ /\bfunction\s+(\w+)/) {
                push @hunk, $1 unless $hunk_seen{$1}++;
            }
            next;
        }
        if ($line =~ /^\+\s*(?:async\s+)?(?:sub|function|def)\s+(\w+)/) {
            $added{$1} = 1;
        }
        elsif ($line =~ /^\-\s*(?:async\s+)?(?:sub|function|def)\s+(\w+)/) {
            $removed{$1} = 1;
        }
    }
    my @new     = grep { !$removed{$_} } sort keys %added;
    my @changed = grep { $removed{$_} } sort keys %added;
    my @del     = grep { !$added{$_} } sort keys %removed;
    return { added => \@new, changed => \@changed, removed => \@del, hunk => \@hunk };
}

sub _name_list {
    my ($names) = @_;
    return '' unless $names && @$names;
    my $max = 4;
    my @show = @$names;
    my $extra = 0;
    if (@show > $max) {
        $extra = @show - $max;
        @show = @show[0 .. $max - 1];
    }
    my $s = join(', ', @show);
    $s .= " and $extra more" if $extra;
    return $s;
}

sub _fit_bullet {
    my ($text) = @_;
    $text = _one_line($text // '');
    $text =~ s/[;{]+$//;
    return $text if length($text) <= 160;
    my $cut = substr($text, 0, 160);
    $cut =~ s/\s+\S*$//;
    $cut =~ s/[\s,;:.]+$//;
    return $cut if $cut =~ /[A-Za-z]/;
    return substr($text, 0, 160);
}

sub _file_summary {
    my ($path, $diff, $letter) = @_;
    $letter = 'M' unless defined $letter && $letter =~ /^[AMDR]$/;
    my $base = $path // '';
    $base =~ s{.*/}{};
    $base = _safe_path($base);
    # A new test file is described by its name; listing Fake* helpers
    # (sub new, sub all, ...) is noise.
    if ($letter eq 'A' && $path =~ /(?:^|\/)t\/|\.t$/) {
        my $text = _fit_bullet("Add $base");
        $text .= '.' if $text =~ /[A-Za-z0-9)]$/;
        return $text;
    }
    if ($path =~ /\.(?:css|scss)$/) {
        my ($c) = _comments_from_diff($diff);
        if ($c && length($c) <= 120) {
            (my $t = $c) =~ s/^#?\s*(?:todo\s*)?#?\d+\s*:\s*//i;
            my $text = _fit_bullet("$base: $t");
            $text .= '.' if $text =~ /[A-Za-z0-9)]$/;
            return $text;
        }
    }
    my $subs = _subs_from_diff($diff);
    my @added   = _distinctive_subs($subs->{added});
    my @changed = _distinctive_subs($subs->{changed});
    my @removed = _distinctive_subs($subs->{removed});
    my @hunk    = _distinctive_subs($subs->{hunk});
    my @bits;
    if (@added) {
        push @bits, 'add ' . _name_list(\@added);
    }
    if (@changed) {
        push @bits, 'change ' . _name_list(\@changed);
    }
    if (@removed) {
        push @bits, 'remove ' . _name_list(\@removed);
    }
    if (!@bits && @hunk) {
        push @bits, 'update ' . _name_list(\@hunk);
    }
    my $text;
    if (@bits) {
        $text = "$base: " . join('; ', @bits);
    }
    elsif ($letter eq 'A') {
        $text = "Add $base";
    }
    elsif ($letter eq 'D') {
        $text = "Remove $base";
    }
    else {
        $text = "Update $base";
    }
    $text = _fit_bullet($text);
    $text =~ s/[.]+$//;
    $text .= '.' if $text =~ /[A-Za-z0-9)]$/;
    return $text;
}

sub _all_comments {
    my ($a, $rows) = @_;
    my @c;
    if (ref $a->{files} eq 'ARRAY') {
        for my $f (@{ $a->{files} }) {
            next unless ref $f eq 'HASH';
            push @c, _comments_from_diff($f->{diff});
        }
    }
    return @c;
}

sub _best_reason_comment {
    my (@comments) = @_;
    my @scored;
    for my $c (@comments) {
        my $score = length($c);
        $score += 80 if $c =~ /never |so that|so a |missing|unseen|bug|should |must |did not|didn't/i;
        $score += 40 if $c =~ /todo\s*#?\s*\d+/i;
        push @scored, [ $score, $c ];
    }
    return '' unless @scored;
    @scored = sort { $b->[0] <=> $a->[0] } @scored;
    return $scored[0][1];
}

sub _why_line {
    my ($a, $rows) = @_;
    my $blob = _todo_blob($a);
    my $from_cl = _changelog_field($blob, 'Why');
    return _fit_bullet($from_cl) if $from_cl;
    if (ref $a->{todo} eq 'HASH') {
        my $desc = _one_line($a->{todo}{description} // '');
        if ($desc =~ /[A-Za-z]/) {
            $desc =~ s/^(?:todo\s*#?\d+\s*[:.-]\s*)//i;
            return _fit_bullet($desc);
        }
        my $title = _one_line($a->{todo}{title} // '');
        # Prefer a diff comment over repeating the title alone when both exist.
    }
    my $comment = _best_reason_comment(_all_comments($a, $rows));
    if ($comment) {
        my @sent = map { _strip_todo_prefix($_) } _sentences($comment);
        @sent = grep { /[A-Za-z]/ } @sent;
        my $why = $comment;
        my ($reason) = grep { /never |so that|so a |missing|unseen|bug|did not|didn't/i } @sent;
        if ($reason) {
            $why = $reason;
        }
        elsif (@sent && length($sent[0]) >= 40) {
            $why = $sent[0];
        }
        $why = _strip_todo_prefix($why);
        my $id;
        if (ref $a->{todo} eq 'HASH' && defined $a->{todo}{id} && $a->{todo}{id} =~ /^(\d+)$/) {
            $id = $1;
        }
        $id ||= todo_id_from_text($comment);
        $why .= " (todo #$id)" if $id && $why !~ /todo\s*#?\s*$id/i;
        return _fit_bullet($why);
    }
    if (ref $a->{todo} eq 'HASH' && ($a->{todo}{title} // '') =~ /[A-Za-z]/) {
        return _fit_bullet($a->{todo}{title});
    }
    return '';
}

sub _notice_line {
    my ($a, $rows) = @_;
    my $blob = _todo_blob($a);
    for my $key ('Notice', 'What') {
        my $v = _changelog_field($blob, $key);
        return _fit_bullet($v) if $v;
    }
    my @comments = _all_comments($a, $rows);
    my $why = _best_reason_comment(@comments);
    my $why_line = _why_line($a, $rows);
    if ($why) {
        my @sent = map { _strip_todo_prefix($_) } _sentences($why);
        for my $st (@sent) {
            next if $why_line && index(lc($why_line), lc($st)) >= 0;
            return _fit_bullet($st) if $st =~ /banner|notice|user|dashboard|appear|surface|style|visible|see |shows? |ack|resolve/i;
        }
    }
    for my $c (@comments) {
        next if $why && $c eq $why;
        my $st = _strip_todo_prefix($c);
        next if $why_line && index(lc($why_line), lc($st)) >= 0;
        next unless $st =~ /banner|notice|user|dashboard|appear|surface|style|visible|see |shows? /i;
        return _fit_bullet($st);
    }
    return '';
}

sub _sentences {
    my ($text) = @_;
    $text = _one_line($text // '');
    my @s = split /(?<=[.!?])\s+/, $text;
    return grep { /[A-Za-z]/ } @s;
}

sub _risk_line {
    my ($a) = @_;
    my $blob = _todo_blob($a);
    my $v = _changelog_field($blob, 'Risk');
    return _fit_bullet($v) if $v;
    return '';
}

sub _strip_todo_prefix {
    my ($t) = @_;
    $t = _one_line($t // '');
    $t =~ s/^(?:#\s*)?(?:todo\s*)?#?\d{3,6}\s*:\s*//i;
    $t =~ s/^#\s*//;
    return $t;
}

sub _distinctive_subs {
    my ($names) = @_;
    my %generic = map { $_ => 1 } qw(
        new all search get set can isa DESTROY BUILD TIEHASH TIEARRAY
        model resultset count param create update delete insert
        level category description message type link
    );
    return grep { !$generic{$_} && length($_) > 3 } @{ $names || [] };
}

sub _title_from_diffs {
    my ($a, $rows) = @_;
    my (@added, %seen);
    if (ref $a->{files} eq 'ARRAY') {
        for my $f (@{ $a->{files} }) {
            next unless ref $f eq 'HASH';
            my $path = $f->{path} // '';
            next if $path =~ m{(?:^|/)t/} || $path =~ /\.t$/;
            my $subs = _subs_from_diff($f->{diff});
            for my $n (_distinctive_subs($subs->{added})) {
                push @added, $n unless $seen{$n}++;
            }
        }
    }
    # A short, distinctive new sub name makes a better subject than a
    # wrapped comment that will be cut at 72 characters.
    if (@added && @added <= 3) {
        return 'add ' . _name_list(\@added);
    }
    my @comments = _all_comments($a, $rows);
    for my $c (@comments) {
        (my $t = $c) =~ s/^#?\s*(?:todo\s*)?#?\d+\s*:\s*//i;
        $t = _one_line($t);
        next unless $t =~ /\b(must|should|never|add|show|fix)\b/i;
        # Only use a comment that already fits, or that _fit72 can end cleanly.
        if (length($t) <= $SUBJECT_MAX - 12) {
            return $t;
        }
    }
    if (@added) {
        return 'add ' . _name_list(\@added);
    }
    return '';
}


1;
