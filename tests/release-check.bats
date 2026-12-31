#!/usr/bin/env bats
#
# Tests for scripts/release-check.sh, which the Release workflow runs before
# it creates a tag.

load test_helper

setup() {
  make_runner
  export GITHUB_REF="refs/heads/main"
  export SKIP_OPA_WAITING_PERIOD=false
  # pip finds the iltero-schemas package in this folder, not on the network.
  PACKAGES="${BATS_TEST_TMPDIR}/packages"
  mkdir -p "${PACKAGES}"
  export PIP_NO_INDEX=1
  export PIP_FIND_LINKS="${PACKAGES}"
  CHECKOUT="${BATS_TEST_TMPDIR}/checkout"
  mkdir -p "${CHECKOUT}/pins"
  cd "${CHECKOUT}" || return
  git init -q -b main
  git -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m "release candidate"
  # An Open Policy Agent (OPA) release well past its waiting period.
  publish_opa "$(seconds_ago $((30 * DAY)))"
  cat > CHANGELOG.md << 'EOF'
# Changelog

## [Unreleased]

## [0.3.0] - 2026-11-20

### Added

- A new action.

## [0.2.0] - 2026-10-01

### Fixed

- An older fix.
EOF
  CHECK="${REPO_ROOT}/scripts/release-check.sh"
}

DAY=86400

# Prints the UTC time SECONDS ago, in the form the pin file uses.
seconds_ago() {
  python3 -c 'import sys
from datetime import datetime, timedelta, timezone
print((datetime.now(timezone.utc) - timedelta(seconds=int(sys.argv[1]))).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$1"
}

# Prints the UTC time 14 days after TIME, in the same form.
fourteen_days_after() {
  python3 -c 'import sys
from datetime import datetime, timedelta
form = "%Y-%m-%dT%H:%M:%SZ"
print((datetime.strptime(sys.argv[1], form) + timedelta(days=14)).strftime(form))' "$1"
}

# Publishes an iltero-schemas package whose OPA pin file holds CONTENT, or that
# has no such file when CONTENT is not given, and pins it.
publish_schemas() {
  local hash
  hash="$(python3 -I - "${PACKAGES}/iltero_schemas-1.0.0-py3-none-any.whl" "$@" << 'PY'
import hashlib, pathlib, sys, zipfile

wheel = pathlib.Path(sys.argv[1])
information = "iltero_schemas-1.0.0.dist-info"
with zipfile.ZipFile(wheel, "w") as archive:
    archive.writestr(f"{information}/METADATA", "Metadata-Version: 2.1\nName: iltero-schemas\nVersion: 1.0.0\nRequires-Dist: pydantic\n")
    archive.writestr(f"{information}/WHEEL", "Wheel-Version: 1.0\nRoot-Is-Purelib: true\nTag: py3-none-any\n")
    archive.writestr(f"{information}/RECORD", "")
    for content in sys.argv[2:]:
        archive.writestr("iltero_schemas/opa/PIN.json", content)
print(hashlib.sha256(wheel.read_bytes()).hexdigest())
PY
)"
  pin_schemas "${hash}"
}

# Pins the iltero-schemas package at the SHA-256 HASH, between two other
# packages.
pin_schemas() {
  local other
  other="$(printf 'a%.0s' {1..64})"
  printf '%s \\\n    --hash=sha256:%s \\\n    --hash=sha256:%s\n' \
    "idna==3.20" "${other}" "${other}" "iltero-schemas==1.0.0" "${other}" "$1" "six==1.17.0" "${other}" "${other}" \
    > pins/cli-requirements.txt
}

# Publishes and pins an iltero-schemas package that names an OPA release
# published at TIME.
publish_opa() {
  publish_schemas "{\"version\": \"1.23.2\", \"published_at\": \"$1\"}"
}

@test "a commit on main with a new version, its changelog section and an OPA version past its wait can be released" {
  run "${CHECK}" check v0.3.0
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"v0.3.0 can be released."* ]]
}

@test "a release is made from main only" {
  GITHUB_REF="refs/heads/dev" run "${CHECK}" check v0.3.0
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"A release is made from the main branch only. This run is on 'refs/heads/dev'."* ]]
}

