#!/bin/bash
#
# Deploys every unit of a stack.
#
# Usage:
#   iac/deploy.sh check            Refuse untrusted and pull request events; check that setup ran.
#   iac/deploy.sh run ENVIRONMENT  Deploy every unit; write the job summary.
#
# Run from the project's directory. In a project linked to the server,
# the plan stage's check opens the run on the server for the workflow run and
# environment, each later stage joins it, and the deploy sends each stage's
# record. A project not linked to the server deploys locally: no run, no
# upload and no pre-deploy stage.
#
# In a linked project, the deploy first runs iltero keys fetch, which gets the
# server's signing keys file, then iltero scanners install, which puts the
# pinned scanners that the CLI runs at the plan stage in the scanner folder,
# inside the tools folder. The plan stage runs them when the run's settings
# require them.
#
# For each unit, in the order `iltero units list` prints:
#   1. the tool's init, with a registry token when REGISTRY_HOST is set;
#   2. iltero state check, which refuses a unit that keeps its state in its
#      working directory;
#   3. the tool's plan, saved, and its JSON;
#   4. iltero iac check --stage plan;
#   5. the tool's plan again, as JSON, then iltero iac check --stage
#      pre_deploy with it (linked projects only, when the unit's record
#      requires the stage);
#   6. the tool's apply of the saved plan. When the apply fails and the tool
#      could not save the state, the deploy saves it;
#   7. the state after the apply, as JSON, unless it could not be saved;
#   8. iltero iac check --stage post_deploy, also after a failed apply.
# The deploy stops at the first step that fails, and exits with its code.
#
# When CLOUD_IDENTITY is set, the deploy signs in to the cloud itself, again before
# 1, the second plan of 5, 6, 7 and each reading of 9, so a long job does not
# outlast its credentials. A failed sign-in stops the unit, except after the
# apply: the deploy then records the apply with the credentials it has.
#
# Then, also after a failed unit, the deploy reads back twice each unit whose
# post-deploy check ran with the state file and whose record requires the
# post-verify stage, with the tool's reading of the deployed resources, then
# runs
#   9. iltero iac check --stage post_verify, from the two readings and the
#      state file that the post-deploy stage checked.
# The deploy takes every unit's first reading before any second reading, so
# the stack waits about one interval in all, not one interval per unit. A unit
# that fails post-verify does not stop the others. A unit whose record
# requires the stage but whose state could not be read fails the step.
# When WRITE_REPORT is true, the CLI also writes a report of each unit's record.
#
# Environment:
#   TOOL            The IaC tool the stack uses: one of SUPPORTED_TOOLS in lib/tool.sh.
#   REGISTRY_HOST   The private module registry's host name. Empty: no registry token.
#   WRITE_REPORT    true or false. True: write a report of each unit's record.
#   CLOUD_IDENTITY  The identity in the cloud the deploy signs in as. Empty: the job's own credentials.
#   CLOUD_REGION    The cloud region to sign in to. The cloud's adapter says whether it is required.
#   CLOUD_SESSION_SECONDS
#                   How long each sign-in lasts. Empty: the cloud adapter's default.
#   STORE_RECORDS   true or false. True: keep each stage's record in the run's artifact store.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/identity-token.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/registry.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/units.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/project.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/cloud-credentials.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/report.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/cli-stages.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/stages.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/after-apply.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/deploy-summary.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/post-verify.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/guard.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/tool.sh"

# A plan can be dated to the second, and the CLI refuses a second plan that is
# not newer than the checked plan. When the first plan finished in the
# current second, the deploy waits this long before it plans again.
readonly REPLAN_WAIT_SECONDS=1
# The summary cells of a unit that stops because the deploy could not sign in
# to the cloud, or because its folder holds a state that an apply could not
# save.
readonly SIGN_IN_FAILED_RESULT="could not sign in"
readonly UNSAVED_STATE_FOUND_RESULT="unsaved state found"

