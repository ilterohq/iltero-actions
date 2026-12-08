#!/usr/bin/env bats
#
# Tests for scripts/image/record.sh, the body of the `record-image` action.

load ../test_helper

setup() {
  make_runner
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary.md"
  export ACTIONS_ID_TOKEN_REQUEST_URL="https://token.example/?api-version=2.0"
  export ACTIONS_ID_TOKEN_REQUEST_TOKEN="request-token"
  export LINKED="true"
  export STORE_RECORDS="false"
  export FAIL_ON_FAILED_ASSERTIONS="true"
  IMAGE="registry.example.com/acme/api:1.4.2@sha256:$(printf 'a%.0s' {1..64})"
  export IMAGE
  export APPLICATION="api"
  export UNIT="root"
  : > "${GITHUB_STEP_SUMMARY}"
  RECORD="${REPO_ROOT}/scripts/image/record.sh"
  TOOLS="${RUNNER_TEMP}/iltero-tools"
  export MARKS="${BATS_TEST_TMPDIR}/marks"
  mkdir -p "${TOOLS}/venv/bin" "${MARKS}"
  ln -s "$(command -v python3)" "${TOOLS}/venv/bin/python"

  # A stand-in for the CLI. MARKS/exit-check holds the image check's exit
  # code. The check writes the unit's record. MARKS/in-scope-exit holds the
  # exit code of `record in-scope`, 0 (in scope) when it is not there.
  # MARKS/verify-exit holds the exit code of `record verify`, 0 when it is not
  # there.
  cat > "${TOOLS}/venv/bin/iltero" << 'STUB'
#!/bin/bash
echo "iltero $*" >> "${STUB_LOG}"
case "$1 $2" in
  "config show")
    echo "{\"linked\": ${LINKED}}"
    exit 0
    ;;
  "record in-scope")
    echo "::warning::scope <answer> for $3"
    [[ ! -e "${MARKS}/in-scope-exit" ]] || exit "$(cat "${MARKS}/in-scope-exit")"
    exit 0
    ;;
  "record report")
    echo "### Summary of <${3##*/units/}>"
    exit 0
    ;;
  "record verify")
    echo "trust file: ${ILTERO_OPERATOR_TRUST_FILE:-}" >> "${STUB_LOG}"
    echo "::warning::notes <on the scans> for $3"
    [[ ! -e "${MARKS}/verify-exit" ]] || exit "$(cat "${MARKS}/verify-exit")"
    exit 0
    ;;
esac
unit="" out=""
for arg in "$@"; do
  case "${arg}" in
    --unit=*) unit="${arg#--unit=}" ;;
    --out=*) out="${arg#--out=}" ;;
  esac
done
mkdir -p "${out}/units/${unit}"
touch "${out}/units/${unit}/car.json"
echo "::warning::image <checked> for ${unit}"
[[ ! -e "${MARKS}/exit-check" ]] || exit "$(cat "${MARKS}/exit-check")"
exit 0
STUB
  chmod +x "${TOOLS}/venv/bin/iltero"

  PROJECT="${BATS_TEST_TMPDIR}/project"
  mkdir -p "${PROJECT}"
  cd "${PROJECT}" || return
  echo '{}' > metadata.json
  echo '{}' > index.json
  echo '{}' > provenance.sigstore.json
  echo '<testsuites/>' > junit.xml
  echo '{}' > trivy.json
  echo '{}' > grype.json
  echo '{}' > grype-packages.json
  echo '{}' > trivy-database.json
  echo '{}' > trivy-java-database.json
  mkdir layout
  echo '{}' > before.json
  echo '{}' > pods.json
  echo '{}' > owners.json
  echo '{}' > after.json
  # The name the actions give this project's work folder.
  STACK_FOLDER="$(stack_folder_name)"
  RECORDS="${RUNNER_TEMP}/iltero-image-records/${STACK_FOLDER}"
  DEPLOYMENTS="${RUNNER_TEMP}/iltero-image-deployment-records/production/${STACK_FOLDER}"
  DEPLOYED="registry.example.com/acme/api@sha256:$(printf 'a%.0s' {1..64})"
  CLUSTER="0b6a3c1e-5f2d-4e8a-9c7b-1d2e3f4a5b6c"
}

# Prints the CLI's image check call from the stub log.
check_call() {
  grep "^iltero image check " "${STUB_LOG}"
}

# --- check -------------------------------------------------------------------

@test "check refuses pull_request_target and workflow_run events" {
  local event
  for event in pull_request_target workflow_run; do
    GITHUB_EVENT_NAME="${event}" run "${RECORD}" check plan
    [ "${status}" -eq 1 ]
  done
}

@test "check refuses pull request review events" {
  local event
  for event in pull_request_review pull_request_review_comment; do
    GITHUB_EVENT_NAME="${event}" run "${RECORD}" check plan
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"record-image does not run on ${event} events. Run it on pull_request events, where it checks the image locally."* ]]
  done
}

@test "check accepts push and pull_request events" {
  local event
  for event in push pull_request workflow_dispatch; do
    GITHUB_EVENT_NAME="${event}" run "${RECORD}" check plan
    [ "${status}" -eq 0 ]
  done
}

@test "check refuses an artifact name that is not a valid name" {
  ARTIFACT_NAME="records/../x" run "${RECORD}" check plan
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Invalid artifact name 'records/../x'."* ]]
}

@test "check needs setup" {
  rm "${TOOLS}/venv/bin/iltero"
  run "${RECORD}" check plan
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Run the setup action first"* ]]
}

@test "check refuses an unknown stage" {
  run "${RECORD}" check deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The stage input must be one of: plan pre_deploy post_deploy post_verify. It is 'deploy'."* ]]
}

