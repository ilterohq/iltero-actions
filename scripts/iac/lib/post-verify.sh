#!/bin/bash
#
# The deploy's post-verify stage, and its check of each unit's record. Uses
# functions from common.sh, cli-stages.sh, stages.sh, tool.sh and deploy.sh.

# The shortest time between a unit's two readings, which the deploy gives the
# CLI. The deploy waits one second more, because the shell's clock and the
# tool's timestamps count whole seconds.
readonly READING_INTERVAL_SECONDS=60
# The Post-verify cell of a unit whose record requires the stage but whose
# state could not be read after the apply.
readonly POST_VERIFY_STATE_UNREADABLE_RESULT="not run: state unreadable"

# Verifies the record of unit NAME in OUT, which the deploy has just written,
# keeping the CLI's output in WORK. Sets RECORD_RESULTS[I] to the summary's word
# for it, replacing an earlier one: "verifies", "none" when the unit has no
# record, or why it failed. Returns the CLI's exit code.
# deploy.sh reads RECORD_RESULTS for the summary.
# shellcheck disable=SC2034
verify_unit_record() {
  local i="$1"
  local work="$2"
  local out="$3"
  local name="$4"
  local status=0
  RECORD_RESULTS[i]="none"
  [[ -f "${out}/units/${name}/car.json" ]] || return 0
  verify_written_record "${work}" "${out}" "${name}" || status=$?
  if [[ "${status}" -eq 0 ]]; then
    RECORD_RESULTS[i]="verifies"
    return 0
  fi
  RECORD_RESULTS[i]="$(record_failure_result "${status}")"
  echo "::error::The CLI's check of the record of unit '${name}' did not pass. Any change the deploy applied to the unit stays applied. The CLI's output in the log and in the job summary says why."
  return "${status}"
}

