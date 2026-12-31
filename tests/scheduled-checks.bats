#!/usr/bin/env bats
#
# Tests for the weekly scheduled checks: the text of the issue, which
# scripts/scheduled-check-report.py writes, and the workflow that opens,
# updates or closes the issue. The workflow's steps run as they are written,
# with stand-ins for the programs that use the network.

load test_helper

WORKFLOW="${REPO_ROOT}/.github/workflows/scheduled-checks.yml"
FOUND='{"dependencies": [{"name": "idna", "version": "3.7", "vulns": []}, {"name": "jinja2", "version": "2.11.0", "vulns": [{"id": "PYSEC-2026-1473"}, {"id": "GHSA-h75v-3vvj-5mfj"}, {"id": "PYSEC-2026-1473"}]}]}'
CLEAN='{"dependencies": [{"name": "idna", "version": "3.7", "vulns": []}]}'
NOT_FINISHED="did not finish, so this result may leave out a vulnerability"
ADDED_BELOW=$'\n\n---\n\nIn a later run, at least one check did not finish. The findings above may still apply. The result of that run:\n\n'
NOT_COMPARED="could not be compared with HashiCorp's newest release"

setup() {
  make_runner
  export RUN_URL="https://github.com/ilterohq/iltero-actions/actions/runs/1"
  AUDIT="${RUNNER_TEMP}/audit.json"
  RELEASES="${RUNNER_TEMP}/releases.md"
  ISSUE="${RUNNER_TEMP}/issue.md"
  RESULT="${RUNNER_TEMP}/result"
}

# Writes the table that check-pinned-releases.py gives on 2026-12-20 when the
# pin is 1.17.3 and HashiCorp's newest release is VERSION, published on DATE.
newer_release() {
  printf 'readonly TOOL_DEFAULT_VERSION="1.17.3"\n' > "${BATS_TEST_TMPDIR}/tool.sh"
  python3 -I - "${REPO_ROOT}/scripts/check-pinned-releases.py" "${BATS_TEST_TMPDIR}/tool.sh" "$1" "$2" > "${RELEASES}" << 'PY'
import datetime, importlib.util, io, json, pathlib, sys
script, adapter, version, date = sys.argv[1:]
spec = importlib.util.spec_from_file_location("check_pinned_releases", script)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
answer = [{"version": version, "is_prerelease": False, "timestamp_created": date + "T10:00:00Z"}]

class Opener:
    def open(self, request, timeout):
        return io.BytesIO(json.dumps(answer).encode())

now = datetime.datetime(2026, 12, 20, tzinfo=datetime.timezone.utc)
print(module.check(pathlib.Path(adapter), Opener(), now)[1])
PY
}

# Writes the issue text for the exit codes AUDIT_CODE and RELEASES_CODE, and
# the result to the file RESULT.
report() {
  python3 -I "${REPO_ROOT}/scripts/scheduled-check-report.py" --audit "${AUDIT}" --audit-code "$1" \
    --releases "${RELEASES}" --releases-code "$2" --run-url "${RUN_URL}" --output "${ISSUE}" > "${RESULT}"
}

# --- the issue text -----------------------------------------------------------

@test "nothing is written when the audit finds nothing and the pin is current" {
  echo "${CLEAN}" > "${AUDIT}"
  report 0 0
  [ -f "${ISSUE}" ]
  [ ! -s "${ISSUE}" ]
}

@test "the issue names each vulnerability once, by package, version and ID" {
  echo "${FOUND}" > "${AUDIT}"
  report 1 0
  [ "$(grep -cxF '| jinja2 | 2.11.0 | PYSEC-2026-1473 |' "${ISSUE}")" -eq 1 ]
  grep -qxF '| jinja2 | 2.11.0 | GHSA-h75v-3vvj-5mfj |' "${ISSUE}"
  ! grep -q 'idna' "${ISSUE}" || false
  ! grep -qF "${NOT_FINISHED}" "${ISSUE}" || false
  ! grep -q 'Terraform' "${ISSUE}" || false
  grep -qxF "See the run: ${RUN_URL}" "${ISSUE}"
}

@test "the issue shows the release table when the pin is not the newest release" {
  echo "${CLEAN}" > "${AUDIT}"
  newer_release 1.18.0 2026-12-01
  report 0 3
  grep -qxF '| Terraform | 1.17.3 | 1.18.0 | 2026-12-01 10:00 | yes |' "${ISSUE}"
  ! grep -q 'vulnerabilit' "${ISSUE}" || false
}

