#!/usr/bin/env perl
# Explicit model-trial runner support (Oct 26 2026). Never part of a fallback.
#   perl script/ai_trial.pl begin  kimi_k27_code        record the OpenRouter baseline (once, before task 1)
#   perl script/ai_trial.pl check  kimi_k27_code        spend + stop check; posts the one-time spend alert; prints JSON
#   perl script/ai_trial.pl record kimi_k27_code JSON   count a finished task (JSON object is appended to the trial log)
#   perl script/ai_trial.pl status kimi_k27_code
#   perl script/ai_trial.pl approve gpt_56_luna         PROBATION only (Oct 28 2026): run by hand AFTER Shanta approves the audit; clears the stop,
#                                                       keeps the old round in state.rounds, starts a new probation window (baseline = now)
# Oct 28 2026: spend is the trial model's OWN cost (Hermes state.db session_model_usage since the baseline), not all OpenRouter spend.
# State and log: data/ai_trials/<name>.state.json and <name>.tasks.jsonl (runtime data, not committed). No keys are read or printed.
use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/../lib";
use JSON::PP ();
use HTTP::Tiny;
use POSIX ();
use Comserv::Util::AI::ModelChains;
use Comserv::Util::AI::ModelTrial;
use Comserv::Util::AI::HermesOverrunGuard;
use Comserv::Util::Logging;

my $J = JSON::PP->new->canonical->utf8;
my ($cmd, $name, $arg) = @ARGV;
die "usage: $0 begin|check|record|status|approve|window NAME [JSON]\n" unless $cmd && $name;
my $root = "$Bin/..";
my $dir  = "$root/data/ai_trials";
mkdir $dir unless -d $dir;
my $sf = "$dir/$name.state.json";

sub fail { my ($m) = @_; eval { Comserv::Util::Logging->instance->log_with_details(undef, 'error', __FILE__, __LINE__, 'ai_trial', $m) }; print $J->encode({ ok => 0, error => $m }), "\n"; exit 1 }
sub rd { my ($f) = @_; open my $fh, '<', $f or return undef; local $/; my $d = eval { $J->decode(<$fh>) }; $d }
sub wr { my ($f, $d) = @_; open my $fh, '>', "$f.tmp" or fail("cannot write $f: $!"); print $fh $J->encode($d); close $fh; rename "$f.tmp", $f or fail("rename $f: $!") }

my $ld = Comserv::Util::AI::ModelChains->load(undef, path => "$root/data/ai_model_chains.json");
my $trial = Comserv::Util::AI::ModelChains->trial($ld, $name) or fail("trial '$name' missing or invalid in data/ai_model_chains.json");
my $guard = Comserv::Util::AI::HermesOverrunGuard->new(app_root => $root);
my $st = rd($sf) || {};
# the trial model's own cost since the baseline; undef when state.db is unreadable
sub own_cost { my ($since, $until) = @_; Comserv::Util::AI::ModelTrial::model_cost($guard->{state_db}, $trial->{model}, $since, $until) }