@test "check refuses an empty stage" {
  run "${RECORD}" check ""
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"It is ''."* ]]
}

@test "check refuses a stage input that names two stages" {
  run "${RECORD}" check "plan pre_deploy"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The stage input must be one of:"* ]]
}

@test "check accepts every stage outside a pull request" {
  local stage
  for stage in plan pre_deploy post_deploy post_verify; do
    run "${RECORD}" check "${stage}"
    [ "${status}" -eq 0 ]
  done
}

@test "on pull_request events, check refuses every stage but plan" {
  local stage
  for stage in pre_deploy post_deploy post_verify; do
    GITHUB_EVENT_NAME=pull_request run "${RECORD}" check "${stage}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"On pull request events, record-image records only the plan stage, checked locally. Record the other stages after the merge, for example on push events."* ]]
  done
}

@test "the script takes one stage" {
  run "${RECORD}" run
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Usage: image/record.sh run STAGE"* ]]
}

@test "run also refuses pull_request_target and workflow_run events" {
  local event
  for event in pull_request_target workflow_run; do
    GITHUB_EVENT_NAME="${event}" run "${RECORD}" run plan
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"Iltero actions do not run on '${event}' events. Run them on pull_request events for a pull request, or after the merge."* ]]
  done
  ! grep -q "^iltero" "${STUB_LOG}" || false
}

@test "run checks the event again" {
  GITHUB_EVENT_NAME=pull_request_review run "${RECORD}" run plan
  [ "${status}" -eq 1 ]
  ! grep -q "^iltero" "${STUB_LOG}" || false
}

# --- the image check ---------------------------------------------------------

@test "a linked project's image is checked in the build run of its application, and sent" {
  run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  check_call | grep -qx -- "iltero image check --stage=plan --image=${IMAGE} --unit=root --out=${RECORDS} --application=api --upload"
}

@test "the given files are passed to the check, each under its own option" {
  BUILD_METADATA=metadata.json IMAGE_INDEX=index.json ATTESTATION=provenance.sigstore.json \
    TEST_REPORTS=$'junit.xml\n' SCANNER_REPORTS=$'trivy trivy.json\ngrype grype.json' run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  check_call | grep -qx -- "iltero image check --stage=plan --build-metadata=metadata.json --image-index=index.json --attestation=provenance.sigstore.json --test-report=junit.xml --scanner=trivy --scanner-report=trivy.json --scanner=grype --scanner-report=grype.json --image=${IMAGE} --unit=root --out=${RECORDS} --application=api --upload"
}

@test "a report of one scanner for each architecture is passed to the check, in the order given" {
  echo '{}' > trivy-linux-arm64.json
  SCANNER_REPORTS=$'trivy trivy.json\ntrivy trivy-linux-arm64.json' run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  check_call | grep -q -- " --scanner=trivy --scanner-report=trivy.json --scanner=trivy --scanner-report=trivy-linux-arm64.json "
}

@test "blank lines and spaces around each line of the report lists are skipped" {
  TEST_REPORTS=$'\n  junit.xml \n\n' SCANNER_REPORTS=$'  trivy   trivy.json  \n\n' run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  check_call | grep -q -- " --test-report=junit.xml --scanner=trivy --scanner-report=trivy.json "
}

@test "a report path that starts with a dash is passed as given" {
  echo '<testsuites/>' > ./-n
  echo '{}' > ./-e
  TEST_REPORTS='-n' SCANNER_REPORTS='trivy -e' run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  check_call | grep -q -- " --test-report=-n --scanner=trivy --scanner-report=-e "
}

@test "the scan files of a local run are passed to the check, each under its own option" {
  LINKED=false APPLICATION="" IMAGE_LAYOUT=layout SCANNER_REPORTS=$'grype grype.json\ntrivy trivy.json' \
    SCANNER_PACKAGE_LISTS=$'\n grype-packages.json \n' VULNERABILITY_DATABASE_METADATA=trivy-database.json \
    JAVA_DATABASE_METADATA=trivy-java-database.json VULNERABILITY_DATABASE_AGE_LIMIT_DAYS=7 run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  check_call | grep -qx -- "iltero image check --stage=plan --image-layout=layout --scanner=grype --scanner-report=grype.json --scanner=trivy --scanner-report=trivy.json --scanner-package-list=grype-packages.json --vulnerability-database-metadata=trivy-database.json --java-database-metadata=trivy-java-database.json --image=${IMAGE} --vulnerability-database-age-limit-days=7 --unit=root --out=${RECORDS}"
}

@test "an empty scan input passes no option to the check" {
  run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  ! check_call | grep -qE -- '--(image-layout|scanner|scanner-report|scanner-package-list|vulnerability-database-metadata|java-database-metadata|vulnerability-database-age-limit-days)=' || false
}

@test "an image-layout input that names no folder is refused before the check" {
  IMAGE_LAYOUT=index.json run "${RECORD}" run plan
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The image-layout input names no folder: 'index.json'."* ]]
  ! check_call || false
}

@test "a database age limit of more than one line is refused before the check" {
  VULNERABILITY_DATABASE_AGE_LIMIT_DAYS=$'7\n--advisory' run "${RECORD}" run plan
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The vulnerability-database-age-limit-days input must be one line"* ]]
  ! check_call || false
}

@test "a scan report line without a known scanner and a path is refused" {
  local line
  for line in "trivy" "clair report.json" "trivy.json"; do
    SCANNER_REPORTS="${line}" run "${RECORD}" run plan
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"Each line of the scanner-reports input must be a scanner (trivy grype), a space and the report's path. One line is '${line}'."* ]]
  done
  ! check_call || false
}

