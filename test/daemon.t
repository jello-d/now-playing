#!/bin/sh
# daemon.t - the daemon's own MODEL logic, which every other test talks around:
# source arbitration, position interpolation, track-id bumping, cast capability
# derivation, and (the one that matters most) what happens when the MPRIS
# follower DIES. A dead follower used to leave the last track published forever
# with a fresh heartbeat, which is the single lie this design must not tell: a
# consumer is instructed to trust a fresh heartbeat, so frozen data behind one
# is worse than no data at all.
. "$(dirname "$0")/harness_lib"
harness_init daemon

command -v python3 >/dev/null 2>&1 || skip "python3 absent"

# --- unit: the model functions, imported directly -------------------------
XDG_RUNTIME_DIR=$T python3 - "$HERE" "$T" <<'EOF' \
  || fail "model assertions failed"
import importlib.util, os, stat, sys, time
from importlib.machinery import SourceFileLoader
here = sys.argv[1]
sys.path.insert(0, here + "/lib")
# The daemon has no .py extension, so it needs an explicit source loader.
ldr = SourceFileLoader("npd", here + "/libexec/now-playing")
d = importlib.util.module_from_spec(importlib.util.spec_from_loader("npd", ldr))
ldr.exec_module(d)                  # safe: main() is behind __main__
import npframe_lib as F

def local(**kw):
    base = dict(status="playing", title="T", artist="A", album="B", art="",
                length=100.0, position=10.0, mono=time.monotonic(), caps=7)
    base.update(kw); return base

# LOCAL WINS whenever it has a track; cast fills the gap only when it does not.
d._local, d._cast = local(), local(title="C", device="TV")
m = d._merged_locked()
assert m["source"] == "local", m["source"]
d._local = None
m = d._merged_locked()
assert m["source"] == "cast" and m["device"] == "TV", m
d._cast = None
assert d._merged_locked() is None, "idle must be None, not a stub"
# A stopped local source is NOT a live one, even with a title present.
d._local = local(status="stopped")
assert d._merged_locked() is None, "stopped counted as live"

# INTERPOLATION happens here and nowhere else.
now = time.monotonic()
p = d._live_position(dict(status="playing", position=10.0, length=100.0,
                          mono=now - 2.0))
assert 11.9 < p < 12.2, p                      # advanced by ~2s
p = d._live_position(dict(status="paused", position=10.0, length=100.0,
                          mono=now - 2.0))
assert p == 10.0, p                            # paused does NOT advance
p = d._live_position(dict(status="playing", position=99.0, length=100.0,
                          mono=now - 60.0))
assert p == 100.0, p                           # clamped at the track length
p = d._live_position(dict(status="playing", position=5.0, length=0.0,
                          mono=now - 1.0))
assert p > 5.0, p                              # unknown length does not clamp

# CAST CAPS come from the device's own status, not from a guess.
class MS:
    def __init__(self, **kw): self.__dict__.update(kw)
caps = d._cast_caps(MS(supports_pause=True, supports_skip_forward=True,
                       supports_queue_prev=False, supports_seek=False))
assert caps & F.CAP_PAUSE and caps & F.CAP_NEXT, caps
assert not (caps & F.CAP_PREV), "prev set with no backward support"
assert not (caps & F.CAP_SEEK), "seek set with no seek support"
assert d._cast_caps(MS()) == 0, "absent flags must read as absent, not present"

# CAST CLASSIFICATION is THREE-way. The whole point is that "not a media
# receiver" and "not a media receiver YET" are different answers: a receiver
# publishes its namespaces asynchronously after launch, so a probe landing in
# that window sees a valid app id and no media namespace. Calling that a
# refusal is what let one early probe blind the daemon to a LIVE cast for a
# whole session (measured on manifold 2026-09-18).
class CS:
    def __init__(self, app_id=None, namespaces=None):
        self.app_id = app_id; self.namespaces = namespaces or []
MEDIA = d.MEDIA_NS
assert d._classify_cast(CS("CC1AD845", [MEDIA])) == d.CAST_MEDIA
assert d._classify_cast(CS("2DB7CC49", [MEDIA])) == d.CAST_MEDIA
# a genuine native app: never drive it, and it IS cacheable
assert d._classify_cast(CS("AndroidNativeApp", [MEDIA])) == d.CAST_NATIVE
# still launching: a valid id, namespaces not published yet -> RETRY, not a
# refusal. This is the case the old two-way gate got wrong.
assert d._classify_cast(CS("CC1AD845", [])) == d.CAST_PENDING
assert d._classify_cast(CS("CC1AD845", ["urn:x-cast:com.google.cast.tp"])) \
    == d.CAST_PENDING
