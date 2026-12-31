#!/bin/bash
#
# Shared setup for the BATS suites. Each test gets an empty runner layout and a
# folder of stub commands placed first on PATH.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export REPO_ROOT

# Creates the runner environment a composite step sees.
make_runner() {
  export RUNNER_TEMP="${BATS_TEST_TMPDIR}/runner-temp"
  export GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/github-output"
  export GITHUB_EVENT_NAME="push"
  export GITHUB_RUN_ATTEMPT="1"
  export TOOL="terraform"
  export RUNNER_OS="Linux"
  export RUNNER_ARCH="X64"
  export STUBS="${BATS_TEST_TMPDIR}/stubs"
  export STUB_LOG="${BATS_TEST_TMPDIR}/stub.log"
  export FIXTURES="${BATS_TEST_TMPDIR}/fixtures"
  mkdir -p "${RUNNER_TEMP}" "${STUBS}" "${FIXTURES}"
  : > "${GITHUB_OUTPUT}"
  : > "${STUB_LOG}"
  export PATH="${STUBS}:${PATH}"
  # The guard passes the job's network settings to the IaC tool. The tests set
  # only those they are about.
  unset HTTPS_PROXY HTTP_PROXY NO_PROXY https_proxy http_proxy no_proxy SSL_CERT_FILE SSL_CERT_DIR
}

# Writes an executable stub command.
stub() {
  local name="$1"
  local body="$2"
  printf '#!/bin/bash\n%s\n' "${body}" > "${STUBS}/${name}"
  chmod +x "${STUBS}/${name}"
}

# A curl stub that serves files from FIXTURES by the URL's last path segment,
# and records each URL it was asked for.
stub_curl() {
  # The stub's variables expand when it runs, not here.
  # shellcheck disable=SC2016
  stub curl '
out=""; url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
echo "curl ${url}" >> "${STUB_LOG}"
fixture="${FIXTURES}/${url##*/}"
[[ -f "${fixture}" ]] || exit 22
cp "${fixture}" "${out}"'
}

# Prints the SHA-256 of a file.
sha256_of() {
  sha256sum "$1" | cut -d' ' -f1
}

# Succeeds when LINE is in the test's output, and every time it appears,
# workflow commands are turned off: after a ::stop-commands::TOKEN line and
# before the ::TOKEN:: line that turns them back on.
commands_paused_around() {
  # bats sets output in each test's run.
  # shellcheck disable=SC2154
  awk -v line="$1" '
    /^::stop-commands::/ { token = substr($0, 18); paused = 1; next }
    paused && $0 == "::" token "::" { paused = 0; next }
    $0 == line { found = 1; if (!paused) bad = 1 }
    END { exit !(found && !bad) }' <<< "${output}"
}

# Prints the value of one output written to GITHUB_OUTPUT.
output_value() {
  local name="$1"
  grep "^${name}=" "${GITHUB_OUTPUT}" | cut -d= -f2-
}

# Prints the name the actions give the work folder of the stack in the
# current folder.
stack_folder_name() {
  printf 'stack-%s\n' "$(printf '%s' "${PWD}" | sha256sum | cut -c1-12)"
}

# Succeeds when the step fetched the signing keys file once, into a new folder
# of its own under the runner's temporary folder, and gave that file to each of
# the CLI CALLS, such as "iac check", and to no call before the fetch.
keys_reached_calls() {
  local calls="${BATS_TEST_TMPDIR}/keys-by-call" call file
  [ "$(grep -c "^iltero keys fetch --file ${RUNNER_TEMP}/iltero-signing-keys\.[A-Za-z0-9]*/signing-keys\.json" "${STUB_LOG}")" -eq 1 ] || return 1
  file="$(sed -n 's/^iltero keys fetch --file \([^ ]*\).*/\1/p' "${STUB_LOG}")"
  [ -f "${file}" ] || return 1
  [ "$(stat -c %a "$(dirname "${file}")")" = 700 ] || return 1
  # No call before the fetch gets a file, and every call after it gets this one.
  ! sed '/^keys fetch /q' "${calls}" | grep -qv ' none$' || return 1
  ! sed '1,/^keys fetch /d' "${calls}" | grep -qv " ${file}\$" || return 1
  for call in "$@"; do
    grep -q "^${call} ${file}\$" "${calls}" || return 1
  done
}
