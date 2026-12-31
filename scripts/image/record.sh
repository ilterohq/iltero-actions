#!/bin/bash
#
# Records one stage of one container image's change. The build stage, plan,
# runs in the workflow run that built and pushed the image. The deployment
# stages, pre_deploy, post_deploy and post_verify, run in the job that deploys
# it. The workflow builds, pushes and deploys the image itself; this script
# passes the files those tools wrote to the CLI's check of the stage. In a
# local run, the workflow also scans the image. In a build run, the CLI's
# check scans it when the run's settings require scanners.
#
# Usage:
#   image/record.sh check STAGE    Refuse untrusted events and pull request review events, and on
#                                  pull_request events any stage but plan; check the stage's name
#                                  and that setup ran.
#   image/record.sh run STAGE      Run the CLI's check of STAGE for UNIT, then verify the
#                                  unit's record; write the job summary.
#
# Run from the project's directory. In a project linked to the server, the
# plan stage's check opens or joins the build run of the workflow run for
# APPLICATION, and each deployment stage's check opens or joins the image
# deploy run for APPLICATION and ENVIRONMENT. Each check sends the stage's
# record. Each stage first runs iltero keys fetch, which gets the server's
# signing keys file. The plan stage then runs iltero scanners install, which
# puts the scanners the CLI pins in the scanner folder, before its check. A
# project not linked to the server records locally: no run, no upload. On a
# pull request event, the plan stage runs locally, linked or not, as advice:
# failed or undecided assertions exit 0.
#
# The CLI keeps the deployment's record in RECORDS_DIRECTORY. Each deployment
# stage after pre_deploy reads the record from it, so a later stage in a
# different job needs the records directory of the earlier job.
#
# Environment:
#   IMAGE                        The image: repository[:tag]@sha256:<digest> at plan, and
#                                repository@sha256:<digest> at pre_deploy and post_deploy.
#   APPLICATION                  The application the image is of, as the server names it.
#   ENVIRONMENT                  The environment the image is deployed to.
#   UNIT                         The unit the image is built from or deployed as.
#   BUILD_METADATA               The metadata file of `docker buildx build --metadata-file`.
#   IMAGE_INDEX                  The image's index, exactly as the registry holds it.
#   IMAGE_LAYOUT                 The image with all its platforms, as an OCI image layout folder.
#   ATTESTATION                  The build's signed provenance, a Sigstore bundle.
#   TEST_REPORTS                 JUnit XML test reports, one path per line.
#   SCANNER_REPORTS              Scan reports, one per line: the scanner's name, a space, the report's path.
#   SCANNER_PACKAGE_LISTS        Grype's package lists, one path per line.
#   VULNERABILITY_DATABASE_METADATA
#                                The metadata file of Trivy's vulnerability database.
#   JAVA_DATABASE_METADATA       The metadata file of Trivy's Java database.
#   VULNERABILITY_DATABASE_AGE_LIMIT_DAYS
#                                How many days old, from 1 to 30, a vulnerability database may be.
#   CLUSTER_ID                   The uid of the cluster's kube-system namespace.
#   WORKLOAD_BEFORE_PODS_LISTING The workload, read before its pods.
#   PODS                         The workload's pods.
#   POD_OWNERS                   A Deployment's ReplicaSets.
#   WORKLOAD_AFTER_PODS_LISTING  The workload, read again after its pods.
#   RECORDS_DIRECTORY            Where the CLI keeps the records. Empty: a directory in RUNNER_TEMP for
#                                builds, and one for each environment for deployments.
#   ARTIFACT_NAME                The records artifact's name. Empty: iltero-image-records-<unit> for
#                                plan, iltero-image-deployment-records-<environment>-<unit> for a
#                                deployment.
#   STORE_RECORDS                true or false. True: keep the stage's record in the run's artifact store.
#   FAIL_ON_FAILED_ASSERTIONS    true or false. False: failed or undecided assertions do not fail the step.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/cli-stages.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/project.sh"

# The scanners whose reports the CLI reads.
readonly SCANNERS=(trivy grype)
# The CLI's stages record-image records: plan for a build, and the three
# stages of a deployment.
readonly STAGES=(plan pre_deploy post_deploy post_verify)
# The exit codes of `iltero image check` after which the unit's record exists
# to verify: passed, failed, undecided, or not every required check ran.
readonly RECORD_WRITTEN_STATUSES=(0 1 3 6)

