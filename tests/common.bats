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

@test "the shared helpers clear the operator trust file setting the job set" {
  ILTERO_OPERATOR_TRUST_FILE=/elsewhere/operator.json run bash -c 'source "$1/scripts/lib/common.sh"; echo "set=${ILTERO_OPERATOR_TRUST_FILE+yes}"' _ "${REPO_ROOT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "set=" ]
}
