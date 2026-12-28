#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Build and stage the arm64e event-driven unixnu-power-bridge LaunchDaemon."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess

ROOT = Path(__file__).resolve().parent


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("target", choices=("macos27", "host"))
    parser.add_argument("--asan", action="store_true", help="Compile with ASan and UBSan (host testing)")
    parser.add_argument("--pagesize", type=int, choices=(4096, 16384),
                        default=int(os.environ.get("UNIXNU_PAGE_SIZE", "4096")),
                        help="Codesign page size in bytes (4096 or 16384)")
    args = parser.parse_args()

    out = args.output.resolve()
    (out / "bin").mkdir(parents=True, exist_ok=True)
    (out / "daemons").mkdir(parents=True, exist_ok=True)
    (out / "agents").mkdir(parents=True, exist_ok=True)

    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()

    def compile_and_sign(name: str, src_name: str, frameworks: list[str]) -> tuple[Path, str, str]:
        binary = out / "bin" / name
        cmd = [
            "xcrun",
            "--sdk",
            "macosx",
            "clang",
            "-isysroot",
            sdk,
            "-fobjc-arc",
            "-fstack-protector-strong",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-Wl,-fatal_warnings",
        ]
        if args.target == "macos27":
            cmd.extend(["-target", "arm64e-apple-macos27.0", "-Wl,-no_inits"])
        if args.asan:
            cmd.extend(["-O1", "-g", "-fsanitize=address,undefined", "-fno-sanitize-recover=all"])
        else:
            cmd.append("-O2")
            if args.target == "host":
                cmd.append("-Wl,-no_inits")
        for fw in frameworks:
            cmd.extend(["-framework", fw])
        cmd.extend([str(ROOT / src_name), "-o", str(binary)])
        subprocess.run(cmd, check=True)

        archs = subprocess.check_output(["lipo", "-archs", str(binary)], text=True).strip()
        if args.target == "macos27" and archs != "arm64e":
            raise SystemExit(f"expected arm64e binary for {name}, got: {archs}")

        if not args.asan:
            otool = subprocess.check_output(["otool", "-l", str(binary)], text=True)
            if "__mod_init_func" in otool:
                raise SystemExit(f"{name} unexpectedly contains __mod_init_func")

        subprocess.run(
            [
                "codesign",
                "--force",
                "--sign",
                "-",
                "--pagesize",
                str(args.pagesize),
                "--identifier",
                f"org.unixnu.{name.removeprefix('unixnu-')}",
                str(binary),
            ],
            check=True,
        )
        subprocess.run(["codesign", "--verify", "--strict", str(binary)], check=True)
        detail = subprocess.run(
            ["codesign", "--display", "--verbose=4", str(binary)],
            check=True,
            capture_output=True,
            text=True,
        ).stderr
        match = re.search(r"^CDHash=([0-9a-f]{40})$", detail, re.M)
        if not match:
            raise SystemExit(f"signed {name} has no CDHash")
        return binary, archs, match[1]

    binary, archs, pb_cdhash = compile_and_sign(
        "unixnu-power-bridge",
        "unixnu-power-bridge.m",
        ["Foundation", "CoreFoundation", "IOKit", "SystemConfiguration"],
    )
    lpm_binary, lpm_archs, lpm_cdhash = compile_and_sign(
        "unixnu-lpm-refresh",
        "unixnu-lpm-refresh.m",
        ["Foundation", "CoreFoundation", "CoreGraphics"],
    )
    if lpm_archs != archs:
        raise SystemExit(f"architecture mismatch: {archs} vs {lpm_archs}")

    rot_binary, rot_archs, rot_cdhash = compile_and_sign(
        "unixnu-auto-rotate",
        "unixnu-auto-rotate.m",
        ["Foundation", "CoreFoundation", "CoreGraphics", "IOKit"],
    )
    if rot_archs != archs:
        raise SystemExit(f"architecture mismatch: {archs} vs {rot_archs}")

    perfd_binary, perfd_archs, perfd_cdhash = compile_and_sign(
        "unixnu-perfd",
        "unixnu-perfd.m",
        ["Foundation"],
    )
    if perfd_archs != archs:
        raise SystemExit(f"architecture mismatch: {archs} vs {perfd_archs}")

    perf_binary, perf_archs, perf_cdhash = compile_and_sign(
        "unixnu-perf",
        "unixnu-perf.m",
        ["Foundation"],
    )
    if perf_archs != archs:
        raise SystemExit(f"architecture mismatch: {archs} vs {perf_archs}")

    plist_src = ROOT / "org.unixnu.power-bridge.plist"
    plist_dst = out / "daemons/org.unixnu.power-bridge.plist"
    plist_data = plistlib.loads(plist_src.read_bytes())
    if plist_data.get("Label") != "org.unixnu.power-bridge":
        raise SystemExit(f"unexpected LaunchDaemon label: {plist_data.get('Label')!r}")
    shutil.copy2(plist_src, plist_dst)
    plist_dst.chmod(0o644)

    perf_plist_src = ROOT / "org.unixnu.perf-control.plist"
    perf_plist_dst = out / "daemons/org.unixnu.perf-control.plist"
    perf_plist_data = plistlib.loads(perf_plist_src.read_bytes())
    if perf_plist_data.get("Label") != "org.unixnu.perf-control":
        raise SystemExit(f"unexpected LaunchDaemon label: {perf_plist_data.get('Label')!r}")
    shutil.copy2(perf_plist_src, perf_plist_dst)
    perf_plist_dst.chmod(0o644)

    agent_src = ROOT / "org.unixnu.lpm-refresh.plist"
    agent_dst = out / "agents/org.unixnu.lpm-refresh.plist"
    agent_data = plistlib.loads(agent_src.read_bytes())
    if agent_data.get("Label") != "org.unixnu.lpm-refresh":
        raise SystemExit(f"unexpected LaunchAgent label: {agent_data.get('Label')!r}")
    if agent_data.get("LimitLoadToSessionType") != "Aqua":
        raise SystemExit("LaunchAgent org.unixnu.lpm-refresh must set LimitLoadToSessionType=Aqua")
    shutil.copy2(agent_src, agent_dst)
    agent_dst.chmod(0o644)

    rot_agent_src = ROOT / "org.unixnu.auto-rotate.plist"
    rot_agent_dst = out / "agents/org.unixnu.auto-rotate.plist"
    rot_agent_data = plistlib.loads(rot_agent_src.read_bytes())
    if rot_agent_data.get("Label") != "org.unixnu.auto-rotate":
        raise SystemExit(f"unexpected LaunchAgent label: {rot_agent_data.get('Label')!r}")
    if rot_agent_data.get("LimitLoadToSessionType") != "Aqua":
        raise SystemExit("LaunchAgent org.unixnu.auto-rotate must set LimitLoadToSessionType=Aqua")
    shutil.copy2(rot_agent_src, rot_agent_dst)
    rot_agent_dst.chmod(0o644)

    report = {
        "built": True,
        "target": args.target,
        "arch": archs,
        "asan": args.asan,
        "page_size": args.pagesize,
        "cdhash": pb_cdhash,
        "lpm_refresh_cdhash": lpm_cdhash,
        "auto_rotate_cdhash": rot_cdhash,
        "perfd_cdhash": perfd_cdhash,
        "perf_cdhash": perf_cdhash,
        "files": {
            "bin/unixnu-power-bridge": hashlib.sha256(binary.read_bytes()).hexdigest(),
            "daemons/org.unixnu.power-bridge.plist": hashlib.sha256(plist_dst.read_bytes()).hexdigest(),
            "bin/unixnu-lpm-refresh": hashlib.sha256(lpm_binary.read_bytes()).hexdigest(),
            "agents/org.unixnu.lpm-refresh.plist": hashlib.sha256(agent_dst.read_bytes()).hexdigest(),
            "bin/unixnu-auto-rotate": hashlib.sha256(rot_binary.read_bytes()).hexdigest(),
            "agents/org.unixnu.auto-rotate.plist": hashlib.sha256(rot_agent_dst.read_bytes()).hexdigest(),
            "bin/unixnu-perfd": hashlib.sha256(perfd_binary.read_bytes()).hexdigest(),
            "daemons/org.unixnu.perf-control.plist": hashlib.sha256(perf_plist_dst.read_bytes()).hexdigest(),
            "bin/unixnu-perf": hashlib.sha256(perf_binary.read_bytes()).hexdigest(),
        },
    }
    (out / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