# Runs the post-verify stage for each unit that has a record requiring the
# stage and whose post-deploy check got the state file. The units are
# UNIT_NAMES, UNIT_DIRS and POST_DEPLOY_STATE_BY_UNIT. A unit whose record
# requires the stage but whose state could not be read fails. Sets
# POST_VERIFY_RESULTS to each unit's summary cell. A failed unit does not stop
# the others. Returns the code of the first step that failed.
post_verify_units() {
  local work_root="$1"
  local out="$2"
  local environment="$3"
  local readings="${work_root}/readings"
  local i name work required in_scope=() first_done=() status=0 first_status=0 wait_seconds record_status
  POST_VERIFY_RESULTS=()
  for i in "${!UNIT_NAMES[@]}"; do
    POST_VERIFY_RESULTS[i]="not run"
    [[ "${POST_DEPLOY_STATE_BY_UNIT[i]}" != "not checked" ]] || continue
    POST_VERIFY_RESULTS[i]="not required"
    status=0
    required="$(record_requires_stage "${work_root}/units/${UNIT_NAMES[i]}" "${out}" "${UNIT_NAMES[i]}" post_verify)" \
      || status=$?
    if [[ "${status}" -ne 0 ]]; then
      POST_VERIFY_RESULTS[i]="$(record_failure_result "${status}")"
      [[ "${first_status}" -ne 0 ]] || first_status="${status}"
      continue
    fi
    [[ "${required}" == true ]] || continue
    POST_VERIFY_RESULTS[i]="not run"
    if [[ "${POST_DEPLOY_STATE_BY_UNIT[i]}" != "read" ]]; then
      POST_VERIFY_RESULTS[i]="${POST_VERIFY_STATE_UNREADABLE_RESULT}"
      echo "::error::The post-verify stage did not run for unit '${UNIT_NAMES[i]}', because the action had no state to check after the apply. The unit's record requires this stage, so the deploy fails. Any change the apply made stays in place."
      [[ "${first_status}" -ne 0 ]] || first_status=1
      continue
    fi
    in_scope+=("${i}")
  done

  for i in ${in_scope[@]+"${in_scope[@]}"}; do
    name="${UNIT_NAMES[i]}"
    mkdir -p "${readings}/${name}" || return 1
    renew_cloud_credentials || {
      POST_VERIFY_RESULTS[i]="${SIGN_IN_FAILED_RESULT}"
      [[ "${first_status}" -ne 0 ]] || first_status=1
      continue
    }
    status=0
    echo "::group::${name}: read the deployed resources, first time"
    pause_commands
    tool_take_reading "${work_root}/units/${name}" "${UNIT_DIRS[i]}" "${readings}/${name}/first.json" 2>&1 || status=$?
    resume_commands
    echo "::endgroup::"
    first_done[i]="${SECONDS}"
    if [[ "${status}" -ne 0 ]]; then
      POST_VERIFY_RESULTS[i]="${TOOL_DISPLAY_NAME} failed"
      echo "::error::${TOOL_DISPLAY_NAME} could not read the deployed resources of unit '${name}', so the post-verify check did not run. Any change the apply made stays in place. The log says why."
      [[ "${first_status}" -ne 0 ]] || first_status="${status}"
    fi
  done

  for i in ${in_scope[@]+"${in_scope[@]}"}; do
    # Skips a unit whose first reading failed.
    [[ "${POST_VERIFY_RESULTS[i]}" == "not run" ]] || continue
    name="${UNIT_NAMES[i]}"
    work="${work_root}/units/${name}"
    wait_seconds=$((first_done[i] + READING_INTERVAL_SECONDS + 1 - SECONDS))
    if [[ "${wait_seconds}" -gt 0 ]]; then
      echo "Waiting ${wait_seconds} seconds before reading the deployed resources of unit '${name}' again."
      sleep "${wait_seconds}"
    fi
    renew_cloud_credentials || {
      POST_VERIFY_RESULTS[i]="${SIGN_IN_FAILED_RESULT}"
      [[ "${first_status}" -ne 0 ]] || first_status=1
      continue
    }
    status=0
    echo "::group::${name}: read the deployed resources again, then run the post-verify check"
    pause_commands
    tool_take_reading "${work}" "${UNIT_DIRS[i]}" "${readings}/${name}/second.json" 2>&1 || status=$?
    resume_commands
    if [[ "${status}" -ne 0 ]]; then
      POST_VERIFY_RESULTS[i]="${TOOL_DISPLAY_NAME} failed"
      echo "::error::${TOOL_DISPLAY_NAME} could not read the deployed resources of unit '${name}', so the post-verify check did not run. Any change the apply made stays in place. The log says why."
    else
      local run_args=(--unit="${name}" --out="${out}" --environment="${environment}" ${SERVER_OPTIONS[@]+"${SERVER_OPTIONS[@]}"})
      # Post-verify also gets the state file that the post-deploy stage checked.
      # The CLI confirms it is the same file, and reads it only for the checks
      # that the plan stage left until after the apply.
      deploy_check_stage "${work}" post_verify --refresh-plan="${readings}/${name}/first.json" \
        --refresh-plan="${readings}/${name}/second.json" --state="${work}/state.json" \
        --minimum-interval-seconds="${READING_INTERVAL_SECONDS}" "${run_args[@]}" || status=$?
      POST_VERIFY_RESULTS[i]="$(check_result "${status}")"
      [[ "${status}" -eq 0 ]] \
        || echo "::error::The CLI's post-verify check of unit '${name}' did not pass. Any change the apply made stays in place. The CLI's output in the log says why."
      # The post-verify stage added to the record, so it is verified again.
      # When the stage failed too, the record check's code counts.
      record_status=0
      verify_unit_record "${i}" "${work}" "${out}" "${name}" || record_status=$?
      [[ "${record_status}" -eq 0 ]] || status="${record_status}"
    fi
    echo "::endgroup::"
    [[ "${status}" -eq 0 || "${first_status}" -ne 0 ]] || first_status="${status}"
  done
  return "${first_status}"
}
