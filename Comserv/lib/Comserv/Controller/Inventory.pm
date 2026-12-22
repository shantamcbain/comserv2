package Comserv::Controller::Inventory;
use Moose;
use namespace::autoclean;
use Comserv::Util::Logging;
use Comserv::Util::PointSystem;
use Comserv::Util::EmailNotification;
use Comserv::Util::AppTime;

has 'logging' => (
    is      => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

BEGIN { extends 'Catalyst::Controller'; }

# -------------------------------------------------------------------------
# Admin-only gate — runs before every action in this controller
# -------------------------------------------------------------------------

sub auto :Private {
    my ($self, $c) = @_;
    my $roles = $c->session->{roles} // [];
    my $is_admin = 0;
    if (ref($roles) eq 'ARRAY') {
        $is_admin = grep { lc($_) eq 'admin' } @$roles;
    } elsif (!ref($roles) && $roles) {
        $is_admin = ($roles =~ /\badmin\b/i) ? 1 : 0;
    }
    $is_admin ||= 1 if ($c->session->{username} // '') eq 'Shanta';
    unless ($is_admin) {
        my $path = $c->req->path // '';
        if ($path =~ m{(?:^|/)Inventory/api/}i) {
            # Same LAN bypass as Controller::Api (todos): Hermes/local agents.
            my $address  = $c->req->address // '';
            my $is_local = ($address eq '127.0.0.1' || $address eq '::1'
                || $address =~ /^192\.168\.1\./);
            return 1 if $is_local;
            my $token    = $c->req->header('X-API-Token') || $c->req->params->{api_token};
            my $expected = $c->config->{api_token} || $ENV{COMSERV_API_TOKEN} || '';
            if ($expected && $token && $token eq $expected) {
                return 1;
            }
        }
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'auto',
            'Inventory: access denied for user ' . ($c->session->{username} || 'guest'));
        $c->flash->{error_msg} = 'Inventory management is restricted to administrators.';
        $c->response->redirect($c->uri_for('/user/login', { destination => $c->req->uri }));
        return 0;
    }
    return 1;
}

# -------------------------------------------------------------------------
# Helpers
# -------------------------------------------------------------------------



sub _sitename {
    my ($self, $c) = @_;
    # The Android app and the JSON API carry the site in the request (a
    # sitename parameter or the X-Sitename header) and have no session to read
    # it from. Without this they fell through to 'default' and every list came
    # back empty, which reads as "the data is gone".
    my $sent = eval { $c->req->params->{sitename} }
        || eval { $c->req->header('X-Sitename') }
        || eval { $c->req->params->{'X-Sitename'} };
    if (defined $sent && $sent =~ /\S/) {
        $sent =~ s/^\s+|\s+$//g;
        $sent =~ s/[^A-Za-z0-9._ -]//g;
        return $sent if length $sent;
    }
    return $c->session->{'SiteName'} || 'default';
}

sub _schema {
    my ($self, $c) = @_;
    # Use the proper Comserv way to access database models
    return $c->model('DBEncy');
}

sub _now {
    require Comserv::Util::AppTime;
    return Comserv::Util::AppTime->now_utc;
}

# Set which mailbox addresses this SiteName watches for supplier invoices.
sub email_config :Path('/Inventory/email-config') :Args(0) {
    my ($self, $c) = @_;
    my $sitename = $self->_sitename($c);
    require Comserv::Util::MailInvoiceClassifier;
    my $classifier = Comserv::Util::MailInvoiceClassifier->new();
    my $all = $classifier->load_monitor_config;

    if ($c->req->method eq 'POST' && $c->req->body_parameters->{save_mailbox}) {
        my $p = $c->req->body_parameters;
        my $err = $classifier->save_mailbox(
            $c,
            sitename       => $sitename,
            email_address  => $p->{email_address},
            imap_host      => $p->{imap_host},
            imap_port      => $p->{imap_port},
            imap_security  => $p->{imap_security},
            login_username => $p->{login_username},
            password       => $p->{password},
        );
        if ($err) {
            $c->flash->{error_msg} = $err;
        } else {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'email_config',
                "Saved a mail server for $sitename");
            $c->flash->{success_msg} = 'Mail server added. Save each address separately; the others stay on the list.';
        }
        $c->res->redirect($c->uri_for('/Inventory/email-config'));
        return;
    }

    if ($c->req->method eq 'POST' && $c->req->body_parameters->{remove_mailbox}) {
        my $err = $classifier->delete_mailbox($c, $sitename, $c->req->body_parameters->{email_address});
        if ($err) {
            $c->flash->{error_msg} = $err;
        } else {
            $c->flash->{success_msg} = 'Removed that mail server. The other addresses are unchanged.';
        }
        $c->res->redirect($c->uri_for('/Inventory/email-config'));
        return;
    }

    if ($c->req->method eq 'POST') {
        my $p = $c->req->body_parameters;
        my @emails = grep { length $_ } map { s/^\s+|\s+$//gr } split /[\r\n,;]+/, ($p->{email_addresses} // '');
        my @suppliers = grep { length $_ } map { s/^\s+|\s+$//gr } split /[\r\n,;]+/, ($p->{monitored_suppliers} // '');
        my @cats = grep { length $_ } map { s/^\s+|\s+$//gr } split /[\r\n,;]+/, ($p->{category_filter} // '');
        # Blank supplier list means "match InventorySupplier by From". Do not copy the mailbox watch list.
        $all->{sites}{$sitename} = {
            email_addresses    => \@emails,
            monitored_suppliers => \@suppliers,
            category_filter    => \@cats,
        };
        my $err = $classifier->save_monitor_config($all);
        if ($err) {
            $c->stash->{error_msg} = "Could not save email addresses: $err";
        } else {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'email_config',
                "Saved invoice email watch list for $sitename (" . scalar(@emails) . " addresses)");
            $c->flash->{success_msg} = 'Invoice email addresses saved for ' . $sitename;
            $c->res->redirect($c->uri_for('/Inventory/email-config'));
            return;
        }
    }

    my $row = $classifier->config_for_site($all, $sitename);
    my @show_emails = @{ $row->{email_addresses} || [] };
    my @show_suppliers = @{ $row->{monitored_suppliers} || [] };
    my $same_list = join(',', sort map { lc $_ } @show_emails) eq join(',', sort map { lc $_ } @show_suppliers);
    @show_suppliers = () if $same_list;
    my ($mailboxes, $mailbox_note) = $classifier->mailbox_summaries($c, $sitename);
    $c->stash(
        sitename            => $sitename,
        email_addresses     => join("\n", @show_emails),
        monitored_suppliers => join("\n", @show_suppliers),
        category_filter     => join("\n", @{ $row->{category_filter} || [] }),
        config_file         => $classifier->monitor_config_file,
        mailboxes           => $mailboxes,
        mailbox_note        => $mailbox_note,
        template            => 'Inventory/email/setup.tt',
    );
}

sub _today {
    my ($self, $c) = @_;
    require Comserv::Util::AppTime;
    return $c ? Comserv::Util::AppTime->today_ymd_for($c) : Comserv::Util::AppTime->today_utc_ymd;
}

# -------------------------------------------------------------------------
# Index / Dashboard
# -------------------------------------------------------------------------

sub index :Path('/Inventory') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index', 'Entered Inventory index');

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my ($item_count, $low_stock, $supplier_count, $location_count);
    eval {
        $item_count     = $schema->resultset('Accounting::InventoryItem')->search({ sitename => $sitename, status => 'active' })->count;
        $supplier_count = $schema->resultset('Accounting::InventorySupplier')->search({ sitename => $sitename, status => 'active' })->count;
        $location_count = $schema->resultset('Accounting::InventoryLocation')->search({ sitename => $sitename, status => 'active' })->count;

        my @items = $schema->resultset('Accounting::InventoryItem')->search(
            { "me.sitename" => $sitename, "me.status" => 'active' },
            { prefetch => 'stock_levels' }
        );
        $low_stock = 0;
        for my $item (@items) {
            my $total_qty = 0;
            my $has_stock = 0;
            for my $sl ($item->stock_levels->all) {
                $total_qty += $sl->quantity_on_hand;
                $has_stock = 1;
            }
            my $reorder = $item->reorder_point || 0;
            # Count as low/missing when: below an explicit reorder point, OR
            # never received (no stock_level row) so a sale/need can't be met.
            if ($reorder > 0 && $total_qty <= $reorder) {
                $low_stock++;
            } elsif (!$has_stock) {
                $low_stock++;
            }
        }
    };
    if ($@) {
        push @{$c->stash->{debug_errors}}, "Error loading dashboard stats: $@";
        $item_count = $supplier_count = $location_count = $low_stock = 0;
    }

    my $open_consignments = 0;
    eval {
        $open_consignments = $schema->resultset('Accounting::InventoryConsignment')
            ->search({ sitename => $sitename, status => 'open' })->count;
    };

    $c->stash(
        item_count        => $item_count,
        supplier_count    => $supplier_count,
        location_count    => $location_count,
        low_stock         => $low_stock,
        open_consignments => $open_consignments,
        sitename          => $sitename,
        template          => 'Inventory/index.tt',
    );
}

# -------------------------------------------------------------------------
# Items
# -------------------------------------------------------------------------

sub items :Path('/Inventory/items') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'items', 'Listing inventory items');

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);
    my $status   = $c->req->params->{status} || 'active';
    my $category = $c->req->params->{category};

    my %search = ("me.sitename" => $sitename);
    $search{"me.status"}   = $status   if $status   && $status ne 'all';
    $search{"me.category"} = $category if $category;

    my @items;
    eval {
        @items = $schema->resultset('Accounting::InventoryItem')->search(
            \%search,
            {
                prefetch => 'stock_levels',
                order_by => ['me.category', 'me.name'],
            }
        );
    };
    push @{$c->stash->{debug_errors}}, "Error loading items: $@" if $@;

    # Group items by category
    my %items_by_category;
    for my $item (@items) {
        my $cat = $item->category || 'Uncategorized';
        push @{$items_by_category{$cat}}, $item;
    }

    # Category color mapping
    my %category_colors = (
        '3d_filament'      => 'var(--cat-3d-filament, #3498db)',
        '3d_supply'        => 'var(--cat-3d-supply, #9b59b6)',
        '3d_printed_item'  => 'var(--cat-3d-printed, #e74c3c)',
        'filament'         => 'var(--cat-filament, #3498db)',
        'supply'           => 'var(--cat-supply, #9b59b6)',
        'printed'          => 'var(--cat-printed, #e74c3c)',
        'raw_material'     => 'var(--cat-raw, #27ae60)',
        'consumable'       => 'var(--cat-consumable, #f39c12)',
        'tool'             => 'var(--cat-tool, #34495e)',
        'equipment'        => 'var(--cat-equipment, #1abc9c)',
        'food'             => 'var(--cat-food, #27ae60)',
        'herb'             => 'var(--cat-herb, #1abc9c)',
        'spice'            => 'var(--cat-spice, #e67e22)',
        'produce'          => 'var(--cat-produce, #2ecc71)',
        'default'          => 'var(--cat-default, #95a5a6)',
    );

    my @sorted_categories = sort keys %items_by_category;

    my %image_on_disk;
    for my $item (@items) {
        $image_on_disk{ $item->id } = 1 if $self->_image_file_ok($c, $item->image_path);
    }

    $c->stash(
        items                => \@items,
        items_by_category    => \%items_by_category,
        sorted_categories    => \@sorted_categories,
        category_colors      => \%category_colors,
        sitename             => $sitename,
        status               => $status,
        category             => $category,
        image_on_disk        => \%image_on_disk,
        template             => 'Inventory/items/list.tt',
    );
}

sub _load_coa_accounts {
    my ($self, $c) = @_;
    my $sitename = $self->_sitename($c);
    my @accounts;
    eval {
        # Include site-specific rows and global (sitename NULL/empty) rows
        @accounts = $self->_schema($c)->resultset('Accounting::CoaAccount')->search(
            [
                { sitename => $sitename, obsolete => 0 },
                { sitename => undef,     obsolete => 0 },
                { sitename => '',        obsolete => 0 },
            ],
            { order_by => 'accno', distinct => 1 }
        )->all;
    };
    return \@accounts;
}

sub item_view :Path('/Inventory/item/view') :Args(1) {
    my ($self, $c, $id) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'item_view', "Viewing item $id");

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my $item;
    eval {
        $item = $schema->resultset('Accounting::InventoryItem')->find(
            { id => $id },
            { prefetch => [
                'stock_levels', 'item_suppliers', 'assignments',
                'inventory_account', 'income_account', 'expense_account', 'returns_account',
                { 'bom_components' => { 'component_item' => 'stock_levels' } },
            ]}
        );
    };
    if ($@ || !$item) {
        $c->stash->{error_msg} = 'Item not found';
        $c->res->redirect($c->uri_for('/Inventory/items'));
        return;
    }

    my @transactions;
    eval {
        @transactions = $schema->resultset('Accounting::InventoryTransaction')->search(
            { item_id => $id },
            { prefetch => ['location', 'gl_entry'], order_by => { -desc => 'transaction_date' }, rows => 20 }
        );
    };

    my @all_items;
    eval {
        @all_items = $schema->resultset('Accounting::InventoryItem')->search(
            { sitename => $sitename, status => 'active', id => { '!=' => $id } },
            { columns => ['id','name','sku','unit_of_measure'], order_by => 'name' }
        )->all;
    };

    my @all_suppliers;
    eval {
        @all_suppliers = $schema->resultset('Accounting::InventorySupplier')->search(
            { sitename => $sitename, status => 'active' },
            { columns => ['id','name'], order_by => 'name' }
        )->all;
    };

    # Linked 3D print model (if this finished good is produced by the print farm)
    my $print_model;
    eval {
        $print_model = $schema->resultset('Printing3dModel')->search(
            { item_id => $id, sitename => $sitename, is_active => 1 },
            { order_by => { -asc => 'id' } },
        )->first;
    };

    # --- Print queue / order / traveler status for this item ---
    my ($queue_jobs, $po_lines, $traveler_state);
    $queue_jobs = [];
    $po_lines   = [];
    $traveler_state = undef;

    # Print queue jobs linked via model->item_id
    eval {
        if ($print_model) {
            $queue_jobs = [ $schema->resultset('Printing3dJob')->search(
                { model_id => $print_model->id, sitename => $sitename },
                { order_by => { -desc => 'created_at' }, rows => 10 }
            )->all ];
        } else {
            # Fallback: match by item_name / source_item_id
            $queue_jobs = [ $schema->resultset('Printing3dJob')->search(
                { source_item_id => $id, sitename => $sitename },
                { order_by => { -desc => 'created_at' }, rows => 10 }
            )->all ];
        }
    };

    # Purchase order lines for this item
    eval {
        $po_lines = [ $schema->resultset('Accounting::InventoryPurchaseOrderLine')->search(
            { item_id => $id },
            { prefetch => 'purchase_order', order_by => { -desc => 'id' }, rows => 5 }
        )->all ];
    };

    # Derive traveler-style state (same logic as Traveler.pm _parts_from_leaves)
    eval {
        my $stock_map;
        eval {
            my $rs = $schema->resultset('Accounting::InventoryStockLevel')->search(
                { 'item.sitename' => $sitename },
                { join => ['item'] },
            );
            while (my $row = $rs->next) {
                $stock_map->{ $row->item_id } = ($row->quantity_on_hand // 0) - ($row->quantity_reserved // 0);
            }
        };

        my $on_hand = 0 + ($stock_map->{$id} // 0);

        # Printed qty from completed jobs
        my $printed_qty = 0;
        for my $j (@$queue_jobs) {
            next unless $j->status eq 'completed';
            $printed_qty += ($j->quantity || 1);
        }

        # Queued qty (not yet completed)
        my $in_queue_qty = 0;
        for my $j (@$queue_jobs) {
            next if $j->status eq 'completed' || $j->status eq 'cancelled';
            $in_queue_qty += ($j->quantity || 1);
        }

        # Ordered qty from PO lines
        my $ordered_qty = 0;
        for my $pl (@$po_lines) {
            $ordered_qty += ($pl->quantity_ordered || 0);
        }

        my $is_print = ($item->item_origin || '') eq '3d_printed' || ($item->category || '') =~ /print/i;
        my $short = 0;

        if ($is_print) {
            if ($in_queue_qty > 0) {
                $traveler_state = { state => 'in_queue',   label => 'In print queue',  qty => $in_queue_qty, color => '#b71c1c' };
            } elsif ($printed_qty > 0 && $printed_qty > $on_hand) {
                $traveler_state = { state => 'printed_ready', label => 'Printed — ready to pick', qty => $printed_qty, color => '#0d47a1' };
            } elsif ($on_hand > 0) {
                $traveler_state = { state => 'in_box',     label => 'In pick box',     qty => $on_hand,      color => '#1b5e20' };
            } else {
                $traveler_state = { state => 'need_print', label => 'Need to queue print', qty => 0,          color => '#4a148c' };
            }
        } else {
            if ($ordered_qty > 0) {
                $traveler_state = { state => 'ordered',    label => 'Ordered',         qty => $ordered_qty,  color => '#e65100' };
            } elsif ($on_hand > 0) {
                $traveler_state = { state => 'in_box',     label => 'In stock',         qty => $on_hand,      color => '#1b5e20' };
            } else {
                $traveler_state = { state => 'need_buy',   label => 'Need to order',    qty => 0,             color => '#e65100' };
            }
        }
    };

    $c->stash(
        item           => $item,
        transactions   => \@transactions,
        all_items      => \@all_items,
        all_suppliers  => \@all_suppliers,
        print_model    => $print_model,
        queue_jobs     => $queue_jobs,
        po_lines       => $po_lines,
        traveler_state => $traveler_state,
        sitename       => $sitename,
        image_on_disk  => $self->_image_file_ok($c, $item->image_path),
        template       => 'Inventory/items/view.tt',
    );
}

# Shared category tree (Util::CategoryManager). Returns visible path options.
sub _category_options {
    my ($self, $c) = @_;
    require Comserv::Util::CategoryManager;
    my $opts = eval {
        Comserv::Util::CategoryManager->new->options_for_site(
            $self->_schema($c), $self->_sitename($c), $c->stash->{enabled_modules} || {});
    };
    return $opts || [];
}

# If the form picked a tree category, return its path (and link it after save).
sub _apply_category_id {
    my ($self, $c, $params) = @_;
    my $cid = $params->{category_id};
    return unless defined $cid && $cid =~ /^\d+$/;
    my ($opt) = grep { $_->{id} == $cid } @{ $self->_category_options($c) };
    return unless $opt;
    $params->{category} = $opt->{path};
    return $opt;
}

sub _link_category {
    my ($self, $c, $item_id, $opt) = @_;
    return unless $opt && $item_id;
    require Comserv::Util::CategoryManager;
    eval { Comserv::Util::CategoryManager->new->set_item_categories($self->_schema($c), $item_id, [ $opt->{id} ]) };
}

sub item_add :Path('/Inventory/item/add') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'item_add', 'Add item form');

    my $sitename = $self->_sitename($c);

    if ($c->req->method eq 'POST') {
        my $params = $c->req->body_parameters;
        my $sitename = $self->_sitename($c);
        my $schema   = $self->_schema($c);

        # Check for existing by barcode (for scanned items) before create.
        # Shared finder: spaced and normalised forms, search()->first (barcode is not unique).
        if ($params->{barcode}) {
            my $existing = eval { $self->_find_item_by_barcode($c, $sitename, $params->{barcode}) };
            if ($@) {
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'item_add',
                    "Barcode lookup failed: $@");
            }
            if ($existing) {
                $c->flash->{success_msg} = 'Item with this barcode already exists — switching to edit form.';
                $c->res->redirect($c->uri_for('/Inventory/item/edit', $existing->id));
                return;
            }
        }

        my $cat_opt = $self->_apply_category_id($c, $params);
        my $new_item;
        eval {
            $new_item = $self->_create_item($c, $params);
            $self->_link_category($c, $new_item->id, $cat_opt) if $new_item;
        };
        if ($@) {
            $c->stash->{error_msg} = "Failed to create item: $@";
        } else {
            # If we got an existing item back because of barcode (or sku) duplicate,
            # switch to edit instead of treating as new create.
            if ($params->{barcode} && $new_item && $new_item->barcode
                && $new_item->barcode eq $params->{barcode}) {
                $c->flash->{success_msg} = 'Item with this barcode already exists. Switched to edit mode.';
                $c->res->redirect($c->uri_for('/Inventory/item/edit', $new_item->id));
                return;
            }

            $c->flash->{success_msg} = $params->{is_assemblable}
                ? 'Item created. Now add BOM components below.'
                : 'Item created successfully';
            if ($new_item) {
                my $upload = eval { $c->req->upload('photo') };
                if ($upload) {
                    require Comserv::Util::ItemImage;
                    my $saved = eval {
                        Comserv::Util::ItemImage->save($c, $upload, $sitename, $new_item->id);
                    };
                    if ($@ || !$saved || !$saved->{ok}) {
                        my $err = ($saved && $saved->{error}) || $@ || 'Picture was not saved.';
                        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'item_add',
                            "picture save failed item=" . $new_item->id . ": $err");
                        $c->flash->{error_msg} = "Item created, but the picture was not saved: $err";
                    } else {
                        # No early return: the popup and assemblable redirects below still
                        # have to run, otherwise a picture silently changes where the user
                        # lands (and loses popup=1 entirely).
                        $c->flash->{success_msg} = 'Item created. Picture saved.';
                    }
                }
            }
            if ($c->req->params->{popup}) {
                $c->res->redirect($c->uri_for('/Inventory/item/add', { popup => 1, done => 1 }));
            } elsif ($params->{is_assemblable} && $new_item) {
                $c->res->redirect($c->uri_for('/Inventory/item/view', $new_item->id));
            } else {
                $c->res->redirect($c->uri_for('/Inventory/items'));
            }
            return;
        }
    }

    $c->stash(
        sitename     => $sitename,
        coa_accounts => $self->_load_coa_accounts($c),
        category_options => $self->_category_options($c),
        is_popup     => $c->req->params->{popup} ? 1 : 0,
        template     => 'Inventory/items/add.tt',
    );
}

# Public entry points. Other controllers (FilamentSheet) call these, not the
# underscored helpers, so the argument order stays in one place.
sub find_item_by_barcode {
    my $self = shift;
    return $self->_find_item_by_barcode(@_);
}

sub create_inventory_item {
    my $self = shift;
    return $self->_create_item(@_);
}

# Find one inventory item by barcode. barcode has no unique constraint, so this
# is search()->first, never find(). $type only narrows; omit it for the
# duplicate guard. Numeric codes are also matched in normalised form.
sub _find_item_by_barcode {
    my ($self, $c, $sitename, $barcode, $type) = @_;
    return undef unless defined $sitename && $sitename ne '';
    return undef unless defined $barcode && $barcode =~ /\S/;
    my $raw = $barcode;
    $raw =~ s/^\s+|\s+$//g;
    require Comserv::Util::HealthKitchen;
    my $norm = Comserv::Util::HealthKitchen->new->normalize_upc($raw);
    my %seen;
    my @forms = grep { length && !$seen{$_}++ } ($raw, ($norm || ()));
    my $digits = $raw;
    $digits =~ s/[\s-]//g;
    push @forms, $digits if $digits =~ /^\d+$/ && !$seen{$digits}++;

    my @or = map { { barcode => $_ } } @forms;
    if ($norm) {
        push @or, \[ "REPLACE(REPLACE(barcode, ' ', ''), '-', '') = ?", $norm ];
    }
    # barcode is varchar(100). Anything longer cannot live in the column, so
    # _create_item/_barcode_store keep it in notes — a datasheet URL and any
    # other over-long code alike — and the match has to happen there.
    if (length($raw) > 100) {
        my $esc = $raw;
        $esc =~ s/([%_\\])/\\$1/g;
        push @or, { notes => { like => '%' . $esc . '%' } };
    }
    my $where = { sitename => $sitename, -or => \@or };
    $where->{barcode_type} = $type if defined $type && $type ne '';
    return $self->_schema($c)->resultset('Accounting::InventoryItem')->search(
        $where,
        { order_by => { -asc => 'id' }, rows => 1 }
    )->first;
}

sub _barcode_store {
    my ($self, $barcode) = @_;
    return undef unless defined $barcode && $barcode =~ /\S/;
    my $raw = $barcode;
    $raw =~ s/^\s+|\s+$//g;
    require Comserv::Util::HealthKitchen;
    my $norm = Comserv::Util::HealthKitchen->new->normalize_upc($raw);
    # Column is varchar(100), so an over-long value cannot be stored here. It is
    # NOT dropped: the caller puts it in notes (see _create_item / api_item_update)
    # and _find_item_by_barcode matches long codes there. Callers must treat undef
    # as "keep the long value in notes", never as "clear the barcode".
    return undef if length($raw) > 100;
    return $norm || $raw;
}

# New filament row only. The spool QR is a URL to a properties PDF. Copy the
# type and print settings onto this create. Does not update a row already stored.
# It fetches a URL, so it runs only when the item is already in the filament
# category. A plain Add Item (no category, or any other) never fetches.
sub _apply_filament_pdf {
    my ($self, $c, $p) = @_;
    return unless $p && !$p->{filament_type};
    return unless ($p->{category} // '') eq '3d_filament';
    # Caller (Controller::FilamentSheet) already fetched the datasheet; do not fetch twice.
    return if $p->{filament_pdf_checked};
    return unless defined $p->{barcode} && $p->{barcode} =~ m{\Ahttps?://\S+\z}i;
    require Comserv::Util::ProductLookup;
    # Same gate the filament sheet page uses. This path is reachable from a
    # plain Add Item with category 3d_filament, so it must not rely on the
    # caller having checked the URL: a private or non-web address is refused
    # here before any fetch.
    my ($url_ok, $url_why) = Comserv::Util::ProductLookup->url_is_public($p->{barcode});
    unless ($url_ok) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_create_item',
            "filament PDF fill skipped: URL refused ($url_why)");
        return;
    }
    my $look = eval {
        Comserv::Util::ProductLookup->lookup($c, barcode => $p->{barcode}, save => 0);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_create_item',
            "filament PDF fill failed: $@");
        return;
    }
    return unless $look && $look->{found} && $look->{filament_type};
    $p->{filament_type} = $look->{filament_type};
    $p->{filament_color} = $look->{filament_color} if !$p->{filament_color} && $look->{filament_color};
    $p->{description} = $look->{description} unless $p->{description};
    my $url = $look->{source_url} || $p->{barcode};
    my $note = join "\n", grep { defined && length } ($url, $look->{description});
    if (!$p->{notes}) {
        $p->{notes} = $note;
    } elsif (CORE::index($p->{notes}, $url) < 0) {
        $p->{notes} = $note . "\n" . $p->{notes};
    }
}

# Reusable inventory-item creation. Single source of truth shared by the
# web form (item_add) and external callers (e.g. 3d API). Returns the new row.
sub _create_item {
    my ($self, $c, $p) = @_;
    my $schema = $self->_schema($c);
    my $now    = $self->_now();

    my $sitename = $self->_app_sitename($c, $p->{sitename});
    my $cat      = $p->{category};
    my $consumable = $p->{is_consumable} ? 1 : 0;
    $consumable = 1 if $cat && $cat =~ /^(food|herb|spice|produce)$/i;

    # HARD GUARD: never create a second item with the same (sitename, sku).
    if ($p->{sku}) {
        my $existing = $schema->resultset('Accounting::InventoryItem')->find(
            { sitename => $sitename, sku => $p->{sku} }
        );
        if ($existing) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_create_item',
                "Refused duplicate (sitename=$sitename, sku=" . $p->{sku} . ") — returning existing id=" . $existing->id);
            return $existing;
        }
    }

    if ($p->{barcode}) {
        my $existing = $self->_find_item_by_barcode($c, $sitename, $p->{barcode});
        if ($existing) {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_create_item',
                "Barcode already exists (id=" . $existing->id . ") — returning existing for edit/receive/adjust");
            return $existing;
        }
    }

    # New row only. For a filament-category item whose barcode is a datasheet
    # PDF link, this supplies filament_type and the print settings an STL job
    # reads. Other items are untouched. A barcode already stored is returned
    # above and is not rewritten.
    $self->_apply_filament_pdf($c, $p);
    $cat = $p->{category} unless defined $cat && $cat ne '';

    my $stored_barcode = $self->_barcode_store($p->{barcode});
    # barcode is varchar(100). Anything longer is kept in notes, not dropped:
    # a datasheet URL, and a long non-URL code the same way. After the PDF fill
    # so its notes survive. The column stays empty either way.
    if (!defined $stored_barcode && defined $p->{barcode} && $p->{barcode} =~ /\S/) {
        my $raw = $p->{barcode};
        $raw =~ s/^\s+|\s+$//g;
        if (length($raw) > 100) {
            if (!defined $p->{notes} || $p->{notes} eq '') {
                $p->{notes} = $raw;
            } elsif (CORE::index($p->{notes}, $raw) < 0) {
                $p->{notes} = $raw . "\n" . $p->{notes};
            }
            if ($raw !~ m{\Ahttps?://}i) {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_create_item',
                    'barcode longer than 100 characters is not a URL; stored in notes, barcode column left empty');
            }
        }
    }

    return $schema->resultset('Accounting::InventoryItem')->create({
        sitename            => $sitename,
        sku                 => $p->{sku},
        name                => $p->{name},
        description         => $p->{description},
        category            => $cat,
        item_origin         => $p->{item_origin} || 'purchased',
        is_assemblable      => $p->{is_assemblable} ? 1 : 0,
        is_consumable       => $consumable,
        unit_of_measure     => $p->{unit_of_measure} || 'each',
        unit_cost           => $p->{unit_cost}  || undef,
        unit_price          => $p->{unit_price} || undef,
        barcode             => $stored_barcode,
        barcode_type        => $p->{barcode_type} || undef,
        filament_type       => $p->{filament_type} || undef,
        filament_color      => $p->{filament_color} || undef,
        image_path          => $p->{image_path}   || undef,
        reorder_point       => $p->{reorder_point} || 0,
        reorder_quantity    => $p->{reorder_quantity} || 0,
        status              => $p->{status} || 'active',
        notes               => $p->{notes},
        inventory_accno_id  => $p->{inventory_accno_id} || undef,
        income_accno_id     => $p->{income_accno_id}    || undef,
        expense_accno_id    => $p->{expense_accno_id}   || undef,
        returns_accno_id    => $p->{returns_accno_id}   || undef,
        show_in_shop        => 0,
        hide_stock_count    => 0,
        list_in_marketplace => 0,
        created_by          => $c->session->{username} || 'system',
        created_at          => $now,
        updated_at          => $now,
    });
}

# BOM attach used by /Inventory/bom/add and the AI/local API.
# Returns { ok => 1, parent_id, component_item_id } or { ok => 0, error => ... }.
sub _add_bom_line {
    my ($self, $c, $p) = @_;
    my $schema   = $self->_schema($c);
    my $sitename = $p->{sitename} || $self->_sitename($c);

    my $parent = $p->{parent_item_id}
        ? $schema->resultset('Accounting::InventoryItem')->find($p->{parent_item_id})
        : $schema->resultset('Accounting::InventoryItem')->find({ sitename => $sitename, sku => $p->{parent_sku} });
    return { ok => 0, error => 'parent item not found' } unless $parent;
    return { ok => 0, error => 'parent sitename mismatch' }
        unless ($parent->sitename || '') eq $sitename;
    return { ok => 0, error => 'parent is not assemblable (Has BOM)' }
        unless $parent->is_assemblable;

    my $comp = $p->{component_item_id}
        ? $schema->resultset('Accounting::InventoryItem')->find($p->{component_item_id})
        : $schema->resultset('Accounting::InventoryItem')->find({ sitename => $sitename, sku => $p->{component_sku} });
    return { ok => 0, error => 'component item not found' } unless $comp;
    return { ok => 0, error => 'cannot use an item as its own component' }
        if $comp->id == $parent->id;

    my $scrap = ($p->{scrap_factor} || 0);
    $scrap = $scrap / 100 if $scrap > 1;

    my $row;
    eval {
        $row = $schema->resultset('Accounting::InventoryItemBOM')->update_or_create({
            parent_item_id    => $parent->id,
            component_item_id => $comp->id,
            quantity          => $p->{quantity}   || 1,
            unit              => $p->{unit}        || 'each',
            is_optional       => $p->{is_optional} ? 1 : 0,
            scrap_factor      => $scrap,
            sort_order        => $p->{sort_order}  || 0,
            notes             => $p->{notes}       || undef,
        }, { key => 'unique_parent_component' });
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_add_bom_line',
            "BOM add failed parent=" . $parent->id . " comp=" . $comp->id . ": $@");
        return { ok => 0, error => "BOM add failed: $@" };
    }
    return {
        ok                => 1,
        parent_id         => $parent->id,
        component_item_id => $comp->id,
        quantity          => $p->{quantity} || 1,
    };
}

# BOM read used by GET /Inventory/api/bom. No writes.
sub _list_bom_lines {
    my ($self, $c, $p) = @_;
    my $schema   = $self->_schema($c);
    my $sitename = $p->{sitename} || $self->_sitename($c);

    my $parent;
    eval {
        $parent = $p->{parent_item_id}
            ? $schema->resultset('Accounting::InventoryItem')->find($p->{parent_item_id})
            : $schema->resultset('Accounting::InventoryItem')->find({
                sitename => $sitename, sku => $p->{parent_sku}
            });
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_list_bom_lines',
            "parent lookup failed: $@");
        return { ok => 0, error => "parent lookup failed: $@" };
    }
    return { ok => 0, error => 'parent item not found' } unless $parent;
    return { ok => 0, error => 'parent sitename mismatch' }
        unless ($parent->sitename || '') eq $sitename;

    my @rows;
    eval {
        @rows = $schema->resultset('Accounting::InventoryItemBOM')->search(
            { parent_item_id => $parent->id },
            {
                prefetch => { component_item => 'stock_levels' },
                order_by => [ 'me.sort_order', 'me.id' ],
            }
        )->all;
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_list_bom_lines',
            "BOM list failed parent=" . $parent->id . ": $@");
        return { ok => 0, error => "BOM list failed: $@" };
    }

    my @lines;
    for my $row (@rows) {
        my $comp = eval { $row->component_item };
        my ($on_hand, $reserved) = (0, 0);
        if ($comp) {
            eval {
                for my $sl ($comp->stock_levels->all) {
                    $on_hand  += ($sl->quantity_on_hand  || 0);
                    $reserved += ($sl->quantity_reserved || 0);
                }
            };
        }
        push @lines, {
            id                => $row->id,
            component_item_id => $row->component_item_id,
            sku               => $comp ? $comp->sku : undef,
            name              => $comp ? $comp->name : undef,
            item_origin       => $comp ? $comp->item_origin : undef,
            category          => $comp ? $comp->category : undef,
            quantity          => $row->quantity,
            unit              => $row->unit,
            is_optional       => $row->is_optional ? 1 : 0,
            scrap_factor      => $row->scrap_factor,
            on_hand           => $on_hand,
            reserved          => $reserved,
            available         => $on_hand - $reserved,
        };
    }
    return {
        ok         => 1,
        parent_id  => $parent->id,
        parent_sku => $parent->sku,
        parent_name => $parent->name,
        is_assemblable => $parent->is_assemblable ? 1 : 0,
        lines      => \@lines,
    };
}

sub item_edit :Path('/Inventory/item/edit') :Args(1) {
    my ($self, $c, $id) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'item_edit', "Edit item $id");

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my $item;
    eval { $item = $schema->resultset('Accounting::InventoryItem')->find($id) };
    if ($@ || !$item) {
        $c->stash->{error_msg} = 'Item not found';
        $c->res->redirect($c->uri_for('/Inventory/items'));
        return;
    }

    if ($c->req->method eq 'POST') {
        my $params = $c->req->body_parameters;
        my $cat_opt = $self->_apply_category_id($c, $params);
        eval {
            my $cat = $params->{category};
            my $consumable = $params->{is_consumable} ? 1 : 0;
            $consumable = 1 if $cat && $cat =~ /^(food|herb|spice|produce)$/i;
            $item->update({
                sku                => $params->{sku},
                name               => $params->{name},
                description        => $params->{description},
                category           => $cat,
                item_origin        => $params->{item_origin} || 'purchased',
                is_assemblable     => $params->{is_assemblable} ? 1 : 0,
                is_consumable      => $consumable,
                unit_of_measure    => $params->{unit_of_measure} || 'each',
                unit_cost          => $params->{unit_cost}  || undef,
                unit_price         => $params->{unit_price} || undef,
                barcode            => $params->{barcode}    || undef,
                barcode_type       => $params->{barcode_type} || undef,
                image_path         => $params->{image_path}   || undef,
                reorder_point      => $params->{reorder_point} || 0,
                reorder_quantity   => $params->{reorder_quantity} || 0,
                status             => $params->{status} || 'active',
                notes              => $params->{notes},
                inventory_accno_id => $params->{inventory_accno_id} || undef,
                income_accno_id    => $params->{income_accno_id}    || undef,
                expense_accno_id   => $params->{expense_accno_id}   || undef,
                returns_accno_id   => $params->{returns_accno_id}   || undef,
                updated_at         => $self->_now(),
            });
            $self->_link_category($c, $item->id, $cat_opt);
        };
        if ($@) {
            $c->stash->{error_msg} = "Failed to update item: $@";
        } else {
            $c->flash->{success_msg} = 'Item updated successfully';
            $c->res->redirect($c->uri_for('/Inventory/item/view', $id));
            return;
        }
    }

    my @stock_levels;
    eval {
        @stock_levels = $schema->resultset('Accounting::InventoryStockLevel')->search(
            { item_id => $item->id },
            { prefetch => 'location', order_by => 'location.name' }
        )->all;
    };

    my @locations;
    eval {
        @locations = $schema->resultset('Accounting::InventoryLocation')->search(
            { sitename => $sitename },
            { order_by => 'name' }
        )->all;
    };

    $c->stash(
        item         => $item,
        sitename     => $sitename,
        coa_accounts => $self->_load_coa_accounts($c),
        stock_levels => \@stock_levels,
        locations    => \@locations,
        category_options => $self->_category_options($c),
        current_category_ids => eval { require Comserv::Util::CategoryManager;
            Comserv::Util::CategoryManager->new->item_category_ids($schema, $item->id) } || [],
        image_on_disk => $self->_image_file_ok($c, $item->image_path),
        template     => 'Inventory/items/edit.tt',
    );
}