@test "a file input that names no file is refused before the check" {
  local input
  for input in BUILD_METADATA IMAGE_INDEX ATTESTATION TEST_REPORTS SCANNER_PACKAGE_LISTS VULNERABILITY_DATABASE_METADATA JAVA_DATABASE_METADATA; do
    env "${input}=missing.json" "${RECORD}" run plan > "${BATS_TEST_TMPDIR}/out" 2>&1 && false
    grep -q "names no file: 'missing.json'" "${BATS_TEST_TMPDIR}/out"
  done
  SCANNER_REPORTS="trivy missing.json" run "${RECORD}" run plan
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The scanner-reports input names no file: 'missing.json'."* ]]
  ! check_call || false
}

@test "the check's exit code is the step's" {
  local code
  for code in 1 2 3 5 7 8 9; do
    echo "${code}" > "${MARKS}/exit-check"
    run "${RECORD}" run plan
    [ "${status}" -eq "${code}" ]
  done
}

@test "a linked project needs the job's identity token" {
  unset ACTIONS_ID_TOKEN_REQUEST_URL
  run "${RECORD}" run plan
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"id-token: write"* ]]
  ! check_call || false
}

@test "an unlinked project records locally, with no upload and no identity token" {
  unset ACTIONS_ID_TOKEN_REQUEST_URL
  LINKED=false APPLICATION="" run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  check_call | grep -qx -- "iltero image check --stage=plan --image=${IMAGE} --unit=root --out=${RECORDS}"
}

@test "outside a pull request, the application is passed as given, for the CLI to check" {
  LINKED=false run "${RECORD}" run plan
  check_call | grep -q -- " --application=api$"
}

@test "on a pull request, fail-on-failed-assertions true still checks as advice" {
  unset ACTIONS_ID_TOKEN_REQUEST_URL
  FAIL_ON_FAILED_ASSERTIONS=true GITHUB_EVENT_NAME=pull_request run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  check_call | grep -q -- " --local --advisory$"
}

@test "on a pull request, the image is checked locally and as advice, with no application and no upload" {
  unset ACTIONS_ID_TOKEN_REQUEST_URL
  GITHUB_EVENT_NAME=pull_request run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  check_call | grep -qx -- "iltero image check --stage=plan --image=${IMAGE} --unit=root --out=${RECORDS} --local --advisory"
  ! grep -q "config show" "${STUB_LOG}" || false
}

@test "with store-records true, a linked project's image record is kept in the run's artifact store" {
  STORE_RECORDS=true run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  check_call | grep -q -- " --application=api --upload --store$"
}

@test "on a pull request, store-records is not used" {
  unset ACTIONS_ID_TOKEN_REQUEST_URL
  GITHUB_EVENT_NAME=pull_request STORE_RECORDS=true run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  check_call | grep -q -- " --local --advisory$"
  ! check_call | grep -qE -- "--store|--upload" || false
}

@test "in a project without a platform section, store-records is passed on for the CLI to refuse" {
  LINKED=false APPLICATION="" STORE_RECORDS=true run "${RECORD}" run plan
  check_call | grep -q -- "--out=${RECORDS} --store$"
}

@test "a store-records value other than true or false is refused" {
  STORE_RECORDS=yes run "${RECORD}" run plan
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The store-records input must be true or false, not 'yes'."* ]]
  ! check_call || false
}

@test "the image and unit inputs are required" {
  IMAGE="" run "${RECORD}" run plan
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The image input is required for stage plan."* ]]
  UNIT="" run "${RECORD}" run plan
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The unit input is required."* ]]
}

@test "an image or application of more than one line is refused" {
  IMAGE=$'a\nb' run "${RECORD}" run plan
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The image input must be one line, with no tab or other control character."* ]]
  APPLICATION=$'api\n--local' run "${RECORD}" run plan
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The application input must be one line, with no tab or other control character."* ]]
  ! check_call || false
}

@test "a unit name that cannot name a directory is refused" {
  UNIT="../api" run "${RECORD}" run plan
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The unit name '../api' cannot name a directory or a file. Use only letters, digits, '.', '_' and '-', and not '.' or '..' alone."* ]]
}

@test "a unit name that can name a directory goes to the CLI, which applies its own rule for unit names" {
  local name
  for name in Api.v2 -api; do
    : > "${STUB_LOG}"
    UNIT="${name}" run "${RECORD}" run plan
    check_call | grep -qF -- " --unit=${name} "
  done
}

@test "the check runs the evaluator setup installed" {
  cat > "${TOOLS}/venv/bin/iltero" << 'STUB'
#!/bin/bash
echo "opa ${ILTERO_OPA_PATH:-}" >> "${STUB_LOG}"
[[ "$1 $2" != "config show" ]] || echo '{"linked": false}'
STUB
  run "${RECORD}" run plan
  grep -qx "opa ${TOOLS}/bin/opa" "${STUB_LOG}"
}

# --- summary -----------------------------------------------------------------

@test "the summary names the unit and image, then shows the record's summary as the CLI wrote it, in place of the check's output" {
  run "${RECORD}" run plan
  grep -q "^## Iltero image record: root, plan$" "${GITHUB_STEP_SUMMARY}"
  grep -qx "iltero record report ${RECORDS}/units/root --summary" "${STUB_LOG}"
  grep -qx "### Summary of <root>" "${GITHUB_STEP_SUMMARY}"
  ! grep -q "<summary>root: image check, plan</summary>" "${GITHUB_STEP_SUMMARY}" || false
}

