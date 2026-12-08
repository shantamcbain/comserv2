#!/usr/bin/env perl
# AF-11 (todo #2977): server-side tools of the "Page & newsletter helper".
# Real EditorTools / PageCreate / Pages / Newsletter code against an in-memory
# Page table. Nothing is created without the user's own confirmation, the
# newsletter tool can never send, and every tool is per-site and per-role.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib";
use JSON qw(encode_json);

use Comserv::Util::Logging;
my @LOG;
{ no warnings 'redefine';
  *Comserv::Util::Logging::log_with_details = sub { my ($s, $c, $lvl, $f, $l, $tag, $msg) = @_; push @LOG, "$tag: $msg"; 1 }; }

eval { require Comserv::Model::AI2::EditorTools; require FakeEditorEnv; 1 } or plan skip_all => "failed to load: $@";
FakeEditorEnv::install_lookup();
my $T  = Comserv::Model::AI2::EditorTools->new;
my $ID = 'page_newsletter_helper';

# Any send / schedule / publish code reached from the tool is a test failure.
my @SEND_CALLS;
{
    no warnings 'redefine'; no strict 'refs';
    require Comserv::Controller::Newsletter;
    for my $m (qw(send _do_send edit _ensure_newsletter_list _get_list_recipients_with_tokens _build_email_body)) {
        my $orig = Comserv::Controller::Newsletter->can($m) or next;
        *{"Comserv::Controller::Newsletter::$m"} = sub { push @SEND_CALLS, $m; die "send path '$m' must never be called by the AI tool\n" };
    }
}

