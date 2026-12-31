#!/bin/bash
#
# Builds each unit's record package, then checks that the record and the files
# it cites are unchanged. With RUN_STATEMENT, the CLI also checks each record
# against the run statement the server signed when the run ended.
#
# Usage:
#   iac/verify.sh check                  Refuse untrusted events; check that setup ran.
#   iac/verify.sh run RECORDS_DIRECTORY  For each unit: iltero record build, then
#                                        iltero record verify.
#
# Run from the project's directory, with the RECORDS_DIRECTORY the deploy or
# record-iac action wrote. In a project linked to the server, the action first
# fetches the server's signing keys file. On pull request events, whose
# records are local, it does so only with RUN_STATEMENT. Every unit is
# checked, or only UNIT when it is set; the step fails when any unit fails.
# When WRITE_REPORT is true, the CLI also writes a report of each unit's
# record package.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/cli-stages.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/project.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/units.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/report.sh"

# Prints the summary word for `iltero record verify`, from its exit code
# STATUS: "verified", "does not verify" when the CLI exits with
# RECORD_DOES_NOT_VERIFY_STATUS, and "could not be verified" for any other failure.
verify_result() {
  local status="$1"
  if [[ "${status}" == 0 ]]; then
    echo verified
  elif [[ "${status}" == "${RECORD_DOES_NOT_VERIFY_STATUS}" ]]; then
    echo "does not verify"
  else
    echo "could not be verified"
  fi
}

cmd_check() {
  refuse_untrusted_event
  [[ -z "${ARTIFACT_NAME:-}" ]] || check_artifact_name "${ARTIFACT_NAME}"
  require_retention_days
  cli_path > /dev/null
}

