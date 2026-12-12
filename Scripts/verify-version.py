"""Reject candidate builds that reuse or reduce either app version field."""
import argparse
from pathlib import Path
import re
import subprocess


def read_version(text):
    marketing = re.search(r'MARKETING_VERSION: *"([0-9]+(?:[.][0-9]+){1,2})"', text)
    build = re.search(r'CURRENT_PROJECT_VERSION: *"([0-9]+)"', text)
    if marketing is None or build is None:
        raise ValueError("project.yml requires a numeric app version and integer build number")
    parts = tuple(int(part) for part in marketing.group(1).split("."))
    return parts + (0,) * (3 - len(parts)), int(build.group(1))


def verify_increase(current, previous):
    if current[0] <= previous[0] or current[1] <= previous[1]:
        raise ValueError("New candidates must increase both MARKETING_VERSION and CURRENT_PROJECT_VERSION")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("previous_ref")
    args = parser.parse_args()
    current = read_version(Path("project.yml").read_text(encoding="utf-8"))
    previous_text = subprocess.check_output(
        ["git", "show", args.previous_ref + ":project.yml"], encoding="utf-8"
    )
    previous = read_version(previous_text)
    verify_increase(current, previous)
    print("PASS version increase:", previous, "->", current)


if __name__ == "__main__":
    main()
