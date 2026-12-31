#!/usr/bin/env bats
#
# Tests for scripts/lib/cli-stages.sh, the helpers that run the Iltero CLI.

load test_helper

@test "running the CLI stops with its own error when the CLI is not installed" {
  export RUNNER_TEMP="${BATS_TEST_TMPDIR}/runner"
  mkdir -p "${RUNNER_TEMP}"
  run bash -c 'source "$1/scripts/lib/common.sh"; source "$1/scripts/lib/cli-stages.sh"; run_cli_logged "$2" record scope x' _ "${REPO_ROOT}" "${BATS_TEST_TMPDIR}/answer.txt"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The Iltero CLI is not installed. Run the setup action first in this job."* ]]
  [[ "${output}" != *"command not found"* ]]
  [ ! -e "${BATS_TEST_TMPDIR}/answer.txt" ]
}

@test "the CLI's answer on whether a stage is required is kept in the unit's work folder" {
  make_runner
  local tools="${RUNNER_TEMP}/iltero-tools" work="${BATS_TEST_TMPDIR}/work"
  mkdir -p "${tools}/venv/bin" "${work}"
  printf '#!/bin/bash\necho "The pre_deploy stage is out of scope."\nexit 3\n' > "${tools}/venv/bin/iltero"
  chmod +x "${tools}/venv/bin/iltero"
  run bash -c 'source "$1/scripts/lib/common.sh"; source "$1/scripts/lib/cli-stages.sh"
    record_requires_stage "$2" out network pre_deploy 2>/dev/null' _ "${REPO_ROOT}" "${work}"
  [ "${status}" -eq 0 ]
  [ "${output}" == "false" ]
  grep -qx "The pre_deploy stage is out of scope." "${work}/scope-pre_deploy.txt"
}

@test "installing the scanners of an unknown change type is refused before the CLI runs" {
  make_runner
  run bash -c 'source "$1/scripts/lib/common.sh"; source "$1/scripts/lib/cli-stages.sh"
    install_scanners "$2" network plan' _ "${REPO_ROOT}" "${BATS_TEST_TMPDIR}/install.txt"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Unknown change type 'network'."* ]]
  [ ! -e "${BATS_TEST_TMPDIR}/install.txt" ]
}

@test "a record that did not pass the CLI's check reads does not verify for exit code 9 only" {
  run bash -c 'source "$1/scripts/lib/common.sh"; source "$1/scripts/lib/cli-stages.sh"
    record_failure_result 9; record_failure_result 5; record_failure_result 2' _ "${REPO_ROOT}"
  [ "${status}" -eq 0 ]
  [ "${output}" == $'record does not verify\nrecord could not be verified\nrecord could not be verified' ]
}

@test "an input whose file is not there names the path and the folder it starts from" {
  cd "${BATS_TEST_TMPDIR}"
  run bash -c 'source "$1/scripts/lib/common.sh"; source "$1/scripts/lib/cli-stages.sh"; require_named_file plan plan.json' _ "${REPO_ROOT}"
  [ "${status}" -eq 1 ]
  [ "${output}" = "::error::There is no file at 'plan.json', the path in the plan input. A relative path starts from ${PWD}." ]
}

# --- the record's summary ----------------------------------------------------

# A stand-in for the CLI's `record report --summary`. SUMMARY_TEXT is what it
# prints on stdout, SUMMARY_EXIT its exit code. It records its arguments.
summary_cli() {
  make_runner
  local tools="${RUNNER_TEMP}/iltero-tools"
  mkdir -p "${tools}/venv/bin"
  cat > "${tools}/venv/bin/iltero" << 'STUB'
#!/bin/bash
echo "iltero $*" >> "${STUB_LOG}"
echo "::error::injected by the record" >&2
printf '%s' "${SUMMARY_TEXT}"
exit "${SUMMARY_EXIT:-0}"
STUB
  chmod +x "${tools}/venv/bin/iltero"
  DETAILS="${BATS_TEST_TMPDIR}/details.md"
  WORK="${BATS_TEST_TMPDIR}/work"
  mkdir -p "${WORK}"
  echo "# Earlier unit" > "${DETAILS}"
}

# Runs append_record_summary for unit "net/work" with ARGS for the CLI.
append_summary() {
  run bash -c 'source "$1/scripts/lib/common.sh"; source "$1/scripts/lib/cli-stages.sh"; shift; append_record_summary "$@"' \
    _ "${REPO_ROOT}" "${DETAILS}" "net/work" "${BATS_TEST_TMPDIR}/out/units/net" "${WORK}" "$@"
}

