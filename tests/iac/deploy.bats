#!/usr/bin/env bats
#
# Tests for scripts/iac/deploy.sh, the body of the `deploy` action.

load ../test_helper

setup() {
  make_runner
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary.md"
  export GITHUB_ENV="${BATS_TEST_TMPDIR}/github-env"
  export ACTIONS_ID_TOKEN_REQUEST_URL="https://token.example/?api-version=2.0"
  export ACTIONS_ID_TOKEN_REQUEST_TOKEN="request-token"
  export ACTIONS_RUNTIME_TOKEN="runtime-token"
  export TF_TOKEN_other_example="other-token"
  export AWS_ACCESS_KEY_ID="deploy-role-key"
  export TF_VAR_owner="platform-team"
  export TF_CLI_ARGS_plan="-refresh=false"
  export TERRAFORM_CONFIG="${BATS_TEST_TMPDIR}/terraformrc"
  export ILTERO_API_URL="https://api.example/v1"
  export REGISTRY_HOST=""
  export LINKED="true"
  export WRITE_REPORT="true"
  export STORE_RECORDS="false"
  : > "${GITHUB_STEP_SUMMARY}"
  DEPLOY="${REPO_ROOT}/scripts/iac/deploy.sh"
  TOOLS="${RUNNER_TEMP}/iltero-tools"
  MARKS="${BATS_TEST_TMPDIR}/marks"
  mkdir -p "${TOOLS}/bin" "${TOOLS}/venv/bin" "${MARKS}"

  # A stand-in for Terraform. It records each call, and its environment at
  # init and plan. A file under MARKS named fail-<command>-<unit> makes that
  # command fail for that unit; fail-refresh-<unit> fails only its readings,
  # and fail-second-<unit> only its second reading; fail-replan-<unit> fails
  # only its plan made again before pre-deploy; fail-state-<unit> fails
  # only the read of the state after the apply; apply-error-<unit> makes the
  # apply log an error, then fail. A plan writes its -out file, unless
  # no-saved-plan-<unit> exists. The step removes its work files when it
  # ends, so a plan keeps a copy of each variable file it gets as
  # given-<unit>-<file name>.
  # Each call adds a line to keys: the unit, the command and the AWS access key
  # it got. With unsaved-state-<unit>, the apply logs that it could not save
  # the state or release its lock, leaves errored.tfstate in the unit's folder
  # and fails with 4. With no-file-<unit> it leaves no file, and with
  # lock-released-<unit> it logs no failure to release the lock. The log starts
  # 1000 seconds after 1970 began, at 00:16:40, and ends one second later. With
  # apply-killed-<unit>, the apply logs only its start and fails with 137, and
  # with apply-cut-short-<unit> its last message is cut short. The first push of that
  # state fails when push-refused-<unit> exists, with that file's text as
  # Terraform's output, and every push when push-always-refused-<unit> does too.
  cat > "${TOOLS}/bin/terraform" << STUB
#!/bin/bash
unit="\$(basename "\${PWD}")"
echo "terraform \${unit} \$*" >> "${STUB_LOG}"
echo "\${unit} \$1 \${AWS_ACCESS_KEY_ID:-none}" >> "${BATS_TEST_TMPDIR}/keys"
if [[ "\$1 \$2" == "state push" ]]; then
  cp "\${!#}" "${BATS_TEST_TMPDIR}/pushed-\${unit}"
  stat -c %a "\${!#}" > "${BATS_TEST_TMPDIR}/pushed-mode-\${unit}"
  if [[ -e "${MARKS}/push-refused-\${unit}" ]]; then
    cat "${MARKS}/push-refused-\${unit}"
    [[ -e "${MARKS}/push-always-refused-\${unit}" ]] || rm "${MARKS}/push-refused-\${unit}"
    exit 1
  fi
  exit 0
fi
# Logs the error SUMMARY as Terraform does.
log_error() {
  echo "{\"@level\":\"error\",\"@message\":\"Error: \$1\",\"@module\":\"terraform.ui\",\"@timestamp\":\"1970-01-01T00:16:41.000000Z\",\"diagnostic\":{\"severity\":\"error\",\"summary\":\"\$1\",\"detail\":\"Access denied.\"},\"type\":\"diagnostic\"}"
}
if [[ "\$1" == apply ]]; then
  echo '{"@level":"info","@message":"Terraform 1.17.3","@module":"terraform.ui","@timestamp":"1970-01-01T00:16:40.000000Z","type":"version"}'
  [[ ! -e "${MARKS}/apply-killed-\${unit}" ]] || exit 137
  if [[ -e "${MARKS}/apply-cut-short-\${unit}" ]]; then
    log_error "creating bucket"
    printf '{"@level":"info","@message":"Emergency state dump","state":{"raw state of'
    exit 1
  fi
  if [[ -e "${MARKS}/unsaved-state-\${unit}" ]]; then
    log_error "Failed to persist state to backend"
    [[ -e "${MARKS}/lock-released-\${unit}" ]] || log_error "Error releasing the state lock"
    [[ -e "${MARKS}/no-file-\${unit}" ]] || echo "raw state of \${unit}" > errored.tfstate
    exit 4
  fi
  [[ ! -e "${MARKS}/fail-apply-\${unit}" ]] || log_error "creating bucket"
fi
# A fail mark may hold the exit code to fail with; an empty one fails with 1.
if [[ -e "${MARKS}/fail-\$1-\${unit}" ]]; then code="\$(cat "${MARKS}/fail-\$1-\${unit}")"; exit "\${code:-1}"; fi
[[ "\$*" != "show -json" || ! -e "${MARKS}/fail-state-\${unit}" ]] || exit 1
if [[ "\$1" == apply && -e "${MARKS}/apply-error-\${unit}" ]]; then
  log_error "creating bucket"
  exit 1
fi
[[ "\$*" != *-refresh-only* || ! -e "${MARKS}/fail-refresh-\${unit}" ]] || exit 1
[[ "\$*" != *reading-second.tfplan* || ! -e "${MARKS}/fail-second-\${unit}" ]] || exit 1
[[ "\$*" != *replan.tfplan* || ! -e "${MARKS}/fail-replan-\${unit}" ]] || exit 1
case "\$1" in
  init | plan)
    env | sort > "${BATS_TEST_TMPDIR}/terraform-env-\$1-\${unit}"; echo "terraform says \$1"
    for arg in "\$@"; do [[ "\${arg}" != -var-file=* ]] || cp "\${arg#-var-file=}" "${BATS_TEST_TMPDIR}/given-\${unit}-\${arg##*/}"; done
    [[ -e "${MARKS}/no-saved-plan-\${unit}" ]] || for arg in "\$@"; do [[ "\${arg}" != -out=* ]] || echo "saved plan of \${unit}" > "\${arg#-out=}"; done
    ;;
  apply) echo '{"@level":"info","@message":"Apply complete! Resources: 1 added."}'; echo "terraform warns on apply" >&2 ;;
  show) echo '{}'; echo "terraform warns on show" >&2 ;;
esac
STUB

  # A stand-in for the CLI. A file under MARKS named exit-<stage>-<unit> holds
  # the exit code of that stage for that unit, and exit-scanners the scanner
  # install's; exit-state-<unit> holds the state check's, and
  # exit-report-<unit> the report's. no-report-<unit> makes
  # the report exit 5 without writing, and no-markdown-<unit> makes it write
  # only the HTML page. Each stage writes the unit's record, which expects
  # post-verify when expects-post-verify-<unit> exists and is unreadable when
  # bad-record-<unit> does, and absent when no-record-<unit> does, or
  # no-record-<stage>-<unit> after that stage. The record
  # leaves pre-deploy out when no-pre-deploy-<unit> exists. scope-exit-<stage>
  # and scope-exit-<stage>-<unit> hold the exit code of `record scope`.
  # The report writes record-report.<format> into --out. A check keeps a copy
  # of each file it gets as given/<stage>-<unit>/<file name>, because the step
  # removes its work files when it ends. With stop-<stage>-<unit>, the check
  # sends TERM to the process ID in deploy-pid. With change-plan-<unit>, the plan stage
  # changes the saved plan it was given; with change-json-<unit>, it changes
  # the plan's JSON; with remove-plan-<unit>, it removes the saved plan.
  cat > "${TOOLS}/venv/bin/iltero" << 'STUB'
#!/bin/bash
echo "iltero $*" >> "${STUB_LOG}"
echo "$1 $2 ${3#--stage=} ${AWS_ACCESS_KEY_ID:-none}" >> "${BATS_TEST_TMPDIR}/cli-keys"
# Notes the signing keys file each call gets, and answers the fetch.
echo "$1 $2 ${ILTERO_SIGNING_KEYS_FILE-none}" >> "${BATS_TEST_TMPDIR}/keys-by-call"
if [[ "$1 $2" == "keys fetch" ]]; then
  echo "::warning::keys <fetched>"
  [[ ! -e "${MARKS}/exit-keys" ]] || exit "$(cat "${MARKS}/exit-keys")"
  [[ "$3" == --file && ! -e "$4" ]] || exit 2
  echo '{"kind": "SigningKeys"}' > "$4"
  exit 0
fi
if [[ "$1 $2" == "scanners install" ]]; then
  echo "scanners install ILTERO_CACHE_DIR=${ILTERO_CACHE_DIR}" >> "${STUB_LOG}"
  echo "Trivy <installed>"
  [[ ! -e "${MARKS}/exit-scanners" ]] || exit "$(cat "${MARKS}/exit-scanners")"
  exit 0
fi
if [[ "$1 $2" == "state check" ]]; then
  unit="$(basename "${3#--working-directory=}")"
  echo "state check data ${TF_DATA_DIR}" >> "${STUB_LOG}"
  echo "state <checked> for ${unit}"
  mark="${MARKS}/exit-state-${unit}"
  [[ -e "${mark}" ]] && exit "$(cat "${mark}")"
  exit 0
fi
if [[ "$1 $2" == "record verify" ]]; then
  # exit-verify-<unit> holds the exit code of every verify of the unit, and
  # exit-verify-<unit>-<n> the code of its n-th verify only.
  unit="${3##*/units/}"
  echo x >> "${MARKS}/verify-calls-${unit}"
  echo "record <verified> ${unit}"
  for mark in "${MARKS}/exit-verify-${unit}" "${MARKS}/exit-verify-${unit}-$(wc -l < "${MARKS}/verify-calls-${unit}")"; do
    [[ ! -e "${mark}" ]] || exit "$(cat "${mark}")"
  done
  exit 0
fi
if [[ "$1 $2 $4" == "record report --summary" ]]; then
  echo "### Summary of <${3##*/units/}>"
  exit 0
fi
if [[ "$1 $2" == "record report" ]]; then
  unit="$(basename "$3")" format="${4#--format=}" dir="${5#--out=}"
  [[ "${format}" == markdown ]] && extension=md || extension="${format}"
  [[ -e "${MARKS}/no-report-${unit}" ]] && exit 5
  [[ -e "${MARKS}/no-markdown-${unit}" && "${format}" == markdown ]] && exit 0
  echo "report <${format}> of ${unit}" > "${dir}/record-report.${extension}"
  echo "report written for ${unit}"
  mark="${MARKS}/exit-report-${unit}"
  [[ -e "${mark}" ]] && exit "$(cat "${mark}")"
  exit 0
fi
if [[ "$1 $2" == "record scope" ]]; then
  echo "::error::injected by the record"
  for mark in "${MARKS}/scope-exit-${4#--stage=}" "${MARKS}/scope-exit-${4#--stage=}-${3##*/}"; do
    [[ ! -e "${mark}" ]] || exit "$(cat "${mark}")"
  done
  [[ -f "$3/car.json" ]] || exit 5
  python3 -I -c 'import json, sys
try:
    stages = json.load(open(sys.argv[1]))["expected_stages"]
except Exception:
    sys.exit(9)
in_scope = sys.argv[2] in stages
print("The " + sys.argv[2] + " stage is " + ("in" if in_scope else "out of") + " scope.")
sys.exit(0 if in_scope else 3)' "$3/car.json" "${4#--stage=}"
  exit $?
fi
if [[ "$1 $2" == "units list" ]]; then
  cat "${UNITS_JSON}"
  exit 0
fi
if [[ "$1 $2" == "config show" ]]; then
  [[ -z "${CONFIG_EXIT:-}" ]] || exit "${CONFIG_EXIT}"
  echo "{\"linked\": ${LINKED}, \"stack_id\": null}"
  exit 0
fi
stage="" unit="" out="" saved_plan="" plan_json=""
for arg in "$@"; do
  case "${arg}" in
    --stage=*) stage="${arg#--stage=}" ;;
    --unit=*) unit="${arg#--unit=}" ;;
    --out=*) out="${arg#--out=}" ;;
    --saved-plan=*) saved_plan="${arg#--saved-plan=}" ;;
    --plan=*) plan_json="${arg#--plan=}" ;;
  esac
done
[[ "${stage}" != plan || ! -e "${MARKS}/change-plan-${unit}" ]] || echo "changed" >> "${saved_plan}"
[[ "${stage}" != plan || ! -e "${MARKS}/change-json-${unit}" ]] || echo "changed" >> "${plan_json}"
[[ "${stage}" != plan || ! -e "${MARKS}/remove-plan-${unit}" ]] || rm -f "${saved_plan}"
given="${BATS_TEST_TMPDIR}/given/${stage}-${unit}"
mkdir -p "${given}"
for arg in "$@"; do
  [[ "${arg}" != --*=* || ! -f "${arg#*=}" ]] || cp "${arg#*=}" "${given}/"
done
mkdir -p "${out}/units/${unit}"
expected='"plan", "pre_deploy", "post_deploy"'
[[ ! -e "${MARKS}/no-pre-deploy-${unit}" ]] || expected='"plan", "post_deploy"'
[[ ! -e "${MARKS}/expects-post-verify-${unit}" ]] || expected="${expected}, \"post_verify\""
echo "{\"expected_stages\": [${expected}]}" > "${out}/units/${unit}/car.json"
[[ ! -e "${MARKS}/bad-record-${unit}" ]] || echo "not a record" > "${out}/units/${unit}/car.json"
[[ ! -e "${MARKS}/no-record-${unit}" ]] || rm -f "${out}/units/${unit}/car.json"
[[ ! -e "${MARKS}/no-record-${stage}-${unit}" ]] || rm -f "${out}/units/${unit}/car.json"
echo "${stage} <checked> for ${unit}"
# A post-deploy check given --state-unreadable exits 6, unless the test
# marks it as passing.
[[ " $* " != *" --state-unreadable "* || -e "${MARKS}/state-unreadable-passes" ]] || exit 6
[[ ! -e "${MARKS}/stop-${stage}-${unit}" ]] || { kill -TERM "$(cat "${MARKS}/deploy-pid")"; sleep 5; }
mark="${MARKS}/exit-${stage}-${unit}"
[[ -e "${mark}" ]] && exit "$(cat "${mark}")"
exit 0
STUB

  # The CLI's Python. The identity-token request is answered with a fake
  # token naming its audience. The n-th sign-in to AWS returns the credentials
  # key-n, secret-n and session-n, or fails when fail-sign-in-<n> exists.
  # Anything else runs the real interpreter.
  cat > "${TOOLS}/venv/bin/python" << 'STUB'