@test "a unit with no record shows the check's output with HTML escaped" {
  sed -i.bak 's|^touch "${out}/units/${unit}/car.json"$|:|' "${TOOLS}/venv/bin/iltero"
  echo 1 > "${MARKS}/exit-check"
  run "${RECORD}" run plan
  grep -q "<summary>root: image check, plan</summary>" "${GITHUB_STEP_SUMMARY}"
  grep -q "image &lt;checked&gt; for root" "${GITHUB_STEP_SUMMARY}"
  ! grep -q "record report" "${STUB_LOG}" || false
}

@test "a line of the CLI's output cannot act as a workflow command" {
  run "${RECORD}" run plan
  commands_paused_around "::warning::image <checked> for root"
}

# --- records directory and artifact ------------------------------------------

@test "by default the records go to their own folder, apart from record-iac's" {
  run "${RECORD}" run plan
  grep -qx "records-directory=${RECORDS}" "${GITHUB_OUTPUT}"
}

@test "a relative records directory is given to the upload as an absolute path" {
  RECORDS_DIRECTORY="records" run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  grep -qx "records-directory=${PROJECT}/records" "${GITHUB_OUTPUT}"
  check_call | grep -q -- "--out=${PROJECT}/records "
}

@test "the records artifact is named after the unit unless a name is given" {
  UNIT=api run "${RECORD}" run plan
  grep -qx "artifact-name=iltero-image-records-api-attempt-1" "${GITHUB_OUTPUT}"
  : > "${GITHUB_OUTPUT}"
  ARTIFACT_NAME="api-image" run "${RECORD}" run plan
  grep -qx "artifact-name=api-image-attempt-1" "${GITHUB_OUTPUT}"
}

# --- deployment stages -------------------------------------------------------

@test "in an unlinked project, pre_deploy checks the image to deploy locally, in the given environment, with no identity token" {
  unset ACTIONS_ID_TOKEN_REQUEST_URL
  LINKED=false IMAGE="${DEPLOYED}" APPLICATION="" ENVIRONMENT=production run "${RECORD}" run pre_deploy
  [ "${status}" -eq 0 ]
  check_call | grep -qx -- "iltero image check --stage=pre_deploy --image=${DEPLOYED} --environment=production --unit=root --out=${DEPLOYMENTS}"
}

@test "post_deploy reports the deployed image, into the same records directory" {
  LINKED=false ENVIRONMENT=production IMAGE="${DEPLOYED}" APPLICATION="" run "${RECORD}" run post_deploy
  [ "${status}" -eq 0 ]
  check_call | grep -qx -- "iltero image check --stage=post_deploy --image=${DEPLOYED} --environment=production --unit=root --out=${DEPLOYMENTS}"
}

@test "in a linked project, each deployment stage runs in the image deploy run of its application and environment, and is sent" {
  IMAGE="${DEPLOYED}" ENVIRONMENT=production run "${RECORD}" run pre_deploy
  [ "${status}" -eq 0 ]
  check_call | grep -qx -- "iltero image check --stage=pre_deploy --image=${DEPLOYED} --environment=production --unit=root --out=${DEPLOYMENTS} --application=api --upload"
  : > "${STUB_LOG}"
  IMAGE="${DEPLOYED}" ENVIRONMENT=production run "${RECORD}" run post_deploy
  [ "${status}" -eq 0 ]
  check_call | grep -qx -- "iltero image check --stage=post_deploy --image=${DEPLOYED} --environment=production --unit=root --out=${DEPLOYMENTS} --application=api --upload"
  : > "${STUB_LOG}"
  IMAGE="" CLUSTER_ID="${CLUSTER}" WORKLOAD_BEFORE_PODS_LISTING=before.json PODS=pods.json \
    ENVIRONMENT=production WORKLOAD_AFTER_PODS_LISTING=after.json run "${RECORD}" run post_verify
  [ "${status}" -eq 0 ]
  check_call | grep -q -- " --environment=production --unit=root --out=${DEPLOYMENTS} --application=api --upload$"
}

@test "in a linked project, a deployment stage needs the job's identity token" {
  unset ACTIONS_ID_TOKEN_REQUEST_URL
  local stage
  for stage in pre_deploy post_deploy; do
    IMAGE="${DEPLOYED}" ENVIRONMENT=production run "${RECORD}" run "${stage}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"id-token: write"* ]]
  done
  IMAGE="" CLUSTER_ID="${CLUSTER}" WORKLOAD_BEFORE_PODS_LISTING=before.json PODS=pods.json \
    ENVIRONMENT=production WORKLOAD_AFTER_PODS_LISTING=after.json run "${RECORD}" run post_verify
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"id-token: write"* ]]
  ! check_call || false
}

@test "with store-records true, a linked project's deployment records are kept in the run's artifact store" {
  local stage
  for stage in pre_deploy post_deploy; do
    STORE_RECORDS=true IMAGE="${DEPLOYED}" ENVIRONMENT=production run "${RECORD}" run "${stage}"
    [ "${status}" -eq 0 ]
  done
  STORE_RECORDS=true IMAGE="" CLUSTER_ID="${CLUSTER}" WORKLOAD_BEFORE_PODS_LISTING=before.json PODS=pods.json \
    ENVIRONMENT=production WORKLOAD_AFTER_PODS_LISTING=after.json run "${RECORD}" run post_verify
  [ "${status}" -eq 0 ]
  [ "$(check_call | grep -c -- " --application=api --upload --store$")" -eq 3 ]
}

