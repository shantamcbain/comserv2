#!/usr/bin/env perl
# todo #2924 (E3): the editor prompts must tell the model to label every code
# block with its file path, because the editor routes each block by that label.
use strict; use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

require Comserv::Model::AI2::CodeRead;
my $rule = Comserv::Model::AI2::CodeRead::block_label_rule();
like($rule, qr/LABEL EVERY CODE BLOCK/, 'rule says to label every block');
like($rule, qr/fence line/, 'rule shows the fence-line form');
like($rule, qr/File: /, 'rule shows the "File:" line form');
like($rule, qr/COMPLETE new contents/, 'rule asks for whole-file contents for a new/small file');
# E4b: existing files are edited with SEARCH/REPLACE hunks
like($rule, qr/EXISTING FILE/, 'E4b: rule covers editing an existing file');
like($rule, qr/<<<<<<< SEARCH.*=======.*>>>>>>> REPLACE/s, 'E4b: rule shows the SEARCH/REPLACE marker form');
like($rule, qr/NEW file/, 'E4b: rule keeps whole-file output for NEW files');
like($rule, qr/under about 150 lines/, 'E4b: rule keeps whole-file output for small files');
like($rule, qr/Never use '\.\.\.'/, 'E4b: rule still forbids "..." elision');

my $contract = Comserv::Model::AI2::CodeRead->editor_contract;
like($contract, qr/LABEL EVERY CODE BLOCK/, 'editor_contract carries the rule');
like($contract, qr/Never disable TLS/, 'E7: editor_contract carries the never-disable-TLS line');
like(Comserv::Model::AI2::CodeRead::tls_rule(), qr/verify_hostname => 0.*curl -k/s, 'E7: tls_rule names the common ways to turn TLS checks off');
unlike($contract, qr/in one fenced code block so Approve can apply/, 'old "one fenced block" wording is gone');

open my $fh, '<', "$FindBin::Bin/../lib/Comserv/Model/AI2/Chat.pm" or die $!;
my $src = do { local $/; <$fh> };
for my $agent (qw(code programming)) {
    my ($line) = $src =~ /^\s*\Q$agent\E\s*=>\s*"(.*)",\s*$/m;
    ok(defined $line, "found the $agent agent prompt");
    like($line // '', qr/LABEL EVERY CODE BLOCK/, "$agent agent prompt carries the rule");
    like($line // '', qr/Never disable TLS/, "E7: $agent agent prompt carries the never-disable-TLS line");
    like($line // '', qr/<<<<<<< SEARCH.*>>>>>>> REPLACE/s, "E4b: $agent agent prompt asks for SEARCH/REPLACE hunks on existing files");
    like($line // '', qr/NEW file, or an existing file under about 150 lines/, "E4b: $agent agent prompt keeps whole-file output for new/small files");
}
done_testing;
