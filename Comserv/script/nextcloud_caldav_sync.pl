#!/usr/bin/env perl
# CalDAV sync, Comserv <-> Nextcloud (todo #2892).
#   perl script/nextcloud_caldav_sync.pl [--dry-run]                 push only (the nightly cron)
#   perl script/nextcloud_caldav_sync.pl --pull [--dry-run]          pull, then push
#   perl script/nextcloud_caldav_sync.pl --pull-only [--dry-run]     pull only
#   perl script/nextcloud_caldav_sync.pl --user Shanta --site Shanta [--only todo-2989@comserv] [--calendar X]
# Calendars come from calendar_binding (Result::CalendarBinding) when that table
# exists, else the COMSERV_NEXTCLOUD_* env / built-in defaults. A live pull needs
# calendar_binding and calendar_sync_map; --dry-run never writes anything.
# Reads the admin app password from app_secrets via Util::NextcloudAdmin. Prints counts and
# item uids only, never credentials.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Getopt::Long;
use Comserv::Util::NextcloudCalDAV;
use Comserv::Util::NextcloudCalDAVPull;

my ($dry, $username, @sites, @only, $calendar, $pull, $pull_only) = (0, 'Shanta');
GetOptions('dry-run' => \$dry, 'user=s' => \$username, 'site=s' => \@sites,
           'only=s' => \@only, 'calendar=s' => \$calendar,
           'pull' => \$pull, 'pull-only' => \$pull_only) or die "bad args\n";
@sites = ('Shanta') unless @sites;
{ local $SIG{__WARN__} = sub {}; local *STDERR; open STDERR, '>', '/dev/null'; require Comserv; Comserv->import; }
my $schema = Comserv->model('DBEncy')->schema;
my $u = $schema->resultset('User')->search({ username => $username })->single or die "no such user\n";
my $errors = 0;
binmode STDOUT, ':encoding(UTF-8)';

if ($pull || $pull_only) {
    my $p = Comserv::Util::NextcloudCalDAVPull->pull(schema => $schema, username => $username, dry_run => $dry);
    print "pull: imported=$p->{imported} updated=$p->{updated} unchanged=$p->{unchanged} skipped_ours=$p->{skipped_ours} remote_deleted=$p->{remote_deleted}" . ($dry ? ' (dry-run)' : '') . "\n";
    print "  $_\n" for @{ $p->{items} };
    print "ERROR: $_\n" for @{ $p->{errors} };
    $errors += @{ $p->{errors} };
}
unless ($pull_only) {
    my $res = Comserv::Util::NextcloudCalDAV->sync(
        schema => $schema, user => { user_id => $u->id, username => $u->username, roles => $u->roles },
        sites => \@sites, (defined $calendar ? (calendar => $calendar) : ()), dry_run => $dry,
        (@only ? (only => { map { $_ => 1 } @only }) : ()));
    print "created=$res->{created} updated=$res->{updated} unchanged=$res->{unchanged} deleted=$res->{deleted} skipped_meals=$res->{skipped_meals}\n";
    print "  $_\n" for @{ $res->{items} };
    print "ERROR: $_\n" for @{ $res->{errors} };
    $errors += @{ $res->{errors} };
}
exit($errors ? 1 : 0);