@test "in a linked project, with fail-on-failed-assertions false, --advisory is passed on at a deployment stage, for the CLI to refuse" {
  FAIL_ON_FAILED_ASSERTIONS=false IMAGE="${DEPLOYED}" ENVIRONMENT=production run "${RECORD}" run pre_deploy
  check_call | grep -q -- " --application=api --advisory --upload$"
}

@test "post_verify passes the cluster and the four readings of the workload" {
  LINKED=false IMAGE="" APPLICATION="" CLUSTER_ID="${CLUSTER}" WORKLOAD_BEFORE_PODS_LISTING=before.json PODS=pods.json \
    ENVIRONMENT=production POD_OWNERS=owners.json WORKLOAD_AFTER_PODS_LISTING=after.json run "${RECORD}" run post_verify
  [ "${status}" -eq 0 ]
  check_call | grep -qx -- "iltero image check --stage=post_verify --workload-before-pods-listing=before.json --pods=pods.json --pod-owners=owners.json --workload-after-pods-listing=after.json --cluster-id=${CLUSTER} --environment=production --unit=root --out=${DEPLOYMENTS}"
}

@test "post_verify leaves pod-owners out when it is not given, for the CLI to decide by the workload's kind" {
  IMAGE="" APPLICATION="" CLUSTER_ID="${CLUSTER}" WORKLOAD_BEFORE_PODS_LISTING=before.json PODS=pods.json \
    ENVIRONMENT=production WORKLOAD_AFTER_PODS_LISTING=after.json run "${RECORD}" run post_verify
  [ "${status}" -eq 0 ]
  ! check_call | grep -q -- "--pod-owners" || false
}

# Runs the post_verify stage with the cluster and the readings of the workload.
run_post_verify() {
  IMAGE="" CLUSTER_ID="${CLUSTER}" WORKLOAD_BEFORE_PODS_LISTING=before.json PODS=pods.json \
    ENVIRONMENT=production WORKLOAD_AFTER_PODS_LISTING=after.json run "${RECORD}" run post_verify
}

@test "a linked post_verify that the record leaves out reads not required in the summary" {
  echo 3 > "${MARKS}/in-scope-exit"
  run_post_verify
  [ "${status}" -eq 0 ]
  grep -qx "iltero record in-scope ${DEPLOYMENTS}/units/root --stage=post_verify" "${STUB_LOG}"
  [ "$(grep -E "^iltero (image check|record in-scope) " "${STUB_LOG}" | cut -d" " -f2-3)" == $'image check\nrecord in-scope' ]
  grep -q "^Result: not required\.$" "${GITHUB_STEP_SUMMARY}"
  grep -qx "### Summary of <root>" "${GITHUB_STEP_SUMMARY}"
}

@test "the CLI's answer to whether the record requires post_verify is shown with workflow commands paused" {
  echo 3 > "${MARKS}/in-scope-exit"
  run_post_verify
  [ "${status}" -eq 0 ]
  commands_paused_around "::warning::scope <answer> for ${DEPLOYMENTS}/units/root"
}

@test "a linked post_verify that the record requires reads passed in the summary" {
  run_post_verify
  [ "${status}" -eq 0 ]
  grep -q "^iltero record in-scope " "${STUB_LOG}"
  grep -q "^Result: passed\.$" "${GITHUB_STEP_SUMMARY}"
}

@test "a linked post_verify that fails does not ask whether the record requires the stage" {
  echo 2 > "${MARKS}/exit-check"
  run_post_verify
  [ "${status}" -eq 2 ]
  ! grep -q "record in-scope" "${STUB_LOG}" || false
  grep -q "^Result: failed\.$" "${GITHUB_STEP_SUMMARY}"
}

@test "a linked post_verify that passed fails when the CLI then says the record does not verify" {
  echo 9 > "${MARKS}/in-scope-exit"
  run_post_verify
  [ "${status}" -eq 9 ]
  [[ "${output}" == *"The CLI could not say whether the record of unit 'root' requires the post-verify stage."* ]]
  grep -q "^Result: record does not verify\.$" "${GITHUB_STEP_SUMMARY}"
}

@test "a linked post_verify that passed fails when the CLI then cannot read the record" {
  echo 5 > "${MARKS}/in-scope-exit"
  run_post_verify
  [ "${status}" -eq 5 ]
  grep -q "^Result: record unreadable\.$" "${GITHUB_STEP_SUMMARY}"
}

@test "a post_verify in a project not linked to the server does not ask whether the record requires the stage" {
  LINKED=false APPLICATION="" run_post_verify
  [ "${status}" -eq 0 ]
  ! grep -q "record in-scope" "${STUB_LOG}" || false
  grep -q "^Result: passed\.$" "${GITHUB_STEP_SUMMARY}"
}

@test "a linked pre_deploy or post_deploy does not ask whether the record requires the stage" {
  local stage
  for stage in pre_deploy post_deploy; do
    IMAGE="${DEPLOYED}" ENVIRONMENT=production run "${RECORD}" run "${stage}"
    [ "${status}" -eq 0 ]
  done
  ! grep -q "record in-scope" "${STUB_LOG}" || false
}

@test "every deployment stage needs the environment" {
  local stage
  for stage in pre_deploy post_deploy post_verify; do
    IMAGE="${DEPLOYED}" CLUSTER_ID="${CLUSTER}" WORKLOAD_BEFORE_PODS_LISTING=before.json PODS=pods.json \
      WORKLOAD_AFTER_PODS_LISTING=after.json run "${RECORD}" run "${stage}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"The environment input is required for stage ${stage}."* ]]
  done
  ! check_call || false
}

