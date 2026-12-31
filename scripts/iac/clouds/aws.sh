#!/bin/bash
#
# The AWS adapter: the environment variables AWS credentials arrive in, the
# mock credentials the preview gives the IaC tool, and deploy's own sign-in to
# AWS. lib/cloud-credentials.sh sources this file.

# The variables the AWS credentials action and the AWS CLI set, and the ones
# that point to AWS's settings files and to the certificates to trust when
# calling AWS. deploy passes them to the IaC tool.
CLOUD_CREDENTIAL_ENV+=(
  AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
  AWS_REGION AWS_DEFAULT_REGION AWS_PROFILE
  AWS_CONFIG_FILE AWS_SHARED_CREDENTIALS_FILE AWS_CA_BUNDLE
)

# The mock credential and the region the preview gives the IaC tool. Neither
# reaches AWS: the tool's adapter skips every credential check.
readonly AWS_PREVIEW_MOCK_CREDENTIAL="iltero-preview-mock"
readonly AWS_PREVIEW_REGION="us-east-1"

# The mock credentials, so the tool never looks for real ones.
PREVIEW_CREDENTIAL_ENV+=(
  AWS_ACCESS_KEY_ID="${AWS_PREVIEW_MOCK_CREDENTIAL}"
  AWS_SECRET_ACCESS_KEY="${AWS_PREVIEW_MOCK_CREDENTIAL}"
  AWS_EC2_METADATA_DISABLED=true
  AWS_REGION="${AWS_PREVIEW_REGION}"
)

CLOUD_SIGN_IN_ADAPTERS+=(aws)

AWS_ADAPTER_DIRECTORY="$(cd -- "$(dirname "${BASH_SOURCE[0]}")" > /dev/null && pwd)"
readonly AWS_ADAPTER_DIRECTORY
# The audience AWS expects in the job's identity token.
readonly AWS_TOKEN_AUDIENCE="sts.amazonaws.com"
# How long a sign-in lasts when cloud-session-seconds is empty: AWS's own
# default, which every role allows.
readonly AWS_DEFAULT_SESSION_SECONDS=3600
# The shortest and longest session AWS accepts. The role's own maximum session
# duration can be lower.
readonly AWS_MIN_SESSION_SECONDS=900
readonly AWS_MAX_SESSION_SECONDS=43200
# The job's variables that would give the IaC tool other credentials than the
# ones deploy signs in for.
readonly AWS_OTHER_CREDENTIAL_ENV=(AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE)
# A role's Amazon Resource Name (ARN). Its first group is the AWS partition:
# the commercial regions, or AWS GovCloud (US).
readonly AWS_ROLE_PATTERN="^arn:(aws|aws-us-gov):iam::[${DIGITS}]{12}:role/[${LOWERCASE_LETTERS}${UPPERCASE_LETTERS}${DIGITS}_+=,.@/-]+$"
readonly AWS_REGION_PATTERN="^[${LOWERCASE_LETTERS}]+(-[${LOWERCASE_LETTERS}]+)+-[${DIGITS}]+$"

# Succeeds when IDENTITY has the form of an identity in AWS.
aws_accepts_identity() {
  [[ "$1" == arn:* ]]
}

