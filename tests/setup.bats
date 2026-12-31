#!/usr/bin/env bats
#
# Tests for scripts/setup.sh, the body of the `setup` action.

# The stubs and scripts these tests write expand their variables when they
# run, not here.
# shellcheck disable=SC2016

load test_helper

readonly CLI_VERSION="1.2.3"
# The end of every message about a fault in the release.
readonly FAULT="This is a fault in this release of the Iltero actions, not in your workflow. Report it at https://github.com/ilterohq/iltero-actions/issues."

setup() {
  make_runner
  stub_curl
  # setup.sh reads the pins from the pins/ folder beside its own folder, so
  # each test runs a copy of the scripts with pins of its own.
  local tree="${BATS_TEST_TMPDIR}/tree"
  mkdir -p "${tree}/pins"
  cp -R "${REPO_ROOT}/scripts" "${tree}/"
  SETUP="${tree}/scripts/setup.sh"
  PINS="${tree}/scripts/../pins"
}

# Pins and stubs for the CLI install. The python3 stub creates a virtual
# environment whose python and iltero commands are stubs too.
cli_release() {
  printf 'iltero-cli==%s \\\n    --hash=sha256:%s\n' "${CLI_VERSION}" "$(printf 'a%.0s' {1..64})" > "${PINS}/cli-requirements.txt"
  export INSTALLED_PACKAGE="iltero-cli"
  export INSTALLED_VERSION="${CLI_VERSION}"
  export PIP_EXIT=0
  export DOCTOR_EXIT=0
  export PIP_CHECK_EXIT=0
  stub python3 '
[[ "$1 $2 $3" == "-I -m venv" ]] || exit 99
mkdir -p "$4/bin"
cat > "$4/bin/python" << "EOF"
#!/bin/bash
if [[ "$1 $2 $3 $4" == "-I -m pip check" ]]; then
  echo "pip $*" >> "${STUB_LOG}"
  echo "iltero-cli 1.2.3 requires typer, which is not installed."
  exit "${PIP_CHECK_EXIT}"
fi
if [[ "$1 $2 $3" == "-I -m pip" ]]; then
  echo "pip $*" >> "${STUB_LOG}"
  echo "pip failure detail"
  exit "${PIP_EXIT}"
fi
if [[ "$1 $2" == "-I -c" && "$3" == *"version(\"${INSTALLED_PACKAGE}\")"* ]]; then
  echo "${INSTALLED_VERSION}"
  exit 0
fi
exit 98
EOF
cat > "$4/bin/iltero" << "EOF"
#!/bin/bash
echo "iltero $* ILTERO_OPA_PATH=${ILTERO_OPA_PATH-none}" >> "${STUB_LOG}"
exit "${DOCTOR_EXIT}"
EOF
chmod +x "$4/bin/python" "$4/bin/iltero"'
}

# --- check -------------------------------------------------------------------

@test "check_result says passed only for a literal 0" {
  run bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; check_result 0; check_result 3; check_result ''; check_result abc"
  [ "${status}" -eq 0 ]
  [ "${output}" == $'passed\ndid not pass\ndid not pass\ndid not pass' ]
}

@test "check refuses pull_request_target events" {
  GITHUB_EVENT_NAME=pull_request_target run "${SETUP}" check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"do not run on 'pull_request_target' events"* ]]
}

@test "check refuses workflow_run events" {
  GITHUB_EVENT_NAME=workflow_run run "${SETUP}" check
  [ "${status}" -eq 1 ]
}

@test "check refuses a missing event name" {
  GITHUB_EVENT_NAME="" run "${SETUP}" check
  [ "${status}" -eq 1 ]
}

@test "check refuses a non-Linux runner" {
  RUNNER_OS=macOS run "${SETUP}" check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Use a Linux runner"* ]]
}

@test "check refuses an unsupported architecture" {
  RUNNER_ARCH=ARM run "${SETUP}" check
  [ "${status}" -eq 1 ]
}

