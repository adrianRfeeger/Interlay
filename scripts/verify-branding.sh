#!/usr/bin/env python3
"""Verify zero baseline product-brand matches across paths, contents, and built packages.

Derives the forbidden term from the baseline .xcodeproj filename at commit 88cf59d so
this check never reintroduces the previous product name in source control.
"""

import os
import pathlib
import re
import subprocess
import sys
import zipfile


def derive_baseline_term(root: pathlib.Path) -> str:
    tree = subprocess.check_output(
        ["git", "-C", str(root), "ls-tree", "--name-only", "88cf59d"],
        text=True,
    ).splitlines()
    proj = next((entry for entry in tree if entry.endswith(".xcodeproj")), "")
    term = proj[: -len(".xcodeproj")].strip().lower()
    if not term or term == "interlay":
        raise SystemExit("Could not derive baseline project term from 88cf59d.")
    return term


def scan_bytes(label: str, raw: bytes, pattern: re.Pattern[bytes], failures: list[str]) -> None:
    if pattern.search(raw):
        failures.append(f"content match: {label}")


def scan_archive(path: pathlib.Path, pattern: re.Pattern[bytes], term: str, failures: list[str]) -> None:
    with zipfile.ZipFile(path) as zf:
        for info in zf.infolist():
            if term in info.filename.lower():
                failures.append(f"archive entry path match: {path}:{info.filename}")
            if not info.is_dir():
                data = zf.read(info.filename)
                if pattern.search(data):
                    failures.append(f"archive entry content match: {path}:{info.filename}")


def scan_package_path(target: pathlib.Path, pattern: re.Pattern[bytes], term: str, failures: list[str]) -> None:
    if term in target.name.lower():
        failures.append(f"package name match: {target}")
    if target.is_file():
        if zipfile.is_zipfile(target):
            scan_archive(target, pattern, term, failures)
        else:
            scan_bytes(str(target), target.read_bytes(), pattern, failures)
        return
    for dirpath, dirnames, filenames in os.walk(target):
        rel_dir = os.path.relpath(dirpath, target.parent)
        if term in rel_dir.lower():
            failures.append(f"bundle directory match: {rel_dir}")
        for fn in filenames:
            full = pathlib.Path(dirpath) / fn
            rel = os.path.relpath(full, target.parent)
            if term in fn.lower():
                failures.append(f"bundle path match: {rel}")
            if full.is_symlink():
                link_target = os.readlink(full)
                if term in link_target.lower():
                    failures.append(f"bundle symlink match: {rel} -> {link_target}")
            elif full.is_file():
                if zipfile.is_zipfile(full):
                    scan_archive(full, pattern, term, failures)
                else:
                    scan_bytes(str(rel), full.read_bytes(), pattern, failures)


def main() -> int:
    root = pathlib.Path(__file__).resolve().parent.parent
    os.chdir(root)
    term = derive_baseline_term(root)
    # Exclude unrelated words beginning with the English adjective "linear".
    pattern = re.compile(rb"(?<![lL][iI])" + re.escape(term.encode("utf-8")), re.IGNORECASE)
    failures: list[str] = []

    if term in root.name.lower():
        failures.append(f"checkout directory match: {root.name}")

    # Include newly created code and patch files before they are staged.
    sources = subprocess.check_output(
        ["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z"],
        text=True,
    ).split("\0")[:-1]
    for rel in sources:
        if term in rel.lower():
            failures.append(f"tracked path match: {rel}")
        p = root / rel
        if p.is_symlink():
            link_target = os.readlink(p)
            if term in link_target.lower():
                failures.append(f"tracked symlink match: {rel} -> {link_target}")
        elif p.is_file():
            scan_bytes(rel, p.read_bytes(), pattern, failures)

    kc = root / "kdeconnect-android"
    if (kc / ".git").exists():
        status = subprocess.check_output(
            ["git", "-C", str(kc), "status", "--porcelain", "-uall"],
            text=True,
        ).splitlines()
        for line in status:
            rel = line[3:].strip()
            if not rel or rel.startswith("build/") or rel.startswith(".gradle/") or rel == "local.properties":
                continue
            if term in rel.lower():
                failures.append(f"connector path match: kdeconnect-android/{rel}")
            p = kc / rel
            if p.is_file():
                scan_bytes(f"kdeconnect-android/{rel}", p.read_bytes(), pattern, failures)

    for extra in sys.argv[1:]:
        target = pathlib.Path(extra).resolve()
        if not target.exists():
            failures.append(f"missing package target: {extra}")
            continue
        scan_package_path(target, pattern, term, failures)

    if failures:
        print(f"Found {len(failures)} legacy branding match(es):", file=sys.stderr)
        for item in failures[:50]:
            print(f"  - {item}", file=sys.stderr)
        return 1

    print(f"Branding verification passed: 0 legacy matches across {len(sources)} source paths"
          + (f" and {len(sys.argv) - 1} package target(s)." if len(sys.argv) > 1 else "."))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
