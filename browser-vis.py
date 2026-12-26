#!/usr/bin/env python3
"""Stream visualizer bands for one app's audio (a browser, a video player), as NDJSON.

Prints one line per frame in the same shape as `cliamp visstream`:
    {"bands":[0.12, 0.5, ...]}

It records only the app's own PipeWire playback stream (found by name
with pw-dump), not the whole system mix, and turns it into log-spaced
frequency bands with an FFT. Run by the Player bar widget while the bar
follows an app other than cliamp; it exits when stdout closes.

--match takes one name or several, comma-separated, most specific first;
the first that names a playing stream wins.

usage: browser-vis.py --match omaview,media [--bands 10] [--fps 30]
"""

import argparse
import json
import ctypes
import re
import signal
import subprocess
import sys
import time

import numpy as np

RATE = 48000
FFT = 2048
LOW_HZ, HIGH_HZ = 50.0, 12000.0
RESCAN_S = 2.0


def find_stream(tokens):
    """Object serial of the playback stream whose app matches a token.

    Tokens are tried in order; a running stream beats an idle one."""
    try:
        out = subprocess.run(["pw-dump"], capture_output=True, timeout=5, check=False).stdout
        nodes = json.loads(out or b"[]")
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None
    streams = []
    for n in nodes if isinstance(nodes, list) else []:
        info = n.get("info") or {}
        props = info.get("props") or {}
        if props.get("media.class") != "Stream/Output/Audio":
            continue
        serial = props.get("object.serial")
        if not isinstance(serial, int):
            continue
        names = " ".join(str(props.get(k, "")) for k in (
            "application.name", "application.process.binary", "node.name", "application.id")).lower()
        streams.append((names, info.get("state") == "running", serial))
    idle = None
    for token in tokens:
        for names, running, serial in streams:
            if token in names:
                if running:
                    return serial
                idle = idle or serial
    return idle


def die_with_parent():
    """Child hook: the recorder dies with this script, however it ends."""
    try:
        ctypes.CDLL("libc.so.6", use_errno=True).prctl(1, signal.SIGKILL)  # PR_SET_PDEATHSIG
    except OSError:
        pass


def band_edges(count):
    edges = np.geomspace(LOW_HZ, HIGH_HZ, count + 1)
    bins = np.clip(np.round(edges * FFT / RATE).astype(int), 1, FFT // 2)
    # Every band gets at least one bin.
    for i in range(1, len(bins)):
        if bins[i] <= bins[i - 1]:
            bins[i] = bins[i - 1] + 1
    return bins


def main():
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    ap = argparse.ArgumentParser()
    ap.add_argument("--match", required=True)
    ap.add_argument("--bands", type=int, default=10)
    ap.add_argument("--fps", type=int, default=30)
    a = ap.parse_args()

    token = [t for t in a.match.lower().split(",") if t][:4]
    if not token or not all(re.fullmatch(r"[a-z0-9._-]{1,40}", t) for t in token):
        sys.exit("bad --match")
    count = max(4, min(24, a.bands))
    fps = max(5, min(60, a.fps))
    hop = RATE // fps  # samples per frame
    edges = band_edges(count)
    window = np.hanning(FFT).astype(np.float32)
    buf = np.zeros(FFT, dtype=np.float32)
    levels = np.zeros(count, dtype=np.float32)
    peak = 1e-3
    silent = json.dumps({"bands": [0] * count})

    while True:
        serial = find_stream(token)
        if serial is None:
            print(silent, flush=True)
            time.sleep(RESCAN_S)
            continue
        rec = subprocess.Popen(
            ["pw-record", "--target", str(serial), "--format", "s16", "--rate", str(RATE),
             "--channels", "1", "--latency", str(max(10, 1000 // fps)) + "ms", "--raw", "-"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, preexec_fn=die_with_parent)
        last_check = time.monotonic()
        try:
            while True:
                raw = rec.stdout.read(hop * 2)
                if not raw or len(raw) < 2:
                    break
                chunk = np.frombuffer(raw[: len(raw) // 2 * 2], dtype=np.int16).astype(np.float32) / 32768.0
                n = min(len(chunk), FFT)
                buf = np.roll(buf, -n)
                buf[-n:] = chunk[-n:]
                spec = np.abs(np.fft.rfft(buf * window))
                mags = np.array([spec[edges[i]:edges[i + 1]].mean() for i in range(count)], dtype=np.float32)
                # Lift the treble a little, compress, then auto-gain on a slowly
                # falling peak so quiet and loud pages both fill the slices.
                mags *= np.linspace(1.0, 2.5, count, dtype=np.float32)
                mags = np.sqrt(mags)
                peak = max(peak * 0.995, float(mags.max()), 1e-3)
                target = np.clip(mags / peak, 0, 1)
                # Fast attack, slower release.
                rise = target > levels
                levels = np.where(rise, levels + (target - levels) * 0.7, levels + (target - levels) * 0.25)
                print(json.dumps({"bands": [round(float(v), 3) for v in levels]}), flush=True)

                now = time.monotonic()
                if now - last_check > RESCAN_S:
                    last_check = now
                    # Follow the app if it moved playback to a new stream.
                    if find_stream(token) != serial:
                        break
        except (BrokenPipeError, KeyboardInterrupt, SystemExit):
            rec.kill()
            return
        finally:
            if rec.poll() is None:
                rec.kill()
                rec.wait()


if __name__ == "__main__":
    try:
        main()
    except BrokenPipeError:
        pass
