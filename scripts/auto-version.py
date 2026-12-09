#!/usr/bin/env python3
"""PR-label-driven SemVer bumper for Nexus Droid automated releases.

Priority order (when --bump=auto):
  1. Skip guard (unless --force): commit starts with `chore(release):` or contains `[skip release]`.
  2. Associated GitHub PR labels (via /repos/{owner}/{repo}/commits/{sha}/pulls):
     - `skip-release`  -> skip (unless --force)
     - `release:major` -> X+1.0.0
     - `release:minor` -> X.Y+1.0
     - `release:patch` -> X.Y.Z+1
  3. Conventional Commit fallback when no release label is attached:
     - `BREAKING CHANGE:` in body or `!:` in header -> major
     - `feat:` / `feat(...):`                       -> minor
     - `fix:` / `perf:`                             -> patch
     - `ci:`/`docs:`/`chore:`/`test:`/`build:`/...  -> skip (or patch if --force)

Updates `Sources/NexusDroidCore/Models/DroidModels.swift` (`NexusDroidVersion.current`)
and `scripts/build-and-install.sh` (`SHORT_VERSION="${NEXUS_VERSION:-X.Y.Z}"`) when `--apply` is given.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path
from typing import Iterable, Optional, Tuple

SEMVER_RE = re.compile(r"^v?(\d+)\.(\d+)\.(\d+)$")
MODELS_VERSION_RE = re.compile(r'(public\s+static\s+let\s+current\s*=\s*")(\d+\.\d+\.\d+)(")')
SCRIPT_VERSION_RE = re.compile(r'(SHORT_VERSION="\$\{NEXUS_VERSION:-)(\d+\.\d+\.\d+)(\}")')


def parse_semver(raw: str) -> Optional[Tuple[int, int, int]]:
    match = SEMVER_RE.match(raw.strip())
    if not match:
        return None
    return int(match.group(1)), int(match.group(2)), int(match.group(3))


def format_semver(version: Tuple[int, int, int]) -> str:
    return f"{version[0]}.{version[1]}.{version[2]}"


def bump_semver(version: Tuple[int, int, int], bump: str) -> Tuple[int, int, int]:
    major, minor, patch = version
    if bump == "major":
        return (major + 1, 0, 0)
    if bump == "minor":
        return (major, minor + 1, 0)
    if bump == "patch":
        return (major, minor, patch + 1)
    raise ValueError(f"Unsupported bump kind: {bump}")


def decide_bump(
    commit_message: str,
    pr_labels: Iterable[str],
    requested_bump: str = "auto",
    force: bool = False,
) -> Tuple[str, str]:
    """Returns (bump_kind, reason) where bump_kind is one of: skip, patch, minor, major."""
    lines = commit_message.strip().splitlines()
    subject = lines[0].strip() if lines else ""
    body = "\n".join(lines[1:]) if len(lines) > 1 else ""
    lower_msg = commit_message.lower()

    if requested_bump in ("patch", "minor", "major"):
        return requested_bump, f"manual workflow_dispatch override ({requested_bump})"

    if not force:
        if subject.lower().startswith("chore(release):") or "[skip release]" in lower_msg:
            return "skip", "commit marked as release/skip-release"

    labels = {lbl.strip().lower() for lbl in pr_labels if lbl and lbl.strip()}
    if "skip-release" in labels and not force:
        return "skip", "PR label 'skip-release'"
    if "release:major" in labels:
        return "major", "PR label 'release:major'"
    if "release:minor" in labels:
        return "minor", "PR label 'release:minor'"
    if "release:patch" in labels:
        return "patch", "PR label 'release:patch'"

    # Conventional Commit fallback
    if "breaking change:" in body.lower() or re.match(r"^[a-z]+(\([^)]+\))?!:", subject):
        return "major", "Conventional Commit breaking change fallback"
    if re.match(r"^feat(\([^)]+\))?:", subject, re.IGNORECASE):
        return "minor", "Conventional Commit 'feat:' fallback"
    if re.match(r"^(fix|perf)(\([^)]+\))?:", subject, re.IGNORECASE):
        return "patch", "Conventional Commit 'fix:'/'perf:' fallback"
    if re.match(r"^(ci|docs|chore|test|style|refactor|build)(\([^)]+\))?:", subject, re.IGNORECASE):
        if force:
            return "patch", "forced patch over non-release Conventional Commit"
        return "skip", f"Conventional Commit non-release prefix ({subject.split(':', 1)[0]})"

    if force:
        return "patch", "forced patch fallback"
    return "skip", "no release PR label and no feat/fix/perf Conventional Commit prefix"


def fetch_pr_labels(repo: str, sha: str, token: Optional[str]) -> Tuple[list[str], list[int]]:
    if not repo or not sha:
        return [], []
    url = f"https://api.github.com/repos/{repo}/commits/{sha}/pulls"
    headers = {
        "Accept": "application/vnd.github+json",
        "User-Agent": "nexus-droid-auto-version",
        "X-GitHub-Api-Version": "2022-11-28",
    }
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            pulls = json.loads(resp.read().decode("utf-8"))
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError) as exc:
        print(f"Warning: GitHub PR lookup failed ({exc}); falling back to commit message.", file=sys.stderr)
        return [], []

    if not isinstance(pulls, list):
        return [], []

    # Prefer merged PRs; fall back to all associated PRs if merge metadata lags slightly.
    merged = [p for p in pulls if p.get("merged_at")]
    chosen = merged if merged else pulls
    labels: list[str] = []
    pr_numbers: list[int] = []
    for pr in chosen:
        if isinstance(pr.get("number"), int):
            pr_numbers.append(pr["number"])
        for lbl in pr.get("labels", []):
            name = lbl.get("name") if isinstance(lbl, dict) else None
            if name:
                labels.append(name)
    return labels, pr_numbers


def detect_current_version(repo_root: Path) -> Tuple[int, int, int]:
    candidates: list[Tuple[int, int, int]] = []

    models_file = repo_root / "Sources/NexusDroidCore/Models/DroidModels.swift"
    if models_file.exists():
        m = MODELS_VERSION_RE.search(models_file.read_text(encoding="utf-8"))
        if m:
            parsed = parse_semver(m.group(2))
            if parsed:
                candidates.append(parsed)

    try:
        tags_out = subprocess.check_output(
            ["git", "tag", "--list", "v*"],
            cwd=str(repo_root),
            text=True,
            stderr=subprocess.DEVNULL,
        )
        for line in tags_out.splitlines():
            parsed = parse_semver(line)
            if parsed:
                candidates.append(parsed)
    except (subprocess.CalledProcessError, FileNotFoundError):
        pass

    return max(candidates) if candidates else (0, 1, 0)


def read_commit_message(repo_root: Path, sha: str) -> str:
    ref = sha or "HEAD"
    try:
        return subprocess.check_output(
            ["git", "log", "-1", "--pretty=%B", ref],
            cwd=str(repo_root),
            text=True,
        )
    except subprocess.CalledProcessError:
        return ""


def apply_version_files(repo_root: Path, new_version: str) -> list[str]:
    updated: list[str] = []

    models_file = repo_root / "Sources/NexusDroidCore/Models/DroidModels.swift"
    models_text = models_file.read_text(encoding="utf-8")
    new_models_text, n_models = MODELS_VERSION_RE.subn(rf"\g<1>{new_version}\g<3>", models_text, count=1)
    if n_models != 1:
        raise RuntimeError(f"Failed to locate NexusDroidVersion.current in {models_file}")
    models_file.write_text(new_models_text, encoding="utf-8")
    updated.append(str(models_file.relative_to(repo_root)))

    script_file = repo_root / "scripts/build-and-install.sh"
    script_text = script_file.read_text(encoding="utf-8")
    new_script_text, n_script = SCRIPT_VERSION_RE.subn(rf"\g<1>{new_version}\g<3>", script_text, count=1)
    if n_script != 1:
        raise RuntimeError(f"Failed to locate SHORT_VERSION default in {script_file}")
    script_file.write_text(new_script_text, encoding="utf-8")
    updated.append(str(script_file.relative_to(repo_root)))

    return updated


def run_self_test() -> int:
    assert parse_semver("v0.1.1") == (0, 1, 1)
    assert parse_semver("1.2.3") == (1, 2, 3)
    assert parse_semver("bad") is None
    assert bump_semver((0, 1, 1), "patch") == (0, 1, 2)
    assert bump_semver((0, 1, 1), "minor") == (0, 2, 0)
    assert bump_semver((0, 1, 1), "major") == (1, 0, 0)

    assert decide_bump("feat: add icons", ["skip-release"])[0] == "skip"
    assert decide_bump("fix: tiny", ["release:major"])[0] == "major"
    assert decide_bump("fix: tiny", ["release:minor"])[0] == "minor"
    assert decide_bump("docs: readme", ["release:patch"])[0] == "patch"
    assert decide_bump("chore(release): v0.1.2 [skip ci]", ["release:patch"])[0] == "skip"
    assert decide_bump("feat: add icons", [])[0] == "minor"
    assert decide_bump("fix(ui): sidebar", [])[0] == "patch"
    assert decide_bump("feat!: breaking api", [])[0] == "major"
    assert decide_bump("ci: add workflow", [])[0] == "skip"
    assert decide_bump("docs: update secrets guide", [], force=True)[0] == "patch"
    assert decide_bump("docs: manual", [], requested_bump="minor")[0] == "minor"
    print("auto-version.py self-test: PASS (14 assertions)")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Compute and apply Nexus Droid release versions.")
    parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", ""), help="owner/repo")
    parser.add_argument("--sha", default=os.environ.get("GITHUB_SHA", "HEAD"), help="commit SHA")
    parser.add_argument("--bump", default="auto", choices=["auto", "patch", "minor", "major"])
    parser.add_argument("--force", action="store_true", help="Force release even on skip-release/chore commits")
    parser.add_argument("--apply", action="store_true", help="Write bumped version into source & build script")
    parser.add_argument("--github-output", default="", help="Path to GITHUB_OUTPUT file")
    parser.add_argument("--self-test", action="store_true", help="Run built-in unit checks and exit")
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()

    repo_root = Path(__file__).resolve().parent.parent
    current = detect_current_version(repo_root)
    current_str = format_semver(current)
    commit_msg = read_commit_message(repo_root, args.sha)
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    pr_labels, pr_numbers = fetch_pr_labels(args.repo, args.sha, token)

    bump_kind, reason = decide_bump(
        commit_message=commit_msg,
        pr_labels=pr_labels,
        requested_bump=args.bump,
        force=args.force,
    )

    should_release = bump_kind != "skip"
    next_str = format_semver(bump_semver(current, bump_kind)) if should_release else current_str
    tag = f"v{next_str}" if should_release else ""

    print(f"Current version : {current_str}")
    print(f"Commit SHA      : {args.sha}")
    print(f"Associated PRs  : {pr_numbers or 'none'}")
    print(f"PR labels       : {sorted(set(pr_labels)) or 'none'}")
    print(f"Decision        : bump={bump_kind} ({reason})")
    print(f"Next version    : {next_str} (tag={tag or 'none'})")

    if should_release and args.apply:
        changed = apply_version_files(repo_root, next_str)
        print(f"Updated files   : {', '.join(changed)}")

    if args.github_output:
        with open(args.github_output, "a", encoding="utf-8") as fh:
            fh.write(f"should_release={'true' if should_release else 'false'}\n")
            fh.write(f"bump={bump_kind}\n")
            fh.write(f"current_version={current_str}\n")
            fh.write(f"next_version={next_str}\n")
            fh.write(f"tag={tag}\n")
            fh.write(f"reason={reason}\n")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
