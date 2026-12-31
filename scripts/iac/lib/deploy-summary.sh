#!/bin/bash
#
# The job summary of the deploy action. Source this file after common.sh. It
# reads UNIT_NAMES, the units the deploy reached, which deploy.sh sets.

# Prints the job summary's sentence that says how the deploy ended.
# FAILED_UNIT is the unit the deploy stopped at, or empty. VERIFY_STATUS is the
# code of post_verify_units.
deploy_result() {
  local failed_unit="$1"
  local verify_status="$2"
  if [[ -n "${failed_unit}" ]]; then
    echo "The deploy failed at unit $(markdown_escape "${failed_unit}") and stopped there. Any unit after it was not deployed."
  elif [[ "${verify_status}" -ne 0 ]]; then
    echo "Every unit was applied, but the post-verify stage, or the record check after it, failed for one or more units."
  else
    echo "Every unit was deployed."
  fi
}

# Writes the job summary: how the deploy to ENVIRONMENT ended, the table in the
# file ROWS and the units' DETAILS. Adds to the table every unit listed in the
# file UNITS that the deploy did not reach. LINKED says whether the project is
# linked to Iltero. FAILED_UNIT and VERIFY_STATUS are those of deploy_result.
write_deploy_summary() {
  local environment="$1"
  local linked="$2"
  local units="$3"
  local rows="$4"
  local details="$5"
  local failed_unit="$6"
  local verify_status="$7"
  local name reached=" ${UNIT_NAMES[*]} "
  while IFS=$'\t' read -r name _; do
    [[ "${reached}" == *" ${name} "* ]] || echo "| ${name} | not run | not run | not run | not run | not run | none |" >> "${rows}"
  done < "${units}"
  {
    echo "## Iltero deploy: $(markdown_escape "${environment}")"
    echo
    deploy_result "${failed_unit}" "${verify_status}"
    echo
    cat "${rows}"
    echo
    if [[ "${linked}" == true ]]; then
      print_passed_meaning
      echo
    fi
    cat "${details}"
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
}
