#!/usr/bin/env perl
# Checks classify() against the reviewer's actual wording from the 2026-12-12 block.
use strict;
use warnings;
use lib 'lib';
use lib 'local/lib/perl5';
use Comserv::Util::CommitGate;

my @cases = (
    [ 'STALE-GUARD', 'If that save replaces the users entry, the 30-minute abandoned-cycle check always sees age 0, and a previous log_id is lost. A leftover running clock then makes toggle_start return already_active' ],
    [ 'STALE-GUARD', 'a guard whose input is refreshed first can never fire' ],
    [ 'SWALLOWED-ERROR', 'the error is silently swallowed and the stale log_id stays in the saved timing. Nothing is logged for that failure.' ],
    [ 'NOISE-DIFF', 'Stray whitespace edit is unrelated noise in the diff.' ],
    [ 'MISPLACED-CODE', 'append_open_log_note was inserted between the comment and _status_payload, so that comment now describes the wrong sub.' ],
    [ 'DEAD-BRANCH', 'name.charAt(0) === "k:" can never be true because charAt returns one character.' ],
    [ 'SELECTOR-INJECT', 'The data-scroll-key value is interpolated unescaped into a querySelector attribute selector.' ],
    [ 'LATE-YANK', 'apply() is re-run at 250ms and on window load. If the user has already started scrolling, the page is yanked back.' ],
    [ 'TEST-SIDE-EFFECT', 'The script connects to the production DB and deletes every log row for that todo. It should delete only the log_id it created.' ],
);

my $fail = 0;
for my $case (@cases) {
    my ($want, $text) = @$case;
    my $got = Comserv::Util::CommitGate::classify($text, '');
    my $ok  = $got eq $want;
    printf "%-18s %-18s %s\n", $want, $got, $ok ? 'PASS' : 'FAIL';
    $fail++ unless $ok;
}
print $fail ? "\n$fail CLASSIFICATION(S) WRONG\n" : "\nALL CLASSIFICATIONS MATCH\n";
exit($fail ? 1 : 0);
