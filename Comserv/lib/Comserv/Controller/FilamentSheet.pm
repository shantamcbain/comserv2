package Comserv::Controller::FilamentSheet;
use Moose;
use namespace::autoclean;
use Comserv::Util::Logging;
use Comserv::Util::Printing3d;
use Digest::SHA ();

has 'logging' => (
    is      => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

BEGIN { extends 'Catalyst::Controller'; }

sub auto :Private {
    my ($self, $c) = @_;
    unless ($c->session->{username}) {
        $c->response->redirect($c->uri_for('/user/login', { destination => $c->req->uri }));
        return 0;
    }
    return 1;
}

# Mirrors Controller::Inventory::auto: session->{roles} may be an arrayref or a
# plain string, the admin role matches case-insensitively, and username Shanta
# is always allowed. Reading a sheet is open to any logged-in user, but creating
# an inventory row is an admin action, so the write needs this check too.
sub _can_create_inventory {
    my ($self, $c) = @_;
    my $roles    = $c->session->{roles} // [];
    my $is_admin = 0;
    if (ref($roles) eq 'ARRAY') {
        $is_admin = grep { lc($_) eq 'admin' } @$roles;
    } elsif (!ref($roles) && $roles) {
        $is_admin = ($roles =~ /\badmin\b/i) ? 1 : 0;
    }
    $is_admin ||= 1 if ($c->session->{username} // '') eq 'Shanta';
    return $is_admin ? 1 : 0;
}

# Form token for the write. POST-only is not enough: a page on another site can
# still make an admin's browser POST here. The token lives in the session, goes
# out as a hidden field, and is compared in constant time on POST.
sub _csrf_token {
    my ($self, $c) = @_;
    my $t = $c->session->{filament_sheet_csrf};
    unless (defined $t && $t =~ /\A[0-9a-f]{64}\z/) {
        my $bytes = eval { $self->_csprng_bytes(32) };
        if ($@ || !defined $bytes || length($bytes) != 32) {
            $self->logging->log_with_details($c, 'critical', __FILE__, __LINE__, '_csrf_token',
                'filament sheet token failed: ' . ($@ || 'short read'));
            die "The form token could not be created.\n";
        }
        $t = Digest::SHA::sha256_hex($bytes);
        $c->session->{filament_sheet_csrf} = $t;
    }
    return $t;
}

# Kernel CSPRNG, core Perl only. This new controller must still compile if the
# CPAN module is absent from a deploy. Crypt::URandom stays required for the
# rest of the app (cpanfile); on Linux it reads this same device.
sub _csprng_bytes {
    my ($self, $n) = @_;
    open my $fh, '<:raw', '/dev/urandom' or die "urandom open failed: $!\n";
    my $buf = '';
    while (length($buf) < $n) {
        my $got = read $fh, $buf, $n - length($buf), length($buf);
        die "urandom short read\n" unless $got;
    }
    close $fh;
    return $buf;
}

sub _csrf_ok {
    my ($self, $c) = @_;
    my $want = $c->session->{filament_sheet_csrf};
    my $got  = $c->req->params->{csrf_token};
    return 0 unless defined $want && length $want && defined $got && !ref $got;
    return 0 unless length($got) == length($want);
    my $diff = 0;
    $diff |= ord(substr($want, $_, 1)) ^ ord(substr($got, $_, 1)) for 0 .. length($want) - 1;
    return $diff == 0 ? 1 : 0;
}

# A spool QR is a datasheet URL. This page stores that sheet and shows the
# gram estimate each STL would use. It is not the inventory Add Item form.
sub sheet :Path('/3d/filament_sheet') :Args(0) {
    my ($self, $c) = @_;
    my $url = $c->req->param('url') // '';
    $url =~ s/\s+\z//;
    $url =~ s/\A\s+//;
    my $sitename = $c->stash->{SiteName} || $c->session->{SiteName} || '';
    my $sheet = {};
    my $error = '';
    my $saved;
    my $save_blocked = 0;
    my @models;

    # Only a POST may write. A GET (link prefetch, CSRF, a bare typed link) just
    # renders the form, with the query url kept so a hand-typed link is not lost
    # and nothing is created by following a page.
    my $is_post = lc($c->req->method // '') eq 'post';
    my $csrf_token = $self->_csrf_token($c);

    if (!$is_post) {
        # Form only: sheet => {}, stl_models => [], no error_msg.
    } elsif (!$self->_csrf_ok($c)) {
        # A POST without the session's form token reads and writes nothing.
        $error = 'This form has expired. Reload the page and submit it again.';
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'sheet',
            'filament sheet POST refused: form token missing or wrong');
    } elsif ($url =~ m{\Ahttps?://\S+\z}i) {
        require Comserv::Util::ProductLookup;
        # url_is_public is ProductLookup::_guard_url. It refuses a private,
        # loopback, link-local, CGNAT, or metadata address, and any port other
        # than 80 or 443, before a byte is fetched. lookup() then uses a 6s
        # timeout, an 8 MB body cap, and re-checks every redirect hop. PDF text
        # stops at 10s and 4 MB (ProductLookup::_default_fetch and _pdf_text).
        my ($url_ok, $url_why) = Comserv::Util::ProductLookup->url_is_public($url);
        if (!$url_ok) {
            $error = 'That link is not a public web address.';
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'sheet',
                "filament sheet URL refused ($url_why)");
        } else {
            ($sheet, $error, $saved, $save_blocked, @models)
                = $self->_read_and_store_sheet($c, $url, $sitename);
        }
    } elsif (length $url) {
        $error = 'Paste the spool sheet link. It has to be an http or https URL.';
    }

    my $replaced = $sheet->{found}
        && $sheet->{fetched_url}
        && $sheet->{fetched_url} ne ($sheet->{source_url} // '');

    $c->stash(
        template   => '3d/filament_sheet.tt',
        sheet_url  => $url,
        sheet      => $sheet,
        saved_item => $saved,
        stl_models => \@models,
        error_msg  => $error,
        sheet_replaced => $replaced,
        save_blocked   => $save_blocked,
        csrf_token     => $csrf_token,
    );
}

# Reads an already-vetted public URL and saves the spool when allowed.
# Returns ($sheet, $error, $saved, $save_blocked, @models). Kept out of the
# action so the guard branch above stays flat and readable.
sub _read_and_store_sheet {
    my ($self, $c, $url, $sitename) = @_;
    my ($error, $saved, $save_blocked, @models);

    my $sheet = eval {
        Comserv::Util::ProductLookup->lookup($c, barcode => $url, save => 0);
    } || {};
    if ($@) {
        $error = 'The sheet could not be read.';
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'sheet',
            "filament sheet lookup failed: $@");
        return ($sheet, $error, $saved, $save_blocked, @models);
    }
    if (!$sheet->{found}) {
        $error = 'The spool link did not return a filament sheet.';
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'sheet',
            "filament sheet not found for $url");
        return ($sheet, $error, $saved, $save_blocked, @models);
    }

    # Reading the sheet is allowed for any logged-in user; only an admin may
    # turn it into an inventory row. Not being allowed is not an error.
    if ($self->_can_create_inventory($c)) {
        if (!length $sitename) {
            $error = 'No site is selected, so the sheet was not saved.';
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'sheet',
                'filament sheet save refused: empty sitename');
        } else {
            $saved = eval { $self->_store_sheet($c, $url, $sheet, $sitename) };
            if ($@) {
                $error = 'The sheet was read, but it was not saved.';
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'sheet',
                    "filament sheet save failed: $@");
            }
        }
    } else {
        $save_blocked = 1;
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'sheet',
            'filament sheet save blocked: user ' . ($c->session->{username} || 'guest')
            . ' may not create inventory');
    }

    @models = eval { $self->_stl_estimates($c, $sheet) };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'sheet',
            "STL estimate failed: $@");
        @models = ();
    }
    return ($sheet, $error, $saved, $save_blocked, @models);
}

