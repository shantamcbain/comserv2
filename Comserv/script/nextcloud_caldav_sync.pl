#!/usr/bin/env perl
# One-way CalDAV push, Comserv -> Nextcloud (todo #2892).
#   perl script/nextcloud_caldav_sync.pl --dry-run
#   perl script/nextcloud_caldav_sync.pl --user Shanta --site Shanta [--only todo-2989@comserv]
# Reads the admin app password from app_secrets via Util::NextcloudAdmin. Prints counts and
# item uids only, never credentials. Does nothing but write to the admin calendar.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Getopt::Long;
use Comserv::Util::NextcloudCalDAV;

my ($dry, $username, @sites, @only, $calendar) = (0, 'Shanta');
GetOptions('dry-run' => \$dry, 'user=s' => \$username, 'site=s' => \@sites,
           'only=s' => \@only, 'calendar=s' => \$calendar) or die "bad args\n";
@sites = ('Shanta') unless @sites;
{ local $SIG{__WARN__} = sub {}; local *STDERR; open STDERR, '>', '/dev/null'; require Comserv; Comserv->import; }
my $schema = Comserv->model('DBEncy')->schema;
my $u = $schema->resultset('User')->search({ username => $username })->single or die "no such user\n";
my $res = Comserv::Util::NextcloudCalDAV->sync(
    schema => $schema, user => { user_id => $u->id, username => $u->username, roles => $u->roles },
    sites => \@sites, calendar => ($calendar // Comserv::Util::NextcloudCalDAV->default_calendar), dry_run => $dry,
    (@only ? (only => { map { $_ => 1 } @only }) : ()));
print "created=$res->{created} updated=$res->{updated} unchanged=$res->{unchanged} deleted=$res->{deleted} skipped_meals=$res->{skipped_meals}\n";
print "  $_\n" for @{ $res->{items} };
print "ERROR: $_\n" for @{ $res->{errors} };
exit(@{ $res->{errors} } ? 1 : 0);