@test "a failed release comparison does not hide the vulnerabilities" {
  local code
  echo "${FOUND}" > "${AUDIT}"
  for code in 1 2; do
    report 1 "${code}"
    grep -qF "${NOT_COMPARED}" "${ISSUE}"
    grep -qxF '| jinja2 | 2.11.0 | PYSEC-2026-1473 |' "${ISSUE}"
  done
}

@test "a failed audit is reported and does not hide a newer release" {
  newer_release 1.18.0 2026-12-01
  report 1 3
  grep -qF "${NOT_FINISHED}" "${ISSUE}"
  grep -qF '| Terraform | 1.17.3 | 1.18.0 |' "${ISSUE}"
}

@test "an audit whose file and exit code disagree did not finish, and the log says why" {
  echo "${CLEAN}" > "${AUDIT}"
  run report 1 0
  [ "${status}" -eq 0 ]
  [[ "${output}" == "The audit did not finish: pip-audit's exit code 1 does not match its file." ]]
  grep -qF "${NOT_FINISHED}" "${ISSUE}"
  report 2 0
  grep -qF "${NOT_FINISHED}" "${ISSUE}"
  echo "${FOUND}" > "${AUDIT}"
  report 0 0
  grep -qF "${NOT_FINISHED}" "${ISSUE}"
}

@test "an audit file with an unexpected shape did not finish, and none of its text is copied" {
  local content
  for content in 'not json' '[]' 'null' '{"dependencies": null}' '{"dependencies": []}' \
    '{"dependencies": [{"name": "attack", "skip_reason": "x"}]}' '{"dependencies": ["attack"]}' \
    '{"dependencies": [{"name": "@attack", "version": "1.0", "vulns": [{"id": "CVE-2026-1"}]}]}' \
    '{"dependencies": [{"name": "a", "version": "[attack](https://example.com)", "vulns": [{"id": "CVE-2026-1"}]}]}' \
    '{"dependencies": [{"name": "a", "version": "1.0", "vulns": [{"id": "CVE-2026-1\nattack"}]}]}' \
    '{"dependencies": [{"name": "a", "version": "1.0", "vulns": [{"id": 7, "description": "attack"}]}]}'; do
    echo "${content}" > "${AUDIT}"
    run report 0 0
    [ "${status}" -eq 0 ]
    grep -qF "${NOT_FINISHED}" "${ISSUE}" || { echo "accepted ${content}"; false; }
    [[ "${output}" == "The audit did not finish: "* ]]
    ! grep -q 'attack' "${ISSUE}" || { echo "copied ${content}"; false; }
    [[ "${output}" != *attack* ]] || { echo "logged ${content}"; false; }
  done
}

@test "a package the script cannot read does not hide the vulnerabilities of the others" {
  echo "${FOUND/'"id": "GHSA-h75v-3vvj-5mfj"'/'"id": 7'}" > "${AUDIT}"
  run report 1 0
  [[ "${output}" == "The audit did not finish: package 2 in pip-audit's file has an unexpected form." ]]
  grep -qF "${NOT_FINISHED}" "${ISSUE}"
  grep -qxF '| jinja2 | 2.11.0 | PYSEC-2026-1473 |' "${ISSUE}"
}

@test "the result is clean or findings only when both checks finished, and partial otherwise" {
  newer_release 1.18.0 2026-12-01
  local audit audit_code releases_code expected
  while read -r audit audit_code releases_code expected; do
    echo "${!audit}" > "${AUDIT}"
    report "${audit_code}" "${releases_code}"
    [ "$(cat "${RESULT}")" = "${expected}" ] || { echo "${audit} ${audit_code} ${releases_code}: $(cat "${RESULT}")"; false; }
  done << 'CASES'
CLEAN 0 0 clean
FOUND 1 0 findings
CLEAN 0 3 findings
FOUND 1 3 findings
CLEAN 1 0 partial
CLEAN 1 3 partial
FOUND 2 0 partial
CLEAN 0 1 partial
CLEAN 1 1 partial
FOUND 1 1 partial
CASES
}

