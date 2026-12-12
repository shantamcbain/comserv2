#!/usr/bin/env perl
# Seed calendar_binding with Shanta's two shared calendars (#2892).
#   perl script/nextcloud_calendar_binding_seed.pl            show what would be inserted
#   perl script/nextcloud_calendar_binding_seed.pl --apply    insert missing rows (never overwrites)
# Refuses to do anything until Schema Compare has created calendar_binding.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Getopt::Long;
use DateTime;
use Comserv::Util::NextcloudBindings;

my $apply = 0;
GetOptions('apply' => \$apply) or die "bad args\n";
{ local $SIG{__WARN__} = sub {}; local *STDERR; open STDERR, '>', '/dev/null'; require Comserv; Comserv->import; }
my $schema = Comserv->model('DBEncy')->schema;
my $B = 'Comserv::Util::NextcloudBindings';
unless ($B->table_ready($schema)) {
    print "calendar_binding does not exist yet. Run Schema Compare for Result::CalendarBinding first. Nothing done.\n";
    exit 2;
}
my $now = DateTime->now(time_zone => 'UTC')->strftime('%Y-%m-%d %H:%M:%S');
for my $seed ($B->seed_rows) {
    my ($row, $err) = $B->normalize($seed);
    die "bad seed: $err\n" unless $row;
    my $have = $schema->resultset('CalendarBinding')->search({ nc_user => $row->{nc_user}, calendar => $row->{calendar} })->single;
    my $desc = "$row->{calendar} -> $row->{sitename}/$row->{username} kind=$row->{kind} project=$row->{project_id} direction=$row->{direction}";
    if ($have) { print "exists, left as is: $desc\n"; next }
    if (!$apply) { print "would insert: $desc\n"; next }
    $schema->resultset('CalendarBinding')->create({ %$row, updated_by => 'seed', created_at => $now, updated_at => $now });
    print "inserted: $desc\n";
}
