use strict; use warnings; use Test::More;
use FindBin; use lib "$FindBin::Bin/../lib";
use Comserv::Util::PortlessHost;
my $N='Comserv::Util::PortlessHost';
sub env { my %e=(HTTP_HOST=>$_[0], SERVER_NAME=>'srv', SERVER_PORT=>5000, 'psgi.url_scheme'=>($_[1]||'http')); \%e }
my $e;
$e=env('computersystemconsulting.ca:5000'); $N->can('normalize_env')->($e);
is $e->{HTTP_HOST},'computersystemconsulting.ca','public :5000 stripped';
is $e->{SERVER_PORT},443,'direct (no edge header) public SERVER_PORT 443';
is $e->{'psgi.url_scheme'},'https','direct public host is forced https';
$e=env('computersystemconsulting.ca'); $N->can('normalize_env')->($e);
is $e->{HTTP_HOST},'computersystemconsulting.ca','portless unchanged';
is $e->{SERVER_PORT},443,'SERVER_PORT forced 443 (stops :5000 append)';
is $e->{'psgi.url_scheme'},'https','portless direct public host is forced https';
$e=env('computersystemconsulting.ca','https'); Comserv::Util::PortlessHost::normalize_env($e);
is $e->{SERVER_PORT},443,'https 443';
is $e->{'psgi.url_scheme'},'https','https stays https';
$e=env('dev.computersystemconsulting.ca:3001'); Comserv::Util::PortlessHost::normalize_env($e);
is $e->{HTTP_HOST},'dev.computersystemconsulting.ca:3001','dev keeps port'; is $e->{SERVER_PORT},5000,'dev SERVER_PORT untouched';
is $e->{'psgi.url_scheme'},'http','dev http left alone';
$e=env('dev.computersystemconsulting.ca'); Comserv::Util::PortlessHost::normalize_env($e); is $e->{SERVER_PORT},5000,'dev portless: SERVER_PORT untouched';
for my $h ('[::1]:5000','::1','[2001:db8::1]','localhost:3001','192.168.1.199:5000','workstation.local:5000','',undef,'a:b:c','host:99999999','evil.com:5000/../x','weird host:5000') {
  $e=env($h); my $ok=eval { Comserv::Util::PortlessHost::normalize_env($e); Comserv::Util::PortlessHost::normalize_host($h); 1 };
  ok $ok, 'no crash: '.(defined $h?$h:'undef');
}
$e=env('[::1]:5000'); Comserv::Util::PortlessHost::normalize_env($e); is $e->{HTTP_HOST},'[::1]:5000','ipv6 untouched';
$e=env('localhost:3001'); Comserv::Util::PortlessHost::normalize_env($e); is $e->{HTTP_HOST},'localhost:3001','localhost kept';
is $e->{'psgi.url_scheme'},'http','localhost scheme unchanged';
$e=env('192.168.1.199:5000'); Comserv::Util::PortlessHost::normalize_env($e); is $e->{HTTP_HOST},'192.168.1.199:5000','ip kept';
is Comserv::Util::PortlessHost::normalize_host('forager.example:5000'),'forager.example:5000','.example exempt (dev name)';
is Comserv::Util::PortlessHost::normalize_host('forager.ca:5000'),'forager.ca','other public site stripped';

# Android / Cloudflare case: public Host, scheme http (X-Forwarded-Proto was
# overwritten to http). A Location built the way Catalyst uri_for does must
# be https, even if the incoming header said http. A matching https header
# stays https. workstation.local stays http so local dev still works.
$e=env('shanta.weaverbeck.com');
$e->{HTTP_X_FORWARDED_PROTO}='http';
$e->{HTTP_CF_VISITOR}='{"scheme":"https"}';
Comserv::Util::PortlessHost::normalize_env($e);
my $location = $e->{'psgi.url_scheme'}.'://'.$e->{HTTP_HOST}.'/user/login';
is $location,'https://shanta.weaverbeck.com/user/login',
  'CF-Visitor https wins over X-Forwarded-Proto http on a public host';

$e=env('shanta.weaverbeck.com');
$e->{HTTP_X_FORWARDED_PROTO}='http';
Comserv::Util::PortlessHost::normalize_env($e);
$location = $e->{'psgi.url_scheme'}.'://'.$e->{HTTP_HOST}.'/user/login';
is $location,'https://shanta.weaverbeck.com/user/login',
  'public host with X-Forwarded-Proto http and no CF-Visitor is still https';

$e=env('shanta.weaverbeck.com','https');
$e->{HTTP_X_FORWARDED_PROTO}='https';
Comserv::Util::PortlessHost::normalize_env($e);
$location = $e->{'psgi.url_scheme'}.'://'.$e->{HTTP_HOST}.'/user/login';
is $location,'https://shanta.weaverbeck.com/user/login',
  'X-Forwarded-Proto https on a public host yields an https Location';

$e=env('workstation.local:3001');
$e->{HTTP_X_FORWARDED_PROTO}='https'; # spoofed; peer may be untrusted
Comserv::Util::PortlessHost::normalize_env($e);
is $e->{'psgi.url_scheme'},'http','spoofed X-Forwarded-Proto does not change a .local host';
is $e->{HTTP_HOST},'workstation.local:3001','local dev host and port kept';
$location = $e->{'psgi.url_scheme'}.'://'.$e->{HTTP_HOST}.'/user/login';
is $location,'http://workstation.local:3001/user/login','local http Location unchanged';

done_testing;