#!/bin/bash
if [[ "$1" == "-I" && "$2" == "-c" && "$3" == *ACTIONS_ID_TOKEN_REQUEST_URL* ]]; then
  [[ -z "${MINT_FAILS:-}" ]] || exit 1
  echo "audience ${AUDIENCE}" >> "${STUB_LOG}"
  echo "id-token-for-${AUDIENCE}"
  exit 0
fi
if [[ "$*" == *aws_sign_in.py ]]; then
  echo x >> "${MARKS}/sign-ins"
  number="$(wc -l < "${MARKS}/sign-ins")"
  echo "sign-in ${ROLE} ${REGION} ${SESSION_SECONDS} ${SESSION_NAME} ${IDENTITY_TOKEN}" >> "${STUB_LOG}"
  [[ ! -e "${MARKS}/fail-sign-in-${number}" ]] || { echo "AWS refused the sign-in: AccessDenied (request ID r-1)." >&2; exit 1; }
  printf '%s\n' "key-${number}" "secret-${number}" "session-${number}"
  exit 0
fi
exec python3 "$@"
STUB
  chmod +x "${TOOLS}/bin/terraform" "${TOOLS}/venv/bin/iltero" "${TOOLS}/venv/bin/python"
  # The Python installation the virtual environment runs on.
  mkdir -p "${BATS_TEST_TMPDIR}/python/bin"
  echo "home = ${BATS_TEST_TMPDIR}/python/bin" > "${TOOLS}/venv/pyvenv.cfg"
  # The stub's variables expand when it runs, not here.
  # shellcheck disable=SC2016
  stub sleep 'echo "sleep $*" >> "${STUB_LOG}"'
  # A clock that moves on one second at each call, so the deploy never needs
  # to wait before it plans a unit again.
  # shellcheck disable=SC2016
  stub date 'count="$(cat "${MARKS}/clock" 2>/dev/null || echo 1000)"; echo $((count + 1)) > "${MARKS}/clock"; echo "${count}"'
  export MARKS

  STACK="${BATS_TEST_TMPDIR}/stack"
  mkdir -p "${STACK}/units/network" "${STACK}/units/compute"
  touch "${STACK}/units/network/main.tf" "${STACK}/units/compute/main.tf"
  cd "${STACK}" || return
  # The name the actions give this stack's work folder.
  STACK_FOLDER="$(stack_folder_name)"
  export UNITS_JSON="${BATS_TEST_TMPDIR}/units.json"
  cat > "${UNITS_JSON}" << 'JSON'
[
  {"name": "network", "depends_on": [], "working_directory": "units/network"},
  {"name": "compute", "depends_on": ["network"], "working_directory": "units/compute"}
]
JSON
}

deploy() {
  run "${DEPLOY}" run production
}

# --- check -------------------------------------------------------------------

@test "check refuses pull request, pull_request_target and workflow_run events" {
  local event
  for event in pull_request pull_request_target workflow_run; do
    GITHUB_EVENT_NAME="${event}" run "${DEPLOY}" check
    [ "${status}" -eq 1 ]
  done
}

@test "check refuses every event other than push, workflow_dispatch and schedule" {
  local event
  for event in issue_comment merge_group repository_dispatch; do
    GITHUB_EVENT_NAME="${event}" run "${DEPLOY}" check
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"runs only on push, workflow_dispatch and schedule events"* ]]
  done
  for event in push workflow_dispatch schedule; do
    GITHUB_EVENT_NAME="${event}" run "${DEPLOY}" check
    [ "${status}" -eq 0 ]
  done
}

@test "deploy refuses a tool it has no adapter for, and any path in the tool's name" {
  local tool
  for tool in pulumi ../../x terraform/../x "" /tmp; do
    TOOL="${tool}" run "${DEPLOY}" check
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"The tool input must be one of: terraform. It is '${tool}'."* ]]
  done
}

@test "the post-verify readings run with workflow commands paused" {
  touch "${MARKS}/expects-post-verify-network"
  deploy
  [ "${status}" -eq 0 ]
  [ "$(grep -c -- "-refresh-only" "${STUB_LOG}")" -eq 2 ]
  commands_paused_around "terraform says plan"
}

@test "check requires the CLI" {
  run "${DEPLOY}" check
  [ "${status}" -eq 0 ]
  rm "${TOOLS}/venv/bin/iltero"
  run "${DEPLOY}" check
  [ "${status}" -eq 1 ]
}

# --- linked or local ---------------------------------------------------------

@test "a linked project needs id-token: write" {
  ACTIONS_ID_TOKEN_REQUEST_TOKEN="" deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"id-token: write"* ]]
  ! grep -q "^terraform" "${STUB_LOG}" || false
}

@test "an unreadable config report stops the deploy before Terraform runs" {
  LINKED='"yes"' deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The action could not read the CLI's answer about whether this project is linked to Iltero."* ]]
  ! grep -q "^terraform" "${STUB_LOG}" || false
}

@test "an environment that cannot name a directory or a file is refused before anything runs" {
  local name
  for name in ../production . .. a/b 'prod*' 'prod uction' 'prod?'; do
    run "${DEPLOY}" run "${name}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"is not valid, because the action uses it in folder and file names."* ]]
  done
  ! grep -q "^terraform" "${STUB_LOG}" || false
  [ ! -e "${RUNNER_TEMP}/iltero-deploy" ]
}

@test "run takes only the environment" {
  run "${DEPLOY}" run
  [ "${status}" -eq 1 ]
  run "${DEPLOY}" run production extra
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Usage: iac/deploy.sh run ENVIRONMENT"* ]]
}

@test "a local deploy whose record requires the pre-deploy stage fails before the apply" {
  LINKED=false deploy
  [ "${status}" -eq 1 ]
  grep -q "| network | passed | required, but the project is not linked to Iltero | not run | not run |" "${GITHUB_STEP_SUMMARY}"
  grep -qx "### Summary of <network>" "${GITHUB_STEP_SUMMARY}"
  [[ "${output}" == *"::error::The record of unit 'network' requires the pre-deploy stage, which only a project linked to Iltero can run."* ]]
  [[ "${output}" != *"out_of_scope"* ]]
  ! grep -q -- "iac check --stage=pre_deploy" "${STUB_LOG}" || false
  ! grep -q "terraform network apply" "${STUB_LOG}" || false
}

@test "a project without a platform section cannot use the Iltero registry" {
  LINKED=false REGISTRY_HOST="registry.example.io" deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"module registry"* ]]
}

@test "a project without a platform section deploys locally: no run, no upload, no pre-deploy, no identity token" {
  unset ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN
  touch "${MARKS}/no-pre-deploy-network" "${MARKS}/no-pre-deploy-compute"
  LINKED=false deploy
  [ "${status}" -eq 0 ]
  ! grep -qE -- "--run-id|--run-settings-digest|--upload|iac check --stage=pre_deploy" "${STUB_LOG}" || false
  grep -q "iltero iac check --stage=plan .*--unit=network --out=${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/out --environment=production$" "${STUB_LOG}"
  grep -q "iltero iac check --stage=post_deploy .*--unit=network --out=${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/out --environment=production$" "${STUB_LOG}"
  grep -q "terraform network apply" "${STUB_LOG}"
  grep -q "| network | passed | not required | applied | passed |" "${GITHUB_STEP_SUMMARY}"
}

@test "a config the CLI cannot report never falls back to a local deploy" {
  CONFIG_EXIT=2 deploy
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"The CLI could not read the project's .iltero/config.yml. The CLI's output in the log says why."* ]]
  [ "$(grep -v '^iltero config show' "${STUB_LOG}")" = "" ]
}

@test "the deploy stops with the CLI's own code when the CLI finds no valid config" {
  CONFIG_EXIT=4 deploy
  [ "${status}" -eq 4 ]
  [[ "${output}" == *"could not read the project's .iltero/config.yml"* ]]
  [ "$(grep -v '^iltero config show' "${STUB_LOG}")" = "" ]
}

# --- units -------------------------------------------------------------------

@test "units are deployed in the order the CLI prints, from the directory it prints" {
  deploy
  [ "${status}" -eq 0 ]
  grep -q "iltero units list --format=json" "${STUB_LOG}"
  [ "$(grep -o 'terraform [a-z]* init' "${STUB_LOG}" | cut -d' ' -f2 | tr '\n' ' ')" = "network compute " ]
}

@test "a unit list whose directory holds a tab or a line break stops before anything runs" {
  local listing
  for listing in \
    '[{"name": "network", "working_directory": "units/network\tcompute"}]' \
    '[{"name": "network", "working_directory": "units/network\ncompute\tunits/compute"}]'; do
    echo "${listing}" > "${UNITS_JSON}"
    : > "${STUB_LOG}"
    deploy
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"The action could not read the CLI's unit list."* ]]
    ! grep -q "^terraform" "${STUB_LOG}" || false
  done
}

@test "a unit list with a name that cannot name a directory, an escaping directory or a missing directory stops before anything runs" {
  local listing
  for listing in \
    '[{"name": "net/work", "working_directory": "units/network"}]' \
    '[{"name": "network", "working_directory": "../elsewhere"}]' \
    '[{"name": "network", "working_directory": "/etc"}]' \
    '[{"name": "network", "working_directory": "units/missing"}]' \
    '{"name": "network"}'; do
    echo "${listing}" > "${UNITS_JSON}"
    : > "${STUB_LOG}"
    deploy
    [ "${status}" -eq 1 ]
    ! grep -q "^terraform" "${STUB_LOG}" || false
  done
}

@test "the deploy stops before anything runs when the CLI cannot list the units" {
  rm "${UNITS_JSON}"
  deploy
  [ "${status}" -eq 1 ]
  ! grep -q "^terraform" "${STUB_LOG}" || false
}

# --- one unit, in order --------------------------------------------------------

@test "each unit is initialized, state checked, planned, checked, planned again, pre-deploy checked, applied and post-deploy checked, in that order" {
  echo '[{"name": "network", "working_directory": "units/network"}]' > "${UNITS_JSON}"
  deploy
  [ "${status}" -eq 0 ]
  run bash -c "grep -oE '^(terraform network [a-z]+|iltero iac check --stage=[a-z_]+|iltero state check)' '${STUB_LOG}' | tr '\n' ','"
  [ "${output}" = "terraform network init,iltero state check,terraform network plan,terraform network show,iltero iac check --stage=plan,terraform network plan,terraform network show,iltero iac check --stage=pre_deploy,terraform network apply,terraform network show,iltero iac check --stage=post_deploy," ]
}

@test "every stage in a linked project names the environment, joins the run and uploads" {
  deploy
  local work="${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/units/network"
  local run_args="--unit=network --out=${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/out --environment=production --upload"
  grep -qx "iltero iac check --stage=plan --plan=${work}/plan.json --saved-plan=${work}/tfplan ${run_args}" "${STUB_LOG}"
  grep -qx "iltero iac check --stage=pre_deploy --plan=${work}/plan.json --saved-plan=${work}/tfplan --replan=${work}/replan.json ${run_args}" "${STUB_LOG}"
  grep -qx "iltero iac check --stage=post_deploy --plan=${work}/plan.json --saved-plan=${work}/tfplan --apply-log=${work}/apply.ndjson --state=${work}/state.json ${run_args}" "${STUB_LOG}"
}

@test "with store-records true, every stage keeps its record in the run's artifact store" {
  touch "${MARKS}/expects-post-verify-network"
  STORE_RECORDS=true deploy
  [ "${status}" -eq 0 ]
  grep -q "^iltero iac check --stage=post_verify " "${STUB_LOG}"
  [ "$(grep -c "^iltero iac check " "${STUB_LOG}")" -eq "$(grep -c "^iltero iac check --stage=.* --upload --store$" "${STUB_LOG}")" ]
}

@test "in a project without a platform section, store-records is passed on for the CLI to refuse" {
  LINKED=false STORE_RECORDS=true deploy
  grep -q "^iltero iac check --stage=plan .*--environment=production --store$" "${STUB_LOG}"
}

@test "a store-records value other than true or false is refused" {
  STORE_RECORDS=yes deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The store-records input must be true or false. It is 'yes'."* ]]
}

@test "the apply uses the saved plan and its output is kept unchanged for the CLI" {
  deploy
  local work="${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/units/network"
  grep -q "terraform network apply -input=false -json -lock-timeout=5m ${work}/tfplan" "${STUB_LOG}"
  [ "$(cat "${BATS_TEST_TMPDIR}/given/post_deploy-network/apply.ndjson")" = "$(printf '%s\n' \
    '{"@level":"info","@message":"Terraform 1.17.3","@module":"terraform.ui","@timestamp":"1970-01-01T00:16:40.000000Z","type":"version"}' \
    '{"@level":"info","@message":"Apply complete! Resources: 1 added."}')" ]
}

@test "the apply's messages are shown in the log" {
  deploy
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Apply complete! Resources: 1 added."* ]]
}

@test "a failed apply's error and its detail are shown in the log" {
  touch "${MARKS}/apply-error-network"
  deploy
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"Error: creating bucket"* ]]
  [[ "${output}" == *"Access denied."* ]]
}

@test "init, plan and apply wait a set time for another run's lock on the state" {
  deploy
  grep -q "terraform network init .*-lock-timeout=5m" "${STUB_LOG}"
  grep -q "terraform network plan -input=false -no-color -lock-timeout=5m -out=" "${STUB_LOG}"
  grep -q "terraform network apply .*-lock-timeout=5m" "${STUB_LOG}"
}

@test "init uses the lock file as committed and the unit's backend settings for the environment" {
  mkdir -p units/network/config/backend && touch units/network/config/backend/production.hcl
  deploy
  grep -q "terraform network init -input=false -no-color -lockfile=readonly -lock-timeout=5m -backend-config=${STACK}/units/network/config/backend/production.hcl" "${STUB_LOG}"
}

