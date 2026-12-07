#!/usr/bin/env bats
#
# Tests for scripts/check-pinned-releases.py, which compares the pinned
# Terraform version with HashiCorp's newest release. The tests replace the
# network with a stand-in that returns a fixed answer.

load test_helper

setup() {
  SCRIPT="${REPO_ROOT}/scripts/check-pinned-releases.py"
  ADAPTER="${BATS_TEST_TMPDIR}/tool.sh"
  ANSWER="${BATS_TEST_TMPDIR}/answer.json"
  REPORT="${BATS_TEST_TMPDIR}/report.md"
  pin "1.16.5"
  # Runs the script's main function with the adapter ADAPTER, an opener that
  # returns the bytes of ANSWER, or fails when ANSWER is network-error, and
  # the time NOW.
  RUNNER="${BATS_TEST_TMPDIR}/run_check.py"
  cat > "${RUNNER}" << 'PY'
import datetime, importlib.util, pathlib, sys, urllib.error
script, adapter, answer, report, now = sys.argv[1:6]
spec = importlib.util.spec_from_file_location("check_pinned_releases", script)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
module.TERRAFORM_ADAPTER = pathlib.Path(adapter)

class Answer:
    def __init__(self, data):
        self.data = data
    def __enter__(self):
        return self
    def __exit__(self, *args):
        return False
    def read(self, size):
        return self.data[:size]

class Opener:
    def open(self, request, timeout):
        print("asked " + request.full_url, file=sys.stderr)
        if answer == "network-error":
            raise urllib.error.URLError("no route to host")
        return Answer(pathlib.Path(answer).read_bytes())

sys.exit(module.main(["--report", report], Opener(), datetime.datetime.fromisoformat(now)))
PY
}

# Pins VERSION in the stand-in adapter.
pin() {
  printf '#!/bin/bash\nreadonly TOOL_DEFAULT_VERSION="%s"\n' "$1" > "${ADAPTER}"
}

# Writes HashiCorp's answer: one release per argument, as
# VERSION|PRERELEASE|TIME.
answer() {
  local entry version prerelease time first=true
  {
    echo "["
    for entry in "$@"; do
      IFS='|' read -r version prerelease time <<< "${entry}"
      [[ "${first}" == true ]] || echo ","
      first=false
      printf '{"version": %s, "is_prerelease": %s, "timestamp_created": "%s"}' "${version}" "${prerelease}" "${time}"
    done
    echo "]"
  } > "${ANSWER}"
}

# Runs the script at NOW, by default 2026-12-07 12:00 UTC.
check() {
  run python3 -I "${RUNNER}" "${SCRIPT}" "${ADAPTER}" "${ANSWER}" "${REPORT}" "${1:-2026-12-07T12:00:00+00:00}"
}

@test "a pin at the newest release reports it and exits 0" {
  answer '"1.16.5"|false|2026-11-01T10:00:00.123Z' '"1.16.4"|false|2026-10-01T10:00:00Z'
  check
  [ "${status}" -eq 0 ]
  grep -qx "| Terraform | 1.16.5 | 1.16.5 | 2026-11-01 10:00 | yes |" "${REPORT}"
  grep -qx "The pin is HashiCorp's newest release." "${REPORT}"
}

@test "the script asks HashiCorp for its newest releases over HTTPS" {
  answer '"1.16.5"|false|2026-11-01T10:00:00Z'
  check
  [[ "${output}" == *"asked https://api.releases.hashicorp.com/v1/releases/terraform?limit=20"* ]]
}

@test "a pin older than the newest release is reported and exits 3" {
  answer '"1.17.3"|false|2026-12-02T13:43:53.934Z' '"1.16.5"|false|2026-09-01T10:00:00Z'
  check
  [ "${status}" -eq 3 ]
  grep -qx "| Terraform | 1.16.5 | 1.17.3 | 2026-12-02 13:43 | no |" "${REPORT}"
  grep -qx "A newer Terraform release exists." "${REPORT}"
}

@test "a newest release older than the pin is reported, exits 3 and is never called current" {
  answer '"1.16.4"|false|2026-10-01T10:00:00Z'
  check
  [ "${status}" -eq 3 ]
  grep -qx "HashiCorp's newest release is older than the pin." "${REPORT}"
  ! grep -q "newest release\.$" "${REPORT}" || false
}

@test "versions compare as numbers, not as text" {
  pin "1.9.0"
  answer '"1.9.0"|false|2026-10-01T10:00:00Z' '"1.10.0"|false|2026-09-01T10:00:00Z'
  check
  [ "${status}" -eq 3 ]
  grep -q "| Terraform | 1.9.0 | 1.10.0 |" "${REPORT}"
}

