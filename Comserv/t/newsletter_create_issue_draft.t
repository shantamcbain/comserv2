#!/usr/bin/env perl
# AF-11: Newsletter::create now builds the issue through create_issue_draft
# (shared with the Chat-with-AI helper). The form behaviour must not change.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib";
use Comserv::Util::Logging;
{ no warnings 'redefine'; *Comserv::Util::Logging::log_with_details = sub { 1 }; }
eval { require FakeEditorEnv; require Comserv::Controller::Newsletter; 1 } or plan skip_all => "load failed: $@";

sub setup {
    my (%p) = @_;
    my $db = FakeEditorEnv::DB->new;
    push @{ $db->{Page} }, FakeEditorEnv::page(id => 1, page_type => 'newsletter_pub', status => 'active', sitename => 'CSC',
        title => 'CSC Hosting News', page_code => 'nl-pub-hosting', keywords => '{"nl_series":"hosting"}');
    my $c = FakeEditorEnv::ctx(db => $db, site => 'CSC', session_roles => $p{roles} // ['editor']);
    $c->req->{params} = { nl_pub_id => 1, title => $p{title} // '', body => $p{body} // '<p>Hello</p>', sitename => 'CSC',
        roles => $p{page_roles} // 'public', share_with => '', page_code => $p{page_code} // '', description => '', nl_version => '' };
    return $c;
}
my $nl = bless { logging => Comserv::Util::Logging->instance }, 'Comserv::Controller::Newsletter';

# 1. form path: editor creates a draft with the form's own values
{
    my $c = setup(title => 'My issue', page_code => 'My Issue Slug');
    $nl->create($c);
    my ($p) = @{ $c->db->{_created} };
    ok($p, 'form POST creates the page');
    is($p->{status}, 'draft', 'status draft');
    is($p->{page_type}, 'newsletter', 'page_type newsletter');
    is($p->{menu}, 'newsletter', 'menu newsletter');
    is($p->{roles}, 'public', 'form roles value is kept (form behaviour unchanged)');
    is($p->{title}, 'My issue', 'title kept');
    is($p->{page_code}, 'my-issue-slug', 'slug normalised as before');
    is($p->{created_by}, 'ed', 'created_by is the session user');
    is($c->res->redirect, 'mail/newsletter/edit/my-issue-slug', 'redirects to the edit screen');
    like($c->flash->{success_msg}, qr/Newsletter draft created/, 'flash message unchanged');
}
# 2. blank title / slug: generated names, duplicate gets a suffix
{
    my $c = setup();
    $nl->create($c);
    my ($p) = @{ $c->db->{_created} };
    like($p->{title}, qr/^CSC Hosting News — \w+ \d{4} \(Issue 1\)$/, 'blank title is generated from the newsletter');
    like($p->{page_code}, qr/^hosting-news-v1-\d{4}-\d{2}$/, 'blank slug is generated');
    $c->res->redirect(undef);
    $nl->create($c);
    my $q = $c->db->{_created}[1];
    like($q->{page_code}, qr/^hosting-news-v\d+-\d{4}-\d{2}(?:-b\d{3})?$/, 'second issue gets its own code');
    isnt($q->{page_code}, $p->{page_code}, '... never the same code');
}
# 3. a member (no editor/admin role) still cannot create
{
    my $c = setup(roles => ['member']);
    $nl->create($c);
    is(scalar @{ $c->db->{_created} }, 0, 'member: nothing created');
    like($c->flash->{error_msg}, qr/Admin or editor access required/, 'member: same refusal as before');
}
# 4. the helper itself
{
    my $c = setup();
    my $pub = $c->db->{Page}[0];
    my $page = $nl->create_issue_draft($c, publication => $pub, target_site => 'CSC', title => 'T', body => '<p>b</p>', roles => 'admin', created_by => 'ed (AI draft)');
    is($page->status, 'draft', 'create_issue_draft always makes a draft');
    is($page->roles, 'admin', 'roles passed through');
    eval { $nl->create_issue_draft($c, target_site => 'CSC') };
    like($@, qr/publication is required/, 'publication is required');
}
done_testing;
