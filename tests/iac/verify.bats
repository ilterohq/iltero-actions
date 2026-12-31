#!/usr/bin/env bats
#
# Tests for scripts/iac/verify.sh, the body of the `verify` action.

load ../test_helper

setup() {
  make_runner
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary.md"
  : > "${GITHUB_STEP_SUMMARY}"
  VERIFY="${REPO_ROOT}/scripts/iac/verify.sh"
  TOOLS="${RUNNER_TEMP}/iltero-tools"
  export MARKS="${BATS_TEST_TMPDIR}/marks"
  export OUT="${BATS_TEST_TMPDIR}/out"
  # The CLI stand-in lists these units when a test writes this file.
  export UNITS_JSON="${BATS_TEST_TMPDIR}/units.json"
  export WRITE_REPORT="true"
  export LINKED="false"
  export ENVIRONMENT="production"
  mkdir -p "${TOOLS}/venv/bin" "${MARKS}" "${OUT}"
  ln -s "$(command -v python3)" "${TOOLS}/venv/bin/python"

  # A stand-in for the CLI. `record build` makes the unit's record package unless
  # MARKS/exit-build-<unit> gives its exit code or MARKS/no-package-<unit>
  # exists; `record verify` exits with MARKS/exit-verify-<unit> or 0;
  # `record report --summary` exits 9 without writing when
  # MARKS/no-summary-<unit> exists, and exits 5 after writing part of a summary
  # when MARKS/part-summary-<unit> exists; `record report` writes
  # record-report.<format> into --out and exits with MARKS/exit-report-<unit>
  # or 0, or exits 5 without writing when MARKS/no-report-<unit> exists. With
  # MARKS/no-markdown-<unit>, it writes only the HTML page.
  cat > "${TOOLS}/venv/bin/iltero" << 'STUB'
#!/bin/bash
echo "iltero $* ILTERO_OPA_PATH=${ILTERO_OPA_PATH-none}" >> "${STUB_LOG}"
# Notes the signing keys file each call gets, and answers the fetch.
echo "$1 $2 ${ILTERO_SIGNING_KEYS_FILE-none}" >> "${BATS_TEST_TMPDIR}/keys-by-call"
if [[ "$1 $2" == "keys fetch" ]]; then
  echo "::warning::keys <fetched>"
  [[ ! -e "${MARKS}/exit-keys" ]] || exit "$(cat "${MARKS}/exit-keys")"
  [[ "$3" == --file && ! -e "$4" ]] || exit 2
  echo '{"kind": "SigningKeys"}' > "$4"
  exit 0
fi
if [[ "$1 $2" == "config show" ]]; then
  echo "{\"linked\": ${LINKED}}"
  exit 0
fi
if [[ "$1 $2" == "units list" ]]; then
  [[ ! -e "${UNITS_JSON:-}" ]] || { cat "${UNITS_JSON}"; exit 0; }
  echo '[{"name": "network", "working_directory": "units/network"}, {"name": "compute", "working_directory": "units/compute"}]'
  exit 0
fi
if [[ "$1 $2" == "record build" ]]; then
  unit="${4#--unit=}"
  [[ ! -e "${MARKS}/exit-build-${unit}" ]] || exit "$(cat "${MARKS}/exit-build-${unit}")"
  [[ -e "${MARKS}/no-package-${unit}" ]] || mkdir -p "${3#--out=}/units/${unit}/car-0001"
  echo "built <${unit}>"
  exit 0
fi
if [[ "$1 $2 $4" == "record report --summary" ]]; then
  unit="${3##*/units/}"
  [[ ! -e "${MARKS}/no-summary-${unit%%/*}" ]] || exit 9
  [[ ! -e "${MARKS}/part-summary-${unit%%/*}" ]] || { echo "### Summary of"; exit 5; }
  echo "### Summary of <${unit}>"
  exit 0
fi
if [[ "$1 $2" == "record report" ]]; then
  unit="$(basename "$(dirname "$3")")" format="${4#--format=}" dir="${5#--out=}"
  [[ "${format}" == markdown ]] && extension=md || extension="${format}"
  [[ -e "${MARKS}/no-report-${unit}" ]] && exit 5
  [[ -e "${MARKS}/no-markdown-${unit}" && "${format}" == markdown ]] && exit 0
  echo "report <${format}> of ${unit}" > "${dir}/record-report.${extension}"
  echo "report written for ${unit}"
  [[ ! -e "${MARKS}/exit-report-${unit}" ]] || exit "$(cat "${MARKS}/exit-report-${unit}")"
  exit 0
fi
if [[ "$1 $2" == "record verify" ]]; then
  unit="$(basename "$(dirname "$3")")"
  [[ ! -e "${MARKS}/exit-verify-${unit}" ]] || exit "$(cat "${MARKS}/exit-verify-${unit}")"
  exit 0
fi
STUB
  chmod +x "${TOOLS}/venv/bin/iltero"

  STACK="${BATS_TEST_TMPDIR}/stack"
  mkdir -p "${STACK}/units/network" "${STACK}/units/compute"
  cd "${STACK}" || return
  # The name the actions give this stack's work folder.
  STACK_FOLDER="$(stack_folder_name)"
}

