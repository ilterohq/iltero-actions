#!/usr/bin/env python3
"""Pin the Iltero CLI that the `setup` action installs.

Run this from the repository root when moving to another CLI release:

    scripts/lock-cli.py CLI_CHECKOUT

CLI_CHECKOUT is a checkout of iltero-cli at the release's tag, such as v1.2.3.
The release must be published on the Python Package Index (PyPI). The script
reads each file as the tagged commit holds it, so an uncommitted change is
never locked. It needs the GitHub command-line tool, gh, signed in to GitHub.

The script writes pins/cli-requirements.txt: the CLI and every package it needs
at run time, including the packages of its cloud extras, each with its version
and SHA-256 hashes. The CLI's hashes are those of its files on PyPI, each
pinned only when GitHub confirms that the CLI's repository built it from the
release's tag. The hashes of the other packages come from the CLI's lock file.
"""

import hashlib
import http.client
import json
import re
import subprocess
import sys
import tempfile
import tomllib
import urllib.error
import urllib.request
from pathlib import Path
from typing import NoReturn

REQUIREMENTS = Path(__file__).resolve().parent.parent / "pins" / "cli-requirements.txt"
CLI_PACKAGE = "iltero-cli"
CLI_REPOSITORY = "ilterohq/iltero-cli"
# PyPI's description of one release of the CLI, with the address of each file.
RELEASE_URL = "https://pypi.org/pypi/iltero-cli/{version}/json"
# Where PyPI keeps the files.
FILES_URL = "https://files.pythonhosted.org/"
TIMEOUT_SECONDS = 30
VERSION = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+(?:(?:a|b|rc)[0-9]+)?")
# The machines the actions support. The CLI publishes a wheel, a ready-to-install
# file, for each of them.
MACHINES = ("x86_64", "aarch64")
# The CLI's optional groups that setup installs too: the cloud clients that
# keep a run's records in its artifact store.
EXTRAS = frozenset({"aws"})


def fail(message: str) -> NoReturn:
    print(f"error: {message}", file=sys.stderr)
    sys.exit(1)


def git(checkout: Path, *arguments: str) -> str | None:
    """Return what git prints for the checkout, or None when git fails."""
    result = subprocess.run(["git", "-C", str(checkout), *arguments], capture_output=True, text=True, check=False)
    return result.stdout if result.returncode == 0 else None


def committed_file(checkout: Path, name: str) -> dict:
    """Return a TOML file as the commit at HEAD holds it."""
    content = git(checkout, "show", f"HEAD:{name}")
    if content is None:
        fail(f"the commit at HEAD has no {name}")
    return tomllib.loads(content)


def released_version(checkout: Path) -> tuple[str, str]:
    """Return the commit at HEAD and its CLI version, or stop when that commit is not the release's tag."""
    commit = git(checkout, "rev-parse", "HEAD")
    tags = git(checkout, "tag", "--points-at", "HEAD")
    if commit is None or tags is None:
        fail(f"{checkout} is not a git checkout with a commit at HEAD")
    project = committed_file(checkout, "pyproject.toml").get("project", {})
    version = project.get("version", "")
    if project.get("name") != CLI_PACKAGE or not VERSION.fullmatch(version):
        fail(f"{checkout} is not a checkout of {CLI_PACKAGE} with a release version")
    if f"v{version}" not in tags.split():
        fail(f"the commit at HEAD does not have the tag v{version}. Check out that tag first")
    return commit.strip(), version


def fetch(url: str) -> bytes:
    with urllib.request.urlopen(url, timeout=TIMEOUT_SECONDS) as response:
        return response.read()


def confirm_built_from_tag(content: bytes, name: str, commit: str, version: str) -> None:
    """Stop unless GitHub confirms that the CLI's repository built this file from the release's tag at COMMIT."""
    with tempfile.TemporaryDirectory() as folder:
        wheel = Path(folder) / "cli.whl"
        wheel.write_bytes(content)
        command = ["gh", "attestation", "verify", str(wheel)]
        command += ["--repo", CLI_REPOSITORY, "--source-ref", f"refs/tags/v{version}", "--source-digest", commit]
        try:
            result = subprocess.run(command, capture_output=True, text=True, check=False)
        except FileNotFoundError:
            fail(
                "the GitHub command-line tool, gh, is not installed. Install it and sign in with 'gh auth login' first"
            )
    if result.returncode != 0:
        print(result.stderr, file=sys.stderr)
        fail(
            f"GitHub does not confirm that {CLI_REPOSITORY} built {name!r} from the tag v{version} "
            f"at commit {commit}. gh's output says why"
        )


