package Comserv::Util::EditorEdits;
# SEARCH/REPLACE change-only edits for the AI2 editor (todo #2924, E4b).
#
# apply() takes a list of {path, search, replace} hunks and applies them to
# EXISTING files under the editor root. It is all-or-nothing:
#   * every SEARCH must match the file as it is on disk exactly once, on whole
#     lines (a hunk that matches zero or several places fails the request);
#   * hunks of one file may not overlap; they are matched against the file as
#     it was read, so their order does not matter;
#   * every touched file must pass the same guards as save_file (elision,
#     shrink, insecure TLS, perl -c for .pm/.pl) before anything is written;
#   * files are replaced with write-temp + rename, and when a later file
#     cannot be written the earlier ones are put back.
# Confinement is Comserv::Util::EditorFile's (_resolve_path/_path_allowed, no
# leaf symlinks) - this module never opens a path that fails those checks.
# File content is never logged or put in error text beyond a short hint.
use strict;
use warnings;
use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Temp qw(tempfile);
use File::Spec;
use Encode qw(decode encode FB_CROAK);
use B ();
use Comserv::Util::EditorFile ();

our $MAX_HUNKS       = 60;
our $MAX_TOTAL_BYTES = 2 * 1024 * 1024;
our $MAX_FILE_BYTES  = 5 * 1024 * 1024;