@test "check refuses pull_request_target and workflow_run events, and needs setup" {
  GITHUB_EVENT_NAME=pull_request_target run "${VERIFY}" check
  [ "${status}" -eq 1 ]
  GITHUB_EVENT_NAME=workflow_run run "${VERIFY}" check
  [ "${status}" -eq 1 ]
  run "${VERIFY}" check
  [ "${status}" -eq 0 ]
  rm "${TOOLS}/venv/bin/iltero"
  run "${VERIFY}" check
  [ "${status}" -eq 1 ]
}

@test "each unit's record is built, then its record package verified, in the CLI's order" {
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 0 ]
  run bash -c "grep -oE '^iltero record (build|verify) [^ ]+' '${STUB_LOG}' | tr '\n' ','"
  [ "${output}" = "iltero record build --out=${OUT},iltero record verify ${OUT}/units/network/car-0001/,iltero record build --out=${OUT},iltero record verify ${OUT}/units/compute/car-0001/," ]
  grep -q "iltero record build --out=${OUT} --unit=network ILTERO_OPA_PATH=none" "${STUB_LOG}"
}

@test "an empty records directory is refused" {
  run "${VERIFY}" run ""
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The records-directory input is empty. Set it to the records-directory output of the deploy or record-iac action."* ]]
  ! grep -q "^packages-path=" "${GITHUB_OUTPUT}" || false
  ! grep -q "record build" "${STUB_LOG}" || false
}

@test "a missing relative records directory is named as given" {
  run "${VERIFY}" run "nowhere"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The records directory 'nowhere' does not exist. Set records-directory to the records-directory output of the deploy or record-iac action."* ]]
  ! grep -q "^packages-path=" "${GITHUB_OUTPUT}" || false
  ! grep -q "record build" "${STUB_LOG}" || false
}

@test "a missing records directory is refused" {
  run "${VERIFY}" run "${BATS_TEST_TMPDIR}/nowhere"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"does not exist"* ]]
}

@test "the step fails with the first failing unit's exit code" {
  echo 4 > "${MARKS}/exit-build-network"
  echo 9 > "${MARKS}/exit-verify-compute"
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 4 ]
}

@test "a stack with no unit stops the step" {
  echo '[]' > "${UNITS_JSON}"
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The CLI lists no units in this stack, so the action has nothing to do."* ]]
}

@test "the record packages artifact is named after the environment unless a name is given" {
  run "${VERIFY}" run "${OUT}"
  [ "$(output_value artifact-name)" = "iltero-record-packages-production-attempt-1" ]
  : > "${GITHUB_OUTPUT}"
  ARTIFACT_NAME=network-packages run "${VERIFY}" run "${OUT}"
  [ "$(output_value artifact-name)" = "network-packages-attempt-1" ]
}

@test "the summary names the environment" {
  run "${VERIFY}" run "${OUT}"
  grep -q "^## Iltero record packages: production$" "${GITHUB_STEP_SUMMARY}"
}

@test "an environment with a space is refused before anything runs" {
  ENVIRONMENT="prod env" run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The environment name '"*"' is not valid, because the action uses it in folder and file names. Use only letters, digits, '.', '_' and '-'. The name cannot be '.' or '..'."* ]]
}

