package Comserv::Util::NextcloudBindings;

use strict;
use warnings;

# Which Nextcloud calendar is for what (#2892). Rows live in calendar_binding
# (Result::CalendarBinding). Until Schema Compare creates that table, every
# caller falls back to the env / built-in defaults that the push used before,
# so nothing changes or breaks.

our @KINDS      = qw(personal healthkitchen none);
our @DIRECTIONS = qw(push pull both);

# Proposed rows for Shanta's two shared calendars. Values come from the live
# Health Kitchen day-slot todos 2638-2642 (sitename Shanta, user Shanta,
# project 296 "Health Kitchen", todo_type appointment) and #2989 (project 1,
# appointment). Inserted only by script/nextcloud_calendar_binding_seed.pl --apply.
sub seed_rows {
    return (
        { nc_user => 'cscadmin', calendar => 'personal_shared_by_Shanta', owner_nc_user => 'Shanta',
          label => 'Personal (Shanta McBain)', sitename => 'Shanta', username => 'Shanta',
          kind => 'personal', project_id => 1, project_code => 'system', todo_type => 'appointment',
          direction => 'both', enabled => 1 },
        { nc_user => 'cscadmin', calendar => 'healthkitchen_shared_by_Shanta', owner_nc_user => 'Shanta',
          label => 'HealthKitchen (Shanta McBain)', sitename => 'Shanta', username => 'Shanta',
          kind => 'healthkitchen', project_id => 296, project_code => 'system', todo_type => 'appointment',
          direction => 'both', enabled => 1 },
    );
}

sub valid_calendar { my (undef, $c) = @_; return defined $c && $c =~ /\A[A-Za-z0-9._-]{1,100}\z/ && $c !~ /\A\.+\z/ ? 1 : 0 }

# Clean one binding hash (form input or DB row). Returns (\%row, undef) or (undef, error).
sub normalize {
    my ($class, $in) = @_;
    return (undef, 'no data') unless ref $in eq 'HASH';
    my %r;
    for my $k (qw(nc_user calendar owner_nc_user label sitename username kind project_code todo_type direction)) {
        my $v = $in->{$k}; $v = '' unless defined $v; $v =~ s/\A\s+|\s+\z//g; $r{$k} = $v;
    }
    $r{nc_user} ||= 'cscadmin';
    return (undef, 'calendar is not a valid calendar uri') unless $class->valid_calendar($r{calendar});
    return (undef, 'nc_user is not valid') unless $r{nc_user} =~ /\A[A-Za-z0-9._@-]{1,64}\z/;
    return (undef, 'sitename is required') unless $r{sitename} =~ /\A[A-Za-z0-9._-]{1,100}\z/;
    return (undef, 'username is required') unless $r{username} =~ /\A[A-Za-z0-9._@-]{1,100}\z/;
    $r{kind} = lc($r{kind} || 'none');
    return (undef, 'kind must be ' . join('/', @KINDS)) unless grep { $_ eq $r{kind} } @KINDS;
    $r{direction} = lc($r{direction} || 'push');
    return (undef, 'direction must be ' . join('/', @DIRECTIONS)) unless grep { $_ eq $r{direction} } @DIRECTIONS;
    $r{todo_type} = lc($r{todo_type} || 'appointment');
    return (undef, 'todo_type is not valid') unless $r{todo_type} =~ /\A[a-z_]{1,20}\z/;
    my $pid = $in->{project_id}; $pid = '' unless defined $pid; $pid =~ s/\s+//g;
    return (undef, 'project_id must be a number') if length $pid && $pid !~ /\A\d+\z/;
    $r{project_id} = length $pid ? $pid + 0 : undef;
    $r{owner_nc_user} = undef unless length $r{owner_nc_user};
    $r{label} = substr($r{label}, 0, 100); $r{label} = undef unless length $r{label};
    $r{project_code} = undef unless length $r{project_code};
    $r{enabled} = $in->{enabled} ? 1 : 0;
    return (\%r, undef);
}

# Does calendar_binding exist? (before Schema Compare it does not)
sub table_ready {
    my ($class, $schema) = @_;
    return 0 unless $schema;
    return eval { $schema->resultset('CalendarBinding')->search({}, { rows => 1 })->count; 1 } ? 1 : 0;
}

# All rows as plain hashes; () when the table is missing.
sub all {
    my ($class, $schema) = @_;
    return () unless $class->table_ready($schema);
    return map { +{ $_->get_columns } } $schema->resultset('CalendarBinding')->search({}, { order_by => ['username', 'calendar'] })->all;
}

sub _dir_ok { my ($b, $want) = @_; my $d = $b->{direction} // ''; return $d eq 'both' || $d eq $want }

# Pure: which calendars does the push use for $username, given binding rows?
# Returns { personal => cal|undef, meals => cal|undef, source => 'bindings'|'defaults' }.
# With no enabled push binding for the user, the caller's defaults are used.
sub resolve_push_targets {
    my ($class, $rows, $username, %def) = @_;
    my @mine = grep { $_->{enabled} && ($_->{username} // '') eq ($username // '') && _dir_ok($_, 'push') } @{ $rows || [] };
    return { personal => $def{personal}, meals => $def{meals}, source => 'defaults' } unless @mine;
    my ($p) = grep { $_->{kind} eq 'personal' } @mine;
    my ($m) = grep { $_->{kind} eq 'healthkitchen' } @mine;
    return { personal => ($p ? $p->{calendar} : undef), meals => ($m ? $m->{calendar} : undef), source => 'bindings' };
}

# Pure: enabled pull bindings, optionally for one Comserv user and one sync account.
sub pull_bindings {
    my ($class, $rows, %f) = @_;
    return grep {
        $_->{enabled} && _dir_ok($_, 'pull') && ($_->{kind} // '') ne ''
            && (!defined $f{username} || ($_->{username} // '') eq $f{username})
            && (!defined $f{nc_user}  || ($_->{nc_user}  // '') eq $f{nc_user})
    } @{ $rows || [] };
}

# Pure: binding for one calendar uri.
sub for_calendar {
    my ($class, $rows, $calendar, $nc_user) = @_;
    my ($b) = grep { ($_->{calendar} // '') eq ($calendar // '') && (!defined $nc_user || ($_->{nc_user} // '') eq $nc_user) } @{ $rows || [] };
    return $b;
}

1;