cmd_check() {
  refuse_untrusted_event
  require_deploy_event
  [[ -z "${ARTIFACT_NAME:-}" ]] || check_artifact_name "${ARTIFACT_NAME}"
  require_retention_days
  [[ -z "${REGISTRY_HOST:-}" ]] || check_registry_host "${REGISTRY_HOST}"
  check_cloud_sign_in
  cli_path > /dev/null
}

# Stops unless the registry is used only by a linked project. In a linked
# project, the CLI opens or joins the run on the server at each stage, so the
# job must be able to request its identity token.
require_project_permissions() {
  local linked="$1"
  [[ -z "${REGISTRY_HOST:-}" ]] || require_linked_for_registry "${linked}"
  [[ "${linked}" == false ]] || require_id_token
}

# Fills JOB_ENVIRONMENT_PAIRS with the cloud's credentials and the tool's own
# input variables from the job's environment, and gives them to the tool.
pass_job_environment() {
  local name names
  names="$(tool_input_variable_names)" || return 1
  JOB_ENVIRONMENT_PAIRS=()
  for name in "${CLOUD_CREDENTIAL_ENV[@]}" ${names}; do
    [[ -z "${!name+set}" ]] || JOB_ENVIRONMENT_PAIRS+=("${name}=${!name}")
  done
  TOOL_ENVIRONMENT_PAIRS=(${JOB_ENVIRONMENT_PAIRS[@]+"${JOB_ENVIRONMENT_PAIRS[@]}"})
}

# Signs in to the cloud again when the cloud-identity input is set, and gives the
# tool the new credentials in place of the earlier ones. Returns non-zero when
# the sign-in fails; the tool then keeps the earlier ones.
renew_cloud_credentials() {
  sign_in_to_cloud || return 1
  # The adapter reads TOOL_ENVIRONMENT_PAIRS.
  # shellcheck disable=SC2034
  TOOL_ENVIRONMENT_PAIRS=(${JOB_ENVIRONMENT_PAIRS[@]+"${JOB_ENVIRONMENT_PAIRS[@]}"}
    ${CLOUD_SIGN_IN_PAIRS[@]+"${CLOUD_SIGN_IN_PAIRS[@]}"})
}

# Runs the CLI's check of a stage, as check_stage does. The CLI gets the
# credentials of deploy's own sign-in only when it stores the record in the
# run's artifact store.
deploy_check_stage() {
  if [[ "${STORE_RECORDS}" == true ]]; then
    with_cloud_sign_in check_stage "$@"
  else
    check_stage "$@"
  fi
}

