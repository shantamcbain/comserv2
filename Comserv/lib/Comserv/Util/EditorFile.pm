package Comserv::Util::EditorFile;

use strict;
use warnings;
use namespace::autoclean;
use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Spec;
use File::Temp qw(tempfile);
use Encode qw(decode encode FB_CROAK);
use Fcntl qw(O_WRONLY O_CREAT O_EXCL);
use Comserv::Util::Handoffs ();

=head1 NAME

Comserv::Util::EditorFile - Shared file read/write with backup and validation

=head1 SYNOPSIS

    use Comserv::Util::EditorFile;

    my $ef = Comserv::Util::EditorFile->new($c);

    # Read a file
    my $result = $ef->read_file($c, 'lib/Comserv/Controller/AI2.pm');
    if ($result->{content}) {
        print $result->{content};
        print "mtime: $result->{mtime}";
    } else {
        print "Error: $result->{error}";
    }

    # Write a file (with backup + perl -c validation)
    my $result = $ef->write_file($c, 'lib/Comserv/Controller/AI2.pm', $new_content);
    if ($result->{success}) {
        print "Written to $result->{path}";
    } else {
        print "Error: $result->{error}";
    }

=head1 METHODS

=head2 new

    my $ef = Comserv::Util::EditorFile->new($c);

Constructor.  Accepts a Catalyst context object and resolves the project root
via C<< $c->path_to('') >>.

=cut

sub new {
    my ($class, $c) = @_;
    my $root = $c->path_to('');
    $root = defined $root ? "$root" : '';
    $root =~ s{/+$}{};
    my $canon = $root ? abs_path($root) : undef;
    $root = $canon if $canon;
    bless {
        root => $root,
        c    => $c,
    }, $class;
}

=head2 root

Returns the project root path as a string.

=cut

sub root {
    my $self = shift;
    return $self->{root};
}

