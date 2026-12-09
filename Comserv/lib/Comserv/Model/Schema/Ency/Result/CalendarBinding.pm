package Comserv::Model::Schema::Ency::Result::CalendarBinding;
use base 'DBIx::Class::Core';

# What one Nextcloud calendar is FOR (#2892, Dec 8 2026). One row ties a
# calendar the sync account can see over CalDAV (nc_user = the sync account,
# e.g. cscadmin; calendar = the uri in its calendar home, e.g.
# healthkitchen_shared_by_Shanta) to the Comserv owner of anything on it:
#   sitename + username  -> todo.sitename / todo.user_id / todo.developer
#   kind                 -> personal | healthkitchen | none
#   project_id, project_code, todo_type -> category of todos created by the pull
#   direction            -> push | pull | both
#   enabled              -> 0 = ignored by push and pull
# owner_nc_user is the Nextcloud user who owns/shared the calendar (Shanta);
# informational, used by the admin page. Push routing reads these rows and
# falls back to the COMSERV_NEXTCLOUD_* env / built-in defaults when the table
# does not exist yet. Apply with Schema Compare only; no SQL DDL.
__PACKAGE__->table('calendar_binding');
__PACKAGE__->add_columns(
    id            => { data_type => 'integer', is_auto_increment => 1, is_nullable => 0 },
    nc_user       => { data_type => 'varchar', size => 64,  is_nullable => 0, default_value => 'cscadmin' },
    calendar      => { data_type => 'varchar', size => 100, is_nullable => 0 },
    owner_nc_user => { data_type => 'varchar', size => 64,  is_nullable => 1 },
    label         => { data_type => 'varchar', size => 100, is_nullable => 1 },
    sitename      => { data_type => 'varchar', size => 100, is_nullable => 0 },
    username      => { data_type => 'varchar', size => 100, is_nullable => 0 },
    kind          => { data_type => 'varchar', size => 20,  is_nullable => 0, default_value => 'none' },
    project_id    => { data_type => 'integer', is_nullable => 1 },
    project_code  => { data_type => 'varchar', size => 50,  is_nullable => 1 },
    todo_type     => { data_type => 'varchar', size => 20,  is_nullable => 0, default_value => 'appointment' },
    direction     => { data_type => 'varchar', size => 10,  is_nullable => 0, default_value => 'push' },
    enabled       => { data_type => 'tinyint', is_nullable => 0, default_value => 1 },
    updated_by    => { data_type => 'varchar', size => 100, is_nullable => 1 },
    created_at    => { data_type => 'datetime', is_nullable => 1 },
    updated_at    => { data_type => 'datetime', is_nullable => 1 },
);
__PACKAGE__->set_primary_key('id');
__PACKAGE__->add_unique_constraint(calendar_binding_cal => [qw(nc_user calendar)]);

our @KINDS      = qw(personal healthkitchen none);
our @DIRECTIONS = qw(push pull both);

1;
