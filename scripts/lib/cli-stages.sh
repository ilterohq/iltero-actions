#!/bin/bash
#
# The CLI's check of one stage of a change, and its answer to whether a
# unit's record requires a stage, used for both infrastructure as code (IaC)
# changes and container images. Source this file after common.sh.

# The exit code of `iltero record scope` and `iltero record verify` for a
# record that does not verify.
readonly RECORD_DOES_NOT_VERIFY_STATUS=9

# Runs the CLI with ARGS, using the scanner folder that install_scanners fills.
# Prints its output with workflow commands paused and keeps a copy in LOG for
# the summary. Returns the CLI's exit code.
run_cli_logged() {
  local log="$1"
  shift
  local cli scanners status=0
  # Each lookup returns on failure itself: callers may run this where bash
  # ignores set -e.
  cli="$(cli_path)" || return 1
  scanners="$(scanner_dir)" || return 1
  ILTERO_CACHE_DIR="${scanners}" "${cli}" "$@" > "${log}" 2>&1 || status=$?
  print_untrusted "${log}"
  return "${status}"
}

# Has the CLI fetch the server's signing keys file, which holds the public
# keys that check the server's signatures, into a new folder that only the
# job's user can read or change. Exports ILTERO_SIGNING_KEYS_FILE, so every
# later CLI call of the step uses that file, and sets SIGNING_KEYS_DIRECTORY
# to its folder. Stops with the CLI's exit code when the fetch fails. STAGE,
# when given, is the stage the step records: after the deployment, the message
# also says that the deployment has already run. Call it in a linked project
# only.
fetch_signing_keys() {
  local stage="${1:-}"
  local temp keys status=0 after_deployment=""
  temp="$(runner_temp)" || exit 1
  SIGNING_KEYS_DIRECTORY="$(mktemp -d "${temp}/iltero-signing-keys.XXXXXXXX")" \
    || die "The action could not make a folder for the signing keys file."
  keys="${SIGNING_KEYS_DIRECTORY}/signing-keys.json"
  echo "::group::Fetch the signing keys file"
  run_cli_logged "${SIGNING_KEYS_DIRECTORY}/fetch.txt" keys fetch --file "${keys}" || status=$?
  echo "::endgroup::"
  [[ "${stage}" != post_deploy && "${stage}" != post_verify ]] \
    || after_deployment=" The deployment has already run, and this stage is not recorded. Keep the files this step read, and record the stage again with them once the problem is solved."
  [[ "${status}" -eq 0 ]] \
    || exit_with_error "${status}" "The Iltero CLI could not fetch the server's signing keys file, so this step cannot check the server's signatures. The CLI's output in the log says why.${after_deployment}"
  export ILTERO_SIGNING_KEYS_FILE="${keys}"
}

# The exit codes of `iltero record scope`: the stage is in the record's
# scope, or out of it. Every other code is an error.
readonly IN_SCOPE_STATUS=0
readonly OUT_OF_SCOPE_STATUS=3
# Prints "true" when STAGE is in the scope of the record of UNIT in OUT, and
# "false" when it is not, as the CLI answers. Keeps the CLI's answer in
# WORK/scope-STAGE.txt, and shows it on stderr with workflow commands
# paused, so only "true" or "false" is printed on stdout. Exits with the CLI's
# own code on any other answer.
record_requires_stage() {
  local work="$1"
  local out="$2"
  local unit="$3"
  local stage="$4"
  local status=0
  run_cli_logged "${work}/scope-${stage}.txt" record scope "${out}/units/${unit}" --stage="${stage}" >&2 \
    || status=$?
  case "${status}" in
    "${IN_SCOPE_STATUS}") echo true ;;
    "${OUT_OF_SCOPE_STATUS}") echo false ;;
    *) exit_with_error "${status}" "The CLI could not say whether the record of unit '${unit}' requires the ${stage//_/-} stage. The CLI's output in the log says why." ;;
  esac
}

