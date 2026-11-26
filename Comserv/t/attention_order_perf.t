use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib";
use POSIX ();

use Comserv::Util::Git;
use Comserv::Util::AttentionOrder;

{
    package MockLog;
    sub new { bless {}, shift }
    sub log_with_details { }
}
{
    package MockReq;
    sub new { bless {}, shift }
    sub address { '127.0.0.1' }
    sub header  { '' }
}
{
    package MockCtx;
    sub new {
        my ($class, %args) = @_;
        return bless { stash => {}, session => {}, model => $args{model}, req => MockReq->new }, $class;
    }
    sub stash   { $_[0]->{stash} }
    sub session { $_[0]->{session} }
    sub req     { $_[0]->{req} }
    sub model   { $_[0]->{model} }
    sub config  { {} }
}
{
    package MockRow;
    sub new { my ($class, %h) = @_; bless \%h, $class }
    sub id               { $_[0]->{id} }
    sub name             { $_[0]->{name} }
    sub project_code     { $_[0]->{project_code} }
    sub parent_id        { $_[0]->{parent_id} }
    sub sitename         { $_[0]->{sitename} }
    sub record_id        { $_[0]->{record_id} }
    sub project_id       { $_[0]->{project_id} }
    sub subject          { $_[0]->{subject} }
    sub description      { $_[0]->{description} }
    sub status           { $_[0]->{status} }
    sub priority         { $_[0]->{priority} }
    sub last_mod_date    { $_[0]->{last_mod_date} }
    sub date_time_posted { $_[0]->{date_time_posted} }
    sub start_date       { $_[0]->{start_date} }
    sub last_mod_by      { $_[0]->{last_mod_by} }
}
{
    package MockRS;
    sub new {
        my ($class, %args) = @_;
        return bless { rows => $args{rows} || [], idx => 0, on_find => $args{on_find} }, $class;
    }
    sub search {
        my ($self, $cond) = @_;
        my $rows = $self->{rows};
        if ($cond && ref $cond eq 'HASH' && $cond->{id} && ref $cond->{id} eq 'HASH' && $cond->{id}{'-in'}) {
            my %want = map { $_ => 1 } @{ $cond->{id}{'-in'} };
            $rows = [ grep { $want{$_->id} } @$rows ];
        }
        return MockRS->new(rows => $rows, on_find => $self->{on_find});
    }
    sub all  { @{ $_[0]->{rows} } }
    sub next {
        my ($self) = @_;
        return undef if $self->{idx} >= @{ $self->{rows} };
        return $self->{rows}[ $self->{idx}++ ];
    }
    sub find {
        my ($self, $id) = @_;
        $self->{on_find}->($id) if $self->{on_find};
        for my $r (@{ $self->{rows} }) {
            return $r if defined $r->id && $r->id eq $id;
        }
        return undef;
    }
}
{
    package MockSchema;
    sub new {
        my ($class, %args) = @_;
        return bless \%args, $class;
    }
    sub resultset {
        my ($self, $name) = @_;
        return $self->{rs}{$name} || MockRS->new();
    }
}

# 1. Git.pm allows log -1 --format=%cd --date=short HEAD and still blocks --output
my $repo_root = "$Bin/../..";
my $git = Comserv::Util::Git->new(logging => MockLog->new);
my $c_git = MockCtx->new;

my $log_res = $git->_run($c_git, 'log', '-1', '--format=%cd', '--date=short', 'HEAD', { repo => $repo_root });
ok($log_res->{success}, 'git log -1 --format=%cd --date=short HEAD is allowed and succeeds');
like($log_res->{output}, qr/^\d{4}-\d{2}-\d{2}\s*\z/, 'git log --format=%cd --date=short returns YYYY-MM-DD');

my $bad_res = $git->_run($c_git, 'log', '--output=/etc/passwd', { repo => $repo_root });
ok(!$bad_res->{success}, 'git log --output=... is still refused');
like($bad_res->{error}, qr/not allowed for git log/, 'refusal mentions git log');

# 2. worktree_checkout_map resolves aisystem without failing
my $wt_map = $git->worktree_checkout_map($c_git);
is(ref $wt_map, 'HASH', 'worktree_checkout_map returns a hashref');
ok($wt_map->{aisystem}, 'worktree_checkout_map finds aisystem branch checkout');