@test "the record's summary is appended as the CLI wrote it, after what the details already hold" {
  summary_cli
  export SUMMARY_TEXT=$'## Record of <net>\n\n| Check | Result |\n| --- | --- |\n| a_b | not met |\n'
  append_summary --statement=statement.json
  [ "${status}" -eq 0 ]
  grep -qx "iltero record report ${BATS_TEST_TMPDIR}/out/units/net --summary --statement=statement.json" "${STUB_LOG}"
  [[ "${output}" != *"::warning::"* ]]
  [ "$(cat "${DETAILS}")" = "$(printf '# Earlier unit\n\n%s' "${SUMMARY_TEXT}")" ]
}

@test "the CLI's messages while it writes the summary are kept and shown with workflow commands paused" {
  summary_cli
  export SUMMARY_TEXT="summary"
  append_summary
  grep -qx "::error::injected by the record" "${WORK}/summary.txt"
  commands_paused_around "::error::injected by the record"
}

@test "a record that does not verify still shows its summary, with a warning, and the step goes on" {
  summary_cli
  export SUMMARY_TEXT="UNVERIFIED: the run statement does not hold" SUMMARY_EXIT=9
  append_summary
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"::warning::The record of unit 'net/work' does not verify. Its summary says why."* ]]
  grep -qx "UNVERIFIED: the run statement does not hold" "${DETAILS}"
}

@test "when the CLI writes no summary, a line says so, with a warning, and the step goes on" {
  local code
  for code in 2 4 5 7 1; do
    summary_cli
    export SUMMARY_TEXT="partial" SUMMARY_EXIT="${code}"
    append_summary
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"::warning::The CLI wrote no summary of the record of unit 'net/work'. This does not change the step's result. The CLI's output in the log says why."* ]]
    grep -qxF "The CLI wrote no summary of the record of unit net\\/work. The CLI's output in the log says why." "${DETAILS}"
    ! grep -q "partial" "${DETAILS}" || false
  done
}

@test "a summary that does not end with a line break gets one, so nothing joins its last line" {
  summary_cli
  export SUMMARY_TEXT="last line"
  append_summary
  [ "$(tail -n 1 "${DETAILS}")" = "last line" ]
  [ -z "$(tail -c 1 "${DETAILS}")" ]
}

@test "an empty summary counts as no summary" {
  summary_cli
  export SUMMARY_TEXT=""
  append_summary
  [ "${status}" -eq 0 ]
  grep -qF 'The CLI wrote no summary of the record of unit net\/work.' "${DETAILS}"
}

@test "a summary that fits the job summary exactly is appended" {
  summary_cli
  export SUMMARY_TEXT=$'summary line\n'
  head -c $((800000 - 1 - 13)) /dev/zero | tr '\0' x > "${DETAILS}"
  append_summary
  grep -qx "summary line" "${DETAILS}"
  [ "$(wc -c < "${DETAILS}")" -eq 800000 ]
}

@test "a summary too long for the job summary is never cut: it goes to the log whole, and a line points there" {
  summary_cli
  export SUMMARY_TEXT="summary line"
  head -c 799990 /dev/zero | tr '\0' x > "${DETAILS}"
  append_summary
  [ "${status}" -eq 0 ]
  commands_paused_around "summary line"
  ! grep -q "summary line" "${DETAILS}" || false
  grep -qxF 'The summary of the record of unit net\/work is too long for the job summary. It is in the log.' "${DETAILS}"
}

# --- verifying a record ------------------------------------------------------

@test "a record the step wrote is verified by the CLI, with its output kept and shown paused, and the CLI's code returned" {
  summary_cli
  run bash -c 'source "$1/scripts/lib/common.sh"; source "$1/scripts/lib/cli-stages.sh"; verify_written_record "$2" "$3" net' \
    _ "${REPO_ROOT}" "${WORK}" "${BATS_TEST_TMPDIR}/out"
  [ "${status}" -eq 0 ]
  grep -qx "iltero record verify ${BATS_TEST_TMPDIR}/out/units/net" "${STUB_LOG}"
  grep -qx "::error::injected by the record" "${WORK}/verify.txt"
  commands_paused_around "::error::injected by the record"
  SUMMARY_EXIT=9 run bash -c 'source "$1/scripts/lib/common.sh"; source "$1/scripts/lib/cli-stages.sh"; verify_written_record "$2" "$3" net' \
    _ "${REPO_ROOT}" "${WORK}" "${BATS_TEST_TMPDIR}/out"
  [ "${status}" -eq 9 ]
}
