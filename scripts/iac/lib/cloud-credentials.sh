#!/bin/bash
#
# Each cloud's credentials, from one adapter per cloud in clouds/, so nothing
# else names a cloud. Add a cloud by adding clouds/<cloud>.sh, which appends to
# CLOUD_CREDENTIAL_ENV and PREVIEW_CREDENTIAL_ENV. An adapter that can also
# sign in to its cloud adds its name to CLOUD_SIGN_IN_ADAPTERS and defines the
# functions below. An adapter keeps its private names under its own prefix (for
# example aws_ and AWS_). Source this file after common.sh and
# identity-token.sh.

# The functions an adapter that signs in defines, each as <cloud>_<name>.
#   accepts_identity IDENTITY    Succeed when IDENTITY has the form of an
#                                identity in this cloud.
#   check_sign_in IDENTITY REGION SESSION_SECONDS
#                                Stop unless the action can sign in with them.
#                                REGION and SESSION_SECONDS may be empty. The
#                                adapter stops when its cloud needs one that
#                                is empty.
#   sign_in IDENTITY REGION SESSION_SECONDS
#                                Sign in and set CLOUD_SIGN_IN_PAIRS. Return
#                                non-zero, with an error annotation, when the
#                                sign-in fails.
readonly CLOUD_SIGN_IN_FUNCTIONS=(accepts_identity check_sign_in sign_in)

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
for cloud_adapter in ${CLOUD_SIGN_IN_ADAPTERS[@]+"${CLOUD_SIGN_IN_ADAPTERS[@]}"}; do
  for cloud_function in "${CLOUD_SIGN_IN_FUNCTIONS[@]}"; do
    declare -F "${cloud_adapter}_${cloud_function}" > /dev/null \
      || die "The adapter of the cloud '${cloud_adapter}' does not define ${cloud_adapter}_${cloud_function}."
  done
done
unset cloud_adapter cloud_function
# Read by the scripts that source this file.
# shellcheck disable=SC2034
readonly CLOUD_CREDENTIAL_ENV PREVIEW_CREDENTIAL_ENV CLOUD_SIGN_IN_ADAPTERS

# The credentials of deploy's own last sign-in, as NAME=VALUE pairs. Empty when
# the cloud-identity input is empty: the job's own credentials then apply.
CLOUD_SIGN_IN_PAIRS=()

# Prints the adapter of the cloud whose identity the cloud-identity input names.
cloud_sign_in_adapter() {
  local cloud
  for cloud in "${CLOUD_SIGN_IN_ADAPTERS[@]}"; do
    if "${cloud}_accepts_identity" "${CLOUD_IDENTITY}"; then
      echo "${cloud}"
      return 0
    fi
  done
  die "The cloud-identity input must be the identity's full identifier, as the cloud shows it, in a cloud the action can sign in to. It is '${CLOUD_IDENTITY}'."
}

# Stops unless CLOUD_IDENTITY, CLOUD_REGION and CLOUD_SESSION_SECONDS, the
# cloud-identity, cloud-region and cloud-session-seconds inputs, are all empty or
# deploy can sign in with them.
check_cloud_sign_in() {
  if [[ -z "${CLOUD_IDENTITY:-}" ]]; then
    [[ -z "${CLOUD_REGION:-}" && -z "${CLOUD_SESSION_SECONDS:-}" ]] \
      || die "The cloud-region and cloud-session-seconds inputs require the cloud-identity input. Set cloud-identity, or leave all three empty."
    return 0
  fi
  require_one_line cloud-identity "${CLOUD_IDENTITY}"
  require_one_line cloud-region "${CLOUD_REGION:-}"
  require_one_line cloud-session-seconds "${CLOUD_SESSION_SECONDS:-}"
  local cloud
  cloud="$(cloud_sign_in_adapter)" || exit 1
  "${cloud}_check_sign_in" "${CLOUD_IDENTITY}" "${CLOUD_REGION:-}" "${CLOUD_SESSION_SECONDS:-}"
  require_id_token
}

# Signs in to the cloud again when the cloud-identity input is set, so what runs
# next has a full session, and sets CLOUD_SIGN_IN_PAIRS. Call it directly,
# never inside $(...), and with workflow commands on, so GitHub masks the
# credentials. Returns non-zero, with an error annotation, when the sign-in
# fails; the earlier credentials then stay.
sign_in_to_cloud() {
  [[ -n "${CLOUD_IDENTITY:-}" ]] || return 0
  local cloud
  cloud="$(cloud_sign_in_adapter)" || return 1
  "${cloud}_sign_in" "${CLOUD_IDENTITY}" "${CLOUD_REGION:-}" "${CLOUD_SESSION_SECONDS:-}"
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
