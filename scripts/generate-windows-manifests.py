#!/usr/bin/env python3
"""Generate validated Winget (v1.9.0) and Scoop manifests from Windows release assets."""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import sys
import zipfile


PACKAGE_ID = "Oars.Oars"
PUBLISHER = "Oars"
PACKAGE_NAME = "Oars"
HOMEPAGE = "https://getoars.app"
LICENSE = "MIT"
SHORT_DESCRIPTION = "Native SSH fleet manager with terminal, live monitor, SFTP, logs, VNC, and reviewed AI tools."


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def load_checksums(assets_dir: Path) -> dict[str, str]:
    sums_path = assets_dir / "SHA256SUMS"
    sums: dict[str, str] = {}
    if sums_path.exists():
        for raw in sums_path.read_text(encoding="utf-8").splitlines():
            line = raw.strip()
            if not line:
                continue
            digest, name = line.split(None, 1)
            name = name.lstrip("*").strip()
            if name in sums:
                raise ValueError(f"Duplicate checksum entry: {name}")
            sums[name] = digest.lower()
    return sums


def resolve_hash(assets_dir: Path, filename: str, sums: dict[str, str]) -> str | None:
    file_path = assets_dir / filename
    if file_path.exists():
        digest = sha256_file(file_path)
        if filename in sums and sums[filename] != digest:
            raise ValueError(f"Checksum mismatch for {filename}: expected {sums[filename]}, got {digest}")
        return digest
    return sums.get(filename)


def build_scoop_manifest(version: str, repo: str, zip_hashes: dict[str, str]) -> dict:
    base = f"https://github.com/{repo}/releases/download/v{version}"
    arch_map: dict[str, dict[str, str]] = {}
    auto_arch: dict[str, dict[str, str]] = {}

    if "x86_64" in zip_hashes:
        arch_map["64bit"] = {
            "url": f"{base}/oars-native-v{version}-windows-x86_64.zip",
            "hash": zip_hashes["x86_64"],
        }
        auto_arch["64bit"] = {
            "url": f"https://github.com/{repo}/releases/download/v$version/oars-native-v$version-windows-x86_64.zip",
        }
    if "arm64" in zip_hashes:
        arch_map["arm64"] = {
            "url": f"{base}/oars-native-v{version}-windows-arm64.zip",
            "hash": zip_hashes["arm64"],
        }
        auto_arch["arm64"] = {
            "url": f"https://github.com/{repo}/releases/download/v$version/oars-native-v$version-windows-arm64.zip",
        }
    if not arch_map:
        raise ValueError("At least one Windows portable zip (x86_64 or arm64) is required for Scoop")

    return {
        "version": version,
        "description": SHORT_DESCRIPTION,
        "homepage": HOMEPAGE,
        "license": LICENSE,
        "architecture": arch_map,
        "extract_dir": "oars-native-windows",
        "bin": [
            ["bin/oars-native.exe", "oars"],
        ],
        "shortcuts": [
            ["bin/oars-native.exe", PACKAGE_NAME],
        ],
        "checkver": {
            "github": f"https://github.com/{repo}",
        },
        "autoupdate": {
            "architecture": auto_arch,
            "hash": {
                "url": "$baseurl/SHA256SUMS",
            },
        },
    }


