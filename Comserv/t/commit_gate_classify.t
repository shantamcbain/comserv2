use strict;
use warnings;
use Test::More tests => 13;

use lib 'lib';
use Comserv::Util::CommitGate qw(classify tally);

# The real findings from the 2026-12-12 gate block (todo 3018). These strings are
# copied verbatim in substance so the classifier is tested against the wording the
# reviewer actually produces, not invented examples.
my @cases = (
    [ 'high',
      'The Hermes URL is hard-coded to http://127.0.0.1:9120. For any user browsing from another machine, loopback points at their own computer, not the server, so the button opens a dead page.',
      'root/static/js/git-dashboard.js', 'HOST-ASSUMPTION' ],

    [ 'medium',
      "The 'Merge to main' button is gated only on b.ahead_main > 0, while 'Update from main' also requires b.exists. A branch that no longer exists can therefore still offer a merge, which looks like a logic inconsistency.",
      'root/admin/planning/_attention_panel.tt', 'MISSING-GUARD' ],

    [ 'medium',
      'The state-changing merge POST sends only source and target, with no CSRF token. It relies on the server enforcing admin access and a same-site check.',
      'root/static/js/planning/branch-sync.js', 'MISSING-GUARD' ],

    [ 'low',
      'data-merge-url="[% c.uri_for(\'/admin/git/merge\') %]" has no | html filter. It is low risk because the URI is generated.',
      'root/admin/planning/_attention_panel.tt', 'TEMPLATE-ESCAPE' ],

    [ 'low',
      "The status strings 'Working' and the arrow comments appear as mojibake in the diff, which suggests an encoding corruption.",
      'root/static/js/planning/branch-sync.js', 'FALSE-POSITIVE' ],

    [ 'low',
      "The cache-buster is hard-coded as ?v=20261212 instead of the [% cv %] variable used for the other scripts.",
      'root/js_load.tt', 'CACHE-BUST' ],

    [ 'low',
      "The documentation recommends adding plain-HTTP origins to Firefox's dom.securecontext.allowlist. It notes this also enables the microphone on HTTP, but it does not warn that it weakens the browser's secure-context protection.",
      'root/Documentation/HermesWebappMigrationPlan.tt', 'DOC-OVERCLAIM' ],

    [ 'low',
      'The text is double-encoded: the file has literal bytes for a UTF-8 sequence written twice.',
      'root/static/js/x.js', 'ENC-CORRUPTION' ],

    [ 'high',
      'cascade_delete on a belongs_to would delete the parent row.',
      'lib/Comserv/Model/Schema/Ency/Result/X.pm', 'SCHEMA-CASCADE' ],

    [ 'note',
      'The nested ternary is hard to read.',
      'lib/Comserv/Controller/Admin/Git.pm', 'UNCLASSIFIED' ],
);

for my $c (@cases) {
    my ($sev, $text, $file, $want) = @$c;
    is( classify($text, $file), $want, "$want <- " . substr($text, 0, 48) . '...' );
}

# tally: two attempts, one blocked, minutes derived from total_secs, median not mean.
my $t = tally([
    { classes => 'MISSING-GUARD,HOST-ASSUMPTION', blocked => 1, total_secs => 600 },
    { classes => 'MISSING-GUARD',                 blocked => 0, total_secs => 900 },
]);
is( $t->{'MISSING-GUARD'}{count},  2, 'tally counts a class once per attempt' );
is( $t->{'MISSING-GUARD'}{blocked}, 1, 'tally counts blocked attempts' );
is( $t->{'MISSING-GUARD'}{median_mins}, 13, 'tally reports the median (10 and 15 -> 13, not the 12.5 mean)' );