# Deploys one unit. Sets UNIT_RESULTS to its summary row cells, and
# UNIT_POST_DEPLOY_STATE to what the post-deploy check got: "read" when the
# tool read the state after the apply, "unreadable" when it could not, and
# "not checked" when the check did not run. Returns the code of the first
# step that failed.
deploy_unit() {
  local name="$1"
  local dir="$2"
  local work="$3"
  local environment="$4"
  local linked="$5"
  local out="$6"
  # A linked project's run is found by its stack and environment, at every stage.
  local run_args=(--unit="${name}" --out="${out}" --environment="${environment}" ${SERVER_OPTIONS[@]+"${SERVER_OPTIONS[@]}"})
  local saved_plan="${work}/${TOOL_SAVED_PLAN_FILE}"
  local plan_files=(--plan="${work}/plan.json" --saved-plan="${saved_plan}")
  UNIT_RESULTS=("not run" "not run" "not run" "not run")
  UNIT_POST_DEPLOY_STATE="not checked"
  local tool_failed="${TOOL_DISPLAY_NAME} failed"

  local status=0
  pause_commands
  tool_check_environment_settings "${dir}" "${environment}" 2>&1 || status=$?
  resume_commands
  if [[ "${status}" -ne 0 ]]; then
    UNIT_RESULTS[0]="not set up for this environment"
    echo "::error::Unit '${name}' was not applied in this deploy, because it is not set up for environment '${environment}'. The log says why."
    return "${status}"
  fi

  if ! tool_check_no_unsaved_state "${dir}"; then
    UNIT_RESULTS[0]="${UNSAVED_STATE_FOUND_RESULT}"
    echo "::error::Unit '${name}' was not applied in this deploy: its folder holds a state that an earlier apply could not save. The log says what to do."
    return 1
  fi

  renew_cloud_credentials || {
    UNIT_RESULTS[0]="${SIGN_IN_FAILED_RESULT}"
    return 1
  }

  # A fresh registry token for each init: it lives only a few minutes.
  local token_env=()
  if [[ -n "${REGISTRY_HOST:-}" ]]; then
    mint_registry_token "${REGISTRY_HOST}" || {
      UNIT_RESULTS[0]="could not get registry token"
      return 1
    }
    token_env=("${REGISTRY_TOKEN_ENV}")
    REGISTRY_TOKEN_ENV=""
  fi
  pause_commands
  tool_deploy_init "${work}" "${dir}" "${environment}" ${token_env[@]+"${token_env[@]}"} 2>&1 || status=$?
  resume_commands
  token_env=()
  if [[ "${status}" -ne 0 ]]; then
    UNIT_RESULTS[0]="${tool_failed}"
    echo "::error::${TOOL_DISPLAY_NAME} could not initialize unit '${name}', so the unit was not applied in this deploy. The log says why."
    return "${status}"
  fi

  # Runs before the plan, so no provider or data source of the unit runs until
  # the check passes.
  # The CLI finds the unit's tool data through the adapter's variables, one
  # NAME=VALUE pair per line.
  local state_check_env
  state_check_env="$(tool_state_check_environment "${work}")" || return 1
  (
    while IFS= read -r pair; do
      [[ -z "${pair}" ]] || export "${pair?}"
    done <<< "${state_check_env}"
    state_check "${dir}" "${work}"
  ) || status=$?
  if [[ "${status}" -ne 0 ]]; then
    UNIT_RESULTS[0]="state check failed"
    echo "::error::The CLI's state check of unit '${name}' did not pass, so the unit was not planned or applied in this deploy. The CLI's output in the log says why."
    return "${status}"
  fi

  pause_commands
  tool_deploy_plan "${work}" "${dir}" "${environment}" 2>&1 || status=$?
  resume_commands
  if [[ "${status}" -ne 0 ]]; then
    UNIT_RESULTS[0]="${tool_failed}"
    echo "::error::${TOOL_DISPLAY_NAME} could not plan unit '${name}', so the unit was not applied in this deploy. The log says why."
    return "${status}"
  fi
  local planned_at
  planned_at="$(date +%s)" || return 1
  # The saved plan and its JSON, which the CLI checks, are fingerprinted
  # together, so the apply can confirm that neither changed after the check.
  local checked_plan
  if ! checked_plan="$(plan_digests "${work}")"; then
    UNIT_RESULTS[0]="plan unreadable"
    echo "::error::The saved plan of unit '${name}' could not be read, so the unit was not applied in this deploy."
    return 1
  fi

  deploy_check_stage "${work}" plan "${plan_files[@]}" "${run_args[@]}" || status=$?
  UNIT_RESULTS[0]="$(check_result "${status}")"
  [[ "${status}" -eq 0 ]] || {
    echo "::error::The CLI's plan check of unit '${name}' did not pass, so the unit was not applied in this deploy. The CLI's output in the log says why."
    return "${status}"
  }

  # Pre-deploy checks facts only the server holds, so it runs only in a
  # linked project, and only when the unit's record requires it.
  if [[ "${linked}" == true ]]; then
    local required
    required="$(record_requires_stage "${work}" "${out}" "${name}" pre_deploy)" || status=$?
    if [[ "${status}" -ne 0 ]]; then
      UNIT_RESULTS[1]="$(record_failure_result "${status}")"
      return "${status}"
    fi
    if [[ "${required}" == true ]]; then
      renew_cloud_credentials || {
        UNIT_RESULTS[1]="${SIGN_IN_FAILED_RESULT}"
        return 1
      }
      # When the server says a later job applies the plan, the CLI compares
      # a second plan, made just before the apply, with the checked one. In a
      # run that plans and applies in one job, it sets the second plan aside.
      # The deploy cannot tell which the server says, so it always plans
      # again. It still applies only the saved plan.
      [[ "$(date +%s)" -gt "${planned_at}" ]] || sleep "${REPLAN_WAIT_SECONDS}"
      pause_commands
      tool_replan "${work}" "${dir}" "${work}/replan.json" 2>&1 || status=$?
      resume_commands
      if [[ "${status}" -ne 0 ]]; then
        UNIT_RESULTS[1]="${tool_failed}"
        echo "::error::${TOOL_DISPLAY_NAME} could not plan unit '${name}' again before the pre-deploy check, so the unit was not applied in this deploy. The log says why."
        return "${status}"
      fi
      # Pass the plan stage's files, so the CLI can check they are the ones
      # the plan stage checked.
      deploy_check_stage "${work}" pre_deploy "${plan_files[@]}" --replan="${work}/replan.json" "${run_args[@]}" \
        || status=$?
      UNIT_RESULTS[1]="$(check_result "${status}")"
      [[ "${status}" -eq 0 ]] || {
        echo "::error::The CLI's pre-deploy check of unit '${name}' did not pass, so the unit was not applied in this deploy. The CLI's output in the log says why."
        return "${status}"
      }
    else
      UNIT_RESULTS[1]="not required"
    fi
  else
    UNIT_RESULTS[1]="$(local_pre_deploy_result "${work}" "${out}" "${name}")" || status=$?
    if [[ "${status}" -ne 0 ]]; then
      if [[ "${UNIT_RESULTS[1]}" != "${PRE_DEPLOY_CANNOT_RUN_RESULT}" ]]; then
        UNIT_RESULTS[1]="$(record_failure_result "${status}")"
        [[ -f "${out}/units/${name}/car.json" ]] || UNIT_RESULTS[1]="no record"
      fi
      return "${status}"
    fi
  fi

  # The apply starts with a full session.
  renew_cloud_credentials || {
    UNIT_RESULTS[2]="${SIGN_IN_FAILED_RESULT}"
    echo "::error::Unit '${name}' was not applied in this deploy: the action could not sign in to the cloud."
    return 1
  }

  # A file already there would stop the tool from keeping the state of an
  # apply it cannot save.
  if ! tool_check_no_unsaved_state "${dir}"; then
    UNIT_RESULTS[2]="${UNSAVED_STATE_FOUND_RESULT}"
    echo "::error::Unit '${name}' was not applied in this deploy: its folder now holds a state that an apply could not save. The log says what to do."
    return 1
  fi

  # Only the plan that was checked is applied.
  local plan_to_apply
  if ! plan_to_apply="$(plan_digests "${work}")"; then
    UNIT_RESULTS[2]="plan unreadable"
    echo "::error::The saved plan of unit '${name}' could not be read, so the unit was not applied in this deploy."
    return 1
  fi
  if [[ "${plan_to_apply}" != "${checked_plan}" ]]; then
    UNIT_RESULTS[2]="plan changed"
    echo "::error::The saved plan of unit '${name}' changed after it was checked, so the unit was not applied in this deploy. Find out what changed it before you run the job again."
    return 1
  fi

  # The tool's messages go to a file, and are shown when the apply ends.
  echo "${TOOL_DISPLAY_NAME} is applying the checked plan of unit '${name}'. Its messages appear here when the apply ends."
  local apply_status=0
  pause_commands
  tool_apply "${work}" "${dir}" 2>&1 || apply_status=$?
  resume_commands
  record_apply "${name}" "${work}" "${dir}" "${apply_status}" "${run_args[@]}"
}

