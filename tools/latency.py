#!/usr/bin/env python3
"""Input-to-screen delay on Metal (docs/PERFORMANCE.md, "Apple Silicon: input to screen").

    python3 tools/latency.py [OUT] [--seconds 30] [--fps 60] [--vsync 1] [--fullscreen] [--hidden] [ENV=VAL ...]

Starts the game with PS2X_RHI_STATS=1 (the Metal backend's timing line every 5 s: input to GPU done, input to screen,
GPU done to screen, GPU ms, drawable wait; and gs_hw's split of the part before the GPU), from the Fort Baxter card
copy or a new game, puts the player at the bench's first city spot at noon, and reads `--seconds` of reports. The
window is shown (a hidden run has no layer and nothing is presented: only the GPU numbers then). Frame-rate
independent timing (the players' default) at --fps; --vsync 0 / 1 / 2 is Display > Vertical sync (off, on, tearing).
PS2X_FRAME_STATS=0: no per-frame readback (it waits for the GPU every frame). Writes OUT/latency.json (OUT defaults to
build/latency/<fps>fps_vsync<v>) and prints the median of each report's p50 / p95.

"input" is the pad read of the frame that drew the picture on screen (since 2026-12-09; before, the newest frame's,
which undercounted by a game frame while the previous frame's picture was shown - docs/PERFORMANCE.md 35). The early
picture's counters are printed too; PS2X_HW_EARLY_PICTURE=0 measures the game as it was (a picture a frame later).
"""
import argparse
import json
import os
import re
import statistics
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import regress  # noqa: E402
import rig  # noqa: E402

ROOT = rig.ROOT
SPOT = (575.0, 175.0, 0.0)  # bench.py's first city spot
FIELDS = ("input to GPU done", "input to screen", "GPU done to screen", "GPU", "drawable wait", "shown after target")
TIMING = re.compile(r"\[rhi\] metal timing ms: (.*); not shown (\d+)")
STAGES = re.compile(r"\[gs-hw\] input delay by stage: input -> queued ([\d.]+) ms .*queued -> taken ([\d.]+) ms")
SUMMARY = re.compile(r"avg (-?[\d.]+) p50 (-?[\d.]+) p95 (-?[\d.]+) max (-?[\d.]+) \((\d+)\)")


def parse(text):
    """The reports in a piece of the log: a list of {field: {avg, p50, p95, max, n}} and the stage splits."""
    reports, stages = [], []
    for line in text.splitlines():
        m = TIMING.search(line)
        if m:
            row = {"not_shown": int(m.group(2))}
            for part in m.group(1).split("; "):
                for field in FIELDS:
                    if part.startswith(field + " "):
                        s = SUMMARY.search(part[len(field):])
                        if s:
                            row[field] = {"avg": float(s.group(1)), "p50": float(s.group(2)), "p95": float(s.group(3)),
                                          "max": float(s.group(4)), "n": int(s.group(5))}
            reports.append(row)
        m = STAGES.search(line)
        if m:
            stages.append({"to_queue": float(m.group(1)), "in_queue": float(m.group(2))})
    return reports, stages


def median_of(reports, field, key):
    values = [r[field][key] for r in reports if field in r]
    return round(statistics.median(values), 2) if values else None


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("out", nargs="?")
    ap.add_argument("--seconds", type=float, default=30.0)
    ap.add_argument("--fps", type=int, default=60, help="the frame cap (VCS_FPS); 0 = display refresh")
    ap.add_argument("--vsync", type=int, default=1, help="Display > Vertical sync: 0 off, 1 on, 2 tearing")
    ap.add_argument("--fullscreen", action="store_true")
    ap.add_argument("--hidden", action="store_true", help="no window (GPU numbers only)")
    ap.add_argument("--name", default="latency")
    a, rest = ap.parse_known_args()
    pairs = [p for p in rest if "=" in p]
    if a.out and "=" in a.out:
        pairs.append(a.out)
        a.out = None
    out = a.out or os.path.join(ROOT, "build", "latency", "%sfps_vsync%d%s" % (a.fps or "refresh", a.vsync,
                                                                              "_full" if a.fullscreen else ""))
    # --fps 0: the cap "Display refresh" (vcs::kCapRefresh = -1, src/game/vcs_framerate.h)
    env = {"PS2X_RHI_STATS": "1", "PS2X_FRAME_STATS": "0", "VCS_TIMING": "1", "VCS_VSYNC": str(a.vsync),
           "VCS_FPS": str(a.fps if a.fps else -1), "VCS_FULLSCREEN": "1" if a.fullscreen else "0"}
    if not a.hidden:
        env["VCS_TEST_VISIBLE"] = "1"
        env["PS2X_WINDOW_ON_TOP"] = "1"  # macOS presents nothing for a covered window
    env.update(dict(p.split("=", 1) for p in pairs))
    save = rig.default_save()
    have_save = os.path.isdir(os.path.join(save, "mc0"))
    g = rig.Game.start(save=save if have_save else None, name=a.name, port=47670,
                       data_dir=os.path.join(ROOT, "build", "latency", "data"), env=env)
    try:
        if have_save:
            g.wait_ingame()
        else:
            g.new_game()
        g.set_time(12)
        g.weather(0)
        g.invincible()
        g.teleport(SPOT[0], SPOT[1], -100.0, heading=SPOT[2])
        time.sleep(8.0)
        mark = os.path.getsize(g.log_path)
        time.sleep(a.seconds + 1.0)
        with open(g.log_path, errors="replace") as f:
            f.seek(mark)
            text = f.read()
    finally:
        g.quit()
    reports, stages = parse(text)
    result = {"env": env, "reports": reports, "stages": stages, "median": {}}
    for field in FIELDS:
        result["median"][field] = {"p50": median_of(reports, field, "p50"), "p95": median_of(reports, field, "p95")}
    if stages:
        result["median"]["stages"] = {k: round(statistics.median(s[k] for s in stages), 2) for k in ("to_queue", "in_queue")}
    os.makedirs(out, exist_ok=True)
    with open(os.path.join(out, "latency.json"), "w", encoding="utf-8") as f:
        json.dump(result, f, indent=1)
    print("[latency] %d reports, %s" % (len(reports), os.path.relpath(out, ROOT)))
    for field in FIELDS:
        m = result["median"][field]
        print("  %-20s p50 %6s ms   p95 %6s ms" % (field, m["p50"], m["p95"]))
    if stages:
        print("  before the GPU: input -> queued %.1f ms, queued -> taken %.1f ms" %
              (result["median"]["stages"]["to_queue"], result["median"]["stages"]["in_queue"]))
    print("  frames not shown: %d" % sum(r.get("not_shown", 0) for r in reports))
    early = regress.early_picture(g.log_path)
    result["early_picture"] = early
    with open(os.path.join(out, "latency.json"), "w", encoding="utf-8") as f:
        json.dump(result, f, indent=1)
    print("  early picture: %d frames shown at once, %d kept, %d back to the displayed buffer, %d changed before the copy" %
          (early["shown_at_once"], early["kept"], early["fallbacks"], early["changed"]))
    if not a.hidden and result["median"]["input to screen"]["p50"] is None:
        # macOS presents nothing for a window that is fully covered (or on another Space): no presentation times then
        print("[latency] no presentation times: was the game's window covered or on another Space?")
    return 0 if reports else 1



if __name__ == "__main__":
    sys.exit(main())
