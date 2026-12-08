#!/usr/bin/env perl
# AF-11 (todo #2977; Shanta Dec 7: "only editors and admin"): who sees the "Page & newsletter helper" agent, and that the
# AI Editor stays developer/admin only. Roles are per SiteName.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib";
use JSON qw(decode_json encode_json);

use Comserv::Util::Logging;
{ no warnings 'redefine'; *Comserv::Util::Logging::log_with_details = sub { 1 }; }

eval { require Comserv::Util::ModelCatalog; require Comserv::Controller::AI2; require FakeEditorEnv; 1 }
    or plan skip_all => "failed to load: $@";
my $MC = 'Comserv::Util::ModelCatalog';
my $ID = 'page_newsletter_helper';
FakeEditorEnv::install_lookup();

sub who {
    my (%a) = @_;
    return FakeEditorEnv::ctx(%a);
}
sub agents_for { my ($c) = @_; return $MC->agents_for_role($c)->{agents} }

# ---- agent definition in the private config
my $path = $MC->agents_file_path(who());
my $cfg = JSON->new->decode(do { open my $f, '<:encoding(UTF-8)', $path or die; local $/; <$f> });
my $def = $cfg->{agents}{$ID};
ok($def, 'agents.json has the page_newsletter_helper agent');
is($def->{min_role}, 'editor', 'min_role is editor');
ok(!$def->{public_access}, 'not public');
ok(!$def->{editor_only} && !$def->{local_only}, 'not an AI-Editor-only or workstation-only agent');
like($def->{system_prompt}, qr/NEVER send a newsletter/i, 'prompt says it never sends');
like($def->{system_prompt}, qr/PREVIEW/, 'prompt requires a preview');
like($def->{system_prompt}, qr/\[\[COMSERV_ACTION\]\]/, 'prompt names the action block');
like($def->{system_prompt}, qr/ONLY when key information is missing/i, 'prompt asks only when info is missing');

# ---- visibility by role, for the current site
my $guest  = who(guest => 1, site => 'CSC');
my $member = who(site => 'CSC', roles => { CSC => ['member'] }, session_roles => ['member']);
my $normal = who(site => 'CSC', roles => { CSC => ['normal'] }, session_roles => ['normal']);
my $editor = who(site => 'CSC', roles => { CSC => ['editor'] }, session_roles => ['editor']);
my $admin  = who(site => 'CSC', roles => { CSC => ['admin'] },  session_roles => ['admin']);
my $dev    = who(site => 'CSC', roles => { CSC => ['developer'] }, session_roles => ['developer']);

ok(!agents_for($guest)->{$ID},  'guest does not see the helper');
ok(!agents_for($member)->{$ID}, 'member does not see the helper');
ok(!agents_for($normal)->{$ID}, 'normal user does not see the helper');
ok( agents_for($editor)->{$ID}, 'editor sees the helper');
ok( agents_for($admin)->{$ID},  'admin sees the helper');
ok(!agents_for($dev)->{$ID},    'developer-only user does NOT see the helper');
my $dev_ed = who(site => 'CSC', roles => { CSC => ['developer', 'editor'] }, session_roles => ['developer']);
ok( agents_for($dev_ed)->{$ID}, 'a developer who is also an editor on this site sees it');
ok(!$MC->agent_allowed($dev, $ID), 'developer-only cannot use the helper (server)');

ok(!$MC->agent_allowed($guest, $ID),  'guest cannot use the helper (server)');
ok(!$MC->agent_allowed($member, $ID), 'member cannot use the helper (server)');
ok( $MC->agent_allowed($editor, $ID), 'editor can use the helper (server)');
ok( $MC->agent_allowed($admin, $ID), 'admin can use the helper (server)');

# editors never receive the prompt text
my $e = agents_for($editor)->{$ID};
ok(!exists $e->{system_prompt} && !exists $e->{directives}, 'editor list carries no system prompt or directives');
unlike(encode_json($e), qr{/admin|/ai2/}i, 'editor entry names no admin or AI-editor URL');
my $a = agents_for($admin)->{$ID};
ok($a->{system_prompt}, 'admin list keeps the prompt (same as other agents)');

# editor still does not get developer agents
my $ea = agents_for($editor);
ok(!$ea->{coding} && !$ea->{programming} && !$ea->{planning}, 'editor gets no coding/programming/planning agent');

# ---- per site: roles differ by SiteName
my $multi = who(site => 'CSC', roles => { CSC => ['member'], Shanta => ['editor'] }, session_roles => ['member']);
ok(!agents_for($multi)->{$ID}, 'editor on another site only: no helper on CSC');
$multi->{stash}{SiteName} = 'Shanta'; $multi->{session}{SiteName} = 'Shanta';
ok( agents_for($multi)->{$ID}, 'same user on the site where they are editor: helper visible');
$multi->{stash}{SiteName} = 'Unknown';
ok(!agents_for($multi)->{$ID}, 'a site with no role: no helper');

# session roles alone never grant it (login merges the login site only)
my $stale = who(site => 'CSC', roles => { CSC => ['member'] }, session_roles => ['editor', 'admin']);
ok(!$MC->agent_allowed($stale, $ID), 'session roles do not grant the helper; the database roles for this site decide');

# a failed role lookup fails closed
{
    no warnings 'once';
    local $Comserv::Util::AI::EditorAccess::ROLE_LOOKUP = sub { die "db down\n" };
    ok(!$MC->agent_allowed($editor, $ID), 'role lookup failure: no helper');
}

# ---- the AI Editor is still developer/admin only (Shanta's rule)
{
    package ReqC;
    sub new { my ($c, $roles, $user) = @_; bless { session => { username => $user, roles => $roles }, res => ReqC::Res->new }, $c }
    sub session { $_[0]{session} } sub res { $_[0]{res} }
    package ReqC::Res;
    sub new { bless { status => 200 }, shift }
    sub status { $_[0]{status} = $_[1] if @_ > 1; $_[0]{status} }
    sub content_type {} sub body { $_[0]{body} = $_[1] if @_ > 1; $_[0]{body} }
}
my $ai2 = bless { logging => Comserv::Util::Logging->instance }, 'Comserv::Controller::AI2';
my %ed = (editor => 0, member => 0, user => 0, developer => 1, admin => 1);
for my $role (sort keys %ed) {
    my $rc = ReqC->new([$role], 'someone');
    is($ai2->_ai2_require_editor_role($rc) ? 1 : 0, $ed{$role}, "AI Editor access for role '$role' is " . ($ed{$role} ? 'allowed' : 'refused'));
}
my $rc = ReqC->new(['editor', 'member'], 'someone');
ok(!$ai2->_ai2_require_editor_role($rc), 'editor+member together still refused for the AI Editor');
is($rc->res->status, 403, '... with 403');
ok(!$MC->agent_allowed($editor, 'programming') && !$MC->agent_allowed($editor, 'coding'),
    'editor cannot use the programming/coding agents either');

done_testing;