sub item_photo :Path('/Inventory/item/photo') :Args(1) {
    my ($self, $c, $id) = @_;
    my $back = $c->req->param('back') // '';
    $back = "/Inventory/item/view/$id" unless $back =~ m{\A/Inventory/};

    unless (($c->req->method // '') eq 'POST') {
        $c->res->status(405);
        $c->res->content_type('text/plain');
        $c->res->body('Attach a picture with a POST.');
        return $c->detach;
    }

    # Site filter here, not only inside ItemImage->save, so a cross-site id cannot
    # even be looked up.
    my $photo_site = $self->_sitename($c);
    my $item = eval {
        $self->_schema($c)->resultset('Accounting::InventoryItem')->find({
            'me.id'       => $id,
            'me.sitename' => $photo_site,
        });
    };
    if ($@ || !$item) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'item_photo',
            "Item $id not found for photo attach: " . ($@ || 'missing'));
        $c->flash->{error_msg} = 'Item not found';
        $c->res->redirect($c->uri_for('/Inventory/items'));
        return;
    }

    my $upload = eval { $c->req->upload('photo') };
    unless ($upload && ($upload->size // 0) > 0) {
        $c->flash->{error_msg} = 'Choose a picture file, then Attach picture.';
        $c->res->redirect($back);
        return;
    }

    require Comserv::Util::ItemImage;
    my $saved = eval {
        Comserv::Util::ItemImage->save($c, $upload, $self->_sitename($c), $item->id);
    };
    if ($@ || !$saved || !$saved->{ok}) {
        my $err = ($saved && $saved->{error}) || $@ || 'Could not attach the picture.';
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'item_photo',
            "attach failed item=$id: $err");
        $c->flash->{error_msg} = $err;
        $c->res->redirect($back);
        return;
    }

    $c->flash->{success_msg} = 'Picture attached as ' . $saved->{file};
    $c->res->redirect($back);
}

sub _image_file_ok {
    my ($self, $c, $path) = @_;
    return 0 unless defined $path && $path =~ m{^/static/inventory_images/([A-Za-z0-9_./-]+)\z};
    my $rel = $1;
    return 0 if $rel =~ m{\.\.};
    my $root = eval { $c->path_to('root', 'static', 'inventory_images') };
    return ($root && -f "$root/$rel") ? 1 : 0;
}

sub item_delete :Path('/Inventory/item/delete') :Args(1) {
    my ($self, $c, $id) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'item_delete', "Delete item $id");

    my $schema = $self->_schema($c);
    eval {
        my $item = $schema->resultset('Accounting::InventoryItem')->find($id);
        $item->update({ status => 'deleted', updated_at => $self->_now() }) if $item;
    };
    if ($@) {
        $c->flash->{error_msg} = "Failed to delete item: $@";
    } else {
        $c->flash->{success_msg} = 'Item deleted';
    }
    $c->res->redirect($c->uri_for('/Inventory/items'));
}

# -------------------------------------------------------------------------
# Equipment Details — /Inventory/equipment/:item_id
# -------------------------------------------------------------------------
sub equipment_edit :Path('/Inventory/equipment') :Args(1) {
    my ($self, $c, $item_id) = @_;

    my $schema   = $self->_schema($c);
    my $sitename = $self->_sitename($c);

    my $item;
    eval {
        $item = $schema->resultset('Accounting::InventoryItem')->find(
            { id => $item_id },
            { prefetch => 'equipment' }
        );
    };

    unless ($item && $item->sitename eq $sitename) {
        $c->flash->{error_msg} = 'Item not found.';
        $c->res->redirect($c->uri_for('/Inventory/items'));
        $c->detach;
    }

    if ($c->req->method eq 'POST') {
        my $p = $c->req->body_parameters;
        my $now = $self->_now();
        eval {
            $schema->resultset('Accounting::InventoryEquipment')->update_or_create(
                {
                    item_id               => $item_id,
                    wattage               => $p->{wattage}               || undef,
                    depreciation_per_hour => $p->{depreciation_per_hour} || undef,
                    serial_number         => $p->{serial_number}         || undef,
                    purchase_price        => $p->{purchase_price}        || undef,
                    lease_from_sitename   => $p->{lease_from_sitename}   || undef,
                    lease_term_months     => $p->{lease_term_months}     || undef,
                    voltage               => $p->{voltage}               || undef,
                    notes                 => $p->{notes}                 || undef,
                    updated_at            => $now,
                },
                { key => 'inventory_equipment_item_id' }
            );
        };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
                'equipment_edit', "Equipment save failed: $@");
            $c->stash(error_msg => "Failed to save equipment details: $@",
                      item => $item, template => 'Inventory/equipment/edit.tt');
            return;
        }
        $c->flash->{success_msg} = 'Equipment details saved.';
        $c->res->redirect($c->uri_for('/Inventory/item/view', $item_id));
        $c->detach;
    }

    $c->stash(
        item     => $item,
        sitename => $sitename,
        template => 'Inventory/equipment/edit.tt',
    );
}

# -------------------------------------------------------------------------
# BOM (Bill of Materials)
# -------------------------------------------------------------------------

sub bom_add :Path('/Inventory/bom/add') :Args(1) {
    my ($self, $c, $parent_id) = @_;
    my $schema   = $self->_schema($c);
    my $sitename = $self->_sitename($c);
    my $params   = $c->req->body_parameters;
    my $from     = $params->{redirect_to} || 'bom';

    eval {
        my $parent = $schema->resultset('Accounting::InventoryItem')->find($parent_id);
        unless ($parent && $parent->sitename eq $sitename) {
            die "Item not found\n";
        }
        die "Item is not marked as assemblable (Has BOM must be checked)\n"
            unless $parent->is_assemblable;
        die "Component item required\n"
            unless $params->{component_item_id};
        die "Cannot use an item as its own component\n"
            if $params->{component_item_id} == $parent_id;

        my $scrap = ($params->{scrap_factor} || 0) / 100;

        $schema->resultset('Accounting::InventoryItemBOM')->update_or_create({
            parent_item_id    => $parent_id,
            component_item_id => $params->{component_item_id},
            quantity          => $params->{quantity}    || 1,
            unit              => $params->{unit}         || 'each',
            is_optional       => $params->{is_optional}  ? 1 : 0,
            scrap_factor      => $scrap,
            sort_order        => $params->{sort_order}   || 0,
            notes             => $params->{notes}        || undef,
        }, { key => 'unique_parent_component' });
    };
    if ($@) {
        $c->flash->{error_msg} = "Failed to add component: $@";
    } else {
        $c->flash->{success_msg} = 'Component added to BOM.';
    }
    if ($from eq 'item') {
        $c->res->redirect($c->uri_for('/Inventory/item/view', $parent_id));
    } else {
        $c->res->redirect($c->uri_for('/Inventory/bom', $parent_id));
    }
}

sub bom_print_wizard :Path('/Inventory/bom/print_wizard') :Args(1) {
    my ($self, $c, $parent_id) = @_;
    my $schema   = $self->_schema($c);
    my $sitename = $self->_sitename($c);
    my $params   = $c->req->body_parameters;

    unless ($c->req->method eq 'POST') {
        $c->res->redirect($c->uri_for('/Inventory/bom', $parent_id));
        $c->detach;
    }

    my $printer_id    = $params->{printer_id}    or do {
        $c->flash->{error_msg} = 'No printer selected.';
        $c->res->redirect($c->uri_for('/Inventory/bom', $parent_id));
        $c->detach;
    };
    my $print_hours   = $params->{print_hours}   || 0;
    my $filament_g    = $params->{filament_g}    || 0;
    my $kwh_rate      = $params->{kwh_rate}      || 0.17;
    my $avg_watt_pct  = $params->{avg_watt_pct}  || 50;

    eval {
        my $parent = $schema->resultset('Accounting::InventoryItem')->find($parent_id);
        die "Item not found\n" unless $parent && $parent->sitename eq $sitename;
        die "Not assemblable\n" unless $parent->is_assemblable;

        my $printer = $schema->resultset('Accounting::InventoryItem')->find($printer_id);
        die "Printer not found\n" unless $printer;

        my $now = $self->_now();

        if ($filament_g > 0) {
            my $filament_item_id = $params->{filament_item_id};
            unless ($filament_item_id) {
                my $default_fil = $schema->resultset('Accounting::InventoryItem')->search({
                    sitename     => $sitename,
                    filament_type => { '!=' => undef },
                    status       => 'active',
                })->first;
                $filament_item_id = $default_fil->id if $default_fil;
            }
            if ($filament_item_id) {
                my $scrap = ($params->{filament_scrap} || 2) / 100;
                $schema->resultset('Accounting::InventoryItemBOM')->update_or_create({
                    parent_item_id    => $parent_id,
                    component_item_id => $filament_item_id,
                    quantity          => $filament_g,
                    unit              => 'g',
                    is_optional       => 0,
                    scrap_factor      => $scrap,
                    sort_order        => 1,
                    notes             => 'Slicer: ' . $filament_g . 'g',
                }, { key => 'unique_parent_component' });
            }
        }

        my $equip = $printer->equipment;
        if ($print_hours > 0 && $equip && $equip->wattage) {
            my $avg_watts = $equip->wattage * ($avg_watt_pct / 100);
            my $kwh       = sprintf('%.4f', $avg_watts * $print_hours / 1000);
            my $elec_sku  = 'COST-ELEC-' . uc($printer->sku || 'PRINTER');
            $elec_sku =~ s/[^A-Z0-9-]/-/g;
            $elec_sku = substr($elec_sku, 0, 50);
            my $elec_item = $schema->resultset('Accounting::InventoryItem')->find({ sku => $elec_sku })
                || $schema->resultset('Accounting::InventoryItem')->create({
                    sitename            => $sitename,
                    sku                 => $elec_sku,
                    name                => $printer->name . ' — Electricity',
                    category            => 'Cost Centre',
                    item_origin         => 'overhead',
                    unit_of_measure     => 'kWh',
                    unit_cost           => $kwh_rate,
                    status              => 'active',
                    show_in_shop        => 0,
                    hide_stock_count    => 1,
                    list_in_marketplace => 0,
                    created_by          => $c->session->{username} || 'system',
                    created_at          => $now,
                    updated_at          => $now,
                });
            $elec_item->update({ unit_cost => $kwh_rate, updated_at => $now });
            $schema->resultset('Accounting::InventoryItemBOM')->update_or_create({
                parent_item_id    => $parent_id,
                component_item_id => $elec_item->id,
                quantity          => $kwh,
                unit              => 'kWh',
                is_optional       => 0,
                scrap_factor      => 0,
                sort_order        => 10,
                notes             => sprintf('%dW avg × %.3fh = %.4f kWh', $avg_watts, $print_hours, $kwh),
            }, { key => 'unique_parent_component' });
        }

        if ($print_hours > 0 && $equip && $equip->depreciation_per_hour) {
            my $depr_sku = 'COST-DEPR-' . uc($printer->sku || 'PRINTER');
            $depr_sku =~ s/[^A-Z0-9-]/-/g;
            $depr_sku = substr($depr_sku, 0, 50);
            my $depr_item = $schema->resultset('Accounting::InventoryItem')->find({ sku => $depr_sku })
                || $schema->resultset('Accounting::InventoryItem')->create({
                    sitename            => $sitename,
                    sku                 => $depr_sku,
                    name                => $printer->name . ' — Depreciation',
                    category            => 'Cost Centre',
                    item_origin         => 'overhead',
                    unit_of_measure     => 'hour',
                    unit_cost           => $equip->depreciation_per_hour,
                    status              => 'active',
                    show_in_shop        => 0,
                    hide_stock_count    => 1,
                    list_in_marketplace => 0,
                    created_by          => $c->session->{username} || 'system',
                    created_at          => $now,
                    updated_at          => $now,
                });
            $depr_item->update({ unit_cost => $equip->depreciation_per_hour, updated_at => $now });
            $schema->resultset('Accounting::InventoryItemBOM')->update_or_create({
                parent_item_id    => $parent_id,
                component_item_id => $depr_item->id,
                quantity          => $print_hours,
                unit              => 'hour',
                is_optional       => 0,
                scrap_factor      => 0,
                sort_order        => 11,
                notes             => sprintf('%.3fh on %s', $print_hours, $printer->name),
            }, { key => 'unique_parent_component' });
        }

        if ($print_hours > 0) {
            $parent->update({ print_time_hours => $print_hours, updated_at => $now });
        }
    };
    if ($@) {
        $c->flash->{error_msg} = "Wizard failed: $@";
    } else {
        $c->flash->{success_msg} = 'Print job costs added to BOM.';
    }
    $c->res->redirect($c->uri_for('/Inventory/bom', $parent_id));
}

sub bom_add_direct_cost :Path('/Inventory/bom/add_cost') :Args(1) {
    my ($self, $c, $parent_id) = @_;
    my $schema   = $self->_schema($c);
    my $sitename = $self->_sitename($c);
    my $params   = $c->req->body_parameters;

    eval {
        my $parent = $schema->resultset('Accounting::InventoryItem')->find($parent_id);
        unless ($parent && $parent->sitename eq $sitename) {
            die "Item not found\n";
        }
        die "Item is not marked as assemblable\n" unless $parent->is_assemblable;

        my $label     = $params->{cost_label}    or die "Cost label required\n";
        my $qty       = $params->{cost_qty}       or die "Quantity required\n";
        my $unit      = $params->{cost_unit}      || 'each';
        my $unit_cost = $params->{cost_unit_cost} or die "Unit cost required\n";
        my $notes     = $params->{cost_notes}     || '';
        my $sku       = 'COST-' . uc($label);
        $sku =~ s/[^A-Z0-9-]/-/g;
        $sku =~ s/-+/-/g;
        $sku = substr($sku, 0, 50);

        my $now = $self->_now();

        my $cost_item = $schema->resultset('Accounting::InventoryItem')->find({ sku => $sku })
            || $schema->resultset('Accounting::InventoryItem')->create({
                sitename            => $sitename,
                sku                 => $sku,
                name                => $label,
                category            => 'Cost Centre',
                item_origin         => 'overhead',
                unit_of_measure     => $unit,
                unit_cost           => $unit_cost,
                status              => 'active',
                show_in_shop        => 0,
                hide_stock_count    => 1,
                list_in_marketplace => 0,
                created_by          => $c->session->{username} || 'system',
                created_at          => $now,
                updated_at          => $now,
            });
        $cost_item->update({
            name            => $label,
            unit_of_measure => $unit,
            unit_cost       => $unit_cost,
            updated_at      => $now,
        });

        $schema->resultset('Accounting::InventoryItemBOM')->update_or_create({
            parent_item_id    => $parent_id,
            component_item_id => $cost_item->id,
            quantity          => $qty,
            unit              => $unit,
            is_optional       => 0,
            scrap_factor      => 0,
            sort_order        => $params->{cost_sort} || 99,
            notes             => $notes || undef,
        }, { key => 'unique_parent_component' });
    };
    if ($@) {
        $c->flash->{error_msg} = "Failed to add cost: $@";
    } else {
        $c->flash->{success_msg} = 'Cost entry added to BOM.';
    }
    $c->res->redirect($c->uri_for('/Inventory/bom', $parent_id));
}

sub bom_remove :Path('/Inventory/bom/remove') :Args(1) {
    my ($self, $c, $bom_id) = @_;
    my $schema   = $self->_schema($c);
    my $sitename = $self->_sitename($c);
    my $parent_id;
    my $from = $c->req->params->{from} || 'item';

    eval {
        my $bom = $schema->resultset('Accounting::InventoryItemBOM')->find($bom_id);
        if ($bom) {
            my $parent = $schema->resultset('Accounting::InventoryItem')->find($bom->parent_item_id);
            die "Access denied\n" unless $parent && $parent->sitename eq $sitename;
            $parent_id = $bom->parent_item_id;
            $bom->delete;
        }
    };
    if ($@) {
        $c->flash->{error_msg} = "Failed to remove component: $@";
    } else {
        $c->flash->{success_msg} = 'Component removed from BOM.';
    }
    if ($from eq 'bom') {
        $c->res->redirect($c->uri_for('/Inventory/bom', $parent_id || 0));
    } else {
        $c->res->redirect($c->uri_for('/Inventory/item/view', $parent_id || 0));
    }
}

sub bom_view :Path('/Inventory/bom') :Args(1) {
    my ($self, $c, $item_id) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'bom_view', "BOM view for item $item_id");

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my $item;
    eval {
        $item = $schema->resultset('Accounting::InventoryItem')->find(
            { id => $item_id },
            { prefetch => [
                'inventory_account', 'income_account', 'expense_account', 'returns_account',
                { 'bom_components' => 'component_item' },
            ]}
        );
    };
    if ($@ || !$item || $item->sitename ne $sitename) {
        my $actual = $item ? $item->sitename : 'none';
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'bom_view',
            "Item $item_id sitename mismatch or not found: requested=$sitename actual=$actual");
        $c->flash->{error_msg} = 'Item not found or wrong site (requested ' . $sitename . ', got ' . $actual . ')';
        $c->res->redirect($c->uri_for('/Inventory/items'));
        $c->detach;
    }
    unless ($item->is_assemblable) {
        $c->flash->{error_msg} = 'This item does not have a BOM (not marked as assemblable).';
        $c->res->redirect($c->uri_for('/Inventory/item/view', $item_id));
        $c->detach;
    }

    my @all_items;
    eval {
        @all_items = $schema->resultset('Accounting::InventoryItem')->search(
            { sitename => $sitename, status => 'active', id => { '!=' => $item_id } },
            { columns => ['id','name','sku','unit_of_measure','unit_cost'], order_by => 'name' }
        )->all;
    };

    my @assemblable_items;
    eval {
        @assemblable_items = $schema->resultset('Accounting::InventoryItem')->search(
            { sitename => $sitename, status => 'active', is_assemblable => 1 },
            { columns => ['id','name','sku'], order_by => 'name' }
        )->all;
    };

    my @printers;
    eval {
        @printers = $schema->resultset('Accounting::InventoryItem')->search(
            {
                'me.sitename' => $sitename,
                'me.status'   => 'active',
                -or => [
                    'me.category'    => { -like => '%printer%' },
                    'me.item_origin' => { -like => '%printer%' },
                    'me.name'        => { -like => '%printer%' },
                ],
            },
            { prefetch => 'equipment', order_by => 'me.name' }
        )->all;
    };

    my @filament_items;
    eval {
        @filament_items = $schema->resultset('Accounting::InventoryItem')->search(
            {
                'me.sitename' => $sitename,
                'me.status'   => 'active',
                -or => [
                    'me.category'    => { -like => '%filament%' },
                    'me.item_origin' => { -like => '%filament%' },
                    'me.name'        => { -like => '%filament%' },
                ],
            },
            { columns => ['id','name','sku','unit_cost'], order_by => 'me.name' }
        )->all;
    };

    my @all_items_for_dropdown;
    eval {
        @all_items_for_dropdown = $schema->resultset('Accounting::InventoryItem')->search(
            { sitename => $sitename, status => 'active', id => { '!=' => $item_id } },
            { columns => ['id','name','sku','unit_of_measure','unit_cost'], order_by => 'name' }
        )->all;
    };

    # Categorize all items by item_origin for grouped dropdowns
    my %items_by_origin;
    for my $ci (@all_items_for_dropdown) {
        my $origin = $ci->item_origin || 'purchased';
        push @{$items_by_origin{$origin}}, $ci;
    }
    my @sorted_origins = sort keys %items_by_origin;

    # Categorize existing BOM components by item_origin
    my %components_by_origin;
    my @all_bom_rows = $item->bom_components->all;
    for my $comp (@all_bom_rows) {
        my $ci = $comp->component_item;
        next unless $ci;
        my $origin = $ci->item_origin || 'purchased';
        push @{$components_by_origin{$origin}}, $comp;
    }
    my @sorted_comp_origins = sort keys %components_by_origin;

    # Build flat bom_rows list for backward compatibility
    my @bom_rows_sorted;
    for my $origin (@sorted_comp_origins) {
        push @bom_rows_sorted, @{$components_by_origin{$origin}};
    }
    my $bom_rows = \@bom_rows_sorted;

    my $assembled_cost = 0;
    for my $comp ($item->bom_components->all) {
        my $ci = $comp->component_item;
        next unless $ci && $ci->unit_cost;
        my $eff_qty = $comp->quantity * (1 + ($comp->scrap_factor || 0));
        $assembled_cost += $ci->unit_cost * $eff_qty unless $comp->is_optional;
    }

    $c->stash(
        item              => $item,
        all_items         => \@all_items,
        assemblable_items => \@assemblable_items,
        printers          => \@printers,
        filament_items    => \@filament_items,
        assembled_cost    => sprintf('%.2f', $assembled_cost),
        items_by_origin   => \%items_by_origin,
        sorted_origins    => \@sorted_origins,
        components_by_origin => \%components_by_origin,
        sorted_comp_origins => \@sorted_comp_origins,
        bom_rows          => $bom_rows,
        all_items         => \@all_items_for_dropdown,
        sitename          => $sitename,
        template          => 'Inventory/bom/view.tt',
    );
}

sub bom_edit_line :Path('/Inventory/bom/edit') :Args(1) {
    my ($self, $c, $bom_id) = @_;
    my $schema   = $self->_schema($c);
    my $sitename = $self->_sitename($c);
    my $params   = $c->req->body_parameters;
    my $parent_id;

    eval {
        my $bom = $schema->resultset('Accounting::InventoryItemBOM')->find($bom_id);
        die "BOM line not found\n" unless $bom;
        my $parent = $schema->resultset('Accounting::InventoryItem')->find($bom->parent_item_id);
        die "Access denied\n" unless $parent && $parent->sitename eq $sitename;
        $parent_id = $bom->parent_item_id;

        $bom->update({
            quantity     => $params->{quantity}     || $bom->quantity,
            unit         => $params->{unit}         || $bom->unit,
            is_optional  => $params->{is_optional}  ? 1 : 0,
            scrap_factor => defined $params->{scrap_factor} ? $params->{scrap_factor} / 100 : $bom->scrap_factor,
            sort_order   => $params->{sort_order}   // $bom->sort_order,
            notes        => $params->{notes}        // $bom->notes,
        });
    };
    if ($@) {
        $c->flash->{error_msg} = "Failed to update BOM line: $@";
    } else {
        $c->flash->{success_msg} = 'BOM line updated.';
    }
    $c->res->redirect($c->uri_for('/Inventory/bom', $parent_id || 0));
}

sub bom_list :Path('/Inventory/bom/list') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'bom_list', 'Listing assemblable items');

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my @assemblable;
    eval {
        @assemblable = $schema->resultset('Accounting::InventoryItem')->search(
            { 'me.sitename' => $sitename, 'me.is_assemblable' => 1, 'me.status' => 'active' },
            {
                prefetch => { 'bom_components' => 'component_item' },
                order_by => 'me.name',
            }
        )->all;
    };
    push @{$c->stash->{debug_errors}}, "Error loading assemblable items: $@" if $@;

    $c->stash(
        assemblable_items => \@assemblable,
        sitename          => $sitename,
        template          => 'Inventory/bom/list.tt',
    );
}

# -------------------------------------------------------------------------
# Suppliers
# -------------------------------------------------------------------------

sub suppliers :Path('/Inventory/suppliers') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'suppliers', 'Listing suppliers');

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);
    my $status   = $c->req->params->{status} || 'active';

    my %search = (sitename => $sitename);
    $search{status} = $status if $status && $status ne 'all';

    my @suppliers;
    eval {
        @suppliers = $schema->resultset('Accounting::InventorySupplier')->search(
            \%search,
            { order_by => 'name' }
        );
    };
    push @{$c->stash->{debug_errors}}, "Error loading suppliers: $@" if $@;

    $c->stash(
        suppliers => \@suppliers,
        sitename  => $sitename,
        status    => $status,
        template  => 'Inventory/suppliers/list.tt',
    );
}

sub supplier_add :Path('/Inventory/supplier/add') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'supplier_add', 'Add supplier form');

    my $sitename = $self->_sitename($c);

    if ($c->req->method eq 'POST') {
        my $params = $c->req->body_parameters;
        my $schema = $self->_schema($c);
        my $now    = $self->_now();

        eval {
            $schema->resultset('Accounting::InventorySupplier')->create({
                sitename       => $sitename,
                name           => $params->{name},
                contact_name   => $params->{contact_name},
                email          => $params->{email},
                phone          => $params->{phone},
                address        => $params->{address},
                website        => $params->{website},
                lead_time_days => $params->{lead_time_days} || 0,
                status         => $params->{status} || 'active',
                notes          => $params->{notes},
                created_by     => $c->session->{username} || 'system',
                created_at     => $now,
                updated_at     => $now,
            });
        };
        if ($@) {
            $c->stash->{error_msg} = "Failed to create supplier: $@";
        } else {
            $c->flash->{success_msg} = 'Supplier created successfully';
            if ($c->req->params->{popup}) {
                $c->res->redirect($c->uri_for('/Inventory/supplier/add', { popup => 1, done => 1 }));
            } else {
                $c->res->redirect($c->uri_for('/Inventory/suppliers'));
            }
            return;
        }
    }

    $c->stash(
        sitename  => $sitename,
        is_popup  => $c->req->params->{popup} ? 1 : 0,
        template  => 'Inventory/suppliers/add.tt',
    );
}

sub supplier_edit :Path('/Inventory/supplier/edit') :Args(1) {
    my ($self, $c, $id) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'supplier_edit', "Edit supplier $id");

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my $supplier;
    eval { $supplier = $schema->resultset('Accounting::InventorySupplier')->find({ id => $id, sitename => $sitename }) };
    if ($@ || !$supplier) {
        $c->stash->{error_msg} = 'Supplier not found';
        $c->res->redirect($c->uri_for('/Inventory/suppliers'));
        return;
    }

    if ($c->req->method eq 'POST') {
        my $params = $c->req->body_parameters;
        eval {
            $supplier->update({
                name           => $params->{name},
                contact_name   => $params->{contact_name},
                email          => $params->{email},
                phone          => $params->{phone},
                address        => $params->{address},
                website        => $params->{website},
                lead_time_days => $params->{lead_time_days} || 0,
                status         => $params->{status} || 'active',
                notes          => $params->{notes},
                updated_at     => $self->_now(),
            });
        };
        if ($@) {
            $c->stash->{error_msg} = "Failed to update supplier: $@";
        } else {
            $c->flash->{success_msg} = 'Supplier updated successfully';
            $c->res->redirect($c->uri_for('/Inventory/suppliers'));
            return;
        }
    }

    $c->stash(
        supplier => $supplier,
        sitename => $sitename,
        template => 'Inventory/suppliers/edit.tt',
    );
}

sub supplier_delete :Path('/Inventory/supplier/delete') :Args(1) {
    my ($self, $c, $id) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'supplier_delete', "Delete supplier $id");

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);
    eval {
        my $supplier = $schema->resultset('Accounting::InventorySupplier')->find({ id => $id, sitename => $sitename });
        $supplier->update({ status => 'inactive', updated_at => $self->_now() }) if $supplier;
    };
    if ($@) {
        $c->flash->{error_msg} = "Failed to deactivate supplier: $@";
    } else {
        $c->flash->{success_msg} = 'Supplier deactivated';
    }
    $c->res->redirect($c->uri_for('/Inventory/suppliers'));
}

sub supplier_view :Path('/Inventory/supplier/view') :Args(1) {
    my ($self, $c, $id) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'supplier_view', "View supplier $id");

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my $supplier;
    eval {
        $supplier = $schema->resultset('Accounting::InventorySupplier')->find(
            { id => $id, sitename => $sitename },
            { prefetch => { 'item_suppliers' => 'item' } }
        );
    };
    if ($@ || !$supplier) {
        $c->flash->{error_msg} = 'Supplier not found';
        $c->res->redirect($c->uri_for('/Inventory/suppliers'));
        return;
    }

    $c->stash(
        supplier => $supplier,
        sitename => $sitename,
        template => 'Inventory/suppliers/view.tt',
    );
}

sub item_supplier_add :Path('/Inventory/item_supplier/add') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'item_supplier_add', 'Add item-supplier link');

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);
    my $params   = $c->req->body_parameters;
    my $item_id  = $params->{item_id};

    eval {
        my $existing = $schema->resultset('Accounting::InventoryItemSupplier')->find({
            item_id     => $item_id,
            supplier_id => $params->{supplier_id},
        });
        if ($existing) {
            $existing->update({
                supplier_sku => $params->{supplier_sku} || undef,
                unit_cost    => $params->{unit_cost}    || undef,
                notes        => $params->{notes}        || undef,
            });
        } else {
            $schema->resultset('Accounting::InventoryItemSupplier')->create({
                item_id      => $item_id,
                supplier_id  => $params->{supplier_id},
                supplier_sku => $params->{supplier_sku} || undef,
                unit_cost    => $params->{unit_cost}    || undef,
                is_preferred => $params->{is_preferred} ? 1 : 0,
                notes        => $params->{notes}        || undef,
            });
        }
        if ($params->{is_preferred} && $params->{is_preferred} eq '1') {
            $schema->resultset('Accounting::InventoryItemSupplier')->search({
                item_id    => $item_id,
                supplier_id => { '!=' => $params->{supplier_id} },
            })->update({ is_preferred => 0 });
        }
    };
    if ($@) {
        $c->flash->{error_msg} = "Failed to link supplier: $@";
    } else {
        $c->flash->{success_msg} = 'Supplier linked successfully';
    }
    $c->res->redirect($c->uri_for('/Inventory/item/view', $item_id));
}

sub item_supplier_remove :Path('/Inventory/item_supplier/remove') :Args(1) {
    my ($self, $c, $id) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'item_supplier_remove', "Remove item-supplier $id");

    my $schema  = $self->_schema($c);
    my $item_id;
    eval {
        my $link = $schema->resultset('Accounting::InventoryItemSupplier')->find($id);
        if ($link) {
            $item_id = $link->item_id;
            $link->delete;
        }
    };
    if ($@) {
        $c->flash->{error_msg} = "Failed to remove supplier link: $@";
    } else {
        $c->flash->{success_msg} = 'Supplier link removed';
    }
    $c->res->redirect($c->uri_for('/Inventory/item/view', $item_id || 0));
}

sub item_supplier_set_preferred :Path('/Inventory/item_supplier/preferred') :Args(1) {
    my ($self, $c, $id) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'item_supplier_set_preferred', "Set preferred supplier $id");

    my $schema  = $self->_schema($c);
    my $item_id;
    eval {
        my $link = $schema->resultset('Accounting::InventoryItemSupplier')->find($id);
        if ($link) {
            $item_id = $link->item_id;
            $schema->resultset('Accounting::InventoryItemSupplier')->search({ item_id => $item_id })->update({ is_preferred => 0 });
            $link->update({ is_preferred => 1 });
        }
    };
    if ($@) {
        $c->flash->{error_msg} = "Failed to set preferred supplier: $@";
    } else {
        $c->flash->{success_msg} = 'Preferred supplier updated';
    }
    $c->res->redirect($c->uri_for('/Inventory/item/view', $item_id || 0));
}

# -------------------------------------------------------------------------
# Locations
# -------------------------------------------------------------------------

sub locations :Path('/Inventory/locations') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'locations', 'Listing locations');

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);
    my $status   = $c->req->params->{status} || 'active';

    my %search = (sitename => $sitename);
    $search{status} = $status if $status && $status ne 'all';

    my @locations;
    eval {
        @locations = $schema->resultset('Accounting::InventoryLocation')->search(
            \%search,
            { order_by => 'name' }
        );
    };
    push @{$c->stash->{debug_errors}}, "Error loading locations: $@" if $@;

    $c->stash(
        locations => \@locations,
        sitename  => $sitename,
        status    => $status,
        template  => 'Inventory/locations/list.tt',
    );
}

sub location_add :Path('/Inventory/location/add') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'location_add', 'Add location form');

    my $sitename = $self->_sitename($c);

    if ($c->req->method eq 'POST') {
        my $params = $c->req->body_parameters;
        my $schema = $self->_schema($c);
        my $now    = $self->_now();

        eval {
            $schema->resultset('Accounting::InventoryLocation')->create({
                sitename      => $sitename,
                name          => $params->{name},
                description   => $params->{description},
                location_type => $params->{location_type} || 'warehouse',
                address       => $params->{address},
                status        => $params->{status} || 'active',
                notes         => $params->{notes},
                created_by    => $c->session->{username} || 'system',
                created_at    => $now,
                updated_at    => $now,
            });
        };
        if ($@) {
            $c->stash->{error_msg} = "Failed to create location: $@";
        } else {
            $c->flash->{success_msg} = 'Location created successfully';
            if ($c->req->params->{popup}) {
                $c->res->redirect($c->uri_for('/Inventory/location/add', { popup => 1, done => 1 }));
            } else {
                $c->res->redirect($c->uri_for('/Inventory/locations'));
            }
            return;
        }
    }

    $c->stash(
        sitename => $sitename,
        is_popup => $c->req->params->{popup} ? 1 : 0,
        template => 'Inventory/locations/add.tt',
    );
}

sub location_edit :Path('/Inventory/location/edit') :Args(1) {
    my ($self, $c, $id) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'location_edit', "Edit location $id");

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my $location;
    eval { $location = $schema->resultset('Accounting::InventoryLocation')->find({ id => $id, sitename => $sitename }) };
    if ($@ || !$location) {
        $c->stash->{error_msg} = 'Location not found';
        $c->res->redirect($c->uri_for('/Inventory/locations'));
        return;
    }

    if ($c->req->method eq 'POST') {
        my $params = $c->req->body_parameters;
        eval {
            $location->update({
                name          => $params->{name},
                description   => $params->{description},
                location_type => $params->{location_type} || 'warehouse',
                address       => $params->{address},
                status        => $params->{status} || 'active',
                notes         => $params->{notes},
                updated_at    => $self->_now(),
            });
        };
        if ($@) {
            $c->stash->{error_msg} = "Failed to update location: $@";
        } else {
            $c->flash->{success_msg} = 'Location updated successfully';
            $c->res->redirect($c->uri_for('/Inventory/locations'));
            return;
        }
    }

    $c->stash(
        location => $location,
        sitename => $sitename,
        template => 'Inventory/locations/edit.tt',
    );
}

# -------------------------------------------------------------------------
# Stock Adjustments
# -------------------------------------------------------------------------

sub stock_receive :Path('/Inventory/stock/receive') :Args(0) {
    my ($self, $c) = @_;
    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my (@items, @suppliers, @coa_accounts);
    eval { @items     = $schema->resultset('Accounting::InventoryItem')->search(
        { sitename => $sitename, status => 'active' }, { order_by => 'name' })->all };
    eval { @suppliers = $schema->resultset('Accounting::InventorySupplier')->search(
        { sitename => $sitename }, { order_by => 'name' })->all };
    eval { @coa_accounts = $schema->resultset('Accounting::CoaAccount')->search(
        [
            { sitename => $sitename, obsolete => 0 },
            { sitename => undef,     obsolete => 0 },
            { sitename => '',        obsolete => 0 },
        ],
        { order_by => 'accno', distinct => 1 }
    )->all };

    if ($c->req->method eq 'POST') {
        my $params      = $c->req->body_parameters;
        my $supplier_id = $params->{supplier_id};
        my $inv_number  = $params->{invoice_number} || ('RCV-' . time());
        my $inv_date    = $params->{invoice_date}   || substr($self->_now(), 0, 10);
        my $due_date    = $params->{due_date}        || '';
        my $ap_id       = $params->{ap_account_id};
        my $notes       = $params->{notes}           || '';

        unless ($supplier_id) {
            $c->stash->{error_msg} = 'Please select a supplier.';
            $c->stash(items => \@items, suppliers => \@suppliers,
                coa_accounts => \@coa_accounts, sitename => $sitename,
                params => $params, template => 'Inventory/stock/receive.tt');
            return;
        }

        my (@lines_data);
        for my $item (@items) {
            my $qty  = $params->{'qty_'  . $item->id} || 0;
            my $cost = $params->{'cost_' . $item->id} || 0;
            next unless $qty > 0;
            push @lines_data, {
                item_id     => $item->id,
                item_name   => $item->name,
                sku         => $item->sku,
                quantity    => $qty,
                unit_cost   => $cost,
                line_total  => $qty * $cost,
                account_id  => $item->expense_accno_id || undef,
                description => 'Received: ' . $item->name,
            };
        }

        unless (@lines_data) {
            $c->stash->{error_msg} = 'No items entered. Add at least one quantity.';
            $c->stash(items => \@items, suppliers => \@suppliers,
                coa_accounts => \@coa_accounts, sitename => $sitename,
                params => $params, template => 'Inventory/stock/receive.tt');
            return;
        }

        my $total = 0;
        $total += $_->{line_total} for @lines_data;

        eval {
            $schema->txn_do(sub {
                my $invoice = $schema->resultset('Accounting::InventorySupplierInvoice')->create({
                    sitename       => $sitename,
                    supplier_id    => $supplier_id,
                    invoice_number => $inv_number,
                    invoice_date   => $inv_date,
                    ($due_date ? (due_date => $due_date) : ()),
                    total_amount   => $total,
                    status         => 'draft',
                    ($ap_id ? (ap_account_id => $ap_id) : ()),
                    notes          => $notes,
                    created_by     => $c->session->{username} || 'system',
                    created_at     => $self->_now(),
                    updated_at     => $self->_now(),
                });

                for my $ln (@lines_data) {
                    $schema->resultset('Accounting::InventorySupplierInvoiceLine')->create({
                        invoice_id  => $invoice->id,
                        item_id     => $ln->{item_id},
                        description => $ln->{description},
                        quantity    => $ln->{quantity},
                        unit_cost   => $ln->{unit_cost},
                        line_total  => $ln->{line_total},
                        ($ln->{account_id} ? (account_id => $ln->{account_id}) : ()),
                    });

                    # Also update item unit_cost if currently blank
                    if ($ln->{unit_cost} > 0) {
                        my $it = $schema->resultset('Accounting::InventoryItem')->find($ln->{item_id});
                        if ($it && !($it->unit_cost && $it->unit_cost > 0)) {
                            $it->update({ unit_cost => $ln->{unit_cost}, updated_at => $self->_now() });
                        }
                    }
                }

                $c->flash->{success_msg} = "Draft receiving invoice #$inv_number created with "
                    . scalar(@lines_data) . " line(s) totalling \$$total. Review and post to update stock.";
                $c->res->redirect($c->uri_for('/Inventory/invoice/view', $invoice->id));
            });
        };
        if ($@) {
            $c->stash->{error_msg} = "Failed to create receiving invoice: $@";
            $c->stash(items => \@items, suppliers => \@suppliers,
                coa_accounts => \@coa_accounts, sitename => $sitename,
                params => $params, template => 'Inventory/stock/receive.tt');
            return;
        }
        return;
    }

    $c->stash(
        items        => \@items,
        suppliers    => \@suppliers,
        coa_accounts => \@coa_accounts,
        sitename     => $sitename,
        inv_date     => substr($self->_now(), 0, 10),
        template     => 'Inventory/stock/receive.tt',
    );
}