# Returns { success => 1, files => [...] } or
# { success => 0, error, code, status, hunks => [ per-hunk results ], detail }.
sub apply {
    my ($class, $c, $edits, %o) = @_;

    my $bad = sub { return { success => 0, error => $_[0], code => ($_[1] // 'bad_request'), status => ($_[2] // 400), hunks => [] } };

    return $bad->('No edits provided') unless ref $edits eq 'ARRAY' && @$edits;
    return $bad->("Too many hunks (max $MAX_HUNKS)") if @$edits > $MAX_HUNKS;

    my $total = 0;
    my @h;    # normalised hunks, original order
    for my $i (0 .. $#$edits) {
        my $e = $edits->[$i];
        return $bad->('Each edit must be an object {path, search, replace}') unless ref $e eq 'HASH';
        for my $k (qw(path search replace)) {
            return $bad->("Hunk " . ($i + 1) . ": '$k' must be a string")
                unless _is_str($e->{$k});
        }
        return $bad->("Hunk " . ($i + 1) . ': path is empty') unless length $e->{path};
        $total += length($e->{search}) + length($e->{replace});
        push @h, { index => $i + 1, path => $e->{path}, search => $e->{search}, replace => $e->{replace} };
    }
    return $bad->('Edits are too large', 'too_large', 413) if $total > $MAX_TOTAL_BYTES;

    my $ef = Comserv::Util::EditorFile->new($c);

    # ---- 1. resolve + read every file once --------------------------------
    my (%file, @order);
    my @results = map { { index => $_->{index}, path => $_->{path}, ok => 1 } } @h;
    my $forbidden;
    for my $hk (@h) {
        my $rel = $ef->_normalize_rel($hk->{path});
        my $full = defined $rel ? $ef->_resolve_path($rel) : undef;
        if (!$full || !$ef->_path_allowed($full) || -l $full || $rel =~ m{(?:^|/)\.(?:git|ssh|gnupg|aws)(?:/|$)}) {
            $forbidden = 1;
            _fail($results[$hk->{index} - 1], 'path is not allowed');
            next;
        }
        $hk->{rel} = $rel;
        next if $file{$rel};
        $file{$rel} = { rel => $rel, full => $full, hunks => [] };
        push @order, $rel;
    }
    if ($forbidden) {
        return { success => 0, error => 'Forbidden', code => 'forbidden', status => 403, hunks => \@results,
                 detail => 'One or more paths are outside the editor root or not editable. Nothing was changed.' };
    }

    my $failed = 0;
    for my $rel (@order) {
        my $f = $file{$rel};
        my @hunk_res = grep { $_->{path} && $ef->_normalize_rel($_->{path}) eq $rel } @results;
        if (!-f $f->{full}) {
            _fail($_, 'file does not exist (use create_file for a new file)') for @hunk_res;
            $failed = 1;
            next;
        }
        if ((-s $f->{full}) > $MAX_FILE_BYTES) {
            _fail($_, 'file is too large to edit this way') for @hunk_res;
            $failed = 1;
            next;
        }
        my $raw = _slurp_raw($f->{full});
        my $text = defined $raw ? eval { decode('UTF-8', my $copy = $raw, FB_CROAK) } : undef;   # decode would eat its source
        if (!defined $text) {
            _fail($_, 'file is not readable UTF-8 text') for @hunk_res;
            $failed = 1;
            next;
        }
        $f->{raw}  = $raw;
        $f->{text} = $text;
        my @mode = stat($f->{full});
        $f->{mode} = $mode[2] & 07777;
    }

    # ---- 2. locate every hunk ---------------------------------------------
    for my $hk (@h) {
        my $res = $results[$hk->{index} - 1];
        next unless $res->{ok};
        my $f = $file{$hk->{rel}};
        next unless defined $f->{text};
        my $loc = _locate($f->{text}, $hk->{search}, $hk->{replace});
        if ($loc->{error}) {
            _fail($res, $loc->{error});
            $res->{line} = $loc->{line} if $loc->{line};
            $res->{code} = $loc->{code} || 'no_match';
            $failed = 1;
            next;
        }
        $hk->{start}   = $loc->{start};
        $hk->{end}     = $loc->{end};
        $hk->{new}     = $loc->{replace};
        $res->{line}   = $loc->{line};
        push @{ $f->{hunks} }, $hk;
    }

    # ---- 3. overlap check, build new text ---------------------------------
    for my $rel (@order) {
        my $f = $file{$rel};
        next unless defined $f->{text} && @{ $f->{hunks} };
        my @s = sort { $a->{start} <=> $b->{start} || $a->{index} <=> $b->{index} } @{ $f->{hunks} };
        my $prev;
        for my $hk (@s) {
            if ($prev && $hk->{start} < $prev->{end}) {
                my $res = $results[$hk->{index} - 1];
                _fail($res, "overlaps hunk $prev->{index}; merge them into one hunk");
                $res->{code} = 'overlap';
                $failed = 1;
            }
            $prev = $hk;
        }
    }
    if ($failed) {
        return { success => 0, error => 'Edit failed', code => 'no_match', status => 422, hunks => \@results,
                 detail => 'Not every SEARCH matched exactly once. Nothing was changed.' };
    }

    my @plan;
    for my $rel (@order) {
        my $f = $file{$rel};
        my $new = $f->{text};
        for my $hk (sort { $b->{start} <=> $a->{start} } @{ $f->{hunks} }) {
            substr($new, $hk->{start}, $hk->{end} - $hk->{start}) = $hk->{new};
        }
        if ($new eq $f->{text}) {
            my @idx = map { $_->{index} } @{ $f->{hunks} };
            _fail($results[$_ - 1], 'replacement is identical to the existing text') for @idx;
            $failed = 1;
            next;
        }
        $f->{new} = $new;
    }
    if ($failed) {
        return { success => 0, error => 'Edit failed', code => 'no_change', status => 422, hunks => \@results,
                 detail => 'A hunk would not change anything. Nothing was changed.' };
    }

    # ---- 4. guards on every file, before any write -------------------------
    for my $rel (@order) {
        my $f = $file{$rel};
        if (my $refusal = $ef->check_content($f->{text}, $f->{new},
                confirm_shrink => $o{confirm_shrink}, ack_insecure_tls => $o{ack_insecure_tls})) {
            $refusal->{path}  = $rel;
            $refusal->{hunks} = \@results;
            $refusal->{detail} = "$rel: " . ($refusal->{detail} // '') . ' Nothing was changed.';
            return $refusal;
        }
        if ($rel =~ /\.(?:pm|pl)$/i) {
            my $err = _perl_syntax($ef->{root}, $f->{new});
            if (defined $err) {
                return { success => 0, error => 'Syntax error', code => 'syntax', status => 422, path => $rel,
                         hunks => \@results, detail => "$rel: $err",
                         hint => 'Nothing was changed. Fix the replacement and try again.' };
            }
        }
    }

    # ---- 5. write atomically, roll back on failure ---------------------------
    my @done;
    for my $rel (@order) {
        my $f = $file{$rel};
        # The file must still be what we matched against.
        my $now = _slurp_raw($f->{full});
        if (!defined $now || $now ne $f->{raw}) {
            _rollback(\@done);
            return { success => 0, error => 'File changed on disk', code => 'changed', status => 409, path => $rel,
                     hunks => \@results,
                     detail => "$rel changed while the edit was being prepared. Nothing was changed; try again." };
        }
        my $bak = "$f->{full}.bak";
        unlink $bak if -f $bak;
        eval { copy($f->{full}, $bak); 1 };
        my $err = _atomic_write($f->{full}, encode('UTF-8', $f->{new}), $f->{mode});
        if (defined $err) {
            _rollback(\@done);
            return { success => 0, error => 'Failed to write file', code => 'write', status => 500, path => $rel,
                     hunks => \@results, detail => "$rel: $err. Files already written were restored." };
        }
        push @done, $f;
    }

    my @files = map {
        my $f = $_;
        my $nl = sub { my $t = shift; my $n = () = $t =~ /\n/g; $n };
        {
            path         => $f->{rel},
            hunks        => scalar(@{ $f->{hunks} }),
            mtime        => (stat($f->{full}))[9],
            bytes        => length(encode('UTF-8', $f->{new})),
            lines_before => $nl->($f->{text}),
            lines_after  => $nl->($f->{new}),
        }
    } @done;

    return { success => 1, files => \@files, hunks => \@results };
}

# A real string (a JSON number or boolean is not).
sub _is_str { my $v = shift; return 0 if !defined $v || ref $v; return (B::svref_2object(\$v)->FLAGS & B::SVp_POK) ? 1 : 0 }

sub _fail { my ($res, $why) = @_; $res->{ok} = 0; $res->{reason} = $why; return }

sub _slurp_raw {
    my ($full) = @_;
    return eval { open my $fh, '<:raw', $full or die; local $/; my $r = <$fh>; close $fh; defined $r ? $r : '' };
}

sub _line_no { my ($text, $pos) = @_; my $n = () = substr($text, 0, $pos) =~ /\n/g; return $n + 1 }

# Find $search in $text exactly once, on whole lines.
# Returns { start, end, replace, line } or { error, code, line? }.
sub _locate {
    my ($text, $search, $replace) = @_;

    return { error => 'SEARCH text is empty (to add a new file use create_file)', code => 'empty_search' } unless length $search;
    return { error => 'SEARCH is only whitespace; include some real lines to anchor the change', code => 'empty_search' } unless $search =~ /\S/;

    my $crlf = ($text =~ /\r\n/ && $text !~ /(?<!\r)\n/) ? 1 : 0;
    if ($crlf) { s/\r?\n/\r\n/g for ($search, $replace) }

    my @cand = ([$search, $replace]);
    # A last line with no trailing newline in the file: let a "line\n" hunk match it.
    if ($search =~ /\n\z/ && $text !~ /\n\z/) {
        my ($s2, $r2) = ($search, $replace);
        $s2 =~ s/\r?\n\z//;
        $r2 =~ s/\r?\n\z//;
        push @cand, [$s2, $r2, 'eof'];
    }

    my $nl_lead = 0;
    for my $c (@cand) {
        my ($s, $r, $eof) = @$c;
        next unless length $s;
        my @all;
        my $from = 0;
        while ((my $i = index($text, $s, $from)) >= 0) { push @all, $i; $from = $i + 1 }
        my @ok;
        for my $i (@all) {
            my $e = $i + length($s);
            next unless $i == 0 || substr($text, $i - 1, 1) eq "\n";
            next unless $e == length($text) || substr($s, -1) eq "\n" || substr($text, $e, 1) eq "\n" || substr($text, $e, 1) eq "\r";
            next if $eof && $e != length($text);
            push @ok, $i;
        }
        if (@ok == 1) {
            return { start => $ok[0], end => $ok[0] + length($s), replace => $r, line => _line_no($text, $ok[0]) };
        }
        if (@ok > 1) {
            my @lines = map { _line_no($text, $_) } @ok[0 .. ($#ok > 4 ? 4 : $#ok)];
            return { error => 'SEARCH matches ' . scalar(@ok) . ' places (lines ' . join(', ', @lines) . (@ok > 5 ? ', ...' : '')
                            . '); add more surrounding lines so it matches exactly once', code => 'ambiguous', line => $lines[0] };
        }
        $nl_lead = 1 if @all;    # present, but only inside lines
    }

    return { error => 'SEARCH matches only part of a line; a hunk must be whole lines', code => 'partial_line' } if $nl_lead;

    # Not found: explain the near miss without echoing file content.
    my $loose = sub { my $t = shift; $t =~ s/[ \t]+(?=\r?\n|\z)//g; $t =~ s/\r\n/\n/g; $t };
    my $lt = $loose->($text);
    my $ls = $loose->($search);
    if (length $ls && index($lt, $ls) >= 0) {
        return { error => 'SEARCH not found, but it matches when trailing spaces/tabs are ignored; copy the lines exactly as they are in the file', code => 'whitespace' };
    }
    my $norm = sub { my $t = shift; $t =~ s/[ \t]+/ /g; $t =~ s/^ //mg; $t =~ s/ $//mg; $t =~ s/\r\n/\n/g; $t };
    if (index($norm->($text), $norm->($search)) >= 0) {
        return { error => 'SEARCH not found, but it matches when indentation/spacing is ignored; copy the lines exactly as they are in the file', code => 'whitespace' };
    }
    my ($first) = grep { /\S/ } split /\r?\n/, $search;
    if (defined $first && length $first) {
        $first =~ s/^\s+|\s+$//g;
        my $i = index($text, $first);
        if ($i >= 0) {
            return { error => 'SEARCH not found: its first line exists at line ' . _line_no($text, $i)
                            . ' but the following lines differ; re-read the file and copy the lines exactly', code => 'no_match', line => _line_no($text, $i) };
        }
    }
    return { error => 'SEARCH not found in the file; re-read the file and copy the lines exactly', code => 'no_match' };
}

# perl -c on a temp copy; returns undef when OK, else the (trimmed) message.
sub _perl_syntax {
    my ($root, $content) = @_;
    my ($fh, $tmp) = tempfile(SUFFIX => '.pl', UNLINK => 1);
    binmode $fh, ':utf8';
    print $fh $content;
    close $fh;
    my $out = `perl -c -I "$root/lib" "$tmp" 2>&1`;
    return undef if $? == 0;
    $out = substr($out, 0, 1500) if length $out > 1500;
    $out =~ s/\Q$tmp\E/(new text)/g;
    return $out;
}

# Write bytes to a temp file next to the target, then rename over it.
# Returns undef on success, else an error string.
sub _atomic_write {
    my ($full, $bytes, $mode) = @_;
    my ($vol, $dir) = File::Spec->splitpath($full);
    my $d = File::Spec->catpath($vol, $dir, '');
    my ($fh, $tmp) = eval { tempfile('.ai2edit-XXXXXXXX', DIR => $d, UNLINK => 0) };
    return "cannot create temp file: " . ($@ || $!) unless $fh;
    binmode $fh, ':raw';
    my $ok = print {$fh} $bytes;
    $ok = close($fh) && $ok;
    unless ($ok) { unlink $tmp; return "write failed: $!" }
    chmod($mode, $tmp) if defined $mode;
    if (-l $full) { unlink $tmp; return 'target became a symlink' }
    unless (rename $tmp, $full) { my $e = $!; unlink $tmp; return "rename failed: $e" }
    return undef;
}

sub _rollback {
    my ($done) = @_;
    for my $f (reverse @$done) {
        _atomic_write($f->{full}, $f->{raw}, $f->{mode});
    }
    return;
}

1;
