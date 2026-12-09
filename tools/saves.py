#!/usr/bin/env python3
"""Memory card check through the game's own menus (milestone 2, docs/game-internals.md 10e).

    python tools/saves.py [OUT] [--port N]

One session from a copy of build/rig/saves/fortbaxter (slot 1 = "1 Soldier"):
  save    "Kill Phil: Part 2" registered as the last mission passed (the save's name; a colon), then
          ACTIVATE_SAVE_MENU (script opcode 0x0260) -> Save Game -> slot 2 -> Yes (over "2 In the beginning"):
          "2 Kill Phil%3A Part 2" appears, whole
  load    pause menu -> Game -> Load Game -> slot 1 -> Yes, with trainer god mode on: slot 1 is read in full, the
          player is back in free roam
  delete  pause menu -> Game -> Delete Game -> slot 2 -> Yes: the slot file and its card-order entry are gone
  backup  the card was zipped into <data>/backups/auto-*.zip before the delete: the deleted slot is in it
Screenshots after every key press go to OUT (default build/saves); OUT/results.json holds the checks. Exit code 1
when one fails. Menu keys (CONTROLS.md): Shift = Cross, Escape = Start, arrows = D-pad.
"""
import argparse
import glob
import json
import os
import shutil
import sys
import time
import zipfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rig  # noqa: E402

ROOT = rig.ROOT
FOLDER = ("mc0", "BASLUS-21590GTA40001")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("out", nargs="?", default=os.path.join(ROOT, "build", "saves"))
    ap.add_argument("--port", type=int, default=47640)
    a = ap.parse_args()
    out = os.path.abspath(a.out)
    os.makedirs(out, exist_ok=True)
    data = os.path.join(out, "data")
    folder = os.path.join(data, *FOLDER)
    seed = os.path.join(out, "seed")
    rig.copy_card(os.path.join(rig.default_save(), "mc0"), os.path.join(seed, "mc0"))
    if os.path.isdir(os.path.join(data, "backups")):
        shutil.rmtree(os.path.join(data, "backups"))
    g = rig.Game.start(save=seed, name="saves", data_dir=data, port=a.port)
    shots = [0]

    def keys(tag, *seq):
        """KEY[@seconds to wait after], a screenshot after each"""
        for k in seq:
            key, _, wait = k.partition("@")
            g.cmd("press %s 150" % key)
            time.sleep(float(wait or 1.5))
            shots[0] += 1
            g.cmd("screenshot " + os.path.join(out, "%02d_%s_%s.png" % (shots[0], tag, key)))

    def slot_files():
        return sorted(f for f in os.listdir(folder) if f[:1].isdigit())

    def log_text():
        return open(g.log_path, errors="replace").read()

    checks = {}
    try:
        g.wait_ingame()
        _, saved_pos, _ = g.player()  # where the card's save put the player
        before = slot_files()
        # save: named after the last mission passed - REGISTER_MISSION_PASSED (0x01EB) "REN_C05", "Kill Phil: Part 2".
        # The menu opens on "Save Game"; the slot list starts on Cancel, two down is slot 2
        g.cmd("scm " + (rig.Scm.op(0x01EB) + b"\x0aREN_C05\x00" + rig.Scm.end()).hex())
        g.cmd("scm " + (rig.Scm.op(0x0260) + rig.Scm.end()).hex())
        time.sleep(3)
        keys("save", "Shift@3", "Down", "Down", "Shift@3", "Up", "Shift@12", "Shift@4")
        new = [f for f in slot_files() if f not in before]
        checks["save"] = {"ok": new == ["2 Kill Phil%3A Part 2"] and
                          os.path.getsize(os.path.join(folder, new[0])) == 98304, "new_files": new}
        # load slot 1 (Map -> Brief -> Game tab), from the other end of the map: the load must bring the player back.
        # Trainer god mode on first: its tick script's slot is one the load fills with the save's scripts, which the
        # trainer once took for its own and cancelled - the load then hung on "Loading..." (game-internals.md 11d)
        g.teleport(575.0, 175.0, -100.0)
        g.cmd("trainer toggle god 1")
        time.sleep(4)
        mark = len(log_text())
        keys("load", "Escape@3", "Right", "Right", "Shift@2", "Shift@3", "Down", "Shift@3", "Up", "Shift@15")
        # the runtime's [MC] lines reach the log through a buffered stdout (maybe only at exit): the player being
        # back where the save put them is the check (a hung load leaves him at INITPLA's start); the full read is
        # reported when the log already has it
        tail = log_text()[mark:]
        read_full = "'/BASLUS-21590GTA40001/1 Soldier' flags=0x1" in tail and "result=98300" in tail
        _, pos, mission = g.player()
        back = abs(pos[0] - saved_pos[0]) < 30 and abs(pos[1] - saved_pos[1]) < 30
        checks["load"] = {"ok": back and not mission, "back_at_save": back, "slot1_read_logged": read_full,
                          "trainer_slot_taken_by_load": "[rig] script slot" in tail, "mission_running": mission,
                          "pos": pos, "saved_pos": saved_pos}
        # delete slot 2 (the Game tab again: Load, New, Delete)
        keys("delete", "Escape@3", "Right", "Right", "Shift@2", "Down", "Down", "Shift@3", "Down", "Down", "Shift@3",
             "Up", "Shift@8", "Shift@3", "F@2", "F@2", "F@2")
        order = open(os.path.join(folder, ".ps2x-order")).read().split("\n")
        left = [f for f in slot_files() if f.startswith("2 ")]
        checks["delete"] = {"ok": not left and not any(o.startswith("2 ") for o in order), "left": left}
        backups = sorted(glob.glob(os.path.join(data, "backups", "auto-*.zip")))
        held = []
        if backups:
            with zipfile.ZipFile(backups[-1]) as z:
                held = [n.rsplit("/", 1)[-1] for n in z.namelist() if n.rsplit("/", 1)[-1][:1].isdigit()]
        checks["backup"] = {"ok": "2 Kill Phil%3A Part 2" in held, "zips": [os.path.basename(b) for b in backups],
                            "slots_in_newest": held}
    finally:
        g.quit()
    json.dump(checks, open(os.path.join(out, "results.json"), "w"), indent=1)
    for k, v in checks.items():
        print("%-7s %s %s" % (k, "ok" if v["ok"] else "FAIL", {x: y for x, y in v.items() if x != "ok"}))
    return 0 if checks and all(v["ok"] for v in checks.values()) and len(checks) == 4 else 1


if __name__ == "__main__":
    sys.exit(main())