sub stock_adjust :Path('/Inventory/stock/adjust') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'stock_adjust', 'Stock adjustment');

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my (@items, @locations);
    eval {
        @items     = $schema->resultset('Accounting::InventoryItem')->search({ sitename => $sitename, status => 'active' }, { order_by => 'name' });
        @locations = $schema->resultset('Accounting::InventoryLocation')->search({ sitename => $sitename, status => 'active' }, { order_by => 'name' });
    };

    if ($c->req->method eq 'POST') {
        my $params   = $c->req->body_parameters;
        my $item_id  = $params->{item_id};
        my $loc_id   = $params->{location_id};
        my $qty      = $params->{quantity};
        my $type     = $params->{transaction_type};
        my $now      = $self->_now();
        my $today    = substr($now, 0, 10);

        eval {
            $schema->txn_do(sub {
                my $stock = $schema->resultset('Accounting::InventoryStockLevel')->find_or_create(
                    { item_id => $item_id, location_id => $loc_id },
                    { default => { quantity_on_hand => 0, quantity_reserved => 0, quantity_on_order => 0 } }
                );

                my $new_qty = $stock->quantity_on_hand;
                if ($type eq 'receive' || $type eq 'adjust_up' || $type eq 'produce' || $type eq 'harvest') {
                    $new_qty += $qty;
                } elsif ($type eq 'issue' || $type eq 'adjust_down' || $type eq 'consume' || $type eq 'forage') {
                    $new_qty -= $qty;
                } else {
                    $new_qty += $qty;
                }

                $stock->update({ quantity_on_hand => $new_qty, updated_at => $now });

                # Update item unit_cost if provided and item cost is blank
                my $item_rec = $schema->resultset('Accounting::InventoryItem')->find($item_id);
                if ($item_rec && $params->{unit_cost} && $params->{unit_cost} > 0) {
                    $item_rec->update({ unit_cost => $params->{unit_cost}, updated_at => $now })
                        unless $item_rec->unit_cost && $item_rec->unit_cost > 0;
                }

                # Generate GL entry if item has COA accounts linked
                my $gl_entry_id;
                if ($item_rec && ($item_rec->inventory_accno_id || $item_rec->expense_accno_id)) {
                    my $unit_cost  = $params->{unit_cost} || $item_rec->unit_cost || 0;
                    my $value      = $qty * $unit_cost;
                    my $ref        = 'INV-' . $item_id . '-' . time();
                    my $gl = $schema->resultset('Accounting::GlEntry')->create({
                        reference   => $ref,
                        description => ucfirst($type) . ': ' . ($item_rec->name || "Item $item_id") . " x$qty",
                        entry_type  => 'inventory',
                        post_date   => $today,
                        approved    => 1,
                        currency    => 'CAD',
                        sitename    => $sitename,
                        entered_by  => $c->session->{user_id} || undef,
                    });
                    $gl_entry_id = $gl->id;

                    if ($value != 0) {
                        my ($dr_acct, $cr_acct);
                        if ($type eq 'receive' || $type eq 'adjust_up' || $type eq 'produce' || $type eq 'harvest') {
                            $dr_acct = $item_rec->inventory_accno_id;
                            $cr_acct = $item_rec->expense_accno_id || $item_rec->inventory_accno_id;
                        } else {
                            $dr_acct = $item_rec->expense_accno_id || $item_rec->inventory_accno_id;
                            $cr_acct = $item_rec->inventory_accno_id;
                        }
                        if ($dr_acct) {
                            $schema->resultset('Accounting::GlEntryLine')->create({
                                gl_entry_id => $gl_entry_id,
                                account_id  => $dr_acct,
                                amount      => $value,
                                memo        => ucfirst($type) . " $qty units",
                                sort_order  => 1,
                            });
                        }
                        if ($cr_acct && $cr_acct != ($dr_acct || 0)) {
                            $schema->resultset('Accounting::GlEntryLine')->create({
                                gl_entry_id => $gl_entry_id,
                                account_id  => $cr_acct,
                                amount      => -$value,
                                memo        => ucfirst($type) . " $qty units",
                                sort_order  => 2,
                            });
                        }
                    }
                }

                $schema->resultset('Accounting::InventoryTransaction')->create({
                    item_id          => $item_id,
                    location_id      => $loc_id,
                    transaction_type => $type,
                    quantity         => $qty,
                    unit_cost        => $params->{unit_cost} || undef,
                    reference_number => $params->{reference_number},
                    todo_id          => $params->{todo_id} || undef,
                    sitename         => $sitename,
                    notes            => $params->{notes},
                    performed_by     => $c->session->{username} || 'system',
                    transaction_date => $now,
                    created_at       => $now,
                });
            });
        };
        if ($@) {
            $c->stash->{error_msg} = "Stock adjustment failed: $@";
        } else {
            $c->flash->{success_msg} = 'Stock adjustment recorded';
            my $redirect = $c->req->body_parameters->{redirect_to}
                        || $c->req->params->{redirect_to}
                        || '/Inventory/items';
            $c->res->redirect($redirect);
            return;
        }
    }

    $c->stash(
        items     => \@items,
        locations => \@locations,
        sitename  => $sitename,
        template  => 'Inventory/stock/adjust.tt',
    );
}

# -------------------------------------------------------------------------
# Stock Levels — per-item/per-location view
# -------------------------------------------------------------------------

sub stock_levels :Path('/Inventory/stock/levels') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'stock_levels', 'Viewing stock levels');

    my $sitename   = $self->_sitename($c);
    my $schema     = $self->_schema($c);
    my $low_only   = $c->req->params->{low_only} || 0;
    my $item_id    = $c->req->params->{item_id}  || '';
    my $location_id = $c->req->params->{location_id} || '';
    my $category   = $c->req->params->{category} || '';

    # Origins/categories that are never purchase-ordered (cost centres, printed
    # parts, capital equipment/printers). Used to flag rows as non-orderable so
    # the group "Order by supplier" action skips them.
    my %skip_origin = map { $_ => 1 } qw(overhead cost 3d_printed);
    my %skip_cat    = map { $_ => 1 } qw(Equipment 3d_printer);

    my (@stock_rows, @items, @locations, @categories);
    eval {
        my %item_search = (sitename => $sitename, status => 'active');
        $item_search{id} = $item_id if $item_id;
        $item_search{category} = $category if $category;

        @items     = $schema->resultset('Accounting::InventoryItem')->search(\%item_search, { order_by => 'name' })->all;
        @locations = $schema->resultset('Accounting::InventoryLocation')->search({ sitename => $sitename, status => 'active' }, { order_by => 'name' })->all;
        @categories = $schema->resultset('Accounting::InventoryItem')->search(
            { sitename => $sitename, status => 'active', category => { '!=' => undef } },
            { columns => ['category'], distinct => 1, order_by => 'category' }
        )->get_column('category')->all;

        for my $item (@items) {
            my %sl_search = (item_id => $item->id);
            $sl_search{location_id} = $location_id if $location_id;

            my $is_orderable = (!$skip_origin{ lc($item->item_origin||'') }) && (!$skip_cat{ $item->category||'' });

            my @sls = $schema->resultset('Accounting::InventoryStockLevel')->search(
                \%sl_search,
                { prefetch => 'location', order_by => 'location.name' }
            )->all;

            if (@sls) {
                for my $sl (@sls) {
                    my $reorder = defined $item->reorder_point ? $item->reorder_point : 0;
                    my $is_low  = ($reorder > 0 && $sl->quantity_on_hand <= $reorder) ? 1 : 0;
                    next if $low_only && !$is_low;
                    push @stock_rows, {
                        sl           => $sl,
                        item         => $item,
                        location     => $sl->location,
                        is_low       => $is_low,
                        is_orderable => $is_orderable,
                    };
                }
            } else {
                # Item has no stock_level rows: it has never been received.
                # In low_only view this is "missing stock" and must be shown so
                # unstocked items are visible (they are genuinely short). In the
                # full view they still appear, but only flagged low if a reorder
                # point is set.
                my $reorder    = defined $item->reorder_point ? $item->reorder_point : 0;
                my $is_missing = 1;
                my $is_low     = ($reorder > 0 || $low_only) ? 1 : 0;
                next if $low_only && !$is_low;
                push @stock_rows, {
                    sl           => undef,
                    item         => $item,
                    location     => undef,
                    is_low       => $is_low,
                    is_missing   => $is_missing,
                    is_orderable => $is_orderable,
                };
            }
        }
    };
    push @{$c->stash->{debug_errors}}, "Error loading stock levels: $@" if $@;

    $c->stash(
        stock_rows  => \@stock_rows,
        items       => \@items,
        locations   => \@locations,
        categories  => \@categories,
        category    => $category,
        low_only    => $low_only,
        item_id     => $item_id,
        location_id => $location_id,
        sitename    => $sitename,
        template    => 'Inventory/stock/levels.tt',
    );
}

# -------------------------------------------------------------------------
# Transaction Log
# -------------------------------------------------------------------------

sub stock_transactions :Path('/Inventory/stock/transactions') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'stock_transactions', 'Viewing transaction log');

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);
    my $params   = $c->req->params;
    my $item_id  = $params->{item_id}          || '';
    my $tx_type  = $params->{transaction_type} || '';
    my $date_from = $params->{date_from}       || '';
    my $date_to   = $params->{date_to}         || '';
    my $page      = $params->{page}            || 1;
    my $per_page  = 50;

    my (@transactions, @items, $total_count);
    eval {
        @items = $schema->resultset('Accounting::InventoryItem')->search({ sitename => $sitename, status => 'active' }, { order_by => 'name' });

        my %search = (sitename => $sitename);
        $search{item_id}          = $item_id if $item_id;
        $search{transaction_type} = $tx_type if $tx_type;
        $search{transaction_date} = { '>=' => $date_from . ' 00:00:00' } if $date_from;
        if ($date_to) {
            if ($search{transaction_date}) {
                $search{transaction_date} = { '>=' => $date_from . ' 00:00:00', '<=' => $date_to . ' 23:59:59' };
            } else {
                $search{transaction_date} = { '<=' => $date_to . ' 23:59:59' };
            }
        }

        $total_count = $schema->resultset('Accounting::InventoryTransaction')->search(\%search)->count;

        @transactions = $schema->resultset('Accounting::InventoryTransaction')->search(
            \%search,
            {
                prefetch => ['item', 'location'],
                order_by => { -desc => 'transaction_date' },
                rows     => $per_page,
                page     => $page,
            }
        );
    };
    push @{$c->stash->{debug_errors}}, "Error loading transactions: $@" if $@;

    my $total_pages = $total_count ? int(($total_count + $per_page - 1) / $per_page) : 1;

    $c->stash(
        transactions => \@transactions,
        items        => \@items,
        item_id      => $item_id,
        tx_type      => $tx_type,
        date_from    => $date_from,
        date_to      => $date_to,
        page         => $page,
        per_page     => $per_page,
        total_count  => $total_count,
        total_pages  => $total_pages,
        sitename     => $sitename,
        template     => 'Inventory/stock/transactions.tt',
    );
}

# -------------------------------------------------------------------------
# Physical Inventory Count (stock-take) sheet
# -------------------------------------------------------------------------
# GET /Inventory/count — filtered list of items (by SiteName + category) with
# their current system stock (grams). User enters Found qty + picks unit
# (g/kg/each). Save = persist draft; Submit = apply difference to stock.
# Duplicate location rows are merged (summed) on read and rewritten as one on submit.

my %UNIT_TO_G = ( g => 1, kg => 1000, each => 1000 );  # filament each = 1kg spool

sub inventory_count :Path('/Inventory/count') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'inventory_count', 'Physical count sheet');

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);
    my $category = $c->req->params->{category} || '';

    my (@items, @categories, $draft);
    eval {
        my %search = ("me.sitename" => $sitename, "me.status" => 'active');
        $search{"me.category"} = $category if $category;
        @items = $schema->resultset('Accounting::InventoryItem')->search(
            \%search, { prefetch => 'stock_levels', order_by => ['me.category', 'me.name'] }
        )->all;

        @categories = $schema->resultset('Accounting::InventoryItem')->search(
            { sitename => $sitename, status => 'active', category => { '!=' => undef } },
            { columns => ['category'], distinct => 1, order_by => 'category' }
        )->get_column('category')->all;

        # Resume an existing draft for this site+category+user if present.
        my $sess = $schema->resultset('Accounting::InventoryCountSession')->search(
            { sitename => $sitename, category => ($category || undef), status => 'draft',
              created_by => $c->session->{username} },
            { order_by => { -desc => 'updated_at' } }
        )->first;
        if ($sess) {
            $draft = eval { JSON::decode_json($sess->rows_json) } if $sess->rows_json;
        }
    };
    push @{$c->stash->{debug_errors}}, "Error loading count sheet: $@" if $@;

    # Build rows: merge duplicate stock_levels rows per location.
    my @rows;
    for my $item (@items) {
        my %loc_qty;
        for my $sl ($item->stock_levels->all) {
            my $ln = $sl->location_id || 0;
            $loc_qty{$ln} += $sl->quantity_on_hand || 0;
        }
        my @locs = keys %loc_qty;
        @locs = (0) unless @locs;   # unlocated stock
        for my $loc (@locs) {
            my $sys_g = $loc_qty{$loc} || 0;
            my $found = $draft->{ $item->id . '_' . $loc } if $draft;
            push @rows, {
                item_id      => $item->id,
                sku          => $item->sku,
                name         => $item->name,
                barcode      => $item->barcode,
                barcode_type => $item->barcode_type,
                category     => $item->category,
                unit_of_measure => $item->unit_of_measure,
                location_id  => $loc,
                sys_g        => $sys_g,
                found_qty    => $found->{qty},
                found_unit   => $found->{unit} || 'g',
                note         => $found->{note},
            };
        }
    }

    $c->stash(
        rows       => \@rows,
        categories => \@categories,
        category   => $category,
        sitename   => $sitename,
        has_draft  => ($draft ? 1 : 0),
        template   => 'Inventory/count.tt',
    );
}

sub count_save :Path('/Inventory/count/save') :Args(0) {
    my ($self, $c) = @_;
    return _count_persist($self, $c, 'draft');
}

sub count_submit :Path('/Inventory/count/submit') :Args(0) {
    my ($self, $c) = @_;
    return _count_persist($self, $c, 'submitted');
}

sub _count_persist {
    my ($self, $c, $mode) = @_;
    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);
    my $params   = $c->req->body_parameters;
    my $category = $params->{category} || '';

    my %rows;
    for my $k (keys %$params) {
        next unless $k =~ /^found_(\d+)_(\d+)$/;
        my ($item_id, $loc) = ($1, $2);
        my $qty  = $params->{"found_$item_id\_$loc"}  || 0;
        my $unit = $params->{"unit_$item_id\_$loc"}    || 'g';
        my $note = $params->{"note_$item_id\_$loc"}     || '';
        next unless $qty ne '';
        $rows{"$item_id\_$loc"} = { item_id => $item_id, loc => $loc, qty => $qty, unit => $unit, note => $note };
    }

    my $err;
    eval {
        $schema->txn_do(sub {
            for my $key (keys %rows) {
                my $r = $rows{$key};
                my $factor = $UNIT_TO_G{ $r->{unit} } // 1;
                my $found_g = ($r->{qty} + 0) * $factor;
                my $loc_id  = $r->{loc} ? $r->{loc} : undef;

                # Merge any duplicate stock_level rows for this (item,location).
                my @existing = $schema->resultset('Accounting::InventoryStockLevel')->search(
                    { item_id => $r->{item_id}, location_id => ($loc_id // 0) }
                )->all;
                my $sys_g = 0;
                $sys_g += ($_->quantity_on_hand || 0) for @existing;
                for my $e (@existing) { $e->delete; }

                my $sl = $schema->resultset('Accounting::InventoryStockLevel')->create({
                    item_id          => $r->{item_id},
                    location_id      => ($loc_id // 0),
                    quantity_on_hand  => $found_g,
                    quantity_reserved => 0,
                    quantity_on_order => 0,
                    last_count_date  => substr($self->_now(), 0, 10),
                });
                my $delta = $found_g - $sys_g;
                if ($delta != 0) {
                    $schema->resultset('Accounting::InventoryTransaction')->create({
                        item_id          => $r->{item_id},
                        location_id      => ($loc_id // undef),
                        transaction_type => 'physical_count',
                        quantity         => $delta,
                        unit_cost        => undef,
                        reference_number => 'Physical count ' . ($mode eq 'submitted' ? 'submit' : 'draft'),
                        sitename         => $sitename,
                        notes            => $r->{note},
                        performed_by     => $c->session->{username} || 'system',
                        transaction_date => $self->_now(),
                        created_at       => $self->_now(),
                    });
                }
            }
        });
    };
    if ($@) {
        $err = $@;
    }

    # Persist draft row (or mark submitted).
    my $json = eval { JSON::encode_json(\%rows) };
    eval {
        my $sess = $schema->resultset('Accounting::InventoryCountSession')->search(
            { sitename => $sitename, category => ($category || undef), status => 'draft',
              created_by => $c->session->{username} },
            { order_by => { -desc => 'updated_at' } }
        )->first;
        $sess ||= $schema->resultset('Accounting::InventoryCountSession')->create({
            sitename   => $sitename,
            category   => ($category || undef),
            created_by => $c->session->{username},
            status     => 'draft',
        });
        $sess->update({ rows_json => $json, status => $mode, updated_at => $self->_now() });
    };

    if ($err) {
        $c->flash->{error_msg} = "Count failed: $err";
    } else {
        $c->flash->{success_msg} = $mode eq 'submitted'
            ? 'Physical count applied — stock updated to counted values.'
            : 'Count draft saved. You can resume it later.';
    }
    $c->res->redirect($c->uri_for('/Inventory/count', { category => $category }));
}

# -------------------------------------------------------------------------
# Supplier Purchase Orders (stock -> PO flow)
# -------------------------------------------------------------------------
# Clean path from stock sheet / low stock to grouped supplier PO creation.
# Uses Util::Inventory::Purchasing for logic (easy to share with API/BOM).
# Send methods (online/email/mail/phone) recorded in notes for now (no new cols).
# Tables: InventoryPurchaseOrder + Line (apply via schema-compare if missing).
# Designed with DBIC so portable to Postgres later.

sub purchase :Path('/Inventory/purchase') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'purchase', 'Showing items needing order by supplier');

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my $util = Comserv::Util::Inventory::Purchasing->new;
    my $res  = $util->stock_reorder_list($c, { sitename => $sitename });

    if (!$res->{ok}) {
        push @{$c->stash->{debug_errors}}, $res->{error} || 'Error loading reorder list';
        $res = { by_supplier => [], unassigned => [], total_low => 0 };
    }

    # Also load all active suppliers for unassigned items or manual
    my @all_suppliers;
    eval {
        @all_suppliers = $schema->resultset('Accounting::InventorySupplier')->search(
            { sitename => $sitename, status => 'active' },
            { order_by => 'name' }
        )->all;
    };
    push @{$c->stash->{debug_errors}}, "Error loading suppliers: $@" if $@;

    $c->stash(
        by_supplier   => $res->{by_supplier} || [],
        unassigned    => $res->{unassigned} || [],
        total_low     => $res->{total_low} || 0,
        all_suppliers => \@all_suppliers,
        sitename      => $sitename,
        template      => 'Inventory/purchase/needs.tt',
    );
}

sub po_create :Path('/Inventory/po/create') :Args(0) {
    my ($self, $c) = @_;

    unless (uc($c->req->method || '') eq 'POST') {
        $c->flash->{error_msg} = 'POST required to create PO';
        $c->res->redirect($c->uri_for('/Inventory/purchase'));
        return;
    }

    my $sitename = $self->_sitename($c);
    my $params   = $c->req->body_parameters;

    my $supplier_id = $params->{supplier_id};
    unless ($supplier_id) {
        $c->flash->{error_msg} = 'Supplier required';
        $c->res->redirect($c->uri_for('/Inventory/purchase'));
        return;
    }

    # Collect lines from form (from purchase/needs.tt): checkboxes name="include" value=item_id, qty per-item as qty_<id>
    my @lines;
    my $includes = $params->{include};
    if (!ref($includes) && $includes) { $includes = [$includes]; }
    if (ref($includes) eq 'ARRAY' && @$includes) {
        for my $iid (@$includes) {
            next unless $iid;
            my $qty_key = 'qty_' . $iid;
            my $qty = $params->{$qty_key} || 1;
            my $line = {
                item_id   => $iid,
                quantity  => $qty,
            };
            # Capture optional from form hiddens (populated from stock list)
            if (my $sku = $params->{"supplier_sku_$iid"}) { $line->{supplier_sku} = $sku; }
            if (my $cost = $params->{"unit_cost_$iid"}) { $line->{unit_cost} = $cost; }
            push @lines, $line;
        }
    } elsif ($params->{item_id}) {
        # fallback for simple forms
        my $qty = $params->{quantity} || 1;
        push @lines, { item_id => $params->{item_id}, quantity => $qty };
    }

    unless (@lines) {
        $c->flash->{error_msg} = 'No items selected for PO (check the include boxes)';
        $c->res->redirect($c->uri_for('/Inventory/purchase'));
        return;
    }

    # Build notes with send method if provided
    my $send_via = $params->{send_via} || $params->{order_method} || '';
    my $notes = $params->{notes} || '';
    if ($send_via) {
        $notes = "Ordered via: $send_via. " . $notes;
    }
    $notes .= " Created from stock reorder list." if !$notes;

    my $p = {
        sitename    => $sitename,
        supplier_id => $supplier_id,
        lines       => \@lines,
        notes       => $notes,
        origin      => 'internal',
        # source_parent_item_id if from bom, but here stock
    };

    my $util = Comserv::Util::Inventory::Purchasing->new;
    my $res  = $util->create_po($c, $p);

    if (!$res->{ok}) {
        $c->flash->{error_msg} = $res->{error} || 'PO creation failed';
        if ($res->{need_schema_compare}) {
            $c->flash->{error_msg} .= ' (run schema-compare to add tables)';
        }
        $c->res->redirect($c->uri_for('/Inventory/purchase'));
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'po_create',
        "PO created via web: $res->{po_number} for supplier $supplier_id, send_via=$send_via");

    $c->flash->{success_msg} = "Purchase Order $res->{po_number} created (status: $res->{status}).";
    $c->res->redirect($c->uri_for('/Inventory/po'));
}

# One-click "Order" from the manufacturing traveler (need_buy parts) or anywhere an
# item needs purchasing. Resolves the item's preferred supplier, creates a draft PO
# for the default order qty, and redirects to the PO. If no supplier is linked, sends
# the user to the item edit page to set one.
sub po_order_item :Path('/Inventory/po/order_item') :Args(0) {
    my ($self, $c) = @_;

    my $sitename = $self->_sitename($c);
    my $params   = $c->req->body_parameters;
    my $item_id  = $params->{item_id} || $c->req->params->{item_id};
    my $return   = $params->{return_to} || $c->req->params->{return_to}
                || $c->uri_for('/Inventory/purchase');

    unless ($item_id) {
        $c->flash->{error_msg} = 'No item specified to order.';
        $c->res->redirect($return);
        return;
    }

    my $schema = $self->_schema($c);
    my $item   = eval { $schema->resultset('Accounting::InventoryItem')->find($item_id) };
    unless ($item) {
        $c->flash->{error_msg} = "Item $item_id not found.";
        $c->res->redirect($return);
        return;
    }

    # Preferred supplier (or first linked)
    my ($supplier_id, $supplier_name);
    eval {
        my @links = $item->item_suppliers->all;
        my $pref;
        for my $l (@links) { if ($l->is_preferred) { $pref = $l; last; } }
        $pref ||= $links[0] if @links;
        if ($pref) {
            $supplier_id   = $pref->supplier_id;
            $supplier_name = eval { $pref->supplier->name } || 'supplier';
        }
    };
    unless ($supplier_id) {
        $c->flash->{error_msg} = "No supplier linked to [$item->sku] $item->name. "
            . 'Add a preferred supplier, then order.';
        $c->res->redirect($c->uri_for('/Inventory/item/edit', $item_id));
        return;
    }

    my $qty = $params->{quantity} || $item->reorder_quantity || 1;
    my $util = Comserv::Util::Inventory::Purchasing->new;
    my $res = $util->create_po($c, {
        sitename    => $sitename,
        supplier_id => $supplier_id,
        lines       => [ { item_id => $item_id, quantity => $qty } ],
        notes       => "Ordered from traveler (need_buy). Item: $item->name.",
        origin      => 'traveler',
    });

    if (!$res->{ok}) {
        $c->flash->{error_msg} = $res->{error} || 'PO creation failed';
        if ($res->{need_schema_compare}) {
            $c->flash->{error_msg} .= ' (run schema-compare to add tables)';
        }
        $c->res->redirect($return);
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'po_order_item',
        "Traveler order: PO $res->{po_number} for item $item_id (supplier $supplier_id, qty $qty)");
    $c->flash->{success_msg} = "Purchase Order $res->{po_number} created for "
        . " [$item->sku] $item->name (supplier: $supplier_name).";
    $c->res->redirect($c->uri_for('/Inventory/po/view', $res->{po_id}));
}

# Group "Order by supplier" from the Stock Levels low-only / orderable list.
# Accepts a list of item_ids (checkboxes) and, for each item's preferred supplier,
# creates one draft PO containing that supplier's lines. BOM parents are expanded to
# their short leaf components by orderable_low_list. If no ids are posted, orders all
# orderable low/missing items. Redirects to the PO list when done.
sub po_order_group :Path('/Inventory/po/order_group') :Args(0) {
    my ($self, $c) = @_;

    my $sitename = $self->_sitename($c);
    my $params   = $c->req->body_parameters;
    my $return   = $params->{return_to} || $c->req->params->{return_to}
                || $c->uri_for('/Inventory/stock/levels', { low_only => 1 });

    my @ids;
    my $ids_raw = $params->{item_id};
    if (ref($ids_raw) eq 'ARRAY') { @ids = @$ids_raw; }
    elsif ($ids_raw) { @ids = ($ids_raw); }

    my $util = Comserv::Util::Inventory::Purchasing->new;
    my $res  = $util->orderable_low_list($c, {
        sitename     => $sitename,
        selected_ids => \@ids,
        expand_bom  => 1,
    });
    unless ($res->{ok}) {
        $c->flash->{error_msg} = $res->{error} || 'Could not build order list';
        $c->res->redirect($return);
        return;
    }

    my @groups = @{ $res->{by_supplier} || [] };
    unless (@groups) {
        $c->flash->{error_msg} = 'No orderable items with a linked supplier selected.';
        $c->res->redirect($return);
        return;
    }

    my @created;
    my $err;
    for my $grp (@groups) {
        my @lines = map { { item_id => $_->{item_id}, quantity => $_->{suggested_qty} || 1 } }
                    @{ $grp->{items} || [] };
        next unless @lines;
        my $r = $util->create_po($c, {
            sitename    => $sitename,
            supplier_id => $grp->{supplier_id},
            lines       => \@lines,
            notes       => 'Group order from stock low list (by supplier).',
            origin      => 'traveler',
        });
        if ($r->{ok}) { push @created, $r->{po_number}; }
        else { $err .= " Supplier $grp->{supplier_name}: " . ($r->{error} || 'failed') . ';'; }
    }

    if ($err) {
        $c->flash->{error_msg} = "Some POs failed:$err";
    }
    if (@created) {
        $c->flash->{success_msg} = 'Created POs: ' . join(', ', @created);
    }
    $c->res->redirect($c->uri_for('/Inventory/po'));
}

sub po_list :Path('/Inventory/po') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'po_list', 'Listing purchase orders');

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my @pos;
    eval {
        @pos = $schema->resultset('Accounting::InventoryPurchaseOrder')->search(
            { sitename => $sitename },
            {
                prefetch => ['supplier', 'lines'],
                order_by => { -desc => 'order_date' },
            }
        )->all;
    };
    push @{$c->stash->{debug_errors}}, "Error loading POs: $@" if $@;

    $c->stash(
        pos      => \@pos,
        sitename => $sitename,
        template => 'Inventory/po/list.tt',
    );
}

sub po_view :Path('/Inventory/po/view') :Args(1) {
    my ($self, $c, $id) = @_;

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my $po;
    eval {
        $po = $schema->resultset('Accounting::InventoryPurchaseOrder')->find(
            { id => $id, sitename => $sitename },
            { prefetch => ['supplier', { lines => 'item' }] }
        );
    };
    unless ($po) {
        $c->flash->{error_msg} = 'PO not found';
        $c->res->redirect($c->uri_for('/Inventory/po'));
        return;
    }

    $c->stash(
        po       => $po,
        sitename => $sitename,
        template => 'Inventory/po/view.tt',
    );
}

sub po_mark_sent :Path('/Inventory/po/mark_sent') :Args(1) {
    my ($self, $c, $id) = @_;

    unless (uc($c->req->method || '') eq 'POST') {
        $c->res->redirect($c->uri_for('/Inventory/po/view', $id));
        return;
    }

    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);
    my $send_via = $c->req->body_parameters->{send_via} || 'email';  # default

    my $po = $schema->resultset('Accounting::InventoryPurchaseOrder')->find({ id => $id, sitename => $sitename });
    unless ($po) {
        $c->flash->{error_msg} = 'PO not found';
        $c->res->redirect($c->uri_for('/Inventory/po'));
        return;
    }

    my $now = $self->_now();
    my $notes = $po->notes || '';
    $notes .= "\n[" . substr($now,0,10) . "] Marked sent via $send_via by " . ($c->session->{username} || 'user');
    $po->update({
        status     => 'sent',
        notes      => $notes,
        updated_at => $now,
    });

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'po_mark_sent',
        "PO $id marked sent via $send_via");

    eval {
        require Comserv::Util::Inventory::Purchasing;
        Comserv::Util::Inventory::Purchasing->new->adjust_on_order_for_po($c, $po, 1);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'po_mark_sent',
            "on_order bump failed: $@");
    }

    $c->flash->{success_msg} = "PO marked as sent via $send_via.";
    $c->res->redirect($c->uri_for('/Inventory/po/view', $id));
}

# -------------------------------------------------------------------------
# Marketplace integration
# -------------------------------------------------------------------------

sub push_to_marketplace :Path('/Inventory/push_to_marketplace') :Args(0) {
    my ($self, $c) = @_;

    my $item_id  = $c->req->body_parameters->{item_id};
    my $sitename = $c->session->{SiteName} || 'CSC';
    my $schema   = $c->model('DBEncy');

    unless ($item_id) {
        $c->flash->{error_msg} = 'No item specified';
        $c->res->redirect($c->uri_for('/Cart/price_list'));
        return;
    }

    my $item;
    eval { $item = $schema->resultset('Accounting::InventoryItem')->find($item_id) };

    unless ($item) {
        $c->flash->{error_msg} = 'Item not found';
        $c->res->redirect($c->uri_for('/Cart/price_list'));
        return;
    }

    if ($item->marketplace_listing_id) {
        $c->flash->{success_msg} = '"' . $item->name . '" is already listed in the Marketplace';
        $c->res->redirect($c->uri_for('/Cart/price_list'));
        return;
    }

    my $listing;
    eval {
        $listing = $schema->resultset('Accounting::MarketplaceListing')->create({
            seller_username => $c->session->{username} || 'admin',
            sitename        => $sitename,
            title           => $item->name,
            description     => $item->description || $item->name,
            price           => $item->unit_price || $item->unit_cost || 0,
            listing_type    => 'sale',
            currency        => 'CAD',
            accepts_points  => 0,
            order_url       => '/Cart/price_list',
            status          => 'active',
        });
        $item->update({ marketplace_listing_id => $listing->id, list_in_marketplace => 1 });
    };

    if ($@ || !$listing) {
        $c->flash->{error_msg} = 'Failed to create marketplace listing: ' . ($@ || 'unknown error');
    } else {
        $c->flash->{success_msg} = '"' . $item->name . '" listed in Marketplace (#' . $listing->id . ')';
    }

    $c->res->redirect($c->uri_for('/Cart/price_list'));
}

# -------------------------------------------------------------------------
# API endpoint for future accounting integration
# -------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# App endpoints: suppliers.
#
# These mirror /Inventory/suppliers and /Inventory/supplier/add — same table,
# same columns, same sitename scoping and same 'active' default — so the phone
# list cannot drift from what the web forms write.
# ---------------------------------------------------------------------------

# Sites the app may file an item under: the ones this user can post to.
# CSC admin sees all sites that have inventory (plus its current one); everyone
# else sees their user_sites rows. Same source the web builds its site picker
# from, so the phone cannot offer a site the web would refuse.
# Sites a user actually belongs to (user_site_roles), used to validate any site
# the phone asks for: a request may name a site, but only one the login can use.
sub _user_site_names {
    my ($self, $c, $uid) = @_;
    return () unless defined $uid && $uid ne '';
    my $schema = $self->_schema($c);
    my $dbh    = $schema->storage->dbh;
    my $names  = $dbh->selectcol_arrayref(
        "SELECT DISTINCT s.name FROM user_site_roles usr JOIN sites s ON s.id = usr.site_id WHERE usr.user_id = ?",
        undef, $uid
    ) || [];
    return @$names;
}