@test "a version with fewer numbers equals the same version with trailing zeros" {
  pin "1.16"
  answer '"1.16.0"|false|2026-10-01T10:00:00Z'
  check
  [ "${status}" -eq 0 ]
}

@test "pre-releases are never the newest release" {
  answer '"1.18.0-rc1"|true|2026-12-05T10:00:00Z' '"1.16.5"|false|2026-11-01T10:00:00Z'
  check
  [ "${status}" -eq 0 ]
  ! grep -q "rc1" "${REPORT}" || false
}

@test "an answer with no release other than pre-releases is refused" {
  answer '"1.18.0-rc1"|true|2026-12-05T10:00:00Z'
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"lists no release that is not a pre-release"* ]]
  [ ! -e "${REPORT}" ]
}

@test "the waiting period passes 14 days after the release" {
  answer '"1.17.0"|false|2026-11-23T12:00:00Z'
  check "2026-12-07T11:59:59+00:00"
  grep -q "| no |$" "${REPORT}"
  check "2026-12-07T12:00:00+00:00"
  grep -q "| yes |$" "${REPORT}"
}

@test "an upstream version that is not plain numbers is refused" {
  local version
  for version in '"1.17.3\n"' '"v1.17.3"' '"1.17.3-beta"' '"1"' '"1.2.3.4.5"' 1.17 null \
    "\"1.$(printf '9%.0s' {1..100}).0\""; do
    answer "${version}|false|2026-11-01T10:00:00Z"
    check
    [ "${status}" -eq 1 ] || { echo "accepted ${version}"; false; }
    [[ "${output}" == *"a version is not plain numbers separated by dots"* ]]
  done
}

@test "an upstream time that is not a UTC time is refused" {
  local time
  for time in "2026-11-01T10:00:00+01:00" "2026-11-01 10:00:00Z" "2026-11-01T10:00:00Z\\n" "2026-13-01T10:00:00Z" ""; do
    answer "\"1.16.5\"|false|${time}"
    check
    [ "${status}" -eq 1 ] || { echo "accepted ${time}"; false; }
    [[ "${output}" == *"a release time is not a UTC time"* ]]
  done
}

@test "an answer that is not a list of releases is refused" {
  local entry body message
  for entry in \
    '{"version": "1.16.5"}|is not a list of releases' \
    '["1.16.5"]|has an unexpected shape' \
    '[{"version": "1.16.5", "is_prerelease": "no"}]|has an unexpected shape' \
    'not json|is not JSON'; do
    body="${entry%|*}" message="${entry##*|}"
    echo "${body}" > "${ANSWER}"
    check
    [ "${status}" -eq 1 ] || { echo "accepted ${body}"; false; }
    [[ "${output}" == *"${message}"* ]] || { echo "${body}: ${output}"; false; }
  done
}

@test "a release list that cannot be fetched stops the script" {
  ANSWER="network-error"
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Error: HashiCorp's release list could not be read."* ]]
}

@test "a report that cannot be written stops the script" {
  answer '"1.16.5"|false|2026-11-01T10:00:00Z'
  REPORT="${BATS_TEST_TMPDIR}/missing/report.md"
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Error: the report could not be written"* ]]
}

@test "an answer larger than the cap is refused" {
  python3 -I -c 'import sys; sys.stdout.write("[" + " " * (1024 * 1024) + "]")' > "${ANSWER}"
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"larger than the script reads"* ]]
}

@test "a pin that is missing, doubled or not plain numbers stops the script" {
  answer '"1.16.5"|false|2026-11-01T10:00:00Z'
  local adapter
  for adapter in '' 'readonly TOOL_DEFAULT_VERSION="1.16.5"\nreadonly TOOL_DEFAULT_VERSION="1.16.5"' \
    'readonly TOOL_DEFAULT_VERSION="latest"' 'readonly TOOL_DEFAULT_VERSION=1.16.5'; do
    printf '%b\n' "${adapter}" > "${ADAPTER}"
    check
    [ "${status}" -eq 1 ] || { echo "accepted ${adapter}"; false; }
    [[ "${output}" == *"does not pin exactly one version"* || "${output}" == *"a version is not plain numbers"* ]] \
      || { echo "${adapter}: ${output}"; false; }
  done
  rm "${ADAPTER}"
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"the Terraform adapter could not be read"* ]]
}

