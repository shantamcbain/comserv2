#!/usr/bin/env perl
# HelpDesk spam / not spam marks tune the wording list (Shanta, Dec 22 2026).
# Pure + mocked data only: no database, no real tickets.
use strict;
use warnings;
use utf8;
use Test::More;
use JSON ();
use lib 'lib';
use_ok('Comserv::Util::SpamGuard');
my $G = 'Comserv::Util::SpamGuard';

my $J = JSON->new->canonical;

# --- prize wording -----------------------------------------------------
{
    my $v = $G->verdict(subject => "You\x{2019}re a winner>> https://exampletest.com",
        body => '>> https://exampletest.com <<< Just a quick note that your account has been awarded for a special prize',
        email => 'x@example.com', guest => 1);
    ok($v->{quarantine}, '#88 prize text with two links is quarantined');
    $v = $G->verdict(subject => "You\x{2019}re a winner>> https://exampletest.com",
        body => 'Just a quick note that your account has been awarded for a special prize',
        email => 'x@example.com', guest => 1);
    ok($v->{quarantine}, '#88 prize text with ONE link is quarantined') or diag explain $v;
    ok(grep({ /^prize=/ } @{ $v->{reasons} }), 'prize reason recorded');

    $v = $G->verdict(subject => 'Honey show', body => 'Congratulations everyone, our club won a prize at the honey show this weekend!',
        email => 'member@example.com', guest => 0);
    ok(!$v->{quarantine}, 'BMaster member mentioning a honey show prize passes') or diag explain $v;
    $v = $G->verdict(subject => 'Honey show results', body => 'Congratulations to all winners of the honey show prize. See you next year.',
        email => 'member@example.com', guest => 1);
    ok(!$v->{quarantine}, 'guest with email mentioning honey show prizes passes') or diag explain $v;
    $v = $G->verdict(subject => 'Honey show results', body => 'Congratulations to all winners of the honey show prize. See you next year.',
        email => '', guest => 1);
    ok(!$v->{quarantine}, 'guest without email mentioning honey show prizes passes') or diag explain $v;
    my ($pts) = $G->prize_score('winner won prize awarded lottery congratulations claim your');
    # "won" alone is not "you won"; check the cap with all terms present
    ($pts) = $G->prize_score('winner you have won prize awarded lottery congratulations claim your');
    is($pts, $G->prize_cap, 'prize points capped');
    ok($G->prize_cap < $G->default_threshold, 'prize cap alone below threshold');
}

# --- tokens ------------------------------------------------------------
{
    my $t = $G->learn_tokens('Hello there, YOUR account at https://exampletest.com/abc was awarded 12345 casino bonus');
    ok(!grep({ $_ eq 'your' || $_ eq 'hello' || $_ eq 'there' } @$t), 'common words ignored');
    ok(!grep({ $_ eq 'https' || $_ eq 'exampletest' } @$t), 'URLs dropped');
    ok(!grep({ length($_) < 4 } @$t), 'short words ignored');
    ok(grep({ $_ eq 'awarded' } @$t) && grep({ $_ eq 'casino' } @$t), 'content words kept');
}