# Resolve the site for an app request: the requested/header/session site if this
# login may use it, otherwise the login's own first site. Never a hardcoded
# default — the wrong site shows another site's suppliers and files items there.
sub _app_sitename {
    my ($self, $c, $requested) = @_;

    my $is_admin = 0;
    eval {
        require Comserv::Util::AdminAuth;
        $is_admin = Comserv::Util::AdminAuth->new->is_csc_admin($c) ? 1 : 0;
    };

    my $uid   = $c->session->{user_id};
    my $uname = lc(eval { $c->session->{username} } // '');
    my @mine  = $self->_user_site_names($c, $uid);

    # A login named after a site is that site's login ("Shanta" -> site Shanta).
    my ($own_site) = grep { length($uname) && lc($_) eq $uname } @mine;

    my $hdr   = eval { $c->req->header('X-Sitename') };
    my $param = eval { $c->req->params->{sitename} };
    my $stash = $c->stash->{SiteName};
    my $sess  = $c->session->{SiteName};

    my ($resolved, $how);

    # 1. A site the request names. Honoured for a CSC admin, for an anonymous
    #    caller that arrived on the LAN/local bypass, and for a logged-in user
    #    when the site is actually theirs.
    for my $cand (grep { defined $_ && /\S/ } ($requested, $hdr, $param)) {
        (my $clean = $cand) =~ s/[^a-zA-Z0-9._-]//g;
        next unless length $clean;
        if ($is_admin)                                   { $resolved = $clean; $how = 'explicit, CSC admin'; last }
        if (!defined $uid || $uid eq '')                 { $resolved = $clean; $how = 'explicit, anonymous/LAN caller'; last }
        if (grep { $_ eq $clean } @mine)                 { $resolved = $clean; $how = 'explicit, site of this login'; last }
        $how = "explicit '$clean' rejected: not a site of uid $uid";
    }

    # 2. A mapped public host keeps its own site. A login named Shanta must not
    #    replace 3d.usbm.ca with site Shanta. Same rule as User::do_login.
    #    The login-name match applies only on a shared or unmapped host.
    if (!$resolved) {
        my $req_host = eval { $c->req->uri->host } // '';
        if (!$@ && $req_host ne '') {
            eval {
                require Comserv::Controller::Root;
                if (!Comserv::Controller::Root::_is_shared_host($req_host)) {
                    my $sd = $c->model('Site')->get_site_domain($c, $req_host);
                    if ($sd) {
                        my $site = $c->model('Site')->get_site_details($c, $sd->site_id);
                        if ($site && defined $site->name && $site->name ne '') {
                            my $host_site = $site->name;
                            # Same allowance as the explicit branch above: a mapped host
                            # cannot hand a login a site it has no access to.
                            if ($is_admin || !defined $uid || $uid eq ''
                                || grep { $_ eq $host_site } @mine) {
                                $resolved = $host_site;
                                $how = "public host $req_host";
                            }
                            else {
                                $how = "public host $req_host -> site $host_site rejected: not a site of uid $uid";
                            }
                        }
                    }
                }
            };
            if ($@) {
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_app_sitename',
                    "public host site lookup failed: $@");
            }
        }
    }

    # 3. The login's own site, only when the host did not name one.
    if (!$resolved && defined $own_site && $own_site ne '') {
        $resolved = $own_site;
        $how = 'login name matches site (shared host)';
    }

    # 4. The host/session default (dev.computersystemconsulting.ca -> CSC).
    if (!$resolved) {
        for my $fallback ($stash, $sess) {
            next unless defined $fallback && $fallback =~ /\S/;
            (my $clean = $fallback) =~ s/[^a-zA-Z0-9._-]//g;
            next unless length $clean;
            next if defined $uid && $uid ne '' && !$is_admin && !grep { $_ eq $clean } @mine;
            $resolved = $clean;
            $how = 'host/session default';
            last;
        }
    }

    # 5. Last resort: the first site this login may use.
    if (!$resolved) {
        $resolved = $mine[0] // '';
        $how = @mine ? 'first site of this login' : 'nothing resolved';
    }

    # One line that answers "why did it pick that site?" without guessing.
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_app_sitename',
        "resolved='" . ($resolved // '') . "' via=$how"
        . " | asked=" . ($requested // '-')
        . " header=" . ($hdr // '-')
        . " param=" . ($param // '-')
        . " stash=" . ($stash // '-')
        . " session_site=" . ($sess // '-')
        . " user=" . ($uname || '-')
        . " uid=" . ($uid // '-')
        . " admin=$is_admin"
        . " mine=[" . join(',', @mine) . "]");

    return $resolved // '';
}

sub _app_site_names {
    my ($self, $c) = @_;
    my $schema   = $self->_schema($c);
    my $sitename = $self->_app_sitename($c);

    my $is_admin = 0;
    eval {
        require Comserv::Util::AdminAuth;
        $is_admin = Comserv::Util::AdminAuth->new->is_csc_admin($c) ? 1 : 0;
    };

    my $distinct_sites = sub {
        my $table = $schema->resultset('Accounting::InventoryItem')->result_source->name;
        my $dbh   = $schema->storage->dbh;
        my $names = $dbh->selectcol_arrayref(
            "SELECT DISTINCT sitename FROM $table WHERE sitename IS NOT NULL AND sitename <> '' ORDER BY sitename"
        ) || [];
        return @$names;
    };

    my @sites;
    eval {
        if (!$is_admin) {
            my $uid = $c->session->{user_id};
            if (defined $uid && $uid ne '') {
                my $us = $schema->resultset('UserSite')->search({ user_id => $uid });
                while (my $row = $us->next) {
                    my $site = eval { $row->site } or next;
                    push @sites, $site->name if $site && $site->name;
                }
            } else {
                # No session yet (the phone picker). Names from the sites table,
                # not DISTINCT sitename on inventory_item.
                my $rs = eval { $schema->resultset('Site')->search(undef, { order_by => 'name' }) };
                if ($rs) {
                    while (my $site = $rs->next) {
                        push @sites, $site->name if $site && $site->name;
                    }
                }
            }
        }
        # Admin, or a user with no explicit user_sites rows: every site that holds
        # inventory (reads are still scoped to the request's site).
        @sites = $distinct_sites->() unless @sites;
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_app_site_names',
            "site list failed: $@");
    }
    @sites = sort @sites;
    push @sites, $sitename if length $sitename && !grep { $_ eq $sitename } @sites;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_app_site_names',
        "uid=" . ($c->session->{user_id} // '-')
        . " admin=$is_admin current='" . ($sitename // '') . "'"
        . " sites=[" . join(',', @sites) . "]");

    return (\@sites, $sitename);
}

sub api_sites :Path('/Inventory/api/sites') :Args(0) {
    my ($self, $c) = @_;
    require JSON;

    my ($sites, $current) = $self->_app_site_names($c);

    $c->res->content_type('application/json');
    $c->res->body(JSON::encode_json({
        success => 1,
        current => $current,
        sites   => $sites,
    }));
    $c->detach;
}

# Link the supplier the phone picked. Same table, upsert and preferred rules as
# /Inventory/item_supplier/add, so web and app agree on what "the supplier" is.
sub _api_link_supplier {
    my ($self, $c, $item, $p) = @_;
    return undef unless $item && $p;

    my $sid = $p->{supplier_id};
    return undef unless defined $sid && $sid =~ /^\d+$/ && $sid > 0;

    my $schema = $self->_schema($c);
    my $supplier = eval {
        $schema->resultset('Accounting::InventorySupplier')
            ->find({ id => $sid, sitename => $item->sitename });
    };
    if (!$supplier) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_api_link_supplier',
            "supplier $sid not found for sitename " . ($item->sitename // '') . " (item " . $item->id . ")");
        return undef;
    }

    my $rs = $schema->resultset('Accounting::InventoryItemSupplier');
    eval {
        $rs->update_or_create({
            item_id      => $item->id,
            supplier_id  => $supplier->id,
            supplier_sku => (defined $p->{supplier_sku} && $p->{supplier_sku} =~ /\S/) ? $p->{supplier_sku} : undef,
            unit_cost    => (defined $p->{supplier_unit_cost} && $p->{supplier_unit_cost} =~ /^\d+(\.\d+)?$/)
                ? $p->{supplier_unit_cost} : undef,
            is_preferred => 1,
        });
        $rs->search({ item_id => $item->id, supplier_id => { '!=' => $supplier->id } })
            ->update({ is_preferred => 0 });
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_api_link_supplier',
            "link failed item=" . $item->id . " supplier=" . $supplier->id . ": $@");
        return undef;
    }
    return { id => $supplier->id, name => $supplier->name };
}

sub api_suppliers :Path('/Inventory/api/suppliers') :Args(0) {
    my ($self, $c) = @_;
    require JSON;

    my $sitename = $self->_app_sitename($c);
    my $schema   = $self->_schema($c);
    # Make the choice observable: "why is it showing CSC?" should be answerable
    # from the log without guessing.
    eval {
        my $asked = $c->req->header('X-Sitename') // $c->req->params->{sitename} // '';
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_suppliers',
            "site=$sitename asked=" . ($asked eq '' ? '-' : $asked)
            . " user=" . ($c->session->{username} // '-') . " uid=" . ($c->session->{user_id} // '-'));
    };
    my $where    = { sitename => $sitename };
    $where->{status} = 'active' unless $c->req->params->{all};

    my @suppliers;
    eval {
        @suppliers = $schema->resultset('Accounting::InventorySupplier')
            ->search($where, { order_by => { -asc => 'name' } })->all;
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_suppliers',
            "supplier list failed sitename=$sitename: $@");
        $c->res->status(500);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => "supplier list failed: $@", code => 'list_failed' }));
        $c->detach;
    }

    $c->res->content_type('application/json');
    $c->res->body(JSON::encode_json({
        success   => 1,
        sitename  => $sitename,
        suppliers => [ map {
            {
                id             => $_->id,
                name           => $_->name,
                contact_name   => $_->contact_name,
                email          => $_->email,
                phone          => $_->phone,
                website        => $_->website,
                lead_time_days => $_->lead_time_days,
                status         => $_->status,
            }
        } @suppliers ],
    }));
    $c->detach;
}

sub api_supplier_create :Path('/Inventory/api/supplier/create') :Args(0) {
    my ($self, $c) = @_;
    require JSON;

    unless (uc($c->req->method || '') eq 'POST') {
        $c->res->status(405);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => 'POST required', code => 'method_not_allowed' }));
        $c->detach;
    }

    my $p = {};
    eval {
        my $body = $c->request->body;
        if ($body) {
            if (ref($body) && $body->can('seek')) {
                seek($body, 0, 0);
                my $raw = do { local $/; <$body> };
                $p = JSON::decode_json($raw) if $raw;
            } else {
                $p = JSON::decode_json($body);
            }
        }
    };
    if ($@ || ref($p) ne 'HASH') {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => "Invalid JSON: $@", code => 'json_parse_error' }));
        $c->detach;
    }
    for my $k (keys %{ $c->req->body_parameters || {} }) {
        $p->{$k} = $c->req->body_parameters->{$k} unless exists $p->{$k};
    }

    my $sitename = $self->_app_sitename($c, $p->{sitename});

    my $name = defined $p->{name} ? $p->{name} : '';
    $name =~ s/^\s+|\s+$//g;
    unless (length $name) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => 'Supplier name is required', code => 'name_required' }));
        $c->detach;
    }

    my $schema = $self->_schema($c);
    my $now    = $self->_now();
    my $supplier;
    eval {
        $supplier = $schema->resultset('Accounting::InventorySupplier')->create({
            sitename       => $sitename,
            name           => $name,
            contact_name   => (defined $p->{contact_name} && $p->{contact_name} =~ /\S/) ? $p->{contact_name} : undef,
            email          => (defined $p->{email}        && $p->{email}        =~ /\S/) ? $p->{email}        : undef,
            phone          => (defined $p->{phone}        && $p->{phone}        =~ /\S/) ? $p->{phone}        : undef,
            address        => (defined $p->{address}      && $p->{address}      =~ /\S/) ? $p->{address}      : undef,
            website        => (defined $p->{website}      && $p->{website}      =~ /\S/) ? $p->{website}      : undef,
            lead_time_days => (defined $p->{lead_time_days} && $p->{lead_time_days} =~ /^\d+$/) ? $p->{lead_time_days} : 0,
            status         => (defined $p->{status} && $p->{status} =~ /\S/) ? $p->{status} : 'active',
            notes          => (defined $p->{notes} && $p->{notes} =~ /\S/) ? $p->{notes} : undef,
            created_by     => $c->session->{username} || 'mobile_app',
            created_at     => $now,
            updated_at     => $now,
        });
    };
    if ($@ || !$supplier) {
        my $err = $@ || 'create returned nothing';
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_supplier_create',
            "supplier create failed sitename=$sitename name=$name: $err");
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({
            success => 0,
            error   => "Could not create supplier: $err",
            code    => 'create_failed',
        }));
        $c->detach;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_supplier_create',
        "created supplier id=" . $supplier->id . " name=$name site=$sitename via app");

    $c->res->content_type('application/json');
    $c->res->body(JSON::encode_json({
        success  => 1,
        sitename => $sitename,
        supplier => {
            id     => $supplier->id,
            name   => $supplier->name,
            status => $supplier->status,
        },
    }));
    $c->detach;
}

# Does this barcode / name already exist? The phone asks after a scan so it can
# open the existing item instead of creating a duplicate.
#   match=barcode -> item (and `other_site` if the barcode lives elsewhere)
#   match=name    -> candidates, for "is this the item?" 
#   match=none    -> create new
sub api_item_find :Path('/Inventory/api/item/find') :Args(0) {
    my ($self, $c) = @_;
    require JSON;

    my $schema   = $self->_schema($c);
    my $sitename = $self->_app_sitename($c);
    my $barcode  = $c->req->params->{barcode} // '';
    my $name     = $c->req->params->{name}    // '';
    my $sku      = $c->req->params->{sku}     // '';

    my $supplier_for = sub {
        my $item_id = shift;
        my $link = eval {
            $schema->resultset('Accounting::InventoryItemSupplier')
                ->search({ item_id => $item_id }, { order_by => [ { -desc => 'is_preferred' } ], rows => 1 })->first;
        };
        return () unless $link;
        my $sup = eval { $link->supplier };
        return () unless $sup;
        return ( $sup->id, $sup->name, $link->supplier_sku );
    };

    my $as_json = sub {
        my $i = shift;
        return undef unless $i;
        my ($sid, $sname, $ssku) = $supplier_for->($i->id);
        return {
            id            => $i->id,
            sku           => $i->sku,
            name          => $i->name,
            description   => $i->description,
            category      => $i->category,
            barcode       => $i->barcode,
            barcode_type  => $i->barcode_type,
            unit_cost     => $i->unit_cost,
            unit_price    => $i->unit_price,
            image_path    => $i->image_path,
            sitename      => $i->sitename,
            supplier_id   => $sid,
            supplier_name => $sname,
            supplier_sku  => $ssku,
        };
    };

    my $reply = sub {
        my %payload = @_;
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 1, sitename => $sitename, %payload }));
        $c->detach;
    };

    # 1. Barcode that already belongs to an item: modify that one.
    if ($barcode =~ /\S/) {
        my $hit = eval { $self->_find_item_by_barcode($c, $sitename, $barcode) };
        if ($hit) {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_item_find',
                "barcode $barcode matched item " . $hit->id . " site=$sitename");
            return $reply->(match => 'barcode', item => $as_json->($hit));
        }
        # Same barcode under another site: say so, don't silently duplicate it.
        my $elsewhere = eval {
            $schema->resultset('Accounting::InventoryItem')
                ->search({ barcode => $barcode, sitename => { '!=' => $sitename } }, { rows => 1 })->first;
        };
        if ($elsewhere) {
            return $reply->(match => 'other_site', item => $as_json->($elsewhere),
                message => 'This barcode belongs to item ' . $elsewhere->id . ' on site ' . ($elsewhere->sitename // '?'));
        }
    }

    # 2. Same SKU: that is the same item by definition.
    if ($sku =~ /\S/) {
        my $by_sku = eval {
            $schema->resultset('Accounting::InventoryItem')
                ->search({ sku => $sku, sitename => $sitename }, { rows => 1 })->first;
        };
        return $reply->(match => 'sku', item => $as_json->($by_sku)) if $by_sku;
    }

    # 3. Similar name (after the public lookup filled in a description/name).
    my @candidates;
    if ($name =~ /\S/) {
        my @words = grep { length($_) >= 4 } split /\s+/, lc $name;
        @words = @words[0 .. 2] if @words > 3;
        if (@words) {
            my @and = map { \[ 'LOWER(name) LIKE ?', '%' . $_ . '%' ] } @words;
            eval {
                @candidates = $schema->resultset('Accounting::InventoryItem')->search(
                    { sitename => $sitename, status => 'active', -and => \@and },
                    { order_by => 'name', rows => 5 }
                )->all;
            };
        }
        # Nothing strictly matching: fall back to the first significant word.
        if (!@candidates && @words) {
            eval {
                @candidates = $schema->resultset('Accounting::InventoryItem')->search(
                    { sitename => $sitename, status => 'active',
                      -or => [ { name => { like => '%' . $words[0] . '%' } },
                               { sku  => { like => '%' . uc($words[0]) . '%' } } ] },
                    { order_by => 'name', rows => 5 }
                )->all;
            };
        }
    }

    if (@candidates) {
        return $reply->(match => 'name', candidates => [ map { $as_json->($_) } @candidates ]);
    }

    return $reply->(match => 'none', candidates => []);
}

sub api_items :Path('/Inventory/api/items') :Args(0) {
    my ($self, $c) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_items', 'API: list items');

    # ?sitename= is honoured only for a CSC admin. Everyone else stays on the session site.
    my $sitename = $self->_sitename($c);
    if (defined $c->req->params->{sitename} && $c->req->params->{sitename} ne '') {
        require Comserv::Util::AdminAuth;
        $sitename = $c->req->params->{sitename}
            if Comserv::Util::AdminAuth->new->is_csc_admin($c);
    }
    my $schema   = $self->_schema($c);
    my $where = { sitename => $sitename, status => 'active' };
    my $barcode_q = $c->req->params->{barcode};
    if (defined $barcode_q && $barcode_q =~ /\S/) {
        my $raw = $barcode_q;
        $raw =~ s/^\s+|\s+$//g;
        require Comserv::Util::HealthKitchen;
        my $norm = Comserv::Util::HealthKitchen->new->normalize_upc($raw);
        my %seen;
        my @forms = grep { length && !$seen{$_}++ } ($raw, ($norm || ()));
        $where->{barcode} = { -in => \@forms };
    }
    my $cat = $c->req->params->{category};

    my @items;
    eval {
        my $rs = $schema->resultset('Accounting::InventoryItem')->search(
            $where, { order_by => 'sku' }
        );
        if (defined $cat && $cat =~ /\S/) {
            $rs = $rs->search(\[ 'LOWER(me.category) = ?', lc $cat ]);
        }
        @items = $rs->all;
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_items',
            "item list failed: $@");
        @items = ();
    }

    # Supplier per item, preferred first: the phone preselects the dropdown from
    # this when a barcode matches an item that already exists.
    my %supplier_for;
    if (@items) {
        eval {
            my @ids = map { $_->id } @items;
            my $links = $schema->resultset('Accounting::InventoryItemSupplier')->search(
                { item_id => { -in => \@ids }, supplier_id => { '!=', undef } },
                { prefetch => 'supplier' },
            );
            while (my $l = $links->next) {
                my $s = eval { $l->supplier } or next;
                my $cur = $supplier_for{ $l->item_id };
                next if $cur && ($cur->{is_preferred} || !$l->is_preferred);
                $supplier_for{ $l->item_id } = {
                    id           => $s->id,
                    name         => $s->name,
                    supplier_sku => $l->supplier_sku,
                    unit_cost    => $l->unit_cost,
                    is_preferred => $l->is_preferred ? 1 : 0,
                };
            }
        };
        if ($@) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_items',
                "supplier prefetch failed: $@");
        }
    }

    my @result = map {
        {
            id               => $_->id,
            sku              => $_->sku,
            name             => $_->name,
            description      => $_->description,
            category         => $_->category,
            item_origin      => $_->item_origin,
            is_assemblable   => $_->is_assemblable ? 1 : 0,
            is_consumable    => $_->is_consumable ? 1 : 0,
            unit_of_measure  => $_->unit_of_measure,
            unit_cost        => $_->unit_cost,
            unit_price       => $_->unit_price,
            selling_price    => $_->selling_price,
            barcode          => $_->barcode,
            barcode_type     => $_->barcode_type,
            notes            => $_->notes,
            image_path       => $_->image_path,
            reorder_point    => $_->reorder_point,
            reorder_quantity => $_->reorder_quantity,
            status           => $_->status,
            sitename         => $_->sitename,
            supplier_id      => $supplier_for{ $_->id } ? $supplier_for{ $_->id }{id} : undef,
            supplier_name    => $supplier_for{ $_->id } ? $supplier_for{ $_->id }{name} : undef,
            supplier_sku     => $supplier_for{ $_->id } ? $supplier_for{ $_->id }{supplier_sku} : undef,
        }
    } @items;

    $c->res->content_type('application/json');
    $c->res->body(do {
        require JSON;
        JSON::encode_json(\@result);
    });
    $c->detach;
}

# POST /Inventory/api/item/create
# JSON: sku, name, sitename (required). Optional: description, category,
# item_origin, unit_of_measure, reorder_point, reorder_quantity, is_assemblable, notes.
# Idempotent on sku. DB write is _create_item only.
sub api_item_create :Path('/Inventory/api/item/create') :Args(0) {
    my ($self, $c) = @_;
    require JSON;

    unless (uc($c->req->method || '') eq 'POST') {
        $c->res->status(405);
        $c->res->content_type('application/json');
        $c->res->body('{"success":0,"error":"POST required"}');
        $c->detach;
    }

    my $p = {};
    eval {
        my $body = $c->request->body;
        if ($body) {
            if (ref($body) && $body->can('seek')) {
                seek($body, 0, 0);
                my $raw = do { local $/; <$body> };
                $p = JSON::decode_json($raw) if $raw;
            } else {
                $p = JSON::decode_json($body);
            }
        }
    };
require JSON;
    if ($@ || ref($p) ne 'HASH') {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_item_create',
            "JSON parse failed: $@");
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => "Invalid JSON: $@" }));
        $c->detach;
    }
    for my $k (keys %{ $c->req->body_parameters || {} }) {
        $p->{$k} = $c->req->body_parameters->{$k} unless exists $p->{$k};
    }

    my $sitename = $p->{sitename} || $self->_sitename($c);
    unless ($p->{sku} && $p->{name}) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => 'sku and name required' }));
        $c->detach;
    }

    my $schema = $self->_schema($c);
    if (defined $p->{barcode} && $p->{barcode} =~ /\S/) {
        my $by_bc = eval { $self->_find_item_by_barcode($c, $sitename, $p->{barcode}) };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_item_create',
                "Barcode lookup failed: $@");
        }
        if ($by_bc) {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_item_create',
                "Barcode already exists id=" . $by_bc->id);
            $c->res->content_type('application/json');
            $c->res->body(JSON::encode_json({
                success    => 1,
                existing   => 1,
                existed    => 1,
                matched_on => 'barcode',
                item_id    => $by_bc->id,
                sku        => $by_bc->sku,
                sitename   => $by_bc->sitename,
            }));
            $c->detach;
        }
    }
    my $existing = eval {
        $schema->resultset('Accounting::InventoryItem')->find(
            { sitename => $sitename, sku => $p->{sku} }
        )
    };
    if ($existing) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_item_create',
            "SKU $p->{sku} already exists id=" . $existing->id);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({
            success    => 1,
            existing   => 1,
            existed    => 1,
            matched_on => 'sku',
            item_id    => $existing->id,
            sku        => $existing->sku,
            sitename   => $existing->sitename,
        }));
        $c->detach;
    }

    $p->{sitename} = $sitename;
    my $item;
    eval { $item = $self->_create_item($c, $p); };
    if ($@ || !$item) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_item_create',
            "create failed sku=$p->{sku}: $@");
        $c->res->status(500);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => "create failed: $@" }));
        $c->detach;
    }

    require Comserv::Util::InventoryBarcode;
    my $prod = eval { Comserv::Util::InventoryBarcode->save_product_fields($c, $item, $p) };
    if ($@ || (ref $prod eq 'HASH' && exists $prod->{ok} && !$prod->{ok})) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_item_create',
            "product fields failed for item " . $item->id . ": " . ($@ || $prod->{error}));
    }

    my $linked_supplier = $self->_api_link_supplier($c, $item, $p);

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_item',
        "created item id=" . $item->id . " sku=" . $item->sku . " site=$sitename" .
        ($linked_supplier ? " supplier=" . $linked_supplier->{id} : ""));
    $c->res->content_type('application/json');
    $c->res->body(JSON::encode_json({
        success       => 1,
        created       => 1,
        existed       => 0,
        item_id       => $item->id,
        sku           => $item->sku,
        sitename      => $sitename,
        supplier_id   => $linked_supplier ? $linked_supplier->{id}   : undef,
        supplier_name => $linked_supplier ? $linked_supplier->{name} : undef,
    }));
    $c->detach;
}

# POST /Inventory/api/item/update
# JSON: item_id or sku (+ optional sitename). Optional fields to patch:
# item_origin, name, description, category, reorder_point, reorder_quantity,
# is_assemblable, notes, status, unit_of_measure.
# Used to correct import defaults (e.g. printed HDRY parts marked purchased).
sub api_item_update :Path('/Inventory/api/item/update') :Args(0) {
    my ($self, $c) = @_;
    require JSON;

    unless (uc($c->req->method || '') eq 'POST') {
        $c->res->status(405);
        $c->res->content_type('application/json');
        $c->res->body('{"success":0,"error":"POST required"}');
        $c->detach;
    }

    my $p = {};
    eval {
        my $body = $c->request->body;
        if ($body) {
            if (ref($body) && $body->can('seek')) {
                seek($body, 0, 0);
                my $raw = do { local $/; <$body> };
                $p = JSON::decode_json($raw) if $raw;
            } else {
                $p = JSON::decode_json($body);
            }
        }
    };
    if ($@ || ref($p) ne 'HASH') {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => "Invalid JSON: $@" }));
        $c->detach;
    }
    for my $k (keys %{ $c->req->body_parameters || {} }) {
        $p->{$k} = $c->req->body_parameters->{$k} unless exists $p->{$k};
    }

    my $schema = $self->_schema($c);
    my $item;
    if ($p->{item_id}) {
        $item = eval { $schema->resultset('Accounting::InventoryItem')->find($p->{item_id}) };
    } elsif ($p->{sku}) {
        my $where = { sku => $p->{sku} };
        my $site = $p->{sitename};
        if (!defined $site || $site eq '') {
            my $sess = $c->stash->{SiteName} || $c->session->{SiteName} || $self->_sitename($c);
            $site = $sess if defined $sess && $sess ne '' && $sess ne 'default';
        }
        $where->{sitename} = $site if defined $site && $site ne '';
        $item = eval { $schema->resultset('Accounting::InventoryItem')->search($where)->first };
    }
    unless ($item) {
        $c->res->status(404);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => 'item not found' }));
        $c->detach;
    }
    my $sess_site = $self->_app_sitename($c, $p->{sitename});
    if ($sess_site && $sess_site ne 'default' && ($item->sitename // '') ne $sess_site) {
        $c->res->status(404);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => 'item not found' }));
        $c->detach;
    }

    if (exists $p->{barcode} && defined $p->{barcode} && $p->{barcode} =~ /\S/) {
        my $other = eval { $self->_find_item_by_barcode($c, $item->sitename, $p->{barcode}) };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_item_update',
                "Barcode lookup failed: $@");
        }
        if ($other && $other->id != $item->id) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_item_update',
                "Barcode in use by id=" . $other->id);
            $c->res->status(409);
            $c->res->content_type('application/json');
            $c->res->body(JSON::encode_json({
                success => 0, code => 'barcode_in_use', item_id => 0 + $other->id,
                error => 'Barcode is already used by another item on this site',
            }));
            $c->detach;
        }
    }

    # HARD GUARD: reject any SKU change that would collide with another item in the same
    # site. Prevents a duplicate-SKU from being created via update (the web item_edit form
    # also routes SKU changes; this blocks the collision at the API layer too).
    if (defined $p->{sku} && $p->{sku} ne ($item->sku // '')) {
        my $sitename = $p->{sitename} || $item->sitename;
        my $collision = $schema->resultset('Accounting::InventoryItem')->search(
            { sitename => $sitename, sku => $p->{sku}, id => { '!=' => $item->id } }
        )->first;
        if ($collision) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_item_update',
                "Refused SKU change to duplicate (sitename=$sitename, sku=" . $p->{sku} . ") — collides with id=" . $collision->id);
            $c->res->status(409);
            $c->res->content_type('application/json');
            $c->res->body(JSON::encode_json({ success => 0, error => "SKU $p->{sku} already exists for this site" }));
            $c->detach;
        }
    }

    # barcode is varchar(100): an over-long posted value cannot be stored in the
    # column. Keep it in notes, the way _create_item does, instead of writing
    # undef over the barcode the row already has.
    my $long_barcode = '';
    if (exists $p->{barcode} && defined $p->{barcode} && !ref $p->{barcode}) {
        (my $b = $p->{barcode}) =~ s/^\s+|\s+$//g;
        $long_barcode = $b if length($b) > 100;
    }

    my %upd;
    my @updated;
    for my $col (qw(
        item_origin name description category notes status unit_of_measure
        reorder_point reorder_quantity unit_cost unit_price barcode barcode_type image_path
    )) {
        next unless exists $p->{$col};
        next if $col eq 'barcode' && $long_barcode ne '';
        $upd{$col} = $col eq 'barcode' ? $self->_barcode_store($p->{$col}) : $p->{$col};
        push @updated, $col;
    }
    if ($long_barcode ne '') {
        my $notes = exists $upd{notes} ? ($upd{notes} // '') : ($item->notes // '');
        $upd{notes} = CORE::index($notes, $long_barcode) >= 0
            ? $notes
            : ($notes eq '' ? $long_barcode : $long_barcode . "\n" . $notes);
        push @updated, 'notes';
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_item_update',
            'barcode longer than 100 characters kept in notes; barcode column left unchanged');
    }
    if (exists $p->{is_assemblable}) {
        $upd{is_assemblable} = $p->{is_assemblable} ? 1 : 0;
        push @updated, 'is_assemblable';
    }
    if (exists $p->{is_consumable}) {
        $upd{is_consumable} = $p->{is_consumable} ? 1 : 0;
        push @updated, 'is_consumable';
    }
    my $cat_for_cons = exists $upd{category} ? $upd{category} : $item->category;
    if ($cat_for_cons && $cat_for_cons =~ /^(food|herb|spice|produce)$/i) {
        $upd{is_consumable} = 1;
    }
    my $has_product = exists $p->{brand} || exists $p->{size} || exists $p->{ingredients}
        || exists $p->{ingredients_text} || exists $p->{ingredients_source};
    unless (keys %upd || $has_product) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => 'no updatable fields' }));
        $c->detach;
    }
    if (keys %upd) {
        $upd{updated_at} = $self->_now();
        $upd{updated_by} = $c->session->{username} || 'api';
        eval { $item->update(\%upd) };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_item_update',
                "update failed id=" . $item->id . ": $@");
            $c->res->status(500);
            $c->res->content_type('application/json');
            $c->res->body(JSON::encode_json({ success => 0, error => "update failed: $@" }));
            $c->detach;
        }
    }
    if ($has_product) {
        require Comserv::Util::InventoryBarcode;
        my $prod = eval { Comserv::Util::InventoryBarcode->save_product_fields($c, $item, $p) };
        if ($@ || !$prod || !$prod->{ok}) {
            my $err = $@ || ($prod && $prod->{error}) || 'product save failed';
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_item_update',
                "product save failed id=" . $item->id . ": $err");
            $c->res->status(400);
            $c->res->content_type('application/json');
            $c->res->body(JSON::encode_json({ success => 0, error => "$err" }));
            $c->detach;
        }
        push @updated, @{ $prod->{updated} || [] };
    }

    my $linked_supplier = $self->_api_link_supplier($c, $item, $p);

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_item_update',
        "updated item id=" . $item->id . " sku=" . ($item->sku // '') .
        " fields=" . join(',', @updated) .
        ($linked_supplier ? " supplier=" . $linked_supplier->{id} : ""));
    $c->res->content_type('application/json');
    $c->res->body(JSON::encode_json({
        success       => 1,
        item_id       => $item->id,
        sku           => $item->sku,
        item_origin   => $item->item_origin,
        sitename      => $item->sitename,
        updated       => \@updated,
        supplier_id   => $linked_supplier ? $linked_supplier->{id}   : undef,
        supplier_name => $linked_supplier ? $linked_supplier->{name} : undef,
    }));
    $c->detach;
}

# POST /Inventory/api/stock/receive_qty
# JSON: item_id (or sku+sitename), quantity (optional — default = print-job lag).
# Creates stock row if missing and receives finished printed parts into pick-box stock.
# Used by Manufacturing Traveler "In Pick Box" without a full PO receive form.
sub api_stock_receive_qty :Path('/Inventory/api/stock/receive_qty') :Args(0) {
    my ($self, $c) = @_;
    require JSON;

    unless (uc($c->req->method || '') eq 'POST') {
        $c->res->status(405);
        $c->res->content_type('application/json');
        $c->res->body('{"success":0,"error":"POST required"}');
        $c->detach;
    }

    my $p = {};
    eval {
        my $body = $c->request->body;
        if ($body) {
            if (ref($body) && $body->can('seek')) {
                seek($body, 0, 0);
                my $raw = do { local $/; <$body> };
                $p = JSON::decode_json($raw) if $raw;
            } else {
                $p = JSON::decode_json($body);
            }
        }
    };
    if ($@ || ref($p) ne 'HASH') {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => "Invalid JSON: $@" }));
        $c->detach;
    }
    for my $k (keys %{ $c->req->body_parameters || {} }) {
        $p->{$k} = $c->req->body_parameters->{$k} unless exists $p->{$k};
    }

    require Comserv::Util::Manufacturing::Traveler;
    my $traveler = Comserv::Util::Manufacturing::Traveler->new;
    my $item_id  = $p->{item_id} // $p->{part_id};
    if (!$item_id && $p->{sku}) {
        my $where = { sku => $p->{sku} };
        $where->{sitename} = $p->{sitename} if $p->{sitename};
        my $it = eval { $self->_schema($c)->resultset('Accounting::InventoryItem')->search($where)->first };
        $item_id = $it->id if $it;
    }
    my $r = $traveler->put_part_in_pick_box($c, $item_id, $p->{quantity}, $p->{location});
    $c->res->content_type('application/json');
    $c->res->status($r->{ok} ? 200 : 500);
    $c->res->body(JSON::encode_json({
        success  => $r->{ok} ? 1 : 0,
        received => $r->{received},
        on_hand  => $r->{on_hand},
        message  => $r->{message},
        error    => $r->{error},
        item_id  => $item_id,
    }));
    $c->detach;
}

# POST /Inventory/api/print_queue/add
# JSON: item_id (or sku), quantity (optional — shortfall qty from traveler)
# Creates a printing_3d_jobs row status=queued for the print farm.
sub api_print_queue_add :Path('/Inventory/api/print_queue/add') :Args(0) {
    my ($self, $c) = @_;
    require JSON;

    unless (uc($c->req->method || '') eq 'POST') {
        $c->res->status(405);
        $c->res->content_type('application/json');
        $c->res->body('{"success":0,"error":"POST required"}');
        $c->detach;
    }

    my $p = {};
    eval {
        my $body = $c->request->body;
        if ($body) {
            if (ref($body) && $body->can('seek')) {
                seek($body, 0, 0);
                my $raw = do { local $/; <$body> };
                $p = JSON::decode_json($raw) if $raw;
            } else {
                $p = JSON::decode_json($body);
            }
        }
    };
    if ($@ || ref($p) ne 'HASH') {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => "Invalid JSON: $@" }));
        $c->detach;
    }
    for my $k (keys %{ $c->req->body_parameters || {} }) {
        $p->{$k} = $c->req->body_parameters->{$k} unless exists $p->{$k};
    }

    require Comserv::Util::Manufacturing::Traveler;
    my $traveler = Comserv::Util::Manufacturing::Traveler->new;
    my $item_id  = $p->{item_id} // $p->{part_id};
    if (!$item_id && $p->{sku}) {
        my $where = { sku => $p->{sku} };
        $where->{sitename} = $p->{sitename} if $p->{sitename};
        my $it = eval { $self->_schema($c)->resultset('Accounting::InventoryItem')->search($where)->first };
        $item_id = $it->id if $it;
    }
    my $r = $traveler->queue_part_print($c, $item_id, $p->{quantity} // $p->{qty});
    $c->res->content_type('application/json');
    $c->res->status($r->{ok} ? 200 : 500);
    $c->res->body(JSON::encode_json({
        success  => $r->{ok} ? 1 : 0,
        job_id   => $r->{job_id},
        quantity => $r->{quantity},
        model_id => $r->{model_id},
        item_id  => $item_id,
        sku      => $r->{sku},
        error    => $r->{error},
    }));
    $c->detach;
}

# POST /Inventory/api/labour/clean
# JSON: item_id|part_id, started_at (UTC), ended_at?, duration_seconds?,
#       category=clean|pick|pack|qc|other, notes?
# Stops a traveler clean timer: adds labour $ to inventory unit_cost and
# credits the logged-in user points for the time (PointSystem hourly_rate).
sub api_labour_clean :Path('/Inventory/api/labour/clean') :Args(0) {
    my ($self, $c) = @_;
    require JSON;

    unless (uc($c->req->method || '') eq 'POST') {
        $c->res->status(405);
        $c->res->content_type('application/json');
        $c->res->body('{"success":0,"error":"POST required"}');
        $c->detach;
    }

    my $p = {};
    eval {
        my $body = $c->request->body;
        if ($body) {
            if (ref($body) && $body->can('seek')) {
                seek($body, 0, 0);
                my $raw = do { local $/; <$body> };
                $p = JSON::decode_json($raw) if $raw;
            } else {
                $p = JSON::decode_json($body);
            }
        }
    };
    if ($@ || ref($p) ne 'HASH') {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => "Invalid JSON: $@" }));
        $c->detach;
    }
    for my $k (keys %{ $c->req->body_parameters || {} }) {
        $p->{$k} = $c->req->body_parameters->{$k} unless exists $p->{$k};
    }

    require Comserv::Util::Manufacturing::Traveler;
    my $traveler = Comserv::Util::Manufacturing::Traveler->new;
    my $r = $traveler->record_clean_labour($c, $p);
    $c->res->content_type('application/json');
    $c->res->status($r->{ok} ? 200 : (($r->{error} || '') =~ /required|short|not found/i ? 400 : 500));
    $c->res->body(JSON::encode_json({
        success           => $r->{ok} ? 1 : 0,
        item_id           => $r->{item_id},
        sku               => $r->{sku},
        category          => $r->{category},
        duration_secs     => $r->{duration_secs},
        duration_mins     => $r->{duration_mins},
        duration_human    => $r->{duration_human},
        hourly_rate       => $r->{hourly_rate},
        labour_cost       => $r->{labour_cost},
        unit_cost_old     => $r->{unit_cost_old},
        unit_cost_new     => $r->{unit_cost_new},
        points_credited   => $r->{points_credited},
        credited          => $r->{credited},
        username          => $r->{username},
        ledger_id         => $r->{ledger_id},
        message           => $r->{message},
        error             => $r->{error},
    }));
    $c->detach;
}

# POST /Inventory/api/bom/add
# JSON: sitename, parent_sku or parent_item_id, component_sku or component_item_id, quantity
sub api_bom_add :Path('/Inventory/api/bom/add') :Args(0) {
    my ($self, $c) = @_;
    require JSON;

    unless (uc($c->req->method || '') eq 'POST') {
        $c->res->status(405);
        $c->res->content_type('application/json');
        $c->res->body('{"success":0,"error":"POST required"}');
        $c->detach;
    }

    my $p = {};
    eval {
        my $body = $c->request->body;
        if ($body) {
            if (ref($body) && $body->can('seek')) {
                seek($body, 0, 0);
                my $raw = do { local $/; <$body> };
                $p = JSON::decode_json($raw) if $raw;
            } else {
                $p = JSON::decode_json($body);
            }
        }
    };
    if ($@ || ref($p) ne 'HASH') {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_bom_add',
            "JSON parse failed: $@");
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => "Invalid JSON: $@" }));
        $c->detach;
    }
    $p->{sitename} ||= $self->_sitename($c);

    my $res = $self->_add_bom_line($c, $p);
    unless ($res->{ok}) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => $res->{error} }));
        $c->detach;
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_bom_add',
        "BOM line parent=$res->{parent_id} comp=$res->{component_item_id}");
    $c->res->content_type('application/json');
    $c->res->body(JSON::encode_json({ success => 1, %$res }));
    $c->detach;
}

# GET /Inventory/api/bom?sitename=&parent_sku= or parent_item_id=
sub api_bom :Path('/Inventory/api/bom') :Args(0) {
    my ($self, $c) = @_;
    require JSON;

    my $p = {
        sitename        => $c->req->params->{sitename} || $self->_sitename($c),
        parent_sku      => $c->req->params->{parent_sku},
        parent_item_id  => $c->req->params->{parent_item_id},
    };
    unless ($p->{parent_sku} || $p->{parent_item_id}) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => 'parent_sku or parent_item_id required' }));
        $c->detach;
    }

    my $res = $self->_list_bom_lines($c, $p);
    unless ($res->{ok}) {
        $c->res->status(404);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ success => 0, error => $res->{error} }));
        $c->detach;
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_bom',
        "BOM list parent=$res->{parent_sku} lines=" . scalar(@{ $res->{lines} || [] }));
    $c->res->content_type('application/json');
    $c->res->body(JSON::encode_json({ success => 1, %$res }));
    $c->detach;
}

