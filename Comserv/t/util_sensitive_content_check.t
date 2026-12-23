use strict;
use warnings;
use Test::More;
use lib 'lib';

use_ok('Comserv::Util::SensitiveContentCheck');

my $clean_ai = sub {
    return { success => 1, response => '{"findings":[]}' };
};

subtest 'Clean public content passes' => sub {
    my $res = Comserv::Util::SensitiveContentCheck->check(
        undef,
        sitename  => 'CSC',
        fields    => {
            title => 'Using My Day in Comserv',
            body  => '<p>Open /pages/create to draft a guide. Contact your site admin through the app if you need help.</p>',
        },
        ai_runner => $clean_ai,
    );
    ok($res->{ok}, 'clean content is ok');
    is($res->{blocked}, 0, 'not blocked');
    is($res->{has_warnings}, 0, 'no warnings');
    is($res->{ai_ran}, 1, 'ai ran');
    my ($can, $msg) = Comserv::Util::SensitiveContentCheck->can_save($res, 0);
    ok($can, 'can_save allows clean content');
};

subtest 'Clear secrets block and cannot be overridden' => sub {
    my $fake_token = 'ghp_' . ('A' x 36);
    my $fake_pass  = 'db_password=SuperSecretValue12345';
    my $res = Comserv::Util::SensitiveContentCheck->check(
        undef,
        sitename  => 'CSC',
        fields    => {
            body => "Connect with $fake_pass and token $fake_token",
        },
        ai_runner => $clean_ai,
    );
    is($res->{blocked}, 1, 'secrets trigger block');
    ok($res->{block_count} >= 2, 'detected both password and token');
    for my $f (@{ $res->{findings} }) {
        unlike($f->{excerpt}, qr/\Q$fake_token\E/, 'raw token never appears in excerpt');
        unlike($f->{excerpt}, qr/SuperSecretValue12345/, 'raw password never appears in excerpt');
    }
    my ($can_without) = Comserv::Util::SensitiveContentCheck->can_save($res, 0);
    my ($can_with)    = Comserv::Util::SensitiveContentCheck->can_save($res, 1);
    ok(!$can_without, 'cannot save blocked content');
    ok(!$can_with,    'override flag cannot bypass blocked secrets');
};

subtest 'Private key and credential URI block' => sub {
    my $res = Comserv::Util::SensitiveContentCheck->check(
        undef,
        sitename  => 'CSC',
        fields    => {
            body => "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\nmysql://admin:secretpass123\@db.example.org/app",
        },
        ai_runner => $clean_ai,
    );
    is($res->{blocked}, 1, 'private key and credential URI block');
    ok($res->{block_count} >= 2, 'both findings recorded');
};

subtest 'Beekeeping contact info and internal details warn, not block' => sub {
    my $res = Comserv::Util::SensitiveContentCheck->check(
        undef,
        sitename  => 'BMaster',
        fields    => {
            body => 'Call Shanta at (250) 555-0199 or email bees@beemaster.ca. See http://workstation.local:3001 and /home/shanta/.comserv/config. INTERNAL NOTE: check commit 5f2b7a18c.',
        },
        ai_runner => $clean_ai,
    );
    is($res->{blocked}, 0, 'warnings do not hard-block');
    is($res->{has_warnings}, 1, 'warnings detected');
    my %cats = map { $_->{category} => 1 } @{ $res->{findings} };
    ok($cats{personal_contact}, 'contact details flagged as warning');
    ok($cats{internal_host},    'internal hostname flagged as warning');
    ok($cats{server_path},      'server path flagged as warning');
    ok($cats{internal_note},    'internal note marker flagged as warning');
    ok($cats{commit_hash},      'commit hash flagged as warning');

    my ($can_no_confirm) = Comserv::Util::SensitiveContentCheck->can_save($res, 0);
    my ($can_confirmed)  = Comserv::Util::SensitiveContentCheck->can_save($res, 1);
    ok(!$can_no_confirm, 'requires confirmation when warnings exist');
    ok($can_confirmed,   'allows save when editor explicitly confirms warnings');
};

subtest 'AI pass findings are merged and secrets scrubbed before AI' => sub {
    my $seen_prompt = '';
    my $fake_key = 'AKIA' . ('1' x 16);
    my $res = Comserv::Util::SensitiveContentCheck->check(
        undef,
        sitename  => 'CSC',
        fields    => {
            body => "Key: $fake_key. Also mentions our unlisted hive yard gate code 4491.",
        },
        ai_runner => sub {
            my ($messages) = @_;
            $seen_prompt = $messages->[1]{content};
            return {
                success  => 1,
                response => '{"findings":[{"severity":"warn","category":"physical_security","reason":"Unlisted gate code mentioned.","excerpt":"gate code 4491","field":"body"}]}',
            };
        },
    );
    unlike($seen_prompt, qr/\Q$fake_key\E/, 'blocked secret was scrubbed before AI prompt');
    like($seen_prompt, qr/REDACTED_SECRET/, 'redaction marker sent to AI instead');
    is($res->{blocked}, 1, 'pattern block preserved');
    is($res->{has_warnings}, 1, 'AI warning merged');
    ok((grep { $_->{source} eq 'ai' && $_->{category} eq 'physical_security' } @{ $res->{findings} }), 'AI finding included');
};

subtest 'AI unavailability still applies pattern checks and sets notice' => sub {
    my $res = Comserv::Util::SensitiveContentCheck->check(
        undef,
        sitename  => 'CSC',
        fields    => {
            body => 'Server at 192.168.1.20:3307',
        },
        ai_runner => sub {
            return { success => 0, unreachable => 1, error => 'Connection refused' };
        },
    );
    is($res->{ai_ran}, 0, 'ai_ran is 0');
    is($res->{ai_status}, 'unavailable', 'ai_status is unavailable');
    like($res->{ai_notice}, qr/unreachable.*Pattern checks were still applied/i, 'clear notice when AI unavailable');
    is($res->{has_warnings}, 1, 'pattern warnings still applied');
};

subtest 'Password values containing $ or % still block' => sub {
    for my $body ('password=Abcdefg$h', 'password=Abcdefg%hij') {
        my $res = Comserv::Util::SensitiveContentCheck->check(
            undef,
            sitename  => 'CSC',
            fields    => { body => $body },
            skip_ai   => 1,
        );
        is($res->{blocked}, 1, "blocks $body");
    }
};

subtest 'AI block severity is stored as a confirmable warning' => sub {
    my $res = Comserv::Util::SensitiveContentCheck->check(
        undef,
        sitename  => 'CSC',
        fields    => { body => '<p>Ordinary public feature text.</p>' },
        ai_runner => sub {
            return {
                success  => 1,
                response => '{"findings":[{"severity":"block","category":"guess","reason":"Model guessed this was secret.","excerpt":"feature text","field":"body"}]}',
            };
        },
    );
    is($res->{blocked}, 0, 'AI block does not hard-block');
    is($res->{has_warnings}, 1, 'AI finding kept as a warning');
    my ($no) = Comserv::Util::SensitiveContentCheck->can_save($res, 0);
    my ($yes) = Comserv::Util::SensitiveContentCheck->can_save($res, 1);
    ok(!$no, 'warning still needs confirmation');
    ok($yes, 'editor can confirm an AI warning');
};

done_testing();