# --- learning from mocked tickets ---------------------------------------
my @spam = (
    { status => 'spam', subject => "You're a winner", description => 'Your account has been awarded for a special prize, claim bonus today',
      metadata => $J->encode({ spam_feedback => { label => 'spam', by => 'staff' } }) },
    { status => 'spam', subject => 'Lucky winner selected', description => 'Special bonus prize for your account, claim bonus',
      metadata => '{}' },
    { status => 'spam', subject => 'Bonus reward', description => 'Exclusive bonus for winners', metadata => '{}' },
);
my @released = (
    { status => 'open', subject => 'Honey show', description => 'Congratulations, our club won a prize at the honey show',
      metadata => $J->encode({ quarantine_review => { action => 'release' } }) },
);
{
    my ($learned, $stats) = $G->learn_from_examples([@spam, @released]);
    is($stats->{spam_tickets}, 3, 'three spam tickets counted');
    is($stats->{ham_tickets}, 1, 'released ticket counts as not spam');
    ok($learned->{bonus}, 'word in 3 spam tickets is learned') or diag explain $learned;
    ok($learned->{winner}, 'winner learned');
    ok(!$learned->{prize}, 'prize in 2 spam tickets but also in a released honey-show ticket: not learned');
    ok($learned->{account}, 'account in 2 spam tickets is learned');
    ok(!$learned->{special} || $learned->{special}{spam} >= 2, 'special only if in 2+ spam tickets');
    ok(!$learned->{exclusive}, 'word in only one spam ticket is not learned');

    # Not spam takes a ticket's contribution back out
    my @undone = map { $_ } @spam;
    $undone[2] = { %{ $spam[2] }, status => 'open',
        metadata => $J->encode({ spam_feedback => { label => 'not_spam', by => 'staff' } }) };
    my ($l2, $s2) = $G->learn_from_examples([@undone, @released]);
    is($s2->{spam_tickets}, 2, 'undone ticket no longer counts as spam');
    is($s2->{ham_tickets}, 2, 'undone ticket counts as not spam');
    ok(!$l2->{bonus}, 'bonus drops out: 2 spam - 1 not spam < margin 2') or diag explain $l2;
    ok($l2->{claim}, 'claim still in the 2 remaining spam tickets');
    ok(!$l2->{winner} || $l2->{winner}{spam} == 2, 'winner counted only from tickets still marked spam');
}

# single spam ticket teaches nothing
{
    my ($l) = $G->learn_from_examples([ $spam[0] ]);
    is(scalar keys %$l, 0, 'one spam ticket teaches no words');
}

# --- learned bonus and cap ----------------------------------------------
{
    my %learned = map { $_ => { weight => 1, spam => 2, ham => 0 } } qw(bonus reward voucher jackpot million dollars);
    my ($add, $hits) = $G->learned_bonus('bonus reward', 'voucher jackpot million dollars', \%learned);
    is(scalar @$hits, 6, 'all learned words matched');
    is($add, $G->learned_cap, 'learned bonus capped');
    ok($add < $G->default_threshold, 'learned words alone stay under threshold 5');

    my $v = $G->verdict(subject => 'bonus reward', body => 'voucher jackpot million dollars', email => 'a@example.com', guest => 1);
    $G->apply_learned($v, 'bonus reward', 'voucher jackpot million dollars', \%learned, 5);
    ok(!$v->{quarantine}, 'guest with no email + only learned words is not quarantined') or diag explain $v;
    ok(grep({ /^learned=/ } @{ $v->{reasons} }), 'learned reason recorded');

    my $v2 = { score => 0, reasons => [], quarantine => 0 };
    $G->apply_learned($v2, 'nothing here', 'plain text', \%learned, 5);
    is($v2->{score}, 0, 'no learned word, no change');
}

# --- mocked schema: read-only load, failure never blocks ------------------
{
    package t::Row;
    sub new { bless { %{ $_[1] } }, $_[0] }
    sub status { $_[0]{status} } sub subject { $_[0]{subject} }
    sub description { $_[0]{description} } sub metadata { $_[0]{metadata} }
    package t::RS;
    sub search { my ($self, $where) = @_; $self->{where} = $where; $self }
    sub all { die "db down\n" if $_[0]{fail}; map { t::Row->new($_) } @{ $_[0]{rows} } }
    package t::Schema;
    sub resultset { $_[0]{rs} }
}
{
    my $rs = bless { rows => \@spam }, 't::RS';
    my $schema = bless { rs => $rs }, 't::Schema';
    $G->clear_learned_cache;
    my $learned = $G->learned_words_from_schema($schema);
    ok($learned->{bonus}, 'learned words loaded from mocked schema');
    ok(ref $rs->{where}{' -or '} eq 'ARRAY' || ref $rs->{where}{-or} eq 'ARRAY', 'query selects marked tickets');

    $G->clear_learned_cache;
    my $bad = bless { rs => bless { fail => 1, rows => [] }, 't::RS' }, 't::Schema';
    my $r = eval { $G->learned_words_from_schema($bad) };
    ok(!$@, 'database failure does not die');
    is_deeply($r, {}, 'database failure learns nothing');
    $r = eval { $G->learned_words_from_schema(undef) };
    ok(!$@, 'missing schema does not die');
    is_deeply($r, {}, 'missing schema learns nothing');
}

