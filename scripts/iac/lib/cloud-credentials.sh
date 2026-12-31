#!/bin/bash
#
# Each cloud's credentials, from one adapter per cloud in clouds/. Add a cloud
# by adding clouds/<cloud>.sh, which appends to the arrays below. An adapter
# that signs deploy in to its cloud adds its name to CLOUD_SIGN_IN_ADAPTERS and
# defines:
#   <cloud>_accepts_role ROLE    Succeed when ROLE names a role in this cloud.
#   <cloud>_check_sign_in ROLE REGION SESSION_SECONDS
#                                Stop unless deploy can sign in with them.
#   <cloud>_sign_in ROLE REGION SESSION_SECONDS
#                                Sign in and set CLOUD_SIGN_IN_PAIRS.
# Source this file after common.sh and identity-token.sh.

# The variables each cloud's deploy credentials and settings arrive in. deploy
# passes these to the IaC tool, and nothing else from the job's environment
# but PATH, HOME, the job's network settings (GUARDED_NETWORK_ENV in
# lib/guard.sh) and the tool's own input variables.
CLOUD_CREDENTIAL_ENV=()
# The mock credentials the preview gives the IaC tool, as NAME=VALUE pairs.
PREVIEW_CREDENTIAL_ENV=()
# The adapters that can sign deploy in to their cloud.
CLOUD_SIGN_IN_ADAPTERS=()

CLOUD_ADAPTERS_DIRECTORY="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/../clouds" > /dev/null && pwd)" \
  || die "The cloud adapters are missing."
readonly CLOUD_ADAPTERS_DIRECTORY
for cloud_adapter in "${CLOUD_ADAPTERS_DIRECTORY}"/*.sh; do
  [[ -f "${cloud_adapter}" ]] || die "No cloud adapter found in ${CLOUD_ADAPTERS_DIRECTORY}."
  # shellcheck source=/dev/null
  source "${cloud_adapter}"
done
unset cloud_adapter
# Read by the scripts that source this file.
# shellcheck disable=SC2034
readonly CLOUD_CREDENTIAL_ENV PREVIEW_CREDENTIAL_ENV CLOUD_SIGN_IN_ADAPTERS

# The credentials of deploy's own last sign-in, as NAME=VALUE pairs. Empty when
# the cloud-role input is empty: the job's own credentials then apply.
CLOUD_SIGN_IN_PAIRS=()

# Prints the adapter of the cloud whose role the cloud-role input names.
cloud_sign_in_adapter() {
  local cloud
  for cloud in "${CLOUD_SIGN_IN_ADAPTERS[@]}"; do
    if "${cloud}_accepts_role" "${CLOUD_ROLE}"; then
      echo "${cloud}"
      return 0
    fi
  done
  die "The cloud-role input must be the role's full identifier, as the cloud shows it, in a cloud the action can sign in to. It is '${CLOUD_ROLE}'."
}

# Stops unless CLOUD_ROLE, CLOUD_REGION and CLOUD_SESSION_SECONDS, the
# cloud-role, cloud-region and cloud-session-seconds inputs, are all empty or
# deploy can sign in with them.
check_cloud_sign_in() {
  if [[ -z "${CLOUD_ROLE:-}" ]]; then
    [[ -z "${CLOUD_REGION:-}" && -z "${CLOUD_SESSION_SECONDS:-}" ]] \
      || die "The cloud-region and cloud-session-seconds inputs require the cloud-role input. Set cloud-role, or leave all three empty."
    return 0
  fi
  [[ -n "${CLOUD_REGION:-}" ]] || die "The cloud-role input requires the cloud-region input. Set cloud-region too."
  require_one_line cloud-role "${CLOUD_ROLE}"
  require_one_line cloud-region "${CLOUD_REGION}"
  require_one_line cloud-session-seconds "${CLOUD_SESSION_SECONDS:-}"
  local cloud
  cloud="$(cloud_sign_in_adapter)" || exit 1
  "${cloud}_check_sign_in" "${CLOUD_ROLE}" "${CLOUD_REGION}" "${CLOUD_SESSION_SECONDS:-}"
  require_id_token
}

# Signs in to the cloud again when the cloud-role input is set, so what runs
# next has a full session, and sets CLOUD_SIGN_IN_PAIRS. Call it directly,
# never inside $(...), and with workflow commands on, so GitHub masks the
# credentials. Returns non-zero, with an error annotation, when the sign-in
# fails; the earlier credentials then stay.
sign_in_to_cloud() {
  [[ -n "${CLOUD_ROLE:-}" ]] || return 0
  local cloud
  cloud="$(cloud_sign_in_adapter)" || return 1
  "${cloud}_sign_in" "${CLOUD_ROLE}" "${CLOUD_REGION}" "${CLOUD_SESSION_SECONDS:-}"
}

# Runs COMMAND, a function or program, with the credentials of deploy's own
# sign-in in its environment, in a subshell, so no other command gets them.
with_cloud_sign_in() {
  (
    for pair in ${CLOUD_SIGN_IN_PAIRS[@]+"${CLOUD_SIGN_IN_PAIRS[@]}"}; do
      export "${pair?}"
    done
    "$@"
  )
}