# Stops unless deploy can sign in as ROLE in REGION, which AWS requires, for
# SESSION_SECONDS, which may be empty, and the job has no other AWS credentials
# or region.
aws_check_sign_in() {
  local role="$1"
  local region="$2"
  local session_seconds="$3"
  local partition name
  [[ "${role}" =~ ${AWS_ROLE_PATTERN} ]] \
    || die "The cloud-identity input must be the Amazon Resource Name (ARN) of a role, as AWS shows it. It is '${role}'. The action signs in only to the commercial AWS regions and AWS GovCloud (US). For a role elsewhere, leave cloud-identity, cloud-region and cloud-session-seconds empty, and sign in with aws-actions/configure-aws-credentials before the deploy step."
  partition="${BASH_REMATCH[1]}"
  [[ -n "${region}" ]] || die "On AWS, the cloud-identity input requires the cloud-region input. Set cloud-region too."
  [[ "${region}" =~ ${AWS_REGION_PATTERN} ]] \
    || die "The cloud-region input must be an AWS region, such as eu-west-1. It is '${region}'."
  case "${region}" in
    cn-* | *-iso*-* | eusc-*)
      die "The action cannot sign in to the region '${region}' itself. Leave cloud-identity, cloud-region and cloud-session-seconds empty, and sign in with aws-actions/configure-aws-credentials before the deploy step." ;;
    us-gov-*) [[ "${partition}" == aws-us-gov ]] || die "The role '${role}' is not in AWS GovCloud (US), but the region '${region}' is." ;;
    *) [[ "${partition}" == aws ]] || die "The role '${role}' is in AWS GovCloud (US), but the region '${region}' is not." ;;
  esac
  if [[ -n "${session_seconds}" ]]; then
    [[ "${session_seconds}" =~ ^[1-9][${DIGITS}]{2,4}$ \
      && "${session_seconds}" -ge "${AWS_MIN_SESSION_SECONDS}" && "${session_seconds}" -le "${AWS_MAX_SESSION_SECONDS}" ]] \
      || die "The cloud-session-seconds input must be a whole number from ${AWS_MIN_SESSION_SECONDS} to ${AWS_MAX_SESSION_SECONDS}. It is '${session_seconds}'."
  fi
  for name in "${AWS_OTHER_CREDENTIAL_ENV[@]}"; do
    [[ -z "${!name:-}" ]] \
      || die "The job already has AWS credentials (${name} is set), and the cloud-identity input is set too. Use one of them: remove the step that sets the credentials, or leave cloud-identity, cloud-region and cloud-session-seconds empty."
  done
  for name in AWS_REGION AWS_DEFAULT_REGION; do
    [[ -z "${!name:-}" || "${!name}" == "${region}" ]] \
      || die "The job sets ${name} to '${!name}', but the cloud-region input is '${region}'. Use one region."
  done
}

# Signs in to AWS as ROLE in REGION for SESSION_SECONDS, with a new identity
# token of the job, and sets CLOUD_SIGN_IN_PAIRS to the new credentials. Leaves
# CLOUD_SIGN_IN_PAIRS as it was, and returns non-zero with an error annotation,
# when the sign-in fails.
aws_sign_in() {
  local role="$1"
  local region="$2"
  local session_seconds="${3:-${AWS_DEFAULT_SESSION_SECONDS}}"
  local printed credentials=() value
  # Each step returns on failure explicitly: callers may run this where bash
  # ignores set -e.
  request_identity_token "${AWS_TOKEN_AUDIENCE}" "AWS" || return 1
  # -B: the helper writes no compiled files into the Python installation.
  printed="$(IDENTITY_TOKEN="${IDENTITY_TOKEN}" ROLE="${role}" REGION="${region}" SESSION_SECONDS="${session_seconds}" \
    SESSION_NAME="iltero-deploy-${GITHUB_RUN_ID:-0}-${GITHUB_RUN_ATTEMPT:-0}" \
    "$(tools_dir)/venv/bin/python" -I -B "${AWS_ADAPTER_DIRECTORY}/aws_sign_in.py")" || {
    IDENTITY_TOKEN=""
    echo "::error::The action could not sign in to AWS as '${role}'. The log says why. Check that the role's trust policy accepts the job's GitHub identity token, and that the role's maximum session duration is at least ${session_seconds} seconds."
    return 1
  }
  IDENTITY_TOKEN=""
  mapfile -t credentials <<< "${printed}"
  [[ "${#credentials[@]}" -eq 3 && -n "${credentials[0]}" && -n "${credentials[1]}" && -n "${credentials[2]}" ]] || {
    echo "::error::AWS returned credentials that the action cannot use."
    return 1
  }
  for value in "${credentials[@]}"; do
    echo "::add-mask::${value}"
  done
  # Read by lib/cloud-credentials.sh.
  # shellcheck disable=SC2034
  CLOUD_SIGN_IN_PAIRS=(
    AWS_ACCESS_KEY_ID="${credentials[0]}"
    AWS_SECRET_ACCESS_KEY="${credentials[1]}"
    AWS_SESSION_TOKEN="${credentials[2]}"
    AWS_REGION="${region}"
    AWS_DEFAULT_REGION="${region}"
  )
}