# 3. AttentionOrder->branch_attention avoids diff --stat when ahead_main == 0 & caches
Comserv::Util::AttentionOrder::clear_cache();
my $ba_calls = 0;
my @diff_calls;
{
    no warnings 'redefine';
    my $orig_run = \&Comserv::Util::Git::_run;
    local *Comserv::Util::Git::_run = sub {
        my ($self_g, $ctx, @argv) = @_;
        $ba_calls++;
        push @diff_calls, [@argv] if ($argv[0] // '') eq 'diff';
        return $orig_run->($self_g, $ctx, @argv);
    };

    my $ao = Comserv::Util::AttentionOrder->new;
    my $rows1 = $ao->branch_attention($c_git);
    is(ref $rows1, 'ARRAY', 'branch_attention returns arrayref');
    ok(@$rows1 > 0, 'branch_attention returns configured branches');
    my ($has_date) = grep { ($_->{last_commit} // '') =~ /^\d{4}-\d{2}-\d{2}$/ } @$rows1;
    ok($has_date, 'branch_attention populates last_commit YYYY-MM-DD now that --format=%cd is allowed');

    # Every diff call must correspond to a branch with ahead_main > 0
    my $ahead_branches = scalar grep { $_->{exists} && $_->{ahead_main} > 0 } @$rows1;
    is(scalar(@diff_calls), $ahead_branches,
        "git diff --stat only ran for branches with ahead_main > 0 ($ahead_branches)");

    my $calls_cold = $ba_calls;
    my $rows2 = $ao->branch_attention($c_git);
    is($rows2, $rows1, 'second branch_attention call hits TTL cache');
    is($ba_calls, $calls_cold, 'cached branch_attention runs zero git commands');

    my $rows3 = $ao->branch_attention($c_git, { force => 1 });
    ok($ba_calls > $calls_cold, 'force => 1 bypasses branch_attention TTL cache');
}

# 4. project_attention and stale_review_queue do NOT call Project->find in a loop
Comserv::Util::AttentionOrder::clear_cache();
my @tm = gmtime(time() - 250 * 86400);
my $old_ymd = POSIX::strftime('%Y-%m-%d', @tm);
my $proj_finds = 0;

my $todos = [
    MockRow->new(
        record_id => 101, project_id => 10, subject => 'Old unresolved task',
        description => '', status => 1, priority => 2,
        last_mod_date => $old_ymd, date_time_posted => $old_ymd, start_date => $old_ymd, last_mod_by => 'dev'
    ),
    MockRow->new(
        record_id => 102, project_id => 10, subject => 'Already fixed item',
        description => 'verified', status => 2, priority => 3,
        last_mod_date => $old_ymd, date_time_posted => $old_ymd, start_date => $old_ymd, last_mod_by => 'dev'
    ),
];
my $projects = [
    MockRow->new(id => 10, name => 'AlphaProj', project_code => 'ALP', parent_id => '', sitename => 'CSC'),
];
my $schema = MockSchema->new(rs => {
    Todo              => MockRS->new(rows => $todos),
    Project           => MockRS->new(rows => $projects, on_find => sub { $proj_finds++ }),
    ProjectDependency => MockRS->new(rows => []),
});
my $c_db = MockCtx->new(model => $schema);
my $ao = Comserv::Util::AttentionOrder->new;

my $pa = $ao->project_attention($c_db);
is(scalar(@$pa), 1, 'project_attention returns 1 stale project');
is($pa->[0]{project_name}, 'AlphaProj', 'project_attention resolves project_name');
is($proj_finds, 0, 'project_attention uses batch search, zero Project->find N+1 calls');

my $sr = $ao->stale_review_queue($c_db);
is(scalar(@$sr), 2, 'stale_review_queue returns 2 stale todos');
is($sr->[0]{project_name}, 'AlphaProj', 'stale_review_queue resolves project_name');
is($proj_finds, 0, 'stale_review_queue uses batch search, zero Project->find N+1 calls');

# Verify TTL cache on DB methods too
my $sr2 = $ao->stale_review_queue($c_db);
is($sr2, $sr, 'stale_review_queue hits TTL cache');
Comserv::Util::AttentionOrder::clear_cache();
my $sr3 = $ao->stale_review_queue($c_db);
isnt($sr3, $sr, 'clear_cache invalidates stale_review_queue cache');

done_testing();