@test "plan uses the unit's variables for the environment and sets the remote-state switch to true from a file, last" {
  mkdir -p units/compute/config && touch units/compute/config/production.tfvars.json
  echo 'variable "enable_remote_state_dependencies" { type = bool }' > units/compute/variables.tf
  deploy
  local switch="${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/units/compute/with-upstream.tfvars"
  grep -q "terraform compute plan .* -var-file=${STACK}/units/compute/config/production.tfvars.json -var-file=${switch}$" "${STUB_LOG}"
  [ "$(cat "${BATS_TEST_TMPDIR}/given-compute-with-upstream.tfvars")" = "enable_remote_state_dependencies = true" ]
  ! grep -q "terraform network plan .*with-upstream" "${STUB_LOG}" || false
}

@test "a unit with settings for other environments but not this one stops the deploy before Terraform runs" {
  mkdir -p units/network/config/backend && touch units/network/config/backend/staging.hcl
  deploy
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"Add the file units/network/config/backend/production.hcl."* ]]
  [[ "${output}" == *"::error::Unit 'network' was not applied in this deploy, because it is not set up for environment 'production'. The log says why."* ]]
  grep -q "| network | not set up for this environment | not run |" "${GITHUB_STEP_SUMMARY}"
  ! grep -q "terraform network" "${STUB_LOG}" || false
}

@test "a unit with variables for other environments but not this one stops the deploy before Terraform runs" {
  mkdir -p units/network/config && touch units/network/config/staging.tfvars.json
  REGISTRY_HOST="registry.iltero-test.io" deploy
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"Add the file units/network/config/production.tfvars.json."* ]]
  ! grep -q "^audience " "${STUB_LOG}" || false
  ! grep -q "terraform network" "${STUB_LOG}" || false
}

@test "a job that sets TF_WORKSPACE stops the deploy before Terraform runs" {
  TF_WORKSPACE=production deploy
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"The job sets TF_WORKSPACE"* ]]
  ! grep -q "^terraform " "${STUB_LOG}" || false
}

@test "settings outside the unit's config folder are not used" {
  mkdir -p config/backend units/network/config
  touch config/backend/production.hcl config/production.tfvars config/production.tfvars.json units/network/config/production.tfvars
  deploy
  ! grep -q -- "-backend-config" "${STUB_LOG}" || false
  ! grep -q -- "-var-file=${STACK}/" "${STUB_LOG}" || false
}

# --- what Terraform can reach ------------------------------------------------

@test "Terraform gets only PATH, HOME, its own settings, cloud credentials and TF_VAR_ values" {
  deploy
  local env_file
  for env_file in "${BATS_TEST_TMPDIR}"/terraform-env-*; do
    grep -qx "AWS_ACCESS_KEY_ID=deploy-role-key" "${env_file}"
    grep -qx "TF_VAR_owner=platform-team" "${env_file}"
    ! grep -vE '^(PATH|HOME|PWD|SHLVL|_|OLDPWD|TF_IN_AUTOMATION|TF_INPUT|TF_DATA_DIR|TF_CLI_CONFIG_FILE|TF_PLUGIN_CACHE_DIR|CHECKPOINT_DISABLE|AWS_ACCESS_KEY_ID|TF_VAR_owner)=' "${env_file}" || false
  done
}

@test "Terraform gets AWS's settings files and certificate bundle when the job names them" {
  AWS_CONFIG_FILE="/etc/aws/config" AWS_SHARED_CREDENTIALS_FILE="/etc/aws/credentials" \
    AWS_CA_BUNDLE="/etc/ssl/aws.pem" deploy
  [ "${status}" -eq 0 ]
  local env_file="${BATS_TEST_TMPDIR}/terraform-env-plan-network"
  grep -qx "AWS_CONFIG_FILE=/etc/aws/config" "${env_file}"
  grep -qx "AWS_SHARED_CREDENTIALS_FILE=/etc/aws/credentials" "${env_file}"
  grep -qx "AWS_CA_BUNDLE=/etc/ssl/aws.pem" "${env_file}"
}

@test "a line of Terraform's or the CLI's output cannot act as a workflow command" {
  deploy
  [ "${status}" -eq 0 ]
  commands_paused_around "plan <checked> for network"
  commands_paused_around "terraform says plan"
  commands_paused_around "terraform warns on apply"
  commands_paused_around "terraform warns on show"
}

@test "the registry token reaches only init, for the registry host's origin, and is masked" {
  REGISTRY_HOST="registry.iltero-test.io" deploy
  [ "${status}" -eq 0 ]
  grep -qx "audience https://registry.iltero-test.io" "${STUB_LOG}"
  grep -qx "TF_TOKEN_registry_iltero__test_io=id-token-for-https://registry.iltero-test.io" "${BATS_TEST_TMPDIR}/terraform-env-init-network"
  ! grep -q "^TF_TOKEN_registry" "${BATS_TEST_TMPDIR}/terraform-env-plan-network" || false
  [[ "${output}" == *"::add-mask::id-token-for-https://registry.iltero-test.io"* ]]
  [ "$(grep -c '^audience' "${STUB_LOG}")" -eq 2 ]
  ! grep -rq "id-token-for" "${GITHUB_ENV}" "${GITHUB_OUTPUT}" "${RUNNER_TEMP}/iltero-deploy" 2> /dev/null || false
}

@test "no registry token is made when no registry host is given" {
  deploy
  ! grep -q "^audience" "${STUB_LOG}" || false
}

@test "a registry token needs no ILTERO_API_URL" {
  unset ILTERO_API_URL
  REGISTRY_HOST="registry.iltero-test.io" deploy
  [ "${status}" -eq 0 ]
  grep -qx "audience https://registry.iltero-test.io" "${STUB_LOG}"
}

# --- failures ----------------------------------------------------------------

@test "a saved plan that changed after its check is not applied" {
  touch "${MARKS}/change-plan-network"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The saved plan of unit 'network' changed after it was checked, so the unit was not applied in this deploy."* ]]
  ! grep -q "terraform network apply" "${STUB_LOG}" || false
  grep -q "| network | passed | passed | plan changed | not run |" "${GITHUB_STEP_SUMMARY}"
}

@test "a plan whose JSON changed after its check is not applied" {
  touch "${MARKS}/change-json-network"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The saved plan of unit 'network' changed after it was checked, so the unit was not applied in this deploy."* ]]
  ! grep -q "terraform network apply" "${STUB_LOG}" || false
  grep -q "| network | passed | passed | plan changed | not run |" "${GITHUB_STEP_SUMMARY}"
}

@test "a saved plan that cannot be read stops the unit before its check" {
  touch "${MARKS}/no-saved-plan-network"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The saved plan of unit 'network' could not be read, so the unit was not applied in this deploy."* ]]
  ! grep -q "stage=plan" "${STUB_LOG}" || false
  grep -q "| network | plan unreadable | not run | not run | not run |" "${GITHUB_STEP_SUMMARY}"
}

@test "a saved plan that cannot be read after its check is not applied" {
  touch "${MARKS}/remove-plan-network"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The saved plan of unit 'network' could not be read, so the unit was not applied in this deploy."* ]]
  ! grep -q "terraform network apply" "${STUB_LOG}" || false
  grep -q "| network | passed | passed | plan unreadable | not run |" "${GITHUB_STEP_SUMMARY}"
}

@test "Python files in the stack do not replace the modules the action imports" {
  echo 'raise SystemExit("stack module ran")' > "${STACK}/json.py"
  echo 'raise SystemExit("stack module ran")' > "${STACK}/hashlib.py"
  deploy
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"stack module ran"* ]]
}

@test "a stack with no unit stops the deploy" {
  echo '[]' > "${UNITS_JSON}"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The CLI lists no units in this stack, so the action has nothing to do."* ]]
}

@test "two units with one name stop the deploy before any unit runs" {
  echo '[{"name": "network", "working_directory": "units/network"}, {"name": "network", "working_directory": "units/compute"}]' > "${UNITS_JSON}"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Two units are named 'network'. Give each unit its own name."* ]]
  ! grep -q "^terraform " "${STUB_LOG}" || false
}

@test "an environment of more than one line is refused" {
  run "${DEPLOY}" run $'production\n# heading'
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The environment input must be one line, with no tab or other control character."* ]]
}

@test "Terraform's error output is shown with workflow commands paused, on the same stream" {
  run bash -c "'${DEPLOY}' run production 2> /dev/null"
  [ "${status}" -eq 0 ]
  commands_paused_around "terraform warns on apply"
  commands_paused_around "terraform warns on show"
}

@test "a failed plan check stops the deploy with the CLI's exit code" {
  echo 1 > "${MARKS}/exit-plan-network"
  deploy
  [ "${status}" -eq 1 ]
  ! grep -q "stage=pre_deploy" "${STUB_LOG}" || false
  ! grep -q "terraform network apply" "${STUB_LOG}" || false
  ! grep -q "terraform compute" "${STUB_LOG}" || false
  grep -q "| network | did not pass | not run | not run | not run |" "${GITHUB_STEP_SUMMARY}"
}

@test "before the pre-deploy check, each unit is planned again into its own file, with the saved plan's input variables, and only the saved plan is applied" {
  echo '[{"name": "network", "working_directory": "units/network"}]' > "${UNITS_JSON}"
  deploy
  [ "${status}" -eq 0 ]
  local work="${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/units/network"
  local plans
  plans="$(grep "^terraform network plan " "${STUB_LOG}")"
  [ "$(echo "${plans}" | wc -l)" -eq 2 ]
  [ "$(echo "${plans}" | head -1 | sed "s| -out=[^ ]*||")" == "$(echo "${plans}" | tail -1 | sed "s| -out=[^ ]*||")" ]
  echo "${plans}" | tail -1 | grep -q -- " -out=${work}/replan.tfplan"
  grep -qx "terraform network show -json ${work}/replan.tfplan" "${STUB_LOG}"
  [ -f "${BATS_TEST_TMPDIR}/given/pre_deploy-network/replan.json" ]
  grep -qx "terraform network apply -input=false -json -lock-timeout=5m ${work}/tfplan" "${STUB_LOG}"
}

@test "when the first plan finished in the current second, the deploy waits a second before it plans again" {
  echo '[{"name": "network", "working_directory": "units/network"}]' > "${UNITS_JSON}"
  stub date 'echo 1000'
  deploy
  [ "${status}" -eq 0 ]
  run bash -c "grep -oE '^(terraform network (plan|show)|sleep [0-9]+|iltero iac check --stage=(plan|pre_deploy))' '${STUB_LOG}' | tr '\n' ','"
  [ "${output}" = "terraform network plan,terraform network show,iltero iac check --stage=plan,sleep 1,terraform network plan,terraform network show,iltero iac check --stage=pre_deploy,terraform network show," ]
}

@test "when the clock has moved on since the first plan finished, the deploy plans again without waiting" {
  echo '[{"name": "network", "working_directory": "units/network"}]' > "${UNITS_JSON}"
  deploy
  [ "${status}" -eq 0 ]
  ! grep -q "^sleep" "${STUB_LOG}" || false
  [ "$(grep -c "^terraform network plan " "${STUB_LOG}")" -eq 2 ]
}

@test "a unit that cannot be planned again stops before the pre-deploy check and the apply" {
  touch "${MARKS}/fail-replan-network"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Terraform could not plan unit 'network' again before the pre-deploy check, so the unit was not applied in this deploy. The log says why."* ]]
  ! grep -q -- "iac check --stage=pre_deploy" "${STUB_LOG}" || false
  ! grep -q "terraform network apply" "${STUB_LOG}" || false
  ! grep -q "terraform compute" "${STUB_LOG}" || false
  grep -q "| network | passed | Terraform failed | not run | not run |" "${GITHUB_STEP_SUMMARY}"
}

@test "a unit whose record leaves pre-deploy out, or a local deploy, does not plan again" {
  touch "${MARKS}/no-pre-deploy-network" "${MARKS}/no-pre-deploy-compute"
  deploy
  [ "${status}" -eq 0 ]
  ! grep -q "replan" "${STUB_LOG}" || false
  : > "${STUB_LOG}"
  LINKED=false deploy
  [ "${status}" -eq 0 ]
  ! grep -q "replan" "${STUB_LOG}" || false
}

@test "a failed pre-deploy check stops the deploy before the apply" {
  echo 3 > "${MARKS}/exit-pre_deploy-network"
  deploy
  [ "${status}" -eq 3 ]
  ! grep -q "terraform network apply" "${STUB_LOG}" || false
  grep -q "| network | passed | did not pass | not run | not run |" "${GITHUB_STEP_SUMMARY}"
}

@test "in a linked project, a unit whose record leaves pre-deploy out runs no pre-deploy check and is applied" {
  touch "${MARKS}/no-pre-deploy-network"
  deploy
  [ "${status}" -eq 0 ]
  grep -q "^iltero record scope [^ ]*/network --stage=pre_deploy$" "${STUB_LOG}"
  ! grep -q -- "iac check --stage=pre_deploy .*--unit=network " "${STUB_LOG}" || false
  grep -q -- "iac check --stage=pre_deploy .*--unit=compute " "${STUB_LOG}"
  grep -q "terraform network apply" "${STUB_LOG}"
  grep -q "| network | passed | not required | applied | passed |" "${GITHUB_STEP_SUMMARY}"
  grep -q "| compute | passed | passed | applied | passed |" "${GITHUB_STEP_SUMMARY}"
}

@test "in a linked project, the unit stops before the apply when the CLI cannot say whether its record requires pre-deploy" {
  echo 9 > "${MARKS}/scope-exit-pre_deploy-network"
  deploy
  [ "${status}" -eq 9 ]
  ! grep -q "terraform compute" "${STUB_LOG}" || false
  ! grep -q -- "iac check --stage=pre_deploy" "${STUB_LOG}" || false
  ! grep -q "terraform network apply" "${STUB_LOG}" || false
  grep -q "| network | passed | record does not verify | not run | not run |" "${GITHUB_STEP_SUMMARY}"
}

@test "in a linked project, any answer other than in or out of scope stops the unit before the apply with the CLI's code" {
  echo 5 > "${MARKS}/scope-exit-pre_deploy-network"
  deploy
  [ "${status}" -eq 5 ]
  ! grep -q "terraform compute" "${STUB_LOG}" || false
  ! grep -q -- "iac check --stage=pre_deploy" "${STUB_LOG}" || false
  ! grep -q "terraform network apply" "${STUB_LOG}" || false
  grep -q "| network | passed | record could not be verified | not run | not run |" "${GITHUB_STEP_SUMMARY}"
}

@test "a failed apply is still checked after, and fails with the apply's code" {
  touch "${MARKS}/fail-apply-network"
  deploy
  [ "${status}" -eq 1 ]
  grep -q "stage=post_deploy" "${STUB_LOG}"
  ! grep -q "terraform compute" "${STUB_LOG}" || false
  grep -q "| network | passed | passed | apply failed | passed |" "${GITHUB_STEP_SUMMARY}"
}