sub action { my ($h) = @_; return "Here you go.\n[[COMSERV_ACTION]]" . encode_json($h) . "[[/COMSERV_ACTION]]" }
sub reply  { my ($c, $h, %o) = @_; return $T->process_reply($c, agent_id => $o{agent} // $ID, response => action($h)) }
sub created { my ($c) = @_; return scalar @{ $c->db->{_created} } }

sub env {
    my (%a) = @_;
    my $db = FakeEditorEnv::DB->new;
    push @{ $db->{Page} },
        FakeEditorEnv::page(id => 1, page_type => 'newsletter_pub', status => 'active', sitename => 'CSC', title => 'CSC Hosting News',
            page_code => 'nl-pub-hosting', keywords => '{"nl_series":"hosting"}'),
        FakeEditorEnv::page(id => 2, page_type => 'newsletter_pub', status => 'active', sitename => 'Shanta', title => 'Shanta Site News',
            page_code => 'nl-pub-site', keywords => '{"nl_series":"site"}'),
        FakeEditorEnv::page(id => 11, page_type => 'feature_guide', status => 'active', sitename => 'CSC', title => 'Daily planning', page_code => 'guide_daily',
            body => '<p>Open <a href="/planning/daily">Daily Plan</a> to see your day.</p>', updated_at => '2026-12-03 09:00:00'),
        FakeEditorEnv::page(id => 12, page_type => 'feature_guide', status => 'published', sitename => 'CSC', title => 'Newsletters archive', page_code => 'guide_archive',
            body => '<p>Read past issues at <a href="/newsletters">Newsletters</a>.</p>', updated_at => '2026-12-05 09:00:00'),
        FakeEditorEnv::page(id => 13, page_type => 'feature_guide', status => 'draft', sitename => 'CSC', title => 'Unfinished guide', page_code => 'guide_wip',
            body => '<p>not ready</p>');
    my $site = $a{site} // 'CSC';
    return FakeEditorEnv::ctx(db => $db, site => $site, roles => $a{roles} // { CSC => ['editor'], Shanta => ['editor'] },
        user_id => $a{user_id} // 77, username => $a{username} // 'ed', guest => $a{guest});
}

# ===========================================================  create_page
{
    my $c = env();
    my $r = reply($c, { tool => 'create_page', title => 'Spring Open House', description => 'Join us', menu => 'main', access => 'public',
        sections => [ { heading => 'When', html => '<p>Saturday <script>alert(1)</script>10am</p>' }, { heading => 'Where', html => '<p>The shop</p>' } ] });
    unlike($r->{response}, qr/COMSERV_ACTION/, 'the action block is removed from the reply');
    like($r->{response}, qr/Preview: new page/, 'a preview is shown');
    like($r->{response}, qr/Site: CSC/, 'preview names the site');
    like($r->{response}, qr/readable only by editors and admins/, 'preview says who can read the draft');
    like($r->{response}, qr/Nothing has been created yet/, 'preview says nothing is created yet');
    is(created($c), 0, 'NOTHING is created by the model reply alone');
    ok($c->session->{ai_editor_pending}, 'a pending action waits in the session');
    is($r->{action}{status}, 'preview', 'action status is preview');

    # an unrelated message discards it; nothing is created
    my $x = $T->try_chat_confirm($c, prompt => 'actually make the title longer');
    ok(!$x, 'a normal message is not handled by the confirm step');
    ok(!$c->session->{ai_editor_pending}, '... and it discards the pending preview');
    is(created($c), 0, '... and nothing was created');
    ok(!$T->try_chat_confirm($c, prompt => 'ok'), 'OK with nothing pending does nothing');
    is(created($c), 0, '... still nothing created');

    # propose again, then cancel
    reply($c, { tool => 'create_page', title => 'Spring Open House', sections => [ { heading => 'When', html => '<p>x</p>' } ] });
    my $n = $T->try_chat_confirm($c, prompt => 'Cancel.');
    like($n->{response}, qr/Cancelled/, 'cancel is handled');
    is(created($c), 0, 'cancel creates nothing');

    # propose, wrong code, then OK
    reply($c, { tool => 'create_page', title => 'Spring Open House', description => 'Join us', access => 'public',
        sections => [ { heading => 'When', html => '<p>Saturday <script>alert(1)</script>10am</p>' } ] });
    my $tok = $c->session->{ai_editor_pending}{token};
    my $bad = $T->try_chat_confirm($c, prompt => 'confirm ZZZZZZ');
    like($bad->{response}, qr/doesn't match/, 'a wrong confirm code is refused');
    is(created($c), 0, '... nothing created');
    my $ok = $T->try_chat_confirm($c, prompt => 'OK');
    ok($ok && $ok->{handled}, 'OK runs the pending action');
    is(created($c), 1, 'exactly one page created after the user confirmed');
    my ($p) = @{ $c->db->{_created} };
    is($p->{status}, 'draft', 'page is a draft');
    is($p->{roles}, 'editor,admin', 'draft is readable only by editors and admins (roles editor,admin)');
    is($p->{sitename}, 'CSC', 'page is on the current site');
    is($p->{page_type}, 'standard', 'standard page');
    like($p->{created_by}, qr/^ed \(AI draft\)$/, 'created_by records who and that it was an AI draft');
    unlike($p->{body}, qr/<script/i, 'script is stripped from the body');
    like($p->{body}, qr/<h2>When<\/h2>/, 'sections become headings');
    like($ok->{response}, qr{\(/pages/edit/spring_open_house\)}, 'reply links to the page edit screen');
    ok(!$c->session->{ai_editor_pending}, 'pending cleared after use');
    ok(!$T->try_chat_confirm($c, prompt => 'ok'), 'a second OK does nothing (no double create)');
    is(created($c), 1, '... still one page');
    my $logs = join "\n", @LOG;
    like($logs, qr/editor_tool: confirmed tool=create_page user=ed site=CSC/, 'confirm is logged with who, what, site');
    unlike($logs, qr/Saturday|alert/, 'the log has no page content');

    # same title again gets a free code, never overwrites
    reply($c, { tool => 'create_page', title => 'Spring Open House', sections => [ { heading => 'A', html => '<p>b</p>' } ] });
    $T->try_chat_confirm($c, prompt => 'yes');
    is(created($c), 2, 'second page with the same title is a new page');
    is($c->db->{_created}[1]{page_code}, 'spring_open_house_2', '... with a free code (no overwrite)');
}

# ===========================================================  who can READ the drafts (Pages::_check_page_access)
{
    my $c = env();
    reply($c, { tool => 'create_page', title => 'Readers', sections => [ { heading => 'a', html => '<p>b</p>' } ] });
    $T->try_chat_confirm($c, prompt => 'ok');
    reply($c, { tool => 'create_newsletter_draft', publication => 1, title => 'Readers issue', intro_html => '<p>a</p>' });
    $T->try_chat_confirm($c, prompt => 'ok');
    my $pages = $c->controller('Pages');
    for my $row (@{ $c->db->{_created} }) {
        my $who = sub { my ($roles) = @_; my $x = env(); $x->{session}{roles} = $roles; return $pages->_check_page_access($x, $row, $roles) ? 1 : 0 };
        my $kind = $row->{page_type};
        is($who->(['editor']),    1, "$kind draft: editor can read");
        is($who->(['admin']),     1, "$kind draft: admin can read");
        is($who->(['member']),    0, "$kind draft: member cannot read");
        is($who->(['developer']), 0, "$kind draft: developer-only cannot read");
        is($who->(['public']),    0, "$kind draft: guest cannot read");
    }
}

# ===========================================================  refusals
{
    my $c = env(roles => { CSC => ['member'] });
    my $r = reply($c, { tool => 'create_page', title => 'X', sections => [ { heading => 'a', html => '<p>b</p>' } ] });
    like($r->{response}, qr/need the editor or admin role/, 'member: page tool refused');
    ok(!$c->session->{ai_editor_pending}, '... no pending action');
    is(created($c), 0, '... nothing created');
    my $g = env(guest => 1);
    my $rg = reply($g, { tool => 'create_page', title => 'X', sections => [ { heading => 'a', html => '<p>b</p>' } ] });
    unlike($rg->{response}, qr/COMSERV_ACTION|Preview/, 'guest: block stripped, no preview');
    ok(!$g->session->{ai_editor_pending}, 'guest: no pending action');
    my $other = env(roles => { Shanta => ['editor'] });                 # editor elsewhere, member here
    my $ro = reply($other, { tool => 'create_page', title => 'X', sections => [ { heading => 'a', html => '<p>b</p>' } ] });
    like($ro->{response}, qr/need the editor/, 'editor on another site only: refused here');
    my $n = reply($c, { tool => 'create_newsletter_draft', publication => 1, title => 'X', intro_html => '<p>a</p>' });
    like($n->{response}, qr/need the editor or admin role/, 'member: newsletter tool refused');
    my $lg = reply($c, { tool => 'list_feature_guides' });
    like($lg->{response}, qr/need the editor or admin role/, 'member: feature-guide list refused');
    # Shanta Dec 7: only editors and admins. A developer-only user is refused everywhere.
    my $dev = env(roles => { CSC => ['developer'] });
    my $dp = reply($dev, { tool => 'create_page', title => 'Dev page', sections => [ { heading => 'a', html => '<p>b</p>' } ] });
    like($dp->{response}, qr/need the editor or admin role/, 'developer-only: page tool refused');
    my $dn = reply($dev, { tool => 'create_newsletter_draft', publication => 1, title => 'X', intro_html => '<p>a</p>' });
    like($dn->{response}, qr/need the editor or admin role/, 'developer-only: newsletter tool refused');
    my $dl = reply($dev, { tool => 'list_feature_guides' });
    like($dl->{response}, qr/need the editor or admin role/, 'developer-only: feature-guide list refused');
    ok(!$dev->session->{ai_editor_pending}, 'developer-only: nothing pending');
    is(created($dev), 0, 'developer-only: nothing created');
    # admin may use every tool
    my $adm = env(roles => { CSC => ['admin'] });
    like(reply($adm, { tool => 'create_page', title => 'Admin page', sections => [ { heading => 'a', html => '<p>b</p>' } ] })->{response}, qr/Preview: new page/, 'admin: page tool allowed');
    like(reply($adm, { tool => 'create_newsletter_draft', publication => 1, title => 'X', intro_html => '<p>a</p>' })->{response}, qr/Preview: newsletter draft/, 'admin: newsletter tool allowed');
    # a developer who is also an editor on this site is fine
    my $both = env(roles => { CSC => ['developer', 'editor'] });
    like(reply($both, { tool => 'create_page', title => 'Both', sections => [ { heading => 'a', html => '<p>b</p>' } ] })->{response}, qr/Preview: new page/, 'developer+editor: allowed through the editor role');

    # a non-helper agent never runs actions, even with the right role
    my $ed = env();
    my $na = reply($ed, { tool => 'create_page', title => 'X', sections => [ { heading => 'a', html => '<p>b</p>' } ] }, agent => 'general');
    like($na->{response}, qr/COMSERV_ACTION/, 'other agents: reply passed through untouched (no action handling)');
    ok(!$ed->session->{ai_editor_pending}, '... and no pending action');
}

# =========================================================  other site
{
    my $c = env();
    my $r = reply($c, { tool => 'create_page', site => 'Shanta', title => 'X', sections => [ { heading => 'a', html => '<p>b</p>' } ] });
    like($r->{response}, qr/only work on the site you're on now \(CSC\)/, 'asking for another site is refused');
    ok(!$c->session->{ai_editor_pending}, '... no pending action');
    my $r2 = reply($c, { tool => 'create_newsletter_draft', sitename => 'Shanta', publication => 2, intro_html => '<p>a</p>' });
    like($r2->{response}, qr/only work on the site you're on now/, 'newsletter tool: another site refused');

    # preview made on CSC, then the user switches site before confirming
    reply($c, { tool => 'create_page', title => 'Switch test', sections => [ { heading => 'a', html => '<p>b</p>' } ] });
    $c->stash->{SiteName} = 'Shanta'; $c->session->{SiteName} = 'Shanta';
    my $x = $T->try_chat_confirm($c, prompt => 'ok');
    like($x->{response}, qr/for another site \(CSC\)/, 'confirm on a different site is refused');
    is(created($c), 0, '... nothing created');

    # role removed between preview and OK
    my $c2 = env();
    reply($c2, { tool => 'create_page', title => 'Revoked', sections => [ { heading => 'a', html => '<p>b</p>' } ] });
    $c2->{roles_by_site}{CSC} = ['member'];
    my $y = $T->try_chat_confirm($c2, prompt => 'ok');
    like($y->{response}, qr/no longer have the role/, 'role revoked before OK: refused');
    is(created($c2), 0, '... nothing created');

    # a preview cannot be used by another login
    my $c3 = env();
    reply($c3, { tool => 'create_page', title => 'Owner', sections => [ { heading => 'a', html => '<p>b</p>' } ] });
    $c3->session->{user_id} = 999;
    my $z = $T->try_chat_confirm($c3, prompt => 'ok');
    like($z->{response}, qr/different login/, 'another user cannot confirm it');
    is(created($c3), 0, '... nothing created');

    # expiry
    my $c4 = env();
    reply($c4, { tool => 'create_page', title => 'Old', sections => [ { heading => 'a', html => '<p>b</p>' } ] });
    $c4->session->{ai_editor_pending}{created} = time - 4000;
    ok(!$T->try_chat_confirm($c4, prompt => 'ok'), 'an expired preview is ignored');
    is(created($c4), 0, '... nothing created');
}

# =========================================================  missing info
{
    my $c = env();
    like(reply($c, { tool => 'create_page', sections => [ { heading => 'a', html => '<p>b</p>' } ] })->{response}, qr/need a page title/, 'page: missing title is asked for');
    like(reply($c, { tool => 'create_page', title => 'T' })->{response}, qr/need some content/, 'page: missing content is asked for');
    ok(!$c->session->{ai_editor_pending}, 'no pending action when information is missing');
    like(reply($c, { tool => 'create_newsletter_draft', publication => 1 })->{response}, qr/need some content/, 'newsletter: missing content is asked for');
    like(reply($c, { tool => 'create_newsletter_draft', publication => 'Nope', intro_html => '<p>a</p>' })->{response}, qr/couldn't find a newsletter called 'Nope'/, 'newsletter: unknown newsletter is asked about');
    like(reply($c, { tool => 'create_newsletter_draft', intro_html => '<p>a</p>' })->{response}, qr/Which newsletter is this issue for\?/, 'newsletter: asks which one when the site has more than one pick');
    my $bad = $T->process_reply($c, agent_id => $ID, response => "ok [[COMSERV_ACTION]]{not json[[/COMSERV_ACTION]]");
    like($bad->{response}, qr/couldn't read my own request/, 'bad JSON: nothing created, user told');
    is(created($c), 0, '... nothing created');
    my $half = $T->process_reply($c, agent_id => $ID, response => "text [[COMSERV_ACTION]]{\"tool\":\"create_page\"");
    unlike($half->{response}, qr/COMSERV_ACTION|"tool"/, 'a half block never reaches the user');
    like($half->{response}, qr/cut off.*nothing was created/s, '... and the user is told it was cut off');
    is(created($c), 0, '... nothing created');
}

# =========================================================  newsletter draft
{
    my $c = env();
    my $r = reply($c, { tool => 'create_newsletter_draft', publication => 'CSC Hosting News', title => 'December update',
        description => 'What is new', intro_html => '<p>Hello <b onclick="x()">there</b>!</p>',
        sections => [ { heading => 'Daily plan', html => '<p>It is faster.</p>' } ] });
    like($r->{response}, qr/Preview: newsletter draft \(not sent\)/, 'newsletter preview shown');
    like($r->{response}, qr/NOT SENT to anyone/, 'preview says it is not sent');
    like($r->{response}, qr/Newsletter: CSC Hosting News/, 'preview names the newsletter');
    is(created($c), 0, 'nothing created before OK');
    my $ok = $T->try_chat_confirm($c, prompt => 'go ahead');
    is(created($c), 1, 'one issue created after OK');
    my ($p) = @{ $c->db->{_created} };
    is($p->{page_type}, 'newsletter', 'created as a newsletter issue');
    is($p->{status}, 'draft', 'status is draft (not published)');
    is($p->{roles}, 'editor,admin', 'issue draft readable only by editors and admins');
    is($p->{sitename}, 'CSC', 'on the current site');
    is($p->{title}, 'December update', 'subject kept');
    unlike($p->{body}, qr/onclick/, 'event handlers stripped');
    like($p->{keywords}, qr/"nl_pub_id":"?1"?[,}]/, 'issue is linked to its newsletter');
    like($ok->{response}, qr{\(/mail/newsletter/edit/[a-z0-9\-]+\)}, 'reply links to the newsletter edit screen');
    like($ok->{response}, qr/has NOT been sent/, 'reply says it has not been sent');
    is(scalar(@SEND_CALLS), 0, 'no send / edit / list-recipient code was called');
    like(join("\n", @LOG), qr/confirmed tool=create_newsletter_draft user=ed site=CSC/, 'logged who/what/site');

    # a model asking for anything beyond a draft: refused by name, nothing pending
    for my $tool (qw(send_newsletter schedule_newsletter send_test_email publish_newsletter send_to_subscribers create_newsletter_draft_and_send test_send update_page delete_page)) {
        my $c2 = env();
        my $x = reply($c2, { tool => $tool, publication => 1, title => 'T', intro_html => '<p>a</p>', send_now => 1, status => 'published' });
        like($x->{response}, qr/can't do that from chat/, "tool '$tool' is refused");
        ok(!$c2->session->{ai_editor_pending}, "... '$tool' leaves nothing pending");
        is(created($c2), 0, "... '$tool' creates nothing");
    }
    # extra send / publish fields on the real tool are ignored: still a draft, still unsent
    my $c3 = env();
    reply($c3, { tool => 'create_newsletter_draft', publication => 1, title => 'Extras', intro_html => '<p>a</p>',
        send => 1, send_now => 1, schedule => '2026-12-25', publish => 1, status => 'published', test_email => 'x@example.com', roles => 'public' });
    $T->try_chat_confirm($c3, prompt => 'ok');
    my ($e) = @{ $c3->db->{_created} };
    is($e->{status}, 'draft', 'send/publish/status fields are ignored: still a draft');
    is($e->{roles}, 'editor,admin', 'roles field is ignored: still editors and admins only');
    is(scalar(@SEND_CALLS), 0, 'still no send path called');

    # the module has no way to send
    my $src = do { open my $f, '<', $INC{'Comserv/Model/AI2/EditorTools.pm'} or die; local $/; <$f> };
    $src =~ s/^#.*$//mg;
    my @hits = grep { $src =~ /$_/ } (qr/->send\b/, qr/_do_send/, qr/sendmail/i, qr/MailingListCampaign/, qr/Net::SMTP/, qr/->controller\(\s*'Mail'/, qr/Email::/);
    is(scalar(@hits), 0, 'EditorTools source contains no send/schedule/mail code path');
}

# =========================================================  feature guides
{
    my $c = env();
    my $nl = $c->controller('Newsletter');
    my @direct = $nl->_fetch_feature_guide_pages($c, 'CSC', '2026-12-01');
    is(scalar @direct, 2, '_fetch_feature_guide_pages returns the 2 active/published guide pages (draft one excluded)');
    my @listed = $T->list_feature_guides($c);
    my @page_guides = grep { $_->{source} eq 'page' } @listed;
    is_deeply([ sort map { $_->{id} } @page_guides ], [ sort map { $_->{id} } @direct ], 'tool list matches _fetch_feature_guide_pages (ids)');
    is_deeply([ sort map { $_->{title} } @page_guides ], [ sort map { $_->{title} } @direct ], '... and titles');
    is_deeply([ sort map { $_->{html_fragment} } @page_guides ], [ sort map { $_->{html_fragment} } @direct ], '... and the include text');

    my $r = reply($c, { tool => 'list_feature_guides' });
    like($r->{response}, qr/Feature guides you can include:/, 'the chat shows a list');
    like($r->{response}, qr/^1\. /m, '... numbered');
    like($r->{response}, qr/\[id: page:12\]/, '... with ids');
    unlike($r->{response}, qr/Unfinished guide/, 'draft guide is not offered');
    is(created($c), 0, 'listing creates nothing');
    ok(!$c->session->{ai_editor_pending}, '... and leaves nothing pending');
    my $order = $c->session->{ai_editor_guides};
    is_deeply($order, [ map { $_->{id} } @listed ], 'the offered order is remembered for "include 1 and 2"');

    # include by id
    my $p = reply($c, { tool => 'create_newsletter_draft', publication => 1, title => 'With guides', intro_html => '<p>Hi</p>', guides => ['page:11', 'page:12'] });
    like($p->{response}, qr/Feature guides included: Daily planning \[page:11\]; Newsletters archive \[page:12\]/, 'preview lists the chosen guides');
    $T->try_chat_confirm($c, prompt => 'ok');
    my ($d) = @{ $c->db->{_created} };
    like($d->{body}, qr{<h2>Daily planning</h2><p>Open <a href="/planning/daily">Daily Plan</a>}, 'guide text is added to the draft body');
    like($d->{body}, qr{<h2>Newsletters archive</h2>}, '... both guides');
    like($d->{body}, qr{<p>Hi</p>}, '... after the intro');

    # include by number from the last list
    my $c2 = env();
    reply($c2, { tool => 'list_feature_guides' });
    my $first = $c2->session->{ai_editor_guides}[0];
    my $p2 = reply($c2, { tool => 'create_newsletter_draft', publication => 1, intro_html => '<p>Hi</p>', guides => [1] });
    like($p2->{response}, qr/\Q[$first]\E/, 'a list number maps to the guide that was offered');

    # unknown guide id
    my $c3 = env();
    my $u = reply($c3, { tool => 'create_newsletter_draft', publication => 1, intro_html => '<p>Hi</p>', guides => ['page:999', 'doc:nope'] });
    like($u->{response}, qr/don't recognise these feature guides/, 'unknown guide ids are refused');
    ok(!$c3->session->{ai_editor_pending}, '... nothing pending');
    my $draft_guide = reply($c3, { tool => 'create_newsletter_draft', publication => 1, intro_html => '<p>Hi</p>', guides => ['page:13'] });
    like($draft_guide->{response}, qr/don't recognise/, 'an unpublished guide cannot be included');

    # no guides on this site
    my $empty = env(); $empty->db->{Page} = [ grep { $_->{page_type} ne 'feature_guide' } @{ $empty->db->{Page} } ];
    like(reply($empty, { tool => 'list_feature_guides' })->{response}, qr/no feature guides available/, 'empty list is explained');
}

# =========================================================  per-site publications
{
    my $c = env(site => 'Shanta');
    my $r = reply($c, { tool => 'create_newsletter_draft', publication => 'CSC Hosting News', intro_html => '<p>a</p>' });
    like($r->{response}, qr/couldn't find a newsletter called/, "another site's newsletter cannot be used");
    my $ok = reply($c, { tool => 'create_newsletter_draft', intro_html => '<p>a</p>', title => 'Mine' });
    like($ok->{response}, qr/Newsletter: Shanta Site News/, "the site's own newsletter is picked when it is the only one");
    $T->try_chat_confirm($c, prompt => 'ok');
    is($c->db->{_created}[0]{sitename}, 'Shanta', 'issue created on the current site');
    like($T->context_block($c), qr/id 2 = Shanta Site News/, 'model context lists only this site\'s newsletters');
    unlike($T->context_block($c), qr/CSC Hosting News/, '... not other sites\'');
}

# =========================================================  Chat.pm wiring
{
    require Comserv::Model::AI2::Chat;
    my $c = env();
    reply($c, { tool => 'create_page', title => 'Via chat', sections => [ { heading => 'a', html => '<p>b</p>' } ] });
    my $res = Comserv::Model::AI2::Chat->new->process($c, prompt => 'OK', agent_id => $ID);
    ok($res->{success}, 'Chat::process handles the confirm turn');
    is($res->{provider}, 'ai2-editor-tools', '... without calling any model');
    is($res->{editor_tool_action}{status}, 'created', '... and reports the action');
    is(created($c), 1, 'page created through Chat::process');
}

done_testing;
