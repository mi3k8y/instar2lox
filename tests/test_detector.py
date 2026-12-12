#!/usr/bin/env python3
# Smoke test of the bundled detector binary for the CPU this test runs on.
# Usage: python3 tests/test_detector.py
import json
import os
import platform
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ARCH = {"x86_64": "x86_64", "amd64": "x86_64", "aarch64": "aarch64", "arm64": "aarch64",
        "armv7l": "armv7", "armv8l": "armv7"}.get(platform.machine().lower())
if not ARCH:
    print("SKIP: no detector for", platform.machine())
    sys.exit(0)
BIN = os.path.join(ROOT, "bin", "detect", ARCH, "i2l-detect")
MODEL = os.path.join(ROOT, "bin", "detect", "model")


def run(*args):
    p = subprocess.run([BIN, "--model", MODEL] + list(args), capture_output=True, text=True, timeout=300)
    return p.returncode, json.loads(p.stdout)


failed = 0


def check(name, cond):
    global failed
    print(("PASS " if cond else "FAIL ") + name)
    failed += 0 if cond else 1


rc, r = run("--selftest")
check("selftest runs", rc == 0 and r.get("ok") == 1 and r.get("regions") == 7)
check("selftest finds nothing in a flat image", r.get("objects") == 0)

rc, r = run("/nonexistent/image.jpg")
check("missing image is reported, not fatal", rc == 0 and r["ok"] == 1 and r["images"][0]["ok"] == 0)
check("no object without image", r["person"] == 0 and r["vehicle"] == 0 and r["animal"] == 0)

rc, r = run("--ref", "/nonexistent/ref.jpg", "/nonexistent/image.jpg")
check("missing reference image is not fatal", rc == 0 and r["ok"] == 1 and r["ref"] == 0)

rc, r = run()
check("no arguments gives an error", rc != 0 and r["ok"] == 0)

p = subprocess.run([BIN, "--model", "/nonexistent"] + ["--selftest"], capture_output=True, text=True)
check("missing model gives an error", p.returncode != 0 and json.loads(p.stdout)["ok"] == 0)

print("%d failed" % failed)
sys.exit(1 if failed else 0)