@test "an environment that cannot name a directory or a file is refused before anything is written" {
  local name
  for name in .. . a/b ../x; do
    : > "${GITHUB_OUTPUT}"
    ENVIRONMENT="${name}" run "${VERIFY}" run "${OUT}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"The environment name '"*"' is not valid, because the action uses it in folder and file names."* ]]
    [ ! -s "${GITHUB_OUTPUT}" ]
  done
  ! grep -q "record build" "${STUB_LOG}" || false
}

@test "verify needs the environment" {
  ENVIRONMENT="" run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The environment input is required."* ]]
  ! grep -q "record build" "${STUB_LOG}" || false
}

@test "check refuses an artifact name that is not a valid name" {
  ARTIFACT_NAME="records/../x" run "${VERIFY}" check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The artifact name 'records/../x' is not valid."* ]]
}

@test "a relative records directory is given to the upload as an absolute path" {
  mkdir -p records
  run "${VERIFY}" run records
  [ "$(output_value packages-path)" = "${STACK}/records/units/*/car-*/" ]
}

@test "the record packages are uploaded from the path the step checked, and only when it ran" {
  grep -qF "if: always() && steps.verify.outputs.packages-path != ''" "${REPO_ROOT}/verify/action.yml"
  # The action's own text is matched as written.
  # shellcheck disable=SC2016
  grep -qF 'path: ${{ steps.verify.outputs.packages-path }}' "${REPO_ROOT}/verify/action.yml"
}

@test "each unit starts with an empty work directory" {
  mkdir -p "${RUNNER_TEMP}/iltero-verify/production/${STACK_FOLDER}/units/network"
  echo "old output" > "${RUNNER_TEMP}/iltero-verify/production/${STACK_FOLDER}/units/network/verify.txt"
  touch "${MARKS}/no-package-network"
  run "${VERIFY}" run "${OUT}"
  ! grep -q "old output" "${GITHUB_STEP_SUMMARY}" || false
}

@test "a failed build is reported, the other units are still checked, and the step fails" {
  echo 1 > "${MARKS}/exit-build-network"
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 1 ]
  grep -q "| network | build failed | not run |" "${GITHUB_STEP_SUMMARY}"
  grep -q "| compute | built | verified |" "${GITHUB_STEP_SUMMARY}"
}

@test "a verification that could not run says so, and fails with the CLI's code" {
  echo 2 > "${MARKS}/exit-verify-compute"
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 2 ]
  grep -q "| compute | built | could not be verified |" "${GITHUB_STEP_SUMMARY}"
}

@test "a record that does not verify fails the step with the CLI's code" {
  echo 9 > "${MARKS}/exit-verify-compute"
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 9 ]
  grep -q "| compute | built | does not verify |" "${GITHUB_STEP_SUMMARY}"
}

@test "more than one record package for a unit is refused" {
  mkdir -p "${OUT}/units/network/car-0000"
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 1 ]
  grep -q "| network | built | 2 packages found, expected 1 |" "${GITHUB_STEP_SUMMARY}"
  [[ "${output}" == *"The records directory must hold one record package for unit 'network', but it holds 2. Download the records artifact into an empty directory, and set records-directory to that directory."* ]]
}

@test "a build that writes no record package is refused and counted as none" {
  touch "${MARKS}/no-package-network"
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The CLI wrote no record package for unit 'network'. The CLI's output in the log says more."* ]]
  grep -q "| network | built | package not found |" "${GITHUB_STEP_SUMMARY}"
}

@test "a line of the CLI's output cannot act as a workflow command" {
  run "${VERIFY}" run "${OUT}"
  commands_paused_around "built <network>"
}

@test "the summary shows each record package's summary as the CLI wrote it, in place of the CLI's output" {
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 0 ]
  grep -q "^iltero record report ${OUT}/units/network/car-0001/ --summary " "${STUB_LOG}"
  grep -qx "### Summary of <network/car-0001/>" "${GITHUB_STEP_SUMMARY}"
  grep -qx "### Summary of <compute/car-0001/>" "${GITHUB_STEP_SUMMARY}"
  ! grep -q "built &lt;network&gt;" "${GITHUB_STEP_SUMMARY}" || false
}