is($G->label_example('spam', {}), 'spam', 'status spam => spam');
is($G->label_example('open', { spam_feedback => { label => 'not_spam' } }), 'ham', 'not_spam mark => not spam');
is($G->label_example('open', { quarantine_review => { action => 'release' } }), 'ham', 'release => not spam');
is($G->label_example('spam', { spam_feedback => { label => 'not_spam' } }), 'spam', 'current spam status wins');
is($G->label_example('open', {}), '', 'unmarked ticket ignored');

# --- two-term minimum (Dec 22 correction) --------------------------------
# A guest with one ordinary link and an email already scores 4 (threshold 5),
# so one prize term or one learned word must not tip a real customer over.
{
    my $v = $G->verdict(subject => 'Honey show', body => 'Question about the honey show prize list, see https://example.com/rules',
        email => 'jane@example.com', guest => 1);
    ok(!$v->{quarantine}, 'guest, honey show prize list + one link passes') or diag explain $v;
    diag "honey show prize list + link: score $v->{score} (" . join(',', @{ $v->{reasons} }) . ')';
    my ($pts, $hits) = $G->prize_score('Question about the honey show prize list');
    is($pts, 0, 'one prize term adds no points');

    my %learned = (printer => { weight => 1, spam => 2, ham => 0 }, bonus => { weight => 1, spam => 3, ham => 0 },
                   account => { weight => 1, spam => 2, ham => 0 });
    my ($add, $h) = $G->learned_bonus('Printer problem', 'My printer jammed, see https://example.com/photo', \%learned);
    is($add, 0, 'one learned word adds no points');
    $v = $G->verdict(subject => 'Printer problem', body => 'My printer jammed halfway, photo here https://example.com/photo',
        email => 'bob@example.com', guest => 1);
    $G->apply_learned($v, 'Printer problem', 'My printer jammed halfway, photo here https://example.com/photo', \%learned, 5);
    ok(!$v->{quarantine}, 'guest, printer problem + one link + one learned word passes') or diag explain $v;
    diag "printer + link + one learned word: score $v->{score} (" . join(',', @{ $v->{reasons} }) . ')';
    ($add) = $G->learned_bonus('bonus', 'account', \%learned);
    is($add, 2, 'two different learned words add points');

    $v = $G->verdict(subject => "You\x{2019}re a winner",
        body => 'Just a quick note that your account has been awarded for a special prize https://exampletest.com',
        email => 'x@example.com', guest => 1);
    $G->apply_learned($v, "You\x{2019}re a winner", 'Just a quick note that your account has been awarded for a special prize https://exampletest.com', \%learned, 5);
    ok($v->{quarantine}, '#88 "You\x{2019}re a winner" + one link is quarantined') or diag explain $v;
    diag "#88 winner one link: score $v->{score} (" . join(',', @{ $v->{reasons} }) . ')';
    $v = $G->verdict(subject => "You\x{2019}re a winner>> https://exampletest.com",
        body => '>> https://exampletest.com <<< Just a quick note that your account has been awarded for a special prize',
        email => 'x@example.com', guest => 1);
    ok($v->{quarantine}, '#88 "You\x{2019}re a winner>>" + two links is quarantined') or diag explain $v;
    diag "#88 winner two links: score $v->{score} (" . join(',', @{ $v->{reasons} }) . ')';
}

# --- Not spam on the ticket page: status to restore (pure helper) ---------
{
    require Comserv::Controller::HelpDesk;
    my $H = 'Comserv::Controller::HelpDesk';
    is($H->_hs_not_spam_back_status({ source => 'ticket_page', from => 'quarantine' }), 'open',
        'Not spam on a ticket previously in quarantine goes to open');
    is($H->_hs_not_spam_back_status({ source => 'ticket_page', from => 'closed' }), 'closed',
        'Not spam restores a previous closed status');
    is($H->_hs_not_spam_back_status({ source => 'quarantine_page', from => 'quarantine' }), 'open',
        'spam marked on the quarantine page: Not spam goes to open');
    is($H->_hs_not_spam_back_status(undef), 'open', 'no mark recorded: open');
}

done_testing;