@test "the script reads the pin from the Terraform adapter" {
  run python3 -I -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("check_pinned_releases", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
print(module.read_pin(module.TERRAFORM_ADAPTER))' "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -qx "readonly TOOL_DEFAULT_VERSION=\"${output}\"" "${REPO_ROOT}/scripts/iac/tools/terraform/tool.sh"
}

@test "a redirect is followed only over HTTPS to the same host and port, and the list is read only over HTTPS" {
  run python3 -I -c '
import importlib.util, sys, urllib.request
spec = importlib.util.spec_from_file_location("check_pinned_releases", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
handler = module.SameHostRedirectHandler()
request = urllib.request.Request("https://api.releases.hashicorp.com/v1/releases/terraform")
assert handler.redirect_request(request, None, 302, "Found", {}, "https://api.releases.hashicorp.com/v1/releases/terraform?page=1") is not None
for target in (
    "https://elsewhere.example/list",
    "http://api.releases.hashicorp.com/v1/releases/terraform",
    "https://api.releases.hashicorp.com:8443/v1/releases/terraform",
):
    try:
        handler.redirect_request(request, None, 302, "Found", {}, target)
    except module.CheckError:
        continue
    sys.exit("followed " + target)
assert any(isinstance(h, module.SameHostRedirectHandler) for h in module.build_opener().handlers)
try:
    module.fetch_json("http://api.releases.hashicorp.com/v1/releases/terraform", module.build_opener())
except module.CheckError:
    sys.exit(0)
sys.exit("read over HTTP")' "${SCRIPT}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "a missing report option is a usage error" {
  run python3 -I "${SCRIPT}"
  [ "${status}" -eq 2 ]
}

# --- the workflow ------------------------------------------------------------

WORKFLOW="${REPO_ROOT}/.github/workflows/scheduled-checks.yml"

# Prints the lines of JOB in the workflow.
job() {
  awk -v name="$1:" '/^  [a-z-]+:$/ { inside = ($1 == name) } inside' "${WORKFLOW}"
}

@test "the check job skips forks, may only read the repository and keeps no credential" {
  local check
  check="$(job check)"
  [ -n "${check}" ]
  grep -qx "    if: github.repository == 'ilterohq/iltero-actions'" <<< "${check}"
  [ "$(grep -E '^      [a-z-]+: (read|write)' <<< "${check}")" = "      contents: read # read the repository" ]
  [ "$(grep -c 'persist-credentials: false' <<< "${check}")" -eq "$(grep -c 'actions/checkout@' <<< "${check}")" ]
  grep -qx '^permissions: {}$' "${WORKFLOW}"
}

@test "the issue job may only write issues, and runs on the default branch after a failure or a finding" {
  local issue
  issue="$(job issue)"
  [ -n "${issue}" ]
  [ "$(grep -E '^      [a-z-]+: (read|write)' <<< "${issue}")" = "      issues: write # open or update the scheduled-check issue" ]
  ! grep -q 'actions/checkout@' <<< "${issue}" || false
  grep -qx "      always() &&" <<< "${issue}"
  grep -qx "      (needs.check.result == 'failure' || needs.check.outputs.report != '') &&" <<< "${issue}"
  grep -qx "      (github.event_name == 'schedule' ||" <<< "${issue}"
  grep -qx "      github.ref == format('refs/heads/{0}', github.event.repository.default_branch))" <<< "${issue}"
  # A failed check gets fixed text, never a partial report.
  grep -qx '          if \[\[ "\${CHECK_RESULT}" == failure \]\]; then' <<< "${issue}"
  grep -qx '            body="The scheduled check could not run to the end. See the run: \${RUN_URL}"' <<< "${issue}"
}

@test "the release check goes on only when the script exits 0 or 3" {
  local check
  check="$(job check)"
  grep -qx '            0 | 3) echo "code=${rc}" >> "${GITHUB_OUTPUT}" ;;' <<< "${check}"
  grep -qx '            \*) exit "${rc}" ;;' <<< "${check}"
}

@test "the scheduled checks audit with the same Python version the setup action installs the CLI with" {
  local setup_version workflow_version
  setup_version="$(grep -E '^ +python-version:' "${REPO_ROOT}/setup/action.yml" | tr -d "\"' " | cut -d: -f2)"
  workflow_version="$(grep -E '^ +python-version:' "${WORKFLOW}" | tr -d "\"' " | cut -d: -f2)"
  [ -n "${setup_version}" ]
  [ "$(wc -l <<< "${setup_version}")" -eq 1 ]
  [ "${workflow_version}" = "${setup_version}" ]
}