@test "the marker changes when a finding changes, and not when only the newest release does" {
  local first
  echo "${FOUND}" > "${AUDIT}"
  newer_release 1.18.0 2026-12-01
  report 1 3
  first="$(tail -n 1 "${ISSUE}")"
  [[ "${first}" =~ ^'<!-- findings '[0-9a-f]{64}' -->'$ ]]
  newer_release 1.18.1 2026-12-02
  report 1 3
  [ "$(tail -n 1 "${ISSUE}")" = "${first}" ]
  newer_release 1.18.0 2026-12-15
  report 1 3
  [ "$(tail -n 1 "${ISSUE}")" != "${first}" ]
  newer_release 1.18.0 2026-12-01
  echo "${FOUND/2.11.0/2.11.1}" > "${AUDIT}"
  report 1 3
  [ "$(tail -n 1 "${ISSUE}")" != "${first}" ]
}

@test "a missing release table or an output that cannot be written stops the script" {
  echo "${CLEAN}" > "${AUDIT}"
  run report 0 3
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Error: a file could not be read or written"* ]]
  ISSUE="${BATS_TEST_TMPDIR}/missing/issue.md"
  run report 0 0
  [ "${status}" -eq 1 ]
}

# --- the workflow -------------------------------------------------------------

# Prints the lines of JOB in the workflow.
job() {
  awk -v name="$1:" '/^  [a-z-]+:$/ { inside = ($1 == name) } inside' "${WORKFLOW}"
}

# Runs the script of the workflow step NAME the way GitHub does.
run_step() {
  local script
  script="$(awk -v name="      - name: $1" '
    /^      - / { inside = ($0 == name); body = 0 }
    /^ ? ? ? ? ?[^ ]/ { inside = 0 }
    inside && body { sub(/^          /, ""); print }
    inside && /^        run: \|$/ { body = 1 }' "${WORKFLOW}")"
  [ -n "${script}" ] || { echo "no step '$1' with a script"; return 1; }
  (cd "${REPO_ROOT}" && bash --noprofile --norc -eo pipefail -c "${script}")
}

# A stand-in for gh that keeps the one open issue's text in the file open-issue
# and logs each command that changes it.
stub_gh() {
  export OPEN_ISSUE="${BATS_TEST_TMPDIR}/open-issue" TITLE="title"
  cat > "${STUBS}/gh" << 'SH'
#!/bin/bash
set -euo pipefail
case "$2" in
  list) [[ ! -e "${OPEN_ISSUE}" ]] || echo 7 ;;
  view) cat "${OPEN_ISSUE}" ;;
  create | edit)
    if [[ "${*: -2:1}" == --body ]]; then echo "${*: -1}"; else cat; fi > "${OPEN_ISSUE}"
    echo "$2" >> "${STUB_LOG}"
    ;;
  comment) echo "$2" >> "${STUB_LOG}"; echo "${*: -1}" > "${OPEN_ISSUE}.comment" ;;
  close) rm "${OPEN_ISSUE}"; echo "$2" >> "${STUB_LOG}" ;;
  *) exit 64 ;;
esac
SH
  chmod +x "${STUBS}/gh"
}

# Runs the issue step for the check's RESULT and issue text REPORT, and
# requires that it ran the gh commands EXPECTED.
issue_step() {
  : > "${STUB_LOG}"
  CHECK_RESULT="$1" REPORT="$2" run_step "Open, update or close the issue"
  [ "$(xargs < "${STUB_LOG}")" = "$3" ] || { echo "ran: $(xargs < "${STUB_LOG}"), expected: $3"; return 1; }
}

@test "the workflow comments on the open issue only when the result changed" {
  stub_gh
  local first changed
  echo "${FOUND}" > "${AUDIT}"
  report 1 0
  first="$(cat "${ISSUE}")"
  newer_release 1.18.0 2026-12-01
  report 1 3
  changed="$(cat "${ISSUE}")"
  issue_step findings "${first}" "create"
  [ "$(cat "${OPEN_ISSUE}")" = "${first}" ]
  issue_step findings "${first}" "edit"
  issue_step findings "${changed}" "comment edit"
  [ "$(cat "${OPEN_ISSUE}")" = "${changed}" ]
}