# Stops unless record-image records STAGE on the job's event.
check_stage_input() {
  check_stage_for_event record-image "the image" "$1" "${STAGES[@]}"
}

cmd_check() {
  local stage="$1"
  check_stage_input "${stage}"
  [[ -z "${ARTIFACT_NAME:-}" ]] || check_artifact_name "${ARTIFACT_NAME}"
  require_retention_days
  cli_path > /dev/null
}

# Stops unless the input INPUT, whose value is VALUE, is given for STAGE.
require_input() {
  local input="$1"
  local value="$2"
  [[ -n "${value}" ]] || die "The ${input} input is required for stage ${STAGE}."
}

# Adds the CLI option OPTION for the file the input INPUT names, when it names
# one, to CLI_OPTIONS. Each stage takes its own files; the CLI refuses a file
# option its stage does not take.
add_file_option() {
  local input="$1"
  local option="$2"
  local path_value="$3"
  [[ -n "${path_value}" ]] || return 0
  require_named_file "${input}" "${path_value}"
  CLI_OPTIONS+=("${option}=${path_value}")
}

# Adds the CLI option OPTION for each file that LINES, the value of the input
# INPUT, names, one per line, to CLI_OPTIONS. Blank lines are skipped.
add_file_list_options() {
  local input="$1"
  local option="$2"
  local lines="$3"
  local line
  while IFS= read -r line; do
    line="$(trim "${line}")"
    [[ -n "${line}" ]] || continue
    add_file_option "${input}" "${option}" "${line}"
  done <<< "${lines}"
}

# Adds the CLI's options for the given files to CLI_OPTIONS.
add_file_options() {
  add_file_option build-metadata --build-metadata "${BUILD_METADATA:-}"
  add_file_option image-index --image-index "${IMAGE_INDEX:-}"
  if [[ -n "${IMAGE_LAYOUT:-}" ]]; then
    require_one_line image-layout "${IMAGE_LAYOUT}"
    [[ -d "${IMAGE_LAYOUT}" ]] || die "There is no folder at '${IMAGE_LAYOUT}', the path in the image-layout input. A relative path starts from ${PWD}."
    CLI_OPTIONS+=(--image-layout="${IMAGE_LAYOUT}")
  fi
  add_file_option attestation --attestation "${ATTESTATION:-}"
  add_file_list_options test-reports --test-report "${TEST_REPORTS:-}"
  add_scanner_report_options "${SCANNER_REPORTS:-}" "${SCANNERS[@]}"
  CLI_OPTIONS+=(${SCANNER_REPORT_OPTIONS[@]+"${SCANNER_REPORT_OPTIONS[@]}"})
  add_file_list_options scanner-package-lists --scanner-package-list "${SCANNER_PACKAGE_LISTS:-}"
  add_file_option vulnerability-database-metadata --vulnerability-database-metadata \
    "${VULNERABILITY_DATABASE_METADATA:-}"
  add_file_option java-database-metadata --java-database-metadata "${JAVA_DATABASE_METADATA:-}"
  add_file_option workload-before-pods-listing --workload-before-pods-listing "${WORKLOAD_BEFORE_PODS_LISTING:-}"
  add_file_option pods --pods "${PODS:-}"
  add_file_option pod-owners --pod-owners "${POD_OWNERS:-}"
  add_file_option workload-after-pods-listing --workload-after-pods-listing "${WORKLOAD_AFTER_PODS_LISTING:-}"
}

# Returns 0 when STATUS, the exit code of `iltero image check`, says the
# check wrote the unit's record.
record_written() {
  local status="$1" written
  for written in "${RECORD_WRITTEN_STATUSES[@]}"; do
    [[ "${status}" != "${written}" ]] || return 0
  done
  return 1
}

# Stops unless the inputs STAGE needs are given.
require_stage_inputs() {
  case "${STAGE}" in
    plan) require_input image "${IMAGE:-}" ;;
    pre_deploy | post_deploy)
      require_input image "${IMAGE:-}"
      require_input environment "${ENVIRONMENT:-}"
      ;;
    post_verify)
      require_input environment "${ENVIRONMENT:-}"
      require_input cluster-id "${CLUSTER_ID:-}"
      require_input workload-before-pods-listing "${WORKLOAD_BEFORE_PODS_LISTING:-}"
      require_input pods "${PODS:-}"
      require_input workload-after-pods-listing "${WORKLOAD_AFTER_PODS_LISTING:-}"
      ;;
    *) die "Unknown stage '${STAGE}'." ;;
  esac
}