sub _store_sheet {
    my ($self, $c, $url, $sheet, $sitename) = @_;
    my $schema = $c->model('DBEncy');
    my $rs = $schema->resultset('Accounting::InventoryItem');

    # Duplicate search goes through Inventory's own helper: one place that
    # escapes % _ \ in the LIKE and also matches a >100-char URL kept in notes
    # (barcode is varchar(100)). A hand-rolled like => '%'.$url.'%' let % and _
    # act as wildcards and could match the wrong row.
    die "No site is selected, so the sheet was not saved.\n"
        unless defined $sitename && $sitename =~ /\S/;
    my $inv = $c->controller('Inventory');
    my $existing = $inv->find_item_by_barcode($c, $sitename, $url);
    return $existing if $existing;

    my $name = $sheet->{name} || 'Filament sheet';
    my $sku = $name;
    $sku =~ s/[^A-Za-z0-9]+/-/g;
    $sku =~ s/^-+|-+$//g;
    $sku = 'PIS-' . ($sku || 'sheet');
    $sku = substr($sku, 0, 80);
    if ($rs->find({ sitename => $sitename, sku => $sku })) {
        require Digest::SHA;
        $sku = substr($sku, 0, 64) . '-' . substr(Digest::SHA::sha1_hex($url), 0, 12);
    }
    my $note = join "\n", grep { defined && length }
        ($url, $sheet->{fetched_url}, $sheet->{description});
    return $inv->create_inventory_item($c, {
        sitename       => $sitename,
        sku            => $sku,
        name           => $name,
        description    => $sheet->{description},
        category       => '3d_filament',
        item_origin    => 'purchased',
        is_consumable  => 1,
        unit_of_measure => 'g',
        barcode        => $url,
        barcode_type   => 'qr',
        filament_type  => $sheet->{filament_type},
        filament_color => $sheet->{filament_color},
        notes          => $note,
        # This page already parsed the PDF, so tell Inventory not to fetch it
        # again (a truthy filament_pdf_checked makes _apply_filament_pdf return).
        filament_pdf_checked => 1,
    });
}

sub _stl_estimates {
    my ($self, $c, $sheet) = @_;
    my $type = $sheet->{filament_type} || '';
    my $density = $sheet->{density_g_cm3};
    $density = undef unless defined $density && $density =~ /\A\d+(?:\.\d+)?\z/ && $density > 0;
    my $rs = $c->model('DBEncy')->resultset('Printing3dModel')->search(
        {},
        { order_by => { -asc => 'name' }, rows => 40 }
    );
    my $printer = Comserv::Util::Printing3d->new;
    my @out;
    for my $model ($rs->all) {
        my $vol = $model->stl_volume_cm3;
        my $grams;
        my $source = '';
        if ($density && $vol && $vol > 0) {
            $grams = sprintf('%.2f', $vol * $density);
            $source = 'sheet';
        } elsif ($type) {
            my $est = $printer->estimate_grams($model, $type);
            $grams = $est->{grams};
            $source = $est->{source} || '';
        }
        next unless defined $grams && $grams ne '';
        push @out, {
            id     => $model->id,
            name   => $model->name,
            grams  => $grams,
            source => $source,
        };
    }
    return @out;
}

__PACKAGE__->meta->make_immutable;
1;