@test "each deployment stage needs its own inputs" {
  ENVIRONMENT=production IMAGE="" run "${RECORD}" run pre_deploy
  [[ "${output}" == *"The image input is required for stage pre_deploy."* ]]
  ENVIRONMENT=production IMAGE="" run "${RECORD}" run post_deploy
  [[ "${output}" == *"The image input is required for stage post_deploy."* ]]
  local input
  for input in CLUSTER_ID WORKLOAD_BEFORE_PODS_LISTING PODS WORKLOAD_AFTER_PODS_LISTING; do
    env ENVIRONMENT=production IMAGE="" CLUSTER_ID="${CLUSTER}" WORKLOAD_BEFORE_PODS_LISTING=before.json PODS=pods.json \
      WORKLOAD_AFTER_PODS_LISTING=after.json "${input}=" "${RECORD}" run post_verify > "${BATS_TEST_TMPDIR}/out" 2>&1 && false
    grep -q "input is required for stage post_verify." "${BATS_TEST_TMPDIR}/out"
  done
  ! check_call || false
}

@test "a reading of the workload that names no file is refused before the check" {
  IMAGE="" CLUSTER_ID="${CLUSTER}" WORKLOAD_BEFORE_PODS_LISTING=before.json PODS=missing.json \
    ENVIRONMENT=production WORKLOAD_AFTER_PODS_LISTING=after.json run "${RECORD}" run post_verify
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The pods input names no file: 'missing.json'."* ]]
  ! check_call || false
}

@test "an environment or cluster id of more than one line is refused" {
  IMAGE="${DEPLOYED}" ENVIRONMENT=$'production\n--local' run "${RECORD}" run pre_deploy
  [[ "${output}" == *"The environment input must be one line, with no tab or other control character."* ]]
  IMAGE="" CLUSTER_ID=$'a\nb' WORKLOAD_BEFORE_PODS_LISTING=before.json PODS=pods.json \
    ENVIRONMENT=production WORKLOAD_AFTER_PODS_LISTING=after.json run "${RECORD}" run post_verify
  [[ "${output}" == *"The cluster-id input must be one line, with no tab or other control character."* ]]
  ! check_call || false
}

@test "inputs a deployment stage does not take are passed on for the CLI to refuse" {
  LINKED=false ENVIRONMENT=production IMAGE="${DEPLOYED}" BUILD_METADATA=metadata.json STORE_RECORDS=true run "${RECORD}" run pre_deploy
  check_call | grep -q -- "--build-metadata=metadata.json "
  check_call | grep -q -- " --application=api --store$"
  ! check_call | grep -q -- "--upload" || false
  : > "${STUB_LOG}"
  IMAGE="${DEPLOYED}" CLUSTER_ID="${CLUSTER}" WORKLOAD_BEFORE_PODS_LISTING=before.json PODS=pods.json \
    ENVIRONMENT=production WORKLOAD_AFTER_PODS_LISTING=after.json run "${RECORD}" run post_verify
  check_call | grep -q -- " --image=${DEPLOYED} "
  : > "${STUB_LOG}"
  ENVIRONMENT=production run "${RECORD}" run plan
  check_call | grep -q -- " --environment=production "
}

@test "with fail-on-failed-assertions false, pre_deploy checks as advice" {
  LINKED=false ENVIRONMENT=production IMAGE="${DEPLOYED}" APPLICATION="" FAIL_ON_FAILED_ASSERTIONS=false run "${RECORD}" run pre_deploy
  [ "${status}" -eq 0 ]
  check_call | grep -q -- "--out=${DEPLOYMENTS} --advisory$"
}

@test "with fail-on-failed-assertions false, plan in a project that is not linked checks as advice, and sends nothing" {
  LINKED=false APPLICATION="" FAIL_ON_FAILED_ASSERTIONS=false run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  check_call | grep -q -- " --advisory$"
  ! check_call | grep -qE -- '--upload|--store|--application' || false
}

@test "with fail-on-failed-assertions false, --advisory is passed on at every stage, for the CLI to refuse where it does not apply" {
  FAIL_ON_FAILED_ASSERTIONS=false run "${RECORD}" run plan
  check_call | grep -q -- " --application=api --advisory --upload$"
}

@test "the summary says when a stage was checked as advice" {
  ENVIRONMENT=production IMAGE="${DEPLOYED}" APPLICATION="" FAIL_ON_FAILED_ASSERTIONS=false run "${RECORD}" run pre_deploy
  grep -q "^Result: checked as advice\. Any failed or undecided assertions are listed below, and they do not fail the step\.$" "${GITHUB_STEP_SUMMARY}"
  : > "${GITHUB_STEP_SUMMARY}"
  GITHUB_EVENT_NAME=pull_request run "${RECORD}" run plan
  grep -q "^Result: checked as advice\. Any failed or undecided assertions are listed below, and they do not fail the step\.$" "${GITHUB_STEP_SUMMARY}"
  : > "${GITHUB_STEP_SUMMARY}"
  ENVIRONMENT=production IMAGE="${DEPLOYED}" APPLICATION="" run "${RECORD}" run pre_deploy
  grep -q "^Result: passed\.$" "${GITHUB_STEP_SUMMARY}"
}

@test "a failed stage checked as advice shows only that it failed" {
  echo 2 > "${MARKS}/exit-check"
  ENVIRONMENT=production IMAGE="${DEPLOYED}" APPLICATION="" FAIL_ON_FAILED_ASSERTIONS=false run "${RECORD}" run pre_deploy
  grep -q "^Result: failed\.$" "${GITHUB_STEP_SUMMARY}"
}

@test "a fail-on-failed-assertions value other than true or false is refused" {
  ENVIRONMENT=production IMAGE="${DEPLOYED}" FAIL_ON_FAILED_ASSERTIONS=yes run "${RECORD}" run pre_deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The fail-on-failed-assertions input must be true or false, not 'yes'."* ]]
  ! check_call || false
}