@test "a version that is not vMAJOR.MINOR.PATCH is refused" {
  local version
  for version in 0.3.0 v0.3 v0.3.0.1 "v0.3.0 " latest; do
    run "${CHECK}" check "${version}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"The version must look like v1.2.3"* ]]
  done
}

@test "a version that already has a tag is refused" {
  git tag v0.3.0
  run "${CHECK}" check v0.3.0
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The tag v0.3.0 already exists."* ]]
}

@test "a version with no changelog section, or an empty one, is refused" {
  run "${CHECK}" check v0.4.0
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"CHANGELOG.md has no section for 0.4.0."* ]]
  printf '\n## [0.4.0] - 2026-12-01\n\n' >> CHANGELOG.md
  run "${CHECK}" check v0.4.0
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"CHANGELOG.md has no section for 0.4.0."* ]]
}

@test "a pre-release version with its own changelog section can be released" {
  printf '\n## [0.4.0-rc.1] - 2026-12-01\n\n- A candidate.\n' >> CHANGELOG.md
  run "${CHECK}" check v0.4.0-rc.1
  [ "${status}" -eq 0 ]
}

@test "a section heading for a longer version does not count for a shorter one" {
  sed -i.bak 's/## \[0.3.0\]/## [0.3.0-rc.1]/' CHANGELOG.md
  run "${CHECK}" check v0.3.0
  [ "${status}" -eq 1 ]
}

@test "a package that does not match its pinned hash stops the check, and the check's folder is removed" {
  pin_schemas "$(printf 'b%.0s' {1..64})"
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  mkdir -p "${TMPDIR}"
  run "${CHECK}" check v0.3.0
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The release check could not download the pinned iltero-schemas package. pip's output in the log says why."* ]]
  [[ "${output}" != *"can be released"* ]]
  [ -z "$(ls -A "${TMPDIR}")" ]
}

@test "iltero-schemas pinned without a hash is refused" {
  echo "iltero-schemas==1.0.0" > pins/cli-requirements.txt
  run "${CHECK}" check v0.3.0
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The release check could not download the pinned iltero-schemas package."* ]]
}

@test "a missing pin file is refused" {
  rm pins/cli-requirements.txt
  run "${CHECK}" check v0.3.0
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"pins/cli-requirements.txt is missing."* ]]
}

@test "a release waits until the OPA version it installs has been public for 14 days" {
  local published
  published="$(seconds_ago $((14 * DAY - 300)))"
  publish_opa "${published}"
  run "${CHECK}" check v0.3.0
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Open Policy Agent 1.23.2 has been public for less than 14 days. Release after $(fourteen_days_after "${published}"), or start the workflow with skip_opa_waiting_period set to true."* ]]
  [[ "${output}" != *"can be released"* ]]
  publish_opa "$(seconds_ago $((14 * DAY + 1)))"
  run "${CHECK}" check v0.3.0
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"::warning::"* ]]
}

@test "a maintainer can skip the OPA waiting period, and the run shows a warning" {
  local published
  published="$(seconds_ago "${DAY}")"
  publish_opa "${published}"
  SKIP_OPA_WAITING_PERIOD=true run "${CHECK}" check v0.3.0
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"::warning::This release installs Open Policy Agent 1.23.2, which has been public for less than 14 days, because skip_opa_waiting_period is true. The wait ends at $(fourteen_days_after "${published}")."* ]]
  [[ "${output}" == *"v0.3.0 can be released."* ]]
}

@test "an OPA release with a publication date in the future waits too" {
  publish_opa "$(seconds_ago "-${DAY}")"
  run "${CHECK}" check v0.3.0
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Open Policy Agent 1.23.2 has been public for less than 14 days."* ]]
}

@test "skipping the OPA waiting period does not skip the check of the package's hash" {
  pin_schemas "$(printf 'b%.0s' {1..64})"
  SKIP_OPA_WAITING_PERIOD=true run "${CHECK}" check v0.3.0
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"could not download the pinned iltero-schemas package"* ]]
}

@test "the choice to skip the OPA waiting period must be true or false" {
  local value
  for value in "" yes TRUE; do
    SKIP_OPA_WAITING_PERIOD="${value}" run "${CHECK}" check v0.3.0
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"The skip_opa_waiting_period input must be true or false. It is '${value}'."* ]]
  done
}