def published_hashes(commit: str, version: str) -> list[str]:
    """Return the hashes of the CLI's Linux wheels on PyPI.

    The wheel for any platform is left out, so pip installs only a wheel built for the runner's machine.
    """
    try:
        files = json.loads(fetch(RELEASE_URL.format(version=version)))["urls"]
        if any(entry["yanked"] for entry in files):
            fail(f"{CLI_PACKAGE} {version} was withdrawn from PyPI")
        wheels = {
            entry["filename"]: entry["url"]
            for entry in files
            if entry["packagetype"] == "bdist_wheel" and "linux" in entry["filename"]
        }
        for machine in MACHINES:
            if not any(name.endswith(f"_{machine}.whl") and "manylinux" in name for name in wheels):
                fail(f"{CLI_PACKAGE} {version} has no Linux wheel for {machine} on PyPI")
        if not all(url.startswith(FILES_URL) for url in wheels.values()):
            fail(f"PyPI gave an address outside {FILES_URL} for a file of {CLI_PACKAGE} {version}")
        contents = {name: fetch(url) for name, url in wheels.items()}
    except urllib.error.HTTPError as error:
        fail(f"PyPI answered with HTTP status {error.code} for {CLI_PACKAGE} {version}. Is the release published?")
    except (OSError, http.client.HTTPException, ValueError, KeyError, TypeError, AttributeError) as error:
        fail(f"cannot read {CLI_PACKAGE} {version} from PyPI: {error}")
    for name, content in contents.items():
        confirm_built_from_tag(content, name, commit, version)
    return [f"sha256:{hashlib.sha256(content).hexdigest()}" for content in contents.values()]


def normalized_name(name: str) -> str:
    """Return a package name as pip compares it: lower case, with each run of '-', '_' and '.' as one '-'."""
    return re.sub(r"[-_.]+", "-", name).lower()


def locked_packages(lock: dict) -> list[dict]:
    """Return the lock file's packages, each once for each marker it has.

    A marker is the condition a package is installed under, such as the operating system. The lock file may hold
    several versions of a package when each has a marker of its own. It also repeats a package for each set of extras
    it is installed with, with the same version, files and marker. A repeat adds its groups to the first entry. Any
    other second entry for a name is refused.
    """
    packages: dict[str, dict[str | None, dict]] = {}
    for package in lock["package"]:
        entries = packages.setdefault(normalized_name(package["name"]), {})
        marker = package.get("marker")
        first = entries.setdefault(marker, package)
        same_files = {entry["hash"] for entry in first.get("files", [])} == {
            entry["hash"] for entry in package.get("files", [])
        }
        if package["version"] != first["version"] or not same_files or (len(entries) > 1 and None in entries):
            fail(f"the lock file has two different entries for {package['name']}")
        first["groups"] = sorted({*first.get("groups", []), *package.get("groups", [])})
    return [package for entries in packages.values() for package in entries.values()]


def requirement_lines(name: str, version: str, marker: str | None, hashes: list[str]) -> list[str]:
    if not hashes:
        fail(f"{name} has no hashes in the lock file")
    head = f"{name}=={version}" + (f" ; {marker}" if marker else "")
    hashes = sorted(hashes)
    return [f"{head} \\"] + [f"    --hash={value} \\" for value in hashes[:-1]] + [f"    --hash={hashes[-1]}"]


def main() -> None:
    if len(sys.argv) != 2:
        fail("usage: scripts/lock-cli.py CLI_CHECKOUT")
    checkout = Path(sys.argv[1])
    commit, version = released_version(checkout)
    selected = [
        (
            package["name"],
            package["version"],
            package.get("marker"),
            [entry["hash"] for entry in package.get("files", [])],
        )
        for package in locked_packages(committed_file(checkout, "pdm.lock"))
        if not {"default", *EXTRAS}.isdisjoint(package["groups"])
    ]
    selected.append((CLI_PACKAGE, version, None, published_hashes(commit, version)))

    lines = ["# Generated by scripts/lock-cli.py. Do not edit."]
    for entry in sorted(selected, key=lambda entry: (entry[0], entry[1])):
        lines.extend(requirement_lines(*entry))
    REQUIREMENTS.write_text("\n".join(lines) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