@test "a verify that fails for another reason than a record that does not verify also shows its output" {
  echo 5 > "${MARKS}/exit-verify-network"
  echo 9 > "${MARKS}/exit-verify-compute"
  run "${VERIFY}" run "${OUT}"
  grep -q "<summary>network: record verification</summary>" "${GITHUB_STEP_SUMMARY}"
  ! grep -q "<summary>compute: record verification</summary>" "${GITHUB_STEP_SUMMARY}" || false
}

@test "a record that does not verify and has no summary shows the verify's output" {
  echo 9 > "${MARKS}/exit-verify-network"
  touch "${MARKS}/no-summary-network"
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 9 ]
  grep -q "<summary>network: record verification</summary>" "${GITHUB_STEP_SUMMARY}"
  grep -q "The CLI wrote no summary of the record of unit network." "${GITHUB_STEP_SUMMARY}"
}

@test "a record that does not verify and has only part of a summary shows the verify's output" {
  echo 9 > "${MARKS}/exit-verify-network"
  touch "${MARKS}/part-summary-network"
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 9 ]
  grep -q "<summary>network: record verification</summary>" "${GITHUB_STEP_SUMMARY}"
  grep -q "The CLI wrote no summary of the record of unit network." "${GITHUB_STEP_SUMMARY}"
}

@test "a unit whose record package was not verified shows the CLI's output with HTML escaped, and no summary" {
  touch "${MARKS}/no-package-network"
  run "${VERIFY}" run "${OUT}"
  grep -q "built &lt;network&gt;" "${GITHUB_STEP_SUMMARY}"
  grep -q "<summary>network: record build</summary>" "${GITHUB_STEP_SUMMARY}"
  ! grep -q "record report ${OUT}/units/network" "${STUB_LOG}" || false
}

@test "the step's error names each unit that did not pass, whatever its problem, and no other" {
  echo '[{"name": "network", "working_directory": "units/network"}, {"name": "compute", "working_directory": "units/compute"}, {"name": "dns", "working_directory": "units/network"}, {"name": "app", "working_directory": "units/network"}]' > "${UNITS_JSON}"
  echo 4 > "${MARKS}/exit-build-network"
  touch "${MARKS}/no-package-compute"
  echo 9 > "${MARKS}/exit-verify-dns"
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 4 ]
  [[ "${output}" == *"::error::These units did not pass: network, compute, dns. Each has a problem with its record package, its record check or its report. The job summary and the log say why."* ]]
}

# --- report ------------------------------------------------------------------

@test "each unit's record package gets a report, as an HTML page and Markdown for the artifact, and not in the summary" {
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 0 ]
  local reports="${RUNNER_TEMP}/iltero-verify/production/${STACK_FOLDER}/reports"
  grep -qx "report-directory=${reports}" "${GITHUB_OUTPUT}"
  grep -q "^iltero record report ${OUT}/units/network/car-0001/ --format=html --out=${reports}/network " "${STUB_LOG}"
  grep -q "^iltero record report ${OUT}/units/compute/car-0001/ --format=markdown --out=${reports}/compute " "${STUB_LOG}"
  [ -f "${reports}/network/record-report.html" ]
  [ -f "${reports}/compute/record-report.md" ]
  ! grep -q "report <markdown> of compute" "${GITHUB_STEP_SUMMARY}" || false
  commands_paused_around "report written for network"
}

@test "a record package that fails verification still gets a report" {
  echo 9 > "${MARKS}/exit-verify-network"
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 9 ]
  grep -q "^iltero record report ${OUT}/units/network/car-0001/ --format=html" "${STUB_LOG}"
}

@test "with report false, verify writes no report" {
  WRITE_REPORT=false run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 0 ]
  ! grep -q "record report .*--format=" "${STUB_LOG}" || false
  ! grep -q "^report-directory=" "${GITHUB_OUTPUT}" || false
}

@test "verify refuses a report value other than true or false" {
  WRITE_REPORT="" run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The write-report input must be true or false. It is ''."* ]]
  ! grep -q "record build" "${STUB_LOG}" || false
}

@test "a report that exits with another code than 0 is a warning, and verify keeps its result" {
  echo 9 > "${MARKS}/exit-report-network"
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"::warning::The CLI reported a problem while it wrote the report of unit 'network'. The CLI's output in the log says why."* ]]
}

