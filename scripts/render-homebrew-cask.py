#!/usr/bin/env python3
"""Render a brew-audit-clean Homebrew Cask (Casks/nexus-droid.rb) for Nexus Droid."""

from __future__ import annotations

import argparse
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

SEMVER_RE = re.compile(r"^v?(\d+\.\d+\.\d+(?:[-.][A-Za-z0-9.]+)?)$")
SHA256_RE = re.compile(r"^[0-9a-fA-F]{64}$")
REPO_RE = re.compile(r"^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$")
CHECKSUM_LINE_RE = re.compile(r"^([0-9a-fA-F]{64})\s+\*?(.+?)\s*$")


def normalize_version(raw: str) -> str:
    match = SEMVER_RE.fullmatch(raw.strip())
    if not match:
        raise ValueError(f"Invalid version/tag '{raw}'; expected X.Y.Z or vX.Y.Z")
    return match.group(1)


def normalize_sha256(raw: str) -> str:
    value = raw.strip().lower()
    if not SHA256_RE.fullmatch(value):
        raise ValueError(f"Invalid SHA-256 digest '{raw}'; expected 64 hex characters")
    return value


def extract_zip_sha256(checksums_text: str, version: str) -> str:
    expected_names = {
        f"Nexus-Droid-v{version}-arm64-macos.zip",
        f"Nexus-Droid-{version}-arm64-macos.zip",
    }
    for line in checksums_text.splitlines():
        line = line.strip()
        if not line:
            continue
        match = CHECKSUM_LINE_RE.match(line)
        if not match:
            continue
        digest, filename = match.group(1), match.group(2)
        if filename in expected_names:
            return normalize_sha256(digest)
    raise ValueError(
        f"Could not find SHA-256 entry for Nexus-Droid-v{version}-arm64-macos.zip in checksums file"
    )


def render_cask(version: str, sha256: str, repo: str = "DestroyedTeam/NexusDroid") -> str:
    ver = normalize_version(version)
    digest = normalize_sha256(sha256)
    if not REPO_RE.fullmatch(repo):
        raise ValueError(f"Invalid repo '{repo}'")

    return (
        'cask "nexus-droid" do\n'
        '  arch arm: "arm64"\n'
        "\n"
        f'  version "{ver}"\n'
        f'  sha256 "{digest}"\n'
        "\n"
        f'  url "https://github.com/{repo}/releases/download/v#{{version}}/Nexus-Droid-v#{{version}}-#{{arch}}-macos.zip",\n'
        f'      verified: "github.com/{repo}/"\n'
        '  name "Nexus Droid"\n'
        '  desc "Native macOS Apple Silicon Android AVD workstation"\n'
        f'  homepage "https://github.com/{repo}"\n'
        "\n"
        "  depends_on arch: :arm64\n"
        '  depends_on macos: ">= :sequoia"\n'
        "\n"
        '  app "Nexus Droid.app"\n'
        '  binary "#{appdir}/Nexus Droid.app/Contents/Resources/bin/nexus-droid"\n'
        "\n"
        "  caveats <<~EOS\n"
        "    Nexus Droid is distributed with an open-source inside-out ad-hoc signature\n"
        "    (not Apple-notarized). If macOS Gatekeeper warns on first launch, install\n"
        "    with `--no-quarantine` or clear quarantine on the installed app only:\n"
        '      xattr -dr com.apple.quarantine "/Applications/Nexus Droid.app"\n'
        "\n"
        "    Verify GitHub SLSA v1.0 build provenance anytime with:\n"
        f"      gh attestation verify Nexus-Droid-v#{{version}}-arm64-macos.zip --repo {repo}\n"
        "  EOS\n"
        "\n"
        "  zap trash: [\n"
        '    "~/Library/Application Support/NexusDroid",\n'
        '    "~/Library/Preferences/dev.nexus.droid.plist",\n'
        "  ]\n"
        "end\n"
    )


def run_self_test() -> None:
    sample_sha = "a" * 64
    checksums = (
        f"{sample_sha}  Nexus-Droid-v0.1.3-arm64-macos.zip\n"
        f"{'b' * 64}  Nexus-Droid-v0.1.3-arm64-macos.dmg\n"
    )
    assert extract_zip_sha256(checksums, "0.1.3") == sample_sha

    rendered = render_cask("v0.1.3", sample_sha)
    assert 'cask "nexus-droid" do' in rendered
    assert 'version "0.1.3"' in rendered
    assert f'sha256 "{sample_sha}"' in rendered
    assert 'Nexus-Droid-v#{version}-#{arch}-macos.zip' in rendered
    assert 'binary "#{appdir}/Nexus Droid.app/Contents/Resources/bin/nexus-droid"' in rendered
    assert 'xattr -dr com.apple.quarantine "/Applications/Nexus Droid.app"' in rendered
    assert "gh attestation verify" in rendered

    # Negative tests: bad sha, bad tag, missing zip in checksums
    for bad_fn in (
        lambda: normalize_sha256("not-a-sha"),
        lambda: normalize_version("bad-version"),
        lambda: extract_zip_sha256(checksums, "9.9.9"),
    ):
        try:
            bad_fn()
        except ValueError:
            pass
        else:
            raise AssertionError("Expected ValueError for invalid input")

    # Syntax-check generated Ruby if ruby is available
    ruby = shutil.which("ruby")
    if ruby:
        with tempfile.NamedTemporaryFile("w", suffix=".rb", delete=False, encoding="utf-8") as tmp:
            tmp.write(rendered)
            tmp_path = pathlib.Path(tmp.name)
        try:
            proc = subprocess.run([ruby, "-c", str(tmp_path)], capture_output=True, text=True)
            assert proc.returncode == 0, f"ruby -c failed: {proc.stderr}"
        finally:
            tmp_path.unlink(missing_ok=True)

    print("render-homebrew-cask.py self-test: PASS")


def main() -> int:
    parser = argparse.ArgumentParser(description="Render Homebrew Cask for Nexus Droid.")
    parser.add_argument("--tag", help="Release tag or version (e.g. v0.1.3 or 0.1.3)")
    parser.add_argument("--sha256", help="Explicit 64-hex SHA-256 of the macOS arm64 zip")
    parser.add_argument("--checksums", help="Path to SHA256SUMS.txt containing the zip entry")
    parser.add_argument("--repo", default="DestroyedTeam/NexusDroid", help="GitHub owner/repo")
    parser.add_argument("--output", help="Output .rb path (prints to stdout if omitted)")
    parser.add_argument("--self-test", action="store_true", help="Run built-in unit tests")
    args = parser.parse_args()

    if args.self_test:
        run_self_test()
        return 0

    if not args.tag:
        parser.error("--tag is required unless --self-test is passed")
    version = normalize_version(args.tag)

    if args.sha256 and args.checksums:
        parser.error("Provide either --sha256 or --checksums, not both")
    if args.sha256:
        digest = normalize_sha256(args.sha256)
    elif args.checksums:
        text = pathlib.Path(args.checksums).read_text(encoding="utf-8")
        digest = extract_zip_sha256(text, version)
    else:
        parser.error("One of --sha256 or --checksums is required")

    rendered = render_cask(version=version, sha256=digest, repo=args.repo)
    if args.output:
        out_path = pathlib.Path(args.output)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(rendered, encoding="utf-8")
        print(f"Wrote Homebrew Cask for v{version} to {out_path}")
    else:
        sys.stdout.write(rendered)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