# nothing running at all is also inconclusive, never a refusal
assert d._classify_cast(CS(None, [])) == d.CAST_PENDING
assert d._classify_cast(CS("", [MEDIA])) == d.CAST_PENDING
# the strict boolean still means exactly what its callers think it means
assert d._is_cast_media(CS("CC1AD845", [MEDIA])) is True
assert d._is_cast_media(CS("CC1AD845", [])) is False
assert d._is_cast_media(CS("AndroidNativeApp", [MEDIA])) is False
# and the negative cache must be BOUNDED, or one bad probe is forever
assert d.NOTCAST_TTL > 0, "negative probe cache must expire"

# THE BLACKLIST POLICY is the half that actually broke. Classifying correctly
# is useless if the caller still remembers an inconclusive answer.
assert d._notcast_entry(d.CAST_PENDING, "YouTube Music", 100.0) is None, \
    "a still-launching receiver must NOT be blacklisted (this was the bug)"
assert d._notcast_entry(d.CAST_MEDIA, "YouTube Music", 100.0) is None, \
    "a live media receiver must never be blacklisted"
e = d._notcast_entry(d.CAST_NATIVE, "HBO Max", 100.0)
assert e is not None and e[0] == "HBO Max", e
assert e[1] == 100.0 + d.NOTCAST_TTL, "native entry must carry a DEADLINE"

# TRACK ID bumps on a track change and holds otherwise, and it is what a view
# uses to restart a marquee, so a spurious bump is a visible glitch.
d._frame = F.Writer()
d._local, d._cast, d._art_now = local(), None, ""
d._frame_publish()
r = F.Reader(); first = r.read()["track_id"]
d._frame_publish()
assert r.read()["track_id"] == first, "track_id bumped without a track change"
d._local = local(title="OTHER")
d._frame_publish()
assert r.read()["track_id"] == first + 1, "track_id did not bump on a new track"

# THE CONTROL FIFO MUST SURVIVE BEING DELETED. The old ctl_loop called mkfifo
# ONCE and then blocked in a plain open(), so removing the FIFO left that open
# pinned on the orphaned inode forever: the loop never iterated, nothing
# recreated the path, and np-ctl's `[ -p ]` guard silently turned every
# transport command into a no-op. It does not busy-spin, hence unnoticed.
import threading
d.CTL_FILE = sys.argv[2] + "/np.ctl"
d.CTL_POLL = 0.05                   # keep the re-validation quick for the test
seen = []
d._do_command = lambda cmd: seen.append(cmd)
d._shutdown.clear()
ct = threading.Thread(target=d.ctl_loop, daemon=True)
ct.start()
for _ in range(100):                # wait for the fifo to appear
    if os.path.exists(d.CTL_FILE):
        break
    time.sleep(0.02)
assert stat.S_ISFIFO(os.stat(d.CTL_FILE).st_mode), "ctl path is not a fifo"


def send(cmd):
    """Write one command, waiting for a READER to attach. O_WRONLY|O_NONBLOCK
    fails ENXIO while nobody holds the read end, so retrying here also asserts
    that the daemon really does reopen a replaced fifo."""
    for _ in range(200):
        try:
            fd = os.open(d.CTL_FILE, os.O_WRONLY | os.O_NONBLOCK)
        except OSError:
            time.sleep(0.02)
            continue
        os.write(fd, (cmd + "\n").encode())
        os.close(fd)
        return
    raise AssertionError("no reader ever attached to %s" % d.CTL_FILE)


def wait_for(cmd, why):
    for _ in range(150):
        if cmd in seen:
            return
        time.sleep(0.02)
    raise AssertionError("%s (saw %r)" % (why, seen))


send("playpause")
wait_for("playpause", "a command on a fresh fifo was never dispatched")

# THE DECISIVE PART: delete it out from under the reader.
os.unlink(d.CTL_FILE)
for _ in range(150):
    if os.path.exists(d.CTL_FILE):
        break
    time.sleep(0.02)
assert os.path.exists(d.CTL_FILE), "the fifo was NOT recreated after deletion"
assert stat.S_ISFIFO(os.stat(d.CTL_FILE).st_mode), "recreated as a non-fifo"
send("next")
wait_for("next", "transport stayed dead after the fifo was recreated")

