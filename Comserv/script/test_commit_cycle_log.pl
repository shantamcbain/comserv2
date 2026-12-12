#!/usr/bin/env perl
# Self-check for the commit-gate ledger flow, no browser needed:
#   start the clock -> write the blocked-attempt note -> stop with what was done.
# Exercises the real code (TodoLog::toggle_start / append_open_log_note / close_log)
# against the real DB with a minimal stand-in Catalyst context.
#
# SAFE TO RE-RUN: it snapshots the todo's status+comments first, asserts that the
# close PRESERVED them, then restores the snapshot and deletes the log rows it made.
#
#   perl script/test_commit_cycle_log.pl [todo_id] --yes   (default todo 3018)
#
# It writes to the database named in ~/.comserv/secrets/dbi/db_production_mysql.json
# (production). It restores the todo's status+comments afterwards and deletes ONLY
# the one log row it created, so it cannot remove work another process recorded.
use strict;
use warnings;
use lib 'lib';
use lib 'local/lib/perl5';
use JSON::PP;
use Comserv::Model::Schema::Ency;
use Comserv::Util::TodoLog;

my $confirmed = 0;
my $LEDGER = 3018;
for my $arg (@ARGV) {
    if ($arg eq '--yes') { $confirmed = 1; }
    elsif ($arg =~ /^\d+$/) { $LEDGER = $arg; }
}
my $actor  = 'hermes-agent-test';

my $secrets = $ENV{HOME} . '/.comserv/secrets/dbi/db_production_mysql.json';
my $j = JSON::PP->new->decode(do { local (@ARGV, $/) = ($secrets); <> });
my $cfg = $j->{ency} || (values %$j)[0];

my $schema = Comserv::Model::Schema::Ency->connect(
    "DBI:MariaDB:database=$cfg->{database};host=$cfg->{host};port=" . ($cfg->{port} // 3306),
    $cfg->{username}, $cfg->{password},
    { RaiseError => 1, PrintError => 0, AutoCommit => 1, limit_dialect => 'LimitOffset' },
);

{
    package StubModel;
    sub new { my ($c, $s) = @_; bless { s => $s }, $c }
    sub storage   { $_[0]->{s}->storage }
    sub resultset { $_[0]->{s}->resultset($_[1]) }
}
{
    package StubC;
    sub new { my ($c, $m) = @_; bless { m => $m, session => {}, stash => {} }, $c }
    sub model   { $_[0]->{m} }
    sub session { $_[0]->{session} }
    sub stash   { $_[0]->{stash} }
    sub user    { undef }
    sub config  { {} }
    sub path_to { '/tmp' }
}

my $c = StubC->new(StubModel->new($schema));
my $todo = $schema->resultset('Todo')->find($LEDGER) or die "todo $LEDGER not found\n";

printf "database: %s@%s:%s/%s\n", $cfg->{username}, $cfg->{host}, ($cfg->{port} // 3306), $cfg->{database};
unless ($confirmed) {
    print "dry run: this would start and stop a clock on todo $LEDGER, then restore it.\n"
        . "Re-run with --yes to execute against the database above.\n";
    exit 0;
}

# --- snapshot -------------------------------------------------------------
my $snap_status   = $todo->status;
my $snap_comments = $todo->comments // '';
my $snap_max_log  = $schema->resultset('Log')->search({ todo_record_id => $LEDGER })
                                             ->get_column('record_id')->max // 0;
my $fail = 0;
sub check { my ($ok, $what) = @_; printf "%-58s %s\n", $what, $ok ? 'PASS' : 'FAIL'; $fail++ unless $ok; }

printf "todo %d status=%s comments=%d chars, newest log before=%s\n",
    $LEDGER, $snap_status, length($snap_comments), $snap_max_log;

# --- start ----------------------------------------------------------------
my $start = Comserv::Util::TodoLog->toggle_start($c,
    record_id => $LEDGER, username => $actor, summary => 'Commit cycle in progress [self-check]');
check($start->{success}, 'toggle_start succeeds');
my $log_id = $start->{log_id};
if ($start->{already_active}) {
    # A real cycle (or another run) owns the clock. Adopting it would bill someone
    # else's work here and restore the wrong status afterwards.
    printf "a clock is already running on todo %d; not touching it. Re-run when it is idle.\n", $LEDGER;
    exit 0;
}
$todo->discard_changes;
check($todo->status == 5, 'todo status is 5 (IN PROGRESS) after start');
die "toggle_start returned no log_id\n" unless $log_id;

# --- block note -----------------------------------------------------------
my $note = Comserv::Util::TodoLog->append_open_log_note($c,
    record_id => $LEDGER, log_id => $log_id,
    text  => 'Attempt 1 blocked by the reviewer: 2 finding(s): medium MISSING-GUARD (a.pm:1); low TEMPLATE-ESCAPE (b.tt:9). Handed back to the AI to fix.',
    stamp => 'commit gate SELFCHECK');
check($note->{success}, 'append_open_log_note succeeds');

# --- stop -----------------------------------------------------------------
sleep 2;
my $stop = Comserv::Util::TodoLog->close_log($c,
    record_id => $LEDGER, username => $actor, preserve_comments => 1,
    summary => 'SELF-CHECK cycle: commit abc1234 "proof" after 2 attempt(s); blocked once, fixed and committed.');
check($stop->{success}, 'close_log succeeds');
$todo->discard_changes;
check($todo->status == 2, 'todo status back to 2 (OPEN) after stop');

my $row = $schema->resultset('Log')->find($stop->{log_id});
check($row && $row->status == 3, 'log row completed (status 3)');
check($row && $row->end_time ne '00:00:00', 'log row has an end_time');

my $after = $todo->comments // '';
check(index($after, $snap_comments) == 0, 'todo comments preserved (appended, not replaced)');
check($after =~ /SELF-CHECK cycle/, 'close summary appended to todo comments');
my $log_after = $row ? ($row->comments // '') : '';
check($log_after =~ /blocked by the reviewer/, 'blocked-attempt note survived the close');

# --- restore --------------------------------------------------------------
# Only the row this run opened: deleting everything above the snapshot would also
# remove a row a real commit cycle recorded while the check was running.
my $made = $stop->{log_id} || $log_id;
$schema->resultset('Log')->search({ record_id => $made, todo_record_id => $LEDGER })->delete;
$todo->update({ status => $snap_status, comments => $snap_comments });
$todo->discard_changes;
printf "restored: status=%s comments=%d chars, log row %s deleted\n",
    $todo->status, length($todo->comments // ''), $made;

print $fail ? "\n$fail CHECK(S) FAILED\n" : "\nALL CHECKS PASSED\n";
exit($fail ? 1 : 0);
