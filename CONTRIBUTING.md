# Contributing to Iltero Actions

## Code of Conduct

This project follows a Code of Conduct. Everyone who takes part is expected to uphold it. Read
[CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) before contributing.

## Making changes

1. Fork the repository and create a branch from `main`.
2. Make the change, with tests for every rule it adds.
3. Run the checks that continuous integration (CI) runs, as listed under "Contribute" in
   [docs/README.md](docs/README.md#contribute).
4. Open a pull request against `main`.

### Commit messages

Use `<type>(<scope>): <subject>`, where type is one of `feat`, `fix`, `docs`, `refactor`, `test`, `ci` or `chore`.
The scope, such as `deploy`, is optional: `<type>: <subject>` is valid too. The subject says what changed in plain
words. Pull request titles use the same format.

### GitHub Actions rules

- Pin every `uses:` to a full commit SHA (the commit's 40-character ID), with a `# vX.Y.Z` comment.
- Never use `${{ }}` inside a `run:` block. Pass values through `env:`.
- Grant permissions per job, and only what the job needs.

### Adding a cloud, a tool or a scanner

Code for one cloud, infrastructure-as-code (IaC) tool or image scanner sits in its own file, called an adapter. To
support another one, add its adapter and tests:

| To add | Create | Functions to define |
| --- | --- | --- |
| A cloud | `scripts/iac/clouds/<cloud>.sh` | Listed in `scripts/iac/lib/cloud-credentials.sh` |
| An IaC tool | `scripts/iac/tools/<tool>/tool.sh` | Listed in `scripts/iac/lib/tool.sh` |
| A Terraform provider in `preview` | `scripts/iac/tools/terraform/providers/<provider>.sh` | Described in `scripts/iac/tools/terraform/preview.sh` |
| An image scanner in `scan-image` | `scripts/image/scanners/<scanner>.sh` | Listed in `scripts/image/scan.sh` |

Add a tool to `SUPPORTED_TOOLS` in `scripts/iac/lib/tool.sh`. Add an image scanner to `SUPPORTED_SCANNERS` in
`scripts/image/scan.sh` and to `SCANNERS` in `scripts/image/record.sh`, and the checksums of its release to
`scripts/image/scanners/checksums.sha256`. An action stops when an adapter it loads lacks a required function.

### Moving the Iltero CLI pin

The `setup` action installs the Iltero CLI and every package it needs from the Python Package Index (PyPI), at the
versions and hashes in `pins/cli-requirements.txt`. To move to another CLI release, run `scripts/lock-cli.py` from the
repository root. The script rewrites that file. Run it as follows:

```bash
scripts/lock-cli.py CLI_CHECKOUT
```

`CLI_CHECKOUT` is a checkout of iltero-cli at the release's tag, such as `v1.2.3`. The release must be on PyPI. The
script needs the GitHub command-line tool, `gh`, signed in to GitHub. It pins a file of the CLI only when GitHub
confirms that the CLI's repository built it from that tag. Never edit `pins/cli-requirements.txt` by hand.

### Scheduled checks

Once a week, the Scheduled checks workflow audits `pins/cli-requirements.txt` for known vulnerabilities and compares
the pinned Terraform version with HashiCorp's newest release. When a check finds something or does not finish, the
workflow opens an issue labeled `scheduled-check`, or updates the open one. It comments on the open issue when the
result is new or the whole run breaks off. When a check does not finish, the issue keeps its earlier text, and the
workflow adds the new result below it. The next run in which both checks finish replaces the text, or closes the issue
when it finds nothing.

To get an email about new issues and comments, open the repository's page on GitHub, choose **Watch**, then
**Custom**, select **Issues** and apply. Your GitHub notification settings must allow email.

## Developer Certificate of Origin

Each contribution is made under the Developer Certificate of Origin (DCO). By contributing to this project, you
certify that:

1. The contribution was created in whole or in part by you and you have the right
   to submit it under the Apache 2.0 license.
2. The contribution is based upon previous work that, to the best of your knowledge,
   is covered under an appropriate open source license and you have the right under
   that license to submit that work with modifications.
3. The contribution was provided directly to you by some other person who certified
   (1) or (2) and you have not modified it.
4. You understand and agree that this project and the contribution are public and
   that a record of the contribution is maintained indefinitely.

### Sign your commits

Sign off every commit with a `Signed-off-by` line in its message:

```bash
git commit -s -m "feat: add new feature"
```

This adds:

```text
Signed-off-by: Your Name <your.email@example.com>
```

**Configure Git for DCO:**

```bash
git config user.name "Your Name"
git config user.email "your.email@example.com"
```

The project uses the DCO instead of a Contributor License Agreement (CLA).

## Releases and signing

Two policies are enforced by repository rulesets.

### Cryptographically signed commits

Commits on `main` must carry a verified signature (separate from the DCO
`Signed-off-by` line above). Set up SSH commit signing once:

```bash
git config --global gpg.format ssh
git config --global user.signingkey ~/.ssh/id_ed25519.pub
git config --global commit.gpgsign true
```

Then register the **same** key on GitHub as a *Signing Key* (Settings → SSH and
GPG keys → New SSH key → Key type: Signing Key), or:

```bash
gh ssh-key add ~/.ssh/id_ed25519.pub --type signing --title "commit signing"
```

Your commit email must be a verified email on your GitHub account, or commits
show as "Unverified".

### Pinning and immutable tags

- There are no floating major tags. Pin each action to the commit SHA of a release, with its version as a comment.
  `setup` is the action at the repository root; every other action is in its own folder:

  ```yaml
  uses: ilterohq/iltero-actions@<release-commit-sha>  # v0.3.0
  uses: ilterohq/iltero-actions/<action>@<release-commit-sha>  # v0.3.0
  ```

- Published tags are immutable. A ruleset blocks moving or deleting a tag, so a version always points at the same
  commit.

### Publishing a release

A maintainer makes a release with the Release workflow. First, move the changes under "Unreleased" in
[CHANGELOG.md](CHANGELOG.md) into a section for the new version, such as `## [0.3.0] - 2026-11-20`, and merge that
to `main`. Then start the workflow by hand on `main`, with the version:

```bash
gh workflow run release.yml --ref main -f version=v0.3.0
```

The workflow publishes nothing until every step passes:

1. It checks that the run is on `main`, that the version has the form `vX.Y.Z`, with an optional suffix such as
   `-rc.1`, that no tag for that version exists, that `CHANGELOG.md` has a section for it, and that the version of Open
   Policy Agent (OPA), the tool that evaluates policies, has been public for at least 14 days. To release sooner, for
   example to ship a security fix, add `-f skip_opa_waiting_period=true` to the `gh workflow run` command. The run then
   shows a warning that the wait was skipped.
2. It runs CI on the commit being released.
3. It creates the version's tag at that commit, then the GitHub release on that tag, with the version's
   `CHANGELOG.md` section as its notes. A version with a suffix, such as `v0.3.0-rc.1`, is published as a pre-release.

A run started on another branch publishes nothing: every job shows as skipped.