@test "a report the CLI does not write fails the step, and the other units are still checked" {
  touch "${MARKS}/no-report-network"
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::The CLI wrote no record-report.html for unit 'network'. The CLI's output in the log says why."* ]]
  [[ "${output}" == *"::error::These units did not pass: network. Each has a problem with its record package, its record check or its report. The job summary and the log say why."* ]]
  grep -q "record verify ${OUT}/units/compute" "${STUB_LOG}"
}

@test "a report without its Markdown file fails the step" {
  touch "${MARKS}/no-markdown-network"
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::The CLI wrote no record-report.md for unit 'network'. The CLI's output in the log says why."* ]]
}

@test "a unit whose record did not build gets no report" {
  echo 1 > "${MARKS}/exit-build-network"
  run "${VERIFY}" run "${OUT}"
  ! grep -q "record report ${OUT}/units/network" "${STUB_LOG}" || false
  grep -q "record report ${OUT}/units/compute" "${STUB_LOG}"
}

@test "a unit directory that starts with a dash is refused" {
  echo '[{"name": "network", "working_directory": "-L"}]' > "${UNITS_JSON}"
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Unit 'network' has a folder that starts with '-': '-L'. Rename the folder."* ]]
}

@test "a records directory that looks like an option is a directory in the project" {
  local project="${BATS_TEST_TMPDIR}/project" name
  mkdir -p "${project}/units/network" "${project}/units/compute"
  cd "${project}" || return
  for name in -- - -e; do
    mkdir -p "./${name}"
    : > "${GITHUB_OUTPUT}"
    OLDPWD="${OUT}" run "${VERIFY}" run "${name}"
    [ "${status}" -eq 0 ]
    grep -qxF -- "packages-path=${project}/${name}/units/*/car-*/" "${GITHUB_OUTPUT}"
  done
}

@test "with a unit, only that unit's record is built and verified" {
  UNIT=compute run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 0 ]
  run bash -c "grep -oE '^iltero record (build|verify) [^ ]+ [^ ]+' '${STUB_LOG}' | tr '\n' ','"
  [ "${output}" = "iltero record build --out=${OUT} --unit=compute,iltero record verify ${OUT}/units/compute/car-0001/ ILTERO_OPA_PATH=none," ]
  grep -q "^| compute | built | verified |$" "${GITHUB_STEP_SUMMARY}"
  ! grep -q "^| network |" "${GITHUB_STEP_SUMMARY}" || false
}

@test "with a unit, the record packages artifact is named after the environment and the unit" {
  UNIT=network run "${VERIFY}" run "${OUT}"
  [ "$(output_value artifact-name)" = "iltero-record-packages-production-network-attempt-1" ]
  : > "${GITHUB_OUTPUT}"
  UNIT=network ARTIFACT_NAME=network-packages run "${VERIFY}" run "${OUT}"
  [ "$(output_value artifact-name)" = "network-packages-attempt-1" ]
}

@test "a unit the stack does not list is refused before anything is built" {
  UNIT=storage run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The stack has no unit 'storage'. Use a name that 'iltero units list' prints."* ]]
  ! grep -q "record build" "${STUB_LOG}" || false
  # No output, so no upload step runs.
  [ ! -s "${GITHUB_OUTPUT}" ]
}

@test "with a unit, the upload takes only that unit's record packages" {
  UNIT=compute run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 0 ]
  [ "$(output_value packages-path)" = "${OUT}/units/compute/car-*/" ]
}

@test "with a unit, each unit has its own reports directory" {
  UNIT=network run "${VERIFY}" run "${OUT}"
  local network_reports
  network_reports="$(output_value report-directory)"
  : > "${GITHUB_OUTPUT}"
  UNIT=compute run "${VERIFY}" run "${OUT}"
  [ "$(output_value report-directory)" != "${network_reports}" ]
  [ "$(output_value report-directory)" != "${RUNNER_TEMP}/iltero-verify/production/${STACK_FOLDER}/reports" ]
  [ ! -e "$(output_value report-directory)/network" ]
  [ -n "$(ls "${network_reports}")" ]
}

@test "a unit name that cannot name a directory is refused before anything is written" {
  UNIT="../network" run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The unit name '../network' is not valid, because the action uses it in folder and file names. Use only letters, digits, '.', '_' and '-'. The name cannot be '.' or '..'."* ]]
  ! grep -q "^packages-path=" "${GITHUB_OUTPUT}" || false
  ! grep -q "units list" "${STUB_LOG}" || false
}

