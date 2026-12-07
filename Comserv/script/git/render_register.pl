#!/usr/bin/env perl
# Render the code-audit register JSON to a standalone HTML file.
#
# The register holds file:line exploit detail and lives outside every worktree
# (~/.comserv/codeguard/register/). The admin action Admin::CodeAudit serves the same
# template in-app; this script exists so the same page can be produced without a running
# server (a fresh checkout, a host where the app is not up, or right after an audit run).
#
#   perl script/git/render_register.pl \
#        --json ~/.comserv/codeguard/register/latest.json \
#        --out  ~/.comserv/codeguard/register/latest.html
#
# --template defaults to root/admin/code_audit/index.tt relative to the app dir.

use strict;
use warnings;
use FindBin;
use File::Spec;
use File::Path qw(make_path);
use Getopt::Long;
use JSON ();
use Template ();

my ($json, $out, $template, $app);
GetOptions(
    'json=s'     => \$json,
    'out=s'      => \$out,
    'template=s' => \$template,
    'app=s'      => \$app,
) or die "usage: $0 --json FILE --out FILE [--template FILE] [--app DIR]\n";

$app      ||= File::Spec->catdir($FindBin::Bin, File::Spec->updir, File::Spec->updir);
$template ||= 'admin/code_audit/index.tt';
$json     or die "--json is required\n";
$out      or die "--out is required\n";

# Keep $HOME-relative paths working when this is called from cron.
for ($json, $out, $template) {
    s{^~(?=/)}{$ENV{HOME}}e if defined && m{^~/};
}

open my $fh, '<', $json or die "cannot read $json: $!\n";
my $raw = do { local $/; <$fh> };
close $fh;

my $doc = eval { JSON->new->utf8->allow_nonref->decode($raw) };
die "invalid JSON in $json: $@" unless $doc;

my $tt = Template->new({
    INCLUDE_PATH => File::Spec->catdir($app, 'root'),
    ABSOLUTE     => 1,
    ENCODING     => 'utf-8',   # templates hold UTF-8 (arrows, check marks); decode on read
});

my $html = '';
$tt->process($template, {
    c              => { session => { debug_mode => 0, roles => ['admin'] } },
    register       => $doc,
    register_error => undef,
}, \$html) or die "template failed: " . $tt->error . "\n";

# Standalone: the in-app page inherits the application chrome, this copy cannot.
unless ($html =~ m{<html}i) {
    $html = "<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\">"
          . "<title>Weekly Code Audit Register</title>"
          . "<style>body{font-family:system-ui,sans-serif;margin:0;padding:1.5rem;"
          . "background:#12141a;color:#e6e6e6}:root{--primary-color:#7cc4ff;"
          . "--text-color:#e6e6e6;--muted-color:#9aa0a6;--border-color:#333a45;"
          . "--card-bg:#1a1d24;--fingerprint:0}</style></head><body>\n"
          . $html . "\n</body></html>\n";
}

my (undef, $dir) = File::Spec->splitpath($out);
make_path($dir) if length $dir && !-d $dir;

# The file carries exploit detail: create it 0600 and never widen an existing one.
if (!-e $out) {
    my $old = umask(0077);
    open my $ofh, '>:encoding(UTF-8)', $out or die "cannot write $out: $!\n";
    umask($old);
    print {$ofh} $html;
    close $ofh;
} else {
    open my $ofh, '>:encoding(UTF-8)', $out or die "cannot write $out: $!\n";
    print {$ofh} $html;
    close $ofh;
    chmod 0600, $out;
}

printf "rendered %s -> %s (%d bytes)\n", $json, $out, length $html;
