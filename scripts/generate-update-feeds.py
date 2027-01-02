"""Generate authenticated Sparkle feeds only from complete release artifacts."""
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import uuid
import xml.etree.ElementTree as ET


def assert_signing_key(sparkle, key, expected_public):
    """Derive the key with Sparkle itself, then compare the embedded trust root."""
    decoded = base64.b64decode(key.strip(), validate=True)
    if len(decoded) not in (32, 64):
        raise ValueError("Invalid update signing key")
    account = "app.getoars.sign-check." + uuid.uuid4().hex
    try:
        with tempfile.TemporaryDirectory(prefix="oars-key-check-") as directory:
            private = Path(directory) / "key"
            private.write_text(key)
            private.chmod(0o600)
            subprocess.run([str(sparkle / "bin/generate_keys"), "--account", account, "-f", str(private)],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            public = subprocess.check_output([str(sparkle / "bin/generate_keys"), "--account", account, "-p"], text=True).strip()
            if public != expected_public.strip():
                raise ValueError("SPARKLE_PRIVATE_KEY does not match the app's embedded public key")
    finally:
        subprocess.run(["security", "delete-generic-password", "-a", account], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def release_notes(changelog, version):
    """Select only this release's notes, as bounded plain text for the signed feed."""
    match = re.search(r"^## \[?" + re.escape(version) + r"(?:\]|\s|$)[^\n]*\n(.*?)(?=^## |\Z)", changelog, re.M | re.S)
    if not match:
        return ""
    text = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", match.group(1))
    text = re.sub(r"^#{1,6} +", "", text, flags=re.M).replace("**", "")
    return text.strip().encode("utf-8")[:3500].decode("utf-8", errors="ignore")


# Packages the native app can install over itself.
NATIVE_PACKAGES = (
    "windows-x86_64.msi", "windows-x86_64-setup.exe", "windows-arm64.msi", "windows-arm64-setup.exe",
    "macos-arm64.zip", "macos-x86_64.zip", "linux-x86_64.tar.gz", "linux-arm64.tar.gz",
)


def native_payload(assets, sums, version, notes):
    """Describe the native packages exactly as the app's updater expects them."""
    packages = []
    for suffix in NATIVE_PACKAGES:
        name = f"oars-native-v{version}-{suffix}"
        packages.append({"name": name, "size": (assets / name).stat().st_size, "sha256": sums[name]})
    return json.dumps({"schema_version": 1, "version": version, "notes": notes, "assets": packages})


def sign_native_feed(payload, sparkle, key, directory):
    """The app checks this signature over the payload's exact bytes."""
    path = Path(directory) / "native-payload.json"
    path.write_bytes(payload.encode("utf-8"))
    tool = [str(sparkle / "bin/sign_update"), "--ed-key-file", "-"]
    signature = subprocess.run([*tool, "-p", str(path)], input=key, text=True, check=True, stdout=subprocess.PIPE).stdout.strip()
    if len(base64.b64decode(signature, validate=True)) != 64:
        raise ValueError("Sparkle did not sign the native update feed")
    subprocess.run([*tool, "--verify", str(path), signature], input=key, text=True, check=True)
    return json.dumps({"payload": payload, "signature": signature}) + "\n"


def generate(assets, sparkle, output, version, key):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Expected a stable release version")
    if not key.strip():
        raise ValueError("SPARKLE_PRIVATE_KEY is required to publish updates")
    expected = [f"oars-v{version}-{suffix}" for suffix in ("macos.zip", "macos-x86_64.zip", "linux-x86_64.tar.gz")]
    native = [f"oars-native-v{version}-{suffix}" for suffix in NATIVE_PACKAGES]
    sums = {}
    for line in (assets / "SHA256SUMS").read_text().splitlines():
        digest, name = line.split(None, 1)
        if name in sums:
            raise ValueError("Duplicate release checksum")
        sums[name] = digest
    for name in expected + native:
        if hashlib.sha256((assets / name).read_bytes()).hexdigest() != sums.get(name):
            raise ValueError(f"Release checksum mismatch: {name}")
    assert_signing_key(sparkle, key, (Path(__file__).resolve().parents[1] / "updates/public-key.ed25519").read_text())
    output.mkdir(parents=True, exist_ok=True)
    changelog = Path(__file__).resolve().parents[1] / "CHANGELOG.md"
    notes = release_notes(changelog.read_text(encoding="utf-8"), version) if changelog.exists() else ""
    with tempfile.TemporaryDirectory(prefix="oars-appcast-") as directory:
        for arch, name in zip(("arm64", "x86_64"), expected[:2]):
            stage = Path(directory) / arch
            stage.mkdir()
            shutil.copy2(assets / name, stage / name)
            if notes:
                (stage / Path(name).with_suffix(".txt").name).write_text(notes, encoding="utf-8")
            feed = output / f"appcast-macos-{arch}.xml"
            subprocess.run([str(sparkle / "bin/generate_appcast"), "--ed-key-file", "-",
                            "--embed-release-notes", "--download-url-prefix", f"https://github.com/onyedikachi-david/oars/releases/download/v{version}/",
                            "-o", str(feed.resolve()), str(stage)], input=key, text=True, check=True)
            root = ET.parse(feed).getroot()
            enclosures = root.findall("./channel/item/enclosure")
            if len(enclosures) != 1 or not enclosures[0].get("{http://www.andymatuschak.org/xml-namespaces/sparkle}edSignature"):
                raise ValueError("Sparkle did not sign the update archive; check the signing key")
            # Verify the signed feed with Sparkle's own tool before publishing it.
            subprocess.run([str(sparkle / "bin/sign_update"), "--verify", "--ed-key-file", "-", str(feed)],
                           input=key, text=True, check=True)
        native_feed = sign_native_feed(native_payload(assets, sums, version, notes), sparkle, key, directory)
    (output / "native.json").write_text(native_feed, encoding="utf-8")
    (output / "latest.json").write_text(json.dumps({"schema_version": 1, "version": version}) + "\n")


if __name__ == "__main__":
    generate(Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4], os.environ.get("SPARKLE_PRIVATE_KEY", ""))