# a REPLACED fifo (different inode) is detected too, not just a removed one
os.unlink(d.CTL_FILE)
os.mkfifo(d.CTL_FILE, 0o600)        # someone else's fifo at our path
send("previous")
wait_for("previous", "a fifo replaced by another inode was not picked up")

d._shutdown.set()
ct.join(timeout=3)
d._shutdown.clear()

# LOCAL CAPS ARE MEASURED, NOT ASSUMED. They were a constant claiming
# pause|next|prev; on a real player that is wrong (a Chromium podcast tab
# reports CanGoNext False, CanGoPrevious False, CanSeek True), so the card drew
# skip controls as usable when they did nothing. The contract promises a CLEAR
# bit means the control WILL NOT work, so over-claiming is the failure mode.
class FakeMpris:
    def __init__(self, caps=None, pos=None):
        self._caps, self._pos = caps, pos
    def caps(self, instance):
        return self._caps
    def position(self, instance):
        return self._pos

ALL = dict(pause=True, next=True, prev=True, seek=True, control=True)
d._mpris = FakeMpris(caps=dict(ALL))
assert d._local_caps("p") == (F.CAP_PAUSE | F.CAP_NEXT
                             | F.CAP_PREV | F.CAP_SEEK)
# the live-observed shape: pause and seek only
d._mpris = FakeMpris(caps=dict(ALL, next=False, prev=False))
got = d._local_caps("p")
assert got == (F.CAP_PAUSE | F.CAP_SEEK), got
assert not (got & F.CAP_NEXT) and not (got & F.CAP_PREV), \
    "claimed skip controls the player says it does not have"
# CanControl False means the player refuses control outright
d._mpris = FakeMpris(caps=dict(ALL, control=False))
assert d._local_caps("p") == 0, "claimed caps while CanControl is False"
# an unreadable player degrades to PAUSE ONLY, never to a guess
d._mpris = FakeMpris(caps=None)
assert d._local_caps("p") == F.CAP_PAUSE, "a failed caps read did not degrade"
d._mpris = None
assert d._local_caps("p") == F.CAP_PAUSE, "no reader did not degrade"
d._mpris = FakeMpris(caps=dict(ALL))
assert d._local_caps("") == F.CAP_PAUSE, "guessed caps with no player instance"

# A FAILED POSITION READ MUST NOT MOVE THE ANCHOR. The old playerctl path
# returned 0.0 on any error and this wrote it straight in, so one transient
# failure yanked the scrubber back to the start of the track.
d._local = local(position=42.0, mono=123.0, instance="p")
d._mpris = FakeMpris(pos=None)
d.sample_positions()
assert d._local["position"] == 42.0 and d._local["mono"] == 123.0, \
    "a failed position read corrupted the interpolation anchor: %r" % d._local
d._mpris = FakeMpris(pos=77.5)
d.sample_positions()
assert d._local["position"] == 77.5, "a good read did not re-anchor"
assert d._local["mono"] > 123.0, "re-anchored position without its timestamp"
d._mpris = None
d._local = None

# CAST WORKER SUPERVISION. A thread that dies leaves its source frozen behind a
# FRESH heartbeat, and consumers are told to trust a fresh heartbeat, the same
# lie mpris_loop was fixed for in 760ae85, which did not cover the cast side.
# _cast_run rebuilds discovery every REDISC_SECS and start_browser() builds a
# zeroconf socket, so this is ~288 unguarded socket constructions a day.
import contextlib, io, threading
d.CAST_RETRY = 0.05                 # keep the test quick; backoff still doubles
d._frame = F.Writer()
runs = []
def _boom():
    runs.append(1)
    raise RuntimeError("synthetic cast worker death")
d._cast_run = _boom
d._local = None
d._cast = local(title="STALE CAST", device="TV")   # a live-looking cast source
d._shutdown.clear()
err = io.StringIO()
with contextlib.redirect_stderr(err):        # these deaths are EXPECTED
    t = threading.Thread(target=d.cast_main, daemon=True)
    t.start()
    time.sleep(0.6)
    d._shutdown.set()
    t.join(timeout=3)
assert len(runs) >= 2, "dead cast worker not restarted (runs=%d)" % len(runs)
assert d._cast is None, "a dead worker left %r published as the cast source" % (
    (d._cast or {}).get("title"))
f = F.Reader().read()
assert f["status"] == "idle" and f["title"] == "", \
    "a dead cast worker left a phantom track: %r" % f["title"]
assert "cast worker died" in err.getvalue(), \
    "the death was not reported: %r" % err.getvalue()
