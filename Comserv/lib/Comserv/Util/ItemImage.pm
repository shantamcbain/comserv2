package Comserv::Util::ItemImage;
use strict;
use warnings;

# Save a phone photo onto an inventory item.
# Filename is always server-made. Client names are never stored.
# Shop.pm's shop_images path is a different store and is not used here.

use File::Path qw(make_path);
use File::Copy qw(copy);
use Comserv::Util::Logging;
use Comserv::Util::NfsPath;

my $MAX_BYTES = 8 * 1024 * 1024;
my $NFS_SUBDIR = 'inventory-images';

sub logging { Comserv::Util::Logging->instance }

# $level: expected user mistakes are 'warn'; unexpected failures stay 'error'.
sub _reject {
    my ($class, $c, $status, $code, $error, $detail, $level) = @_;
    $level = 'error' unless defined $level && $level ne '';
    my $msg = "photo upload rejected code=$code: $error";
    $msg .= " ($detail)" if defined $detail && $detail ne '';
    $class->logging->log_with_details($c, $level, __FILE__, __LINE__, 'save', $msg);
    return { ok => 0, status => $status, code => $code, error => $error };
}

sub save {
    my ($class, $c, $upload, $sitename, $item_id) = @_;
    unless ($upload) {
        return $class->_reject($c, 400, 'no_file', 'No photo uploaded.');
    }
    my $size = eval { $upload->size };
    $size = 0 unless defined $size && $size =~ /^\d+$/;
    if ($size > $MAX_BYTES) {
        return $class->_reject($c, 400, 'too_large', 'Photo is larger than 8 MB.', "size=$size", 'warn');
    }
    my $client = eval { $upload->filename } // '';
    my ($ext) = $client =~ /\.([A-Za-z0-9]+)\z/;
    $ext = lc($ext // '');
    $ext = 'jpg' if $ext eq 'jpeg';
    unless ($ext eq 'jpg' || $ext eq 'png' || $ext eq 'webp') {
        return $class->_reject($c, 400, 'bad_type', 'Photo must be jpg, png, or webp.', "filename=$client", 'warn');
    }

    my $src = eval { $upload->tempname } // '';
    my $magic = _sniff($src);
    unless ($magic && $magic eq $ext) {
        return $class->_reject($c, 400, 'bad_type', 'Photo contents do not match the file type.',
            "filename=$client ext=$ext sniffed=" . ($magic // 'none'), 'warn');
    }

    my $site = _safe_site($sitename);
    unless ($site) {
        return $class->_reject($c, 400, 'bad_site', 'Site name cannot be used in a file path.',
            'sitename=' . ($sitename // ''));
    }
    unless (defined $item_id && $item_id =~ /^\d+$/ && $item_id > 0) {
        return $class->_reject($c, 400, 'item_id_required',
            'Item id is required. Open the item, then send the photo with that id.',
            'item_id=' . ($item_id // ''));
    }

    my $schema = eval { $c->model('DBEncy') };
    my $item = $schema
        ? eval { $schema->resultset('Accounting::InventoryItem')->find($item_id) }
        : undef;
    if ($@) {
        $class->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'save',
            "Item lookup failed for photo upload id=$item_id: $@");
        return { ok => 0, status => 500, code => 'item_not_found', error => 'Item lookup failed.' };
    }
    unless ($item && ($item->sitename // '') eq $sitename) {
        return $class->_reject($c, 404, 'item_not_found', 'Item not found.',
            "id=$item_id site=$sitename item_site=" . (eval { $item ? $item->sitename : 'none' } // 'none'));
    }

    my $root = _static_root($c);
    unless ($root) {
        $class->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'save',
            'inventory image root is not available');
        return { ok => 0, status => 500, code => 'bad_type', error => 'Image directory is not available.' };
    }
    my $dir = "$root/$site";
    my $made = eval { make_path($dir); 1 };
    unless ($made) {
        $class->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'save',
            "Could not create $dir: $@");
        return { ok => 0, status => 500, code => 'bad_type', error => 'Could not create the image directory.' };
    }

    my $shrunk = $class->shrink_to_jpeg($src);
    unless ($shrunk && -s $shrunk) {
        $class->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'save',
            "Could not shrink photo for item $item_id");
        return { ok => 0, status => 500, code => 'shrink_failed', error => 'Could not shrink the photo.' };
    }
    my $file = $class->_versioned_name($item, $dir);
    my $dest = "$dir/$file";
    my $copied = eval { copy($shrunk, $dest) };
    unlink $shrunk;
    unless ($copied && -f $dest) {
        $class->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'save',
            "Photo copy failed for item $item_id: " . ($@ || $!));
        return { ok => 0, status => 500, code => 'bad_type', error => 'Could not store the photo.' };
    }
    my $bytes = -s $dest;
    if ($bytes > $MAX_BYTES) {
        unlink $dest;
        return $class->_reject($c, 400, 'too_large', 'Photo is larger than 8 MB.', "stored=$bytes");
    }

    my $image_path = "/static/inventory_images/$site/$file";
    my $ctype = 'image/jpeg';
    my $updated = eval {
        $item->update({ image_path => $image_path });
        1;
    };
    unless ($updated) {
        $class->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'save',
            "image_path update failed for item $item_id: $@");
        return { ok => 0, status => 500, code => 'item_not_found', error => 'Could not save the image path.' };
    }
    # NFS mirror of the same jpg. Resolve the root through NfsPath instead of
    # assuming /data/nfs; the copy is best-effort, so its real errno is captured
    # at the failing call (make_path/copy/-f each clobber $!).
    my $nfs_root = eval { Comserv::Util::NfsPath->new->get_nfs_root } // '';
    my $nfs_err = '';
    my $nfs = '';
    if ($nfs_root eq '') {
        $nfs_err = 'nfs root unavailable: ' . ($@ || 'NfsPath returned no root');
    } elsif ($nfs_root eq $root) {
        $nfs_err = "nfs root equals local static root ($root); mirror skipped";
    } else {
        my $nfs_dir = "$nfs_root/$NFS_SUBDIR/$site";
        $nfs = "$nfs_dir/$file";
        if (-d $nfs_dir) {
            # nothing to create
        } else {
            eval { make_path($nfs_dir) };
            $nfs_err = "make_path $nfs_dir: " . ($@ || $! || 'unknown error') unless -d $nfs_dir;
        }
        if ($nfs_err eq '') {
            copy($dest, $nfs) or $nfs_err = "copy $dest -> $nfs: $!";
        }
        if ($nfs_err eq '' && !-f $nfs) {
            $nfs_err = "copy $dest -> $nfs: destination missing after copy";
        }
    }
    my $nfs_ok = $nfs_err eq '';
    $class->logging->log_with_details($c, $nfs_ok ? 'info' : 'warn', __FILE__, __LINE__, 'save',
        "photo stored item=$item_id path=$image_path file=$dest bytes=$bytes"
        . ($nfs_ok ? " nfs=$nfs" : " nfs_copy_failed: $nfs_err"));
    return {
        ok           => 1,
        item_id      => 0 + $item->id,
        image_path   => $image_path,
        bytes        => 0 + ($bytes // 0),
        file         => $file,
        content_type => $ctype,
    };
}

# Item name, then a version number. Sprouting Lid Mason Small Mesh -> Sprouting-Lid-Mason-Small-Mesh-1.jpg
sub _versioned_name {
    my ($class, $item, $dir) = @_;
    my $raw = $item->name;
    $raw = $item->sku if !defined $raw || $raw !~ /\S/;
    $raw = 'item-' . $item->id if !defined $raw || $raw !~ /\S/;
    $raw =~ s/[^A-Za-z0-9]+/-/g;
    $raw =~ s/^-+|-+$//g;
    $raw = 'item-' . $item->id if $raw eq '';
    $raw = substr($raw, 0, 60);
    my $n = 0;
    if (opendir my $dh, $dir) {
        while (my $ent = readdir $dh) {
            $n = $1 if $ent =~ /^\Q$raw\E-(\d+)\.jpg\z/i && $1 > $n;
        }
        closedir $dh;
    }
    my $file = $raw . '-' . (++$n) . '.jpg';
    $file = $raw . '-' . (++$n) . '.jpg' while -e "$dir/$file";
    return $file;
}

# Long edge at most 1024 px, JPEG. Returns a temp path the caller must unlink.
sub shrink_to_jpeg {
    my ($class, $src) = @_;
    return undef unless $src && -f $src && -s $src;
    my $out = $src . '.1024.jpg';
    unlink $out if -f $out;
    my $rc = system(
        '/usr/bin/ffmpeg', '-y', '-hide_banner', '-loglevel', 'error',
        '-i', $src,
        '-vf', q{scale='min(1024,iw)':-2},
        '-q:v', '5',
        $out,
    );
    if ($rc != 0 || !-s $out) {
        unlink $out if -f $out;
        return undef;
    }
    return $out;
}

sub _safe_site {
    my ($site) = @_;
    return '' unless defined $site;
    $site =~ s/[^A-Za-z0-9_-]//g;
    return $site;
}

sub _static_root {
    my ($c) = @_;
    my $override = eval { $c->stash->{inventory_image_root} };
    return $override if $override;
    return eval { $c->path_to('root', 'static', 'inventory_images') };
}

sub _sniff {
    my ($path) = @_;
    return unless defined $path && length $path && -f $path;
    open my $fh, '<:raw', $path or return;
    my $buf = '';
    read $fh, $buf, 16;
    close $fh;
    return 'jpg'  if $buf =~ /^\xFF\xD8\xFF/;
    return 'png'  if length $buf >= 8 && $buf =~ /^\x89PNG\r\n\x1a\n/;
    return 'webp' if length $buf >= 12 && substr($buf, 0, 4) eq 'RIFF' && substr($buf, 8, 4) eq 'WEBP';
    return;
}

1;
