package Comserv::Util::CommitGate;
use strict;
use warnings;
use Exporter 'import';

our @EXPORT_OK = qw(
    classify classes_for worst_severity ledger_todo_id
    record tally append_ledger new_cycle_id
);

=head1 NAME

Comserv::Util::CommitGate - measure, classify and record a commit cycle.

=head1 WHY

The commit cycle in /admin/git costs real time: an AI drafts the message, an AI
reviewer reads the diff, findings come back, someone fixes them, the message is
drafted again and the commit finally runs. Until 2026-12-12 none of that was
measured, so the work log billed a guess (a ~40 minute blocked cycle was recorded
as 1 minute). Two code paths own the clock and now stamp it themselves:

  suggest_commit_message  -> msg_secs (+ a fresh cycle_id)
  op=commit               -> review_secs, commit_secs, and the fix gap

Each attempt is one commit_gate_event row. The findings on a blocked attempt are
classified here so the recurring classes are countable (todo 3018 is the ledger),
which is what turns "the reviewer keeps blocking us" into a specific rule.

Everything in this module is either pure (classify/tally) or degrades politely:
recording a failed event must never stop a commit.

=cut

# Ordered: first match wins. Keep each pattern tied to wording the reviewer
# actually emits, and keep the list short - a class that never fires is noise.
my @RULES = (
    [ 'STALE-GUARD',
      qr/abandoned|already_active|stale\s+(?:stamp|timing|clock|guard)|never\s+fire|always\s+sees/i ],
    [ 'SWALLOWED-ERROR',
      qr/silently\s+swallow|swallow\w*\s+(?:the\s+)?error|nothing\s+is\s+logged|error\s+is\s+ignored/i ],
    [ 'DEAD-BRANCH',
      qr/can\s+never\s+be\s+true|charAt|dead\s+(?:code|branch)|comparison\s+is\s+never|always\s+false/i ],
    [ 'SELECTOR-INJECT',
      qr/queryselector|attribute\s+selector|css\.escape/i ],
    [ 'LATE-YANK',
      qr/yank|started\s+scrolling|re-?run\s+(?:at|on)|timer.*\bapply\b|\bapply\(\)/i ],
    [ 'TEST-SIDE-EFFECT',
      qr/deletes?\s+every|only\s+the\s+(?:log_id|row)\s+it|against\s+a\s+test\s+db|production\s+db/i ],
    [ 'NOISE-DIFF',
      qr/stray\s+whitespace|unrelated\s+(?:noise|change)|whitespace\s+(?:edit|change|noise)/i ],
    [ 'MISPLACED-CODE',
      qr/inserted\s+between|describes\s+the\s+wrong|wrong\s+sub|misplaced/i ],
    [ 'ENC-CORRUPTION',
      qr/double-?encod|corrupt(?:ed)?\s+(?:utf|text|byte|encod)/i ],
    [ 'FALSE-POSITIVE',
      qr/mojibake|utf-?8|latin-?1|\xc3\xa2|\xe2\x80\xa6/i ],
    [ 'HOST-ASSUMPTION',
      qr/127\.0\.0\.1|localhost|loopback|hard-?cod\w*\s+(?:host|url|address)|private\s+(?:ip|network|address)/i ],
    [ 'SCHEMA-CASCADE',
      qr/cascade_delete|delete the parent/i ],
    [ 'RAW-SQL',
      qr/raw\s+sql|\.sql\b|mysql\s+client|hand-?written\s+(?:sql|ddl)/i ],
    [ 'CACHE-BUST',
      qr/\?v=|cache[- ]?bust|stale\s+(?:js|css|asset|file)/i ],
    [ 'TEMPLATE-ESCAPE',
      qr/\|\s*html|unescaped|unescaped output|xss|missing escaping|not escaped/i ],
    [ 'MISSING-GUARD',
      qr/csrf|cross-?site|same-?site|one-?click|precondition|inconsisten|\bguard\b/i ],
    [ 'DOC-OVERCLAIM',
      qr/allowlist|secure-?context|weaken|plain\s*http|microphone|overclaim|unproven|not warn/i ],
);

my %SEVERITY_RANK = (high => 3, medium => 2, low => 1, note => 0);

=head2 classify($text, $file)

Returns one of the class names above, or 'UNCLASSIFIED'. $file is accepted so a
future rule can key on the path (e.g. *.tt -> TEMPLATE-ESCAPE); it is unused
today on purpose: guessing from a path produced wrong classes in review.

=cut

sub classify {
    my ($text, $file) = @_;
    $text = '' unless defined $text;
    $text = "$text";
    for my $r (@RULES) {
        return $r->[0] if $text =~ $r->[1];
    }
    return 'UNCLASSIFIED';
}

=head2 classes_for(\@findings)

Takes the reviewer's finding hashes ({severity,file,line,issue|reason}) and
returns ({classes => [unique...], worst => 'high', list => \@annotated}).

=cut