sub api_locations :Path('/Inventory/api/locations') :Args(0) {
    my ($self, $c) = @_;
    my $sitename = $c->req->params->{sitename} || $self->_sitename($c);
    my $schema   = $self->_schema($c);
    my $rs       = $schema->resultset('Accounting::InventoryLocation');

    # An older DB has no `code` column, and DBIC names every column it knows,
    # so the whole select fails with "Unknown column 'me.code'". Read only the
    # columns that are actually there. Answering "no locations" instead would
    # read as lost data to the person holding the container.
    my $src  = $rs->result_source;
    my $have = do { my %h = map { $_ => 1 } $src->columns; \%h };
    my @cols = grep { $have->{$_} } qw(id name code location_type);
    push @cols, 'description' if $have->{description};

    my @locations;
    my $err;
    eval {
        @locations = $rs->search(
            { sitename => $sitename, status => [ 'active', undef ] },
            { columns => \@cols, order_by => 'name' }
        )->all;
        1;
    } or $err = $@ || 'query failed';

    # An empty result is a legitimate answer (a site with no locations yet), not
    # a failure. Treating it as one reported "Could not read locations" with a
    # blank error, which reads as lost data to the person holding a container.
    # Only a real DBIC error is a failure here.
    if ($err) {
        $c->res->status(500);
        $c->res->content_type('application/json');
        $c->res->body(do { require JSON; JSON::encode_json({
            success => 0, error => "Could not read locations: $err", sitename => $sitename }) });
        $c->detach;
    }

    my @result = map {
        { id => $_->id, name => $_->name,
          code => ($have->{code} ? (eval { $_->code } // '') : ''),
          location_type => ($have->{location_type} ? (eval { $_->location_type } // '') : '') }
    } @locations;
    $c->res->content_type('application/json');
    $c->res->body(do { require JSON; JSON::encode_json(\@result) });
    $c->detach;
}

sub api_items_with_accounts :Path('/Inventory/api/items_with_accounts') :Args(0) {
    my ($self, $c) = @_;
    my $sitename = $c->req->params->{sitename} || $self->_sitename($c);
    my @items;
    eval {
        @items = $self->_schema($c)->resultset('Accounting::InventoryItem')->search(
            { sitename => $sitename, status => 'active' },
            { order_by => 'name' }
        )->all;
    };
    my @result = map { {
        id              => $_->id,
        name            => $_->name,
        sku             => $_->sku,
        unit_cost       => $_->unit_cost,
        expense_accno_id => $_->expense_accno_id,
    } } @items;
    $c->res->content_type('application/json');
    $c->res->body(do { require JSON; JSON::encode_json(\@result) });
    $c->detach;
}

sub api_stock :Path('/Inventory/api/stock') :Args(0) {
    my ($self, $c) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_stock', 'API: stock levels');

    my $sitename = $c->req->params->{sitename} || $self->_sitename($c);
    my $item_id  = $c->req->params->{item_id};
    my $schema   = $self->_schema($c);

    my %search;
    if ($item_id) {
        $search{'item.id'}       = $item_id;
        $search{'item.sitename'} = $sitename;
    } else {
        $search{'item.sitename'} = $sitename;
    }

    my @stock;
    eval {
        @stock = $schema->resultset('Accounting::InventoryStockLevel')->search(
            \%search,
            { join => ['item', 'location'] }
        );
    };

    my @result = map {
        {
            item_id           => $_->item_id,
            location_id       => $_->location_id,
            quantity_on_hand  => $_->quantity_on_hand,
            quantity_reserved => $_->quantity_reserved,
            quantity_on_order => $_->quantity_on_order,
            available         => $_->quantity_on_hand - $_->quantity_reserved,
        }
    } @stock;

    $c->res->content_type('application/json');
    $c->res->body(do {
        require JSON;
        JSON::encode_json(\@result);
    });
    $c->detach;
}

# =========================================================================
# SUPPLIER INVOICES
# =========================================================================

sub invoice_list :Path('/Inventory/invoice') :Args(0) {
    my ($self, $c) = @_;
    my $sitename = $self->_sitename($c);
    my @invoices;
    my $list_error;
    eval {
        @invoices = $self->_schema($c)->resultset('Accounting::InventorySupplierInvoice')->search(
            { 'me.sitename' => $sitename },
            { prefetch => 'supplier', order_by => { -desc => 'me.invoice_date' } }
        )->all;
    };
    $list_error = $@ if $@;
    my $today = Comserv::Util::AppTime->today_utc_ymd;
    $c->stash(
        invoices   => \@invoices,
        error_msg  => $list_error,
        sitename   => $sitename,
        today      => $today,
        template   => 'Inventory/invoice/list.tt',
    );
}

# Admin list of kept photo reads (debug backups). The page is a thin view: it
# calls /api/app/photo/reads, /rerun and /delete (Util::Inventory::PhotoRead).
sub photo_reads :Path('/Inventory/photo_reads') :Args(0) {
    my ($self, $c) = @_;
    my $api = $c->controller('Api');
    unless ($api && $api->_session_is_admin($c)) {
        $c->res->status(403);
        $c->res->body('Admins only.');
        return;
    }
    $c->stash(template => 'Inventory/photo_reads.tt');
}

sub invoice_new :Path('/Inventory/invoice/new') :Args(0) {
    my ($self, $c) = @_;
    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    if ($c->req->method eq 'POST') {
        my $params = $c->req->body_parameters;
        my $now    = $self->_now();

        my @line_items;
        my $total = 0;

        # Collect dynamic line rows: item_id_N, description_N, qty_N, cost_N, account_id_N
        my %lines_by_idx;
        for my $key (keys %$params) {
            if ($key =~ /^(item_id|description|quantity|unit_cost|account_id|location_id)_(\d+)$/) {
                $lines_by_idx{$2}{$1} = $params->{$key};
            }
        }

        my $saved_invoice;
        eval {
            $schema->txn_do(sub {
                my $tax_amt      = $params->{tax_amount}      || 0;
                my $shipping_amt = $params->{shipping_amount} || 0;
                my $discount_amt = $params->{discount_amount} || 0;

                my $invoice = $schema->resultset('Accounting::InventorySupplierInvoice')->create({
                    sitename             => $sitename,
                    supplier_id          => $params->{supplier_id},
                    invoice_number       => $params->{invoice_number},
                    invoice_date         => $params->{invoice_date},
                    due_date             => $params->{due_date}            || undef,
                    ap_account_id        => $params->{ap_account_id}       || undef,
                    tax_amount           => $tax_amt,
                    shipping_amount      => $shipping_amt,
                    discount_amount      => $discount_amt,
                    tax_account_id       => $params->{tax_account_id}      || undef,
                    shipping_account_id  => $params->{shipping_account_id} || undef,
                    discount_account_id  => $params->{discount_account_id} || undef,
                    status               => 'draft',
                    notes                => $params->{notes},
                    auto_pay             => $params->{auto_pay}            ? 1 : 0,
                    auto_pay_method      => $params->{auto_pay_method}     || undef,
                    created_by           => $c->session->{username} || 'system',
                    created_at           => $now,
                    updated_at           => $now,
                });

                my $line_total_sum = 0;
                for my $idx (sort { $a <=> $b } keys %lines_by_idx) {
                    my $l = $lines_by_idx{$idx};
                    next unless ($l->{item_id} || $l->{description});
                    my $qty  = $l->{quantity}  || 1;
                    my $cost = $l->{unit_cost} || 0;
                    my $lt   = $qty * $cost;
                    $line_total_sum += $lt;
                    $invoice->create_related('lines', {
                        item_id     => $l->{item_id}     || undef,
                        description => $l->{description} || undef,
                        quantity    => $qty,
                        unit_cost   => $cost,
                        line_total  => $lt,
                        account_id  => $l->{account_id}  || undef,
                        location_id => $l->{location_id} || undef,
                    });
                }

                my $grand_total = $line_total_sum + $tax_amt + $shipping_amt - $discount_amt;
                $invoice->update({ total_amount => $grand_total });
                $saved_invoice = $invoice;
            });
        };
        if ($@) {
            $c->stash->{error_msg} = "Failed to save invoice: $@";
            $c->stash->{submitted} = $c->req->body_parameters;
        } else {
            my $todo_created = 0;
            if ($saved_invoice) {
                my $supplier_name = '';
                eval {
                    my $sup = $schema->resultset('InventorySupplier')->find($saved_invoice->supplier_id);
                    $supplier_name = $sup->name if $sup;
                };
                $supplier_name ||= 'Unknown Supplier';

                my $inv_num   = $saved_invoice->invoice_number || ('#' . $saved_invoice->id);
                my $inv_total = sprintf('$%.2f', $saved_invoice->total_amount || 0);
                my $inv_date  = $saved_invoice->invoice_date || '';
                my $inv_url   = $c->uri_for('/Inventory/invoice/view', $saved_invoice->id);
                my $poster    = $c->session->{username} || 'system';
                my $now_date  = Comserv::Util::AppTime->today_utc_ymd;
                my $now_dt    = $self->_now;

                my $admin_user = eval {
                    $schema->resultset('Member')->search(
                        { roles => { -like => '%admin%' }, sitename => $sitename },
                        { rows => 1, order_by => 'username' }
                    )->single;
                };
                my $assignee = ($admin_user ? $admin_user->username : undef) || 'admin';

                eval {
                    $schema->resultset('Todo')->create({
                        subject              => "Review Draft Invoice: $supplier_name $inv_num $inv_total",
                        description          => "Draft supplier invoice entered by $poster on $inv_date.\n"
                                             . "Supplier: $supplier_name | Amount: $inv_total\n"
                                             . "Please verify details, assign GL accounts, and Post.\n"
                                             . "View invoice: $inv_url",
                        status               => 'todo',
                        priority             => 'medium',
                        developer            => $assignee,
                        sitename             => $sitename,
                        date_time_posted     => $now_dt,
                        username_of_poster   => $poster,
                        last_mod_by          => $poster,
                        last_mod_date        => $now_date,
                        parent_todo          => '',
                        estimated_man_hours  => 0,
                        accumulative_time    => '00:00:00',
                        group_of_poster      => 'admin',
                        project_code         => 'accounting',
                        share                => 0,
                    });
                    $todo_created = 1;
                };
                $c->log->warn("Failed to create accounting todo: $@") if $@;

                if ($admin_user) {
                    my $admin_email = eval { $admin_user->email } || '';
                    if ($admin_email) {
                        eval {
                            my $notifier = Comserv::Util::EmailNotification->new(logging => $self->logging);
                            $notifier->send_error_notification($c, $admin_email,
                                "Action Required: Draft Invoice $inv_num from $supplier_name",
                                "A new draft supplier invoice has been entered and requires accounting review.\n\n"
                                . "Supplier: $supplier_name\nInvoice #: $inv_num\nDate: $inv_date\nAmount: $inv_total\n"
                                . "Entered by: $poster\n\nView and post: $inv_url"
                            );
                        };
                        $c->log->warn("Failed to send accounting notification email: $@") if $@;
                    }
                }
            }

            my $todo_note = $todo_created ? ' An accounting review todo has been created.' : '';
            $c->flash->{success_msg} = 'Invoice saved as draft.' . $todo_note . ' Accounting will review before posting.';
            $c->res->redirect($c->uri_for('/Inventory/invoice'));
            return;
        }
    }

    my @suppliers;
    eval {
        my %seen_sup;
        @suppliers = grep { !$seen_sup{ lc($_->name) }++ }
            $schema->resultset('Accounting::InventorySupplier')->search(
                { sitename => $sitename, status => 'active' },
                { order_by => 'name' }
            )->all;
    };

    my @items;
    eval { @items = $schema->resultset('Accounting::InventoryItem')->search(
        { sitename => $sitename, status => 'active' }, { order_by => 'name' })->all };

    my @locations;
    eval { @locations = $schema->resultset('Accounting::InventoryLocation')->search(
        { sitename => $sitename }, { order_by => 'name' })->all };

    $c->stash(
        suppliers    => \@suppliers,
        items        => \@items,
        locations    => \@locations,
        coa_accounts => $self->_load_coa_accounts($c),
        sitename     => $sitename,
        today        => Comserv::Util::AppTime->today_utc_ymd,
        template     => 'Inventory/invoice/new.tt',
    );
}

sub invoice_edit :Path('/Inventory/invoice/edit') :Args(1) {
    my ($self, $c, $id) = @_;
    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my $invoice;
    eval { $invoice = $schema->resultset('Accounting::InventorySupplierInvoice')->find(
        $id, { prefetch => { lines => ['item'] } }) };

    unless ($invoice && $invoice->sitename eq $sitename) {
        $c->flash->{error_msg} = 'Invoice not found.';
        $c->res->redirect($c->uri_for('/Inventory/invoice'));
        return;
    }
    if ($invoice->status ne 'draft') {
        $c->flash->{error_msg} = 'Only draft invoices can be edited.';
        $c->res->redirect($c->uri_for('/Inventory/invoice/view', $id));
        return;
    }

    if ($c->req->method eq 'POST') {
        my $params = $c->req->body_parameters;
        my $now    = $self->_now();

        my %lines_by_idx;
        for my $key (keys %$params) {
            if ($key =~ /^(item_id|description|quantity|unit_cost|account_id|location_id|new_for_supplier|new_item_name)_(\d+)$/) {
                $lines_by_idx{$2}{$1} = $params->{$key};
            }
        }

        eval {
            $schema->txn_do(sub {
                my $tax_amt      = $params->{tax_amount}      || 0;
                my $shipping_amt = $params->{shipping_amount} || 0;
                my $discount_amt = $params->{discount_amount} || 0;

                $invoice->update({
                    supplier_id          => $params->{supplier_id},
                    invoice_number       => $params->{invoice_number},
                    invoice_date         => $params->{invoice_date},
                    due_date             => $params->{due_date}            || undef,
                    ap_account_id        => $params->{ap_account_id}       || undef,
                    tax_amount           => $tax_amt,
                    shipping_amount      => $shipping_amt,
                    discount_amount      => $discount_amt,
                    tax_account_id       => $params->{tax_account_id}      || undef,
                    shipping_account_id  => $params->{shipping_account_id} || undef,
                    discount_account_id  => $params->{discount_account_id} || undef,
                    notes                => $params->{notes},
                    updated_at           => $now,
                });

                $invoice->lines->delete_all;

                my $line_total_sum = 0;
                for my $idx (sort { $a <=> $b } keys %lines_by_idx) {
                    my $l = $lines_by_idx{$idx};
                    next unless ($l->{item_id} || $l->{description} || $l->{new_for_supplier});
                    if ($l->{new_for_supplier}) {
                        my $new_name = $l->{new_item_name} || $l->{description} || '';
                        $new_name =~ s/^\s+|\s+$//g;
                        die "Line needs a description to create a new item\n" unless length $new_name >= 2;
                        require Comserv::Model::AI2::InvoiceCreate;
                        my $brain = Comserv::Model::AI2::InvoiceCreate->new;
                        my $created = $brain->_create_chat_item($c, $schema, {
                            sitename    => $sitename,
                            user        => $c->session->{username} || 'ai',
                            name        => $new_name,
                            description => $l->{description} || $new_name,
                            unit_cost   => $l->{unit_cost},
                            supplier_id => $params->{supplier_id},
                        });
                        die "Could not create the inventory item\n" unless $created && $created->{id};
                        $l->{item_id} = $created->{id};
                        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__,
                            'invoice_edit', "new item #$created->{id} '$new_name' for supplier $params->{supplier_id} on invoice $id");
                    }
                    my $qty  = $l->{quantity}  || 1;
                    my $cost = $l->{unit_cost} || 0;
                    my $lt   = $qty * $cost;
                    $line_total_sum += $lt;
                    $invoice->create_related('lines', {
                        item_id     => $l->{item_id}     || undef,
                        description => $l->{description} || undef,
                        quantity    => $qty,
                        unit_cost   => $cost,
                        line_total  => $lt,
                        account_id  => $l->{account_id}  || undef,
                        location_id => $l->{location_id} || undef,
                    });
                }

                my $grand_total = $line_total_sum + $tax_amt + $shipping_amt - $discount_amt;
                $invoice->update({ total_amount => $grand_total });
            });
        };
        if ($@) {
            $c->stash->{error_msg} = "Failed to update invoice: $@";
        } else {
            $c->flash->{success_msg} = 'Invoice updated.';
            $c->res->redirect($c->uri_for('/Inventory/invoice/view', $id));
            return;
        }
    }

    my @suppliers;
    eval { @suppliers = $schema->resultset('Accounting::InventorySupplier')->search(
        { sitename => $sitename }, { order_by => 'name' })->all };
    my @items;
    eval { @items = $schema->resultset('Accounting::InventoryItem')->search(
        { sitename => $sitename, status => 'active' }, { order_by => 'name' })->all };
    my @locations;
    eval { @locations = $schema->resultset('Accounting::InventoryLocation')->search(
        { sitename => $sitename }, { order_by => 'name' })->all };

    $c->stash(
        invoice      => $invoice,
        suppliers    => \@suppliers,
        items        => \@items,
        locations    => \@locations,
        coa_accounts => $self->_load_coa_accounts($c),
        sitename     => $sitename,
        today        => Comserv::Util::AppTime->today_utc_ymd,
        template     => 'Inventory/invoice/edit.tt',
    );
}

sub invoice_post :Path('/Inventory/invoice/post') :Args(1) {
    my ($self, $c, $id) = @_;
    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my $invoice;
    eval { $invoice = $schema->resultset('Accounting::InventorySupplierInvoice')->find(
        $id, { prefetch => { lines => ['item'] } }) };

    unless ($invoice && $invoice->sitename eq $sitename) {
        $c->flash->{error_msg} = 'Invoice not found.';
        $c->res->redirect($c->uri_for('/Inventory/invoice'));
        return;
    }
    if ($invoice->status ne 'draft') {
        $c->flash->{error_msg} = 'Invoice is already posted.';
        $c->res->redirect($c->uri_for('/Inventory/invoice/view', $id));
        return;
    }

    eval {
        $schema->txn_do(sub {
            my $ref = 'INV-' . ($invoice->invoice_number || $invoice->id);

            # Ensure a default location exists for this site so stock always posts
            my $default_loc;
            eval {
                ($default_loc) = $schema->resultset('Accounting::InventoryLocation')->search(
                    { sitename => $sitename, name => 'Default' }
                )->all;
                unless ($default_loc) {
                    $default_loc = $schema->resultset('Accounting::InventoryLocation')->create({
                        sitename => $sitename,
                        name     => 'Default',
                        status   => 'active',
                    });
                }
            };
            die "Cannot resolve Default location: $@" if $@ || !$default_loc;

            my (@stock_log, $stock_updated, $stock_skipped);
            for my $line ($invoice->lines->all) {
                my $item_nm = $line->description || 'line #' . ($line->id || '?');
                unless ($line->item_id) {
                    push @stock_log, "$item_nm: skipped (no item_id — link item in invoice edit)";
                    $stock_skipped++;
                    next;
                }
                my $line_ref = $ref . '-L' . ($line->id || 0);
                my $already = eval {
                    $schema->resultset('Accounting::InventoryTransaction')->search({
                        item_id          => $line->item_id,
                        transaction_type => 'receive',
                        reference_number => { -in => [ $ref, $line_ref ] },
                    })->count;
                };
                if ($@) {
                    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'invoice_post',
                        "receive lookup failed: $@");
                }
                if ($already) {
                    push @stock_log, "$item_nm: skipped (already received)";
                    $stock_skipped++;
                    next;
                }
                my $loc_id = $line->location_id || $default_loc->id;

                my ($sl, $sl_err);
                eval {
                    $sl = $schema->resultset('Accounting::InventoryStockLevel')->find({
                        item_id => $line->item_id, location_id => $loc_id
                    });
                    unless ($sl) {
                        $sl = $schema->resultset('Accounting::InventoryStockLevel')->create({
                            item_id           => $line->item_id,
                            location_id       => $loc_id,
                            quantity_on_hand  => 0,
                            quantity_reserved => 0,
                            quantity_on_order => 0,
                        });
                    }
                };
                $sl_err = $@ if $@;
                if ($sl) {
                    my $old_qty = $sl->quantity_on_hand || 0;
                    $sl->update({ quantity_on_hand => $old_qty + $line->quantity });
                    if (defined $line->unit_cost && $line->unit_cost > 0) {
                        my $priced = eval {
                            my $item_row = $schema->resultset('Accounting::InventoryItem')->find($line->item_id);
                            $item_row->update({
                                unit_cost  => $line->unit_cost,
                                updated_at => $self->_now(),
                            }) if $item_row;
                            1;
                        };
                        if (!$priced) {
                            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                                'invoice_post', "unit_cost update failed for item " . $line->item_id . ": $@");
                        }
                    }
                    push @stock_log, "$item_nm: $old_qty → " . ($old_qty + $line->quantity);
                    $stock_updated++;
                } else {
                    push @stock_log, "$item_nm: STOCK ERROR — $sl_err";
                    $stock_skipped++;
                }

                eval {
                    $schema->resultset('Accounting::InventoryTransaction')->create({
                        item_id          => $line->item_id,
                        location_id      => $loc_id,
                        transaction_type => 'receive',
                        quantity         => $line->quantity,
                        unit_cost        => $line->unit_cost,
                        reference_number => $ref,
                        sitename         => $sitename,
                        performed_by     => $c->session->{username} || 'system',
                        transaction_date => $invoice->invoice_date,
                        created_at       => $self->_now(),
                    });
                };
                warn "InventoryTransaction create error: $@" if $@;
            }
            $c->stash->{_stock_log}     = \@stock_log;
            $c->stash->{_stock_updated} = $stock_updated || 0;
            $c->stash->{_stock_skipped} = $stock_skipped || 0;

            if ($invoice->ap_account_id && $invoice->total_amount > 0) {
                my $gl = $schema->resultset('Accounting::GlEntry')->create({
                    sitename    => $sitename,
                    reference   => 'AP-' . ($invoice->invoice_number || $invoice->id),
                    entry_type  => 'AP',
                    description => 'Supplier Invoice ' . ($invoice->invoice_number || ''),
                    post_date   => $invoice->invoice_date,
                    approved    => 1,
                });

                $gl->create_related('lines', {
                    account_id => $invoice->ap_account_id,
                    amount     => -$invoice->total_amount,
                    memo       => 'AP ' . ($invoice->invoice_number || ''),
                });

                for my $line ($invoice->lines->all) {
                    next unless $line->account_id;
                    $gl->create_related('lines', {
                        account_id => $line->account_id,
                        amount     => $line->line_total,
                        memo       => $line->description || 'Item ' . ($line->item_id || ''),
                    });
                }

                if ($invoice->tax_amount && $invoice->tax_amount > 0 && $invoice->tax_account_id) {
                    $gl->create_related('lines', {
                        account_id => $invoice->tax_account_id,
                        amount     => $invoice->tax_amount,
                        memo       => 'Tax',
                    });
                }
                if ($invoice->shipping_amount && $invoice->shipping_amount > 0 && $invoice->shipping_account_id) {
                    $gl->create_related('lines', {
                        account_id => $invoice->shipping_account_id,
                        amount     => $invoice->shipping_amount,
                        memo       => 'Shipping',
                    });
                }
                if ($invoice->discount_amount && $invoice->discount_amount > 0 && $invoice->discount_account_id) {
                    $gl->create_related('lines', {
                        account_id => $invoice->discount_account_id,
                        amount     => -$invoice->discount_amount,
                        memo       => 'Supplier Discount',
                    });
                }

                $invoice->update({ gl_entry_id => $gl->id });
            }

            $invoice->update({ status => 'posted' });
        });
    };
    if ($@) {
        $c->flash->{error_msg} = "Failed to post invoice: $@";
    } else {
        my $upd  = $c->stash->{_stock_updated} || 0;
        my $skip = $c->stash->{_stock_skipped} || 0;
        my $log  = join(' | ', @{ $c->stash->{_stock_log} || [] });
        $c->flash->{success_msg} = "Invoice posted. Stock: $upd item(s) updated, $skip skipped."
            . ($log ? " Detail: $log" : '');
    }
    $c->res->redirect($c->uri_for('/Inventory/invoice/view', $id));
}

sub invoice_reprocess_stock :Path('/Inventory/invoice/reprocess_stock') :Args(1) {
    my ($self, $c, $id) = @_;
    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my $invoice;
    eval { $invoice = $schema->resultset('Accounting::InventorySupplierInvoice')->find(
        $id, { prefetch => { lines => ['item'] } }) };

    unless ($invoice && $invoice->sitename eq $sitename) {
        $c->flash->{error_msg} = 'Invoice not found.';
        return $c->res->redirect($c->uri_for('/Inventory/invoice'));
    }

    my $ref = 'INV-' . ($invoice->invoice_number || $invoice->id);
    my ($added, $skipped, @log);

    eval {
        $schema->txn_do(sub {
            my $default_loc = $schema->resultset('Accounting::InventoryLocation')->find_or_create(
                { sitename => $sitename, name => 'Default' },
                { key => 'sitename_name' }
            );

            for my $line ($invoice->lines->all) {
                next unless $line->item_id;
                my $loc_id  = $line->location_id || $default_loc->id;
                my $item_nm = $line->item ? $line->item->name : "item #${\$line->item_id}";

                # Skip if a 'receive' transaction already exists for this item+invoice
                my $already = $schema->resultset('Accounting::InventoryTransaction')->search({
                    item_id          => $line->item_id,
                    location_id      => $loc_id,
                    transaction_type => 'receive',
                    reference_number => $ref,
                })->count;

                if ($already) {
                    push @log, "$item_nm: skipped (transaction already exists)";
                    $skipped++;
                    next;
                }

                my $sl = $schema->resultset('Accounting::InventoryStockLevel')->find_or_create(
                    { item_id => $line->item_id, location_id => $loc_id },
                    { key => 'item_id_location_id' }
                );
                $sl->update({ quantity_on_hand => ($sl->quantity_on_hand || 0) + $line->quantity });

                $schema->resultset('Accounting::InventoryTransaction')->create({
                    item_id          => $line->item_id,
                    location_id      => $loc_id,
                    transaction_type => 'receive',
                    quantity         => $line->quantity,
                    unit_cost        => $line->unit_cost,
                    reference_number => $ref,
                    sitename         => $sitename,
                    performed_by     => $c->session->{username} || 'system',
                    transaction_date => $invoice->invoice_date,
                    created_at       => $self->_now(),
                });

                push @log, "$item_nm: +${\$line->quantity} @ location $loc_id";
                $added++;
            }
        });
    };

    if ($@) {
        $c->flash->{error_msg} = "Stock reprocess failed: $@";
    } else {
        $c->flash->{success_msg} = "Stock reprocessed: $added lines added, $skipped skipped. "
            . join(' | ', @log);
    }
    $c->res->redirect($c->uri_for('/Inventory/invoice/view', $id));
}

sub invoice_create_gl :Path('/Inventory/invoice/create_gl') :Args(1) {
    my ($self, $c, $id) = @_;
    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my $invoice;
    eval { $invoice = $schema->resultset('Accounting::InventorySupplierInvoice')->find(
        $id, { prefetch => { lines => 'item' } }) };

    unless ($invoice && $invoice->sitename eq $sitename) {
        $c->flash->{error_msg} = 'Invoice not found.';
        return $c->res->redirect($c->uri_for('/Inventory/invoice'));
    }
    if ($invoice->gl_entry_id) {
        $c->flash->{error_msg} = 'GL entry already exists for this invoice (GL #' . $invoice->gl_entry_id . ').';
        return $c->res->redirect($c->uri_for('/Inventory/invoice/view', $id));
    }

    # Find AP account: prefer invoice's own, fall back to first COA account starting with '2'
    my $ap_acct_id = $invoice->ap_account_id;
    unless ($ap_acct_id) {
        my $ap = eval { $schema->resultset('Accounting::CoaAccount')->search(
            # Site-scoped: this site's rows PLUS global (NULL/empty) rows.
            # Unscoped, this could pick ANOTHER site's AP account and post GL
            # to the wrong entity.
            [
                { accno => { -like => '2%' }, sitename => $sitename, obsolete => 0 },
                { accno => { -like => '2%' }, sitename => undef,     obsolete => 0 },
                { accno => { -like => '2%' }, sitename => '',        obsolete => 0 },
            ],
            { order_by => 'accno', rows => 1 }
        )->single };
        $ap_acct_id = $ap->id if $ap;
    }

    unless ($ap_acct_id) {
        $c->flash->{error_msg} = 'No Accounts Payable account found. Please seed COA accounts first.';
        return $c->res->redirect($c->uri_for('/Inventory/invoice/view', $id));
    }

    eval {
        $schema->txn_do(sub {
            my $gl = $schema->resultset('Accounting::GlEntry')->create({
                sitename    => $sitename,
                reference   => 'AP-' . ($invoice->invoice_number || $invoice->id),
                entry_type  => 'AP',
                description => 'Supplier Invoice ' . ($invoice->invoice_number || ''),
                post_date   => $invoice->invoice_date,
                approved    => 1,
            });

            $gl->create_related('lines', {
                account_id => $ap_acct_id,
                amount     => -$invoice->total_amount,
                memo       => 'AP ' . ($invoice->invoice_number || ''),
                sort_order => 1,
            });

            my $sort = 2;
            for my $line ($invoice->lines->all) {
                my $acct_id = $line->account_id;
                unless ($acct_id) {
                    my $exp = eval { $schema->resultset('Accounting::CoaAccount')->search(
                        # Site-scoped (see AP lookup above): never fall back
                        # to another site's expense account.
                        [
                            { accno => { -like => '5%' }, sitename => $sitename, obsolete => 0 },
                            { accno => { -like => '5%' }, sitename => undef,     obsolete => 0 },
                            { accno => { -like => '5%' }, sitename => '',        obsolete => 0 },
                        ],
                        { order_by => 'accno', rows => 1 }
                    )->single };
                    $acct_id = $exp->id if $exp;
                }
                next unless $acct_id;
                $gl->create_related('lines', {
                    account_id => $acct_id,
                    amount     => $line->line_total,
                    memo       => $line->description || 'Invoice line',
                    sort_order => $sort++,
                });
            }

            $invoice->update({ gl_entry_id => $gl->id });

            # Payment GL: if invoice is paid, also record DR AP / CR clearing
            if (($invoice->status || '') eq 'paid' && $invoice->total_amount > 0) {
                my $pay_gl = $schema->resultset('Accounting::GlEntry')->create({
                    sitename    => $sitename,
                    reference   => 'PAY-' . ($invoice->invoice_number || $invoice->id),
                    entry_type  => 'general',
                    description => 'Payment: ' . ($invoice->invoice_number || '') . ' (via points)',
                    post_date   => $invoice->invoice_date,
                    approved    => 1,
                });
                $pay_gl->create_related('lines', {
                    account_id => $ap_acct_id,
                    amount     => $invoice->total_amount,
                    memo       => 'Clear AP — payment received',
                    sort_order => 1,
                });
                # CR side: find Points/Equity clearing account (3xxx) or use AP account as memo-only
                my $pts_acct = eval { $schema->resultset('Accounting::CoaAccount')->search(
                    # Site-scoped (see AP lookup above).
                    [
                        { accno => { -like => '3%' }, sitename => $sitename, obsolete => 0 },
                        { accno => { -like => '3%' }, sitename => undef,     obsolete => 0 },
                        { accno => { -like => '3%' }, sitename => '',        obsolete => 0 },
                    ],
                    { order_by => 'accno', rows => 1 }
                )->single };
                if ($pts_acct) {
                    $pay_gl->create_related('lines', {
                        account_id => $pts_acct->id,
                        amount     => -$invoice->total_amount,
                        memo       => 'Points payment clearing',
                        sort_order => 2,
                    });
                }
            }
        });
    };

    if ($@) {
        $c->flash->{error_msg} = "GL creation failed: $@";
    } else {
        $c->flash->{success_msg} = 'GL entry created successfully.';
    }
    $c->res->redirect($c->uri_for('/Inventory/invoice/view', $id));
}

sub invoice_view :Path('/Inventory/invoice/view') :Args(1) {
    my ($self, $c, $id) = @_;
    my $invoice;
    eval {
        $invoice = $self->_schema($c)->resultset('Accounting::InventorySupplierInvoice')->find(
            $id, { prefetch => ['supplier', 'ap_account', 'tax_account', 'shipping_account',
                                'discount_account', { lines => ['item', 'account', 'location'] }] }
        );
    };
    unless ($invoice) {
        $c->flash->{error_msg} = 'Invoice not found';
        $c->res->redirect($c->uri_for('/Inventory/invoice'));
        return;
    }
    $c->stash(invoice => $invoice, template => 'Inventory/invoice/view.tt');
}

sub invoice_pay_points :Path('/Inventory/invoice/pay_points') :Args(1) {
    my ($self, $c, $id) = @_;
    return $c->res->redirect($c->uri_for('/user/login')) unless $c->session->{username};

    my $schema   = $self->_schema($c);
    my $sitename = $self->_sitename($c);
    my $invoice;
    eval { $invoice = $schema->resultset('Accounting::InventorySupplierInvoice')->find($id) };
    unless ($invoice && $invoice->sitename eq $sitename) {
        $c->flash->{error_msg} = 'Invoice not found';
        return $c->res->redirect($c->uri_for('/Inventory/invoice'));
    }
    unless ($invoice->status eq 'outstanding') {
        $c->flash->{error_msg} = 'Invoice is not outstanding';
        return $c->res->redirect($c->uri_for('/Inventory/invoice/view/' . $id));
    }

    my $amount     = $invoice->total_amount;
    my $auto_pay   = $c->req->body_parameters->{auto_pay} ? 1 : 0;
    my $CSC_ADMIN  = 178;
    my $err_msg;

    eval {
        my $ps = Comserv::Util::PointSystem->new(c => $c);
        my $user_id = $c->session->{user_id};
        my ($ok, $err) = $ps->debit(
            user_id          => $user_id,
            amount           => $amount,
            transaction_type => 'hosting_payment',
            description      => 'Invoice ' . $invoice->invoice_number . ' — CAD ' . $amount,
            reference_type   => 'supplier_invoice',
            reference_id     => $id,
        );
        if ($ok) {
            $ps->credit(
                user_id          => $CSC_ADMIN,
                amount           => $amount,
                transaction_type => 'hosting_income',
                description      => 'Payment from ' . $sitename . ' — ' . $invoice->invoice_number,
                reference_type   => 'supplier_invoice',
                reference_id     => $id,
            );
            $invoice->update({ status => 'paid' });

            # Update the corresponding CSC customer invoice (AR) to paid
            eval {
                my $csc_inv = $schema->resultset('Accounting::InventoryCustomerInvoice')->search({
                    sitename       => 'CSC',
                    invoice_number => $invoice->invoice_number,
                })->single;
                if ($csc_inv) {
                    my %upd = (
                        payment_status => 'paid',
                        amount_paid    => $amount,
                    );
                    eval { $upd{points_redeemed} = $amount };
                    $csc_inv->update(\%upd);
                }
            };
            $c->log->warn("CSC AR invoice update failed: $@") if $@;

            if ($auto_pay) {
                my $ha = $schema->resultset('Accounting::HostingAccount')->search({ sitename => $sitename })->single;
                $ha->update({ auto_pay => 1 }) if $ha;
            }

            # Mark paid_at on the hosting_account so CSC dashboard can show it
            eval {
                my $ha = $schema->resultset('Accounting::HostingAccount')->search({ sitename => $sitename })->single;
                if ($ha) {
                    my $note = 'PAID:' . $invoice->invoice_number . ':' . Comserv::Util::AppTime->today_utc_ymd;
                    my $existing = $ha->notes || '';
                    $ha->update({ notes => $existing ? "$existing\n$note" : $note });
                }
            };

            # Email both CSC and the paying SiteName
            eval {
                my $ha = $schema->resultset('Accounting::HostingAccount')->search({ sitename => $sitename })->single;
                my $notifier = Comserv::Util::EmailNotification->new(logging => $self->logging);
                $notifier->send_invoice_payment_notification($c,
                    invoice_number => $invoice->invoice_number,
                    invoice_id     => $id,
                    sitename       => $sitename,
                    amount         => $amount,
                    points         => $amount,
                    contact_email  => ($ha ? $ha->contact_email : undef),
                );
            };

            $c->flash->{success_msg} = sprintf(
                'Paid %s pts for invoice %s. CSC has been notified.', $amount, $invoice->invoice_number);
        } else {
            $err_msg = "Insufficient points: $err";
        }
    };
    $err_msg ||= "Payment error: $@" if $@;
    $c->flash->{error_msg} = $err_msg if $err_msg;

    $c->res->redirect($c->uri_for('/Inventory/invoice/view/' . $id));
}

sub process_auto_pay :Path('/Inventory/invoice/process_auto_pay') :Args(0) {
    my ($self, $c) = @_;
    return $c->res->redirect($c->uri_for('/user/login')) unless $c->session->{username};

    my $schema   = $self->_schema($c);
    my $sitename = $self->_sitename($c);
    my $today    = Comserv::Util::AppTime->today_utc_ymd;
    my $confirmed_id = $c->req->body_parameters->{invoice_id};

    if ($confirmed_id) {
        my $inv;
        eval { $inv = $schema->resultset('Accounting::InventorySupplierInvoice')->find($confirmed_id) };
        if ($inv && $inv->sitename eq $sitename && $inv->auto_pay && $inv->status ne 'paid') {
            eval {
                $inv->update({ status => 'paid', updated_at => $self->_now });

                my $csc_inv = $schema->resultset('Accounting::InventoryCustomerInvoice')->search({
                    sitename       => 'CSC',
                    invoice_number => $inv->invoice_number,
                })->single;
                if ($csc_inv) {
                    $csc_inv->update({
                        payment_status => 'paid',
                        amount_paid    => $inv->total_amount,
                    });
                }
            };
            if ($@) {
                $c->flash->{error_msg} = "Error confirming auto-pay: $@";
            } else {
                $c->flash->{success_msg} = 'Auto-pay confirmed for invoice ' . $inv->invoice_number . '.';
            }
        } else {
            $c->flash->{error_msg} = 'Invoice not found or not eligible for auto-pay confirmation.';
        }
        $c->res->redirect($c->uri_for('/Inventory/invoice'));
        return;
    }

    # Show list of auto-pay invoices needing confirmation (past due date)
    my @due_invoices;
    eval {
        @due_invoices = $schema->resultset('Accounting::InventorySupplierInvoice')->search(
            {
                sitename => $sitename,
                auto_pay => 1,
                status   => { '!=' => 'paid' },
                due_date => { '<=' => $today },
            },
            { prefetch => 'supplier', order_by => 'due_date' }
        )->all;
    };

    $c->stash(
        auto_pay_invoices => \@due_invoices,
        sitename          => $sitename,
        today             => $today,
        template          => 'Inventory/invoice/auto_pay_confirm.tt',
    );
}

# =========================================================================
# Mark Paid by Shanta — admin marks a supplier invoice as paid by Shanta
# personally (debit card, cash, etc.) and credits Shanta's point account
# as compensation.  For pre-point-system invoices: mark paid only.
# =========================================================================

sub invoice_paid_by_shanta :Path('/Inventory/invoice/paid_by_shanta') :Args(1) {
    my ($self, $c, $id) = @_;

    unless ($c->session->{is_admin}) {
        $c->flash->{error_msg} = 'Admin access required';
        return $c->res->redirect($c->uri_for('/Inventory/invoice/view/' . $id));
    }

    my $schema   = $self->_schema($c);
    my $sitename = $self->_sitename($c);
    my $invoice;
    eval { $invoice = $schema->resultset('Accounting::InventorySupplierInvoice')->find($id) };
    unless ($invoice) {
        $c->flash->{error_msg} = 'Invoice not found';
        return $c->res->redirect($c->uri_for('/Inventory/invoice'));
    }

    my $params         = $c->req->body_parameters;
    my $payment_note   = $params->{payment_note}   || '';
    my $pre_point      = $params->{pre_point_system} ? 1 : 0;
    my $amount         = $invoice->total_amount + 0;
    my $SHANTA_USER_ID = 178;

    my $notes_suffix = ' — Paid by Shanta';
    $notes_suffix   .= " ($payment_note)" if $payment_note;
    $notes_suffix   .= ' [pre-point-system: no point credit]' if $pre_point;
    my $existing_notes = $invoice->notes || '';

    eval {
        $schema->txn_do(sub {
            $invoice->update({
                status => 'paid',
                notes  => $existing_notes
                        ? "$existing_notes\n$notes_suffix"
                        : $notes_suffix,
            });

            unless ($pre_point) {
                require Comserv::Util::PointSystem;
                my $ps = Comserv::Util::PointSystem->new(c => $c);
                $ps->credit(
                    user_id          => $SHANTA_USER_ID,
                    amount           => $amount,
                    transaction_type => 'infrastructure_reimbursement',
                    description      => 'Reimbursement: invoice ' . ($invoice->invoice_number || $id)
                                      . ' paid by Shanta'
                                      . ($payment_note ? " ($payment_note)" : ''),
                    reference_type   => 'supplier_invoice',
                    reference_id     => $id,
                );
            }
        });
    };
    if ($@) {
        $c->flash->{error_msg} = "Error marking paid: $@";
    } else {
        $c->flash->{success_msg} = $pre_point
            ? "Invoice marked paid (pre-point-system — no point credit)."
            : sprintf("Invoice marked paid. Shanta credited %.2f pts.", $amount);
    }

    $c->res->redirect($c->uri_for('/Inventory/invoice/view/' . $id));
}

# =========================================================================
# CUSTOMER INVOICES (AR / Sales)
# =========================================================================

sub _next_customer_invoice_number {
    my ($self, $c, $sitename) = @_;
    my $count = 0;
    eval {
        $count = $self->_schema($c)->resultset('Accounting::InventoryCustomerInvoice')->search(
            { sitename => $sitename }
        )->count;
    };
    return sprintf('INV-%s-%04d', uc(substr($sitename, 0, 4)), $count + 1);
}

sub customer_invoice_list :Path('/Inventory/sales') :Args(0) {
    my ($self, $c) = @_;
    my $sitename = $self->_sitename($c);
    my @invoices;
    my $err;
    eval {
        @invoices = $self->_schema($c)->resultset('Accounting::InventoryCustomerInvoice')->search(
            { 'me.sitename' => $sitename },
            { prefetch => ['lines'], order_by => { -desc => 'me.invoice_date' } }
        )->all;
    };
    $err = $@ if $@;
    $c->stash(
        invoices  => \@invoices,
        error_msg => $err,
        sitename  => $sitename,
        template  => 'Inventory/sales/list.tt',
    );
}

sub customer_invoice_new :Path('/Inventory/sales/new') :Args(0) {
    my ($self, $c) = @_;
    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my $prefill_order;
    if (my $order_id = $c->req->params->{from_order}) {
        eval {
            $prefill_order = $schema->resultset('Accounting::InventoryCustomerOrder')->find(
                $order_id, { prefetch => { lines => 'item' } }
            );
        };
    }

    if ($c->req->method eq 'POST') {
        my $params = $c->req->body_parameters;
        my $now    = $self->_now();

        my %lines_by_idx;
        for my $key (keys %$params) {
            if ($key =~ /^(item_id|description|quantity|unit_price|unit_cost|income_account_id|cogs_account_id|inventory_account_id|notes_line)_(\d+)$/) {
                $lines_by_idx{$2}{$1} = $params->{$key};
            }
        }

        eval {
            $schema->txn_do(sub {
                my $tax_amt = $params->{tax_amount} || 0;
                my $inv_num = $params->{invoice_number}
                    || $self->_next_customer_invoice_number($c, $sitename);

                my $invoice = $schema->resultset('Accounting::InventoryCustomerInvoice')->create({
                    sitename          => $sitename,
                    customer_order_id => $params->{customer_order_id} || undef,
                    customer_name     => $params->{customer_name},
                    customer_email    => $params->{customer_email} || undef,
                    invoice_number    => $inv_num,
                    invoice_date      => $params->{invoice_date},
                    due_date          => $params->{due_date} || undef,
                    tax_amount        => $tax_amt,
                    status            => 'draft',
                    ar_account_id     => $params->{ar_account_id}     || undef,
                    income_account_id => $params->{income_account_id} || undef,
                    tax_account_id    => $params->{tax_account_id}    || undef,
                    notes             => $params->{notes},
                    created_by        => $c->session->{username} || 'system',
                    created_at        => $now,
                    updated_at        => $now,
                });

                my $line_sum = 0;
                for my $idx (sort { $a <=> $b } keys %lines_by_idx) {
                    my $l = $lines_by_idx{$idx};
                    next unless ($l->{item_id} || $l->{description});
                    my $qty   = $l->{quantity}   || 1;
                    my $price = $l->{unit_price} || 0;
                    my $lt    = $qty * $price;
                    $line_sum += $lt;

                    my ($inc_id, $cogs_id, $inv_id);
                    if ($l->{item_id}) {
                        my $item = eval { $schema->resultset('Accounting::InventoryItem')->find($l->{item_id}) };
                        if ($item) {
                            $inc_id  = $l->{income_account_id}    || $item->income_accno_id     || undef;
                            $cogs_id = $l->{cogs_account_id}      || $item->expense_accno_id    || undef;
                            $inv_id  = $l->{inventory_account_id} || $item->inventory_accno_id  || undef;
                        }
                    }

                    $invoice->create_related('lines', {
                        item_id              => $l->{item_id}     || undef,
                        description          => $l->{description} || undef,
                        quantity             => $qty,
                        unit_price           => $price,
                        unit_cost            => $l->{unit_cost}   || undef,
                        line_total           => $lt,
                        income_account_id    => $inc_id,
                        cogs_account_id      => $cogs_id,
                        inventory_account_id => $inv_id,
                        notes                => $l->{notes_line}  || undef,
                    });
                }

                $invoice->update({ total_amount => $line_sum + $tax_amt });
            });
        };
        if ($@) {
            $c->stash->{error_msg}  = "Failed to save invoice: $@";
            $c->stash->{submitted}  = $params;
        } else {
            $c->flash->{success_msg} = 'Sales invoice saved as draft.';
            $c->res->redirect($c->uri_for('/Inventory/sales'));
            return;
        }
    }

    my @items;
    eval {
        @items = $schema->resultset('Accounting::InventoryItem')->search(
            { sitename => $sitename, status => 'active' },
            { order_by => 'name' }
        )->all;
    };

    my @orders;
    eval {
        @orders = $schema->resultset('Accounting::InventoryCustomerOrder')->search(
            { sitename => $sitename, status => { -in => ['confirmed', 'pending'] } },
            { order_by => { -desc => 'created_at' } }
        )->all;
    };

    $c->stash(
        items         => \@items,
        orders        => \@orders,
        prefill_order => $prefill_order,
        coa_accounts  => $self->_load_coa_accounts($c),
        sitename      => $sitename,
        today         => Comserv::Util::AppTime->today_utc_ymd,
        template      => 'Inventory/sales/new.tt',
    );
}

sub customer_invoice_view :Path('/Inventory/sales/view') :Args(1) {
    my ($self, $c, $id) = @_;
    my $invoice;
    eval {
        $invoice = $self->_schema($c)->resultset('Accounting::InventoryCustomerInvoice')->find(
            $id, { prefetch => ['customer_order', 'ar_account', 'income_account', 'tax_account',
                                { lines => ['item', 'income_account', 'cogs_account'] }] }
        );
    };
    unless ($invoice) {
        $c->flash->{error_msg} = 'Invoice not found';
        $c->res->redirect($c->uri_for('/Inventory/sales'));
        return;
    }
    $c->stash(invoice => $invoice, template => 'Inventory/sales/view.tt');
}

sub customer_invoice_post :Path('/Inventory/sales/post') :Args(1) {
    my ($self, $c, $id) = @_;
    my $schema   = $self->_schema($c);
    my $sitename = $self->_sitename($c);
    my $now      = $self->_now();

    eval {
        $schema->txn_do(sub {
            my $invoice = $schema->resultset('Accounting::InventoryCustomerInvoice')->find(
                $id, { prefetch => { lines => 'item' } }
            );
            die "Invoice not found\n" unless $invoice;
            die "Invoice is already posted\n" if $invoice->status eq 'posted';

            my @gl_lines;
            my $total_sales = 0;

            for my $line ($invoice->lines->all) {
                my $lt      = $line->line_total || 0;
                my $cost    = ($line->unit_cost || 0) * ($line->quantity || 1);
                $total_sales += $lt;

                my $inc_id  = $line->income_account_id    || $invoice->income_account_id;
                my $cogs_id = $line->cogs_account_id;
                my $inv_id  = $line->inventory_account_id;

                if ($inc_id && $lt > 0) {
                    push @gl_lines,
                        { accno_id => $invoice->ar_account_id, amount =>  $lt, memo => 'AR - ' . ($line->description || 'sale') },
                        { accno_id => $inc_id,                 amount => -$lt, memo => 'Income - ' . ($line->description || 'sale') };
                }

                if ($cogs_id && $inv_id && $cost > 0) {
                    push @gl_lines,
                        { accno_id => $cogs_id, amount =>  $cost, memo => 'COGS - ' . ($line->description || '') },
                        { accno_id => $inv_id,  amount => -$cost, memo => 'Inventory credit - ' . ($line->description || '') };
                }

                if ($line->item_id) {
                    my $sold_item = eval { $schema->resultset('Accounting::InventoryItem')->find($line->item_id) };

                    if ($sold_item && $sold_item->is_assemblable) {
                        # For assemblable (3D-printed / assembled) items: deduct BOM components
                        # instead of the finished item (printed-on-demand — no finished stock).
                        my $qty_multiplier = $line->quantity || 1;
                        my @bom = eval {
                            $schema->resultset('Accounting::InventoryItemBOM')->search(
                                { parent_item_id => $line->item_id },
                                { prefetch => 'component_item' }
                            )->all;
                        };
                        for my $bom_line (@bom) {
                            next unless $bom_line->component_item_id;
                            my $comp_qty = ($bom_line->quantity || 0)
                                         * $qty_multiplier
                                         * (1 + ($bom_line->scrap_factor || 0));

                            my $comp_sl = $schema->resultset('Accounting::InventoryStockLevel')->find(
                                { item_id => $bom_line->component_item_id }
                            );
                            if ($comp_sl) {
                                my $new_qty = ($comp_sl->quantity_on_hand || 0) - $comp_qty;
                                $comp_sl->update({ quantity_on_hand => $new_qty });
                            }
                            my $comp_name = eval { $bom_line->component_item->name } || 'component';
                            $schema->resultset('Accounting::InventoryTransaction')->create({
                                item_id          => $bom_line->component_item_id,
                                sitename         => $sitename,
                                transaction_type => 'use',
                                quantity         => $comp_qty,
                                unit_cost        => eval { $bom_line->component_item->unit_cost } || undef,
                                reference_number => $invoice->invoice_number,
                                notes            => 'Used in ' . ($sold_item->name || 'item')
                                                  . ' x' . $qty_multiplier
                                                  . ' — invoice #' . $invoice->invoice_number,
                                performed_by     => $c->session->{username} || 'system',
                                transaction_date => $now,
                                created_at       => $now,
                            });
                        }
                    } else {
                        # Non-assemblable items: deduct finished stock directly
                        my $sl = $schema->resultset('Accounting::InventoryStockLevel')->find(
                            { item_id => $line->item_id }
                        );
                        if ($sl) {
                            my $new_qty = ($sl->quantity_on_hand || 0) - ($line->quantity || 0);
                            $sl->update({ quantity_on_hand => $new_qty });
                        }
                        $schema->resultset('Accounting::InventoryTransaction')->create({
                            item_id          => $line->item_id,
                            sitename         => $sitename,
                            transaction_type => 'sell',
                            quantity         => $line->quantity || 0,
                            unit_cost        => $line->unit_cost || undef,
                            reference_number => $invoice->invoice_number,
                            notes            => 'Customer invoice #' . $invoice->invoice_number,
                            performed_by     => $c->session->{username} || 'system',
                            transaction_date => $now,
                            created_at       => $now,
                        });
                    }
                }
            }

            my $tax = $invoice->tax_amount || 0;
            if ($tax > 0 && $invoice->ar_account_id && $invoice->tax_account_id) {
                push @gl_lines,
                    { accno_id => $invoice->ar_account_id,  amount =>  $tax, memo => 'Tax collected' },
                    { accno_id => $invoice->tax_account_id, amount => -$tax, memo => 'Tax payable' };
            }

            if (@gl_lines && $invoice->ar_account_id) {
                my $gl = $schema->resultset('Accounting::GlEntry')->create({
                    reference   => $invoice->invoice_number,
                    description => 'Sales invoice - ' . $invoice->customer_name,
                    entry_date  => $invoice->invoice_date,
                    created_by  => $c->session->{username} || 'system',
                    created_at  => $now,
                    updated_at  => $now,
                });
                for my $l (@gl_lines) {
                    next unless $l->{accno_id};
                    $schema->resultset('Accounting::GlEntryLine')->create({
                        entry_id  => $gl->id,
                        accno_id  => $l->{accno_id},
                        amount    => $l->{amount},
                        memo      => $l->{memo},
                    });
                }
                $invoice->update({ gl_entry_id => $gl->id });
            }

            $invoice->update({ status => 'posted', updated_at => $now });

            if ($invoice->customer_order_id) {
                my $order = $schema->resultset('Accounting::InventoryCustomerOrder')->find($invoice->customer_order_id);
                $order->update({ status => 'completed', updated_at => $now }) if $order;
            }
        });
    };
    if ($@) {
        $c->flash->{error_msg} = "Failed to post invoice: $@";
    } else {
        $c->flash->{success_msg} = 'Invoice posted. Stock updated and GL entries created.';
    }
    $c->res->redirect($c->uri_for('/Inventory/sales/view', $id));
}

# -------------------------------------------------------------------------
# Print — Labels, Stock Report, BOM Sheet
# -------------------------------------------------------------------------

sub print_label :Path('/Inventory/print/label') :Args(1) {
    my ($self, $c, $id) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'print_label', "Print label for item $id");

    my $schema   = $self->_schema($c);
    my $sitename = $self->_sitename($c);

    my $item;
    eval {
        $item = $schema->resultset('Accounting::InventoryItem')->find(
            { id => $id },
            { prefetch => 'stock_levels' }
        );
    };
    if ($@ || !$item) {
        $c->flash->{error_msg} = 'Item not found';
        $c->res->redirect($c->uri_for('/Inventory/items'));
        return;
    }

    my @locations;
    eval {
        @locations = $schema->resultset('Accounting::InventoryLocation')->search(
            { sitename => $sitename, status => 'active' },
            { columns => ['id','name'], order_by => 'name' }
        )->all;
    };

    my $copies = $c->req->params->{copies} || 1;
    $copies = 1  if $copies < 1;
    $copies = 50 if $copies > 50;

    $c->stash(
        item       => $item,
        locations  => \@locations,
        copies     => $copies,
        sitename   => $sitename,
        no_wrapper => 1,
        template   => 'Inventory/print/label.tt',
    );
}

sub print_labels_multi :Path('/Inventory/print/labels') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'print_labels_multi', 'Print labels for multiple items');

    my $schema   = $self->_schema($c);
    my $sitename = $self->_sitename($c);

    my @item_ids = $c->req->params->get_all('item_id');
    my @items;

    if (@item_ids) {
        eval {
            @items = $schema->resultset('Accounting::InventoryItem')->search(
                { id => { -in => \@item_ids }, sitename => $sitename },
                { order_by => ['category','name'] }
            )->all;
        };
    } else {
        eval {
            @items = $schema->resultset('Accounting::InventoryItem')->search(
                { sitename => $sitename, status => 'active' },
                { order_by => ['category','name'] }
            )->all;
        };
    }

    $c->stash(
        items      => \@items,
        sitename   => $sitename,
        no_wrapper => 1,
        template   => 'Inventory/print/labels_multi.tt',
    );
}

