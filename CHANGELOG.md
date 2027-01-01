# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.3.0-rc.3] - 2027-01-01

The `setup` action now installs version 0.9.0rc1 of the Iltero CLI, a release candidate: a version published for testing
before the final version. You do not need to change your workflows, because no input or output of the actions changes.

## [0.3.0-rc.2] - 2026-12-31

The `cloud-role` input of `deploy` is now `cloud-identity`, a name that fits any cloud. Its value stays the same: the
Amazon Resource Name (ARN) of an AWS role. AWS is the only cloud `deploy` can sign in to. Rename the input in every
workflow that sets it. Until you do, `deploy` stops before it changes anything.

| Old name | New name |
| --- | --- |
| `cloud-role` | `cloud-identity` |

## [0.3.0-rc.1] - 2026-12-31

The first release of the Iltero GitHub Actions, which run the Iltero CLI in a GitHub workflow. They plan, check, deploy
and record infrastructure changes, and scan, check and record container images.