@test "the workflow closes the issue when nothing is found, and opens a new one when a problem returns" {
  stub_gh
  echo "${FOUND}" > "${AUDIT}"
  report 1 0
  issue_step clean "" ""
  issue_step findings "$(cat "${ISSUE}")" "create"
  issue_step clean "" "close"
  issue_step findings "$(cat "${ISSUE}")" "create"
}

@test "a check that did not finish never closes the issue or changes its findings, and a comment says so" {
  stub_gh
  local result found
  echo "${FOUND}" > "${AUDIT}"
  report 1 0
  found="$(cat "${ISSUE}")"
  issue_step findings "${found}" "create"
  for result in unfinished ""; do
    issue_step "${result}" "" "comment"
    [ "$(cat "${OPEN_ISSUE}")" = "${found}" ]
    grep -qF "The scheduled check could not run to the end" "${OPEN_ISSUE}.comment"
  done
  rm "${OPEN_ISSUE}"
  # The report of a job that did not finish is never shown.
  issue_step unfinished "${found}" "create"
  grep -qF "The scheduled check could not run to the end, so it may have missed a problem. See the run: ${RUN_URL}" "${OPEN_ISSUE}"
  ! grep -q jinja2 "${OPEN_ISSUE}" || false
  issue_step findings "${found}" "comment edit"
}

@test "a partial result keeps the open issue's text and is added below it once, with one comment" {
  stub_gh
  local found partial
  echo "${FOUND}" > "${AUDIT}"
  report 1 0
  found="$(cat "${ISSUE}")"
  rm "${AUDIT}"
  newer_release 1.18.0 2026-12-01
  report 1 3
  partial="$(cat "${ISSUE}")"
  issue_step findings "${found}" "create"
  issue_step partial "${partial}" "comment edit"
  [ "$(cat "${OPEN_ISSUE}")" = "${found}""${ADDED_BELOW}""${partial}" ]
  grep -qF "At least one of the scheduled checks did not finish." "${OPEN_ISSUE}.comment"
  issue_step partial "${partial}" ""
  # The same findings as before are no change, and a full result replaces the text.
  issue_step findings "${found}" "edit"
  [ "$(cat "${OPEN_ISSUE}")" = "${found}" ]
  # The text no longer shows the partial result, so it is new again.
  issue_step partial "${partial}" "comment edit"
}

@test "a new partial result is added below an earlier one, and a clean check closes the issue" {
  stub_gh
  local first second
  echo "${CLEAN}" > "${AUDIT}"
  report 1 0
  first="$(cat "${ISSUE}")"
  report 0 1
  second="$(cat "${ISSUE}")"
  issue_step partial "${first}" "create"
  [ "$(cat "${OPEN_ISSUE}")" = "${first}" ]
  issue_step partial "${second}" "comment edit"
  issue_step unfinished "" "comment"
  issue_step partial "${first}" ""
  [ "$(cat "${OPEN_ISSUE}")" = "${first}""${ADDED_BELOW}""${second}" ]
  issue_step clean "" "close"
}

@test "findings without a marker stop the issue step before it changes anything" {
  stub_gh
  echo "old text" > "${OPEN_ISSUE}"
  local result
  for result in findings partial; do
    CHECK_RESULT="${result}" REPORT="no marker" run run_step "Open, update or close the issue"
    [ "${status}" -ne 0 ]
    [ ! -s "${STUB_LOG}" ]
  done
}

@test "the check passes its result to the issue job, which closes the issue only on a clean one" {
  local check issue
  check="$(job check)"
  issue="$(job issue)"
  grep -qxF '      result: ${{ steps.report.outputs.result }}' <<< "${check}"
  grep -qxF '      report: ${{ steps.report.outputs.report }}' <<< "${check}"
  grep -qxF '          AUDIT_CODE: ${{ steps.audit.outputs.code }}' <<< "${check}"
  grep -qxF '          RELEASES_CODE: ${{ steps.releases.outputs.code }}' <<< "${check}"
  [ "$(grep -cE '^        id: (audit|releases|report)$' <<< "${check}")" -eq 3 ]
  grep -qxF "          CHECK_RESULT: \${{ needs.check.result == 'success' && needs.check.outputs.result || 'unfinished' }}" <<< "${issue}"
  grep -qxF '          REPORT: ${{ needs.check.outputs.report }}' <<< "${issue}"
}