def build_winget_manifests(
    version: str,
    repo: str,
    exe_hashes: dict[str, str],
) -> dict[str, str]:
    base = f"https://github.com/{repo}/releases/download/v{version}"
    installers: list[str] = []

    arch_specs = [
        ("x86_64", "x64"),
        ("arm64", "arm64"),
    ]
    for arch_suffix, winget_arch in arch_specs:
        digest = exe_hashes.get(arch_suffix)
        if not digest:
            continue
        url = f"{base}/oars-native-v{version}-windows-{arch_suffix}-setup.exe"
        installers.append(
            f"- Architecture: {winget_arch}\n"
            f"  InstallerUrl: {url}\n"
            f"  InstallerSha256: {digest.upper()}"
        )

    if not installers:
        raise ValueError("At least one Windows NSIS setup.exe (x86_64 or arm64) is required for Winget")

    version_yaml = (
        "# yaml-language-server: $schema=https://aka.ms/winget-manifest.version.1.9.0.schema.json\n"
        f"PackageIdentifier: {PACKAGE_ID}\n"
        f"PackageVersion: {version}\n"
        "DefaultLocale: en-US\n"
        "ManifestType: version\n"
        "ManifestVersion: 1.9.0\n"
    )

    locale_yaml = (
        "# yaml-language-server: $schema=https://aka.ms/winget-manifest.defaultLocale.1.9.0.schema.json\n"
        f"PackageIdentifier: {PACKAGE_ID}\n"
        f"PackageVersion: {version}\n"
        "PackageLocale: en-US\n"
        f"Publisher: {PUBLISHER}\n"
        f"PublisherUrl: {HOMEPAGE}\n"
        f"PublisherSupportUrl: https://github.com/{repo}/issues\n"
        f"PackageName: {PACKAGE_NAME}\n"
        f"PackageUrl: {HOMEPAGE}\n"
        f"License: {LICENSE}\n"
        f"LicenseUrl: https://github.com/{repo}/blob/main/LICENSE\n"
        f"ShortDescription: {SHORT_DESCRIPTION}\n"
        f"ReleaseNotesUrl: https://github.com/{repo}/releases/tag/v{version}\n"
        "Tags:\n"
        "- ssh\n"
        "- terminal\n"
        "- sftp\n"
        "- vnc\n"
        "- devops\n"
        "- server-management\n"
        "ManifestType: defaultLocale\n"
        "ManifestVersion: 1.9.0\n"
    )

    installer_yaml = (
        "# yaml-language-server: $schema=https://aka.ms/winget-manifest.installer.1.9.0.schema.json\n"
        f"PackageIdentifier: {PACKAGE_ID}\n"
        f"PackageVersion: {version}\n"
        "InstallerLocale: en-US\n"
        "MinimumOSVersion: 10.0.19041.0\n"
        "InstallerType: nullsoft\n"
        "Scope: user\n"
        "InstallModes:\n"
        "- interactive\n"
        "- silent\n"
        "InstallerSwitches:\n"
        "  Silent: /S\n"
        "  SilentWithProgress: /S\n"
        "UpgradeBehavior: install\n"
        "Commands:\n"
        "- oars\n"
        "Installers:\n"
        + "\n".join(installers)
        + "\nManifestType: installer\n"
        "ManifestVersion: 1.9.0\n"
    )

    return {
        f"{PACKAGE_ID}.yaml": version_yaml,
        f"{PACKAGE_ID}.locale.en-US.yaml": locale_yaml,
        f"{PACKAGE_ID}.installer.yaml": installer_yaml,
    }


def generate(
    assets_dir: Path,
    output_dir: Path,
    version: str,
    repo: str = "onyedikachi-david/oars",
    bucket_out: Path | None = None,
) -> dict[str, Path]:
    version = version.lstrip("v").strip()
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError(f"Expected semver X.Y.Z, got: {version!r}")

    sums = load_checksums(assets_dir)
    zip_hashes: dict[str, str] = {}
    exe_hashes: dict[str, str] = {}
    for arch in ("x86_64", "arm64"):
        zh = resolve_hash(assets_dir, f"oars-native-v{version}-windows-{arch}.zip", sums)
        if zh:
            zip_hashes[arch] = zh
        eh = resolve_hash(assets_dir, f"oars-native-v{version}-windows-{arch}-setup.exe", sums)
        if eh:
            exe_hashes[arch] = eh

    output_dir.mkdir(parents=True, exist_ok=True)
    produced: dict[str, Path] = {}

    scoop = build_scoop_manifest(version, repo, zip_hashes)
    scoop_json = json.dumps(scoop, indent=2) + "\n"
    scoop_path = output_dir / f"oars-scoop-v{version}.json"
    scoop_path.write_text(scoop_json, encoding="utf-8")
    (output_dir / "oars-scoop.json").write_text(scoop_json, encoding="utf-8")
    produced["scoop"] = scoop_path

    if bucket_out is not None:
        bucket_out.parent.mkdir(parents=True, exist_ok=True)
        bucket_out.write_text(scoop_json, encoding="utf-8")
        produced["bucket"] = bucket_out

    winget_files = build_winget_manifests(version, repo, exe_hashes)
    winget_rel_dir = Path("manifests") / "o" / "Oars" / "Oars" / version
    winget_root = output_dir / "winget" / winget_rel_dir
    winget_root.mkdir(parents=True, exist_ok=True)
    for name, content in winget_files.items():
        (winget_root / name).write_text(content, encoding="utf-8")

    winget_zip = output_dir / f"oars-winget-manifests-v{version}.zip"
    with zipfile.ZipFile(winget_zip, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for name, content in winget_files.items():
            zf.writestr(str(winget_rel_dir / name), content)
    produced["winget_zip"] = winget_zip

    return produced


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="Generate Winget and Scoop manifests for Oars Windows releases.")
    parser.add_argument("--assets", required=True, type=Path, help="Directory containing Windows release artifacts (and optional SHA256SUMS)")
    parser.add_argument("--out", required=True, type=Path, help="Directory to write generated manifests")
    parser.add_argument("--version", required=True, help="Release version (e.g. 0.8.0 or v0.8.0)")
    parser.add_argument("--repo", default="onyedikachi-david/oars", help="GitHub owner/repo")
    parser.add_argument("--bucket-out", type=Path, default=None, help="Optional path to also write Scoop bucket manifest (e.g. bucket/oars.json)")
    args = parser.parse_args(argv)

    produced = generate(
        assets_dir=args.assets,
        output_dir=args.out,
        version=args.version,
        repo=args.repo,
        bucket_out=args.bucket_out,
    )
    for key, path in produced.items():
        print(f"{key}: {path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
