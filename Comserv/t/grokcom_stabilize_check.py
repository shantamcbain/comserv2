import sys, importlib.util
spec=importlib.util.spec_from_file_location("nh", sys.argv[1]); nh=importlib.util.module_from_spec(spec); spec.loader.exec_module(nh)
def run(cur, seq, dt=3):
    st={}; t=0
    for v in seq:
        cur, st = nh.stabilize(v, cur, t, st); t+=dt
    return cur
ok=True
def chk(name, got, exp):
    global ok; print(("ok   " if got==exp else "FAIL ")+name, got); ok &= got==exp
chk("flap from 93 stays 93", run(93,[100,93]*10), 93)
chk("flap from 100 keeps the higher", run(100,[93,100]*10+[93]), 100)
chk("real jump 93->100 accepted on 2nd read", run(93,[100,100],dt=15), 100)
chk("single spike ignored", run(93,[100]), 93)
chk("small move accepted", run(93,[95]), 95)
chk("weekly reset drop accepted on 2nd read", run(93,[2,2],dt=15), 2)
chk("single drop is not a reset", run(93,[2]), 93)
chk("stale lower tab does not pin", run(93,[88,88,88]), 93)
chk("small drop does not pin", run(95,[90]), 95)
chk("no marker drop to 0 waits for the 2nd read", run(4,[0]), 4)
chk("no marker drop to 0 accepted on 2nd read", run(4,[0,0],dt=15), 0)

def run_cycle(seq, cycles, dt=15):
    cur = None
    st = {}
    t = 0
    for i, v in enumerate(seq):
        cur, st = nh.stabilize(v, cur, t, st, cycles[i])
        t += dt
    return cur

cyc = 1_700_000_000
chk("same cycle keeps higher even if the lower repeats", run_cycle([93, 88, 88], [cyc, cyc, cyc]), 93)
chk("same cycle keeps higher on a large drop too", run_cycle([93, 40, 40], [cyc, cyc, cyc]), 93)
chk("new cycle accepts the lower reading", run_cycle([93, 12], [cyc, cyc + 8 * 86400]), 12)
chk("no marker: lower value still needs a second read", run_cycle([93, 40, 40], [None, None, None]), 40)

def run_marked(seq, cycles, times):
    cur = None
    st = {}
    for i, v in enumerate(seq):
        cur, st = nh.stabilize(v, cur, times[i], st, cycles[i])
    return cur, st

reset = 1_700_000_000
cur, st = run_marked([4, 0], [reset, reset], [reset - 100, reset + 10])
chk("reset 4 -> 0 waits for the 2nd read", cur, 4)
cur, st = run_marked([4, 0, 0], [reset, reset, reset], [reset - 100, reset + 10, reset + 30])
chk("reset 4 -> 0 accepted on 2nd read after kept reset", cur, 0)

newer = cyc + 8 * 86400
cur, st = run_marked([93, 40, 40], [newer, cyc, cyc], [newer + 10, newer + 25, newer + 40])
chk("stale older-cycle tab does not lower 93", cur, 93)
chk("stale older-cycle tab does not move the cycle back", st.get("cycle"), newer)

old = {"ok": True, "build": 88, "chat": None, "bot": 10, "at": "2026-12-01T00:00:00Z"}
got = nh.apply_needs_login(old, {"status": "needs_login", "at": 1700000000})
chk("needs_login sets status", got.get("status"), "needs_login")
chk("needs_login keeps build", got.get("build"), 88)
chk("needs_login keeps at", got.get("at"), old["at"])
chk("needs_login time is status_at", got.get("status_at"), 1700000000)
chk("needs_login does not mutate the previous reading", old.get("status"), None)
sys.exit(0 if ok else 1)