@test "a verify starts from an empty work folder, so no earlier report is taken for one this step wrote" {
  local root="${RUNNER_TEMP}/iltero-verify/production/${STACK_FOLDER}"
  mkdir -p "${root}/reports/retired"
  echo "old report" > "${root}/reports/retired/record-report.md"
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 0 ]
  [ ! -e "${root}/reports/retired" ]
}

@test "each stack has its own verify work folder, so two stacks in one job keep their reports apart" {
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 0 ]
  local first
  first="$(output_value report-directory)"
  [ "${first}" = "${RUNNER_TEMP}/iltero-verify/production/${STACK_FOLDER}/reports" ]
  [ -n "$(ls "${first}")" ]
  cp -R "${STACK}" "${BATS_TEST_TMPDIR}/second-stack"
  cd "${BATS_TEST_TMPDIR}/second-stack"
  local second
  second="$(stack_folder_name)"
  [ "${second}" != "${STACK_FOLDER}" ]
  : > "${GITHUB_OUTPUT}"
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 0 ]
  [ "$(output_value report-directory)" = "${RUNNER_TEMP}/iltero-verify/production/${second}/reports" ]
  [ -n "$(ls "${first}")" ]
}

@test "the run statement the step names is passed, as an absolute path, to each unit's verify, summary and report" {
  echo '{}' > statement.json
  RUN_STATEMENT=statement.json run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 0 ]
  local unit
  for unit in network compute; do
    grep -q "^iltero record verify ${OUT}/units/${unit}/car-0001/ --statement=${STACK}/statement.json " "${STUB_LOG}"
    [ "$(grep -c "^iltero record report ${OUT}/units/${unit}/car-0001/ --format=[a-z]* --out=[^ ]* --statement=${STACK}/statement.json " "${STUB_LOG}")" -eq 2 ]
    grep -q "^iltero record report ${OUT}/units/${unit}/car-0001/ --summary --statement=${STACK}/statement.json " "${STUB_LOG}"
  done
}

@test "without a run-statement input, verify passes no statement" {
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 0 ]
  ! grep -q -- "--statement" "${STUB_LOG}" || false
}

@test "a run-statement input that names no file is refused before any record is built" {
  RUN_STATEMENT=missing.json run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"There is no file at 'missing.json', the path in the run-statement input. A relative path starts from "* ]]
  ! grep -q "^iltero record" "${STUB_LOG}" || false
}

@test "in a linked project, verify fetches the signing keys once, with no identity token, and gives them to every later CLI call" {
  unset ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN
  ILTERO_SIGNING_KEYS_FILE=/elsewhere/keys.json LINKED=true run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 0 ]
  keys_reached_calls "record verify" "record report"
}

@test "a failed fetch of the signing keys fails verify with the CLI's exit code, and verifies nothing" {
  echo 4 > "${MARKS}/exit-keys"
  LINKED=true run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 4 ]
  [[ "${output}" == *"::error::The Iltero CLI could not fetch the server's signing keys file, so this step cannot check the server's signatures."* ]]
  ! grep -q "^iltero record" "${STUB_LOG}" || false
  # With no output written, the action's upload steps do not run.
  [ ! -s "${GITHUB_OUTPUT}" ]
}

@test "on a pull request, verify fetches the signing keys only to check a run statement" {
  echo '{}' > "${BATS_TEST_TMPDIR}/statement.json"
  GITHUB_EVENT_NAME=pull_request LINKED=true RUN_STATEMENT="${BATS_TEST_TMPDIR}/statement.json" run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 0 ]
  keys_reached_calls "record verify"
}

@test "verify fetches no signing keys in a project not linked to the server or on pull request events, and clears a file the job set" {
  export ILTERO_SIGNING_KEYS_FILE=/elsewhere/keys.json
  run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 0 ]
  GITHUB_EVENT_NAME=pull_request LINKED=true run "${VERIFY}" run "${OUT}"
  [ "${status}" -eq 0 ]
  grep -q "^iltero record verify" "${STUB_LOG}"
  ! grep -q "keys fetch" "${STUB_LOG}" || false
  ! grep -qv " none$" "${BATS_TEST_TMPDIR}/keys-by-call" || false
}
