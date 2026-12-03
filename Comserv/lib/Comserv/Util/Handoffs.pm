package Comserv::Util::Handoffs;
use strict;
use warnings;
use File::Spec;
use Cwd qw(abs_path);

# Read-only access to ~/.comserv/handoffs/*.md (todo #2840).
# Path safety: filename pattern only, no '..', no slashes, realpath must
# stay under the handoffs folder (symlinks that escape are refused),
# .md files only, size cap.

use constant MAX_BYTES => 65536;
use constant NAME_RE => qr/\A\d{4}-\d{2}-\d{2}-todo-\d+-[A-Za-z0-9][A-Za-z0-9_-]*\.md\z/;

sub default_dir {
    my $from_env = $ENV{COMSERV_HANDOFFS_DIR};
    return $from_env if defined $from_env && length $from_env;
    my $home = $ENV{HOME} || (getpwuid($<))[7] || '/home/shanta';
    return File::Spec->catdir($home, '.comserv', 'handoffs');
}

sub new {
    my ($class, %args) = @_;
    return bless { dir => ($args{dir} || default_dir()) }, $class;
}

sub dir { $_[0]->{dir} }

sub roles_allowed {
    my ($roles) = @_;
    $roles = [] unless defined $roles;
    $roles = [ split(/\s*,\s*/, $roles) ] unless ref $roles eq 'ARRAY';
    return scalar grep { $_ =~ /^(admin|developer|editor)$/i } @$roles;
}

sub name_ok {
    my ($name) = @_;
    return 0 unless defined $name && !ref $name && $name =~ NAME_RE;
    return 0 if $name =~ /\.\./ || $name =~ m{[\\/]};
    return 1;
}

sub canonical_base {
    my ($self) = @_;
    my $d = $self->{dir};
    return unless defined $d && length $d && -d $d;
    my $real = abs_path($d);
    return unless $real && -d $real;
    $real =~ s{/+$}{};
    return $real;
}

# Returns ($realpath, undef) or (undef, $error_code)
# error_code: invalid | not_found | forbidden | too_large | unavailable
sub resolve {
    my ($self, $name) = @_;
    return (undef, 'invalid') unless name_ok($name);
    my $base = $self->canonical_base;
    return (undef, 'unavailable') unless $base;
    my $joined = File::Spec->catfile($self->{dir}, $name);
    return (undef, 'not_found') unless -e $joined;
    my $real = abs_path($joined);
    return (undef, 'forbidden') unless $real;
    $real =~ s{/+$}{};
    return (undef, 'forbidden') unless $real eq $base || $real =~ m{^\Q$base\E/};
    return (undef, 'forbidden') unless $real =~ /\.md\z/i && -f $real && !-d $real;
    my $size = -s $real;
    return (undef, 'too_large') if defined $size && $size > MAX_BYTES;
    return ($real, undef);
}

sub title_of {
    my ($text, $name) = @_;
    if (defined $text && $text =~ /^\s*#{1,3}\s+(.+?)\s*$/m) {
        my $t = $1;
        $t =~ s/\s+\z//;
        return $t if length $t;
    }
    $name //= '';
    $name =~ s/\.md\z//i;
    return $name;
}

sub list {
    my ($self) = @_;
    my $base = $self->canonical_base;
    return [] unless $base;
    my $dh;
    return [] unless opendir $dh, $base;
    my @names = grep { name_ok($_) } readdir($dh);
    closedir $dh;

    my @items;
    for my $name (@names) {
        my ($real, $err) = $self->resolve($name);
        next unless $real;
        my $size = -s $real;
        my $mtime = (stat($real))[9] || 0;
        my $title = $name;
        if (open my $fh, '<', $real) {
            local $/;
            my $buf = <$fh>;
            close $fh;
            $title = title_of($buf, $name);
        }
        my ($date, $todo) = _parse_name($name);
        push @items, {
            name  => $name,
            path  => $real,
            size  => $size,
            mtime => $mtime,
            title => $title,
            date  => $date,
            todo  => $todo,
        };
    }
    @items = sort { _cmp_items($b, $a) } @items;  # latest first
    return \@items;
}