@test "an OPA pin that cannot be read is refused, also when the waiting period is skipped" {
  local content skip
  for content in "not JSON" "[]" '{"version": "1.23.2"}' '{"version": "1.23.2", "published_at": "yesterday"}' \
    '{"version": "1.23.2", "published_at": null}' '{"version": "::error::x", "published_at": "2026-01-01T00:00:00Z"}'; do
    publish_schemas "${content}"
    for skip in false true; do
      SKIP_OPA_WAITING_PERIOD="${skip}" run "${CHECK}" check v0.3.0
      [ "${status}" -eq 1 ]
      [[ "${output}" == *"could not read the Open Policy Agent version and its publication date from iltero_schemas/opa/PIN.json in the pinned iltero-schemas package."* ]]
    done
  done
  publish_schemas
  run "${CHECK}" check v0.3.0
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The pinned iltero-schemas package has no file iltero_schemas/opa/PIN.json."* ]]
}

@test "a pin file without iltero-schemas is refused, because it names no OPA release" {
  printf 'iltero-schemas-extra==1.0.0 \\\n    --hash=sha256:%s\n' "$(printf 'a%.0s' {1..64})" > pins/cli-requirements.txt
  run "${CHECK}" check v0.3.0
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"pins/cli-requirements.txt does not pin iltero-schemas."* ]]
}

@test "the release workflow keeps the OPA waiting period unless a maintainer chooses to skip it" {
  local workflow="${REPO_ROOT}/.github/workflows/release.yml"
  grep -A 4 "^      skip_opa_waiting_period:$" "${workflow}" | grep -qx "        default: false"
  # The workflow's own text is matched as written.
  # shellcheck disable=SC2016
  grep -qxF '          SKIP_OPA_WAITING_PERIOD: ${{ inputs.skip_opa_waiting_period }}' "${workflow}"
}

@test "the release notes are the version's changelog section, and nothing else" {
  run "${CHECK}" notes v0.3.0
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"- A new action."* ]]
  [[ "${output}" != *"0.3.0] -"* ]]
  [[ "${output}" != *"An older fix."* ]]
}

@test "the release notes refuse a malformed version and a version with no section" {
  run "${CHECK}" notes "v1;x"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The version must look like v1.2.3"* ]]
  run "${CHECK}" notes -x
  [ "${status}" -eq 1 ]
  run "${CHECK}" notes v0.9.0
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"CHANGELOG.md has no section for 0.9.0."* ]]
}

@test "the release is published only after the checks and CI pass, by a run started by hand" {
  local workflow="${REPO_ROOT}/.github/workflows/release.yml"
  grep -qx "  workflow_dispatch:" "${workflow}"
  ! grep -qE "^  (release|push):" "${workflow}" || false
  grep -qx "    needs: \[check, ci\]" "${workflow}"
  grep -qF 'scripts/release-check.sh check "${VERSION}"' "${workflow}"
  # The tag check sees every tag only with the full history.
  grep -qx "          fetch-depth: 0" "${workflow}"
}

@test "the release creates its tag at the checked commit first, and builds the release on that tag" {
  local workflow="${REPO_ROOT}/.github/workflows/release.yml"
  # The workflow's own text is matched as written.
  # shellcheck disable=SC2016
  grep -qF 'gh api "repos/${GITHUB_REPOSITORY}/git/refs" -f ref="refs/tags/${VERSION}" -f sha="${GITHUB_SHA}"' "${workflow}"
  grep -qF 'gh release create "${VERSION}" --verify-tag' "${workflow}"
  grep -qF '[[ "${VERSION}" != *-* ]] || release_kind=(--prerelease)' "${workflow}"
  [ "$(grep -c 'if: github.ref == '"'"'refs/heads/main'"'" "${workflow}")" -eq 2 ]
}

@test "the write token reaches only the step that creates the tag and the release" {
  local workflow="${REPO_ROOT}/.github/workflows/release.yml"
  [ "$(grep -c 'GH_TOKEN:' "${workflow}")" -eq 1 ]
  sed -n '/name: Write the release notes/,/name: Create the tag/p' "${workflow}" | { ! grep -q GH_TOKEN; }
}
