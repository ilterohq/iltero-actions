#!/usr/bin/env bats
#
# Tests for the shared helpers in scripts/lib/common.sh.

load test_helper

setup() {
  make_runner
  source "${REPO_ROOT}/scripts/lib/common.sh"
}

@test "a stack's work folder name is the same each time it is made in the same folder" {
  mkdir -p "${BATS_TEST_TMPDIR}/stack"
  cd "${BATS_TEST_TMPDIR}/stack"
  local first second
  first="$(stack_work_folder_name)"
  second="$(stack_work_folder_name)"
  [ "${first}" = "${second}" ]
  [[ "${first}" =~ ^stack-[0-9a-f]{12}$ ]]
}

@test "two stacks in different folders get different work folder names" {
  mkdir -p "${BATS_TEST_TMPDIR}/one" "${BATS_TEST_TMPDIR}/two"
  local one two
  one="$(cd "${BATS_TEST_TMPDIR}/one" && stack_work_folder_name)"
  two="$(cd "${BATS_TEST_TMPDIR}/two" && stack_work_folder_name)"
  [ "${one}" != "${two}" ]
}

@test "files and folders written after the helpers load can be read only by their owner" {
  [ "$(umask)" = "0077" ]
  touch "${BATS_TEST_TMPDIR}/file"
  mkdir "${BATS_TEST_TMPDIR}/folder"
  [ -n "$(find "${BATS_TEST_TMPDIR}/file" -perm 600)" ]
  [ -n "$(find "${BATS_TEST_TMPDIR}/folder" -maxdepth 0 -perm 700)" ]
}

@test "the runner's temporary folder must be set" {
  RUNNER_TEMP="" run runner_temp
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"RUNNER_TEMP is not set. Run this action inside a GitHub Actions job."* ]]
}

@test "an output of several lines is written between two lines of a random delimiter" {
  write_lines_output reports "grype a.json" "trivy b.json"
  write_lines_output reports "grype c.json"
  local first second
  first="$(sed -n 1p "${GITHUB_OUTPUT}")"
  second="$(sed -n 5p "${GITHUB_OUTPUT}")"
  [[ "${first}" =~ ^reports\<\<iltero-[0-9a-f]{32}$ ]]
  [[ "${second}" =~ ^reports\<\<iltero-[0-9a-f]{32}$ ]]
  [ "${first}" != "${second}" ]
  [ "$(sed -n 2,4p "${GITHUB_OUTPUT}")" = "$(printf '%s\n' "grype a.json" "trivy b.json" "${first#reports<<}")" ]
}

@test "an output of no lines is empty" {
  write_lines_output reports
  [ "$(wc -l < "${GITHUB_OUTPUT}")" -eq 2 ]
}

@test "an output line that holds a line break is refused, and nothing is written" {
  run write_lines_output reports "a.json" $'b.json\nother=value'
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"A line of output 'reports' holds a line break, or is the output's delimiter."* ]]
  run write_lines_output reports $'a.json\r'
  [ "${status}" -eq 1 ]
  [ ! -s "${GITHUB_OUTPUT}" ]
}

@test "the shared helpers clear the signing keys file and evaluator settings the job set" {
  ILTERO_SIGNING_KEYS_FILE=/elsewhere/keys.json ILTERO_OPA_PATH=/elsewhere/opa run bash -c 'source "$1/scripts/lib/common.sh"; echo "keys=${ILTERO_SIGNING_KEYS_FILE+yes} evaluator=${ILTERO_OPA_PATH+yes}"' _ "${REPO_ROOT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "keys= evaluator=" ]
}

# --- shared words and messages -----------------------------------------------

@test "a message about a fault in the release says it is not the user's, and where to report it" {
  run die_release_fault "The pin is missing."
  [ "${status}" -eq 1 ]
  [ "${output}" = "::error::The pin is missing. This is a fault in this release of the Iltero actions, not in your workflow. Report it at https://github.com/ilterohq/iltero-actions/issues." ]
}

@test "the line on what passed means says that failed assertions may be in the record" {
  run print_passed_meaning
  [ "${status}" -eq 0 ]
  [ "${output}" = "\"Passed\" means the stage did not stop the job. Before the deployment, at the plan and pre-deploy stages, the run's settings on Iltero can let a stage pass with failed or undecided assertions. The record's summary lists them." ]
}

@test "a unit or environment name that cannot be a folder name is refused with the characters it may hold" {
  run check_unit_name ".."
  [ "${status}" -eq 1 ]
  [ "${output}" = "::error::The unit name '..' is not valid, because the action uses it in folder and file names. Use only letters, digits, '.', '_' and '-'. The name cannot be '.' or '..'." ]
  run require_environment_name "prod env"
  [ "${status}" -eq 1 ]
  [ "${output}" = "::error::The environment name 'prod env' is not valid, because the action uses it in folder and file names. Use only letters, digits, '.', '_' and '-'. The name cannot be '.' or '..'." ]
}

@test "a job without an identity token is told which permission to add" {
  ACTIONS_ID_TOKEN_REQUEST_URL="" run require_id_token
  [ "${status}" -eq 1 ]
  [ "${output}" = "::error::The job cannot request its GitHub identity token. Add 'id-token: write' to the job's permissions." ]
}

@test "an action that deploys or closes a run points a pull request to the preview action" {
  GITHUB_EVENT_NAME=pull_request run require_deploy_event
  [ "${status}" -eq 1 ]
  [ "${output}" = "::error::This action does not run on pull request events. To check an infrastructure change on a pull request, use the preview action." ]
}

@test "an artifact name that is not valid names the input to set" {
  run artifact_name "" "records/x"
  [ "${status}" -eq 1 ]
  [ "${output}" = "::error::The artifact name 'records/x-attempt-1' is not valid. Set the artifact-name input to a name with only letters, digits, '.', '_' and '-'." ]
}

@test "a failed download says where to look and what to check" {
  source "${REPO_ROOT}/scripts/lib/install.sh"
  stub_curl
  run download_checked "https://example.com/tool.tar.gz" "$(printf '0%.0s' {1..64})" "${BATS_TEST_TMPDIR}/tool"
  [ "${status}" -eq 1 ]
  [ "${output}" = "::error::Download failed: https://example.com/tool.tar.gz (curl's message in the log says why). Check the runner's network access, then run the job again. When the runner uses a proxy, set HTTPS_PROXY." ]
}

@test "a download that does not match its checksum is deleted, and the message says so" {
  source "${REPO_ROOT}/scripts/lib/install.sh"
  stub_curl
  echo "tool" > "${FIXTURES}/tool.tar.gz"
  run download_checked "https://example.com/tool.tar.gz" "$(printf '0%.0s' {1..64})" "${BATS_TEST_TMPDIR}/tool"
  [ "${status}" -eq 1 ]
  [ "${output}" = "::error::The file downloaded from https://example.com/tool.tar.gz does not match its pinned checksum, so the action deleted it and stopped. Find out why before you run the job again: check any proxy or mirror the runner uses. If you cannot explain it, report it to security@iltero.com." ]
  [ ! -e "${BATS_TEST_TMPDIR}/tool" ]
  [ ! -e "${BATS_TEST_TMPDIR}/tool.part" ]
}
