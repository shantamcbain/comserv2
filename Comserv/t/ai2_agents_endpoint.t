#!/usr/bin/env perl
# AF-10 round 2: GET /ai2/agents is role-filtered; agents.json is private.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Spec;
use JSON qw(decode_json encode_json);

use Comserv::Util::Logging;
{
    no warnings 'redefine';
    *Comserv::Util::Logging::log_with_details = sub { 1 };
}

eval { require Comserv::Util::ModelCatalog; require Comserv::Controller::AI2; 1 }
    or plan skip_all => "failed to load: $@";

{
    package FakeReq;
    sub new { my ($c, %a) = @_; bless { %a }, $c }
    sub method { 'GET' } sub content_type { 'application/json' }
    sub content { '' } sub body { '' } sub params { {} } sub param { }
    sub header { } sub address { '203.0.113.9' } sub env { { REMOTE_ADDR => '203.0.113.9' } }
    package FakeRes;
    sub new { bless { status => 200, body => '', headers => {} }, shift }
    sub status { $_[0]{status} = $_[1] if @_ > 1; $_[0]{status} }
    sub body { $_[0]{body} = $_[1] if @_ > 1; $_[0]{body} }
    sub content_type { 1 }
    sub header {
        my ($self, $name, $value) = @_;
        return unless defined $name;
        if (@_ > 2) {
            $self->{headers}{lc $name} = $value;
            return $value;
        }
        return $self->{headers}{lc $name};
    }
    package FakeC;
    sub new { my ($c, %a) = @_; bless { session => $a{session} || {}, req => FakeReq->new, res => FakeRes->new, stash => {} }, $c }
    sub req { $_[0]{req} } sub request { $_[0]{req} } sub res { $_[0]{res} } sub response { $_[0]{res} }
    sub session { $_[0]{session} } sub stash { $_[0]{stash} }
    sub path_to { shift; File::Spec->catfile($FindBin::Bin, '..', @_) }
    sub model { die "no model\n" }
}

my $ctrl = bless { logging => Comserv::Util::Logging->instance }, 'Comserv::Controller::AI2';

sub agents {
    my ($session) = @_;
    my $c = FakeC->new(session => $session || {});
    $ctrl->agents($c);
    my $body = $c->res->body;
    $body = '{}' unless defined $body && length $body;
    my $data = eval { decode_json($body) };
    $data = {} if $@ || ref($data) ne 'HASH';
    return $data, $c->res->status, $body, $c;
}

# The private file is in place; the public static copy is gone.
my $private = File::Spec->catfile($FindBin::Bin, '..', 'config', 'agents.json');
my $public  = File::Spec->catfile($FindBin::Bin, '..', 'root', 'static', 'config', 'agents.json');
ok(-f $private, 'agents.json lives in config/ (private)');
ok(!-f $public, 'agents.json is no longer under root/static/config');
is(Comserv::Util::ModelCatalog->agents_file_path(FakeC->new()), $private,
    'ModelCatalog resolves the private path');

# Guest
my ($g, $gst, $graw) = agents({});
ok($g->{success}, 'guest: success');
ok($g->{agents}{general}, 'guest: general present');
ok($g->{agents}{helpdesk}, 'guest: helpdesk present');
ok(!$g->{agents}{coding}, 'guest: no coding agent');
ok(!$g->{agents}{programming}, 'guest: no programming agent');
ok(!$g->{agents}{planning}, 'guest: no planning agent');
ok(!$g->{agents}{template_editor}, 'guest: no template editor');
ok(!$g->{agents}{ency}, 'guest: no ency (member-only)');
for my $id (keys %{ $g->{agents} || {} }) {
    my $agent = $g->{agents}{$id};
    ok(!exists $agent->{system_prompt}, "guest: $id has no system_prompt");
    ok(!exists $agent->{directives}, "guest: $id has no directives");
    my $blob = encode_json($agent);
    unlike($blob, qr{/admin|/ai2/|/schema_compare}i, "guest: $id has no staff URL");
}
unlike($graw, qr{/admin/git|/ai2/editor|STANDING RULES}i, 'guest body has no staff paths or standing rules');