@test "a failed post-deploy check fails with the CLI's exit code and stops later units" {
  echo 9 > "${MARKS}/exit-post_deploy-network"
  deploy
  [ "${status}" -eq 9 ]
  ! grep -q "terraform compute" "${STUB_LOG}" || false
}

@test "an apply whose state cannot be read is still recorded, and the unit fails with the CLI's code" {
  touch "${MARKS}/fail-state-network"
  deploy
  [ "${status}" -eq 6 ]
  [[ "${output}" == *"Terraform could not read the state of unit 'network' after the apply. Any change the apply made stays in place. The post-deploy check runs without the state."* ]]
  grep -q "iltero iac check --stage=post_deploy .*--apply-log=.*/apply.ndjson --state-unreadable --unit=network" "${STUB_LOG}"
  ! grep -q "iac check --stage=post_deploy .*--state=" "${STUB_LOG}" || false
  grep -qx "| network | passed | passed | applied | did not pass (no state file) | not required | verifies |" "${GITHUB_STEP_SUMMARY}"
  ! grep -q "terraform compute" "${STUB_LOG}" || false
}

@test "a passed post-deploy check whose state could not be read says so" {
  touch "${MARKS}/fail-state-network" "${MARKS}/state-unreadable-passes"
  deploy
  [ "${status}" -eq 0 ]
  grep -qx "| network | passed | passed | applied | passed (no state file) | not required | verifies |" "${GITHUB_STEP_SUMMARY}"
}

@test "a unit whose record requires post-verify but whose state could not be read fails the step and is not read back" {
  touch "${MARKS}/fail-state-network" "${MARKS}/state-unreadable-passes" "${MARKS}/expects-post-verify-network"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::The post-verify stage did not run for unit 'network', because the action had no state to check after the apply. The unit's record requires this stage, so the deploy fails. Any change the apply made stays in place."* ]]
  grep -qx "| network | passed | passed | applied | passed (no state file) | not run: state unreadable | verifies |" "${GITHUB_STEP_SUMMARY}"
  ! grep -q "terraform network plan .*-refresh-only" "${STUB_LOG}" || false
  ! grep -q "iac check --stage=post_verify .*--unit=network" "${STUB_LOG}" || false
}

@test "an apply that failed and whose state cannot be read fails with the apply's code" {
  touch "${MARKS}/fail-state-network"
  echo 4 > "${MARKS}/fail-apply-network"
  deploy
  [ "${status}" -eq 4 ]
  grep -qx "| network | passed | passed | apply failed | did not pass (no state file) | not required | verifies |" "${GITHUB_STEP_SUMMARY}"
}

@test "the CLI is asked whether a record expects post-verify, and its answer is kept and shown paused" {
  touch "${MARKS}/expects-post-verify-network"
  deploy
  [ "${status}" -eq 0 ]
  grep -q "^iltero record scope ${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/out/units/network --stage=post_verify$" "${STUB_LOG}"
  commands_paused_around "The post_verify stage is in scope."
  commands_paused_around "::error::injected by the record"
}

@test "the summary lists the units after a failed unit as not run" {
  echo 9 > "${MARKS}/exit-post_deploy-network"
  deploy
  grep -qx "| compute | not run | not run | not run | not run | not run | none |" "${GITHUB_STEP_SUMMARY}"
}

@test "a unit whose post-deploy check failed with the state file is still verified, and the deploy's code decides" {
  touch "${MARKS}/expects-post-verify-network" "${MARKS}/expects-post-verify-compute"
  echo 9 > "${MARKS}/exit-post_deploy-compute"
  deploy
  [ "${status}" -eq 9 ]
  grep -q "iac check --stage=post_verify .*--unit=network" "${STUB_LOG}"
  grep -q "iac check --stage=post_verify .*--unit=compute" "${STUB_LOG}"
  grep -qx "| network | passed | passed | applied | passed | passed | verifies |" "${GITHUB_STEP_SUMMARY}"
  grep -qx "| compute | passed | passed | applied | did not pass | passed | verifies |" "${GITHUB_STEP_SUMMARY}"
}

@test "a registry token that cannot be minted stops the unit, and the summary is still written" {
  MINT_FAILS=1 REGISTRY_HOST="registry.iltero-test.io" deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The action could not get the job's GitHub identity token for the registry. The log says why."* ]]
  grep -qx "| network | could not get registry token | not run | not run | not run | not run | none |" "${GITHUB_STEP_SUMMARY}"
  grep -qx "| compute | not run | not run | not run | not run | not run | none |" "${GITHUB_STEP_SUMMARY}"
  ! grep -q "^terraform " "${STUB_LOG}" || false
}

@test "a failed Terraform plan stops the deploy before any check" {
  touch "${MARKS}/fail-plan-compute"
  deploy
  [ "${status}" -eq 1 ]
  ! grep -q "unit=compute" "${STUB_LOG}" || false
  grep -q "| compute | Terraform failed | not run | not run | not run |" "${GITHUB_STEP_SUMMARY}"
}

@test "the state check reads each unit's directory with the data directory Terraform used" {
  deploy
  [ "${status}" -eq 0 ]
  local unit data
  for unit in network compute; do
    grep -q "^iltero state check --working-directory=units/${unit}$" "${STUB_LOG}"
    data="$(grep "^TF_DATA_DIR=" "${BATS_TEST_TMPDIR}/terraform-env-init-${unit}")"
    grep -qxF "state check data ${data#TF_DATA_DIR=}" "${STUB_LOG}"
  done
  commands_paused_around "state <checked> for network"
}

@test "a unit that keeps its state in its working directory stops the deploy before its plan and later units" {
  echo 5 > "${MARKS}/exit-state-network"
  deploy
  [ "${status}" -eq 5 ]
  ! grep -q "unit=network" "${STUB_LOG}" || false
  ! grep -q "terraform network plan" "${STUB_LOG}" || false
  ! grep -q "terraform compute" "${STUB_LOG}" || false
  grep -q "| network | state check failed | not run | not run | not run |" "${GITHUB_STEP_SUMMARY}"
}

@test "a failed Terraform init stops the deploy before the state check" {
  touch "${MARKS}/fail-init-network"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Terraform could not initialize unit 'network', so the unit was not applied in this deploy. The log says why."* ]]
  ! grep -q "^iltero state check" "${STUB_LOG}" || false
  grep -q "| network | Terraform failed | not run | not run | not run |" "${GITHUB_STEP_SUMMARY}"
}

@test "each unit starts with an empty work folder" {
  local work="${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/units/network"
  mkdir -p "${work}/terraform-data"
  touch "${work}/terraform-data/left-over"
  deploy
  [ "${status}" -eq 0 ]
  [ ! -e "${work}/terraform-data/left-over" ]
}

@test "the summary shows the state check's output" {
  echo 5 > "${MARKS}/exit-state-network"
  deploy
  grep -q "<summary>network: state check</summary>" "${GITHUB_STEP_SUMMARY}"
  grep -q "state &lt;checked&gt; for network" "${GITHUB_STEP_SUMMARY}"
}

# --- post_verify -------------------------------------------------------------

@test "a unit whose record does not expect post-verify is not read back" {
  deploy
  [ "${status}" -eq 0 ]
  ! grep -q -- "-refresh-only" "${STUB_LOG}" || false
  ! grep -q "iac check --stage=post_verify" "${STUB_LOG}" || false
  ! grep -q "^sleep" "${STUB_LOG}" || false
  grep -q "| network | passed | passed | applied | passed | not required |" "${GITHUB_STEP_SUMMARY}"
}

@test "every unit is deployed, then read once, before any unit is read a second time, and the action waits before each second reading" {
  touch "${MARKS}/expects-post-verify-network" "${MARKS}/expects-post-verify-compute"
  deploy
  [ "${status}" -eq 0 ]
  run bash -c "grep -oE '^(terraform [a-z]+ (apply|plan -input=false -no-color -refresh-only)|sleep [0-9]+|iltero iac check --stage=post_verify --[a-z-]+=[^ ]+/(network|compute)/)' '${STUB_LOG}' | tr '\n' ','"
  [[ "${output}" =~ ^terraform\ network\ apply,terraform\ compute\ apply,terraform\ network\ plan[^,]*,terraform\ compute\ plan[^,]*,sleep\ (5[0-9]|6[01]),terraform\ network\ plan[^,]*,iltero[^,]*network/,sleep\ (5[0-9]|6[01]),terraform\ compute\ plan[^,]*,iltero[^,]*compute/,$ ]]
}

@test "post-verify gets both readings in order and the post-deploy state, and joins the run" {
  touch "${MARKS}/expects-post-verify-network"
  deploy
  [ "${status}" -eq 0 ]
  local readings="${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/readings/network"
  grep -qx "iltero iac check --stage=post_verify --refresh-plan=${readings}/first.json --refresh-plan=${readings}/second.json --state=${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/units/network/state.json --minimum-interval-seconds=60 --unit=network --out=${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/out --environment=production --upload" "${STUB_LOG}"
  [ "$(cat "${readings}/first.json")" = '{}' ]
  [ "$(cat "${readings}/second.json")" = '{}' ]
  [ "$(output_value readings-directory)" = "${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/readings" ]
  grep -q "| network | passed | passed | applied | passed | passed |" "${GITHUB_STEP_SUMMARY}"
}

@test "post-verify gets the same state file that post-deploy got, unchanged by the readings" {
  touch "${MARKS}/expects-post-verify-network"
  deploy
  [ "${status}" -eq 0 ]
  local post_deploy_state post_verify_state
  post_deploy_state="$(grep "^iltero iac check --stage=post_deploy .*--unit=network" "${STUB_LOG}" | grep -oE -- '--state=[^ ]+')"
  post_verify_state="$(grep "^iltero iac check --stage=post_verify .*--unit=network" "${STUB_LOG}" | grep -oE -- '--state=[^ ]+')"
  [ -n "${post_deploy_state}" ]
  [ "${post_verify_state}" = "${post_deploy_state}" ]
  [ "$(cat "${BATS_TEST_TMPDIR}/given/post_deploy-network/state.json")" = '{}' ]
  cmp "${BATS_TEST_TMPDIR}/given/post_deploy-network/state.json" "${BATS_TEST_TMPDIR}/given/post_verify-network/state.json"
}

@test "a reading is a saved refresh-only plan with the plan's variables, and is never applied" {
  touch "${MARKS}/expects-post-verify-compute"
  mkdir -p units/compute/config
  echo '{}' > units/compute/config/production.tfvars.json
  echo 'variable "enable_remote_state_dependencies" {}' > units/compute/main.tf
  deploy
  [ "${status}" -eq 0 ]
  local work="${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/units/compute"
  grep -qx "terraform compute plan -input=false -no-color -refresh-only -lock-timeout=5m -out=${work}/reading-first.tfplan -var-file=${STACK}/units/compute/config/production.tfvars.json -var-file=${work}/with-upstream.tfvars" "${STUB_LOG}"
  grep -qx "terraform compute show -json ${work}/reading-second.tfplan" "${STUB_LOG}"
  [ "$(grep -c "^terraform compute apply" "${STUB_LOG}")" -eq 1 ]
}

@test "after a later unit fails, an earlier unit that deployed is still verified, and the failed unit is not" {
  touch "${MARKS}/expects-post-verify-network" "${MARKS}/expects-post-verify-compute"
  echo 1 > "${MARKS}/exit-plan-compute"
  deploy
  [ "${status}" -eq 1 ]
  grep -q "iac check --stage=post_verify .*--unit=network" "${STUB_LOG}"
  ! grep -q "terraform compute plan .*-refresh-only" "${STUB_LOG}" || false
  ! grep -q "iac check --stage=post_verify .*--unit=compute" "${STUB_LOG}" || false
  grep -qx "| network | passed | passed | applied | passed | passed | verifies |" "${GITHUB_STEP_SUMMARY}"
  grep -qx "| compute | did not pass | not run | not run | not run | not run | verifies |" "${GITHUB_STEP_SUMMARY}"
  [[ "${output}" == *"::error::The deploy failed at unit 'compute' and stopped there."* ]]
}

@test "when a later unit fails and an earlier unit fails post-verify, the step fails with the deploy's code and names both" {
  touch "${MARKS}/expects-post-verify-network"
  echo 1 > "${MARKS}/exit-plan-compute"
  echo 7 > "${MARKS}/exit-post_verify-network"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::The post-verify stage, or the record check after it, failed for one or more units. Applied changes stay in place. The job summary shows which units."* ]]
  [[ "${output}" == *"::error::The deploy failed at unit 'compute' and stopped there."* ]]
  grep -qx "| network | passed | passed | applied | passed | did not pass | verifies |" "${GITHUB_STEP_SUMMARY}"
}

@test "a failed post-verify check fails the step with the CLI's code, after every unit is verified" {
  touch "${MARKS}/expects-post-verify-network" "${MARKS}/expects-post-verify-compute"
  echo 1 > "${MARKS}/exit-post_verify-network"
  deploy
  [ "${status}" -eq 1 ]
  grep -q "stage=post_verify.*--unit=compute" "${STUB_LOG}"
  [[ "${output}" == *"::error::The post-verify stage, or the record check after it, failed for one or more units. Applied changes stay in place. The job summary shows which units."* ]]
  grep -q "| network | passed | passed | applied | passed | did not pass |" "${GITHUB_STEP_SUMMARY}"
  grep -q "| compute | passed | passed | applied | passed | passed |" "${GITHUB_STEP_SUMMARY}"
}

@test "a failed reading fails the step, and the unit gets no post-verify check" {
  touch "${MARKS}/expects-post-verify-network" "${MARKS}/fail-refresh-network"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::Terraform could not read the deployed resources of unit 'network', so the post-verify check did not run. Any change the apply made stays in place. The log says why."* ]]
  ! grep -q "iac check --stage=post_verify" "${STUB_LOG}" || false
  grep -q "| network | passed | passed | applied | passed | Terraform failed |" "${GITHUB_STEP_SUMMARY}"
}

@test "a unit's report is written after its post-verify stage" {
  touch "${MARKS}/expects-post-verify-network"
  deploy
  [ "${status}" -eq 0 ]
  run bash -c "grep -nE '^iltero (iac check --stage=post_verify .*--unit=network|record report [^ ]*/network )' '${STUB_LOG}' | cut -d: -f2 | cut -c1-30"
  [[ "${output}" == "iltero iac check --stage=post_"*"iltero record report"* ]]
}