# Prints the SHA-256 digest of FILE.
file_digest() {
  "$(tools_dir)/venv/bin/python" -I -c '
import hashlib, sys
with open(sys.argv[1], "rb") as data:
    print(hashlib.sha256(data.read()).hexdigest())
' "$1"
}

# Prints the SHA-256 digests of the saved plan in WORK and of its JSON, on one
# line. Fails unless both files can be read.
plan_digests() {
  local work="$1"
  local saved json
  saved="$(file_digest "${work}/${TOOL_SAVED_PLAN_FILE}")" && [[ "${saved}" =~ ${SHA256_PATTERN} ]] || return 1
  json="$(file_digest "${work}/plan.json")" && [[ "${json}" =~ ${SHA256_PATTERN} ]] || return 1
  echo "${saved} ${json}"
}

cmd_run() {
  local environment="$1"
  local linked report
  require_environment_name "${environment}"
  report="$(report_enabled)"
  linked="$(project_linked)"
  require_project_permissions "${linked}"
  set_server_options "${linked}"
  check_cloud_sign_in
  pass_job_environment || die "The action could not read the tool's input variables."
  readonly JOB_ENVIRONMENT_PAIRS
  # Each environment and stack has its own work folder, so two deploys in one
  # job keep their records apart. The action empties the folder first, so a
  # record left by an earlier deploy is never taken for one this deploy wrote.
  local temp stack work_root
  temp="$(runner_temp)" || exit 1
  stack="$(stack_work_folder_name)" || die "The action could not run sha256sum, which it requires to name its work folder. Install it on the runner."
  work_root="${temp}/iltero-deploy/${environment}/${stack}"
  rm -rf "${work_root}"
  # The units' work files hold the raw plans, state and tool data. The action
  # removes them when the step ends, whatever its result. The records, reports
  # and readings stay: the step's outputs name them.
  readonly DEPLOY_UNITS_FOLDER="${work_root}/units"
  trap 'rm -rf -- "${DEPLOY_UNITS_FOLDER}"' EXIT
  local out="${work_root}/out" artifact
  artifact="$(artifact_name "${ARTIFACT_NAME:-}" "iltero-deploy-${environment}")"
  local units="${work_root}/units.tsv"
  local reports="${work_root}/reports"
  mkdir -p "${out}" "${work_root}/readings"
  # The action checks the unit list before it writes any output. When the
  # list fails its checks, the step writes no output, and the upload steps
  # do not run.
  list_checked_units "${units}"
  # Fetch the keys once, before the IaC tool first runs: a failed fetch then
  # stops the deploy before any change, and every later stage has the file.
  if [[ "${linked}" == true ]]; then
    fetch_signing_keys
    trust_paths "${SIGNING_KEYS_DIRECTORY}"
    # Install the scanners before the IaC tool first runs, so that the check on
    # the tools folder also covers the scanners from then on.
    install_scanners "${work_root}/scanners-install.txt" iac plan
  fi
  write_output records-directory "${out}"
  write_output artifact-name "${artifact}"
  write_output readings-directory "${work_root}/readings"
  if [[ "${report}" == true ]]; then
    mkdir -p "${reports}"
    write_output report-directory "${reports}"
  fi

  local summary="${work_root}/summary.md" details="${work_root}/details.md"
  {
    echo "| Unit | Plan check | Pre-deploy check | Apply | Post-deploy check | Post-verify check | Record |"
    echo "| --- | --- | --- | --- | --- | --- | --- |"
  } > "${summary}"
  : > "${details}"
  trust_paths "${out}" "${units}" "${summary}" "${details}"

  local name dir work status=0 failed_unit="" stage report_missing=0 i rows=() record_status
  UNIT_NAMES=() UNIT_DIRS=() POST_DEPLOY_STATE_BY_UNIT=() POST_VERIFY_RESULTS=() RECORD_RESULTS=()
  while IFS=$'\t' read -r name dir; do
    work="${work_root}/units/${name}"
    mkdir -p "${work}"
    echo "::group::Deploy unit ${name}"
    deploy_unit "${name}" "${dir}" "${work}" "${environment}" "${linked}" "${out}" || status=$?
    # When the unit's stages failed too, the record check's code counts.
    record_status=0
    verify_unit_record "${#UNIT_NAMES[@]}" "${work}" "${out}" "${name}" || record_status=$?
    [[ "${record_status}" -eq 0 ]] || status="${record_status}"
    echo "::endgroup::"
    UNIT_NAMES+=("${name}")
    UNIT_DIRS+=("${dir}")
    POST_DEPLOY_STATE_BY_UNIT+=("${UNIT_POST_DEPLOY_STATE}")
    rows+=("| ${name} | ${UNIT_RESULTS[0]} | ${UNIT_RESULTS[1]} | ${UNIT_RESULTS[2]} | ${UNIT_RESULTS[3]} |")
    if [[ "${status}" -ne 0 ]]; then
      failed_unit="${name}"
      break
    fi
  done < "${units}"
  # The units that deployed are verified also when a later unit failed. The
  # deploy's failure then decides the exit code.
  local verify_status=0
  post_verify_units "${work_root}" "${out}" "${environment}" || verify_status=$?

  echo "::group::Record summaries and reports"
  for i in "${!UNIT_NAMES[@]}"; do
    name="${UNIT_NAMES[i]}"
    work="${work_root}/units/${name}"
    echo "${rows[i]} ${POST_VERIFY_RESULTS[i]} | ${RECORD_RESULTS[i]} |" >> "${summary}"
    if [[ -f "${out}/units/${name}/car.json" ]]; then
      append_record_summary "${details}" "${name}" "${out}/units/${name}" "${work}"
      [[ "${RECORD_RESULTS[i]}" == verifies ]] \
        || append_details_block "${details}" "${name}: record verification" "${work}/verify.txt"
      [[ "${report}" != true ]] \
        || write_report "${name}" "${out}/units/${name}" "${reports}" "${work}/report.txt" || report_missing=1
    else
      # With no record, the CLI's own output says why.
      for stage in state-check plan pre_deploy post_deploy post_verify; do
        [[ -f "${work}/${stage}.txt" ]] || continue
        append_details_block "${details}" "${name}: $(details_title "${stage}")" "${work}/${stage}.txt"
      done
    fi
  done
  echo "::endgroup::"
  write_deploy_summary "${environment}" "${linked}" "${units}" "${summary}" "${details}" "${failed_unit}" "${verify_status}"

  [[ "${verify_status}" -eq 0 ]] \
    || echo "::error::The post-verify stage, or the record check after it, failed for one or more units. Applied changes stay in place. The job summary shows which units."
  if [[ -n "${failed_unit}" ]]; then
    echo "::error::The deploy failed at unit '${failed_unit}' and stopped there. Any unit after it was not deployed. The job summary shows which step failed and whether this unit was applied."
    # A deploy that stopped before its first record has nothing to upload or
    # verify, so the outputs that name the records are emptied. The CLI can
    # leave empty folders behind. Only empty folders are removed, never a file.
    find "${out}" -depth -type d -empty -delete 2> /dev/null || true
    if [[ ! -d "${out}" ]]; then
      write_output records-directory ""
      write_output artifact-name ""
    fi
    exit "${status}"
  fi
  [[ "${verify_status}" -eq 0 ]] || exit "${verify_status}"
  [[ "${report_missing}" -eq 0 ]] || die "Every unit was deployed, but the CLI did not write every report. The log names the units."
}

main() {
  local command="${1:-}"
  shift || true
  load_tool "${TOOL:-}"
  case "${command}" in
    check) cmd_check ;;
    run) [[ $# -eq 1 ]] || die "Usage: iac/deploy.sh run ENVIRONMENT"; cmd_run "$@" ;;
    *) die "Unknown command '${command}'. Use: check | run ENVIRONMENT" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  # A stop signal, such as the one stop_step sends, ends the step as failed,
  # after any exit trap.
  trap 'exit 143' TERM
  main "$@"
fi