@test "a deployment stage's exit code is the step's" {
  local code
  for code in 1 2 3 5; do
    echo "${code}" > "${MARKS}/exit-check"
    ENVIRONMENT=production IMAGE="${DEPLOYED}" run "${RECORD}" run post_deploy
    [ "${status}" -eq "${code}" ]
  done
}

@test "a deployment's environment that cannot name a directory is refused before anything is written" {
  local name
  for name in .. . a/b ../x; do
    : > "${GITHUB_OUTPUT}"
    ENVIRONMENT="${name}" IMAGE="${DEPLOYED}" ARTIFACT_NAME=records run "${RECORD}" run pre_deploy
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"cannot name a directory or a file"* ]]
    ! grep -q "^records-directory=" "${GITHUB_OUTPUT}" || false
  done
  ! check_call || false
}

@test "a deployment's environment with a space is refused before anything runs" {
  ENVIRONMENT="prod env" IMAGE="${DEPLOYED}" run "${RECORD}" run pre_deploy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot name a directory or a file. Use only letters, digits"* ]]
}

@test "a deployment's records and artifact are apart from the build's" {
  ENVIRONMENT=production IMAGE="${DEPLOYED}" UNIT=api run "${RECORD}" run pre_deploy
  grep -qx "records-directory=${DEPLOYMENTS}" "${GITHUB_OUTPUT}"
  grep -qx "artifact-name=iltero-image-deployment-records-production-api-attempt-1" "${GITHUB_OUTPUT}"
}

@test "the summary of a deployment stage names the stage, the image and the environment" {
  IMAGE="${DEPLOYED}" ENVIRONMENT=production run "${RECORD}" run pre_deploy
  grep -q "^## Iltero image record: root, pre-deploy$" "${GITHUB_STEP_SUMMARY}"
  grep -q "^Environment: production\.$" "${GITHUB_STEP_SUMMARY}"
  grep -qx "### Summary of <root>" "${GITHUB_STEP_SUMMARY}"
}

@test "the action passes every input to the script" {
  local input
  grep -qF "image/record.sh\" check \"\${STAGE}\"" "${REPO_ROOT}/record-image/action.yml"
  grep -qF "image/record.sh\" run \"\${STAGE}\"" "${REPO_ROOT}/record-image/action.yml"
  for input in STAGE IMAGE APPLICATION ENVIRONMENT UNIT BUILD_METADATA IMAGE_INDEX IMAGE_LAYOUT ATTESTATION TEST_REPORTS SCANNER_REPORTS SCANNER_PACKAGE_LISTS VULNERABILITY_DATABASE_METADATA JAVA_DATABASE_METADATA VULNERABILITY_DATABASE_AGE_LIMIT_DAYS CLUSTER_ID WORKLOAD_BEFORE_PODS_LISTING PODS POD_OWNERS WORKLOAD_AFTER_PODS_LISTING RECORDS_DIRECTORY ARTIFACT_NAME STORE_RECORDS FAIL_ON_FAILED_ASSERTIONS; do
    grep -qE "^        ${input}: \\$\\{\\{ inputs\\.[a-z-]+ \\}\\}$" "${REPO_ROOT}/record-image/action.yml"
  done
  for input in stage environment image-layout scanner-reports scanner-package-lists vulnerability-database-metadata java-database-metadata vulnerability-database-age-limit-days cluster-id workload-before-pods-listing pods pod-owners workload-after-pods-listing fail-on-failed-assertions; do
    grep -qx "        $(echo "${input}" | tr 'a-z-' 'A-Z_'): \${{ inputs.${input} }}" "${REPO_ROOT}/record-image/action.yml"
  done
}

@test "a records directory that looks like an option is a directory in the project" {
  local name
  for name in -- - -e; do
    : > "${GITHUB_OUTPUT}"
    RECORDS_DIRECTORY="${name}" run "${RECORD}" run plan
    [ "${status}" -eq 0 ]
    grep -qx -- "records-directory=${PROJECT}/${name}" "${GITHUB_OUTPUT}"
  done
}