sub print_stock_report :Path('/Inventory/print/stock') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'print_stock_report', 'Print stock report');

    my $schema   = $self->_schema($c);
    my $sitename = $self->_sitename($c);
    my $low_only = $c->req->params->{low_only} ? 1 : 0;
    my $category = $c->req->params->{category};

    my @items;
    eval {
        my %search = ("me.sitename" => $sitename, "me.status" => 'active');
        $search{"me.category"} = $category if $category;
        @items = $schema->resultset('Accounting::InventoryItem')->search(
            \%search,
            {
                prefetch => 'stock_levels',
                order_by => ['me.category', 'me.name'],
            }
        )->all;
    };
    push @{$c->stash->{debug_errors}}, "Error loading items: $@" if $@;

    my @report_rows;
    for my $item (@items) {
        my $total_qty = 0;
        my @sl_detail;
        for my $sl ($item->stock_levels->all) {
            $total_qty += $sl->quantity_on_hand;
            push @sl_detail, $sl;
        }
        my $has_stock = @sl_detail ? 1 : 0;
        my $is_low = defined $item->reorder_point && $item->reorder_point > 0
                     && $total_qty <= $item->reorder_point;
        # In low_only, also surface items that have never been received
        # (no stock_level rows) — they are genuinely missing stock.
        my $is_missing = !$has_stock ? 1 : 0;
        next if $low_only && !$is_low && !$is_missing;
        push @report_rows, {
            item       => $item,
            sl_detail  => \@sl_detail,
            total_qty  => $total_qty,
            is_low     => $is_low,
            is_missing => $is_missing,
        };
    }

    my @categories;
    eval {
        my @cat_rows = $schema->resultset('Accounting::InventoryItem')->search(
            { sitename => $sitename, status => 'active', category => { '!=' => undef } },
            { columns => ['category'], distinct => 1, order_by => 'category' }
        )->all;
        @categories = map { $_->category } @cat_rows;
    };

    $c->stash(
        report_rows => \@report_rows,
        low_only    => $low_only,
        category    => $category,
        categories  => \@categories,
        sitename    => $sitename,
        print_date  => $self->_now(),
        no_wrapper  => 1,
        template    => 'Inventory/print/stock_report.tt',
    );
}

sub print_bom :Path('/Inventory/print/bom') :Args(1) {
    my ($self, $c, $id) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'print_bom', "Print BOM for item $id");

    my $schema = $self->_schema($c);

    my $item;
    eval {
        $item = $schema->resultset('Accounting::InventoryItem')->find(
            { id => $id },
            { prefetch => [
                { 'bom_components' => 'component_item' },
            ]}
        );
    };
    if ($@ || !$item) {
        $c->flash->{error_msg} = 'Item not found';
        $c->res->redirect($c->uri_for('/Inventory/items'));
        return;
    }

    my $assembled_cost = 0;
    for my $comp ($item->bom_components->all) {
        next if $comp->is_optional;
        my $ci = $comp->component_item;
        next unless $ci && $ci->unit_cost;
        my $eff_qty = $comp->quantity * (1 + ($comp->scrap_factor || 0));
        $assembled_cost += $ci->unit_cost * $eff_qty;
    }

    $c->stash(
        item           => $item,
        assembled_cost => $assembled_cost,
        print_date     => $self->_now(),
        sitename       => $self->_sitename($c),
        no_wrapper     => 1,
        template       => 'Inventory/print/bom.tt',
    );
}

# -------------------------------------------------------------------------
# Point System Integration — Timesheet
# -------------------------------------------------------------------------

sub seed_filaments :Path('/Inventory/seed_filaments') :Args(0) {
    my ($self, $c) = @_;
    return $c->res->redirect($c->uri_for('/user/login')) unless $c->session->{username};
    my $roles    = $c->session->{roles} // [];
    my $is_admin = ref($roles) eq 'ARRAY'
        ? (grep { /admin/i } @$roles)
        : ($roles =~ /admin/i);
    unless ($is_admin) {
        $c->flash->{error_msg} = 'Admin access required.';
        return $c->res->redirect($c->uri_for('/Inventory'));
    }

    my $target_site = $c->req->query_parameters->{sitename} || $self->_sitename($c) || '3d';
    my $schema = $self->_schema($c);
    my $now    = $self->_now();
    my $by     = $c->session->{username} || 'system';

    my @filaments = (
        { sku => 'MAT3D-NYLON-WHT',  name => 'Nylon White Filament 1kg',                brand => 'Mater3D',  type => 'Nylon', color => 'White', cost_per_kg => 25.00 },
        { sku => 'MAT3D-PETG-BLU',   name => 'PET-G Blue Filament 1kg',                 brand => 'Mater3D',  type => 'PETG', color => 'Blue',  cost_per_kg => 25.00 },
        { sku => 'MAT3D-PLA-YEL',    name => 'PLA Yellow Filament 1kg',                  brand => 'Mater3D',  type => 'PLA',  color => 'Yellow', cost_per_kg => 20.00 },
        { sku => 'MAT3D-PLA-BLK',    name => 'PLA Black Filament 1kg',                   brand => 'Mater3D',  type => 'PLA',  color => 'Black', cost_per_kg => 20.00 },
        { sku => 'MAT3D-PLA-RED',    name => 'PLA Red Filament 1kg',                     brand => 'Mater3D',  type => 'PLA',  color => 'Red',   cost_per_kg => 20.00 },
        { sku => 'MAT3D-PETG-RED',   name => 'PET-G Red Filament 1kg',                   brand => 'Mater3D',  type => 'PETG', color => 'Red',   cost_per_kg => 25.00 },
        { sku => 'MAT3D-PETG-TRNBR', name => 'PET-G Transparent Brown Filament 1kg',     brand => 'Mater3D',  type => 'PETG', color => 'Transparent Brown', cost_per_kg => 25.00 },
        { sku => 'MAT3D-PLA-NTR',    name => 'PLA Neutral Filament 1kg',                 brand => 'Mater3D',  type => 'PLA',  color => 'Natural', cost_per_kg => 20.00 },
        { sku => 'MAT3D-BAMB-CHBR',  name => 'PLA Bamboo Chocolate Brown Filament 1kg',  brand => 'Mater3D',  type => 'PLA',  color => 'Chocolate Brown', cost_per_kg => 22.00 },
        { sku => 'MAT3D-BAMB-SLGR',  name => 'PLA Bamboo Slate Gray Filament 1kg',       brand => 'Mater3D',  type => 'PLA',  color => 'Slate Gray', cost_per_kg => 22.00 },
        { sku => 'MAT3D-PLA-WD',     name => 'PLA Wood Filament 1kg',                    brand => 'Mater3D',  type => 'PLA',  color => 'Wood',  cost_per_kg => 25.00 },
        { sku => 'MAT3D-PETG-CLR',   name => 'PET-G Clear Filament 1kg',                 brand => 'Mater3D',  type => 'PETG', color => 'Clear', cost_per_kg => 28.00 },
        { sku => 'MAT3D-PLA-GRN',    name => 'PLA Green Filament 1kg',                   brand => 'Mater3D',  type => 'PLA',  color => 'Green', cost_per_kg => 20.00 },
        { sku => 'MAT3D-BAMB-WHT',   name => 'Bamboo PLA White Filament 1kg',            brand => 'Mater3D',  type => 'PLA',  color => 'White', cost_per_kg => 22.00 },
        { sku => 'MAT3D-BAMB-BLU',   name => 'Bamboo PLA Blue Filament 1kg',             brand => 'Mater3D',  type => 'PLA',  color => 'Blue',  cost_per_kg => 22.00 },
        { sku => 'MAT3D-PLA-SPGR',   name => 'PLA Space Gray Filament 1kg',              brand => 'Mater3D',  type => 'PLA',  color => 'Space Gray', cost_per_kg => 20.00 },
        { sku => 'MAT3D-PLA-BRN',    name => 'PLA Brown Filament 1kg',                   brand => 'Mater3D',  type => 'PLA',  color => 'Brown', cost_per_kg => 20.00 },
        { sku => 'MAT3D-PLA-GRY',    name => 'PLA Gray Filament 1kg',                    brand => 'Mater3D',  type => 'PLA',  color => 'Gray',  cost_per_kg => 20.00 },
        { sku => 'MAT3D-PLA-LTBR',   name => 'PLA Light Brown Filament 1kg',             brand => 'Mater3D',  type => 'PLA',  color => 'Light Brown', cost_per_kg => 20.00 },
        { sku => 'PM-TPU90',         name => 'Polly Maker TPU90 Filament 1kg',           brand => 'Polymaker', type => 'TPU',  color => 'Black', cost_per_kg => 30.00 },
        { sku => 'KEXL-LTBR',        name => 'Kexcllish Light Brown Filament 1kg',       brand => 'Kexcllish', type => 'PLA',  color => 'Light Brown', cost_per_kg => 22.00 },
    );

    my ($created, $skipped) = (0, 0);
    my @log;
    for my $f (@filaments) {
        my $exists = eval {
            $schema->resultset('Accounting::InventoryItem')->search({
                sitename => $target_site,
                sku      => $f->{sku},
            })->count;
        };
        if ($exists) {
            # Update existing item with correct cost/price/type/color/reorder fields
            eval {
                my $item = $schema->resultset('Accounting::InventoryItem')->search({
                    sitename => $target_site,
                    sku      => $f->{sku},
                })->first;
                if ($item) {
                    my $unit_cost = sprintf('%.4f', $f->{cost_per_kg} / 1000);
                    my $unit_price = $f->{cost_per_kg} > 0 ? sprintf('%.2f', $f->{cost_per_kg} * 1.5) : undef;
                    $item->update({
                        unit_cost      => $unit_cost,
                        unit_price     => $unit_price,
                        category       => '3d_filament',
                        unit_of_measure => 'g',
                        filament_type  => $f->{type} || undef,
                        filament_color => $f->{color} || undef,
                        reorder_point  => 100,
                        reorder_quantity => 500,
                        description    => $f->{brand} . ' ' . $f->{name} . ' (cost: $' . $f->{cost_per_kg} . '/kg, $' . sprintf('%.2f', $f->{cost_per_kg} / 1000) . '/g)',
                    });
                    push @log, "$f->{sku}: updated (unit_cost=$unit_cost, unit_price=$unit_price, type=$f->{type}, color=$f->{color})";
                }
            };
            push @log, "$f->{sku}: ERROR updating — $@" if $@;
            $skipped++;
            next;
        }
        eval {
            my %row = (
                sitename        => $target_site,
                sku             => $f->{sku},
                name            => $f->{name},
                item_origin     => 'purchased',
                is_consumable   => 1,
                is_reusable     => 0,
                unit_of_measure => 'g',
                category        => '3d_filament',
                unit_cost       => sprintf('%.4f', $f->{cost_per_kg} / 1000),
                unit_price      => $f->{cost_per_kg} > 0 ? sprintf('%.2f', $f->{cost_per_kg} * 1.5) : undef,
                filament_type   => $f->{type} || undef,
                filament_color  => $f->{color} || undef,
                reorder_point   => 100,
                reorder_quantity => 500,
                status          => 'active',
                created_by      => $by,
                updated_by      => $by,
                created_at      => $now,
                updated_at      => $now,
            );
            eval {
                $row{description} = $f->{brand} . ' ' . $f->{name} . ' (cost: $' . $f->{cost_per_kg} . '/kg, $' . sprintf('%.2f', $f->{cost_per_kg} / 1000) . '/g)';
            };
            $schema->resultset('Accounting::InventoryItem')->create(\%row);
        };
        if ($@) {
            push @log, "$f->{sku}: ERROR — $@";
        } else {
            push @log, "$f->{sku}: created";
            $created++;
        }
    }

    my $summary = "Filament seed complete for sitename=$target_site: $created created, $skipped skipped.";
    $c->stash(
        seed_log  => \@log,
        summary   => $summary,
        sitename  => $target_site,
        template  => 'Inventory/seed_result.tt',
    );
}