sub classes_for {
    my ($findings) = @_;
    my (@classes, %seen, @annotated, $worst);
    for my $f (@{ $findings || [] }) {
        next unless ref $f eq 'HASH';
        my $text = $f->{issue} // $f->{reason} // $f->{message} // '';
        my $cls  = classify($text, $f->{file});
        push @classes, $cls unless $seen{$cls}++;
        my $sev = lc($f->{severity} // 'note');
        $sev = 'note' unless exists $SEVERITY_RANK{$sev};
        $worst = $sev if !defined $worst || $SEVERITY_RANK{$sev} > $SEVERITY_RANK{$worst};
        push @annotated, {
            severity => $sev,
            file     => $f->{file} // '',
            line     => $f->{line} // '',
            issue    => $text,
            class    => $cls,
        };
    }
    return { classes => \@classes, worst => $worst, list => \@annotated };
}

=head2 worst_severity(\@findings)

=cut

sub worst_severity {
    my ($findings) = @_;
    return classes_for($findings)->{worst};
}

=head2 new_cycle_id()

One id per commit cycle. Digest::SHA over clock + pid + a random seed is enough:
it only has to be unique per user, not unguessable.

=cut

sub new_cycle_id {
    require Digest::SHA;
    require Time::HiRes;
    my $seed = join ':', time, ($$ // 0), rand(), Time::HiRes::time();
    return substr(Digest::SHA::sha1_hex($seed), 0, 32);
}

=head2 ledger_todo_id($root)

The todo that every commit cycle bills its measured minutes to. Read from
data/commit_gate_ledger.json so the destination is configuration, not a
constant buried in the controller. Falls back to 3018 (the ledger todo).

=cut

sub ledger_todo_id {
    my ($root) = @_;
    return 3018 unless defined $root && length $root;
    my $f = "$root/data/commit_gate_ledger.json";
    return 3018 unless -r $f;
    require JSON;
    open my $fh, '<', $f or return 3018;
    local $/;
    my $d = eval { JSON->new->decode(scalar <$fh>) };
    close $fh;
    my $id = ref $d eq 'HASH' ? $d->{todo_record_id} : undef;
    return (defined $id && "$id" =~ /^\d+$/) ? $id : 3018;
}

=head2 record($c, %args)

Insert one attempt row. Returns { ok => 1, id => N } or { ok => 0, error => ... }.

A missing table (the admin has not clicked Create Table yet) is NOT fatal: the
caller logs it and the commit proceeds. That is deliberate - telemetry must never
be able to block shipping.

=cut

sub record {
    my ($c, %a) = @_;
    my $rs = eval { $c->model('DBEncy')->resultset('CommitGateEvent') };
    return { ok => 0, error => 'CommitGateEvent resultset unavailable' } unless $rs;

    my $total = ($a{msg_secs} || 0) + ($a{review_secs} || 0)
              + ($a{commit_secs} || 0) + ($a{fix_secs} || 0);

    my $row = eval {
        $rs->create({
            cycle_id       => $a{cycle_id},
            attempt        => $a{attempt} || 1,
            created_at     => $a{created_at},
            sitename       => $a{sitename},
            username       => $a{username},
            branch         => $a{branch},
            checkout       => $a{checkout},
            todo_record_id => $a{todo_record_id},
            msg_secs       => $a{msg_secs}    || 0,
            review_secs    => $a{review_secs} || 0,
            commit_secs    => $a{commit_secs} || 0,
            fix_secs       => $a{fix_secs}    || 0,
            total_secs     => $total,
            blocked        => $a{blocked}  ? 1 : 0,
            resolved       => $a{resolved} ? 1 : 0,
            finding_count  => $a{finding_count} || 0,
            worst_severity => $a{worst_severity},
            classes        => join(',', @{ $a{classes} || [] }),
            findings_json  => $a{findings_json},
            actor          => $a{actor},
        });
    };
    return { ok => 0, error => "$@" } unless $row;
    return { ok => 1, id => $row->id, total_secs => $total };
}

=head2 append_ledger($c, $todo_id, \@lines)

Append classified lines to the ledger todo's comments. Newest kept, oldest
trimmed so the field cannot grow without bound. Returns number of lines added.

=cut

sub append_ledger {
    my ($c, $todo_id, $lines) = @_;
    return 0 unless $todo_id && $lines && @$lines;
    my $todo = eval { $c->model('DBEncy')->resultset('Todo')->find($todo_id) };
    return 0 unless $todo;

    my $cur = $todo->comments // '';
    # Keep the ledger readable: drop the oldest ledger lines beyond ~40.
    my @kept = split /\n/, $cur;
    my @ledger = grep { /^\d{4}-\d{2}-\d{2} \|/ } @kept;
    if (@ledger > 40) {
        my %drop;
        $drop{$_} = 1 for @ledger[0 .. $#ledger - 40];
        @kept = grep { !$drop{$_} } @kept;
    }
    my $new = join "\n", @kept, @$lines;
    eval { $todo->update({ comments => $new }) };
    return $@ ? 0 : scalar @$lines;
}

=head2 tally(\@rows)

Group recorded attempts by class: { class => { count, blocked, median_mins } }.
Median, not mean: one slow AI call must not redefine the cost of a class.

=cut

sub tally {
    my ($rows) = @_;
    my (%buckets, %mins);
    for my $r (@{ $rows || [] }) {
        next unless ref $r eq 'HASH';
        my $cls = $r->{classes} // '';
        my $mins = int((($r->{total_secs} // 0) + 30) / 60);
        for my $one (split /,/, $cls) {
            next unless length $one;
            $buckets{$one}{count}++;
            $buckets{$one}{blocked}++ if $r->{blocked};
            push @{ $mins{$one} }, $mins;
        }
    }
    for my $cls (keys %buckets) {
        my @m = sort { $a <=> $b } @{ $mins{$cls} || [] };
        my $n = scalar @m;
        $buckets{$cls}{median_mins} =
            !$n          ? 0
          : $n % 2       ? $m[int($n / 2)]
          :                int(($m[ $n / 2 - 1 ] + $m[ $n / 2 ]) / 2 + 0.5);
    }
    return \%buckets;
}

1;