sub read_file {
    my ($self, $name) = @_;
    my ($real, $err) = $self->resolve($name);
    return (undef, $err || 'forbidden') unless $real;
    open my $fh, '<', $real or return (undef, 'not_found');
    local $/;
    my $content = <$fh>;
    close $fh;
    $content = '' unless defined $content;
    return ({
        name    => $name,
        path    => $real,
        content => $content,
        title   => title_of($content, $name),
        size    => length($content),
    }, undef);
}

sub heading_block {
    my ($text) = @_;
    return unless defined $text && length $text;
    if ($text =~ /^\#{1,3}\s*Worktree and branch\s*$/im) {
        my $rest = $';
        $rest =~ s/\n\#{1,3}\s.*//s;
        return $rest;
    }
    return;
}

# Match a handoff to the current worktree/branch from the "Worktree and branch"
# heading, or from an explicit Branch/Worktree line in that block.
sub matches_worktree {
    my ($text, $worktree, $branch) = @_;
    $worktree = '' unless defined $worktree;
    $branch   = '' unless defined $branch;
    return 0 unless length $worktree || length $branch;
    my $block = heading_block($text);
    return 0 unless defined $block && $block =~ /\S/;
    my $norm = sub {
        my $s = shift;
        $s = lc($s // '');
        $s =~ s{/+$}{};
        return $s;
    };
    my $wt = $norm->($worktree);
    my $br = $norm->($branch);
    if ($wt && $block =~ m{/worktrees/\Q$worktree\E(?:/|\b)}i) {
        return 1;
    }
    if ($wt && $block =~ /(?:worktree|branch)\s*[:\-]\s*\Q$worktree\E\b/i) {
        return 1;
    }
    if ($br && $block =~ /(?:worktree|branch)\s*[:\-]\s*\Q$branch\E\b/i) {
        return 1;
    }
    # A backtick or bare token equal to the worktree or branch name.
    for my $tok (grep { length } ($worktree, $branch)) {
        return 1 if $block =~ /(?:^|[\s`"'\/])\Q$tok\E(?:[\s`"'\/]|$)/m;
    }
    return 0;
}

sub worktree_from_cwd {
    my ($cwd) = @_;
    return unless defined $cwd && length $cwd;
    $cwd =~ s{\\}{/}g;
    return $1 if $cwd =~ m{/worktrees/([^/]+)/};
    return $1 if $cwd =~ m{/worktrees/([^/]+)\z};
    return;
}

sub latest_for_worktree {
    my ($self, $worktree, $branch) = @_;
    my $items = $self->list;
    for my $it (@$items) {
        my ($data, $err) = $self->read_file($it->{name});
        next unless $data;
        return $data if matches_worktree($data->{content}, $worktree, $branch);
    }
    return;
}

sub _parse_name {
    my ($name) = @_;
    if ($name && $name =~ /\A(\d{4}-\d{2}-\d{2})-todo-(\d+)-/) {
        return ($1, 0 + $2);
    }
    return ('', 0);
}

sub _cmp_items {
    my ($a, $b) = @_;
    my $cd = ($a->{date} || '') cmp ($b->{date} || '');
    return $cd if $cd;
    my $ct = ($a->{todo} || 0) <=> ($b->{todo} || 0);
    return $ct if $ct;
    my $cm = ($a->{mtime} || 0) <=> ($b->{mtime} || 0);
    return $cm if $cm;
    return ($a->{name} || '') cmp ($b->{name} || '');
}


# Returns the canonical real path if $path resolves inside one of @bases
# after abs_path (symlink escapes are refused). Otherwise undef.
# Used by AI::get_page_doc (todo #2896) and available to other callers
# that need the same confinement resolve() already applies to handoffs.
sub stays_under {
    my ($path, @bases) = @_;
    return unless defined $path && length $path && @bases;
    my $real = eval { abs_path($path) };
    return unless $real;
    $real =~ s{/+$}{};
    for my $base (@bases) {
        next unless defined $base && length $base;
        my $root = eval { abs_path($base) };
        next unless $root;
        $root =~ s{/+$}{};
        return $real if $real eq $root || $real =~ m{^\Q$root\E/};
    }
    return;
}

1;