@test "check accepts push and pull_request events on Linux X64 and ARM64" {
  run "${SETUP}" check
  [ "${status}" -eq 0 ]
  GITHUB_EVENT_NAME=pull_request RUNNER_ARCH=ARM64 run "${SETUP}" check
  [ "${status}" -eq 0 ]
}

@test "an unknown command is refused" {
  run "${SETUP}" install
  [ "${status}" -eq 1 ]
  run "${SETUP}" terraform 1.17.3
  [ "${status}" -eq 1 ]
}

@test "the setup action installs no Terraform" {
  ! grep -qi terraform "${REPO_ROOT}/action.yml" || false
}

# --- cli ---------------------------------------------------------------------

@test "cli fails when the release pins no requirements" {
  cli_release
  rm "${PINS}/cli-requirements.txt"
  run "${SETUP}" cli
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"pins no Iltero CLI: "*" is missing. ${FAULT}"* ]]
}

@test "cli installs the CLI and every package it needs in one step, by hash, as wheels only" {
  cli_release
  run "${SETUP}" cli
  [ "${status}" -eq 0 ]
  grep -q -- "--require-hashes --no-deps --only-binary :all: -r ${PINS}/cli-requirements.txt" "${STUB_LOG}"
  [ "$(grep -c "^pip -I -m pip install" "${STUB_LOG}")" -eq 1 ]
}

@test "cli shows pip's log and fails when pip fails" {
  cli_release
  PIP_EXIT=1 run "${SETUP}" cli
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"pip failure detail"* ]]
  [[ "${output}" == *"Installing the Iltero CLI failed. pip's output in the log says why. If a download failed, check that the runner can reach pypi.org and files.pythonhosted.org, then run the job again. When the runner uses a proxy, set HTTPS_PROXY. If a package does not match its pinned hash, find out why before you run the job again: check any proxy or mirror the runner uses. If you cannot explain it, report it to security@iltero.com."* ]]
}

@test "cli says that an install that lacks the Iltero CLI is a fault in the release" {
  cli_release
  INSTALLED_PACKAGE="another-package" run "${SETUP}" cli
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Cannot read the version of the installed Iltero CLI. ${FAULT}"* ]]
  ! grep -q "doctor" "${STUB_LOG}" || false
}

@test "cli refuses locked packages that do not match what the pinned CLI needs, and shows pip's reason" {
  cli_release
  PIP_CHECK_EXIT=1 run "${SETUP}" cli
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"iltero-cli 1.2.3 requires typer, which is not installed."* ]]
  [[ "${output}" == *"The packages installed with the Iltero CLI are not the ones it requires. pip's output in the log names them. ${FAULT}"* ]]
  ! grep -q "doctor" "${STUB_LOG}" || false
}

@test "cli checks the installed packages" {
  cli_release
  run "${SETUP}" cli
  [ "${status}" -eq 0 ]
  grep -q "^pip -I -m pip check" "${STUB_LOG}"
}

@test "cli fails with the CLI's exit code and writes no output when the CLI reports it is not ready" {
  cli_release
  local code
  # Two of the exit codes `iltero doctor` can return when it is not ready.
  for code in 4 9; do
    DOCTOR_EXIT="${code}" run "${SETUP}" cli
    [ "${status}" -eq "${code}" ]
    [[ "${output}" == *"not ready to run checks. The CLI's output in the log says why."* ]]
    [ ! -s "${GITHUB_OUTPUT}" ]
  done
}

@test "cli downloads no evaluator, runs doctor with the one in the CLI's package and writes its outputs" {
  cli_release
  ILTERO_OPA_PATH=/elsewhere/opa run "${SETUP}" cli
  [ "${status}" -eq 0 ]
  ! grep -q "^curl " "${STUB_LOG}" || false
  grep -qx "iltero doctor ILTERO_OPA_PATH=none" "${STUB_LOG}"
  [ "$(output_value cli-version)" = "${CLI_VERSION}" ]
  [ "$(output_value cli-path)" = "${RUNNER_TEMP}/iltero-tools/venv/bin/iltero" ]
}

# --- errors ------------------------------------------------------------------