# Dec 14 2026 (Shanta, rotation plan): the 14-day window and the daily pause are per trial state, so a rotation
# candidate can be paused for the rest of today or rolled into a fresh window without touching any other trial.
sub is_rotation { (($trial->{selectable_by} // '') eq 'rotation') ? 1 : 0 }
sub window_days { $st->{window_days} || $trial->{window_days} || 14 }
sub window_start { $st->{window_start} || $st->{baseline_at} }
sub window_expired {
    return 0 unless is_rotation() && $st->{window_start};
    return (time - $st->{window_start}) >= window_days() * 86400 ? 1 : 0;
}
sub roll_window {
    return 0 unless window_expired();
    push @{ $st->{rounds} }, {
        window_start => $st->{window_start}, window_end => time,
        spent => $st->{last_spent}, tasks_done => $st->{tasks_done},
        stopped => $st->{stopped}, stopped_kind => $st->{stopped_kind}, rolled_at => time,
    };
    $st->{window_start} = time;
    $st->{last_spent}   = 0;
    $st->{alerted}      = 0;
    delete $st->{paused_today};
    # a window stop clears with the window; a session stop stays until Shanta approves
    delete @$st{qw(stopped stopped_at stopped_kind)} if (($st->{stopped_kind} // '') ne 'sessions');
    return 1;
}
sub app_tz { my $tz = eval { Comserv::Util::AppTime->app_tz }; $tz }
sub today_ymd {
    my $tz = app_tz();
    local $ENV{TZ} = $tz if $tz;
    POSIX::tzset();
    return POSIX::strftime('%Y-%m-%d', localtime);
}
sub today_start {
    my $tz = app_tz();
    local $ENV{TZ} = $tz if $tz;
    POSIX::tzset();
    my @lt = localtime;
    require Time::Local;
    return Time::Local::timelocal(0, 0, 0, $lt[3], $lt[4], $lt[5]);
}

sub live {
    my $o = $guard->openrouter_status;
    return ($o && $o->{ok}) ? $o : undef;
}
sub bot_pct {
    my $r = HTTP::Tiny->new(timeout => 90)->get('http://127.0.0.1:4006/ai/usage_pacing_json');
    return undef unless $r->{success};
    my $d = eval { $J->decode($r->{content}) } or return undef;
    return ref $d->{grok_bot} eq 'HASH' ? $d->{grok_bot}{used_pct} : undef;
}

if ($cmd eq 'begin') {
    fail('baseline already recorded (refusing to reset it)') if $st->{baseline};
    my $o = live() or fail('OpenRouter live usage unreadable; baseline not recorded');
    $st = { name => $name, model => $trial->{model}, baseline => { map { $_ => $o->{$_} } qw(month_usd week_usd day_usd balance_usd) },
            baseline_at => time, tasks_done => 0, alerted => 0, spend_basis => 'model_cost' };
    $st->{window_start} = time;
    $st->{window_days}  = $trial->{window_days} || 14;
    wr($sf, $st);
    print $J->encode({ ok => 1, baseline => $st->{baseline} }), "\n";
}
elsif ($cmd eq 'check' || $cmd eq 'status') {
    fail('no baseline: run begin first') unless $st->{baseline};
    roll_window() if $cmd eq 'check';
    delete $st->{paused_today} if $cmd eq 'check' && ($st->{paused_today} // '') ne today_ymd();
    # a stopped trial stops counting (frozen at the figure recorded when it stopped)
    my $since = is_rotation() ? window_start() : $st->{baseline_at};
    my $own = $st->{stopped} ? undef : own_cost($since);
    my $spent = defined $own ? $own : ($st->{last_spent} // 0);
    my $today = is_rotation() ? (own_cost(today_start()) // 0) : 0;
    my $bp = bot_pct();
    my $e = Comserv::Util::AI::ModelTrial::evaluate(trial => $trial, spent => $spent, tasks_done => $st->{tasks_done},
                                                    alerted => $st->{alerted}, bot_pct => $bp, today_spent => $today,
                                                    live_ok => (defined $own || $st->{stopped}) ? 1 : 0);
    if ($cmd eq 'check') {
        $st->{last_spent} = $spent; $st->{last_checked_at} = time;
        $st->{spend_basis} = 'model_cost';
        # a rotation candidate counts toward the shared caps, so its spend is never taken out of them
        $st->{exclude_usd} = $spent if !$trial->{probation} && !is_rotation() && !$st->{stopped} && $spent > ($st->{exclude_usd} // 0);
        if ($e->{alert}) {
            # same alert path as the overrun guard's state changes (notify_change dedupes on state)
            my $fired = $guard->notify_change($st, 'trial', $name, "Model trial $name: \$3 spend check",
                sprintf('%s: $%.2f spent of $%s after %d tasks (the trial model own cost). Hard stop at $%s.', $trial->{model}, $spent, $trial->{hard_cap_usd}, $st->{tasks_done}, $trial->{hard_cap_usd}), 'alert_at');
            $st->{alerted} = 1;   # the spend check is posted once, ever
            $e->{alert_posted} = $fired ? 1 : 0;
        }
        if ($e->{action} eq 'stop' && !$st->{stopped}) {
            $st->{stopped} = $e->{reason}; $st->{stopped_at} = time;
            $st->{stopped_kind} = $e->{kind} if $e->{kind};
            $guard->notify_change($st, 'trial_stop', $name, $trial->{probation} ? "Model probation $name: audit due, out of the chain" : "Model trial $name STOPPED", "$e->{reason}. Spent \$" . sprintf('%.2f', $spent) . " after $st->{tasks_done} tasks.", 'stop');
        }
        elsif ($e->{action} eq 'pause_today') {
            $st->{paused_today}  = today_ymd();
            $st->{paused_reason} = $e->{reason};
        }
        wr($sf, $st);
    }
    $e->{tasks_done} = $st->{tasks_done}; $e->{bot_pct} = $bp; $e->{stopped} = $st->{stopped} if $st->{stopped};
    $e->{paused_today} = $st->{paused_today} if $st->{paused_today};
    $e->{window_start} = window_start() if is_rotation();
    $e->{window_days}  = window_days()  if is_rotation();
    print $J->encode($e), "\n";
}
elsif ($cmd eq 'record') {
    fail('no baseline: run begin first') unless $st->{baseline};
    my $rec = eval { $J->decode($arg // '{}') } or fail('record needs a JSON object');
    roll_window();
    my $since = is_rotation() ? window_start() : $st->{baseline_at};
    my $own = $st->{stopped} ? undef : own_cost($since);
    $rec->{at} = time; $rec->{task_no} = $st->{tasks_done} + 1;
    $rec->{spent_total_usd} = defined $own ? $own : $st->{last_spent};
    $rec->{window_start} = window_start() if is_rotation();
    open my $lf, '>>', "$dir/$name.tasks.jsonl" or fail("cannot append log: $!");
    print $lf $J->encode($rec), "\n"; close $lf;
    $st->{tasks_done}++;
    $st->{exclude_usd} = $rec->{spent_total_usd} if !$trial->{probation} && !is_rotation() && ($rec->{spent_total_usd} // 0) > ($st->{exclude_usd} // 0);
    wr($sf, $st);
    print $J->encode({ ok => 1, tasks_done => $st->{tasks_done}, spent_total_usd => $rec->{spent_total_usd} }), "\n";
}
elsif ($cmd eq 'approve') {
    # Only after Shanta approves the audit result. Starts the next probation window; the finished window stays in state.rounds.
    fail('approve is only for a probation or rotation trial') unless $trial->{probation} || is_rotation();
    fail('no baseline: run begin first') unless $st->{baseline};
    fail('not stopped: nothing to approve (the limit has not been reached)') unless $st->{stopped};
    push @{ $st->{rounds} }, { baseline_at => $st->{baseline_at}, window_start => $st->{window_start},
                               stopped_at => $st->{stopped_at}, stopped => $st->{stopped}, stopped_kind => $st->{stopped_kind},
                               spent => $st->{last_spent}, tasks_done => $st->{tasks_done}, approved_at => time };
    $st->{baseline_at} = time; $st->{tasks_done} = 0; $st->{alerted} = 0; $st->{last_spent} = 0;
    $st->{window_start} = time if is_rotation();
    delete @$st{qw(stopped stopped_at stopped_kind exclude_usd last_notified paused_today paused_reason)};
    wr($sf, $st);
    print $J->encode({ ok => 1, approved => 1, rounds => scalar @{ $st->{rounds} }, new_window_from => $st->{baseline_at} }), "\n";
}
elsif ($cmd eq 'window') {
    # Rotation only: roll the 14-day window if it has expired, then report where the window stands.
    fail('window is only for a rotation trial') unless is_rotation();
    fail('no baseline: run begin first') unless $st->{baseline};
    my $rolled = roll_window();
    my $since  = window_start();
    my $own    = own_cost($since);
    $st->{last_spent} = $own if defined $own;
    wr($sf, $st);
    my $left = window_days() * 86400 - (time - $since);
    print $J->encode({ ok => 1, rolled => $rolled ? 1 : 0, window_start => $since, window_days => window_days(),
                       days_left => 0 + sprintf('%.1f', ($left > 0 ? $left : 0) / 86400),
                       spent_usd => defined $own ? $own : $st->{last_spent},
                       tasks_done => $st->{tasks_done}, stopped => $st->{stopped},
                       paused_today => $st->{paused_today} }), "\n";
}
else { fail("unknown command $cmd") }