@test "a record that does not verify fails the step with the CLI's code" {
  echo 9 > "${MARKS}/scope-exit-post_verify-compute"
  touch "${MARKS}/expects-post-verify-network"
  deploy
  [ "${status}" -eq 9 ]
  [[ "${output}" == *"The CLI could not say whether the record of unit 'compute' requires the post-verify stage. The CLI's output in the log says why."* ]]
  grep -q "| network | passed | passed | applied | passed | passed |" "${GITHUB_STEP_SUMMARY}"
  grep -q "| compute | passed | passed | applied | passed | record does not verify |" "${GITHUB_STEP_SUMMARY}"
}

@test "any other answer than in or out of scope stops the step with the CLI's code" {
  echo 2 > "${MARKS}/scope-exit-post_verify"
  deploy
  [ "${status}" -eq 2 ]
  grep -q "| network | passed | passed | applied | passed | record could not be verified | verifies |" "${GITHUB_STEP_SUMMARY}"
}

@test "a failed second reading fails the step, is not kept, and the unit gets no post-verify check" {
  touch "${MARKS}/expects-post-verify-network" "${MARKS}/fail-second-network"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::Terraform could not read the deployed resources of unit 'network', so the post-verify check did not run. Any change the apply made stays in place. The log says why."* ]]
  ! grep -q "iac check --stage=post_verify" "${STUB_LOG}" || false
  [ -f "${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/readings/network/first.json" ]
  [ ! -e "${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/readings/network/second.json" ]
  grep -q "| network | passed | passed | applied | passed | Terraform failed |" "${GITHUB_STEP_SUMMARY}"
}

@test "post-verify in a local deploy neither joins a run nor uploads" {
  LINKED=false
  touch "${MARKS}/expects-post-verify-network" "${MARKS}/no-pre-deploy-network" "${MARKS}/no-pre-deploy-compute"
  deploy
  [ "${status}" -eq 0 ]
  local readings="${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/readings/network"
  grep -qx "iltero iac check --stage=post_verify --refresh-plan=${readings}/first.json --refresh-plan=${readings}/second.json --state=${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/units/network/state.json --minimum-interval-seconds=60 --unit=network --out=${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/out --environment=production" "${STUB_LOG}"
}

@test "the deploy says why it waits before a second reading" {
  touch "${MARKS}/expects-post-verify-network"
  deploy
  [[ "${output}" == *"Waiting 6"[01]" seconds before reading the deployed resources of unit 'network' again."* ]]
}

# --- summary and outputs -----------------------------------------------------

@test "a unit that passed post-deploy but has no record fails the step" {
  touch "${MARKS}/expects-post-verify-network" "${MARKS}/no-record-post_deploy-network"
  deploy
  [ "${status}" -eq 5 ]
  grep -qx "| network | passed | passed | applied | passed | record could not be verified | none |" "${GITHUB_STEP_SUMMARY}"
  ! grep -q "iac check --stage=post_verify .*--unit=network" "${STUB_LOG}" || false
}

@test "the units' work files are removed when the step ends, and the records, reports and readings stay" {
  touch "${MARKS}/expects-post-verify-network"
  deploy
  [ "${status}" -eq 0 ]
  local work_root="${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}"
  [ -f "${BATS_TEST_TMPDIR}/given/post_deploy-network/state.json" ]
  [ ! -e "${work_root}/units" ]
  [ -f "${work_root}/out/units/network/car.json" ]
  [ -f "${work_root}/readings/network/first.json" ]
  [ -f "${work_root}/reports/network/record-report.html" ]
}

@test "the units' work files are removed also when a unit fails" {
  echo 1 > "${MARKS}/exit-plan-compute"
  deploy
  [ "${status}" -eq 1 ]
  [ -f "${BATS_TEST_TMPDIR}/given/plan-compute/tfplan" ]
  [ ! -e "${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/units" ]
}

@test "the units' work files are removed also when the step is stopped" {
  # exec keeps the shell's process ID, so the stand-in for the CLI can stop
  # the deploy as the guard does, with TERM.
  touch "${MARKS}/stop-plan-compute"
  run bash -c 'echo "$$" > "${MARKS}/deploy-pid"; exec "$1" run production' _ "${DEPLOY}"
  [ "${status}" -eq 143 ]
  [ -f "${BATS_TEST_TMPDIR}/given/plan-compute/tfplan" ]
  [ ! -e "${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/units" ]
}

@test "the readings the deploy keeps can be read only by the job's user" {
  touch "${MARKS}/expects-post-verify-network"
  deploy
  [ "${status}" -eq 0 ]
  local readings="${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/readings"
  [ -n "$(find "${readings}/network" -maxdepth 0 -perm 700)" ]
  [ -n "$(find "${readings}/network/first.json" -perm 600)" ]
}

@test "the summary shows each unit's record summary as the CLI wrote it, after the table, in place of the CLI's output" {
  deploy
  [ "${status}" -eq 0 ]
  local out="${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/out"
  grep -qx "iltero record report ${out}/units/network --summary" "${STUB_LOG}"
  [ "$(grep -n '^### Summary of <' "${GITHUB_STEP_SUMMARY}" | cut -d: -f2)" = $'### Summary of <network>\n### Summary of <compute>' ]
  [ "$(grep -n '^| compute |' "${GITHUB_STEP_SUMMARY}" | cut -d: -f1)" -lt "$(grep -n '^### Summary of <network>' "${GITHUB_STEP_SUMMARY}" | cut -d: -f1)" ]
  ! grep -q "<summary>network: plan check</summary>" "${GITHUB_STEP_SUMMARY}" || false
  ! grep -q "plan &lt;checked&gt; for network" "${GITHUB_STEP_SUMMARY}" || false
}

@test "a unit with no record shows each stage's output in words, with HTML escaped" {
  echo 3 > "${MARKS}/exit-plan-network"
  touch "${MARKS}/no-record-network"
  deploy
  grep -q "<summary>network: plan check</summary>" "${GITHUB_STEP_SUMMARY}"
  grep -q "plan &lt;checked&gt; for network" "${GITHUB_STEP_SUMMARY}"
  ! grep -q "record report .*network --summary" "${STUB_LOG}" || false
}

@test "a re-run names its records artifact after its own attempt" {
  GITHUB_RUN_ATTEMPT=2 deploy
  [ "$(output_value artifact-name)" = "iltero-deploy-production-attempt-2" ]
}

@test "a re-run adds its own attempt to a given artifact name too" {
  ARTIFACT_NAME=network-records GITHUB_RUN_ATTEMPT=3 deploy
  [ "$(output_value artifact-name)" = "network-records-attempt-3" ]
}

@test "the deploy stops before anything runs without a whole attempt number" {
  local value
  for value in "" 0 x 1a; do
    GITHUB_RUN_ATTEMPT="${value}" deploy
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"GITHUB_RUN_ATTEMPT is missing or not a whole number."* ]]
    ! grep -q "^terraform" "${STUB_LOG}" || false
  done
}

@test "the retention-days input must be empty or a whole number of days" {
  local value
  for value in 0 -1 7d " 7" 1.5; do
    RETENTION_DAYS="${value}" run "${DEPLOY}" check
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"The retention-days input must be empty or a whole number of days of 1 or more."* ]]
  done
  RETENTION_DAYS=30 run "${DEPLOY}" check
  [ "${status}" -eq 0 ]
}

@test "the records artifact is named after the environment unless a name is given" {
  deploy
  [ "$(output_value artifact-name)" = "iltero-deploy-production-attempt-1" ]
  : > "${GITHUB_OUTPUT}"
  ARTIFACT_NAME=network-records run "${DEPLOY}" run production
  [ "$(output_value artifact-name)" = "network-records-attempt-1" ]
}

@test "each environment has its own work folder" {
  deploy
  run "${DEPLOY}" run staging
  [ "${status}" -eq 0 ]
  [ -f "${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/out/units/network/car.json" ]
  [ -f "${RUNNER_TEMP}/iltero-deploy/staging/${STACK_FOLDER}/out/units/network/car.json" ]
}

@test "each stack has its own work folder, so two stacks in one job keep their records apart" {
  deploy
  [ "${status}" -eq 0 ]
  cp -R "${STACK}" "${BATS_TEST_TMPDIR}/second-stack"
  cd "${BATS_TEST_TMPDIR}/second-stack"
  local second
  second="$(stack_folder_name)"
  [ "${second}" != "${STACK_FOLDER}" ]
  : > "${GITHUB_OUTPUT}"
  run "${DEPLOY}" run production
  [ "${status}" -eq 0 ]
  [ -f "${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/out/units/network/car.json" ]
  [ -f "${RUNNER_TEMP}/iltero-deploy/production/${second}/out/units/network/car.json" ]
  [ "$(output_value records-directory)" = "${RUNNER_TEMP}/iltero-deploy/production/${second}/out" ]
}

@test "a deploy starts from an empty work folder, so no earlier record stands in for one it did not write" {
  local root="${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}"
  mkdir -p "${root}/out/units/retired" "${root}/readings/retired"
  echo '{}' > "${root}/out/units/retired/car.json"
  deploy
  [ "${status}" -eq 0 ]
  [ ! -e "${root}/out/units/retired" ]
  [ ! -e "${root}/readings/retired" ]
}

@test "a local deploy with no record at pre-deploy stops the unit before the apply" {
  touch "${MARKS}/no-record-network"
  LINKED=false deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The records directory holds no record of unit 'network', so the action stops before the apply."* ]]
  grep -q "| network | passed | no record | not run | not run |" "${GITHUB_STEP_SUMMARY}"
  ! grep -q "terraform network apply" "${STUB_LOG}" || false
}

@test "a local deploy whose record cannot be read at pre-deploy stops the unit before the apply" {
  touch "${MARKS}/bad-record-network"
  LINKED=false deploy
  [ "${status}" -eq 9 ]
  grep -q "| network | passed | record does not verify | not run | not run |" "${GITHUB_STEP_SUMMARY}"
  ! grep -q "terraform network apply" "${STUB_LOG}" || false
}

@test "an environment with a space is refused before anything runs" {
  run "${DEPLOY}" run "prod env"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"is not valid, because the action uses it in folder and file names. Use only letters, digits"* ]]
  ! grep -q "^terraform " "${STUB_LOG}" || false
}

@test "check refuses a registry host that is not a host name, before any unit runs" {
  REGISTRY_HOST="not a host" run "${DEPLOY}" check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The registry-host input must be a host name such as registry.example.com, with no https:// or path. It is 'not a host'."* ]]
}

@test "check refuses an artifact name that is not a valid name" {
  ARTIFACT_NAME="records/../x" run "${DEPLOY}" check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The artifact name 'records/../x' is not valid."* ]]
}

@test "the records directory is an output, even when the deploy fails" {
  echo 1 > "${MARKS}/exit-plan-network"
  deploy
  [ "$(output_value records-directory)" = "${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/out" ]
}

# --- report ------------------------------------------------------------------

@test "each unit's record gets a report, as an HTML page and Markdown for the artifact, and not in the summary" {
  deploy
  [ "${status}" -eq 0 ]
  local reports="${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/reports" out="${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/out"
  grep -qx "report-directory=${reports}" "${GITHUB_OUTPUT}"
  grep -qx "iltero record report ${out}/units/network --format=html --out=${reports}/network" "${STUB_LOG}"
  grep -qx "iltero record report ${out}/units/compute --format=markdown --out=${reports}/compute" "${STUB_LOG}"
  [ -f "${reports}/network/record-report.html" ]
  [ -f "${reports}/compute/record-report.md" ]
  ! grep -q "report <markdown> of compute" "${GITHUB_STEP_SUMMARY}" || false
}

@test "with report false, no report is written" {
  WRITE_REPORT=false deploy
  [ "${status}" -eq 0 ]
  ! grep -q "record report .*--format=" "${STUB_LOG}" || false
  ! grep -q "^report-directory=" "${GITHUB_OUTPUT}" || false
}

@test "a report value other than true or false is refused" {
  WRITE_REPORT=yes deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The write-report input must be true or false. It is 'yes'."* ]]
  ! grep -q "^terraform" "${STUB_LOG}" || false
}

@test "a report that exits with another code than 0 is a warning, and the deploy keeps its result" {
  echo 9 > "${MARKS}/exit-report-network"
  deploy
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"::warning::The CLI reported a problem while it wrote the report of unit 'network'. The CLI's output in the log says why."* ]]
  grep -q "iltero record report .*/units/compute --format=html" "${STUB_LOG}"
}

@test "the unit that stopped the deploy gets a report when it has a record, and a unit without one gets none" {
  echo 1 > "${MARKS}/exit-plan-network"
  deploy
  [ "${status}" -eq 1 ]
  grep -q "iltero record report .*/units/network --format=html" "${STUB_LOG}"
  echo 5 > "${MARKS}/exit-state-network"
  rm -rf "${RUNNER_TEMP}/iltero-deploy"
  : > "${STUB_LOG}"
  deploy
  [ "${status}" -eq 5 ]
  ! grep -q "record report" "${STUB_LOG}" || false
}

@test "a failed stage keeps its exit code when its report fails too" {
  echo 3 > "${MARKS}/exit-plan-network"
  echo 9 > "${MARKS}/exit-report-network"
  deploy
  [ "${status}" -eq 3 ]
}

@test "a report the CLI does not write fails the step after every unit deploys, and no earlier report stays" {
  local old="${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/reports/network"
  mkdir -p "${old}"
  echo "old report" > "${old}/record-report.md"
  touch "${MARKS}/no-report-network"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::The CLI wrote no record-report.html for unit 'network'."* ]]
  [[ "${output}" == *"Every unit was deployed, but the CLI did not write every report. The log names the units."* ]]
  grep -q "iltero iac check --stage=post_deploy .*--unit=compute" "${STUB_LOG}"
  ! grep -q "<summary>network: report</summary>" "${GITHUB_STEP_SUMMARY}" || false
  [ ! -e "${old}/record-report.md" ]
}

@test "a report without its Markdown file fails the step" {
  touch "${MARKS}/no-markdown-network"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::The CLI wrote no record-report.md for unit 'network'."* ]]
}

@test "a failed stage keeps its exit code when its report is missing too" {
  echo 3 > "${MARKS}/exit-plan-network"
  touch "${MARKS}/no-report-network"
  deploy
  [ "${status}" -eq 3 ]
}

@test "the report's output cannot act as a workflow command" {
  deploy
  commands_paused_around "report written for network"
}

@test "a unit directory that starts with a dash is refused before any unit runs" {
  echo '[{"name": "network", "depends_on": [], "working_directory": "-L"}]' > "${UNITS_JSON}"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Unit 'network' has a folder that starts with '-': '-L'. Rename the folder."* ]]
  ! grep -q "^terraform " "${STUB_LOG}" || false
}

