#!/usr/bin/env python3
"""Download bundled optional apps (F-Droid, Aurora Store, Google Play Services,
and Google Play Store) into vendor/graphium/download/.

Usage (from the AOSP root):
    ./script/download-apps.py
"""

import json
import os
import shutil
import subprocess
import urllib.request

ROOT_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
DOWNLOAD_DIR = os.path.join(ROOT_DIR, "vendor", "graphium", "download")
GRAPHENE_REPO_URL = "https://apps.grapheneos.org"
METADATA_URL = f"{GRAPHENE_REPO_URL}/metadata.1.0.sjson"


def find_brotli() -> str | None:
    for rel in (
        "prebuilts/build-tools/linux-x86/bin/brotli",
        "prebuilts/build-tools/linux_musl-x86/bin/brotli",
        "out/host/linux-x86/bin/brotli",
    ):
        candidate = os.path.join(ROOT_DIR, rel)
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return shutil.which("brotli")


def fetch_bytes(url: str) -> bytes:
    req = urllib.request.Request(url, headers={"User-Agent": "GraphiumOS-Downloader/1.0"})
    with urllib.request.urlopen(req, timeout=60) as resp:
        return resp.read()


def decompress_br(br_path: str, brotli_bin: str | None) -> str:
    out_path = br_path[:-3]
    if brotli_bin:
        subprocess.run([brotli_bin, "-d", "-f", br_path, "-o", out_path], check=True)
        os.remove(br_path)
        return out_path
    import brotli  # type: ignore

    with open(br_path, "rb") as f_in, open(out_path, "wb") as f_out:
        f_out.write(brotli.decompress(f_in.read()))
    os.remove(br_path)
    return out_path


def main() -> None:
    os.makedirs(DOWNLOAD_DIR, exist_ok=True)
    brotli_bin = find_brotli()

    # 1. F-Droid
    fdroid_dest = os.path.join(DOWNLOAD_DIR, "F-Droid.apk")
    print("Downloading F-Droid.apk ...")
    with open(fdroid_dest, "wb") as f:
        f.write(fetch_bytes("https://f-droid.org/F-Droid.apk"))

    # 2. Aurora Store (via F-Droid API)
    print("Fetching Aurora Store version ...")
    aurora_info = json.loads(
        fetch_bytes("https://f-droid.org/api/v1/packages/com.aurora.store").decode("utf-8")
    )
    aurora_vc = aurora_info["suggestedVersionCode"]
    aurora_dest = os.path.join(DOWNLOAD_DIR, "AuroraStore.apk")
    print(f"Downloading AuroraStore.apk (v{aurora_vc}) ...")
    with open(aurora_dest, "wb") as f:
        f.write(fetch_bytes(f"https://f-droid.org/repo/com.aurora.store_{aurora_vc}.apk"))

    # 3. Google Play Services (com.google.android.gms) & Play Store (com.android.vending)
    print(f"Fetching metadata from {METADATA_URL} ...")
    raw = fetch_bytes(METADATA_URL)
    meta = json.loads(raw[:-102].decode("utf-8"))
    repo_pkgs = meta.get("packages", {})

    for pkg_name in ("com.google.android.gms", "com.android.vending"):
        pkg = repo_pkgs.get(pkg_name)
        if not pkg:
            raise RuntimeError(f"Package {pkg_name} missing from {METADATA_URL}")
        variants = pkg["variants"]
        version_code = max(variants.keys(), key=lambda v: int(v))
        apks = variants[version_code]["apks"]
        pkg_dir = os.path.join(DOWNLOAD_DIR, pkg_name)
        os.makedirs(pkg_dir, exist_ok=True)
        print(f"Downloading {pkg_name} v{version_code} ({len(apks)} APKs) ...")
        for apk_name in apks:
            br_url = f"{GRAPHENE_REPO_URL}/packages/{pkg_name}/{version_code}/{apk_name}.br"
            br_dest = os.path.join(pkg_dir, f"{apk_name}.br")
            try:
                data = fetch_bytes(br_url)
                with open(br_dest, "wb") as f:
                    f.write(data)
                decompress_br(br_dest, brotli_bin)
            except Exception:
                raw_url = f"{GRAPHENE_REPO_URL}/packages/{pkg_name}/{version_code}/{apk_name}"
                raw_dest = os.path.join(pkg_dir, apk_name)
                with open(raw_dest, "wb") as f:
                    f.write(fetch_bytes(raw_url))

    print(f"Done. Bundled apps saved in {DOWNLOAD_DIR}")


if __name__ == "__main__":
    main()