# Verifies the record of UNIT in OUT, which the step has just written. Keeps the
# CLI's output in WORK/verify.txt and shows it with workflow commands paused.
# Returns the CLI's exit code. A record that does not verify cannot back any
# result it holds, so the caller fails the step on any code other than 0. When
# the stage failed too, the step ends with the record check's code.
# Without a run statement, the CLI checks that the record of a tracked run
# holds together; the statement the server signs when the run ends is checked
# later.
verify_written_record() {
  local work="$1"
  local out="$2"
  local unit="$3"
  run_cli_logged "${work}/verify.txt" record verify "${out}/units/${unit}"
}

# Prints the summary cell for a record that did not pass the CLI's check, from
# the CLI's exit code STATUS: the record does not verify, or the CLI could not
# check it, for example because it cannot read the record.
record_failure_result() {
  local status="$1"
  if [[ "${status}" -eq "${RECORD_DOES_NOT_VERIFY_STATUS}" ]]; then
    echo "record does not verify"
  else
    echo "record could not be verified"
  fi
}

# Appends to the file DETAILS the CLI's summary of the record of unit NAME at
# TARGET, as the CLI wrote it, for the job summary or the pull request
# comment. The CLI escapes all text from the record, so the action shows the
# summary unchanged. ARGS are passed on to the CLI. Keeps the CLI's messages in
# WORK/summary.txt. The action never cuts the summary: when it would make
# DETAILS too long for the job summary, a line says that it is in the log, and
# the log shows it. When the CLI writes no summary, a line says so, and
# WORK/summary.md is removed, so a caller can tell from that file whether a
# summary was shown. The summary is only shown: its exit code never decides the
# step.
append_record_summary() {
  local details="$1"
  local name="$2"
  local target="$3"
  local work="$4"
  shift 4
  local summary="${work}/summary.md" log="${work}/summary.txt" cli status=0
  # The lookup returns on failure itself: callers may run this where bash
  # ignores set -e.
  cli="$(cli_path)" || return 1
  "${cli}" record report "${target}" --summary "$@" > "${summary}" 2> "${log}" || status=$?
  print_untrusted "${log}"
  touch "${details}"
  # A record that does not verify still has a summary, which says why.
  if [[ ("${status}" -ne 0 && "${status}" -ne "${RECORD_DOES_NOT_VERIFY_STATUS}") || ! -s "${summary}" ]]; then
    echo "::warning::The CLI wrote no summary of the record of unit '${name}'. This does not change the step's result. The CLI's output in the log says why."
    printf "\nThe CLI wrote no summary of the record of unit %s. The CLI's output in the log says why.\n" \
      "$(markdown_escape "${name}")" >> "${details}"
    rm -f "${summary}"
    return 0
  fi
  [[ "${status}" -eq 0 ]] \
    || echo "::warning::The record of unit '${name}' does not verify. Its summary says why."
  # The summary ends with a line break, so nothing written after it joins its
  # last line.
  [[ -z "$(tail -c 1 "${summary}")" ]] || echo >> "${summary}"
  # One more byte for the blank line before the summary.
  if [[ $(($(wc -c < "${details}") + 1 + $(wc -c < "${summary}"))) -gt "${SUMMARY_DETAILS_MAX_BYTES}" ]]; then
    echo "The summary of the record of unit '${name}':"
    print_untrusted "${summary}"
    printf '\nThe summary of the record of unit %s is too long for the job summary. It is in the log.\n' \
      "$(markdown_escape "${name}")" >> "${details}"
    return 0
  fi
  {
    echo
    cat "${summary}"
  } >> "${details}"
}

# The exit code of `iltero scanners install` when a scanner, or the scanner
# folder, fails the CLI's integrity check against the pinned digests.
readonly SCANNER_INTEGRITY_FAILED_STATUS=9
# The exit code of `iltero scanners install` when it could not download a
# scanner, or the CLI pins none for this runner.
readonly SCANNER_NOT_INSTALLED_STATUS=4

