package Comserv::Model::Schema::Ency::Result::CommitGateEvent;
use base 'DBIx::Class::Core';
use warnings FATAL => 'all';

# One row per commit ATTEMPT in the /admin/git dashboard, written by
# Comserv::Util::CommitGate->record (called from Controller::Admin::Git).
#
# WHY THIS TABLE EXISTS: the commit cycle cost real time that the agent used to
# guess afterwards (2026-12-12: a blocked cycle took ~40 minutes and the ledger
# recorded 1). The two code paths that own the clock -- suggest_message (AI
# draft) and op=commit (review + commit) -- stamp their own elapsed seconds and
# write them here, so the work log bills measured time instead of an estimate.
# The same rows are the evidence a weekly cron uses to see which reviewer
# findings recur and to sharpen the prevention skill (todo 3018).
#
# NOTE ON CREATION: this file is the source of truth; the TABLE is created by an
# admin via in-app schema-compare (/admin/schema_compare -> "Result files
# without tables" -> CommitGateEvent -> Create Table). No hand-written DDL.
# Seconds are integers; created_at is UTC.

__PACKAGE__->table('commit_gate_event');

__PACKAGE__->add_columns(
    id => {
        data_type         => 'integer',
        is_auto_increment => 1,
        is_nullable       => 0,
    },
    cycle_id => {
        data_type     => 'varchar',
        size          => 40,
        is_nullable   => 0,
        documentation => 'One id per commit cycle: from the first message draft until a commit succeeds',
    },
    attempt => {
        data_type     => 'integer',
        is_nullable   => 0,
        default_value => 1,
        documentation => '1 = first click on this cycle, 2+ = after fixing reviewer findings',
    },
    created_at => {
        data_type     => 'datetime',
        is_nullable   => 1,
        documentation => 'UTC, set by the writer (Comserv::Util::AppTime->now_utc)',
    },
    sitename => {
        data_type   => 'varchar',
        size        => 40,
        is_nullable => 1,
    },
    username => {
        data_type   => 'varchar',
        size        => 60,
        is_nullable => 1,
    },
    branch => {
        data_type   => 'varchar',
        size        => 120,
        is_nullable => 1,
    },
    checkout => {
        data_type     => 'varchar',
        size          => 255,
        is_nullable   => 1,
        documentation => 'Which worktree/checkout the commit ran in',
    },
    todo_record_id => {
        data_type     => 'integer',
        is_nullable   => 1,
        documentation => 'Ledger todo that receives the measured minutes and the finding lines',
    },
    log_id => {
        data_type     => 'integer',
        is_nullable   => 1,
        documentation => 'log row created for the cycle when the commit succeeded',
    },
    msg_secs => {
        data_type     => 'integer',
        is_nullable   => 0,
        default_value => 0,
        documentation => 'AI commit-message generation (suggest_message)',
    },
    review_secs => {
        data_type     => 'integer',
        is_nullable   => 0,
        default_value => 0,
        documentation => 'AI reviewer call inside _dashboard_commit_gate',
    },
    commit_secs => {
        data_type     => 'integer',
        is_nullable   => 0,
        default_value => 0,
        documentation => 'git commit itself',
    },
    fix_secs => {
        data_type     => 'integer',
        is_nullable   => 0,
        default_value => 0,
        documentation => 'Wall gap before this attempt (the AI/human fix round), capped at 120 min',
    },
    total_secs => {
        data_type     => 'integer',
        is_nullable   => 0,
        default_value => 0,
        documentation => 'msg + review + commit + fix for this attempt',
    },
    blocked => {
        data_type     => 'tinyint',
        size          => 1,
        is_nullable   => 0,
        default_value => 0,
        documentation => '1 = the reviewer stopped the commit',
    },
    resolved => {
        data_type     => 'tinyint',
        size          => 1,
        is_nullable   => 0,
        default_value => 0,
        documentation => '1 = this attempt is the one that committed',
    },
    finding_count => {
        data_type     => 'integer',
        is_nullable   => 0,
        default_value => 0,
    },
    worst_severity => {
        data_type   => 'varchar',
        size        => 10,
        is_nullable => 1,
        documentation => 'high / medium / low / note',
    },
    classes => {
        data_type     => 'varchar',
        size          => 255,
        is_nullable   => 1,
        documentation => 'Comma list of Comserv::Util::CommitGate classes seen in this attempt',
    },
    findings_json => {
        data_type     => 'text',
        is_nullable   => 1,
        documentation => 'The findings verbatim: [{severity,file,line,issue,class}]',
    },
    actor => {
        data_type   => 'varchar',
        size        => 60,
        is_nullable => 1,
        documentation => 'Who fixed it when the attempt carried a fix report',
    },
    fix_report => {
        data_type     => 'text',
        is_nullable   => 1,
        documentation => 'What the AI says it changed, from POST /api/commit_gate/fix_report',
    },
);

__PACKAGE__->set_primary_key('id');
# This DBIx::Class build has NO add_index (same as RolePermission.pm), so the
# cycle_id lookup is unindexed. The table stays small (one row per commit
# attempt) and the cron filters by created_at with a row limit.

1;