@test "a unit list with a unit name that cannot name a directory stops the deploy before any output is written" {
  echo '[{"name": "..", "working_directory": "units/network"}]' > "${UNITS_JSON}"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The unit name '..' is not valid, because the action uses it in folder and file names. Use only letters, digits, '.', '_' and '-'. The name cannot be '.' or '..'."* ]]
  ! grep -qE "^(records-directory|artifact-name|readings-directory|report-directory)=" "${GITHUB_OUTPUT}" || false
}

# --- scanners ----------------------------------------------------------------

@test "in a linked project, the deploy installs the scanners into the tools folder once, before any Terraform call" {
  export ILTERO_CACHE_DIR="${BATS_TEST_TMPDIR}/elsewhere"
  deploy
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^iltero scanners install --change-type iac --stage plan$' "${STUB_LOG}")" -eq 1 ]
  [ "$(grep -n '^iltero scanners install --change-type iac --stage plan$' "${STUB_LOG}" | cut -d: -f1)" -lt "$(grep -n '^terraform ' "${STUB_LOG}" | head -1 | cut -d: -f1)" ]
  # The action names the folder itself, whatever the job set.
  grep -qx "scanners install ILTERO_CACHE_DIR=${TOOLS}/scanners" "${STUB_LOG}"
}

@test "the deploy installs no scanners in a project not linked to the server" {
  touch "${MARKS}/no-pre-deploy-network" "${MARKS}/no-pre-deploy-compute"
  LINKED=false deploy
  [ "${status}" -eq 0 ]
  ! grep -q "scanners install" "${STUB_LOG}" || false
}

@test "a failed scanner install stops the deploy with the CLI's exit code, before Terraform runs and before any output" {
  echo 9 > "${MARKS}/exit-scanners"
  deploy
  [ "${status}" -eq 9 ]
  [[ "${output}" == *"::error::A scanner, or the folder that holds the scanners, is not what the Iltero CLI expects, so the step stopped."* ]]
  ! grep -q "^terraform " "${STUB_LOG}" || false
  [ ! -s "${GITHUB_OUTPUT}" ]
}

# --- the signing keys file ---------------------------------------------------

@test "in a linked project, the deploy fetches the signing keys once, before any Terraform call, and gives them to every later CLI call" {
  touch "${MARKS}/expects-post-verify-network"
  ILTERO_SIGNING_KEYS_FILE=/elsewhere/keys.json deploy
  [ "${status}" -eq 0 ]
  keys_reached_calls "iac check" "record scope" "record verify" "record report"
  [ "$(grep -n '^iltero keys fetch ' "${STUB_LOG}" | cut -d: -f1)" -lt "$(grep -n '^terraform ' "${STUB_LOG}" | head -1 | cut -d: -f1)" ]
}

@test "a failed fetch of the signing keys stops the deploy with the CLI's exit code, before Terraform runs and before any output" {
  echo 7 > "${MARKS}/exit-keys"
  deploy
  [ "${status}" -eq 7 ]
  [[ "${output}" == *"::error::The Iltero CLI could not fetch the server's signing keys file, so this step cannot check the server's signatures."* ]]
  ! grep -q "^terraform " "${STUB_LOG}" || false
  ! grep -q "^iltero iac check" "${STUB_LOG}" || false
  [ ! -s "${GITHUB_OUTPUT}" ]
}

@test "the deploy fetches no signing keys in a project not linked to the server, and clears a file the job set" {
  touch "${MARKS}/no-pre-deploy-network" "${MARKS}/no-pre-deploy-compute"
  ILTERO_SIGNING_KEYS_FILE=/elsewhere/keys.json LINKED=false deploy
  [ "${status}" -eq 0 ]
  ! grep -q "keys fetch" "${STUB_LOG}" || false
  ! grep -qv " none$" "${BATS_TEST_TMPDIR}/keys-by-call" || false
}

@test "the deploy stops when Terraform changes the signing keys file" {
  sed -i "2i for file in ${RUNNER_TEMP}/iltero-signing-keys.*/signing-keys.json; do echo changed > \"\${file}\"; done" "${TOOLS}/bin/terraform"
  deploy
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"The action's tools or scripts changed while Terraform ran, so the action stopped the step."* ]]
  ! grep -q "^iltero iac check" "${STUB_LOG}" || false
}

# --- verifying the record ----------------------------------------------------

@test "each unit's record is verified after its stages, and again after its post-verify stage" {
  touch "${MARKS}/expects-post-verify-network"
  deploy
  [ "${status}" -eq 0 ]
  local out="${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/out"
  [ "$(grep -c "^iltero record verify ${out}/units/network$" "${STUB_LOG}")" -eq 2 ]
  [ "$(grep -c "^iltero record verify ${out}/units/compute$" "${STUB_LOG}")" -eq 1 ]
  grep -qx "| network | passed | passed | applied | passed | passed | verifies |" "${GITHUB_STEP_SUMMARY}"
  commands_paused_around "record <verified> network"
}

@test "a record that does not verify stops the deploy at its unit, says the change stays applied, and shows the CLI's output" {
  echo 9 > "${MARKS}/exit-verify-network"
  deploy
  [ "${status}" -eq 9 ]
  grep -qx "| network | passed | passed | applied | passed | not required | record does not verify |" "${GITHUB_STEP_SUMMARY}"
  grep -qx "| compute | not run | not run | not run | not run | not run | none |" "${GITHUB_STEP_SUMMARY}"
  [[ "${output}" == *"::error::The CLI's check of the record of unit 'network' did not pass. Any change the deploy applied to the unit stays applied. The CLI's output in the log and in the job summary says why."* ]]
  [[ "${output}" == *"::error::The deploy failed at unit 'network' and stopped there."* ]]
  grep -q "<summary>network: record verification</summary>" "${GITHUB_STEP_SUMMARY}"
  ! grep -q "terraform compute" "${STUB_LOG}" || false
}

@test "a record the CLI cannot read fails the deploy with the CLI's code" {
  echo 5 > "${MARKS}/exit-verify-network"
  deploy
  [ "${status}" -eq 5 ]
  grep -q "| network | .* | record could not be verified |$" "${GITHUB_STEP_SUMMARY}"
}

@test "a record that does not verify after its post-verify stage fails the step" {
  touch "${MARKS}/expects-post-verify-network"
  echo 9 > "${MARKS}/exit-verify-network-2"
  deploy
  [ "${status}" -eq 9 ]
  grep -qx "| network | passed | passed | applied | passed | passed | record does not verify |" "${GITHUB_STEP_SUMMARY}"
}

@test "a unit with no record has none to verify" {
  touch "${MARKS}/no-record-network"
  deploy
  ! grep -q "^iltero record verify .*/units/network$" "${STUB_LOG}" || false
  grep -q "^| network | .* | none |$" "${GITHUB_STEP_SUMMARY}"
}

@test "a failed stage whose record does not verify ends the deploy with the record check's code" {
  echo 3 > "${MARKS}/exit-plan-network"
  echo 9 > "${MARKS}/exit-verify-network"
  deploy
  [ "${status}" -eq 9 ]
  grep -q "^| network | did not pass | .* | record does not verify |$" "${GITHUB_STEP_SUMMARY}"
}

# --- signing in to the cloud -------------------------------------------------

# The start of a role's ARN, without its partition.
ARN="arn"
ROLE_ARN="${ARN}:aws:iam::111122223333:role/deploy"

# Deploys with the action's own sign-in, in a job with no AWS credentials.
# ARGS are NAME=VALUE pairs for the deploy's environment.
deploy_with_role() {
  unset AWS_ACCESS_KEY_ID
  export CLOUD_IDENTITY="${ROLE_ARN}" CLOUD_REGION="eu-west-1" GITHUB_RUN_ID="77"
  run env "$@" "${DEPLOY}" run production
}

# Leaves only the unit network in the stack.
one_unit() {
  echo '[{"name": "network", "working_directory": "units/network"}]' > "${UNITS_JSON}"
}

# Runs check with the sign-in inputs ROLE, REGION and SECONDS, in a job with no
# AWS credentials, and expects it to refuse them with MESSAGE.
refuses_sign_in() {
  local role="$1" region="$2" seconds="$3" message="$4"
  unset AWS_ACCESS_KEY_ID
  CLOUD_IDENTITY="${role}" CLOUD_REGION="${region}" CLOUD_SESSION_SECONDS="${seconds}" run "${DEPLOY}" check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"${message}"* ]] || { echo "${output}"; false; }
}

@test "with no cloud-identity, the deploy signs in nowhere, and Terraform and the CLI get the job's own credentials" {
  deploy
  [ "${status}" -eq 0 ]
  ! grep -q "^sign-in" "${STUB_LOG}" || false
  [ "$(cut -d' ' -f3 "${BATS_TEST_TMPDIR}/keys" | sort -u)" = "deploy-role-key" ]
  [ "$(awk '$2 == "check" { print $4 }' "${BATS_TEST_TMPDIR}/cli-keys" | sort -u)" = "deploy-role-key" ]
}

@test "the cloud inputs are refused one without the other" {
  refuses_sign_in "${ROLE_ARN}" "" "" "On AWS, the cloud-identity input requires the cloud-region input. Set cloud-region too."
  refuses_sign_in "" eu-west-1 "" "require the cloud-identity input"
  refuses_sign_in "" "" 3600 "require the cloud-identity input"
}

@test "a cloud-identity that is not a role's ARN is refused" {
  refuses_sign_in deploy eu-west-1 "" "The cloud-identity input must be the identity's full identifier, as the cloud shows it, in a cloud the action can sign in to. It is 'deploy'."
  local role
  for role in "${ARN}:aws:iam::1234:role/deploy" "${ARN}:aws:iam::111122223333:user/deploy" "${ARN}:aws-cn:iam::111122223333:role/deploy" \
    "${ARN}:aws:iam::111122223333:role/" "${ARN}:aws:iam::111122223333:role/a b"; do
    refuses_sign_in "${role}" eu-west-1 "" "The cloud-identity input must be the Amazon Resource Name (ARN) of a role"
  done
}

@test "a new cloud needs only its own adapter: the deploy signs in with it, and no region is required" {
  unset AWS_ACCESS_KEY_ID
  # A folder of its own: the deploy stops when the folder of the actions
  # changes, and the stand-ins write beside it.
  local copy="${BATS_TEST_TMPDIR}/actions/scripts"
  mkdir -p "${BATS_TEST_TMPDIR}/actions"
  cp -R "${REPO_ROOT}/scripts" "${copy}"
  cat > "${copy}/iac/clouds/example.sh" << 'ADAPTER'
CLOUD_CREDENTIAL_ENV+=(EXAMPLE_CLOUD_TOKEN)
PREVIEW_CREDENTIAL_ENV+=(EXAMPLE_CLOUD_TOKEN=mock)
CLOUD_SIGN_IN_ADAPTERS+=(example)
example_accepts_identity() { [[ "$1" == *@example.test ]]; }
example_check_sign_in() { [[ -z "$2$3" ]] || die "unexpected region or length"; }
example_sign_in() {
  echo "example-sign-in $1" >> "${STUB_LOG}"
  CLOUD_SIGN_IN_PAIRS=(EXAMPLE_CLOUD_TOKEN=signed-in)
}
ADAPTER
  export CLOUD_IDENTITY="deployer@example.test"
  run "${copy}/iac/deploy.sh" check
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  run "${copy}/iac/deploy.sh" run production
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  grep -q "^example-sign-in deployer@example.test$" "${STUB_LOG}"
  grep -qx "EXAMPLE_CLOUD_TOKEN=signed-in" "${BATS_TEST_TMPDIR}/terraform-env-plan-network"
}

@test "a cloud-region that is not a region, or one deploy cannot sign in to, is refused" {
  refuses_sign_in "${ROLE_ARN}" "eu-west-1.evil.example" "" "The cloud-region input must be an AWS region"
  local region
  for region in cn-north-1 us-iso-east-1 us-isob-east-1 eu-isoe-west-1 eusc-de-east-1; do
    refuses_sign_in "${ROLE_ARN}" "${region}" "" "The action cannot sign in to the region '${region}' itself."
  done
}

@test "a role and a region that are not both in AWS GovCloud (US) are refused" {
  refuses_sign_in "${ROLE_ARN}" us-gov-west-1 "" "is not in AWS GovCloud (US), but the region"
  refuses_sign_in "${ARN}:aws-us-gov:iam::111122223333:role/deploy" eu-west-1 "" "is in AWS GovCloud (US), but the region"
  CLOUD_IDENTITY="${ARN}:aws-us-gov:iam::111122223333:role/deploy" CLOUD_REGION=us-gov-west-1 run "${DEPLOY}" check
  [ "${status}" -eq 0 ]
}

@test "cloud-session-seconds takes a whole number from 900 to 43200" {
  local seconds
  for seconds in 899 43201 1h 0900 -900 3600.5; do
    refuses_sign_in "${ROLE_ARN}" eu-west-1 "${seconds}" "must be a whole number from 900 to 43200. It is '${seconds}'."
  done
  for seconds in 900 43200; do
    CLOUD_IDENTITY="${ROLE_ARN}" CLOUD_REGION=eu-west-1 CLOUD_SESSION_SECONDS="${seconds}" run "${DEPLOY}" check
    [ "${status}" -eq 0 ]
  done
}

@test "cloud-identity is refused in a job that already has AWS credentials or a profile" {
  unset AWS_ACCESS_KEY_ID
  local name
  for name in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE; do
    run env "${name}=x" CLOUD_IDENTITY="${ROLE_ARN}" CLOUD_REGION=eu-west-1 "${DEPLOY}" check
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"The job already has AWS credentials (${name} is set)"* ]]
    run env "${name}=x" CLOUD_IDENTITY="${ROLE_ARN}" CLOUD_REGION=eu-west-1 "${DEPLOY}" run production
    [ "${status}" -eq 1 ]
  done
  ! grep -q "^terraform" "${STUB_LOG}" || false
}

@test "cloud-identity is refused in a job that sets another region" {
  unset AWS_ACCESS_KEY_ID
  local name
  for name in AWS_REGION AWS_DEFAULT_REGION; do
    run env "${name}=us-east-1" CLOUD_IDENTITY="${ROLE_ARN}" CLOUD_REGION=eu-west-1 "${DEPLOY}" check
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"The job sets ${name} to 'us-east-1', but the cloud-region input is 'eu-west-1'."* ]]
    run env "${name}=eu-west-1" CLOUD_IDENTITY="${ROLE_ARN}" CLOUD_REGION=eu-west-1 "${DEPLOY}" check
    [ "${status}" -eq 0 ]
  done
}

