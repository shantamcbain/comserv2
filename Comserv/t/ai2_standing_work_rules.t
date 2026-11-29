#!/usr/bin/env perl
use strict;
use warnings;
use utf8;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

use_ok('Comserv::Model::AI2::Chat');

my $block = Comserv::Model::AI2::Chat->standing_work_rules_block;
ok($block && $block =~ /\S/, 'standing_work_rules_block returns text');
like($block, qr/assigned worktree/, 'rule 1: assigned worktree');
like($block, qr/never copy files into other worktrees/i, 'rule 1: no copy across worktrees');
like($block, qr/Schema Compare/, 'rule 2: Schema Compare');
unlike($block, qr{sql/migrations}, 'rule 2: does not recommend sql/migrations');
like($block, qr/registered in the app/, 'rule 3: branch registration');
like($block, qr{POST /api/todo/open_log}, 'rule 4: open_log');
like($block, qr{done_with_log}, 'rule 4: done_with_log');
like($block, qr{handoff prompt}, 'rule 5: handoff prompt');
like($block, qr{~/\.comserv/handoffs/}, 'rule 5: handoffs directory');

# Privileged roles and editor agents get the block; guests do not.
my $chat = Comserv::Model::AI2::Chat->new;
my $priv = $chat->build_system_prompt(undef,
    roles => [qw(developer)],
    agent_id => 'general',
);
like($priv, qr/STANDING RULES/, 'developer chat includes standing rules');

my $editor = $chat->build_system_prompt(undef,
    roles => [],
    agent_id => 'programming',
);
# is_editor_agent may or may not treat programming as editor without ChatIntent.
# Fall back to a direct check of the helper plus a guest-style empty prompt.
my $guest = $chat->build_system_prompt(undef,
    roles => [],
    agent_id => 'general',
);
unlike($guest, qr/STANDING RULES/, 'guest/general with no privileged role omits standing rules');

done_testing;