d._shutdown.clear()

# SPECTRUM BANDS RIDE THE FRAME, and only for LOCAL playback. A cast decodes
# on the device, so there is no local PCM; publishing the sink monitor against
# a cast track would describe audio the listener is not hearing.
class FakeSpec:
    def __init__(self, bands):
        self.b = bands
        self.bands_n = len(bands)
    def read(self): return list(self.b)
PLAYING = {"source": "local", "status": "playing"}
d._spectrum = FakeSpec([0.1, 0.5, 0.9])
assert d._bands_for(PLAYING) == [0.1, 0.5, 0.9]
assert d._bands_for({"source": "cast", "status": "playing"}) is None, \
    "bands published for a CAST source (the audio is not local)"
# A PAUSED TRACK MUST NOT PUBLISH THE ROOM, which is the same lie the cast gate
# above refuses, one STATE over rather than one source over. The capture is the
# default sink's MONITOR, so it carries every application on the box; observed
# 2026-10-30 with a Google Meet running, 18 of 24 bands live under a paused
# song, so the card showed the CALL as the track's own meter.
# ZEROS, NOT None: None is band_count 0, "no spectrum AVAILABLE", which is the
# cast answer. Paused means the spectrum is available and this track's
# contribution to it is SILENCE. A consumer has to be able to tell those apart.
PAUSED = {"source": "local", "status": "paused"}
IDLE = {"source": "local", "status": "idle"}
assert d._bands_for(PAUSED) == [0.0, 0.0, 0.0], \
    "a PAUSED track published live sink audio as its own spectrum"
assert d._bands_for(IDLE) == [0.0, 0.0, 0.0], \
    "an IDLE source published live sink audio as its own spectrum"
# SILENCE STILL PUBLISHES BANDS while PLAYING. An empty band array means "no
# spectrum" to a consumer, so blanking a quiet passage would read as the cast
# case. Decay smoothing already expresses silence as zeros.
d._spectrum = FakeSpec([0.0, 0.0, 0.0])
assert d._bands_for(PLAYING) == [0.0, 0.0, 0.0], \
    "silence blanked the band array instead of publishing zeros"
d._spectrum = None
assert d._bands_for(PLAYING) is None


# NO SOURCE publishes a complete IDLE frame, not a stale one.
d._local = None
d._frame_publish()
f = r.read()
assert f["status"] == "idle" and f["title"] == "", f
EOF

# --- integration: a follower that DIES must not leave a phantom track -----
# A stub playerctl emits one metadata line and exits, standing in for a
# playerctl killed by a D-Bus restart or a crash.
mkdir -p "$T/stub"
cat > "$T/stub/playerctl" <<EOF
#!/bin/sh
for a in "\$@"; do [ "\$a" = position ] && { echo 12.0; exit 0; }; done
case " \$* " in
  # Count FOLLOWER runs only: the position poll also calls playerctl, and
  # lumping them together would let a single-shot follower look restarted.
  *--follow*) echo run >> "$T/runs"
              printf 'playing\037Band\037Song\037Album\037\03760000000\n'
              exit 0 ;;                 # ONE line, then die
esac
exit 0
EOF
chmod +x "$T/stub/playerctl"

env -i PATH="$T/stub:/usr/bin:/bin" HOME="$T" XDG_RUNTIME_DIR="$T" \
  XDG_CONFIG_HOME="$T/cfg" python3 "$HERE/libexec/now-playing" \
  >/dev/null 2>"$T/daemon.err" &
DPID=$!
sleep 4                        # first run, its death, and a restart or two
kill $DPID 2>/dev/null; wait $DPID 2>/dev/null

runs=$(wc -l 2>/dev/null < "$T/runs" || echo 0)
[ "$runs" -ge 2 ] || fail "follower not restarted after it exited (runs=$runs)"
grep -q 'follower exited' "$T/daemon.err" \
  || fail "the follower's death was not reported: $(cat "$T/daemon.err")"

# The decisive assertion: the LAST published frame must be idle, not the track
# the dead follower last reported.
XDG_RUNTIME_DIR=$T python3 - "$HERE" <<'EOF' || fail "phantom track survived"
import sys; sys.path.insert(0, sys.argv[1] + "/lib")
import npframe_lib as F
f = F.Reader().read()
assert f is not None, "no frame at all"
assert f["status"] == "idle", \
    "a dead follower left %r published as %s" % (f["title"], f["status"])
assert f["title"] == "", "stale title %r survived the follower" % f["title"]
EOF

pass