@test "cloud-identity needs id-token: write, also in a project not linked to the server" {
  unset AWS_ACCESS_KEY_ID ACTIONS_ID_TOKEN_REQUEST_TOKEN
  LINKED=false CLOUD_IDENTITY="${ROLE_ARN}" CLOUD_REGION=eu-west-1 run "${DEPLOY}" check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"id-token: write"* ]]
}

@test "each sign-in uses a new identity token for AWS, the role, the region, the session length and the run's name" {
  one_unit
  deploy_with_role CLOUD_SESSION_SECONDS=7200
  [ "${status}" -eq 0 ]
  grep -qx "sign-in ${ROLE_ARN} eu-west-1 7200 iltero-deploy-77-1 id-token-for-sts.amazonaws.com" "${STUB_LOG}"
  [ "$(grep -c "^audience sts.amazonaws.com$" "${STUB_LOG}")" -eq "$(grep -c "^sign-in" "${STUB_LOG}")" ]
}

@test "a sign-in lasts an hour when cloud-session-seconds is empty" {
  one_unit
  deploy_with_role
  grep -q "^sign-in ${ROLE_ARN} eu-west-1 3600 " "${STUB_LOG}"
}

@test "the deploy signs in before init, before the second plan, just before the apply and after it, for every unit" {
  deploy_with_role
  [ "${status}" -eq 0 ]
  run bash -c "grep -oE '^(sign-in|terraform [a-z]+ [a-z]+)' '${STUB_LOG}' | tr '\n' ','"
  local unit expected=""
  for unit in network compute; do
    expected+="sign-in,terraform ${unit} init,terraform ${unit} plan,terraform ${unit} show,"
    expected+="sign-in,terraform ${unit} plan,terraform ${unit} show,sign-in,terraform ${unit} apply,sign-in,terraform ${unit} show,"
  done
  [ "${output}" = "${expected}" ]
}

@test "each Terraform call gets the newest credentials and region, and none of the earlier ones" {
  one_unit
  deploy_with_role
  [ "$(cut -d' ' -f2- "${BATS_TEST_TMPDIR}/keys" | tr '\n' ',')" = "init key-1,plan key-1,show key-1,plan key-2,show key-2,apply key-3,show key-4," ]
  local env_file="${BATS_TEST_TMPDIR}/terraform-env-plan-network"
  [ "$(grep '^AWS_' "${env_file}" | tr '\n' ' ')" = "AWS_ACCESS_KEY_ID=key-2 AWS_DEFAULT_REGION=eu-west-1 AWS_REGION=eu-west-1 AWS_SECRET_ACCESS_KEY=secret-2 AWS_SESSION_TOKEN=session-2 " ]
}

@test "Terraform gets no identity token, nothing that requests one, and none of the sign-in's inputs" {
  one_unit
  deploy_with_role
  ! grep -hE "IDENTITY_TOKEN|ACTIONS_ID_TOKEN|id-token-for|CLOUD_" "${BATS_TEST_TMPDIR}"/terraform-env-* || false
}

@test "each post-verify reading starts with new credentials" {
  one_unit
  touch "${MARKS}/expects-post-verify-network"
  deploy_with_role
  [ "${status}" -eq 0 ]
  [ "$(tail -4 "${BATS_TEST_TMPDIR}/keys" | cut -d' ' -f2- | tr '\n' ',')" = "plan key-5,show key-5,plan key-6,show key-6," ]
}

@test "every credential is masked before anything else is printed, with workflow commands on" {
  one_unit
  deploy_with_role
  local number value
  for number in 1 2 3 4; do
    for value in "key-${number}" "secret-${number}" "session-${number}"; do
      [ "$(grep -m1 -- "${value}" <<< "${output}")" = "::add-mask::${value}" ]
      ! commands_paused_around "::add-mask::${value}" || false
    done
  done
  [ "$(grep -c "id-token-for" <<< "${output}")" -eq "$(grep -c "::add-mask::id-token-for" <<< "${output}")" ]
}

@test "no credential reaches a file, an output or the job's environment" {
  one_unit
  # The step deletes its work files when it ends, so Terraform and the CLI
  # look for credentials in them at each call.
  local tool
  for tool in bin/terraform venv/bin/iltero; do
    sed -i "2i grep -rlE 'secret-[0-9]|session-[0-9]|id-token-for' '${RUNNER_TEMP}/iltero-deploy' >> '${BATS_TEST_TMPDIR}/found'" "${TOOLS}/${tool}"
  done
  deploy_with_role
  [ "${status}" -eq 0 ]
  [ -e "${BATS_TEST_TMPDIR}/found" ]
  [ ! -s "${BATS_TEST_TMPDIR}/found" ]
  ! grep -rqE "secret-[0-9]|session-[0-9]|id-token-for" "${RUNNER_TEMP}/iltero-deploy" "${GITHUB_OUTPUT}" "${GITHUB_STEP_SUMMARY}" || false
  [ ! -s "${GITHUB_ENV}" ]
}

@test "the CLI gets the sign-in's credentials only for the checks that store the record" {
  one_unit
  deploy_with_role
  [ "$(cut -d' ' -f4 "${BATS_TEST_TMPDIR}/cli-keys" | sort -u)" = "none" ]
  rm "${BATS_TEST_TMPDIR}/cli-keys" "${MARKS}/sign-ins"
  deploy_with_role STORE_RECORDS=true
  [ "${status}" -eq 0 ]
  [ "$(grep '^iac check' "${BATS_TEST_TMPDIR}/cli-keys" | tr '\n' ',')" = "iac check plan key-1,iac check pre_deploy key-2,iac check post_deploy key-4," ]
  [ "$(grep -v '^iac check' "${BATS_TEST_TMPDIR}/cli-keys" | awk '{ print $NF }' | sort -u)" = "none" ]
}

@test "a first sign-in that fails stops the unit before Terraform runs, and says how to fix the role" {
  touch "${MARKS}/fail-sign-in-1"
  deploy_with_role
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"AWS refused the sign-in: AccessDenied (request ID r-1)."* ]]
  [[ "${output}" == *"::error::The action could not sign in to AWS as '${ROLE_ARN}'."* ]]
  ! grep -q "^terraform" "${STUB_LOG}" || false
  grep -q "| network | could not sign in | not run | not run | not run |" "${GITHUB_STEP_SUMMARY}"
}

# Checks that the outputs that name the records end up empty. GitHub uses the
# last value written.
record_outputs_are_emptied() {
  local name
  for name in records-directory artifact-name; do
    [ "$(output_value "${name}" | wc -l)" -eq 2 ]
    [ -z "$(output_value "${name}" | tail -1)" ]
  done
}

@test "a deploy that cannot sign in before its first record empties the outputs that name the records" {
  touch "${MARKS}/fail-sign-in-1"
  deploy_with_role
  [ "${status}" -eq 1 ]
  record_outputs_are_emptied
}

@test "a plan check that leaves only empty folders empties the outputs that name the records" {
  echo 3 > "${MARKS}/exit-plan-network"
  touch "${MARKS}/no-record-network"
  deploy
  [ "${status}" -eq 3 ]
  record_outputs_are_emptied
}

@test "a deploy that fails after its first record keeps the outputs that name the records" {
  one_unit
  touch "${MARKS}/fail-sign-in-3"
  deploy_with_role
  [ "${status}" -eq 1 ]
  [ -d "$(output_value records-directory)" ]
  [ -n "$(output_value artifact-name)" ]
}

@test "a sign-in that fails before the second plan stops the unit before its apply" {
  one_unit
  touch "${MARKS}/fail-sign-in-2"
  deploy_with_role
  [ "${status}" -eq 1 ]
  ! grep -q "terraform network apply" "${STUB_LOG}" || false
  grep -q "| network | passed | could not sign in | not run | not run |" "${GITHUB_STEP_SUMMARY}"
}

@test "a sign-in that fails just before the apply means no apply" {
  one_unit
  touch "${MARKS}/fail-sign-in-3"
  deploy_with_role
  [ "${status}" -eq 1 ]
  ! grep -q "terraform network apply" "${STUB_LOG}" || false
  [[ "${output}" == *"Unit 'network' was not applied in this deploy: the action could not sign in to the cloud."* ]]
  grep -q "| network | passed | passed | could not sign in | not run |" "${GITHUB_STEP_SUMMARY}"
}

@test "a sign-in that fails after the apply is a warning: the apply is recorded with the earlier credentials" {
  one_unit
  touch "${MARKS}/fail-sign-in-4"
  deploy_with_role
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"::warning::The action could not sign in to the cloud again after the apply of unit 'network'."* ]]
  [ "$(tail -1 "${BATS_TEST_TMPDIR}/keys")" = "network show key-3" ]
  grep -q "iac check --stage=post_deploy .*--state=" "${STUB_LOG}"
}

@test "a sign-in that fails before a reading fails that unit's post-verify, and the other units are still verified" {
  touch "${MARKS}/expects-post-verify-network" "${MARKS}/expects-post-verify-compute" "${MARKS}/fail-sign-in-9"
  deploy_with_role
  [ "${status}" -eq 1 ]
  grep -q "^| network .* could not sign in | verifies |" "${GITHUB_STEP_SUMMARY}"
  ! grep -q "iac check --stage=post_verify .*--unit=network" "${STUB_LOG}" || false
  grep -q "iac check --stage=post_verify .*--unit=compute" "${STUB_LOG}"
}

@test "a sign-in that fails before the second reading fails the unit's post-verify, and the unit is not checked" {
  one_unit
  touch "${MARKS}/expects-post-verify-network" "${MARKS}/fail-sign-in-6"
  deploy_with_role
  [ "${status}" -eq 1 ]
  grep -q "reading-first.tfplan" "${STUB_LOG}"
  ! grep -qE "reading-second.tfplan|stage=post_verify .*--unit=network" "${STUB_LOG}" || false
  grep -q "^| network .* could not sign in | verifies |" "${GITHUB_STEP_SUMMARY}"
}

# --- a state the apply could not save ----------------------------------------

# Writes Terraform's refusal of a push because the state is locked, for the
# unit network. The lock was taken at CREATED by WHO for OPERATION.
state_locked() {
  local created="$1" who="$2" operation="$3"
  cat > "${MARKS}/push-refused-network" << TEXT
╷
│ Error: Error acquiring the state lock
│
│ Lock Info:
│   ID:        ${LOCK_ID}
│   Path:      bucket/network.tfstate
│   Operation: ${operation}
│   Who:       ${who}
│   Version:   1.17.3
│   Created:   ${created} +0000 UTC
│   Info:
╵
TEXT
}
LOCK_ID="6db8701c-a6c1-d633-8bb9-f1719022d082"

# The user and computer that Terraform names in a lock this job takes.
this_job() {
  echo "$(id -un)@$(hostname)"
}

@test "a state an earlier apply left unsaved stops the unit before init, and stays where it is" {
  local file="units/network/errored.tfstate" kind
  for kind in file link folder; do
    case "${kind}" in
      file) echo "earlier state" > "${file}" ;;
      link) ln -s /nonexistent "${file}" ;;
      folder) mkdir "${file}" ;;
    esac
    : > "${GITHUB_STEP_SUMMARY}"
    deploy
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"already holds units/network/errored.tfstate"* ]]
    grep -q "| network | unsaved state found | not run | not run | not run |" "${GITHUB_STEP_SUMMARY}"
    [[ -e "${file}" || -L "${file}" ]]
    rm -r "${file}"
  done
  ! grep -q "^terraform" "${STUB_LOG}" || false
}

@test "an unsaved state that appears after the plan stops the apply" {
  one_unit
  sed -i 's|^stage="" unit=""|[[ "$*" != *--stage=pre_deploy* ]] \|\| echo x > units/network/errored.tfstate\n&|' "${TOOLS}/venv/bin/iltero"
  deploy
  [ "${status}" -eq 1 ]
  ! grep -q "terraform network apply" "${STUB_LOG}" || false
  grep -q "| network | passed | passed | unsaved state found | not run |" "${GITHUB_STEP_SUMMARY}"
}

@test "a state the apply could not save is saved, then read and recorded, and the step fails with the apply's code" {
  one_unit
  touch "${MARKS}/unsaved-state-network"
  deploy
  [ "${status}" -eq 4 ]
  [ "$(cat "${BATS_TEST_TMPDIR}/pushed-network")" = "raw state of network" ]
  run bash -c "grep -oE '^(terraform network [a-z]+|iltero iac check --stage=[a-z_]+.*(--state=|--state-unreadable))' '${STUB_LOG}' | tail -4 | sed -E 's/(check --stage=[a-z_]+).*(--state[a-z=-]+)/\1 \2/' | tr '\n' ','"
  [ "${output}" = "terraform network apply,terraform network state,terraform network show,iltero iac check --stage=post_deploy --state=," ]
  grep -q "| network | passed | passed | apply failed, state saved | passed |" "${GITHUB_STEP_SUMMARY}"
}

@test "the unsaved state leaves the checked-out repository at once, can be read only by the job's user, and is gone when the step ends" {
  one_unit
  touch "${MARKS}/unsaved-state-network"
  deploy
  [ ! -e units/network/errored.tfstate ]
  grep -q "terraform network state push -no-color ${RUNNER_TEMP}/iltero-deploy/production/${STACK_FOLDER}/units/network/errored.tfstate$" "${STUB_LOG}"
  [ "$(cat "${BATS_TEST_TMPDIR}/pushed-mode-network")" = "600" ]
  ! grep -rq "raw state of" "${RUNNER_TEMP}/iltero-deploy" || false
  [[ "${output}" != *"raw state of"* ]]
}

@test "the unsaved state is saved with the credentials of a new sign-in" {
  one_unit
  touch "${MARKS}/unsaved-state-network"
  deploy_with_role
  grep -qx "network state key-4" "${BATS_TEST_TMPDIR}/keys"
}

@test "a state that cannot be saved is never recorded as the state after the apply" {
  one_unit
  touch "${MARKS}/unsaved-state-network" "${MARKS}/expects-post-verify-network"
  echo "Error: cannot overwrite existing state with serial 9" > "${MARKS}/push-refused-network"
  deploy
  [ "${status}" -eq 4 ]
  [ "$(grep -c "terraform network state push" "${STUB_LOG}")" -eq 1 ]
  ! grep -q "terraform network show -json$" "${STUB_LOG}" || false
  ! grep -q -- "-refresh-only" "${STUB_LOG}" || false
  grep -q "iac check --stage=post_deploy .*--state-unreadable" "${STUB_LOG}"
  [[ "${output}" == *"cannot overwrite existing state with serial 9"* ]]
  [[ "${output}" == *"::error::The apply of unit 'network' failed. It may have changed resources, but the action could not confirm that the unit's state was saved,"* ]]
  grep -q "| network | passed | passed | apply failed, state not saved |" "${GITHUB_STEP_SUMMARY}"
  ! grep -rq "raw state of" "${RUNNER_TEMP}/iltero-deploy" || false
}