# Member / normal user
my ($m) = agents({ username => 'bob', user_id => 50, roles => ['user'] });
ok($m->{agents}{ency}, 'member: ency present');
ok(!$m->{agents}{coding}, 'member: no coding agent');
ok(!$m->{agents}{planning}, 'member: no planning agent');
for my $id (keys %{ $m->{agents} || {} }) {
    ok(!exists $m->{agents}{$id}{system_prompt}, "member: $id has no system_prompt");
    ok(!exists $m->{agents}{$id}{directives}, "member: $id has no directives");
    unlike(encode_json($m->{agents}{$id}), qr{/admin}i, "member: $id has no /admin URL");
}

# Admin gets the full list, including prompts
my ($admin) = agents({ username => 'shanta', user_id => 1, roles => ['admin'] });
ok($admin->{agents}{coding}, 'admin: coding present');
ok($admin->{agents}{programming}, 'admin: programming present');
ok($admin->{agents}{planning}, 'admin: planning present');
ok($admin->{agents}{general} && $admin->{agents}{helpdesk}, 'admin: public agents still present');
ok($admin->{agents}{coding}{system_prompt}, 'admin: coding prompt is included');
like($admin->{agents}{coding}{system_prompt}, qr/STANDING RULES/, 'admin: standing rules still in the coding prompt');
ok($admin->{agents}{coding}{directives}, 'admin: coding directives kept');
my $admin_urls = encode_json($admin->{agents}{planning}{url_patterns} || []);
like($admin_urls, qr{/admin}, 'admin: planning keeps its admin URL patterns');

# Developer same as admin
my ($d) = agents({ username => 'dev', user_id => 3, roles => ['developer'] });
ok($d->{agents}{coding}{system_prompt}, 'developer: full list includes prompts');

# Server-side prompt loader (used by Chat.pm so the client need not send it)
my $prompt = Comserv::Util::ModelCatalog->agent_system_prompt(FakeC->new(), 'coding');
like($prompt, qr/STANDING RULES/, 'agent_system_prompt loads the coding prompt from the private file');
is(Comserv::Util::ModelCatalog->agent_system_prompt(FakeC->new(), 'no-such-agent'), '',
    'unknown agent prompt is empty');

# JS points at the new endpoint and no longer lists /admin in the public map
open my $fh, '<', "$FindBin::Bin/../root/static/js/local-chat.js" or die $!;
my $js = do { local $/; <$fh> }; close $fh;
like($js, qr{agentsConfig:\s*'/ai2/agents'}, 'local-chat.js loads /ai2/agents');
unlike($js, qr{/static/config/agents\.json}, 'local-chat.js does not fetch the old static path');
like($js, qr/fetch\(config\.apiEndpoints\.agentsConfig,\s*\{\s*cache:\s*'no-store'\s*\}\)/,
    'local-chat.js does not cache the role-filtered list');
like($js, qr/if \(\/\^\\\/\(admin\|ai2\|api\)\\b\/i\.test\(cleanPath\) && !isStaff\) return null/,
    'template map refuses staff paths for non-admins');
like($js, qr/if \(isStaff\) \{\s*map\['\/admin'\] = 'root\/admin\/index\.tt'/,
    'template map adds /admin only for staff');

my $hdr_c = FakeC->new(session => {});
$ctrl->agents($hdr_c);
is($hdr_c->res->header('Cache-Control'), 'private, no-store',
    'agent list response is not cacheable');

open my $appfh, '<', "$FindBin::Bin/../lib/Comserv.pm" or die $!;
my $app = do { local $/; <$appfh> }; close $appfh;
like($app, qr/around 'dispatch'[\s\S]{0,900}static\/config\/agents\\.json/,
    'dispatch guard refuses the old static agents.json path');

done_testing;