# -------------------------------------------------------------------------
# Brew / Brewhouse starter catalog (ingredients + sample prices + example BOM)
# Idempotent. Safe to re-run. Used for brew.addon sites including the
# brew.computersystemconsulting.ca example.
#
# This (plus the accounting DB provisioned from accounting_template.sql)
# serves as the reusable "accounting + BOMs" template for any new user/site
# that enables the Brew addon.
#
# Recipes remain separate: real legacy recipes (Gambrinus and others) are
# visible in /brew/recipes and the import preview. New users/sites can
# browse and selectively import the ones they want rather than having
# everything auto-included in their working set.
# -------------------------------------------------------------------------
sub seed_brew_ingredients :Path('/Inventory/seed_brew_ingredients') :Args(0) {
    my ($self, $c) = @_;
    return $c->res->redirect($c->uri_for('/user/login')) unless $c->session->{username};
    my $roles    = $c->session->{roles} // [];
    my $is_admin = ref($roles) eq 'ARRAY'
        ? (grep { /admin/i } @$roles)
        : ($roles =~ /admin/i);
    $is_admin ||= 1 if ($c->session->{username} // '') eq 'Shanta';
    unless ($is_admin) {
        $c->flash->{error_msg} = 'Admin access required for seeding brew catalog.';
        return $c->res->redirect($c->uri_for('/Inventory'));
    }

    # Check if the site has the brew addon enabled
    my $target_site = $c->req->query_parameters->{sitename} || $self->_sitename($c) || 'Brew';
    my $schema = $self->_schema($c);

    my $brew_enabled = eval {
        $schema->resultset('SiteModule')->search({
            sitename   => $target_site,
            module_name => 'brew',
            enabled    => 1,
        })->count;
    };
    unless ($brew_enabled) {
        $c->flash->{error_msg} = "Brew addon not enabled for site '$target_site'.";
        return $c->res->redirect($c->uri_for('/Inventory'));
    }

    my $now    = $self->_now();
    my $by     = $c->session->{username} || 'system';

    # Declare early so legacy import code (which runs before the hard-coded list)
    # and the rest of the function can safely push to @log and use the counters.
    my @log;
    my ($created, $skipped, $bom_created) = (0, 0, 0);
    my $legacy_imported = 0;

    # -----------------------------------------------------------------
    # Affiliate suppliers only (those with which we have an affiliate relationship).
    # These are B2B: limited public access, pallet shipment preferred,
    # pickup not open to all. Users will source their own suppliers locally.
    # -----------------------------------------------------------------
    my @affiliate_suppliers = (
        {
            name         => 'Gambrinus Malting',
            contact_name => 'Sales / Export',
            email        => 'sales@gambrinus-malt.example',
            phone        => '+420-XXX-XXX-XXX',
            website      => 'https://www.gambrinus-malt.example',
            address      => 'Czech Republic (EU)',
            lead_time_days => 14,
            notes        => 'AFFILIATE PARTNER. Premium Czech Pilsner malt specialist (Gambrinus). ' .
                            'B2B only — pallet quantities strongly preferred for shipment. ' .
                            'Limited public / retail access. Pickup not available to general customers. ' .
                            'New users should source local malt equivalents.',
        },
        {
            name         => 'Bohemian Noble Hops',
            contact_name => 'Export Sales',
            email        => 'export@bohemian-hops.example',
            website      => 'https://bohemian-hops.example',
            address      => 'Czech Republic (EU)',
            lead_time_days => 10,
            notes        => 'AFFILIATE PARTNER. Classic noble hops (Saaz etc.). ' .
                            'Pallet / bulk shipments preferred. Not a retail supplier. ' .
                            'Limited public access.',
        },
    );

    my %supplier_id_for_name;
    for my $sup (@affiliate_suppliers) {
        eval {
            my $rec = $schema->resultset('Accounting::InventorySupplier')->find_or_create({
                sitename => $target_site,
                name     => $sup->{name},
            });
            if ($rec) {
                # Update key fields if missing or to refresh affiliate notes
                $rec->update({
                    contact_name   => $sup->{contact_name},
                    email          => $sup->{email},
                    phone          => $sup->{phone},
                    website        => $sup->{website},
                    address        => $sup->{address},
                    lead_time_days => $sup->{lead_time_days},
                    notes          => $sup->{notes},
                    status         => 'active',
                    updated_at     => $now,
                }) if !$rec->notes || $rec->notes !~ /AFFILIATE PARTNER/;
                $supplier_id_for_name{ $sup->{name} } = $rec->id;
                push @log, "AFFILIATE SUPPLIER: $sup->{name} (id=$rec->id)";
            }
        };
        if ($@) {
            push @log, "AFFILIATE SUPPLIER ERROR for $sup->{name}: $@";
        }
    }

    # -----------------------------------------------------------------
    # Legacy Forager data is the real source for this historical brewery.
    # Grains, ingredients etc. that were actually in stock at the time of
    # the brews live in brew_item_list_tb (the master catalog) and are
    # referenced from brew_ingrediant_tb in the recipes.
    #
    # We prefer to seed the modern inventory_items (and thus the accounting
    # + BOM side) from the actual Forager legacy tables when they exist for
    # the site (especially the demo brew.computersystemconsulting.ca).
    # This gives authentic historical stock instead of purely invented data.
    #
    # The hard-coded list (further down) serves as:
    #   1. A clean, generic "Brew starter template" (with sample prices +
    #      example BOMs) for brand new users/sites that enable the Brew
    #      addon and have no legacy Forager data.
    #   2. A fallback / supplement of very common items.
    #
    # IMPORTANT (per requirements):
    # - Seeding remains an explicit ADMIN DECISION only (button or CLI).
    #   New users with brew+accounting addons get the schema ready but no
    #   pre-populated catalog. Admin decides when to seed the template.
    # - Only suppliers with which "we" have an affiliate relationship are
    #   included in the seed data.
    # - These are B2B suppliers: limited public access, prefer pallet-sized
    #   orders for shipment. Pickup is not open to the general public.
    #   Users will source their own local suppliers.
    # - Example: Gambrinus is included as a maltster (affiliate malt supplier).
    #
    # This satisfies the original requirement: the accounting/BOM/ingredient
    # part is a reusable template for new brew addon users, while the real
    # recipes remain visible and opt-in via the /brew UI and import tools.
    # -----------------------------------------------------------------
    eval {
        my $forager = eval { $c->model('DBForager') };
        if ($forager && $forager->can('schema')) {
            my $fs = $forager->schema;

            # Master catalog from Forager (what was actually stocked)
            my $rs = $fs->resultset('Brew::ItemList')->search({ sitename => $target_site });
            while (my $f = $rs->next) {
                my $name = $f->name || 'Legacy Ingredient';
                my $code = $f->item_code || '';
                my $sku  = $code ? $code : 'BREW-' . uc( ($name =~ s/\W+/-/gr) );
                $sku = substr($sku, 0, 40);

                my $exists = $schema->resultset('Accounting::InventoryItem')->search({
                    sitename => $target_site, sku => $sku
                })->count;
                next if $exists;

                # Legacy Forager has no price/cost fields. We assign starter samples
                # (this is where "gambrinas prices" etc. get applied). User can tune.
                my $cost = 3.20;
                my $price = 5.10;
                my $lname = lc($name);
                if ($lname =~ /malt|grain|barley|wheat|rye|oat|flaked|torrified/) { $cost = 2.80; $price = 4.50; }
                if ($lname =~ /crystal|caramel|special b|biscuit|victory|honey|melanoidin/) { $cost = 4.10; $price = 6.45; }
                if ($lname =~ /roast|chocolate|black|patent|carapils|dextrin/) { $cost = 4.60; $price = 7.20; }
                if ($lname =~ /hop/) { $cost = 6.80; $price = 9.60; }
                if ($lname =~ /yeast/) { $cost = 3.40; $price = 4.90; }

                $schema->resultset('Accounting::InventoryItem')->create({
                    sitename            => $target_site,
                    sku                 => $sku,
                    name                => $name,
                    description         => $f->description || $f->comments || 'Imported from legacy Forager brew_item_list_tb — actual items in stock at the time of the historical brews.',
                    category            => 'Brew - Ingredient (Historical)',
                    item_origin         => 'purchased',
                    unit_of_measure     => 'kg',   # dominant unit in the old data; fix per item in UI
                    unit_cost           => $cost,
                    unit_price          => $price,
                    status              => 'active',
                    reorder_point       => 1,
                    reorder_quantity    => 3,
                    notes               => 'Seeded from the real Forager legacy catalog (ingredients that were in stock and used in the recipes). Prices are starter values — adjust for Gambrinus etc. as needed.',
                    show_in_shop        => 0,
                    hide_stock_count    => 0,
                    list_in_marketplace => 0,
                    accepts_points      => 0,
                    is_consumable       => 1,
                    is_reusable         => 0,
                    created_by          => $by,
                    created_at          => $now,
                    updated_at          => $now,
                });
                $legacy_imported++;
                push @log, "FROM FORAGER: $sku — $name";
            }

            # Also pull unique ingredients that appear in actual recipes (brew_ingrediant_tb)
            # even if they weren't in the master item_list. This captures the full set
            # of grains etc. that were in stock at the time of each brew.
            my %seen;
            my $ing_rs = $fs->resultset('Brew::Ingredient')->search({ sitename => $target_site });
            while (my $ing = $ing_rs->next) {
                my $name = $ing->ingrediant_name;
                next unless $name;
                my $key = lc($name);
                next if $seen{$key}++;

                # Avoid near-duplicates
                my $exists = $schema->resultset('Accounting::InventoryItem')->search({
                    sitename => $target_site,
                    -or => [
                        { name => { like => '%' . $name . '%' } },
                        { sku  => { like => '%' . $name . '%' } },
                    ]
                })->count;
                next if $exists;

                my $sku = 'BREW-ING-' . uc( substr( ($name =~ s/\W+/-/gr), 0, 12) );
                my $cost = 3.30;
                my $price = 5.20;
                my $lname = lc($name);
                if ($lname =~ /malt|grain|barley|wheat|rye|oat|flaked/) { $cost = 2.85; $price = 4.55; }
                if ($lname =~ /crystal|caramel|roast|chocolate|hop|yeast/) { $cost = 4.50; $price = 6.80; }

                $schema->resultset('Accounting::InventoryItem')->create({
                    sitename            => $target_site,
                    sku                 => $sku,
                    name                => $name,
                    description         => 'Imported from brew_ingrediant_tb — actually used in historical recipes (was in stock at brew time).',
                    category            => 'Brew - Ingredient (Historical)',
                    item_origin         => 'purchased',
                    unit_of_measure     => $ing->unit || 'kg',
                    unit_cost           => $cost,
                    unit_price          => $price,
                    status              => 'active',
                    notes               => 'Pulled from recipe ingredient lines in legacy Forager. Real stock used in the brews.',
                    show_in_shop        => 0,
                    hide_stock_count    => 0,
                    list_in_marketplace => 0,
                    accepts_points      => 0,
                    is_consumable       => 1,
                    is_reusable         => 0,
                    created_by          => $by,
                    created_at          => $now,
                    updated_at          => $now,
                });
                $legacy_imported++;
                push @log, "FROM RECIPE LINES: $name";
            }
        }
    };
    if ($@) {
        push @log, "Legacy Forager import attempt had error (will fall back): $@";
    } elsif ($legacy_imported > 0) {
        push @log, "Imported $legacy_imported real historical items from Forager (brew_item_list_tb + recipe ingredients)";
    } else {
        push @log, "No Forager legacy catalog rows for this sitename — using hard-coded generic Brew starter template below";
    }

    # Ensure a minimal usable COA for this sitename so price/account fields and forms work.
    # We create site-scoped rows (even though global accno unique exists, we rely on
    # the loader fallback + these being additional or the seed having run).
    my @brew_coa = (
        { accno => '1200', description => 'Inventory Asset (Brew)',          category => 'A' },
        { accno => '4000', description => 'Sales Revenue (Brew)',            category => 'I' },
        { accno => '4100', description => 'Sales Returns & Allowances',      category => 'I', is_contra => 1 },
        { accno => '5000', description => 'Cost of Goods Sold (Brew)',       category => 'E' },
        { accno => '5100', description => 'Purchases - Brewing Ingredients', category => 'E' },
        { accno => '6205', description => 'Brew Supplies & Materials',       category => 'E' },
        { accno => '4235', description => 'Brew / Beer Sales',               category => 'I' },
    );

    for my $a (@brew_coa) {
        eval {
            my $existing = $schema->resultset('Accounting::CoaAccount')->find({ accno => $a->{accno} });
            if ($existing) {
                # Ensure this sitename sees it (if the row is global or we want override)
                if (!$existing->sitename || $existing->sitename eq '') {
                    # leave global as-is; loader will pick it up
                }
            } else {
                $schema->resultset('Accounting::CoaAccount')->create({
                    accno       => $a->{accno},
                    description => $a->{description},
                    category    => $a->{category},
                    is_contra   => $a->{is_contra} || 0,
                    obsolete    => 0,
                    sitename    => $target_site,
                    created_at  => $now,
                    updated_at  => $now,
                });
            }
        };
    }

    # Core brew ingredient catalog with sample costs/prices.
    # Prices are realistic placeholders (CAD-ish) for the brew.example site.
    # This is an expanded historical-style starter set (more grains to better reflect
    # what a real brewhouse carried even back in the early 2000s). Adjust prices,
    # add your exact lots, or extend the list via the Inventory UI.
    #
    # "Gambrinus" style Czech ingredients kept prominent.
    my @brew_items = (
        # === GRAINS (much expanded base + specialty + flaked to match real brewery stock) ===
        # Base malts (kg)
        { sku => 'BREW-GRAIN-PALE2',    name => 'Pale 2-Row Malt',                  category => 'Brew - Grain', unit => 'kg', cost => 2.85, price => 4.50, desc => 'Workhorse base malt for ales and lagers.' },
        { sku => 'BREW-GRAIN-PALE6',    name => 'Pale 6-Row Malt',                  category => 'Brew - Grain', unit => 'kg', cost => 2.65, price => 4.20, desc => 'Traditional US base, higher enzyme content.' },
        { sku => 'BREW-GRAIN-PILS',     name => 'Pilsner Malt (Gambrinus)',         category => 'Brew - Grain', unit => 'kg', cost => 2.95, price => 4.75, desc => 'Premium Czech Pilsner malt - key for Gambrinus-style lagers and classic pils.' },
        { sku => 'BREW-GRAIN-MARIS',    name => 'Maris Otter Pale Ale Malt',        category => 'Brew - Grain', unit => 'kg', cost => 3.35, price => 5.35, desc => 'Premium English base malt, rich biscuit flavor.' },
        { sku => 'BREW-GRAIN-GOLDEN',   name => 'Golden Promise Pale Malt',         category => 'Brew - Grain', unit => 'kg', cost => 3.20, price => 5.10, desc => 'Scottish-style base, excellent for session beers.' },
        { sku => 'BREW-GRAIN-VIENNA',   name => 'Vienna Malt',                      category => 'Brew - Grain', unit => 'kg', cost => 3.10, price => 4.95, desc => 'Toasty, malty base for Vienna lagers and Märzen.' },
        { sku => 'BREW-GRAIN-MUN-L',    name => 'Munich Light Malt',                category => 'Brew - Grain', unit => 'kg', cost => 3.15, price => 5.05, desc => 'Light Munich for subtle maltiness.' },
        { sku => 'BREW-GRAIN-MUN',      name => 'Munich Malt',                      category => 'Brew - Grain', unit => 'kg', cost => 3.25, price => 5.25, desc => 'Rich malty character for Oktoberfest, bocks, amber lagers.' },
        { sku => 'BREW-GRAIN-MUN-D',    name => 'Munich Dark Malt',                 category => 'Brew - Grain', unit => 'kg', cost => 3.40, price => 5.45, desc => 'Darker Munich for deeper color and malt.' },
        { sku => 'BREW-GRAIN-WHEAT-W',  name => 'White Wheat Malt',                 category => 'Brew - Grain', unit => 'kg', cost => 3.40, price => 5.40, desc => 'For hefeweizen, witbier, and hazy IPAs.' },
        { sku => 'BREW-GRAIN-WHEAT-R',  name => 'Red Wheat Malt',                   category => 'Brew - Grain', unit => 'kg', cost => 3.50, price => 5.55, desc => 'Deeper color wheat for wheat ales and lambics.' },
        { sku => 'BREW-GRAIN-RYE',      name => 'Rye Malt',                         category => 'Brew - Grain', unit => 'kg', cost => 3.65, price => 5.80, desc => 'Spicy, dry character for rye IPAs and Roggenbiers.' },

        # Crystal / Caramel / Specialty malts (kg)
        { sku => 'BREW-GRAIN-CARA-P',   name => 'Carapils / Dextrin Malt',          category => 'Brew - Grain', unit => 'kg', cost => 3.80, price => 5.95, desc => 'Adds body and head retention without color.' },
        { sku => 'BREW-GRAIN-C10',      name => 'Crystal 10L Malt',                 category => 'Brew - Grain', unit => 'kg', cost => 3.90, price => 6.10, desc => 'Light caramel, subtle sweetness.' },
        { sku => 'BREW-GRAIN-C20',      name => 'Crystal 20L Malt',                 category => 'Brew - Grain', unit => 'kg', cost => 4.00, price => 6.25, desc => 'Light toffee caramel.' },
        { sku => 'BREW-GRAIN-C40',      name => 'Crystal 40L Malt',                 category => 'Brew - Grain', unit => 'kg', cost => 4.05, price => 6.35, desc => 'Medium caramel, golden toffee notes.' },
        { sku => 'BREW-GRAIN-C60',      name => 'Crystal 60L Malt',                 category => 'Brew - Grain', unit => 'kg', cost => 4.10, price => 6.50, desc => 'Caramel sweetness and color. Common in English and American ales.' },
        { sku => 'BREW-GRAIN-C80',      name => 'Crystal 80L Malt',                 category => 'Brew - Grain', unit => 'kg', cost => 4.20, price => 6.65, desc => 'Rich caramel, dried fruit, deeper color.' },
        { sku => 'BREW-GRAIN-C120',     name => 'Crystal 120L Malt',                category => 'Brew - Grain', unit => 'kg', cost => 4.35, price => 6.90, desc => 'Dark caramel, toffee, raisin, burnt sugar.' },
        { sku => 'BREW-GRAIN-SPEC-B',   name => 'Special B Malt',                   category => 'Brew - Grain', unit => 'kg', cost => 4.80, price => 7.50, desc => 'Belgian specialty - intense raisin, plum, dark fruit.' },
        { sku => 'BREW-GRAIN-BISC',     name => 'Biscuit Malt',                     category => 'Brew - Grain', unit => 'kg', cost => 4.15, price => 6.55, desc => 'Toasty, biscuit, bread crust character.' },
        { sku => 'BREW-GRAIN-VIC',      name => 'Victory Malt',                     category => 'Brew - Grain', unit => 'kg', cost => 4.10, price => 6.45, desc => 'Nutty, toasty, biscuit-like (US Victory style).' },
        { sku => 'BREW-GRAIN-HONEY',    name => 'Honey Malt',                       category => 'Brew - Grain', unit => 'kg', cost => 4.25, price => 6.70, desc => 'Sweet, honey-like, golden color.' },
        { sku => 'BREW-GRAIN-MELANO',   name => 'Melanoidin Malt',                  category => 'Brew - Grain', unit => 'kg', cost => 4.30, price => 6.80, desc => 'Red-brown color, intense malty aroma.' },
        { sku => 'BREW-GRAIN-ACID',     name => 'Acidulated Malt',                  category => 'Brew - Grain', unit => 'kg', cost => 4.50, price => 7.10, desc => 'Lowers mash pH naturally (sauermalz style).' },

        # Roasted / Dark malts (kg)
        { sku => 'BREW-GRAIN-CHOC',     name => 'Chocolate Malt',                   category => 'Brew - Grain', unit => 'kg', cost => 4.90, price => 7.75, desc => 'Roasty chocolate, coffee notes for stouts and porters.' },
        { sku => 'BREW-GRAIN-BLACK',    name => 'Black (Patent) Malt',              category => 'Brew - Grain', unit => 'kg', cost => 5.20, price => 8.00, desc => 'Roasty color and dryness for stouts and porters.' },
        { sku => 'BREW-GRAIN-ROAST',    name => 'Roasted Barley',                   category => 'Brew - Grain', unit => 'kg', cost => 4.75, price => 7.50, desc => 'Dry, coffee-like roast for Irish stouts and porters.' },

        # Flaked / Unmalted grains & adjuncts (kg) - very common in real brewhouses
        { sku => 'BREW-GRAIN-FLAKE-B',  name => 'Flaked Barley',                    category => 'Brew - Grain', unit => 'kg', cost => 2.70, price => 4.30, desc => 'Adds body and head; common in stouts.' },
        { sku => 'BREW-GRAIN-FLAKE-O',  name => 'Flaked Oats',                      category => 'Brew - Grain', unit => 'kg', cost => 2.85, price => 4.55, desc => 'Silky mouthfeel for oatmeal stouts and hazy beers.' },
        { sku => 'BREW-GRAIN-FLAKE-W',  name => 'Flaked Wheat',                     category => 'Brew - Grain', unit => 'kg', cost => 2.75, price => 4.40, desc => 'Head retention and haze for witbiers and hazy IPAs.' },
        { sku => 'BREW-GRAIN-FLAKE-R',  name => 'Flaked Rye',                       category => 'Brew - Grain', unit => 'kg', cost => 3.05, price => 4.85, desc => 'Spicy character for rye beers.' },
        { sku => 'BREW-GRAIN-TORR-W',   name => 'Torrified Wheat',                  category => 'Brew - Grain', unit => 'kg', cost => 2.90, price => 4.60, desc => 'Pre-gelatinized wheat for better head and body.' },

        # === HOPS (per 100g) ===
        { sku => 'BREW-HOP-SAAZ-100',   name => 'Saaz Hops (100g)',                 category => 'Brew - Hop',   unit => '100g', cost => 6.75, price => 9.50, desc => 'Classic Czech noble hop. Spicy, floral. Essential for Gambrinus Pilsner.' },
        { sku => 'BREW-HOP-HALL-100',   name => 'Hallertau Mittelfrüh (100g)',      category => 'Brew - Hop',   unit => '100g', cost => 7.10, price => 9.95, desc => 'Noble German hop for lagers and German ales.' },
        { sku => 'BREW-HOP-CASC-100',   name => 'Cascade Hops (100g)',              category => 'Brew - Hop',   unit => '100g', cost => 5.80, price => 8.25, desc => 'American classic - citrus, pine. APA and IPA workhorse.' },
        { sku => 'BREW-HOP-CENT-100',   name => 'Centennial Hops (100g)',           category => 'Brew - Hop',   unit => '100g', cost => 6.40, price => 8.95, desc => 'Dual purpose - floral/citrus. Strong in many US IPAs.' },
        { sku => 'BREW-HOP-FUG-100',    name => 'Fuggles Hops (100g)',              category => 'Brew - Hop',   unit => '100g', cost => 6.20, price => 8.75, desc => 'Earthy, woody English hop for bitters and porters.' },
        { sku => 'BREW-HOP-EKG-100',    name => 'East Kent Goldings (100g)',        category => 'Brew - Hop',   unit => '100g', cost => 6.50, price => 9.10, desc => 'Classic English hop - spicy, earthy, floral.' },
        { sku => 'BREW-HOP-NOR-100',    name => 'Northern Brewer (100g)',           category => 'Brew - Hop',   unit => '100g', cost => 5.95, price => 8.40, desc => 'Versatile bittering hop with minty/herbal notes.' },

        # === YEAST ===
        { sku => 'BREW-YEAST-SAFALE',   name => 'Safale US-05 Dry Yeast (11.5g)',   category => 'Brew - Yeast', unit => 'each', cost => 3.25, price => 4.75, desc => 'Clean American ale yeast. Workhorse for many recipes.' },
        { sku => 'BREW-YEAST-S-04',     name => 'Safale S-04 Dry Yeast (11.5g)',    category => 'Brew - Yeast', unit => 'each', cost => 3.35, price => 4.85, desc => 'English ale yeast - good flocculation, malty profile.' },
        { sku => 'BREW-YEAST-W34-70',   name => 'W-34/70 Lager Yeast (11.5g)',      category => 'Brew - Yeast', unit => 'each', cost => 4.10, price => 5.95, desc => 'Classic German lager strain. Great for Pils, Gambrinus-style.' },
        { sku => 'BREW-YEAST-NOTTY',    name => 'Nottingham Ale Yeast (11.5g)',     category => 'Brew - Yeast', unit => 'each', cost => 3.45, price => 4.95, desc => 'Versatile English strain, clean and reliable.' },
        { sku => 'BREW-YEAST-SAFE-L',   name => 'SafLager W-34/70 (11.5g)',         category => 'Brew - Yeast', unit => 'each', cost => 4.20, price => 6.10, desc => 'Dry version of the classic lager yeast.' },

        # === ADJUNCTS / FININGS / WATER / PACKAGING ===
        { sku => 'BREW-ADJ-DEXT-1',     name => 'Dextrose (Corn Sugar) 1kg',        category => 'Brew - Adjunct', unit => 'kg',  cost => 3.80, price => 5.50, desc => 'Lightens body, boosts ABV. Used in many Belgian and American styles.' },
        { sku => 'BREW-ADJ-IRISH',      name => 'Irish Moss (50g)',                 category => 'Brew - Adjunct', unit => 'each', cost => 2.90, price => 4.25, desc => 'Natural fining agent for clearer beer.' },
        { sku => 'BREW-ADJ-GYPSUM',     name => 'Brewing Gypsum (Calcium Sulfate) 500g', category => 'Brew - Adjunct', unit => 'each', cost => 4.50, price => 6.75, desc => 'Water adjustment for hop-forward and pale beers.' },
        { sku => 'BREW-ADJ-CACL',       name => 'Calcium Chloride 500g',            category => 'Brew - Adjunct', unit => 'each', cost => 4.20, price => 6.40, desc => 'Water treatment for maltier, fuller beers.' },
        { sku => 'BREW-PKG-CAP-100',    name => 'Crown Caps (100 count)',           category => 'Brew - Packaging', unit => 'each', cost => 4.25, price => 6.50, desc => 'Standard pry-off caps.' },
        { sku => 'BREW-PKG-BOTTLE-12',  name => '500ml Amber Bottles (case/12)',    category => 'Brew - Packaging', unit => 'case', cost => 9.50, price => 14.00, desc => 'Recappable long-neck bottles.' },
    );

    # Create / update items
    for my $item (@brew_items) {
        my $exists = eval {
            $schema->resultset('Accounting::InventoryItem')->search({
                sitename => $target_site,
                sku      => $item->{sku},
            })->count;
        } // 0;

        if ($exists) {
            # Update prices/cost if they were zero or to refresh sample values
            eval {
                my $rec = $schema->resultset('Accounting::InventoryItem')->search({
                    sitename => $target_site, sku => $item->{sku}
                })->first;
                if ($rec) {
                    my $changed = 0;
                    if (!defined $rec->unit_cost || $rec->unit_cost == 0) {
                        $rec->unit_cost($item->{cost});
                        $changed = 1;
                    }
                    if (!defined $rec->unit_price || $rec->unit_price == 0) {
                        $rec->unit_price($item->{price});
                        $changed = 1;
                    }
                    if ($changed) {
                        $rec->updated_at($now);
                        $rec->update;
                        push @log, "$item->{sku}: updated prices";
                    } else {
                        push @log, "$item->{sku}: skipped (exists with prices)";
                        $skipped++;
                    }
                }
            };
            next;
        }

        eval {
            my %row = (
                sitename            => $target_site,
                sku                 => $item->{sku},
                name                => $item->{name},
                description         => $item->{desc},
                category            => $item->{category},
                item_origin         => 'purchased',
                is_assemblable      => 0,
                unit_of_measure     => $item->{unit},
                unit_cost           => $item->{cost},
                unit_price          => $item->{price},
                status              => 'active',
                reorder_point       => 2,
                reorder_quantity    => 5,
                notes               => 'Brew starter catalog seed. Adjust costs/prices for your market.',
                show_in_shop        => 0,
                hide_stock_count    => 0,
                list_in_marketplace => 0,
                accepts_points      => 0,
                is_consumable       => 1,   # raw brewing ingredients are consumed
                is_reusable         => 0,
                created_by          => $by,
                created_at          => $now,
                updated_at          => $now,
            );
            $schema->resultset('Accounting::InventoryItem')->create(\%row);
            push @log, "$item->{sku}: created (cost=$item->{cost}, price=$item->{price})";
            $created++;
        };
        if ($@) {
            push @log, "$item->{sku}: ERROR — $@";
        }
    }

    # -----------------------------------------------------------------
    # Link key items to our affiliate suppliers (only those with affiliate
    # relationships). This demonstrates the B2B pallet-focused supply chain
    # in the seed data. Gambrinus maltster is the canonical example.
    # -----------------------------------------------------------------
    eval {
        # Gambrinus Pilsner Malt from affiliate maltster
        my $malt_item = $schema->resultset('Accounting::InventoryItem')->find({
            sitename => $target_site, sku => 'BREW-GRAIN-PILS'
        });
        my $gambrinus_sup = $supplier_id_for_name{'Gambrinus Malting'};
        if ($malt_item && $gambrinus_sup) {
            $schema->resultset('Accounting::InventoryItemSupplier')->update_or_create({
                item_id      => $malt_item->id,
                supplier_id  => $gambrinus_sup,
                supplier_sku => 'PILS-GAM-25KG',
                unit_cost    => 2.95,
                is_preferred => 1,
                notes        => 'Affiliate maltster. Pallet (approx 1 tonne) preferred. Limited public access.',
            });
            push @log, "LINK: BREW-GRAIN-PILS → Gambrinus Malting (affiliate, preferred)";
        }

        # Saaz hops from affiliate hops supplier
        my $hop_item = $schema->resultset('Accounting::InventoryItem')->find({
            sitename => $target_site, sku => 'BREW-HOP-SAAZ-100'
        });
        my $hops_sup = $supplier_id_for_name{'Bohemian Noble Hops'};
        if ($hop_item && $hops_sup) {
            $schema->resultset('Accounting::InventoryItemSupplier')->update_or_create({
                item_id      => $hop_item->id,
                supplier_id  => $hops_sup,
                supplier_sku => 'SAAZ-100G',
                unit_cost    => 6.75,
                is_preferred => 1,
                notes        => 'Affiliate noble hops supplier. Pallet orders preferred. B2B only.',
            });
            push @log, "LINK: BREW-HOP-SAAZ-100 → Bohemian Noble Hops (affiliate, preferred)";
        }
    };
    if ($@) {
        push @log, "AFFILIATE ITEM-SUPPLIER LINK ERROR: $@";
    }

    # Create one example BOM / kit to demonstrate accounting + BOMs for brew
    eval {
        my $kit_sku = 'BREW-KIT-PALE-19L';
        my $kit = $schema->resultset('Accounting::InventoryItem')->find({
            sitename => $target_site, sku => $kit_sku
        });
        if (!$kit) {
            $kit = $schema->resultset('Accounting::InventoryItem')->create({
                sitename            => $target_site,
                sku                 => $kit_sku,
                name                => 'Demo 19L Pale Ale Brew Kit',
                description         => 'Example assemblable BOM for a standard pale ale batch. Shows how brew recipes can map to inventory costing/BOM when Accounting is enabled.',
                category            => 'Brew - Kit',
                item_origin         => 'crafted',
                is_assemblable      => 1,
                unit_of_measure     => 'batch',
                unit_cost           => 18.50,   # will be recalculated from components in UI
                unit_price          => 28.00,
                status              => 'active',
                show_in_shop        => 0,
                hide_stock_count    => 0,
                list_in_marketplace => 0,
                accepts_points      => 0,
                is_consumable       => 0,
                is_reusable         => 0,
                created_by          => $by,
                created_at          => $now,
                updated_at          => $now,
            });
            push @log, "$kit_sku: created as assemblable kit";
        }

        # Link several components as an example BOM (now using more of the expanded grain list)
        my @components = (
            { sku => 'BREW-GRAIN-PALE2',  qty => 4.0,  unit => 'kg' },
            { sku => 'BREW-GRAIN-MUN',    qty => 0.75, unit => 'kg' },
            { sku => 'BREW-GRAIN-C60',    qty => 0.4,  unit => 'kg' },
            { sku => 'BREW-GRAIN-CARA-P', qty => 0.3,  unit => 'kg' },
            { sku => 'BREW-HOP-SAAZ-100', qty => 2.0,  unit => '100g' },
            { sku => 'BREW-YEAST-W34-70', qty => 1,    unit => 'each' },
        );

        for my $comp (@components) {
            my $comp_item = $schema->resultset('Accounting::InventoryItem')->find({
                sitename => $target_site, sku => $comp->{sku}
            });
            next unless $comp_item;

            $schema->resultset('Accounting::InventoryItemBOM')->update_or_create({
                parent_item_id    => $kit->id,
                component_item_id => $comp_item->id,
                quantity          => $comp->{qty},
                unit              => $comp->{unit},
                is_optional       => 0,
                sort_order        => 10,
                notes             => 'Brew starter BOM example',
                created_at        => $now,
                updated_at        => $now,
            });
            $bom_created++;
        }
    };
    if ($@) {
        push @log, "BOM kit: ERROR — $@";
    } else {
        push @log, "Example brew BOM kit created/updated with $bom_created component lines";
    }

    my $summary = "Brew ingredients seed for sitename=$target_site: $created created, $skipped skipped/updated, BOM lines: $bom_created.";
    if ($legacy_imported) {
        $summary .= " (plus $legacy_imported items imported from real Forager legacy data)";
    }
    $c->stash(
        seed_log  => \@log,
        summary   => $summary,
        sitename  => $target_site,
        template  => 'Inventory/seed_result.tt',
    );
}

sub timesheet :Path('/Inventory/timesheet') :Args(0) {
    my ($self, $c) = @_;

    $c->stash->{debug_errors} = [] unless defined $c->stash->{debug_errors};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'timesheet',
        'Entered Inventory timesheet');

    my $schema   = $self->_schema($c);
    my $sitename = $self->_sitename($c);

    my (@todos, @recent_intervals);
    eval {
        my $inv_project = $schema->resultset('Project')->search(
            { project_code => 'Inventory' },
            { rows => 1 }
        )->first;

        if ($inv_project) {
            @todos = $schema->resultset('Todo')->search(
                { project_id => $inv_project->id },
                { order_by   => [{ -asc => 'status' }, { -desc => 'priority' }] }
            )->all;

            for my $todo (@todos) {
                my $accum = $todo->accumulative_time || '00:00:00';
                $accum = '00:00:00' unless $accum =~ /^\d+:\d+/;
                $todo->{_accum_display} = $accum;
            }

            @recent_intervals = $schema->resultset('TodoInterval')->search(
                { 'todo.project_id' => $inv_project->id },
                {
                    join     => 'todo',
                    prefetch => 'todo',
                    order_by => { -desc => 'me.record_id' },
                    rows     => 50,
                }
            )->all;
        }
    };
    if ($@) {
        push @{$c->stash->{debug_errors}}, "Timesheet load error: $@";
    }

    $c->stash(
        todos            => \@todos,
        recent_intervals => \@recent_intervals,
        sitename         => $sitename,
        template         => 'Inventory/timesheet.tt',
    );
}

sub timesheet_log :Path('/Inventory/timesheet/log') :Args(0) {
    my ($self, $c) = @_;

    my $params   = $c->req->body_parameters;
    my $schema   = $self->_schema($c);
    my $username = $c->session->{username} || 'admin';
    my $user_id  = $c->session->{user_id};

    my $todo_id  = $params->{todo_id}  or do {
        $c->flash->{error_msg} = 'No todo selected.';
        $c->res->redirect($c->uri_for('/Inventory/timesheet'));
        return;
    };

    my $hours    = int($params->{hours}   || 0);
    my $minutes  = int($params->{minutes} || 0);
    my $log_date = $params->{log_date} || Comserv::Util::AppTime->today_utc_ymd;
    my $note     = $params->{note} || '';

    unless ($hours > 0 || $minutes > 0) {
        $c->flash->{error_msg} = 'Please enter at least 1 minute of time.';
        $c->res->redirect($c->uri_for('/Inventory/timesheet'));
        return;
    }

    my $todo;
    eval { $todo = $schema->resultset('Todo')->find($todo_id) };
    unless ($todo) {
        $c->flash->{error_msg} = 'Todo not found.';
        $c->res->redirect($c->uri_for('/Inventory/timesheet'));
        return;
    }

    my $elapsed_secs = $hours * 3600 + $minutes * 60;
    my $elapsed_str  = sprintf('%02d:%02d:%02d',
        $hours, $minutes, 0);

    eval {
        $schema->txn_do(sub {
            $schema->resultset('TodoInterval')->create({
                todo_record_id => $todo_id,
                start_date     => $log_date,
                start_time     => '00:00:00',
                end_date       => $log_date,
                end_time       => sprintf('%02d:%02d:00', $hours, $minutes),
                interval_type  => 'actual',
                status         => 'completed',
                last_mod_by    => $username,
                last_mod_date  => $log_date,
            });

            my $existing = $todo->accumulative_time || '00:00:00';
            $existing = '00:00:00' unless $existing =~ /^\d+:\d+/;
            my ($ah, $am, $as_) = split(':', $existing);
            $ah = int($ah // 0); $am = int($am // 0); $as_ = int($as_ // 0);
            my $total_secs = ($ah * 3600 + $am * 60 + $as_) + $elapsed_secs;
            my $new_accum  = sprintf('%02d:%02d:%02d',
                int($total_secs / 3600),
                int(($total_secs % 3600) / 60),
                $total_secs % 60);

            $todo->update({
                accumulative_time => $new_accum,
                last_mod_by       => $username,
                last_mod_date     => $log_date,
            });
        });
    };

    if ($@) {
        $c->flash->{error_msg} = "Failed to log time: $@";
        $c->res->redirect($c->uri_for('/Inventory/timesheet'));
        return;
    }

    if ($todo->billable && $todo->point_rate && $todo->point_rate > 0 && $user_id) {
        my $hours_decimal = $elapsed_secs / 3600;
        my $points_earned = $todo->point_rate * $hours_decimal;
        if ($points_earned >= 0.0001) {
            eval {
                my $ps = Comserv::Util::PointSystem->new(c => $c);
                $ps->credit(
                    user_id          => $user_id,
                    amount           => $points_earned,
                    transaction_type => 'work',
                    description      => 'Inventory work: ' . $todo->subject
                        . ' — ' . $hours . 'h ' . $minutes . 'm'
                        . ($note ? " ($note)" : ''),
                    reference_type   => 'todo',
                    reference_id     => $todo_id,
                );
            };
            if ($@) {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                    'timesheet_log', "Point credit failed: $@");
            }
        }
    }

    $c->flash->{success_msg} = sprintf(
        'Logged %dh %dm against "%s".%s',
        $hours, $minutes, $todo->subject,
        ($todo->billable && $todo->point_rate && $todo->point_rate > 0 && $user_id)
            ? ' Points credited.' : ''
    );
    $c->res->redirect($c->uri_for('/Inventory/timesheet'));
}

# =========================================================================
# API — Future Accounting / External Integration
# =========================================================================

# -------------------------------------------------------------------------
# _api_auth — shared token check for external API calls
# Returns 1 if request is authorised (valid token OR admin session).
# Sends 401 JSON and returns 0 if not authorised.
# -------------------------------------------------------------------------

sub _api_auth {
    my ($self, $c) = @_;

    my $roles    = $c->session->{roles} // [];
    my $is_admin = 0;
    if (ref($roles) eq 'ARRAY') {
        $is_admin = grep { lc($_) eq 'admin' } @$roles;
    } elsif (!ref($roles) && $roles) {
        $is_admin = ($roles =~ /\badmin\b/i) ? 1 : 0;
    }
    $is_admin ||= 1 if ($c->session->{username} // '') eq 'Shanta';

    unless ($is_admin) {
        my $token = $c->req->header('X-API-Token')
                 || $c->req->params->{api_token};
        my $expected = $c->config->{api_token} || $ENV{COMSERV_API_TOKEN} || '';
        if (!$expected || $token ne $expected) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_api_auth',
                'API token auth failed from ' . ($c->req->address || 'unknown'));
            $c->res->status(401);
            $c->res->content_type('application/json');
            $c->res->body('{"error":"Unauthorized"}');
            $c->detach;
            return 0;
        }
    }
    return 1;
}

# -------------------------------------------------------------------------
# POST /Inventory/api/transaction
# Create an inventory transaction (stock adjustment) via API.
#
# JSON body (or form params):
#   item_id          (required) — inventory_items.id
#   transaction_type (required) — receive | issue | adjust_up | adjust_down |
#                                  produce | consume | transfer | return
#   quantity         (required) — positive number
#   location_id      (optional) — inventory_locations.id
#   unit_cost        (optional) — override unit cost for GL valuation
#   reference_number (optional) — external reference (PO#, invoice#, etc.)
#   notes            (optional)
#   sitename         (optional) — defaults to session sitename
#
# Returns JSON:
#   { "transaction_id": <id>, "gl_entry_id": <id|null>, "status": "ok" }
# -------------------------------------------------------------------------

sub api_transaction :Path('/Inventory/api/transaction') :Args(0) {
    my ($self, $c) = @_;

    return unless $self->_api_auth($c);

    if ($c->req->method ne 'POST') {
        $c->res->status(405);
        $c->res->content_type('application/json');
        $c->res->body('{"error":"Method not allowed — use POST"}');
        $c->detach;
        return;
    }

    require JSON;

    my $params;
    my $body = $c->req->body_text;
    if ($body && $c->req->content_type =~ m{application/json}i) {
        eval { $params = JSON::decode_json($body) };
        if ($@) {
            $c->res->status(400);
            $c->res->content_type('application/json');
            $c->res->body('{"error":"Invalid JSON body"}');
            $c->detach;
            return;
        }
    } else {
        $params = $c->req->body_parameters;
    }

    my $item_id  = $params->{item_id};
    my $type     = $params->{transaction_type};
    my $qty      = $params->{quantity};

    unless ($item_id && $type && defined $qty && $qty > 0) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body('{"error":"Required: item_id, transaction_type, quantity (>0)"}');
        $c->detach;
        return;
    }

    my $schema   = $self->_schema($c);
    my $sitename = $params->{sitename} || $self->_sitename($c);
    my $loc_id   = $params->{location_id};
    my $now      = $self->_now();
    my $today    = substr($now, 0, 10);

    my ($txn_id, $gl_entry_id, $err);

    eval {
        $schema->txn_do(sub {
            # Shared with the scan flow (Util::Inventory::StockTxn, 2026-11-16).
            require Comserv::Util::Inventory::StockTxn;
            ($txn_id, $gl_entry_id) = Comserv::Util::Inventory::StockTxn->post($schema,
                item_id          => $item_id,
                type             => $type,
                qty              => $qty,
                location_id      => $loc_id,
                sitename         => $sitename,
                unit_cost        => $params->{unit_cost},
                reference_number => $params->{reference_number},
                notes            => $params->{notes},
                user_id          => $c->session->{user_id},
                username         => $c->session->{username},
                now              => $now,
                today            => $today,
            );
        });
    };
    if ($@) {
        $err = $@;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_transaction', "API transaction failed: $err");
        $c->res->status(500);
        $c->res->content_type('application/json');
        $c->res->body(JSON::encode_json({ error => "Transaction failed: $err" }));
        $c->detach;
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_transaction',
        "API transaction created: id=$txn_id gl_entry_id=" . ($gl_entry_id || 'none'));
    $c->res->status(201);
    $c->res->content_type('application/json');
    $c->res->body(JSON::encode_json({
        status         => 'ok',
        transaction_id => $txn_id,
        gl_entry_id    => $gl_entry_id,
    }));
    $c->detach;
}

# -------------------------------------------------------------------------
# Consignment
# -------------------------------------------------------------------------

sub consignment_partners :Path('/Inventory/consignment/partners') :Args(0) {
    my ($self, $c) = @_;
    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    if ($c->req->method eq 'POST') {
        my $p = $c->req->body_parameters;
        my $action = $p->{action} || 'create';

        if ($action eq 'delete') {
            eval {
                my $partner = $schema->resultset('Accounting::InventoryConsignmentPartner')->find($p->{partner_id});
                $partner->delete if $partner && $partner->sitename eq $sitename;
            };
            $c->flash->{error_msg} = "Delete failed: $@" if $@;
            $c->flash->{success_msg} = 'Partner deleted.' unless $@;
        } else {
            my $id = $p->{partner_id};
            eval {
                my %data = (
                    sitename           => $sitename,
                    name               => $p->{name} || die("Name required\n"),
                    contact_name       => $p->{contact_name}   || undef,
                    phone              => $p->{phone}           || undef,
                    email              => $p->{email}           || undef,
                    address            => $p->{address}         || undef,
                    commission_percent => $p->{commission_percent} || 0,
                    payment_terms      => $p->{payment_terms}   || undef,
                    notes              => $p->{notes}           || undef,
                    status             => $p->{status}          || 'active',
                    created_by         => $c->session->{username} || 'admin',
                );
                if ($id) {
                    my $partner = $schema->resultset('Accounting::InventoryConsignmentPartner')->find($id);
                    $partner->update(\%data) if $partner && $partner->sitename eq $sitename;
                } else {
                    $schema->resultset('Accounting::InventoryConsignmentPartner')->create(\%data);
                }
            };
            $c->flash->{error_msg}   = "Save failed: $@" if $@;
            $c->flash->{success_msg} = 'Partner saved.'  unless $@;
        }
        $c->res->redirect($c->uri_for('/Inventory/consignment/partners'));
        $c->detach;
    }

    my (@partners, $edit_partner);
    eval { @partners = $schema->resultset('Accounting::InventoryConsignmentPartner')->search(
        { sitename => $sitename }, { order_by => 'name' })->all };
    my $edit_id = $c->req->params->{edit};
    if ($edit_id) {
        ($edit_partner) = grep { $_->id == $edit_id } @partners;
    }

    $c->stash(
        partners      => \@partners,
        edit_partner  => $edit_partner,
        sitename      => $sitename,
        template      => 'Inventory/consignment/partners.tt',
    );
}

sub consignment_list :Path('/Inventory/consignment') :Args(0) {
    my ($self, $c) = @_;
    my $sitename        = $self->_sitename($c);
    my $schema          = $self->_schema($c);
    my $status          = $c->req->params->{status} || 'open';
    my $source_sitename = $c->req->params->{source_sitename} || $sitename;

    my %where = ('me.sitename' => $source_sitename);
    $where{'me.status'} = $status if $status ne 'all';

    my @consignments;
    eval {
        # No prefetch of 'lines': DBIC emits that relationship as the join alias
        # "lines", and LINES is a reserved word in MariaDB, so every prefetch of it
        # is a syntax error and the whole list came back empty. Lazy loading the
        # lines is the path that works.
        @consignments = $schema->resultset('Accounting::InventoryConsignment')->search(
            \%where,
            { order_by => { -desc => 'me.date_sent' } }
        )->all;
    };
    push @{$c->stash->{debug_errors}}, "Consignment list error: $@" if $@;

    # Photo counts hang off a placement (location + partner + item), not a
    # consignment batch. The list page is the only place a person already goes,
    # so the count entry has to be here or the screen is unreachable.
    my @placements;
    eval {
        @placements = $schema->resultset('Accounting::InventoryConsignmentPlacement')->search(
            { 'me.sitename' => $source_sitename, 'me.status' => 'active' },
            { prefetch => [qw(location partner item)], order_by => 'me.id' }
        )->all;
    };
    push @{$c->stash->{debug_errors}}, "Placement list error: $@" if $@;

    $c->stash(
        consignments    => \@consignments,
        placements      => \@placements,
        filter_status   => $status,
        sitename        => $sitename,
        source_sitename => $source_sitename,
        template        => 'Inventory/consignment/list.tt',
    );
}