@test "an apply that logs it could not save the state, and left no file, is not followed by a read of the older state" {
  one_unit
  touch "${MARKS}/unsaved-state-network" "${MARKS}/no-file-network"
  deploy
  [ "${status}" -eq 4 ]
  ! grep -qE "terraform network (state push|show -json$)" "${STUB_LOG}" || false
  grep -q "iac check --stage=post_deploy .*--state-unreadable" "${STUB_LOG}"
  [[ "${output}" == *"::error::The apply of unit 'network' failed. It may have changed resources, but the action could not confirm that the unit's state was saved,"* ]]
  grep -q "| network | passed | passed | apply failed, state not saved |" "${GITHUB_STEP_SUMMARY}"
}

@test "an apply that ended before it could say whether it saved the state is not followed by a read of the state" {
  one_unit
  local mark
  for mark in apply-killed apply-cut-short; do
    : > "${STUB_LOG}"
    : > "${GITHUB_STEP_SUMMARY}"
    touch "${MARKS}/${mark}-network"
    deploy
    [ "${status}" -ne 0 ]
    ! grep -qE "terraform network (state push|show -json$)" "${STUB_LOG}" || false
    grep -q "iac check --stage=post_deploy .*--state-unreadable" "${STUB_LOG}"
    grep -q "apply failed, state not saved" "${GITHUB_STEP_SUMMARY}"
    [[ "${output}" != *"raw state of"* ]]
    rm "${MARKS}/${mark}-network"
  done
}

@test "a failed apply whose log cannot be checked is not followed by a read of the state" {
  one_unit
  touch "${MARKS}/apply-error-network"
  sed -i '2i [[ "$*" != *apply_log.py* ]] || exit 1' "${TOOLS}/venv/bin/python"
  deploy
  [ "${status}" -eq 1 ]
  ! grep -q "terraform network show -json$" "${STUB_LOG}" || false
  grep -q "apply failed, state not saved" "${GITHUB_STEP_SUMMARY}"
}

@test "a state file that Terraform did not say it wrote is not pushed" {
  one_unit
  touch "${MARKS}/apply-error-network"
  sed -i 's|^  log_error "creating bucket"$|&; echo planted > errored.tfstate|' "${TOOLS}/bin/terraform"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Terraform's log does not report a failure to save the state"* ]]
  ! grep -qE "terraform network (state push|show -json$)" "${STUB_LOG}" || false
  [ ! -e units/network/errored.tfstate ]
  grep -q "apply failed, state not saved" "${GITHUB_STEP_SUMMARY}"
}

@test "an unsaved state that is a link is not pushed" {
  one_unit
  touch "${MARKS}/unsaved-state-network"
  sed -i 's|> errored.tfstate$|> elsewhere; ln -s elsewhere errored.tfstate|' "${TOOLS}/bin/terraform"
  deploy
  [ "${status}" -eq 4 ]
  ! grep -q "terraform network state push" "${STUB_LOG}" || false
  grep -q "apply failed, state not saved" "${GITHUB_STEP_SUMMARY}"
}

@test "a failed apply that saved its state pushes nothing" {
  one_unit
  touch "${MARKS}/apply-error-network"
  deploy
  [ "${status}" -eq 1 ]
  ! grep -qE "terraform network (state|force-unlock)" "${STUB_LOG}" || false
  grep -q "| apply failed | passed |" "${GITHUB_STEP_SUMMARY}"
}

@test "the lock the failed apply left is released by its ID, and the state is then saved" {
  one_unit
  touch "${MARKS}/unsaved-state-network"
  state_locked "1970-01-01 00:16:40.080781418" "$(this_job)" OperationTypeApply
  deploy
  [ "${status}" -eq 4 ]
  grep -qx "terraform network force-unlock -no-color -force ${LOCK_ID}" "${STUB_LOG}"
  [ "$(grep -c "terraform network state push" "${STUB_LOG}")" -eq 2 ]
  grep -q "apply failed, state saved" "${GITHUB_STEP_SUMMARY}"
}

@test "a lock that may belong to another run is never released" {
  one_unit
  touch "${MARKS}/unsaved-state-network" "${MARKS}/push-always-refused-network"
  local own="1970-01-01 00:16:40.5" case
  local cases=(
    "1970-01-01 00:16:39.9|$(this_job)|OperationTypeApply"
    "1970-01-01 00:16:41.1|$(this_job)|OperationTypeApply"
    "${own}|someone@$(hostname)|OperationTypeApply"
    "${own}|$(id -un)@elsewhere|OperationTypeApply"
    "${own}|$(this_job)|OperationTypePlan"
    "not a time|$(this_job)|OperationTypeApply"
  )
  for case in "${cases[@]}"; do
    IFS='|' read -r created who operation <<< "${case}"
    state_locked "${created}" "${who}" "${operation}"
    deploy
    [ "${status}" -eq 4 ]
  done
  # Two locks in one message, and a lock whose ID is not one Terraform makes.
  state_locked "${own}" "$(this_job)" OperationTypeApply
  cat "${MARKS}/push-refused-network" "${MARKS}/push-refused-network" > "${MARKS}/twice"
  mv "${MARKS}/twice" "${MARKS}/push-refused-network"
  deploy
  LOCK_ID="-help" state_locked "${own}" "$(this_job)" OperationTypeApply
  deploy
  # The log does not say that this apply failed to release its lock.
  touch "${MARKS}/lock-released-network"
  state_locked "${own}" "$(this_job)" OperationTypeApply
  deploy
  ! grep -q "force-unlock" "${STUB_LOG}" || false
}

@test "another run's lock is not waited for, because that run may save a newer state" {
  one_unit
  touch "${MARKS}/unsaved-state-network"
  state_locked "1970-01-01 00:16:40.5" "someone@elsewhere" OperationTypeApply
  deploy
  [ "${status}" -eq 4 ]
  [ "$(grep -c "terraform network state push" "${STUB_LOG}")" -eq 1 ]
  ! grep -qE "force-unlock|state push .*-lock-timeout" "${STUB_LOG}" || false
  grep -q "apply failed, state not saved" "${GITHUB_STEP_SUMMARY}"
}

@test "a lock that Terraform cannot release leaves the state not saved" {
  one_unit
  touch "${MARKS}/unsaved-state-network" "${MARKS}/fail-force-unlock-network"
  state_locked "1970-01-01 00:16:40.5" "$(this_job)" OperationTypeApply
  deploy
  [ "${status}" -eq 4 ]
  grep -q "force-unlock" "${STUB_LOG}"
  [ "$(grep -c "terraform network state push" "${STUB_LOG}")" -eq 1 ]
  grep -q "apply failed, state not saved" "${GITHUB_STEP_SUMMARY}"
}

@test "saving the state never turns off Terraform's own checks" {
  one_unit
  touch "${MARKS}/unsaved-state-network" "${MARKS}/push-always-refused-network"
  state_locked "1970-01-01 00:16:40.0" "$(this_job)" OperationTypeApply
  deploy
  [ "$(grep -c "terraform network state push" "${STUB_LOG}")" -eq 2 ]
  ! grep "terraform network state push" "${STUB_LOG}" | grep -qE -- "-force|-lock=false" || false
  grep -q "apply failed, state not saved" "${GITHUB_STEP_SUMMARY}"
}

# --- one error for each cause ------------------------------------------------

# Succeeds when the output has COUNT error annotations, without the one that
# says the CLI's own output holds and the one that ends every failed deploy.
errors_before_the_last() {
  [ "$(grep "^::error::" <<< "${output}" | grep -v "^::error::injected by the record$" \
    | grep -vc "^::error::The deploy failed at unit ")" -eq "$1" ] || { echo "${output}"; return 1; }
}

@test "the log says that an apply is running before its messages appear" {
  one_unit
  deploy
  [ "${status}" -eq 0 ]
  local says
  says="$(grep -nxF "Terraform is applying the checked plan of unit 'network'. Its messages appear here when the apply ends." <<< "${output}" | cut -d: -f1)"
  [ -n "${says}" ]
  [ "${says}" -lt "$(grep -nxF "Apply complete! Resources: 1 added." <<< "${output}" | cut -d: -f1)" ]
}

@test "a unit that is not applied is not said to be applying" {
  echo 1 > "${MARKS}/exit-plan-network"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"is applying the checked plan"* ]]
}

@test "a failed apply says that some of its changes may be in place" {
  touch "${MARKS}/apply-error-network"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::The apply of unit 'network' failed. Some of its changes may be in place. Terraform's messages in the log say why."* ]]
  errors_before_the_last 1
}

@test "a failed apply whose post-deploy check does not pass either gets one error" {
  touch "${MARKS}/apply-error-network"
  echo 9 > "${MARKS}/exit-post_deploy-network"
  deploy
  [ "${status}" -eq 1 ]
  errors_before_the_last 1
  [[ "${output}" != *"post-deploy check of unit"* ]]
}

@test "a failed apply whose state was not saved gets one error, and one whose state was saved gets a warning" {
  one_unit
  touch "${MARKS}/unsaved-state-network"
  deploy
  [ "${status}" -eq 4 ]
  [[ "${output}" == *"::warning::The apply of unit 'network' failed, and some of its changes may be in place. Terraform could not save the unit's state, so the action saved it. Terraform's messages in the log say why the apply failed."* ]]
  errors_before_the_last 0
  touch "${MARKS}/no-file-network"
  deploy
  [ "${status}" -eq 4 ]
  [[ "${output}" == *"so the state may not list every change. Before you deploy this unit again: 1. Check for a lock left on the state."* ]]
  errors_before_the_last 1
}

@test "a plan check that does not pass says that the unit was not applied" {
  echo 1 > "${MARKS}/exit-plan-network"
  deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::The CLI's plan check of unit 'network' did not pass, so the unit was not applied in this deploy. The CLI's output in the log says why."* ]]
  errors_before_the_last 1
}

@test "a pre-deploy check that does not pass says that the unit was not applied" {
  echo 3 > "${MARKS}/exit-pre_deploy-network"
  deploy
  [ "${status}" -eq 3 ]
  [[ "${output}" == *"::error::The CLI's pre-deploy check of unit 'network' did not pass, so the unit was not applied in this deploy. The CLI's output in the log says why."* ]]
  errors_before_the_last 1
}

@test "a post-deploy check that does not pass says that the changes stay in place" {
  echo 9 > "${MARKS}/exit-post_deploy-network"
  deploy
  [ "${status}" -eq 9 ]
  [[ "${output}" == *"::error::The CLI's post-deploy check of unit 'network' did not pass. Any change the apply made stays in place. The CLI's output in the log says why."* ]]
  errors_before_the_last 1
}

@test "a post-deploy check that does not pass because the state could not be read gets one error" {
  touch "${MARKS}/fail-state-network"
  deploy
  [ "${status}" -eq 6 ]
  errors_before_the_last 1
  [[ "${output}" != *"post-deploy check of unit"* ]]
}

@test "a state check that does not pass says that the unit was not planned or applied" {
  echo 5 > "${MARKS}/exit-state-network"
  deploy
  [ "${status}" -eq 5 ]
  [[ "${output}" == *"::error::The CLI's state check of unit 'network' did not pass, so the unit was not planned or applied in this deploy. The CLI's output in the log says why."* ]]
  errors_before_the_last 1
}

@test "a post-verify check that does not pass names its unit and says that the changes stay in place" {
  touch "${MARKS}/expects-post-verify-network" "${MARKS}/expects-post-verify-compute"
  echo 7 > "${MARKS}/exit-post_verify-compute"
  deploy
  [ "${status}" -eq 7 ]
  [[ "${output}" == *"::error::The CLI's post-verify check of unit 'compute' did not pass. Any change the apply made stays in place. The CLI's output in the log says why."* ]]
  [[ "${output}" != *"post-verify check of unit 'network' did not pass"* ]]
}

@test "a deploy that passes prints no error of its own" {
  touch "${MARKS}/expects-post-verify-network"
  deploy
  [ "${status}" -eq 0 ]
  errors_before_the_last 0
}

@test "the summary says in a sentence before the table how the deploy ended" {
  local table="| Unit | Plan check | Pre-deploy check | Apply | Post-deploy check | Post-verify check | Record |"
  deploy
  [ "${status}" -eq 0 ]
  [ "$(head -5 "${GITHUB_STEP_SUMMARY}")" = "$(printf '%s\n' "## Iltero deploy: production" "" "Every unit was deployed." "" "${table}")" ]

  : > "${GITHUB_STEP_SUMMARY}"
  touch "${MARKS}/expects-post-verify-network"
  echo 7 > "${MARKS}/exit-post_verify-network"
  deploy
  [ "${status}" -eq 7 ]
  [ "$(sed -n 3p "${GITHUB_STEP_SUMMARY}")" = "Every unit was applied, but the post-verify stage, or the record check after it, failed for one or more units." ]

  # Also when an earlier unit fails post-verify, the unit that stopped the
  # deploy comes first.
  : > "${GITHUB_STEP_SUMMARY}"
  echo 1 > "${MARKS}/exit-plan-compute"
  deploy
  [ "${status}" -eq 1 ]
  [ "$(sed -n 3p "${GITHUB_STEP_SUMMARY}")" = "The deploy failed at unit compute and stopped there. Any unit after it was not deployed." ]
}

@test "in a linked project, the summary says once after the table what passed means, and a local deploy does not" {
  local meaning='"Passed" means the stage did not stop the job. Before the deployment, at the plan and pre-deploy stages, the run'\''s settings on Iltero can let a stage pass with failed or undecided assertions. The record'\''s summary lists them.'
  deploy
  [ "${status}" -eq 0 ]
  [ "$(grep -cxF "${meaning}" "${GITHUB_STEP_SUMMARY}")" -eq 1 ]
  [ "$(grep -n '^| compute |' "${GITHUB_STEP_SUMMARY}" | cut -d: -f1)" -lt "$(grep -nxF "${meaning}" "${GITHUB_STEP_SUMMARY}" | cut -d: -f1)" ]
  [ "$(grep -nxF "${meaning}" "${GITHUB_STEP_SUMMARY}" | cut -d: -f1)" -lt "$(grep -n '^### Summary of <network>' "${GITHUB_STEP_SUMMARY}" | cut -d: -f1)" ]

  : > "${GITHUB_STEP_SUMMARY}"
  touch "${MARKS}/no-pre-deploy-network" "${MARKS}/no-pre-deploy-compute"
  LINKED=false deploy
  [ "${status}" -eq 0 ]
  ! grep -qF '"Passed" means' "${GITHUB_STEP_SUMMARY}" || false
}
