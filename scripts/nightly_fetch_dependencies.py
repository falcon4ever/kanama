#!/usr/bin/env python3
"""Warm the nightly's Gradle dependencies without retrying already successful stages.

Only repository/download failures are retried. A missing artifact needs a refresh
to clear Gradle's negative cache; a 429 needs time, without revalidating every
cached artifact. The workflow bounds the whole operation with a step timeout.
"""

from __future__ import annotations

import os
from pathlib import Path
import random
import re
import shutil
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
ATTEMPTS = 3


def repair_ndk(output: str) -> bool:
    """Remove only an incomplete version directory inside the runner's Android SDK.

    AGP creates this directory before downloading. After a truncated download its
    next invocation fails CXX1101 instead of attempting installation again.
    """
    match = re.search(r"NDK at (.+?) did not have a source\.properties file", output)
    sdk = os.environ.get("ANDROID_HOME")
    if not match or not sdk:
        return False
    ndk = Path(match[1])
    versions = Path(sdk).resolve() / "ndk"
    if (not ndk.is_absolute() or not re.fullmatch(r"\d+(?:\.\d+)+", ndk.name)
            or ndk.is_symlink() or ndk.resolve().parent != versions
            or not ndk.is_dir() or (ndk / "source.properties").exists()):
        return False
    print(f"Removing incomplete NDK installation: {ndk}", flush=True)
    shutil.rmtree(ndk)
    return True


def retry_kind(output: str) -> str | None:
    # Gradle words it "Received status code 429 from server: Too Many Requests"; a bare "429" (a line number, a
    # hash) is not a throttle, and retrying an ordinary build failure would cost minutes before it fails anyway.
    if re.search(r"status code 429\b", output) or "Too Many Requests" in output:
        return "download"
    if "Could not find " in output or ("Plugin [id:" in output and "was not found" in output):
        return "missing"
    if any(text in output for text in (
        "Could not GET ", "Could not HEAD ", "Could not get resource ",
        "Premature EOF", "Read timed out", "Connection reset", "Connection timed out",
    )):
        return "download"
    return None


def fetch_stage(name: str, command: list[str]) -> int:
    refresh = False
    for attempt in range(ATTEMPTS):
        print(f"== {name}: attempt {attempt + 1}/{ATTEMPTS}", flush=True)
        args = command + (["--refresh-dependencies"] if refresh else [])
        result = subprocess.run(args, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        print(result.stdout, end="", flush=True)
        if result.returncode == 0:
            return 0
        if attempt == ATTEMPTS - 1:
            return result.returncode
        repaired = repair_ndk(result.stdout)
        kind = retry_kind(result.stdout)
        if not repaired and kind is None:
            print(f"{name}: build failure is not a retryable download failure", flush=True)
            return result.returncode
        refresh = kind == "missing" and not repaired
        delay = 60 * (2 ** attempt) + random.uniform(0, 30)
        print(f"{name}: retrying this stage in {delay:.0f}s"
              + ("; clearing Gradle's missing-artifact cache" if refresh else ""), flush=True)
        time.sleep(delay)
    raise AssertionError("unreachable")


def main() -> int:
    init = str(ROOT / "scripts/resolve_build_dependencies.init.gradle.kts")
    stages = [
        ("Android build dependencies", ["./gradlew", "-q", "--init-script", init,
                                        "-p", "android/godot-plugin", "resolveBuildDependencies"]),
        ("Root build dependencies", ["./gradlew", "-q", "--init-script", init, "resolveBuildDependencies"]),
        ("Example addon", ["./gradlew", "-q", "syncExampleAddonJar"]),
    ]
    for name, command in stages:
        result = fetch_stage(name, command)
        if result != 0:
            return result
    return 0


if __name__ == "__main__":
    sys.exit(main())