# Prints the error for a STAGE of UNIT whose check did not pass, with what it
# means for the deployment.
stage_error() {
  local consequence=""
  case "${STAGE}" in
    pre_deploy) consequence=" Do not deploy the image." ;;
    post_deploy | post_verify) consequence=" The deployment has already run, and this check does not undo it." ;;
  esac
  echo "The CLI's ${STAGE//_/-} check of unit '${UNIT}' did not pass.${consequence} The CLI's output in the log says why."
}

cmd_run() {
  STAGE="$1"
  check_stage_input "${STAGE}"
  require_stage_inputs
  require_one_line image "${IMAGE:-}"
  require_one_line application "${APPLICATION:-}"
  # A deployment's records directory and artifact are named after its environment.
  if [[ "${STAGE}" == plan ]]; then
    require_one_line environment "${ENVIRONMENT:-}"
  else
    require_environment_name "${ENVIRONMENT:-}"
  fi
  require_one_line cluster-id "${CLUSTER_ID:-}"
  require_one_line vulnerability-database-age-limit-days "${VULNERABILITY_DATABASE_AGE_LIMIT_DAYS:-}"
  require_true_or_false fail-on-failed-assertions "${FAIL_ON_FAILED_ASSERTIONS:-}"
  [[ -n "${UNIT:-}" ]] || die "The unit input is required."
  check_unit_name "${UNIT}"
  local linked=false
  if ! is_pull_request_event; then
    linked="$(project_linked)"
    # The CLI opens or joins the run on the server with the job's identity token.
    [[ "${linked}" == false ]] || require_id_token
  fi
  set_server_options "${linked}"

  CLI_OPTIONS=()
  add_file_options

  # Each folder that the steps run in has its own records, so two projects in
  # one job keep them apart. A build belongs to no environment. A deployment's
  # records are also kept apart for each environment.
  local temp stack
  temp="$(runner_temp)" || exit 1
  stack="$(stack_work_folder_name)" || die "The action could not run sha256sum, which it requires to name its work folder. Install it on the runner."
  local default_out="${temp}/iltero-image-records/${stack}" default_artifact="iltero-image-records-${UNIT}"
  if [[ "${STAGE}" != plan ]]; then
    default_out="${temp}/iltero-image-deployment-records/${ENVIRONMENT}/${stack}"
    default_artifact="iltero-image-deployment-records-${ENVIRONMENT}-${UNIT}"
  fi
  local artifact
  artifact="$(artifact_name "${ARTIFACT_NAME:-}" "${default_artifact}")"
  local work="${temp}/iltero-record-image/${stack}/units/${UNIT}/${STAGE}"
  local out="${RECORDS_DIRECTORY:-${default_out}}"
  # A relative path starts with ./, so no command reads it as an option.
  [[ "${out}" == /* ]] || out="./${out}"
  rm -rf "${work}"
  mkdir -p "${out}" "${work}"
  # Absolute, because the upload step resolves paths from the repository root.
  out="$(cd "${out}" && pwd -P)"
  write_output records-directory "${out}"
  write_output artifact-name "${artifact}"

  if [[ "${linked}" == true ]]; then
    fetch_signing_keys "${STAGE}"
    [[ "${STAGE}" != plan ]] || install_scanners "${work}/scanners-install.txt" image plan
  fi

  [[ -z "${IMAGE:-}" ]] || CLI_OPTIONS+=(--image="${IMAGE}")
  [[ -z "${CLUSTER_ID:-}" ]] || CLI_OPTIONS+=(--cluster-id="${CLUSTER_ID}")
  [[ -z "${VULNERABILITY_DATABASE_AGE_LIMIT_DAYS:-}" ]] \
    || CLI_OPTIONS+=(--vulnerability-database-age-limit-days="${VULNERABILITY_DATABASE_AGE_LIMIT_DAYS}")
  [[ -z "${ENVIRONMENT:-}" ]] || CLI_OPTIONS+=(--environment="${ENVIRONMENT}")
  CLI_OPTIONS+=(--unit="${UNIT}" --out="${out}")
  local as_advice=false
  if is_pull_request_event; then
    # A pull request's image is checked locally, never recorded on the server,
    # and only as advice: a pull request check is never a merge gate.
    CLI_OPTIONS+=(--local --advisory)
    as_advice=true
  else
    [[ -z "${APPLICATION:-}" ]] || CLI_OPTIONS+=(--application="${APPLICATION}")
    # The CLI refuses --advisory at a stage, or in a run, that does not take it.
    [[ "${FAIL_ON_FAILED_ASSERTIONS}" == true ]] || { CLI_OPTIONS+=(--advisory); as_advice=true; }
    CLI_OPTIONS+=(${SERVER_OPTIONS[@]+"${SERVER_OPTIONS[@]}"})
  fi
  local status=0
  check_change_stage image "${work}" "${STAGE}" "${CLI_OPTIONS[@]}" || status=$?
  local check_status="${status}" scope_error=false verify_error=""

  local result details="${work}/details.md"
  result="$(check_result "${status}")"
  # Checked as advice, a pass can hide failed or undecided assertions, so the
  # summary says the step checked as advice.
  [[ "${as_advice}" == false || "${status}" -ne 0 ]] \
    || result="checked as advice, so failed or undecided assertions do not fail this step. The record's summary lists any that failed or were undecided"
  if [[ "${status}" -eq 0 && "${linked}" == true && "${STAGE}" == post_verify ]]; then
    # The CLI also exits 0, and checks nothing, when the server says the
    # environment's policy leaves the stage out. Ask the CLI whether the
    # unit's record requires the stage, so the summary does not read
    # "passed" for a stage that checked nothing.
    local required
    required="$(record_requires_stage "${work}" "${out}" "${UNIT}" "${STAGE}")" || status=$?
    if [[ "${status}" -ne 0 ]]; then
      # record_requires_stage has printed the error.
      scope_error=true
      result="$(record_failure_result "${status}")"
    elif [[ "${required}" == false ]]; then
      result="not required. The record does not require this stage, so nothing was checked"
    fi
  fi
  if record_written "${check_status}"; then
    # The CLI checks the record and the files it cites. For an image, its text
    # output ends with notes on the vulnerability scans, such as the age of the
    # oldest vulnerability database and the age limit.
    local verify_status=0
    verify_written_record "${work}" "${out}" "${UNIT}" || verify_status=$?
    if [[ "${verify_status}" -ne 0 ]]; then
      status="${verify_status}"
      result="$(record_failure_result "${verify_status}")"
      verify_error="The CLI's check of the record of unit '${UNIT}' did not pass. The CLI's output in the log and in the job summary says why."
    fi
  fi
  : > "${details}"
  if [[ -f "${out}/units/${UNIT}/car.json" ]]; then
    append_record_summary "${details}" "${UNIT}" "${out}/units/${UNIT}" "${work}"
    # In a local run, the verify output's notes on the scans are not in the
    # summary. In a tracked run, the output is shown when the record does not
    # verify.
    [[ ! -f "${work}/verify.txt" || ("${linked}" == true && -z "${verify_error}") ]] \
      || append_details_block "${details}" "${UNIT}: record verification" "${work}/verify.txt"
  else
    # With no record, the CLI's own output says why.
    append_details_block "${details}" "${UNIT}: ${STAGE//_/-} check" "${work}/${STAGE}.txt"
  fi
  {
    echo "## Iltero image record: $(markdown_escape "${UNIT}"), ${STAGE//_/-}"
    echo
    [[ -z "${IMAGE:-}" ]] || echo "Image: $(markdown_escape "${IMAGE}")."
    [[ -z "${ENVIRONMENT:-}" ]] || echo "Environment: $(markdown_escape "${ENVIRONMENT}")."
    echo "Result: ${result}."
    echo
    # In a tracked run, the run's settings can let a stage before the
    # deployment pass with failed assertions, which the CLI's exit code does
    # not show.
    if [[ "${linked}" == true && "${result}" == passed && ("${STAGE}" == plan || "${STAGE}" == pre_deploy) ]]; then
      print_passed_meaning
      echo
    fi
    cat "${details}"
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

  # One cause gives one error, and a problem with the record comes before the
  # stage's own result.
  [[ "${scope_error}" == false ]] || exit "${status}"
  [[ -z "${verify_error}" ]] || exit_with_error "${status}" "${verify_error}"
  [[ "${status}" -eq 0 ]] || exit_with_error "${status}" "$(stage_error)"
}

main() {
  local command="${1:-}"
  shift || true
  case "${command}" in
    check) [[ $# -eq 1 ]] || die "Usage: image/record.sh check STAGE"; cmd_check "$@" ;;
    run) [[ $# -eq 1 ]] || die "Usage: image/record.sh run STAGE"; cmd_run "$@" ;;
    *) die "Unknown command '${command}'. Use: check STAGE | run STAGE" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