sub consignment_new :Path('/Inventory/consignment/new') :Args(0) {
    my ($self, $c) = @_;
    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);
    my $now      = $self->_now();

    if ($c->req->method eq 'POST') {
        my $p = $c->req->body_parameters;
        my $inv_sitename = $p->{source_sitename} || $sitename;
        eval {
            die "Partner required\n" unless $p->{partner_id};
            die "Date sent required\n" unless $p->{date_sent};

            my $consignment = $schema->resultset('Accounting::InventoryConsignment')->create({
                sitename         => $inv_sitename,
                partner_id       => $p->{partner_id},
                reference_number => $p->{reference_number} || undef,
                date_sent        => $p->{date_sent},
                status           => 'open',
                notes            => $p->{notes} || undef,
                created_by       => $c->session->{username} || 'admin',
            });

            my %lines_by_idx;
            for my $key (keys %$p) {
                if ($key =~ /^(item_id|quantity|retail_price|line_notes|line_notes_plain|fil_type|fil_color|options_selected)_(\d+)$/) {
                    $lines_by_idx{$2}{$1} = $p->{$key};
                }
            }

            for my $i (sort { $a <=> $b } keys %lines_by_idx) {
                my $l = $lines_by_idx{$i};
                next unless $l->{item_id} && ($l->{quantity} || 0) > 0;
                my $item_id      = $l->{item_id};
                my $qty          = $l->{quantity};
                my $retail_price = $l->{retail_price};
                my $fil_type  = $l->{fil_type}  || '';
                my $fil_color = $l->{fil_color} || '';
                my $opts_str     = '';
                if ($fil_type || $fil_color) {
                    $opts_str = '[FIL:' . $fil_type . ',' . $fil_color . ']';
                }
                # line_notes is the 3D special-request field; line_notes_plain is for non-3D items
                my $user_note = $l->{line_notes} || $l->{line_notes_plain} || '';
                my $line_note = $opts_str
                    ? ($user_note ? "$opts_str $user_note" : $opts_str)
                    : $user_note || undef;
                $schema->resultset('Accounting::InventoryConsignmentLine')->create({
                    consignment_id    => $consignment->id,
                    item_id           => $item_id,
                    quantity_sent     => $qty,
                    quantity_sold     => 0,
                    quantity_returned => 0,
                    retail_price      => $retail_price || undef,
                    notes             => $line_note    || undef,
                });
                $schema->resultset('Accounting::InventoryTransaction')->create({
                    sitename         => $inv_sitename,
                    item_id          => $item_id,
                    transaction_type => 'consignment_out',
                    quantity         => -($qty),
                    reference_number => 'CONSIGN-' . $consignment->id,
                    notes            => 'Consigned to ' . ($consignment->partner->name // ''),
                    performed_by     => $c->session->{username} || 'admin',
                    transaction_date => $now,
                });
            }
        };
        if ($@) {
            $c->stash(
                error_msg       => "Failed: $@",
                source_sitename => $p->{source_sitename} || '',
            );
        } else {
            $c->flash->{success_msg} = 'Consignment created.';
            $c->res->redirect($c->uri_for('/Inventory/consignment',
                ($p->{source_sitename} && $p->{source_sitename} ne $sitename)
                    ? { source_sitename => $p->{source_sitename} } : ()
            ));
            $c->detach;
        }
    }

    my $source_sitename = $c->req->params->{source_sitename} || $sitename;
    my (@partners, @items, @all_sitenames, @avail_filaments);
    eval {
        @partners = $schema->resultset('Accounting::InventoryConsignmentPartner')->search(
            { sitename => $source_sitename, status => 'active' }, { order_by => 'name' })->all;
    };
    eval {
        @items = $schema->resultset('Accounting::InventoryItem')->search(
            { sitename => $source_sitename, status => 'active', show_in_shop => 1 },
            { columns => [qw(id name sku unit_price unit_cost unit_of_measure category item_origin)],
              order_by => 'name' })->all;
    };
    eval {
        my @sites = $schema->resultset('Site')->search({}, { order_by => 'name' })->all;
        @all_sitenames = map { $_->name } @sites;
    };
    eval {
        my $dbh = $schema->storage->dbh;
        my $rows = $dbh->selectall_arrayref(
            'SELECT i.id, i.name,
                    COALESCE(SUM(sl.quantity_on_hand),0) - COALESCE(SUM(sl.quantity_reserved),0) AS avail
             FROM inventory_items i
             LEFT JOIN inventory_stock_levels sl ON sl.item_id = i.id
             WHERE i.sitename = ?
               AND (i.category LIKE ? OR i.category LIKE ? OR i.name LIKE ?)
               AND i.status = ?
             GROUP BY i.id, i.name
             ORDER BY i.name',
            { Slice => {} }, $source_sitename, '%filament%', '%3d_fil%', '%ilament%', 'active'
        );
        my %fil_det;
        eval {
            my $dr = $dbh->selectall_arrayref(
                'SELECT id, filament_color, filament_type FROM inventory_items WHERE sitename = ?',
                { Slice => {} }, $source_sitename);
            %fil_det = map { $_->{id} => $_ } @$dr;
        };
        for my $r (@$rows) {
            my $d = $fil_det{$r->{id}} || {};
            push @avail_filaments, {
                id    => $r->{id},
                name  => $r->{name},
                avail => $r->{avail},
                type  => $d->{filament_type}  || '',
                color => $d->{filament_color} || '',
            };
        }
    };

    use JSON qw(encode_json);
    $c->stash(
        partners           => \@partners,
        items              => \@items,
        sitename           => $sitename,
        source_sitename    => $source_sitename,
        all_sitenames      => \@all_sitenames,
        avail_filaments    => \@avail_filaments,
        avail_filaments_json => encode_json(\@avail_filaments),
        template           => 'Inventory/consignment/new.tt',
    );
}

sub consignment_view :Path('/Inventory/consignment/view') :Args(1) {
    my ($self, $c, $id) = @_;
    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my $consignment;
    # Never prefetch 'lines': DBIC emits that relationship as the join alias "lines",
    # and LINES is reserved in MariaDB, so the query is a syntax error and the page
    # reported a real batch as "Consignment not found". Lazy relation access works.
    eval {
        $consignment = $schema->resultset('Accounting::InventoryConsignment')->find(
            { 'me.id' => $id, 'me.sitename' => $sitename }
        );
    };
    unless ($consignment) {
        eval {
            $consignment = $schema->resultset('Accounting::InventoryConsignment')
                ->find({ 'me.id' => $id, 'me.sitename' => $sitename });
            $consignment->lines->all if $consignment;
        };
        push @{ $c->stash->{debug_errors} ||= [] }, "Consignment load (fallback): $@" if $@;
    }
    unless ($consignment) {
        $c->flash->{error_msg} = 'Consignment not found.';
        $c->res->redirect($c->uri_for('/Inventory/consignment'));
        $c->detach;
    }

    my %site_info;
    eval {
        my $site = $schema->resultset('Site')->search({ name => $sitename })->first;
        if ($site) {
            my @cfgs = $schema->resultset('SiteConfig')->search({ site_id => $site->id })->all;
            %site_info = map { $_->config_key => $_->config_value } @cfgs;
            $site_info{display_name} ||= $site->site_display_name || $sitename;
            $site_info{email}        ||= $site->mail_from || '';
        }
    };

    # The invoice is the anchor for both tracks — consignment refill and direct sale. This
    # batch exists because a count sold these units and billed for them, so carry that count
    # and its invoice onto the page rather than leaving the batch without a reason.
    my ($source_count, $invoice, @jobs);
    eval {
        $source_count = $schema->resultset('Accounting::InventoryLocationCount')->search(
            { 'me.consignment_id' => $consignment->id },
            { order_by => { -desc => 'me.id' } })->first;
        if ($source_count && $source_count->invoice_id) {
            $invoice = $schema->resultset('Accounting::InventoryCustomerInvoice')
                ->find($source_count->invoice_id);
        }
        @jobs = $schema->resultset('Printing3dJob')->search(
            { 'me.consignment_id' => $consignment->id }, { order_by => 'me.id' })->all;
    };
    push @{ $c->stash->{debug_errors} ||= [] }, "Consignment origin error: $@" if $@;

    $c->stash(
        consignment  => $consignment,
        source_count => $source_count,
        invoice      => $invoice,
        jobs         => \@jobs,
        sitename     => $sitename,
        site_info    => \%site_info,
        template     => 'Inventory/consignment/view.tt',
    );
}

sub consignment_queue :Path('/Inventory/consignment/queue') :Args(1) {
    my ($self, $c, $id) = @_;
    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my $consignment;
    eval {
        # 'lines' cannot be prefetched here: MariaDB reserves LINES, so DBIC's join
        # alias is a syntax error. Lazy loading works.
        $consignment = $schema->resultset('Accounting::InventoryConsignment')->find(
            { 'me.id' => $id, 'me.sitename' => $sitename }
        );
    };
    unless ($consignment) {
        $c->flash->{error_msg} = 'Consignment not found.';
        $c->res->redirect($c->uri_for('/Inventory/consignment'));
        $c->detach;
    }

    my $p = $c->req->body_params;
    my @lines = $consignment->lines->all;
    my $queued = 0;
    my @errors;

    for my $line (@lines) {
        my $line_id  = $line->id;
        my $qty_key  = "qty_$line_id";
        my $fil_key  = "filament_$line_id";
        my $col_key  = "colour_$line_id";
        my $qty = $p->{$qty_key};
        next unless defined $qty && $qty =~ /^\d+$/ && $qty > 0;

        my $item = $line->item;
        eval {
            $schema->resultset('Printing3dJob')->create({
                sitename            => $sitename,
                model_id            => undef,
                consignment_id      => $id,
                consignment_line_id => $line_id,
                item_name           => ($item ? $item->name : 'Unknown'),
                user_id             => $c->session->{user_id} || 0,
                username            => $c->session->{username} || 'admin',
                status              => 'queued',
                quantity            => $qty,
                filament_type       => $p->{$fil_key} || undef,
                filament_color      => $p->{$col_key} || undef,
                notes               => 'Consignment #' . $id . ' for ' . $consignment->partner->name
                                       . ($line->notes ? ' — ' . $line->notes : ''),
                inventory_reserved  => 0,
                created_at          => _now(),
            });
            $queued++;
        };
        push @errors, "Line $line_id: $@" if $@;
    }

    if (@errors) {
        $c->flash->{error_msg} = 'Some jobs failed: ' . join('; ', @errors);
    } else {
        $c->flash->{success_msg} = "$queued print job(s) added to the queue.";
    }
    $c->res->redirect($c->uri_for('/Inventory/consignment/view', $id));
    $c->detach;
}

sub consignment_print :Path('/Inventory/consignment/print') :Args(1) {
    my ($self, $c, $id) = @_;
    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    my $consignment;
    eval {
        # See consignment_queue: prefetching 'lines' is a MariaDB syntax error
        # (LINES is reserved), so the print page could never find its batch.
        $consignment = $schema->resultset('Accounting::InventoryConsignment')->search(
            { 'me.id' => $id, 'me.sitename' => $sitename }
        )->first;
    };
    unless ($consignment) {
        $c->flash->{error_msg} = 'Consignment not found.';
        $c->res->redirect($c->uri_for('/Inventory/consignment'));
        $c->detach;
    }

    my %site_info;
    eval {
        my $site = $schema->resultset('Site')->search({ name => $sitename })->first;
        if ($site) {
            my @cfgs = $schema->resultset('SiteConfig')->search({ site_id => $site->id })->all;
            %site_info = map { $_->config_key => $_->config_value } @cfgs;
            $site_info{display_name} ||= $site->site_display_name || $sitename;
            $site_info{email}        ||= $site->mail_from || '';
        }
    };

    $c->stash(
        consignment => $consignment,
        sitename    => $sitename,
        site_info   => \%site_info,
        no_wrapper  => 1,
        template    => 'Inventory/consignment/print.tt',
    );
}

# ============================================================
# Consignment location count (photo -> text -> inventory -> invoice -> top-up)
# See .hermes/plans/2026-11-05-consignment-location-count-photo.md
# ============================================================

sub _count_root {
    my ($self, $c) = @_;
    my $home = eval { $c->config->{home} } || eval { $c->path_to()->stringify } || '.';
    return $home;
}

# One comparable key for the two timestamp shapes in play ("2026-11-29 16:49:31"
# from the photo reads, "2026-11-06T16:07:43" from DBIC). Plain string compare
# only works once the T and any zone/subseconds are gone.
sub _ts_key {
    my ($self, $t) = @_;
    # A DateTime has to stringify first: returning '' for any reference made the count
    # photo lose every newest-photo comparison whenever a column was inflated.
    $t = "$t" if ref $t;
    $t = '' unless defined $t;
    $t =~ s/T/ /;
    $t =~ s/\.\d+//;
    $t =~ s/\s*Z$//;
    $t =~ s/\s+$//;
    return $t;
}

# Start the photo-reading worker detached from the request. The child exec()s a
# fresh perl, so it must not inherit the listening socket or the DB handle: every
# descriptor above stderr is closed before the exec.
sub _spawn_count_worker {
    my ($self, $c, $count_id) = @_;

    my $script = eval { $c->path_to('script', 'consignment_count_worker.pl')->stringify }
              || 'script/consignment_count_worker.pl';
    my $logdir = eval { $c->path_to('logs')->stringify } || 'logs';
    mkdir $logdir unless -d $logdir;
    my $log = "$logdir/consignment_count_worker.log";

    my $pid = fork;
    unless (defined $pid) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            '_spawn_count_worker', "fork failed for count #$count_id: $!");
        return;
    }

    if (!$pid) {
        eval {
            require POSIX;
            POSIX::setsid();
            open STDIN,  '<',  '/dev/null';
            open STDOUT, '>>', $log;
            open STDERR, '>>', $log;
            POSIX::close($_) for 3 .. 1023;
        };
        exec($^X, $script, $count_id);
        require POSIX;
        POSIX::_exit(1);
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__,
        '_spawn_count_worker', "spawned worker pid $pid for count #$count_id");
    return $pid;
}

# Stop only the worker whose command line is this count id.
sub _stop_count_worker {
    my ($self, $count_id) = @_;
    return unless $count_id =~ /^\d+$/;
    return unless opendir my $dh, '/proc';
    while (my $p = readdir $dh) {
        next unless $p =~ /^\d+$/ && $p > 1;
        open my $fh, '<', "/proc/$p/cmdline" or next;
        local $/;
        my $cmd = <$fh> // '';
        close $fh;
        $cmd =~ s/\0/ /g;
        next unless $cmd =~ /consignment_count_worker\.pl\s+\Q$count_id\E(?:\s|$)/;
        kill 'TERM', $p;
    }
    closedir $dh;
    return;
}

sub _count_placement {
    my ($self, $c, $placement_id) = @_;
    my $schema = $self->_schema($c);
    return eval {
        $schema->resultset('Accounting::InventoryConsignmentPlacement')->find(
            { 'me.id' => $placement_id, 'me.status' => 'active' },
            { prefetch => [qw(location partner item)] });
    };
}

# Stream a stored photo back to the browser inline (not as an attachment) so a
# page can show it, with no caching so a replaced photo is never stale.
sub _send_inline_image {
    my ($self, $c, $path, $mime) = @_;
    open(my $fh, '<:raw', $path) or do {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_send_inline_image',
            "Cannot read stored photo $path: $!");
        $c->res->status(500);
        $c->res->content_type('text/plain');
        $c->res->body('The stored photo could not be read.');
        return $c->detach;
    };
    $c->res->content_type($mime || 'image/jpeg');
    $c->res->header('Content-Length' => -s $path);
    $c->res->header('Cache-Control' => 'no-cache, no-store, must-revalidate');
    $c->res->header('Pragma' => 'no-cache');
    $c->res->header('Expires' => '0');
    local $/ = undef;
    $c->res->body(<$fh>);
    close $fh;
    return $c->detach;
}

sub _image_mime_for {
    my ($self, $path) = @_;
    return 'image/png'  if $path =~ /\.png$/i;
    return 'image/webp' if $path =~ /\.webp$/i;
    return 'image/gif'  if $path =~ /\.gif$/i;
    return 'image/jpeg';
}

# Same, for a photo read of this location (data/photo_reads). The app photo reader
# keeps those as debug backups, and the container page shows the last one taken.
sub consignment_count_photo_read :Path('/Inventory/consignment/count/photo-read') :Args(1) {
    my ($self, $c, $read_id) = @_;
    require Comserv::Util::Inventory::PhotoRead;
    my $pr   = Comserv::Util::Inventory::PhotoRead->new(root => $self->_count_root($c));
    my $path = $pr->photo_file($self->_sitename($c), $read_id);
    unless ($path) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'consignment_count_photo_read',
            "No stored photo for read $read_id");
        $c->res->status(404);
        $c->res->content_type('text/plain');
        $c->res->body('No photo is held for this read.');
        return $c->detach;
    }
    return $self->_send_inline_image($c, $path, $self->_image_mime_for($path));
}

sub consignment_count_photo :Path('/Inventory/consignment/count/photo') :Args(1) {
    my ($self, $c, $count_id) = @_;
    my $schema = $self->_schema($c);

    # Scoped to the caller's site, like the photo-read route beside it: a count id
    # alone must not let another site's photo be fetched by guessing.
    my $sitename = $self->_sitename($c);
    my $count = eval {
        $schema->resultset('Accounting::InventoryLocationCount')->find({
            'me.id'       => $count_id,
            'me.sitename' => $sitename,
        });
    };
    unless ($count) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'consignment_count_photo',
            "Count $count_id not found for site $sitename");
        $c->res->status(404);
        $c->res->content_type('text/plain');
        $c->res->body('No photo is held for this count.');
        return $c->detach;
    }

    my $path = $count->image_path // '';
    unless (length $path && -f $path) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'consignment_count_photo',
            "No stored photo for count $count_id (path: " . ($path || 'none') . ')');
        $c->res->status(404);
        $c->res->content_type('text/plain');
        $c->res->body($count->image_deleted_at
            ? 'The photo for this count was deleted when the count was applied.'
            : 'No photo is held for this count.');
        return $c->detach;
    }

    return $self->_send_inline_image($c, $path,
        ($count->image_mime && $count->image_mime =~ m{^image/}) ? $count->image_mime : $self->_image_mime_for($path));
}

sub consignment_count :Path('/Inventory/consignment/count') :Args(1) {
    my ($self, $c, $placement_id) = @_;
    my $schema = $self->_schema($c);
    require Comserv::Util::ConsignmentCountRun;
    my $run = Comserv::Util::ConsignmentCountRun->new(root => $self->_count_root($c));

    my $placement = $self->_count_placement($c, $placement_id);
    unless ($placement) {
        $c->flash->{error_msg} = 'Consignment placement not found.';
        $c->res->redirect($c->uri_for('/Inventory/consignment'));
        return $c->detach;
    }

    if ($c->req->method eq 'POST' && ($c->req->param('do') // '') eq 'save_target') {
        my @colours = $c->req->param('colour');
        my @qtys    = $c->req->param('qty');
        # scalar, not list: an absent field returns an empty list, which shifts every
        # later argument left (new_qty would land in new_colour).
        my $new_colour = scalar $c->req->param('new_colour');
        my $new_qty    = scalar $c->req->param('new_qty');
        my $ok = eval {
            $placement->set_maintained(\@colours, \@qtys, $new_colour, $new_qty);
        };
        if ($@ || !$ok) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'consignment_count',
                "Could not save maintained counts for placement $placement_id: " . ($@ || 'no colours'));
            $c->flash->{error_msg} = $@
                ? 'Could not save the maintained numbers.'
                : 'Enter at least one colour.';
        }
        else {
            $c->flash->{success_msg} = 'Maintained numbers saved. The next count is compared with these.';
        }
        $c->res->redirect($c->uri_for('/Inventory/consignment/count', $placement_id));
        return $c->detach;
    }

    if ($c->req->method eq 'POST') {
        my %args = (placement_id => $placement_id);
        my $upload = $c->req->upload('photo');
        my $text   = $c->req->param('text') // '';

        # Count a picture that is already stored. The app photo reader keeps photos
        # of this location; asking for the same shot again so it can be counted is
        # wasted work. The file is copied into the count flow exactly like an upload.
        if (($c->req->param('do') // '') eq 'count_from_read') {
            require Comserv::Util::Inventory::PhotoRead;
            my $read_id = $c->req->param('read_id') // '';
            my $path = Comserv::Util::Inventory::PhotoRead->new(root => $self->_count_root($c))
                ->photo_file($placement->sitename || $self->_sitename($c), $read_id);
            unless ($path) {
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'consignment_count',
                    "count_from_read: no photo on disk for read $read_id");
                $c->flash->{error_msg} = 'That photo is no longer on disk. Take a new one.';
                $c->res->redirect($c->uri_for('/Inventory/consignment/count', $placement_id));
                return $c->detach;
            }
            my $q = $run->queue_from_photo($c,
                placement_id => $placement_id,
                image_path   => $path,
                mime         => $self->_image_mime_for($path),
            );
            if ($q->{ok}) {
                $self->_spawn_count_worker($c, $q->{count_id});
                $c->res->redirect($c->uri_for('/Inventory/consignment/count/review', $q->{count_id}));
                return $c->detach;
            }
            $c->flash->{error_msg} = $q->{error} || 'Could not start the count.';
            $c->res->redirect($c->uri_for('/Inventory/consignment/count', $placement_id));
            return $c->detach;
        }

        if ($upload) {
            # Reading the photo is a CPU vision pass (minutes cold, ~20s warm). The
            # request must not wait for it: this server runs one worker, so a
            # synchronous read froze the whole app for 3.5 minutes (2026-11-06).
            # queue_from_photo stores the photo + a status='reading' row, and the
            # detached worker fills in the text; the review page polls for it.
            my $q = $run->queue_from_photo($c,
                placement_id => $placement_id,
                image_path   => $upload->tempname,
                mime         => $upload->type || 'image/jpeg',
            );
            if ($q->{ok}) {
                $self->_spawn_count_worker($c, $q->{count_id});
                $c->res->redirect($c->uri_for('/Inventory/consignment/count/review', $q->{count_id}));
                return $c->detach;
            }
            $c->flash->{error_msg} = $q->{error} || 'Could not store the photo.';
            $c->res->redirect($c->uri_for('/Inventory/consignment/count', $placement_id));
            return $c->detach;
        }

        if (length $text) {
            $args{text}   = $text;
            $args{source} = 'manual';
        }
        else {
            $c->flash->{error_msg} = 'Upload a photo of the container, or type the count.';
            $c->res->redirect($c->uri_for('/Inventory/consignment/count', $placement_id));
            return $c->detach;
        }

        my $res = $run->create_draft($c, %args);
        if ($res->{ok}) {
            $c->flash->{success_msg} = 'Draft count created from '
                . ($res->{engine} // 'entry') . ': ' . ($res->{raw_text} // '')
                . '. Check the text, then tick "text is correct" to apply it.';
            $c->res->redirect($c->uri_for('/Inventory/consignment/count/review', $res->{count_id}));
            return $c->detach;
        }
        $c->flash->{error_msg} = $res->{error} || 'Could not read the count.';
        $c->res->redirect($c->uri_for('/Inventory/consignment/count', $placement_id));
        return $c->detach;
    }

    my @counts = eval {
        $schema->resultset('Accounting::InventoryLocationCount')->search(
            { placement_id => $placement_id },
            { order_by => { -desc => 'id' }, rows => 20 })->all;
    };

    # The newest picture still held for this container. Two things can hold one:
    # a consignment count (its photo lives until the count is applied) and an app
    # photo read of this location (kept as a debug backup). Show whichever was
    # taken last, so the page reflects the last photo, not the last count photo.
    my $latest_photo;
    my $by_count = eval {
        $schema->resultset('Accounting::InventoryLocationCount')->search(
            {
                placement_id     => $placement_id,
                image_path       => { '!=', undef },
                image_deleted_at => undef,
            },
            { order_by => { -desc => 'id' }, rows => 1 })->single;
    };
    if ($by_count) {
        $latest_photo = {
            kind      => 'count',
            id        => $by_count->id,
            at        => $self->_ts_key($by_count->counted_at),
            read_text => $by_count->raw_text,
            engine    => $by_count->engine,
            status    => $by_count->status,
        };
    }

    require Comserv::Util::Inventory::PhotoRead;
    my $read = eval {
        Comserv::Util::Inventory::PhotoRead->new(root => $self->_count_root($c))
            ->latest_for_location($c,
                sitename    => ($placement->sitename || $self->_sitename($c)),
                location_id => $placement->location_id);
    };
    if ($read && (!$latest_photo || $self->_ts_key($read->{created_at}) gt $latest_photo->{at})) {
        $latest_photo = {
            kind      => 'read',
            id        => $read->{read_id},
            at        => $self->_ts_key($read->{created_at}),
            read_text => $read->{raw_text},
            engine    => $read->{engine},
            status    => $read->{status},
        };
    }

    my $target = $placement->target_map;
    my $total_target = 0;
    $total_target += $_ for values %$target;
    my @colours = $placement->colour_list;
    @colours = qw(blue yellow red green) unless @colours;

    $c->stash(
        placement    => $placement,
        item         => $placement->item,
        counts       => \@counts,
        latest_photo => $latest_photo,
        target       => $target,
        total_target => $total_target,
        colours      => \@colours,
        sitename     => $placement->sitename,
        template     => 'Inventory/consignment/count.tt',
    );
}

sub consignment_count_review :Path('/Inventory/consignment/count/review') :Args(1) {
    my ($self, $c, $count_id) = @_;
    my $schema = $self->_schema($c);
    require Comserv::Util::ConsignmentCountRun;
    my $run = Comserv::Util::ConsignmentCountRun->new(root => $self->_count_root($c));

    my $count = eval {
        $schema->resultset('Accounting::InventoryLocationCount')->find(
            { 'me.id' => $count_id }, { prefetch => [qw(placement partner item)] });
    };
    unless ($count) {
        $c->flash->{error_msg} = 'Count not found.';
        $c->res->redirect($c->uri_for('/Inventory/consignment'));
        return $c->detach;
    }
    # Session or stash only. _sitename() trusts a request sitename parameter.
    my $site = $c->session->{SiteName} || $c->stash->{SiteName} || '';
    my $count_site = $count->sitename // '';
    unless ($site ne '' && $count_site eq $site) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'consignment_count_review',
            'refused count #' . $count_id
            . ' session=' . ($site ne '' ? $site : '(none)')
            . ' count=' . ($count_site ne '' ? $count_site : '(none)'));
        $c->flash->{error_msg} = 'That count is not on this site.';
        $c->res->redirect($c->uri_for('/Inventory/consignment'));
        return $c->detach;
    }
    my $placement = $count->placement;

    # A killed worker (reboot, OOM) would leave the row 'reading' forever.
    if (($count->status // '') eq 'reading') {
        my $stale = eval {
            $schema->resultset('Accounting::InventoryLocationCount')->search({
                'me.id'         => $count->id,
                'me.status'     => 'reading',
                'me.counted_at' => { '<', \'UTC_TIMESTAMP() - INTERVAL 15 MINUTE' },
            })->count;
        };
        if ($stale) {
            $count->update({ status => 'failed', notes => 'The photo read stopped before it finished.' });
            $c->log->warn("count #$count_id read timed out");
        }
    }

    if ($c->req->method eq 'POST') {
        my $action = $c->req->param('do') || 'save';
        my $back   = $c->uri_for('/Inventory/consignment/count/review', $count_id);

        if ($action eq 'retry') {
            unless (($count->status // '') eq 'failed') {
                $c->flash->{error_msg} = 'Only a count whose read failed can be read again.';
                $c->res->redirect($back);
                return $c->detach;
            }
            $count->update({ status => 'reading', notes => undef });
            $self->_spawn_count_worker($c, $count->id);
            $c->flash->{success_msg} = 'Reading the photo again — the text will appear here.';
            $c->res->redirect($back);
            return $c->detach;
        }

        if ($action eq 'stop') {
            $self->_stop_count_worker($count->id);
            if (($count->status // '') eq 'reading') {
                $count->update({ status => 'failed', notes => 'Stopped. Pick another photo.' });
            }
            $c->flash->{success_msg} = 'Stopped.';
            $c->res->redirect($back);
            return $c->detach;
        }

        if (($count->status // '') eq 'reading') {
            $c->flash->{error_msg} = 'The photo is still being read. Wait for the text to appear.';
            $c->res->redirect($back);
            return $c->detach;
        }

        if ($action eq 'discard') {
            my $r = $run->discard($c, $count_id);
            $c->flash->{ $r->{ok} ? 'success_msg' : 'error_msg' } =
                $r->{ok} ? 'Draft count discarded and its photo deleted.' : ($r->{error} || 'Could not discard.');
            $c->res->redirect($placement
                ? $c->uri_for('/Inventory/consignment/count', $placement->id)
                : $c->uri_for('/Inventory/consignment'));
            return $c->detach;
        }

        # The container's colours decide the page. A number typed for each
        # colour wins over the photo text, including a read that saw nothing.
        my %posted_qty;
        my $any_qty = 0;
        for my $name ($c->req->param) {
            next unless defined $name && $name =~ /^qty_([a-z]+)$/;
            my $v = $c->req->param($name);
            $v = '' unless defined $v;
            $posted_qty{$1} = $v;
            $any_qty = 1 if $v =~ /\d/;
        }
        if ($any_qty) {
            my $u = $run->update_counts($c, $count_id, \%posted_qty);
            unless ($u->{ok}) {
                $c->flash->{error_msg} = $u->{error} || 'Could not save the colour counts.';
                $c->res->redirect($back);
                return $c->detach;
            }
        }

        my $text = $c->req->param('raw_text');
        if (!$any_qty && defined $text && length $text) {
            my $u = $run->update_text($c, $count_id, $text);
            unless ($u->{ok}) {
                $c->flash->{error_msg} = $u->{error} || 'Could not read that text.';
                $c->res->redirect($back);
                return $c->detach;
            }
        }

        if ($action eq 'apply') {
            unless ($c->req->param('confirm')) {
                $c->flash->{error_msg} = 'Tick "the numbers are correct" before applying the count.';
                $c->res->redirect($back);
                return $c->detach;
            }
            unless ($any_qty || (($count->raw_text // '') =~ /\S/)) {
                $c->flash->{error_msg} = 'Enter a number for each colour before applying. A blank is not zero.';
                $c->res->redirect($back);
                return $c->detach;
            }
            my $res = $run->apply($c, $count_id);
            $c->flash->{ $res->{ok} ? 'success_msg' : 'error_msg' } =
                $res->{ok} ? $res->{message} : ($res->{error} || 'Could not apply the count.');
            # The batch this apply just created is the next thing to work on. Landing back
            # on the count screen left it hidden in a list that only grows.
            $c->res->redirect(
                ($res->{ok} && $res->{consignment_id})
                    ? $c->uri_for('/Accounting/manufacturing/traveler_view', 'consignment-' . $res->{consignment_id})
                    : ($placement
                        ? $c->uri_for('/Inventory/consignment/count', $placement->id)
                        : $c->uri_for('/Inventory/consignment')));
            return $c->detach;
        }

        $c->flash->{success_msg} = 'Counted text saved. Photo still held until you apply.';
        $c->res->redirect($back);
        return $c->detach;
    }

    my @lines = $count->lines->search(undef, { order_by => 'sort_order' })->all;
    $c->stash(
        count     => $count,
        placement => $placement,
        item      => $count->item,
        lines     => \@lines,
        raw_text  => $count->raw_text,
        sitename  => $count->sitename,
        template  => 'Inventory/consignment/count_review.tt',
    );
}

sub consignment_delete :Path('/Inventory/consignment/delete') :Args(1) {
    my ($self, $c, $id) = @_;
    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);

    unless ($c->req->method eq 'POST') {
        $c->res->redirect($c->uri_for('/Inventory/consignment'));
        $c->detach;
    }

    eval {
        my $con = $schema->resultset('Accounting::InventoryConsignment')->find(
            { 'me.id' => $id, 'me.sitename' => $sitename }
        ) or die "Not found\n";
        die "Cannot delete a settled consignment\n" if $con->status eq 'settled';
        $con->delete;
    };
    if ($@) {
        $c->flash->{error_msg} = "Delete failed: $@";
    } else {
        $c->flash->{success_msg} = 'Consignment deleted.';
    }
    $c->res->redirect($c->uri_for('/Inventory/consignment'));
    $c->detach;
}

sub consignment_settle :Path('/Inventory/consignment/settle') :Args(1) {
    my ($self, $c, $id) = @_;
    my $sitename = $self->_sitename($c);
    my $schema   = $self->_schema($c);
    my $now      = $self->_now();

    unless ($c->req->method eq 'POST') {
        $c->res->redirect($c->uri_for('/Inventory/consignment/view', $id));
        $c->detach;
    }

    my $p = $c->req->body_parameters;

    eval {
        # No prefetch of 'lines' — MariaDB reserves LINES, so DBIC's join alias is a
        # syntax error and the settle page failed with "not found".
        my $consignment = $schema->resultset('Accounting::InventoryConsignment')->find(
            { 'me.id' => $id, 'me.sitename' => $sitename }
        ) or die "Consignment not found\n";

        die "Already settled\n" if $consignment->status eq 'settled';

        my $commission_pct = $consignment->partner->commission_percent || 0;
        my $total_gross    = 0;
        my $total_net      = 0;
        my $total_comm     = 0;

        my @line_ids    = $c->req->params->get_all('line_id');
        my @qty_solds   = $c->req->params->get_all('qty_sold');
        my @qty_returns = $c->req->params->get_all('qty_return');

        for my $i (0 .. $#line_ids) {
            my $line = $schema->resultset('Accounting::InventoryConsignmentLine')->find($line_ids[$i]);
            next unless $line && $line->consignment_id == $id;

            my $new_sold   = ($qty_solds[$i]   || 0) + ($line->quantity_sold     || 0);
            my $new_return = ($qty_returns[$i]  || 0) + ($line->quantity_returned || 0);
            $line->update({ quantity_sold => $new_sold, quantity_returned => $new_return });

            my $this_sold = $qty_solds[$i] || 0;
            if ($this_sold > 0 && $line->retail_price) {
                my $gross = $this_sold * $line->retail_price;
                $total_gross += $gross;
                $total_net   += $gross * (1 - $commission_pct / 100);
                $total_comm  += $gross * ($commission_pct / 100);

                $schema->resultset('Accounting::InventoryTransaction')->create({
                    sitename         => $sitename,
                    item_id          => $line->item_id,
                    transaction_type => 'consignment_sold',
                    quantity         => -$this_sold,
                    unit_cost        => $line->retail_price * (1 - $commission_pct / 100),
                    reference_number => 'CONSIGN-' . $id . '-SETTLE',
                    notes            => 'Settled with ' . $consignment->partner->name
                                        . sprintf(' (%.0f%% comm, net $%.2f)', $commission_pct, $gross * (1 - $commission_pct/100)),
                    performed_by     => $c->session->{username} || 'admin',
                    transaction_date => $now,
                });
            }
            if (($qty_returns[$i] || 0) > 0) {
                $schema->resultset('Accounting::InventoryTransaction')->create({
                    sitename         => $sitename,
                    item_id          => $line->item_id,
                    transaction_type => 'consignment_return',
                    quantity         => $qty_returns[$i],
                    reference_number => 'CONSIGN-' . $id . '-RETURN',
                    notes            => 'Returned from ' . $consignment->partner->name,
                    performed_by     => $c->session->{username} || 'admin',
                    transaction_date => $now,
                });
            }
        }

        my $all_lines  = [$consignment->lines->all];
        my $all_done   = 1;
        my $any_sold   = 0;
        for my $l (@$all_lines) {
            $l->discard_changes;
            my $outstanding = $l->quantity_sent - $l->quantity_sold - $l->quantity_returned;
            $all_done = 0 if $outstanding > 0;
            $any_sold = 1 if $l->quantity_sold > 0;
        }
        my $new_status = $all_done ? 'settled' : ($any_sold ? 'partially_settled' : 'open');
        $consignment->update({ status => $new_status });

        if ($total_gross > 0 && $p->{create_gl}) {
            my $income_account_id = $p->{income_account_id} || undef;
            my $ar_account_id     = $p->{ar_account_id}     || undef;
            my $comm_account_id   = $p->{comm_account_id}   || undef;

            if ($income_account_id && $ar_account_id) {
                my $gl = $schema->resultset('Accounting::GlEntry')->create({
                    sitename    => $sitename,
                    entry_date  => $now,
                    description => sprintf('Consignment settlement — %s (%.0f%% commission)',
                                    $consignment->partner->name, $commission_pct),
                    reference   => 'CONSIGN-' . $id . '-GL',
                    created_by  => $c->session->{username} || 'admin',
                    created_at  => $now,
                });
                $schema->resultset('Accounting::GlEntryLine')->create({
                    gl_entry_id => $gl->id, account_id => $ar_account_id,
                    debit => sprintf('%.2f', $total_net), credit => 0,
                    description => 'Consignment net receivable',
                });
                if ($comm_account_id && $total_comm > 0) {
                    $schema->resultset('Accounting::GlEntryLine')->create({
                        gl_entry_id => $gl->id, account_id => $comm_account_id,
                        debit => sprintf('%.2f', $total_comm), credit => 0,
                        description => 'Consignment commission expense',
                    });
                }
                $schema->resultset('Accounting::GlEntryLine')->create({
                    gl_entry_id => $gl->id, account_id => $income_account_id,
                    debit => 0, credit => sprintf('%.2f', $total_gross),
                    description => 'Consignment sales revenue',
                });
            }
        }
    };
    if ($@) {
        $c->flash->{error_msg} = "Settlement failed: $@";
    } else {
        $c->flash->{success_msg} = 'Settlement recorded.';
    }
    $c->res->redirect($c->uri_for('/Inventory/consignment/view', $id));
    $c->detach;
}

__PACKAGE__->meta->make_immutable;

1;
