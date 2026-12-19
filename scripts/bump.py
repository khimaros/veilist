#!/usr/bin/env python3
"""file-only version bumper for pubspec.yaml (defaults to minor bump, no git mutations)."""

import argparse
import pathlib
import re
import sys

SEMVER_RE = re.compile(r"^([0-9]+)\.([0-9]+)\.([0-9]+)$")
PUBSPEC_VER_RE = re.compile(
    r"(?m)^(version:\s*)([0-9]+\.[0-9]+\.[0-9]+)(?:\+([0-9]+))?(\s*)$"
)
# flutter --split-per-abi adds abi*1000 (up to 4000), so consecutive releases
# reserve a 10000-wide slot (see pubspec.yaml and DISTRIBUTION.md).
ABI_SLOT_STRIDE = 10000


def parse_semver(value: str) -> tuple[int, int, int]:
    """parse X.Y.Z (with optional leading v) into integer components."""
    clean = value.lstrip("v")
    m = SEMVER_RE.match(clean)
    if not m:
        raise ValueError(f"invalid version {value!r}; expected X.Y.Z")
    return int(m.group(1)), int(m.group(2)), int(m.group(3))


def compute_next_version(current: str, level: str, explicit: str | None) -> str:
    """compute target X.Y.Z from current version, bump level, or explicit override."""
    if explicit:
        major, minor, patch = parse_semver(explicit)
        return f"{major}.{minor}.{patch}"
    major, minor, patch = parse_semver(current)
    if level == "major":
        return f"{major + 1}.0.0"
    if level == "minor":
        return f"{major}.{minor + 1}.0"
    if level == "patch":
        return f"{major}.{minor}.{patch + 1}"
    raise ValueError(f"unknown level {level!r}; expected patch, minor, or major")


def compute_next_build(
    new_version: str, old_build: int | None, explicit_build: int | None
) -> int | None:
    """compute monotonic build number honoring veilist's 10000-wide split-abi slot."""
    if explicit_build is not None:
        if explicit_build < 1:
            raise ValueError(f"invalid build number {explicit_build}; must be >= 1")
        return explicit_build
    if old_build is None:
        return None
    major, minor, patch = parse_semver(new_version)
    formula = (major * 10000 + minor * 100 + patch) * ABI_SLOT_STRIDE
    return max(formula, old_build + ABI_SLOT_STRIDE)


def bump_pubspec(
    root: pathlib.Path, level: str, explicit: str | None, build: int | None
) -> tuple[str, str]:
    """update version: X.Y.Z[+N] in pubspec.yaml in place."""
    path = root / "pubspec.yaml"
    text = path.read_text(encoding="utf-8")
    m = PUBSPEC_VER_RE.search(text)
    if not m:
        raise ValueError("no version: X.Y.Z[+N] found in pubspec.yaml")
    old_base = m.group(2)
    old_build = int(m.group(3)) if m.group(3) else None
    new_base = compute_next_version(old_base, level, explicit)
    new_build = compute_next_build(new_base, old_build, build)
    old_full = f"{old_base}+{old_build}" if old_build is not None else old_base
    new_full = f"{new_base}+{new_build}" if new_build is not None else new_base
    updated = PUBSPEC_VER_RE.sub(rf"\g<1>{new_full}\g<4>", text, count=1)
    path.write_text(updated, encoding="utf-8")
    return old_full, new_full


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="bump pubspec.yaml version (file-only, no git mutations)."
    )
    parser.add_argument("--root", type=pathlib.Path, default=pathlib.Path.cwd())
    parser.add_argument("--level", choices=("patch", "minor", "major"), default="minor")
    parser.add_argument("--version", default=None, help="explicit target version X.Y.Z")
    parser.add_argument(
        "--build", type=int, default=None, help="explicit build number (+N)"
    )
    args = parser.parse_args(argv)

    try:
        old_v, new_v = bump_pubspec(args.root.resolve(), args.level, args.version, args.build)
    except ValueError as err:
        print(f"error: {err}", file=sys.stderr)
        return 1

    tag_ver = new_v.split("+", 1)[0]
    print(f"bumped version: {old_v} -> {new_v}")
    print("next steps (after reviewing git diff and running make precommit):")
    print(
        f'  git commit -am "release v{tag_ver}" && git tag v{tag_ver}'
        f" && git push && git push origin v{tag_ver}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