cmd_run() {
  local given="$1"
  local out="${given}"
  [[ -n "${given}" ]] || die "The records-directory input is empty. Set it to the records-directory output of the deploy or record-iac action."
  # A relative path starts with ./, so no command reads it as an option.
  [[ "${out}" == /* ]] || out="./${out}"
  [[ -d "${out}" ]] || die "The records directory '${given}' does not exist. Set records-directory to the records-directory output of the deploy or record-iac action."
  require_environment_name "${ENVIRONMENT:-}"
  # The run statement, which the server signs when a run ends, when the step
  # gives one. The CLI checks each unit's record against it.
  local statement statement_args=()
  if [[ -n "${RUN_STATEMENT:-}" ]]; then
    statement="$(absolute_file_path run-statement "${RUN_STATEMENT}")" || exit 1
    statement_args=(--statement="${statement}")
  fi
  local default_artifact="iltero-record-packages-${ENVIRONMENT}"
  # Each environment and stack has its own work folder, and with UNIT each
  # unit has its own, so their reports stay apart. The action empties the
  # folder first, so a report left by an earlier step is never taken for one
  # this step wrote.
  local temp stack work_root
  temp="$(runner_temp)" || exit 1
  stack="$(stack_work_folder_name)" || die "The action could not run sha256sum, which it requires to name its work folder. Install it on the runner."
  work_root="${temp}/iltero-verify/${ENVIRONMENT}/${stack}"
  local packaged_units="*"
  if [[ -n "${UNIT:-}" ]]; then
    check_unit_name "${UNIT}"
    default_artifact+="-${UNIT}"
    work_root="${temp}/iltero-verify-unit/${ENVIRONMENT}/${stack}/${UNIT}"
    packaged_units="${UNIT}"
  fi
  rm -rf "${work_root}"
  local artifact
  artifact="$(artifact_name "${ARTIFACT_NAME:-}" "${default_artifact}")"
  local report
  report="$(report_enabled)"
  local units="${work_root}/units.tsv"
  local reports="${work_root}/reports"
  mkdir -p "${work_root}"
  # The units are checked before any output is written, so the upload steps
  # run only when the units are known.
  list_checked_units "${units}"
  if [[ -n "${UNIT:-}" ]]; then
    local unit_directory
    unit_directory="$(unit_dir "${UNIT}" "${units}")"
    printf '%s\t%s\n' "${UNIT}" "${unit_directory}" > "${units}"
  fi
  # On pull request events, verify checks only local records, unless a run
  # statement, which the server signed, is given. The fetch comes before the
  # outputs, so the upload steps do not run when it fails.
  if ! is_pull_request_event || [[ -n "${RUN_STATEMENT:-}" ]]; then
    local linked
    linked="$(project_linked)"
    [[ "${linked}" == false ]] || fetch_signing_keys
  fi
  # Absolute, because the upload step resolves paths from the repository root.
  out="$(cd "${out}" && pwd -P)"
  # The upload takes only the record packages of the units this step checks.
  write_output packages-path "${out}/units/${packaged_units}/car-*/"
  write_output artifact-name "${artifact}"
  if [[ "${report}" == true ]]; then
    mkdir -p "${reports}"
    write_output report-directory "${reports}"
  fi

  local summary="${work_root}/summary.md" details="${work_root}/details.md"
  {
    echo "## Iltero record packages: $(markdown_escape "${ENVIRONMENT}")"
    echo
    echo "| Unit | Build | Verify |"
    echo "| --- | --- | --- |"
  } > "${summary}"
  : > "${details}"

  local name work build built verify verify_ran status first_status=0 packages failed_units=""
  while IFS=$'\t' read -r name _; do
    work="${work_root}/units/${name}"
    # Each unit starts with an empty work directory, so no earlier output shows.
    rm -rf "${work}"
    mkdir -p "${work}"
    echo "::group::${name}"
    build=0
    status=0
    verify="not run"
    verify_ran=false
    run_cli_logged "${work}/build.txt" record build --out="${out}" --unit="${name}" || build=$?
    if [[ "${build}" -eq 0 ]]; then
      shopt -s nullglob
      packages=("${out}/units/${name}"/car-*/)
      shopt -u nullglob
      if [[ "${#packages[@]}" -ne 1 ]]; then
        if [[ "${#packages[@]}" -eq 0 ]]; then
          echo "::error::The CLI wrote no record package for unit '${name}'. The CLI's output in the log says more."
          verify="package not found"
        else
          echo "::error::The records directory must hold one record package for unit '${name}', but it holds ${#packages[@]}. Download the records artifact into an empty directory, and set records-directory to that directory."
          verify="${#packages[@]} packages found, expected 1"
        fi
        status=1
        [[ "${first_status}" -ne 0 ]] || first_status=1
      else
        run_cli_logged "${work}/verify.txt" record verify "${packages[0]}" ${statement_args[@]+"${statement_args[@]}"} \
          || status=$?
        [[ "${status}" -eq 0 || "${first_status}" -ne 0 ]] || first_status="${status}"
        verify="$(verify_result "${status}")"
        verify_ran=true
      fi
    else
      status="${build}"
      [[ "${first_status}" -ne 0 ]] || first_status="${build}"
    fi
    echo "::endgroup::"
    built="built"
    [[ "${build}" -eq 0 ]] || built="build failed"
    echo "| ${name} | ${built} | ${verify} |" >> "${summary}"
    if [[ "${verify_ran}" == true ]]; then
      append_record_summary "${details}" "${name}" "${packages[0]}" "${work}" ${statement_args[@]+"${statement_args[@]}"}
      # A record that does not verify has a summary that says why. When no
      # summary was shown, or the verify failed for another reason, only the
      # verify's output says why.
      [[ "${status}" -eq 0 || ("${status}" -eq "${RECORD_DOES_NOT_VERIFY_STATUS}" && -s "${work}/summary.md") ]] \
        || append_details_block "${details}" "${name}: record verification" "${work}/verify.txt"
      [[ "${report}" != true ]] \
        || write_report "${name}" "${packages[0]}" "${reports}" "${work}/report.txt" \
          ${statement_args[@]+"${statement_args[@]}"} || {
            status=1
            [[ "${first_status}" -ne 0 ]] || first_status=1
          }
    else
      # With no record package to summarize, the CLI's own output says why.
      append_details_block "${details}" "${name}: record build" "${work}/build.txt"
    fi
    [[ "${status}" -eq 0 ]] || failed_units+="${failed_units:+, }${name}"
  done < "${units}"

  {
    cat "${summary}"
    echo
    cat "${details}"
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  [[ "${first_status}" -eq 0 ]] \
    || exit_with_error "${first_status}" "These units did not pass: ${failed_units}. Each has a problem with its record package, its record check or its report. The job summary and the log say why."
}

main() {
  local command="${1:-}"
  shift || true
  case "${command}" in
    check) cmd_check ;;
    run) [[ $# -eq 1 ]] || die "Usage: iac/verify.sh run RECORDS_DIRECTORY"; cmd_run "$@" ;;
    *) die "Unknown command '${command}'. Use: check | run RECORDS_DIRECTORY" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
