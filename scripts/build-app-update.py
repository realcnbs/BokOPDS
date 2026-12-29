#!/usr/bin/env python3
"""Sign a Lua-only release locally. Device builds only need --base-id."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
OVERLAY = ROOT / "reader-shell/overlay"
APP = OVERLAY / "frontend/apps/bokopds"
MODULES = ("main", "shell", "catalog_service", "secure_http", "book_validation", "kepub_converter")


def base_id():
    # A change outside the replaceable modules requires a manual installation.
    files = [ROOT / path for path in (
        "reader-shell/runtime.lock", "scripts/assemble-reader-shell-device.sh",
        "device-runtime/launch.sh", "device-hook/Makefile",
        "device-hook/generated/compatibility_profiles.h", "device-hook/src/bokopds_hook.cc",
        "vendor/NickelHook/NickelHook.mk", "vendor/NickelHook/NickelHook.h",
        "vendor/NickelHook/nh.c", "vendor/NickelHook/nhplugin.h",
        "assets/menu-book.png", "assets/menu-book-active.png",
    )]
    modules = {APP / (name + ".lua") for name in MODULES}
    files.extend(p for p in OVERLAY.rglob("*") if p.is_file() and p not in modules)
    digest = hashlib.sha256()
    for path in sorted(files):
        digest.update(path.relative_to(ROOT).as_posix().encode() + b"\0")
        digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def sign(payload, key):
    public = subprocess.check_output(["openssl", "pkey", "-in", key, "-pubout", "-outform", "DER"])
    expected = bytes.fromhex((OVERLAY / "app-update.pub").read_text())
    if public != bytes.fromhex("302a300506032b6570032100") + expected or len(expected) != 32:
        raise ValueError("Signing key does not match the public key in the manual installation")
    body = json.dumps(payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
    if len(body) + 64 > 1024 * 1024:
        raise ValueError("App update exceeds 1 MiB")
    with tempfile.NamedTemporaryFile() as f:
        f.write(body)
        f.flush()
        signature = subprocess.check_output([
            "openssl", "pkeyutl", "-sign", "-rawin", "-inkey", key, "-in", f.name])
    if len(signature) != 64:
        raise ValueError("Unexpected signature length")
    return signature + body


def package():
    version = (ROOT / "VERSION").read_text().strip()
    if not re.fullmatch(r"(?:0|[1-9][0-9]{0,5})(?:\.(?:0|[1-9][0-9]{0,5})){2}", version):
        raise ValueError("Expected a stable major.minor.patch version")
    devices = json.loads((ROOT / "compatibility.json").read_text())["devices"]
    targets = {t["id"]: True for device in devices for t in device["targets"] if t["enabled"]}
    return {"base": base_id(), "version": version, "targets": targets,
            "modules": {name: (APP / (name + ".lua")).read_text() for name in MODULES}}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--base-id", action="store_true")
    mode.add_argument("--key", type=Path, help="Local Ed25519 private key, outside the repository")
    args = parser.parse_args()
    if args.base_id:
        print(base_id())
    else:
        bundle = package()
        artifact = ROOT / "dist" / ("BokOPDS-app-" + bundle["base"] + ".bin")
        artifact.parent.mkdir(exist_ok=True)
        artifact.write_bytes(sign(bundle, args.key))
        print(artifact)
