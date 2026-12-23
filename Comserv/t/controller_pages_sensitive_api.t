use strict;
use warnings;
use Test::More;
use lib 'lib';

use Comserv::Util::SensitiveContentCheck;
use Comserv::Controller::Pages;

# Lightweight mocks so we never touch the live database during tests.
{
    package MockPageRow;
    sub new { my ($class, %a) = @_; bless \%a, $class }
    sub id          { $_[0]->{id} // 1 }
    sub sitename    { $_[0]->{sitename} }
    sub page_code   { $_[0]->{page_code} }
    sub page_type   { $_[0]->{page_type} }
    sub title       { $_[0]->{title} }
    sub body        { $_[0]->{body} }
    sub description { $_[0]->{description} }
    sub keywords    { $_[0]->{keywords} }
    sub status      { $_[0]->{status} }
    sub update      { my ($self, $h) = @_; $self->{$_} = $h->{$_} for keys %$h; $self }

    package MockPageRS;
    sub new { my ($class) = @_; bless { rows => [] }, $class }
    sub search {
        my ($self, $cond) = @_;
        my @matches = grep {
            (!defined $cond->{sitename}  || $_->sitename  eq $cond->{sitename})
            && (!defined $cond->{page_code} || $_->page_code eq $cond->{page_code})
            && (!defined $cond->{id} || $_->id != $cond->{id}{'!='})
        } @{ $self->{rows} };
        return bless { found => $matches[0] }, 'MockPageSearch';
    }
    sub create {
        my ($self, $data) = @_;
        my $row = MockPageRow->new(id => scalar(@{ $self->{rows} }) + 1, %$data);
        push @{ $self->{rows} }, $row;
        return $row;
    }

    package MockPageSearch;
    sub single { $_[0]->{found} }

    package MockSchema;
    sub new { bless { rs => MockPageRS->new }, shift }
    sub resultset { $_[0]->{rs} }

    package MockCtx;
    sub new { bless { schema => MockSchema->new, stash => {} }, shift }
    sub model { $_[0]->{schema} }
    sub stash { $_[0]->{stash} }

    package MockLog;
    sub new { bless {}, shift }
    sub log_with_details { 1 }

    # Subclass so the test does not replace methods on the real controller.
    package TestPages;
    our @ISA = ('Comserv::Controller::Pages');
    sub ensure_page_submenu_column { 0 }
    sub logging { MockLog->new }
}

my $pages = bless {}, 'TestPages';

my $clean_ai = sub { return { success => 1, response => '{"findings":[]}' } };
my $down_ai  = sub { return { success => 0, unreachable => 1, error => 'offline' } };

subtest 'Pages::_normalize_page_type supports feature_guide' => sub {
    is($pages->_normalize_page_type('feature_guide'), 'feature_guide', 'feature_guide preserved');
    is($pages->_normalize_page_type('documentation'), 'documentation', 'documentation preserved');
    is($pages->_normalize_page_type('standard'),      'standard',      'standard preserved');
    is($pages->_normalize_page_type('bogus'),         'standard',      'unknown falls back to standard');
};

subtest 'create_page_record blocks secrets and requires confirmation for warnings' => sub {
    my $c = MockCtx->new;

    # 1. Secret blocked even with confirm_sensitive_warnings => 1
    my $bad = $pages->create_page_record($c, {
        sitename  => 'CSC',
        page_code => 'test-secret',
        page_type => 'feature_guide',
        title     => 'Leaky guide',
        body      => 'Use api_key=SuperSecretApiKey987654 to connect.',
    }, { confirm_sensitive_warnings => 1, ai_runner => $clean_ai });
    is($bad->{success}, 0, 'secret page not created');
    is($bad->{blocked}, 1, 'marked blocked');
    is(scalar(@{ $c->model('DBEncy')->resultset('Page')->{rows} }), 0, 'nothing written to DB');

    # 2. Warning (beekeeping contact email) needs confirmation
    my $body_orig = '<p>Email bees@beemaster.ca for swarm pickup.</p>';
    my $warn = $pages->create_page_record($c, {
        sitename  => 'BMaster',
        page_code => 'swarm-help',
        page_type => 'feature_guide',
        title     => 'Swarm Help',
        body      => $body_orig,
    }, { confirm_sensitive_warnings => 0, ai_runner => $clean_ai });
    is($warn->{success}, 0, 'warning stops save without confirmation');
    is($warn->{needs_confirmation}, 1, 'marked needs_confirmation');
    is($warn->{blocked}, 0, 'not hard-blocked');

    # 3. Confirmed warning saves verbatim without silently rewriting text
    my $ok = $pages->create_page_record($c, {
        sitename  => 'BMaster',
        page_code => 'swarm-help',
        page_type => 'feature_guide',
        title     => 'Swarm Help',
        body      => $body_orig,
    }, { confirm_sensitive_warnings => 1, ai_runner => $clean_ai });
    is($ok->{success}, 1, 'confirmed warning saves');
    is($ok->{page}->page_type, 'feature_guide', 'feature_guide persisted');
    is($ok->{page}->body, $body_orig, 'body was never silently rewritten');
};

subtest 'update_page_record enforces checks and reports AI offline notice' => sub {
    my $c = MockCtx->new;
    my $created = $pages->create_page_record($c, {
        sitename  => 'CSC',
        page_code => 'guide-1',
        page_type => 'feature_guide',
        title     => 'Initial Guide',
        body      => '<p>Clean user-facing feature explanation.</p>',
    }, { ai_runner => $clean_ai });
    ok($created->{success}, 'initial guide created');

    my $blocked_upd = $pages->update_page_record($c, $created->{page}, {
        body => 'Token: ghp_' . ('Z' x 36),
    }, { confirm_sensitive_warnings => 1, ai_runner => $down_ai });
    is($blocked_upd->{success}, 0, 'update with secret blocked even when AI is down');
    is($blocked_upd->{blocked}, 1, 'blocked flag set');
    like($blocked_upd->{sensitive_check}{ai_notice}, qr/unreachable/i, 'AI offline notice reported');
    is($created->{page}->body, '<p>Clean user-facing feature explanation.</p>', 'existing row untouched');

    my $ok_upd = $pages->update_page_record($c, $created->{page}, {
        body => '<p>Updated clean user-facing feature explanation.</p>',
    }, { ai_runner => $down_ai });
    is($ok_upd->{success}, 1, 'clean update succeeds when AI is down');
    like($ok_upd->{sensitive_check}{ai_notice}, qr/unreachable/i, 'editor still told AI pass did not run');
};

done_testing();

