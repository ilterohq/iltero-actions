#!/bin/bash
#
# What the deploy does after a unit's apply: it saves a state that the tool
# could not save, reads the state and runs the post-deploy check. Uses
# functions from common.sh, stages.sh, tool.sh and deploy.sh.

# Records the apply of unit NAME in DIR, whose work folder is WORK, with the
# CLI options RUN_ARGS. APPLY_STATUS is the apply's exit code. Sets the Apply
# and Post-deploy cells of UNIT_RESULTS, and UNIT_POST_DEPLOY_STATE. Returns
# the apply's own code when it failed, and otherwise the CLI's.
# deploy.sh reads UNIT_RESULTS and UNIT_POST_DEPLOY_STATE for the summary.
# shellcheck disable=SC2034
record_apply() {
  local name="$1"
  local work="$2"
  local dir="$3"
  local apply_status="$4"
  shift 4
  local run_args=("$@")
  local status=0 show_status=0
  UNIT_RESULTS[2]="applied"
  [[ "${apply_status}" -eq 0 ]] || UNIT_RESULTS[2]="apply failed"

  # The apply is recorded whether or not this sign-in works.
  renew_cloud_credentials \
    || echo "::warning::The action could not sign in to the cloud again after the apply of unit '${name}'. It goes on with the credentials it had."

  TOOL_UNSAVED_STATE="none"
  if [[ "${apply_status}" -ne 0 ]]; then
    pause_commands
    tool_save_unsaved_state "${work}" "${dir}" 2>&1
    resume_commands
  fi
  case "${TOOL_UNSAVED_STATE}" in
    none)
      [[ "${apply_status}" -eq 0 ]] \
        || echo "::error::The apply of unit '${name}' failed. Some of its changes may be in place. ${TOOL_DISPLAY_NAME}'s messages in the log say why."
      ;;
    saved)
      UNIT_RESULTS[2]="apply failed, state saved"
      echo "::warning::The apply of unit '${name}' failed, and some of its changes may be in place. ${TOOL_DISPLAY_NAME} could not save the unit's state, so the action saved it. ${TOOL_DISPLAY_NAME}'s messages in the log say why the apply failed."
      ;;
    *)
      UNIT_RESULTS[2]="apply failed, state not saved"
      echo "::error::The apply of unit '${name}' failed. It may have changed resources, but the action could not confirm that the unit's state was saved, so the state may not list every change. Before you deploy this unit again: 1. Check for a lock left on the state. 2. Compare the apply's messages in the log with the resources in the cloud. 3. Import each resource that the state does not list."
      ;;
  esac

  # The apply is recorded also when there is no state to read after it: the
  # record then holds the apply log alone. A state that may be older than the
  # apply is never recorded as the state after it.
  local state_args=(--state="${work}/state.json")
  if [[ "${TOOL_UNSAVED_STATE}" != none && "${TOOL_UNSAVED_STATE}" != saved ]]; then
    show_status=1
  else
    pause_commands
    tool_read_state "${work}" "${dir}" 2>&1 || show_status=$?
    resume_commands
    [[ "${show_status}" -eq 0 ]] \
      || echo "::error::${TOOL_DISPLAY_NAME} could not read the state of unit '${name}' after the apply. Any change the apply made stays in place. The post-deploy check runs without the state."
  fi
  [[ "${show_status}" -eq 0 ]] || state_args=(--state-unreadable)

  deploy_check_stage "${work}" post_deploy --plan="${work}/plan.json" --saved-plan="${work}/${TOOL_SAVED_PLAN_FILE}" \
    --apply-log="${work}/${TOOL_APPLY_LOG_FILE}" "${state_args[@]}" "${run_args[@]}" || status=$?
  UNIT_POST_DEPLOY_STATE="read"
  [[ "${show_status}" -eq 0 ]] || UNIT_POST_DEPLOY_STATE="unreadable"
  UNIT_RESULTS[3]="$(post_deploy_result "${status}" "${show_status}")"
  # The apply's own failure comes first, then the CLI's code.
  [[ "${apply_status}" -eq 0 ]] || return "${apply_status}"
  # When the state could not be read, the error printed for that is enough.
  [[ "${status}" -eq 0 || "${show_status}" -ne 0 ]] \
    || echo "::error::The CLI's post-deploy check of unit '${name}' did not pass. Any change the apply made stays in place. The CLI's output in the log says why."
  return "${status}"
}