@test "each stack has its own default records folder" {
  run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  grep -qx "records-directory=${RECORDS}" "${GITHUB_OUTPUT}"
  mkdir -p "${BATS_TEST_TMPDIR}/second-project"
  cp "${PROJECT}"/*.json "${BATS_TEST_TMPDIR}/second-project/"
  cd "${BATS_TEST_TMPDIR}/second-project"
  : > "${GITHUB_OUTPUT}"
  run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  grep -qx "records-directory=${RUNNER_TEMP}/iltero-image-records/$(stack_folder_name)" "${GITHUB_OUTPUT}"
  [ "$(stack_folder_name)" != "${STACK_FOLDER}" ]
}

# --- record verify -----------------------------------------------------------

# Runs the plan stage in a project not linked to the server.
run_local_plan() {
  LINKED=false APPLICATION="" run "${RECORD}" run plan
}

@test "in a local run, after the check, the CLI verifies the unit's record, and its notes are in the summary with workflow commands paused" {
  run_local_plan
  [ "${status}" -eq 0 ]
  grep -qx "iltero record verify ${RECORDS}/units/root" "${STUB_LOG}"
  [ "$(grep -E "^iltero (image check|record verify) " "${STUB_LOG}" | cut -d" " -f2-3)" == $'image check\nrecord verify' ]
  [ "$(grep -n "^### Summary of <root>$" "${GITHUB_STEP_SUMMARY}" | cut -d: -f1)" -lt "$(grep -n "<summary>root: record verify</summary>" "${GITHUB_STEP_SUMMARY}" | cut -d: -f1)" ]
  grep -q "notes &lt;on the scans&gt; for ${RECORDS}/units/root" "${GITHUB_STEP_SUMMARY}"
  commands_paused_around "::warning::notes <on the scans> for ${RECORDS}/units/root"
  grep -q "^Result: passed\.$" "${GITHUB_STEP_SUMMARY}"
}

@test "on a pull request, the CLI verifies the unit's record, and a record that does not verify fails the step" {
  GITHUB_EVENT_NAME=pull_request run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  grep -qx "iltero record verify ${RECORDS}/units/root" "${STUB_LOG}"
  echo 9 > "${MARKS}/verify-exit"
  GITHUB_EVENT_NAME=pull_request run "${RECORD}" run plan
  [ "${status}" -eq 9 ]
  grep -q "^Result: record does not verify\.$" "${GITHUB_STEP_SUMMARY}"
}

@test "in a tracked run, the record is verified at every stage, and one that does not verify fails the step" {
  run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  local stage
  for stage in pre_deploy post_deploy; do
    IMAGE="${DEPLOYED}" ENVIRONMENT=production run "${RECORD}" run "${stage}"
    [ "${status}" -eq 0 ]
  done
  run_post_verify
  [ "${status}" -eq 0 ]
  [ "$(grep -c "^iltero record verify " "${STUB_LOG}")" -eq 4 ]
  echo 9 > "${MARKS}/verify-exit"
  run "${RECORD}" run plan
  [ "${status}" -eq 9 ]
  grep -q "^Result: record does not verify\.$" "${GITHUB_STEP_SUMMARY}"
}

@test "in a local run, the record is verified after a check that failed, was undecided or did not run every required check" {
  local code
  for code in 1 3 6; do
    : > "${STUB_LOG}"
    echo "${code}" > "${MARKS}/exit-check"
    run_local_plan
    [ "${status}" -eq "${code}" ]
    grep -q "^iltero record verify " "${STUB_LOG}"
  done
}

@test "in a local run, the record is not verified after a check that wrote no record" {
  local code
  for code in 2 4 5 7 8 9; do
    : > "${STUB_LOG}"
    : > "${GITHUB_STEP_SUMMARY}"
    echo "${code}" > "${MARKS}/exit-check"
    run_local_plan
    [ "${status}" -eq "${code}" ]
    ! grep -q "record verify" "${STUB_LOG}" || false
    ! grep -q "<summary>root: record verify</summary>" "${GITHUB_STEP_SUMMARY}" || false
  done
}

@test "in a local run, a check that passed fails when its record does not verify" {
  echo 9 > "${MARKS}/verify-exit"
  run_local_plan
  [ "${status}" -eq 9 ]
  [[ "${output}" == *"The CLI could not verify the record of unit 'root'. Its output above, and in the job summary, says why."* ]]
  grep -q "^Result: record does not verify\.$" "${GITHUB_STEP_SUMMARY}"
}

@test "in a local run, a check that passed fails when the CLI cannot read its record" {
  echo 5 > "${MARKS}/verify-exit"
  run_local_plan
  [ "${status}" -eq 5 ]
  grep -q "^Result: record unreadable\.$" "${GITHUB_STEP_SUMMARY}"
}

@test "in a local run, a check checked as advice fails when its record does not verify" {
  echo 9 > "${MARKS}/verify-exit"
  FAIL_ON_FAILED_ASSERTIONS=false run_local_plan
  [ "${status}" -eq 9 ]
  grep -q "^Result: record does not verify\.$" "${GITHUB_STEP_SUMMARY}"
}

@test "in a local run, a check that failed, was undecided or did not run every required check takes the code and result of a record that does not verify" {
  local code
  for code in 1 3 6; do
    : > "${GITHUB_STEP_SUMMARY}"
    echo "${code}" > "${MARKS}/exit-check"
    echo 9 > "${MARKS}/verify-exit"
    run_local_plan
    [ "${status}" -eq 9 ]
    grep -q "^Result: record does not verify\.$" "${GITHUB_STEP_SUMMARY}"
  done
}

@test "in a local run, each deployment stage verifies the unit's record in its environment's records directory" {
  local stage
  for stage in pre_deploy post_deploy; do
    : > "${STUB_LOG}"
    LINKED=false APPLICATION="" IMAGE="${DEPLOYED}" ENVIRONMENT=production run "${RECORD}" run "${stage}"
    [ "${status}" -eq 0 ]
    grep -qx "iltero record verify ${DEPLOYMENTS}/units/root" "${STUB_LOG}"
  done
  : > "${STUB_LOG}"
  LINKED=false APPLICATION="" run_post_verify
  [ "${status}" -eq 0 ]
  grep -qx "iltero record verify ${DEPLOYMENTS}/units/root" "${STUB_LOG}"
}

@test "record verify gets no operator trust file, even one the job set" {
  ILTERO_OPERATOR_TRUST_FILE=/elsewhere/trust.json run_local_plan
  [ "${status}" -eq 0 ]
  grep -qx "trust file: " "${STUB_LOG}"
}

@test "in a tracked run, the verify output is in the summary only when the record does not verify" {
  run "${RECORD}" run plan
  [ "${status}" -eq 0 ]
  ! grep -q "<summary>root: record verify</summary>" "${GITHUB_STEP_SUMMARY}" || false
  echo 9 > "${MARKS}/verify-exit"
  run "${RECORD}" run plan
  grep -q "<summary>root: record verify</summary>" "${GITHUB_STEP_SUMMARY}"
}