@test "a clean check says so and passes on no report" {
  echo "${CLEAN}" > "${AUDIT}"
  AUDIT_CODE=0 RELEASES_CODE=0 run_step "Write the issue text"
  [ "$(cat "${GITHUB_OUTPUT}")" = "result=clean" ]
}

@test "the check steps go on after a finding or an error, and pass the exit codes and the report on" {
  # A pip-audit that finds something, and a release comparison that fails.
  printf '#!/bin/bash\nwhile [[ "$1" != --output ]]; do shift; done\nprintf "%%s" "${FOUND}" > "$2"\nexit 1\n' > "${STUBS}/pip-audit"
  chmod +x "${STUBS}/pip-audit"
  export FOUND
  run_step "Audit the Iltero CLI and the packages it needs"
  grep -qx 'code=1' "${GITHUB_OUTPUT}"
  : > "${GITHUB_OUTPUT}"
  local python
  python="$(command -v python3)"
  printf '#!/bin/bash\nexit 1\n' > "${STUBS}/python3"
  chmod +x "${STUBS}/python3"
  run_step "Compare the Terraform pin with the newest release"
  grep -qx 'code=1' "${GITHUB_OUTPUT}"
  : > "${GITHUB_OUTPUT}"
  printf '#!/bin/bash\nexec "%s" "$@"\n' "${python}" > "${STUBS}/python3"
  AUDIT_CODE=1 RELEASES_CODE=1 run_step "Write the issue text"
  grep -qx 'result=partial' "${GITHUB_OUTPUT}"
  grep -qE '^report<<report-[0-9a-f]{32}$' "${GITHUB_OUTPUT}"
  grep -qxF '| jinja2 | 2.11.0 | PYSEC-2026-1473 |' "${GITHUB_OUTPUT}"
  grep -qF "${NOT_COMPARED}" "${GITHUB_OUTPUT}"
}

@test "a check that finished passes on its findings, and one whose report failed passes on no result" {
  echo "${FOUND}" > "${AUDIT}"
  AUDIT_CODE=1 RELEASES_CODE=0 run_step "Write the issue text"
  grep -qx 'result=findings' "${GITHUB_OUTPUT}"
  : > "${GITHUB_OUTPUT}"
  # The release table is missing.
  AUDIT_CODE=1 RELEASES_CODE=3 run run_step "Write the issue text"
  [ "${status}" -ne 0 ]
  [ ! -s "${GITHUB_OUTPUT}" ]
}

@test "the audit covers the packages the setup action installs, and fails on a package it cannot check" {
  job check | grep -qxF '          pip-audit --strict --require-hashes --disable-pip --format json --desc off \'
  job check | grep -qxF '            --output "${RUNNER_TEMP}/audit.json" -r pins/cli-requirements.txt || rc=$?'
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

@test "the issue job may only write issues, and runs on the default branch after every check that was not skipped" {
  local issue
  issue="$(job issue)"
  [ -n "${issue}" ]
  [ "$(grep -E '^      [a-z-]+: (read|write)' <<< "${issue}")" = "      issues: write # open, update or close the scheduled-check issue" ]
  ! grep -q 'actions/checkout@' <<< "${issue}" || false
  grep -A5 -x '    if: >-' <<< "${issue}" | grep -qx "      always() &&"
  grep -qx "      needs.check.result != 'skipped' &&" <<< "${issue}"
  grep -qx "      (github.event_name == 'schedule' ||" <<< "${issue}"
  grep -qx "      github.ref == format('refs/heads/{0}', github.event.repository.default_branch))" <<< "${issue}"
}

@test "the workflow changes only an open issue that it opened itself, with the label and the exact title" {
  job issue | grep -qF -- 'gh issue list --state open --label scheduled-check --author app/github-actions'
  job issue | grep -qF -- 'select(.title == env.TITLE)'
}

@test "the scheduled checks audit with the same Python version the setup action installs the CLI with" {
  local setup_version workflow_version
  setup_version="$(grep -E '^ +python-version:' "${REPO_ROOT}/action.yml" | tr -d "\"' " | cut -d: -f2)"
  workflow_version="$(grep -E '^ +python-version:' "${WORKFLOW}" | tr -d "\"' " | cut -d: -f2)"
  [ -n "${setup_version}" ]
  [ "$(wc -l <<< "${setup_version}")" -eq 1 ]
  [ "${workflow_version}" = "${setup_version}" ]
}
