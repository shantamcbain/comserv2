package Comserv::Model::Schema::Ency::Result::CalendarSyncMap;
use base 'DBIx::Class::Core';

# Which Comserv item is pushed to which Nextcloud calendar resource (#2892,
# one-way Comserv -> Nextcloud CalDAV push). OPTIONAL: Util::NextcloudCalDAV
# works without this table (it lists the calendar and uses UID-based PUTs);
# with it the push skips unchanged items and remembers each etag.
# Apply with Schema Compare only.
# source_type: todo | event.  uid: todo-<id>@comserv / event-<id>@comserv.
# content_hash is a SHA-256 of the pushed iCalendar body (no secrets in it).
__PACKAGE__->table('calendar_sync_map');
__PACKAGE__->add_columns(
    id            => { data_type => 'integer', is_auto_increment => 1, is_nullable => 0 },
    source_type   => { data_type => 'varchar', size => 20,  is_nullable => 0 },
    source_id     => { data_type => 'integer', is_nullable => 0 },
    uid           => { data_type => 'varchar', size => 100, is_nullable => 0 },
    nc_user       => { data_type => 'varchar', size => 64,  is_nullable => 0 },
    calendar      => { data_type => 'varchar', size => 100, is_nullable => 0, default_value => 'personal' },
    dav_href      => { data_type => 'varchar', size => 255, is_nullable => 0 },
    etag          => { data_type => 'varchar', size => 100, is_nullable => 1 },
    content_hash  => { data_type => 'char', size => 64, is_nullable => 1 },
    last_synced_at => { data_type => 'datetime', is_nullable => 1 },
    created_at    => { data_type => 'datetime', is_nullable => 1 },
);
__PACKAGE__->set_primary_key('id');
__PACKAGE__->add_unique_constraint(calendar_sync_map_src => [qw(source_type source_id nc_user calendar)]);

1;