# ---------------------------------------------------------------------------
# Internal: turn an editor path into an app-relative path under the project
# root. The frontend may send a normal app-relative path, a leading
# "Comserv/" repo-subdir prefix, or an absolute path (app dir or repo root).
# Blindly joining those onto the root produced the doubled path
# ".../Comserv/../home/.../Comserv/Comserv/..." and leftover nested writes.
# ---------------------------------------------------------------------------
sub _normalize_rel {
    my ($self, $rel_path) = @_;
    return unless defined $rel_path && !ref $rel_path;
    my $p = "$rel_path";
    $p =~ s/^\s+|\s+$//g;
    $p =~ s#\\#/#g;
    return if $p eq '' || $p =~ /\0/;

    my $root = $self->{root} // '';
    $root =~ s{/+$}{};
    return unless length $root;

    if ($p =~ m{^/}) {
        $p =~ s{/+$}{} unless $p eq '/';
        if ($p eq $root) {
            return;
        }
        elsif ($p =~ m{^\Q$root\E/}) {
            $p = substr($p, length($root));
        }
        else {
            my $repo = $root;
            $repo =~ s{/[^/]+$}{};
            if (length $repo && $p =~ m{^\Q$repo\E/}) {
                $p = substr($p, length($repo));
            }
            else {
                return;
            }
        }
    }

    $p =~ s{^/+}{};
    $p =~ s{^\./+}{};
    # Same leading repo-subdir strip used by AI2::_ai2_repo_rel_path.
    $p =~ s{^Comserv/}{};
    $p =~ s{//+}{/}g;
    $p =~ s{^/+}{};
    $p =~ s{/$}{};
    return if $p eq '' || $p eq '.';
    return if $p =~ m{(^|/)\.\.(?:/|$)};
    return $p;
}

# ---------------------------------------------------------------------------
# Internal: resolve a relative (or editor-supplied) path to an absolute path
# under the project root. Returns undef when the path cannot be normalized.
# ---------------------------------------------------------------------------
sub _resolve_path {
    my ($self, $rel_path) = @_;
    my $rel = $self->_normalize_rel($rel_path);
    return unless defined $rel && length $rel;
    return "$self->{root}/$rel";
}

# ---------------------------------------------------------------------------
# Internal: check that the resolved path is under the project root after
# canonicalization (so "../" and prefix-sibling names cannot sneak through).
# ---------------------------------------------------------------------------
sub _path_allowed {
    my ($self, $full) = @_;
    return 0 unless defined $full && length $full;
    my $root = $self->{root} // '';
    return 0 unless length $root;

    # Dangling leaf symlink: -e is false, so only the parent would be checked,
    # and a later write would create through the link outside the root.
    return 0 if -l $full && !-e $full;

    my $canon;
    if (-e $full) {
        $canon = abs_path($full);
    }
    else {
        # Parent must already exist. write_file does not mkdir; refusing a
        # missing parent is intentional (see t/util_editorfile.t).
        my ($vol, $dir, $file) = File::Spec->splitpath($full);
        my $parent = File::Spec->catpath($vol, $dir, '');
        my $parent_abs = (-d $parent) ? abs_path($parent) : undef;
        return 0 unless $parent_abs;
        $canon = File::Spec->canonpath(File::Spec->catfile($parent_abs, $file));
    }
    return 0 unless defined $canon && length $canon;
    $canon =~ s{/+$}{};
    return 1 if $canon eq $root;
    return 1 if $canon =~ m{^\Q$root\E/};
    return 0;
}

# ---------------------------------------------------------------------------
# Content guards shared by write_file and create_file (todo #2924: E4, E7).
#
#   elision   - the text contains "... rest of file unchanged" style markers
#               (a model left part of the file out). Always refused, unless the
#               very same marker line is already in the file on disk.
#   shrink    - an existing file would lose >30% of its lines (file of 10+
#               lines) or its first lines (header). Needs confirm_shrink => 1.
#   insecure  - new text turns TLS verification off. Needs ack_insecure_tls => 1.
#               Only occurrences ADDED by this save count.
# ---------------------------------------------------------------------------
my $SHRINK_MIN_LINES = 10;      # smaller files may be rewritten freely
my $SHRINK_MAX_LOSS  = 0.30;    # more than 30% fewer lines needs confirmation

my @ELISION_RE = (
    # a line that is only an ellipsis, bare or inside a comment
    qr{^\s*(?:(?:\#|//|/\*+|<!--|--|;|%)\s*)?(?:\.{3}|\x{2026}|\[\.{3}\]|\(\.{3}\))\s*(?:\*/|-->)?\s*$},
    # a comment that has an ellipsis and says something was left out
    qr{^\s*(?:\#|//|/\*+|<!--|--|\*)\s*.*(?:\.{3}|\x{2026}).*\b(?:rest|remaining|existing|unchanged|same|omitted|truncated|previous|snip|elided|other)\b}i,
    # "# rest of the file unchanged", "// existing code here"
    qr{^\s*(?:\#|//|/\*+|<!--|--)\s*(?:\.{3}\s*)?(?:rest\s+of|remaining|existing|previous|unchanged|other|same\s+as)\b[^\n]{0,60}\b(?:code|file|content|methods?|subs?|functions?|lines?|template|section|page|unchanged|here|before|above|below)\b}i,
);

my @INSECURE_TLS = (
    [ qr/verify_hostname\s*(?:=>|=)\s*(?:0\b|'0'|"0"|undef\b|false\b)/i,                    'verify_hostname is turned off' ],
    [ qr/SSL_verify_mode\s*(?:=>|=)\s*(?:0x0+\b|0\b|\S*SSL_VERIFY_NONE\b)/i,                'SSL_verify_mode is turned off' ],
    [ qr/\bSSL_VERIFY_NONE\b/,                                                              'SSL_VERIFY_NONE is used' ],
    [ qr/PERL_LWP_SSL_VERIFY_HOSTNAME\W{0,4}(?:=>|=)\s*(?:0\b|'0'|"0")/,                    'PERL_LWP_SSL_VERIFY_HOSTNAME=0' ],
    [ qr/rejectUnauthorized\s*:\s*false/,                                                   'rejectUnauthorized: false' ],
    [ qr/NODE_TLS_REJECT_UNAUTHORIZED\W{0,4}(?:=|:)\s*['"]?0/,                              'NODE_TLS_REJECT_UNAUTHORIZED=0' ],
    [ qr/(?:^|[\s;&|`(])curl\b[^\n]*?\s(?:-[A-Za-z]*k[A-Za-z]*(?=\s|$)|--insecure\b)/m,    'curl -k / --insecure' ],
    [ qr/--no-check-certificate\b/,                                                         '--no-check-certificate' ],
    [ qr/\bverify\s*=\s*False\b/,                                                           'verify=False' ],
    [ qr/InsecureSkipVerify\s*:\s*true/i,                                                   'InsecureSkipVerify: true' ],
    [ qr/CURLOPT_SSL_VERIFY(?:PEER|HOST)\b[^\n]{0,20}?(?:=>|,|=)\s*(?:0\b|false\b)/i,       'CURLOPT_SSL_VERIFY* disabled' ],
    [ qr/\bssl_verify(?:_server|_peer)?\s*(?:=>|=)\s*0\b/i,                                 'ssl_verify disabled' ],
);

# Names of the insecure-TLS patterns that appear MORE often in $new than in $old.
sub insecure_tls_findings {
    my ($class, $old, $new) = @_;
    $old = '' unless defined $old;
    $new = '' unless defined $new;
    my @hits;
    for my $p (@INSECURE_TLS) {
        my ($re, $label) = @$p;
        my $n = () = $new =~ /$re/g;
        next unless $n;
        my $o = () = $old =~ /$re/g;
        push @hits, $label if $n > $o;
    }
    return @hits;
}

# Elision-marker lines in $new that are not already lines of $old.
sub elision_findings {
    my ($class, $old, $new) = @_;
    my %had = map { $_ => 1 } split /\n/, (defined $old ? $old : '');
    my @hits;
    for my $line (split /\n/, (defined $new ? $new : '')) {
        next if $had{$line};
        for my $re (@ELISION_RE) {
            if ($line =~ $re) { (my $t = $line) =~ s/^\s+|\s+$//g; push @hits, substr($t, 0, 80); last }
        }
    }
    return @hits;
}

# Why would replacing $old with $new lose too much? Returns a list of reasons.
sub shrink_findings {
    my ($class, $old, $new) = @_;
    return unless defined $old && length $old;
    my @o = split /\n/, $old, -1; pop @o if @o && $o[-1] eq '';
    my @n = split /\n/, (defined $new ? $new : ''), -1; pop @n if @n && $n[-1] eq '';
    my $oc = scalar @o; my $nc = scalar @n;
    return if $oc < $SHRINK_MIN_LINES;
    my @why;
    if ($nc < $oc * (1 - $SHRINK_MAX_LOSS)) {
        push @why, sprintf('the file would shrink from %d to %d lines (%d%% fewer)', $oc, $nc, int(100 * ($oc - $nc) / $oc + 0.5));
    }
    my @head = grep { /\S/ } @o[0 .. ($oc > 8 ? 7 : $oc - 1)];
    @head = @head[0 .. ($#head > 2 ? 2 : $#head)];
    my %top = map { $_ => 1 } @n[0 .. ($nc > 10 ? 9 : $nc - 1)];
    if (@head && !grep { $top{$_} } @head) {
        push @why, 'the first lines of the file (its header) would be removed';
    }
    return @why;
}

=head2 check_content

    my $refusal = $ef->check_content($old_text_or_undef, $new_text, %opts);

Returns undef when the text may be written, else a failure hashref
C<< { success => 0, error, code, detail, problems => [...], status } >>.
C<%opts>: C<confirm_shrink>, C<ack_insecure_tls>.

=cut

sub check_content {
    my ($self, $old, $new, %o) = @_;

    my @el = $self->elision_findings($old, $new);
    if (@el) {
        return { success => 0, error => 'Elision markers found', code => 'elision', status => 422,
                 problems => \@el,
                 detail => 'The text leaves part of the file out (' . join('; ', map { qq{"$_"} } @el[0 .. ($#el > 2 ? 2 : $#el)])
                         . '). Send the complete file, or edit only the lines that change.' };
    }
    my @tls = $self->insecure_tls_findings($old, $new);
    if (@tls && !$o{ack_insecure_tls}) {
        return { success => 0, error => 'Confirmation required', code => 'insecure_tls', status => 409,
                 problems => \@tls,
                 detail => 'This change turns TLS verification off: ' . join(', ', @tls)
                         . '. Fix it, or approve again to confirm you really want that.' };
    }
    my @sh = $self->shrink_findings($old, $new);
    if (@sh && !$o{confirm_shrink}) {
        return { success => 0, error => 'Confirmation required', code => 'shrink', status => 409,
                 problems => \@sh,
                 detail => ucfirst(join('; and ', @sh)) . '. Approve again to confirm.' };
    }
    return undef;
}

# Read a text file for the guards; undef when it is not readable UTF-8 text.
sub _slurp_text {
    my ($full) = @_;
    return unless defined $full && -f $full;
    my $raw = eval { open my $fh, '<:raw', $full or die; local $/; my $c = <$fh>; close $fh; $c };
    return unless defined $raw;
    my $t = eval { decode('UTF-8', $raw, FB_CROAK) };
    return defined $t ? $t : undef;
}

=head2 read_file

    my $result = $ef->read_file($c, $rel_path);

Reads a file relative to the project root.  Returns a hashref:

On success: C<< { path => $full_path, content => $content, mtime => $epoch } >>
On failure: C<< { error => 'reason' } >>

Security: rejects paths that resolve outside the project root.
B<Note:> The C<$c> parameter is passed for consistency with C<write_file>
and to allow future logging hooks; it is not currently used for reading.

=cut

sub read_file {
    my ($self, $c, $rel_path) = @_;

    my $full = $self->_resolve_path($rel_path);

    # Security: must be inside project root
    unless ($full && $self->_path_allowed($full)) {
        return { error => 'Forbidden' };
    }

    unless (-e $full) {
        return { error => 'Not found' };
    }

    # Read raw bytes, then explicitly decode as UTF-8.
    # Binary files (e.g. .db-shm, .db-wal) fail here with a clear message
    # instead of later crashing encode_json with "malformed unicode character".
    my $content;
    eval {
        open my $fh, '<:raw', $full or die "open: $!";
        local $/;
        $content = <$fh>;
        close $fh;
        1;
    } or do {
        my $err = $@ || 'Unknown error';
        return { error => "Read failed: $err" };
    };

    # Validate that the file is valid UTF-8 text
    eval { $content = decode('UTF-8', $content, FB_CROAK) };
    if (my $err = $@) {
        chomp $err;
        return { error => "Binary file (not editable): $err" };
    };

    my $mtime = (stat($full))[9];

    return {
        path    => $full,
        content => $content,
        mtime   => $mtime,
    };
}

=head2 write_file

    my $result = $ef->write_file($c, $rel_path, $content);

Writes a file relative to the project root.  Performs these steps:

1. Security check — path must be under project root
2. Backup — copies the existing file to C<.bak> (single-rotation: old .bak is
   deleted before creating the new one)
3. Perl syntax validation — for C<.pm> and C<.pl> files, runs C<perl -c>
   against a temp file and rejects on failure
4. Write — writes the file with UTF-8 encoding

Returns a hashref:

On success: C<< { success => 1, path => $full_path, mtime => $epoch } >>
On failure: C<< { success => 0, error => 'reason', detail => $detail, hint => $hint } >>

=cut

sub write_file {
    my ($self, $c, $rel_path, $content, %opts) = @_;

    my $full = $self->_resolve_path($rel_path);

    # Security: must be inside project root
    unless ($full && $self->_path_allowed($full)) {
        return { success => 0, error => 'Forbidden' };
    }
    # Never write through a leaf symlink, including one swapped in after the check.
    if (-l $full) {
        return { success => 0, error => 'Forbidden' };
    }

    unless (defined $content) {
        return { success => 0, error => 'No content provided' };
    }

    # Content guards (todo #2924): elision markers, big shrink, TLS off.
    my $old_text = _slurp_text($full);
    if (my $refusal = $self->check_content($old_text, $content,
            confirm_shrink => $opts{confirm_shrink}, ack_insecure_tls => $opts{ack_insecure_tls})) {
        return $refusal;
    }

    # Backup the existing file before overwriting (single-rotation)
    if (-f $full) {
        my $bak = "$full.bak";
        unlink $bak if -f $bak;
        eval { copy($full, $bak); 1; };
    }

    # Validate Perl syntax before writing .pm / .pl files
    if (($rel_path // '') =~ /\.(pm|pl)$/i || ($full // '') =~ /\.(pm|pl)$/i) {
        my ($tmp_fh, $tmp_path) = tempfile(
            SUFFIX => '.pl',
            UNLINK => 1,
        );
        print $tmp_fh $content;
        close $tmp_fh;

        my $validate = `perl -c -I "$self->{root}/lib" "$tmp_path" 2>&1`;
        if ($? != 0) {
            return {
                success => 0,
                error   => 'Syntax error',
                detail  => $validate,
                hint    => 'Fix the syntax errors and try saving again. Backup saved as .bak',
            };
        }
    }

    # Write the file
    my $ok = eval {
        open my $fh, '>:utf8', $full or die "open: $!";
        print $fh $content;
        close $fh;
        1;
    };
    my $err = $@;

    if ($ok) {
        my $mtime = (stat($full))[9];
        return {
            success => 1,
            path    => $full,
            mtime   => $mtime,
        };
    } else {
        return {
            success => 0,
            error   => "Failed to write file: $err",
        };
    }
}

=head2 create_file

    my $result = $ef->create_file($c, $rel_path, $content);

Creates a NEW file under the project root (todo #2924, E2). Unlike
C<write_file> it never overwrites: an existing path returns
C<< { success => 0, error => 'File already exists', status => 409 } >>.

Refuses (C<error> 'Forbidden', status 403): an absolute path, C<..>, a symlink
anywhere on the path or one that escapes the root, any C<.git> / C<.ssh> /
C<.gnupg> / C<.aws> path segment, and secrets-like names (C<.env*>, C<*.key>,
C<*.pem>, credentials, secrets, passwords, tokens, private keys). Parent
directories are created one level at a time and only inside the root. A
C<.pm>/C<.pl> file must pass C<perl -c>. The file is made with O_EXCL and
O_NOFOLLOW so a racing symlink cannot redirect the write.

=cut

my $MAX_CREATE_BYTES = 2 * 1024 * 1024;

# Name patterns that must never be created through the editor.
sub _create_denied_reason {
    my ($rel) = @_;
    my @seg = split m{/}, $rel;
    for my $s (@seg) {
        return 'a .git, .ssh, .gnupg or .aws path' if $s =~ /^\.(?:git|ssh|gnupg|aws)(?:$|\.)/i;
        return 'a hidden-directory or dot-dot segment' if $s eq '.' || $s eq '..';
        return 'a segment with leading or trailing space' if $s =~ /^\s|\s$/;
    }
    my $base = $seg[-1];
    return 'an environment file'          if $base =~ /^\.env(?:\.|$)/i || $base =~ /\.env$/i;
    return 'a key/certificate file'       if $base =~ /\.(?:key|pem|p12|pfx|jks|keystore|crt|cer|csr|gpg|asc|kdbx)$/i;
    return 'a private-key file'           if $base =~ /^id_(?:rsa|dsa|ecdsa|ed25519)/i;
    return 'a credentials/secrets file'   if $base =~ /(?:credential|secret|api[_-]?key|private[_-]?key|(?:^|[_.-])tokens?\.(?:txt|json|ya?ml|conf|ini|env)$)/i;
    return 'a password file'              if $base =~ /passw(?:or)?d/i && ($base =~ /\.(?:txt|json|ya?ml|conf|ini|cfg|csv|db|sqlite|dat)$/i || $base !~ /\./);
    return 'a credentials file'           if $base =~ /^\.(?:netrc|npmrc|pgpass|htpasswd|pypirc|dockercfg)$/i;
    return 'a secrets directory'          if grep { /^(?:secrets?|credentials?|keys|\.secrets?)$/i } @seg[0 .. $#seg - 1];
    return;
}

sub create_file {
    my ($self, $c, $rel_path, $content, %opts) = @_;

    my $fail = sub { my ($err, $status, $detail) = @_;
        return { success => 0, error => $err, status => $status, (defined $detail ? (detail => $detail) : ()) } };

    return $fail->('No path provided', 400) unless defined $rel_path && !ref $rel_path && length $rel_path;
    my $raw = "$rel_path";
    # Only a plain relative path is accepted for creation (no absolute paths,
    # no backslashes, no control characters).
    return $fail->('Forbidden', 403, 'absolute or malformed path')
        if $raw =~ m{^\s*/} || $raw =~ m{^\s*[A-Za-z]:} || $raw =~ /[\0-\x1f\\]/ || $raw =~ m{(?:^|/)\.\.(?:/|$)};

    my $rel = $self->_normalize_rel($raw);
    return $fail->('Forbidden', 403, 'path is not a plain relative path') unless defined $rel && length $rel;
    return $fail->('Forbidden', 403, 'unsupported characters in path')
        unless $rel =~ m{\A[A-Za-z0-9_.@+ \-/]+\z};

    if (my $why = _create_denied_reason($rel)) {
        return $fail->('Forbidden', 403, "refused: $why");
    }

    return $fail->('No content provided', 400) unless defined $content;
    return $fail->('Content too large', 413) if length($content) > $MAX_CREATE_BYTES;
    if (my $refusal = $self->check_content(undef, $content, ack_insecure_tls => $opts{ack_insecure_tls})) {
        return $refusal;
    }

    my $root = $self->{root};
    return $fail->('Forbidden', 403) unless defined $root && length $root;
    my $full = "$root/$rel";

    # Never create through an existing leaf (file, dir or symlink).
    return $fail->('File already exists', 409) if -e $full || -l $full;

    my @seg = split m{/}, $rel;
    my $leaf = pop @seg;

    # Walk the parent chain: every existing piece must be a real directory
    # (not a symlink) that stays under the root; missing pieces are created
    # one at a time, each re-checked.
    my $cur = $root;
    for my $s (@seg) {
        my $next = "$cur/$s";
        if (-l $next) {
            return $fail->('Forbidden', 403, 'symlink in path');
        }
        if (-e $next) {
            return $fail->('Forbidden', 403, 'a path segment is a file, not a directory') unless -d $next;
        }
        else {
            mkdir $next, 0755 or return $fail->('Failed to create directory', 500, "$!");
        }
        my $real = Comserv::Util::Handoffs::stays_under($next, $root);
        return $fail->('Forbidden', 403, 'path leaves the project root') unless defined $real;
        $cur = $real;
    }
    my $target = "$cur/$leaf";
    return $fail->('Forbidden', 403) unless $self->_path_allowed($target);

    if ($rel =~ /\.(?:pm|pl)$/i) {
        my ($tmp_fh, $tmp_path) = tempfile(SUFFIX => '.pl', UNLINK => 1);
        binmode $tmp_fh, ':utf8';
        print $tmp_fh $content;
        close $tmp_fh;
        my $validate = `perl -c -I "$self->{root}/lib" "$tmp_path" 2>&1`;
        if ($? != 0) {
            return $fail->('Syntax error', 422, $validate);
        }
    }

    my $bytes = encode('UTF-8', $content);
    my $O_NOFOLLOW = eval { require Fcntl; Fcntl::O_NOFOLLOW() } || 0;
    my $ok = eval {
        sysopen(my $fh, $target, O_WRONLY | O_CREAT | O_EXCL | $O_NOFOLLOW, 0644)
            or die "open: $!";
        binmode $fh;
        print {$fh} $bytes or die "write: $!";
        close $fh or die "close: $!";
        1;
    };
    unless ($ok) {
        my $err = "$@";
        return $fail->('File already exists', 409) if $err =~ /File exists/i;
        return $fail->("Failed to create file: $err", 500);
    }

    return { success => 1, created => 1, path => $target, rel_path => $rel,
             bytes => length($bytes), mtime => (stat($target))[9] };
}

1;

__END__

=head1 COMPATIBILITY

This module is designed to be a drop-in replacement for the inline file I/O in:

=over

=item * Comserv::Controller::AI2 (load_file, save_file)

=item * Comserv::Controller::AI (apply_fix, read_file)

=back

To roll back: delete C<lib/Comserv/Util/EditorFile.pm> and revert the
controller changes.  All three controllers will still work — they simply
revert to their own inline file I/O.

=cut