# Installs the pinned scanners that the CLI runs at STAGE of a change of type
# CHANGE_TYPE, for a run the server opens. The stage runs them when the run's
# settings require them. Keeps the CLI's output in LOG. Stops with the CLI's
# exit code when the install fails.
install_scanners() {
  local log="$1"
  local change_type="$2"
  local stage="$3"
  local status=0 hosts
  case "${change_type}" in
    iac) hosts="github.com, release-assets.githubusercontent.com, pypi.org and files.pythonhosted.org" ;;
    image) hosts="github.com and release-assets.githubusercontent.com" ;;
    *) die "Unknown change type '${change_type}'." ;;
  esac
  echo "::group::Install the scanners"
  run_cli_logged "${log}" scanners install --change-type "${change_type}" --stage "${stage}" || status=$?
  echo "::endgroup::"
  case "${status}" in
    0) ;;
    "${SCANNER_INTEGRITY_FAILED_STATUS}")
      exit_with_error "${status}" "A scanner, or the folder that holds the scanners, is not what the Iltero CLI expects, so the step stopped. The CLI's output in the log names the file or folder. Find out why before you run the job again." ;;
    "${SCANNER_NOT_INSTALLED_STATUS}")
      exit_with_error "${status}" "The Iltero CLI could not install the scanners. The CLI's output in the log says why. If a download failed, check that the runner can reach ${hosts}. When the runner uses a proxy, set HTTPS_PROXY." ;;
    *)
      exit_with_error "${status}" "The Iltero CLI could not install the scanners. The CLI's output in the log says why." ;;
  esac
}

# Stops unless the input INPUT, whose value is PATH_VALUE, names a file.
require_named_file() {
  local input="$1"
  local path_value="$2"
  [[ -f "${path_value}" ]] || die "There is no file at '${path_value}', the path in the ${input} input. A relative path starts from ${PWD}."
}

# Prints the absolute path of the file that the input INPUT names as
# PATH_VALUE, relative to the step's directory. Stops unless it is one line,
# names a file, and the file's folder can be reached.
absolute_file_path() {
  local input="$1"
  local path_value="$2"
  require_one_line "${input}" "${path_value}"
  require_named_file "${input}" "${path_value}"
  # A relative path starts with ./, so cd never reads its first folder as an
  # option or looks it up in CDPATH.
  local path="${path_value}"
  [[ "${path}" == /* ]] || path="./${path}"
  local dir
  dir="$(cd -P -- "$(dirname -- "${path}")" > /dev/null && pwd -P)" || die "The ${input} input names a file the action cannot reach: '${path_value}'."
  echo "${dir}/$(basename -- "${path}")"
}

# The CLI options for the scanner-reports input, which
# add_scanner_report_options fills.
SCANNER_REPORT_OPTIONS=()

# Adds to SCANNER_REPORT_OPTIONS the CLI's options for REPORTS, the value of
# the scanner-reports input: one report per line, the scanner's name, a space,
# then the report's path. Blank lines are skipped. Stops on a line whose scanner is
# not one of SCANNERS, or whose report is not a file.
add_scanner_report_options() {
  local reports="$1"
  shift
  local scanners=("$@")
  local line scanner report
  while IFS= read -r line; do
    line="$(trim "${line}")"
    [[ -n "${line}" ]] || continue
    scanner="${line%% *}"
    report="$(trim "${line#* }")"
    [[ " ${scanners[*]} " == *" ${scanner} "* && "${report}" != "${line}" && -n "${report}" ]] \
      || die "Each line of the scanner-reports input must be a scanner (${scanners[*]}), a space and the report's path. One line is '${line}'."
    require_named_file scanner-reports "${report}"
    SCANNER_REPORT_OPTIONS+=(--scanner="${scanner}" --scanner-report="${report}")
  done <<< "${reports}"
}

# Runs one stage of the CLI's check of a KIND of change (iac or image), with
# the CLI's remaining arguments. Prints its output and keeps a copy in
# WORK/STAGE.txt. Returns the CLI's exit code.
check_change_stage() {
  local kind="$1"
  local work="$2"
  local stage="$3"
  shift 3
  run_cli_logged "${work}/${stage}.txt" "${kind}" check --stage="${stage}" "$@"
}
