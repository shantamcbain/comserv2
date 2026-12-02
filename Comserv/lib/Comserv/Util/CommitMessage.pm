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

    return { ok => 1, reason => '' };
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

    if ($a{strict}) {
        my $why = $a{reject_reason};
        $why = 'it did not follow the rules' unless defined $why && length $why;
        $why =~ s/[\r\n]+/ /g;
        return <<"PROMPT";
The previous output was rejected because: $why
Output ONLY the commit message. No preamble such as "Here is". No code. No backticks. No code fences. Do not quote the diff.
Subject <= 72 characters, imperative mood, for example "fix(git): describe the change".
Blank line, then 1-4 bullets each starting with "- " (dash, space) saying WHAT and WHY.
$footer
Example:
fix(git): reject invalid commit drafts

- Check the subject length and require a blank line before the body.
- Keep bullets as dash-space text, not diff lines.
$footer

Context:
$context
PROMPT
    }

    return <<"PROMPT";
Write a Conventional Commits message for this change.
Subject: <= 72 characters, imperative mood, for example "fix(git): describe the change".
Then a blank line.
Then 1-4 bullets, each starting with "- " (dash, space), saying WHAT changed and WHY.
Do NOT quote the diff. No code. No backticks. No code fences.
No preamble such as "Here is". Output ONLY the commit message.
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

    my $title = _pick_title(\%a, scalar @rows);
    my $type  = _guess_type($title, \@rows);
    my $scope = _scope_of(map { $_->{path} } @rows);
    my $subject = _fit72("$type($scope): $title");
    $subject = _fit72("$type($scope): update files") if _code_like($subject) || _diff_line($subject);
    $subject = 'chore(repo): update files' unless $subject =~ /[A-Za-z]/ && length($subject) <= $SUBJECT_MAX;

    my $todo_id;
    if (ref $a{todo} eq 'HASH' && defined $a{todo}{id} && $a{todo}{id} =~ /^(\d+)$/) {
        $todo_id = $1;
    }
    elsif (defined $a{todo_id} && $a{todo_id} =~ /^(\d+)$/) {
        $todo_id = $1;
    }

    my $msg = _assemble($subject, \@rows, $todo_id);
    return $msg if validate($msg)->{ok};

    # Weird paths can still poison a bullet. Drop to a subject-only message.
    $msg = $subject;
    $msg .= "\nRefs: todo #$todo_id" if defined $todo_id;
    return $msg if validate($msg)->{ok};
    return 'chore(repo): update files';
}

sub _assemble {
    my ($subject, $rows, $todo_id) = @_;
    my $n = @$rows;
    my $show = $n > $BULLET_MAX ? $BULLET_MAX : $n;
    my @bullets;
    for my $i (0 .. $show - 1) {
        my $p = _safe_path($rows->[$i]{path});
        my $L = $rows->[$i]{letter};
        $L = 'M' unless defined $L && $L =~ /^[AMDR]$/;
        push @bullets, "- $p ($L)";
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
    if (($title // '') =~ /\b(fix|bug|reject|broken)\b/i) {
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
    my ($best) = sort { $n{$b} <=> $n{$a} } @order;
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

1;