@test "an error can exit with the status it is given" {
  run bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; exit_with_error 7 'stopped'"
  [ "${status}" -eq 7 ]
  [ "${output}" = "::error::stopped" ]
}

@test "a one-line check refuses an input with a tab or other control character" {
  local value
  for value in $'prod\tx' $'prod\rx' $'prod\nx'; do
    run bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; require_one_line environment \"\$1\"" _ "${value}"
    [ "${status}" -eq 1 ]
    [ "${output}" = "::error::The environment input must be one line, with no tab or other control character." ]
  done
  run bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; require_one_line environment production"
  [ "${status}" -eq 0 ]
}

@test "a true-or-false input refuses any other value" {
  run bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; require_true_or_false store-records yes"
  [ "${status}" -eq 1 ]
  [ "${output}" = "::error::The store-records input must be true or false. It is 'yes'." ]
  run bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; require_true_or_false store-records true && require_true_or_false store-records false"
  [ "${status}" -eq 0 ]
}

@test "output too long for the job summary is replaced by a pointer to the log" {
  local details="${BATS_TEST_TMPDIR}/details.md" big="${BATS_TEST_TMPDIR}/big.txt" small="${BATS_TEST_TMPDIR}/small.txt"
  head -c 900000 /dev/zero | tr '\0' 'x' > "${big}"
  echo "small output" > "${small}"
  run bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; append_details_block '${details}' network '${small}'; append_details_block '${details}' compute '${big}'"
  [ "${status}" -eq 0 ]
  grep -q "small output" "${details}"
  grep -q "The output of compute is too long for the job summary. It is in the log." "${details}"
  [ "$(wc -c < "${details}")" -lt 800000 ]
}

@test "the summary size limit counts the output as escaped" {
  local details="${BATS_TEST_TMPDIR}/details.md" angled="${BATS_TEST_TMPDIR}/angled.txt"
  head -c 300000 /dev/zero | tr '\0' '<' > "${angled}"
  run bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; append_details_block '${details}' network '${angled}'"
  [ "${status}" -eq 0 ]
  grep -q "The output of network is too long for the job summary." "${details}"
  [ "$(wc -c < "${details}")" -lt 800000 ]
}

@test "a summary section escapes its title" {
  local small="${BATS_TEST_TMPDIR}/small.txt"
  echo "output" > "${small}"
  run bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; details_block '<b>@t&</b>' '${small}'"
  [[ "${output}" == *"<summary>&lt;b&gt;&#64;t&amp;&lt;/b&gt;</summary>"* ]]
}

@test "the summary section's working file is removed after each section" {
  local details="${BATS_TEST_TMPDIR}/details.md" small="${BATS_TEST_TMPDIR}/small.txt"
  echo "a <b> & c@d" > "${small}"
  run bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; append_details_block '${details}' network '${small}'"
  [ ! -e "${details}.block" ]
  grep -qx "a &lt;b&gt; &amp; c&#64;d" "${details}"
}

@test "escaping a large output takes time in proportion to its size" {
  local angled="${BATS_TEST_TMPDIR}/angled.txt"
  head -c 2000000 /dev/zero | tr '\0' '<' > "${angled}"
  run bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; SECONDS=0; html_escape_file '${angled}' > /dev/null; echo \"\${SECONDS}\""
  [ "${status}" -eq 0 ]
  [ "${output}" -lt 10 ]
}

# --- escaping ----------------------------------------------------------------

@test "text that looks like an echo option is printed as written" {
  run bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; html_escape -n; html_escape -e"
  [ "${output}" = $'-n\n-e' ]
}

@test "a line break cannot end a line of Markdown" {
  run bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; markdown_escape \$'production\n# heading'"
  [ "${#lines[@]}" -eq 1 ]
}

# --- outputs -----------------------------------------------------------------

@test "an output value spanning several lines is refused" {
  run bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; write_output name \$'one\ntwo'"
  [ "${status}" -eq 1 ]
  [ ! -s "${GITHUB_OUTPUT}" ]
}

@test "an output with an invalid name is refused" {
  run bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; write_output 'a=b' value"
  [ "${status}" -eq 1 ]
}
