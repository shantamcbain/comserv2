#!/usr/bin/env python3
"""Pure should_write tests. Does not open the real readings file."""
import sys, importlib.util
spec = importlib.util.spec_from_file_location("nh", sys.argv[1])
nh = importlib.util.module_from_spec(spec)
spec.loader.exec_module(nh)
ok = True

def chk(name, got, exp):
    global ok
    print(("ok   " if got == exp else "FAIL ") + name, got)
    ok &= got == exp

HB = nh.BOT_HEARTBEAT_S
now = 1_700_000_000
# first write
chk("first write accepted", nh.should_write(67, [], now), True)
# same value, recent
chk("same value recent is skipped", nh.should_write(67, [(now - 10, 67)], now), False)
# same value, just under heartbeat
chk("same value 3599s skipped", nh.should_write(67, [(now - (HB - 1), 67)], now), False)
# same value, heartbeat elapsed
chk("same value after heartbeat written", nh.should_write(67, [(now - HB, 67)], now), True)
chk("same value 2h later written", nh.should_write(67, [(now - 7200, 67)], now), True)
# value change still written immediately
chk("increase written immediately", nh.should_write(85, [(now - 10, 67)], now), True)
# DROP_S still blocks a lower value after a higher one
chk("drop within 10min blocked", nh.should_write(67, [(now - 60, 85)], now), False)
# same lower value + heartbeat still blocked if a higher was seen recently
chk("heartbeat does not bypass DROP_S", nh.should_write(67, [(now - HB - 10, 67)], now, seen=[(now - 30, 85)]), False)
# after DROP_S a real drop is written
chk("drop after DROP_S written", nh.should_write(2, [(now - 601, 85)], now), True)
# invalid
chk("invalid rejected", nh.should_write(None, [(now, 67)], now), False)
chk("out of? still numeric 0 ok", nh.should_write(0, [], now), True)

# stabilize tests still pass (no file I/O)
def run(cur, seq, dt=3):
    st = {}; t = 0
    for v in seq:
        cur, st = nh.stabilize(v, cur, t, st); t += dt
    return cur
chk("stabilize flap from 93 stays 93", run(93, [100, 93] * 10), 93)

sys.exit(0 if ok else 1)
