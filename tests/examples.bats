#!/usr/bin/env bats
#
# The reference workflows under examples/ are what repository owners copy.
# Every action, input and output they use must exist.

# The tests match the examples' expressions and shell text as written,
# including lines that end in a backslash.
# shellcheck disable=SC1003,SC2016

load test_helper

# Prints one line per Iltero step of a workflow: "<id> <action> <input>...".
# A step without an id prints "-" as its id. The setup action, at the
# repository's root, prints "." as its action.
iltero_steps() {
  awk '
    function flush() { if (action != "") print (id == "" ? "-" : id), action, inputs; id = ""; action = ""; inputs = ""; in_with = 0 }
    /^      - / { flush() }
    /^      (- |  )id: / { sub(/.*id: */, ""); id = $0 }
    /^      (- |  )uses: ilterohq\/iltero-actions@/ { action = "." }
    /^      (- |  )uses: ilterohq\/iltero-actions\// { line = $0; sub(/.*iltero-actions\//, "", line); sub(/@.*/, "", line); action = line }
    /^        with:/ { in_with = 1; next }
    in_with && /^          [a-z-]+:/ { key = $1; sub(/:$/, "", key); inputs = inputs " " key; next }
    in_with && !/^          / { in_with = 0 }
    /^  [a-z-]+:$/ { flush() }
    END { flush() }
  ' "$1"
}

# Prints the names declared in one section (inputs or outputs) of an action.
declared() {
  awk -v section="$2" '
    $0 ~ "^" section ":" { inside = 1; next }
    inside && /^[a-z]/ { inside = 0 }
    inside && /^  [a-z-]+:$/ { name = $1; sub(/:$/, "", name); print name }
  ' "${REPO_ROOT}/$1/action.yml"
}

# Prints the inputs of an action marked required: true.
required_inputs() {
  awk '
    /^inputs:/ { inside = 1; next }
    inside && /^[a-z]/ { inside = 0 }
    inside && /^  [a-z-]+:$/ { name = $1; sub(/:$/, "", name) }
    inside && /^    required: true/ { print name }
  ' "${REPO_ROOT}/$1/action.yml"
}

examples() {
  ls "${REPO_ROOT}"/examples/*/*.yml
}

@test "the reference workflows exist" {
  [ -f "${REPO_ROOT}/examples/iac/tracked-deploy.yml" ]
  [ -f "${REPO_ROOT}/examples/iac/preview.yml" ]
  [ -f "${REPO_ROOT}/examples/iac/deploy.yml" ]
  [ -f "${REPO_ROOT}/examples/iac/tracked-own-terraform.yml" ]
  [ -f "${REPO_ROOT}/examples/iac/own-terraform.yml" ]
  [ -f "${REPO_ROOT}/examples/image/build.yml" ]
  [ -f "${REPO_ROOT}/examples/image/tracked-build.yml" ]
  [ -f "${REPO_ROOT}/examples/image/deployment.yml" ]
  [ -f "${REPO_ROOT}/examples/image/tracked-deployment.yml" ]
}

@test "every Iltero action an example uses exists" {
  local file id action inputs
  for file in $(examples); do
    while read -r id action inputs; do
      [ -f "${REPO_ROOT}/${action}/action.yml" ] || { echo "${file}: no action '${action}'"; false; }
    done < <(iltero_steps "${file}")
  done
}

@test "every input an example passes is declared, and every required input is passed" {
  local file id action inputs input
  for file in $(examples); do
    while read -r id action inputs; do
      for input in ${inputs}; do
        declared "${action}" inputs | grep -qx "${input}" || { echo "${file}: ${action} has no input '${input}'"; false; }
      done
      for input in $(required_inputs "${action}"); do
        [[ " ${inputs} " == *" ${input} "* ]] || { echo "${file}: ${action} needs input '${input}'"; false; }
      done
    done < <(iltero_steps "${file}")
  done
}

# Prints the step of a workflow whose id is ID, from its "- id:" line to the
# next step.
run_step() {
  awk -v id="$2" '
    /^      - / { inside = ($0 == "      - id: " id) }
    inside { print }
  ' "$1"
}

@test "every step output an example reads is declared by that step's action, or written by its own run step" {
  local file reference id output action
  for file in $(examples); do
    while read -r reference; do
      id="$(echo "${reference}" | cut -d. -f2)"
      output="$(echo "${reference}" | cut -d. -f4)"
      action="$(iltero_steps "${file}" | awk -v id="${id}" '$1 == id { print $2; exit }')"
      if [ -z "${action}" ]; then
        # A one-line output, or a multi-line one between random delimiters.
        run_step "${file}" "${id}" | grep -qE "echo \"${output}=.*>> \"\\$\\{GITHUB_OUTPUT\}\"$|echo \"${output}<<\\$\\{delimiter\}\"$" \
          || { echo "${file}: no run step '${id}' writes output '${output}'"; false; }
        continue
      fi
      declared "${action}" outputs | grep -qx "${output}" || { echo "${file}: ${action} has no output '${output}'"; false; }
    done < <(grep -oE 'steps\.[a-z-]+\.outputs\.[a-z-]+' "${file}" | sort -u)
  done
}

@test "every example grants no permission at the workflow level" {
  local file
  for file in $(examples); do
    grep -qx 'permissions: {}' "${file}" || { echo "${file}"; false; }
  done
}

@test "every checkout in an example leaves no credentials in the checked-out repository" {
  local file
  for file in $(examples); do
    [ "$(grep -c 'actions/checkout@' "${file}")" -eq "$(grep -A2 'actions/checkout@' "${file}" | grep -cx '          persist-credentials: false')" ] || { echo "${file}"; false; }
  done
}

@test "every Iltero action in an example is pinned to the same commit" {
  local file
  for file in $(examples); do
    run bash -c "grep -oE 'ilterohq/iltero-actions(/[a-z-]+)?@[0-9a-f]{40}' '${file}' | cut -d@ -f2 | sort -u | wc -l"
    [ "${output//[[:space:]]/}" = "1" ]
  done
}

@test "the deploy workflows grant only contents: read and id-token: write" {
  local file
  for file in iac/deploy.yml iac/tracked-deploy.yml iac/tracked-own-terraform.yml iac/own-terraform.yml image/deployment.yml image/tracked-deployment.yml; do
    run grep -E '^      [a-z-]+: (read|write)( #.*)?$' "${REPO_ROOT}/examples/${file}"
    [ "${status}" -eq 0 ]
    ! grep -E '^      [a-z-]+: (read|write)( #.*)?$' "${REPO_ROOT}/examples/${file}" | grep -vE '^      (contents: read|id-token: write)( #.*)?$' || false
  done
}

@test "the workflows that need no account never name a server, open or close a run, or pass a run" {
  local file
  for file in iac/deploy.yml iac/own-terraform.yml image/build.yml image/deployment.yml; do
    ! grep -qE 'iltero-actions/(open|close)@|run-id:|run-settings-digest:|ILTERO_API_URL|store-records:' "${REPO_ROOT}/examples/${file}" || false
  done
  grep -q 'iltero-actions/verify@' "${REPO_ROOT}/examples/iac/deploy.yml"
}

@test "the tracked workflows never open a run or pass a run between jobs" {
  local file
  for file in iac/tracked-deploy.yml iac/tracked-own-terraform.yml image/tracked-build.yml image/tracked-deployment.yml; do
    ! grep -qE 'iltero-actions/open@|run-id|run-settings-digest' "${REPO_ROOT}/examples/${file}" || false
  done
  # The other tracked examples have no job outputs.
  for file in iac/tracked-deploy.yml iac/tracked-own-terraform.yml image/tracked-deployment.yml; do
    ! grep -qE '^    outputs:' "${REPO_ROOT}/examples/${file}" || false
  done
}

# Prints the environment input of the steps of one job of a workflow.
job_environment() {
  awk -v job="$2" '
    /^  [a-z-]+:$/ { inside = ($1 == job ":") }
    inside && /^          environment: / { print $2 }
  ' "$1" | sort -u
}

@test "each close job of the tracked workflows closes its deploy job's environment" {
  local tracked_deploy="${REPO_ROOT}/examples/iac/tracked-deploy.yml" own_terraform="${REPO_ROOT}/examples/iac/tracked-own-terraform.yml"
  [ "$(job_environment "${tracked_deploy}" close-staging)" = "$(job_environment "${tracked_deploy}" deploy-staging)" ]
  [ "$(job_environment "${tracked_deploy}" close-production)" = "$(job_environment "${tracked_deploy}" deploy-production)" ]
  [ "$(job_environment "${own_terraform}" close)" = "$(job_environment "${own_terraform}" deploy)" ]
  [ "$(job_environment "${tracked_deploy}" close-staging)" = staging ]
  [ "$(job_environment "${own_terraform}" close)" = production ]
  local tracked_image="${REPO_ROOT}/examples/image/tracked-deployment.yml"
  [ "$(job_environment "${tracked_image}" close)" = "$(job_environment "${tracked_image}" deploy)" ]
  [ "$(job_environment "${tracked_image}" close)" = production ]
}

# Prints the permission lines of one job of a workflow.
job_permissions() {
  awk -v job="$2" '
    /^  [a-z-]+:$/ { inside = ($1 == job ":") }
    inside && /^      [a-z-]+: (read|write)( #.*)?$/ { sub(/ #.*/, ""); sub(/^ +/, ""); print }
  ' "$1"
}

@test "the preview workflow runs only on pull requests and holds no identity token" {
  grep -qE '^  pull_request:$' "${REPO_ROOT}/examples/iac/preview.yml"
  ! grep -qE 'pull_request_target|workflow_run|id-token' "${REPO_ROOT}/examples/iac/preview.yml" || false
}

@test "the preview job may only read the repository" {
  [ "$(job_permissions "${REPO_ROOT}/examples/iac/preview.yml" preview)" = "contents: read" ]
}

@test "the comment job may only write pull requests, and runs no code from the pull request" {
  [ "$(job_permissions "${REPO_ROOT}/examples/iac/preview.yml" comment)" = "pull-requests: write" ]
  [ "$(awk '/^  comment:$/ { inside = 1; next } /^  [a-z-]+:$/ { inside = 0 } inside && /uses:/ { sub(/.*uses: /, ""); sub(/@.*/, ""); print }' "${REPO_ROOT}/examples/iac/preview.yml")" = "ilterohq/iltero-actions/comment" ]
}

# Prints "<close job> <needs> <job-level if>" for each job of FILE whose name
# matches PATTERN.
close_jobs() {
  awk -v pattern="$2" '
    function flush() { if (job ~ pattern) print job, needs, (cond == "" ? "-" : cond); job = ""; needs = ""; cond = "" }
    /^  [a-z-]+:$/ { flush(); job = $1; sub(/:$/, "", job); next }
    /^    needs: / { needs = $2 }
    /^    if: / { cond = $0; sub(/^    if: /, "", cond) }
    END { flush() }
  ' "$1"
}

@test "the tracked workflows close each run only after its deploy job succeeded" {
  [ "$(close_jobs "${REPO_ROOT}/examples/iac/tracked-deploy.yml" '^close-')" = "$(printf '%s\n' \
    'close-staging deploy-staging -' 'close-production deploy-production -')" ]
  local file
  for file in examples/iac/tracked-own-terraform.yml examples/image/tracked-deployment.yml; do
    [ "$(close_jobs "${REPO_ROOT}/${file}" '^close$')" = "close deploy -" ]
  done
}

@test "the tracked deploy workflows close a run only in a job that checks and deploys nothing" {
  local entry file job
  for entry in iac/tracked-deploy.yml:close-staging iac/tracked-deploy.yml:close-production \
    iac/tracked-own-terraform.yml:close image/tracked-deployment.yml:close; do
    file="${REPO_ROOT}/examples/${entry%%:*}"
    job="${entry#*:}"
    [ "$(job_actions "${file}" "${job}" | tr '\n' ' ')" = "actions/checkout ilterohq/iltero-actions ilterohq/iltero-actions/close " ]
    ! job_lines "${file}" "${job}" | grep -qE '^      (- |  )run:' || false
  done
  [ "$(grep -c 'iltero-actions/close@' "${REPO_ROOT}/examples/iac/tracked-deploy.yml")" -eq 2 ]
  [ "$(grep -c 'iltero-actions/close@' "${REPO_ROOT}/examples/iac/tracked-own-terraform.yml")" -eq 1 ]
  [ "$(grep -c 'iltero-actions/close@' "${REPO_ROOT}/examples/image/tracked-deployment.yml")" -eq 1 ]
}

# Prints "<job id>: <timeout-minutes>" for each job of FILE.
job_time_limits() {
  awk '/^  [a-z-]+:$/ { job = $1; sub(/:$/, "", job) } /^    timeout-minutes: / { print job ": " $2 }' "$1"
}

@test "every example job has a time limit: 180 minutes to deploy, 90 to record a tracked image build, 10 to close or comment, 60 otherwise" {
  local file line job limit expected
  for file in "${REPO_ROOT}"/examples/*/*.yml; do
    [ "$(grep -c '^    runs-on:' "${file}")" -eq "$(job_time_limits "${file}" | wc -l)" ]
    while IFS= read -r line; do
      job="${line%: *}"
      limit="${line##*: }"
      case "${job}" in
        close* | comment) expected=10 ;;
        deploy*) expected=180 ;;
        *) expected=60 ;;
      esac
      [[ "${file}:${job}" != */image/tracked-build.yml:record* ]] || expected=90
      [ "${limit}" -eq "${expected}" ] || { echo "${file}: ${line}"; false; }
    done < <(job_time_limits "${file}")
  done
}

# The two own-Terraform examples: with no account, and in a tracked run.
own_terraform_examples() {
  echo "${REPO_ROOT}/examples/iac/own-terraform.yml" "${REPO_ROOT}/examples/iac/tracked-own-terraform.yml"
}

# Prints the stage of each record-iac step of the example FILE, in order.
record_iac_events() {
  awk '/uses: ilterohq\/iltero-actions\/record-iac@/ { inside = 1; next } inside && /^          stage: / { print $2; inside = 0 }' "$1"
}

@test "the tracked own-Terraform example records plan, pre_deploy, post_deploy and post_verify, in that order, as a tracked run that expects pre_deploy needs" {
  [ "$(record_iac_events "${REPO_ROOT}/examples/iac/tracked-own-terraform.yml" | tr '\n' ' ')" = "plan pre_deploy post_deploy post_verify " ]
}

@test "the tracked own-Terraform example plans again into its own file between the plan and pre_deploy stages, gives that plan to pre_deploy, and applies only the saved plan" {
  local example="${REPO_ROOT}/examples/iac/tracked-own-terraform.yml" plan_stage replan pre_deploy apply
  run step_named "${example}" "Plan again"
  [[ "${output}" == *'scrubbed terraform plan -input=false -out="${RUNNER_TEMP}/terraform-work/network-replan.tfplan"'* ]]
  [[ "${output}" == *'scrubbed terraform show -json "${RUNNER_TEMP}/terraform-work/network-replan.tfplan" > "${RUNNER_TEMP}/terraform-work/network-replan.json"'* ]]
  plan_stage="$(grep -n '^          stage: plan$' "${example}" | cut -d: -f1)"
  replan="$(grep -n 'name: Plan again' "${example}" | cut -d: -f1)"
  pre_deploy="$(grep -n '^          stage: pre_deploy$' "${example}" | cut -d: -f1)"
  apply="$(grep -n 'name: Apply' "${example}" | cut -d: -f1)"
  [ "${plan_stage}" -lt "${replan}" ]
  [ "${replan}" -lt "${pre_deploy}" ]
  [ "${pre_deploy}" -lt "${apply}" ]
  [ "$(grep -c '^          replan: ' "${example}")" -eq 1 ]
  sed -n "${pre_deploy},${apply}p" "${example}" | grep -qxF '          replan: ${{ runner.temp }}/terraform-work/network-replan.json'
  [ "$(grep -cE '^ +scrubbed terraform apply ' "${example}")" -eq 1 ]
  grep -qF 'scrubbed terraform apply -input=false -json "${RUNNER_TEMP}/terraform-work/network.tfplan"' "${example}"
}

@test "the own-Terraform example with no account records plan, pre_deploy, post_deploy and post_verify, in that order" {
  [ "$(record_iac_events "${REPO_ROOT}/examples/iac/own-terraform.yml" | tr '\n' ' ')" = "plan pre_deploy post_deploy post_verify " ]
}

@test "the own-Terraform example with no account checks its one unit's record package last, from the plan stage's records directory" {
  local example="${REPO_ROOT}/examples/iac/own-terraform.yml"
  [ "$(job_actions "${example}" deploy | tail -1)" = "ilterohq/iltero-actions/verify" ]
  [ "$(grep -c 'iltero-actions/verify@' "${example}")" -eq 1 ]
  grep -A6 'iltero-actions/verify@' "${example}" | grep -qx '          unit: network'
  grep -A6 'iltero-actions/verify@' "${example}" | grep -qxF '          records-directory: ${{ steps.record-plan.outputs.records-directory }}'
  grep -B1 'iltero-actions/verify@' "${example}" | grep -qxF "        if: \${{ !cancelled() && steps.record-plan.outputs.records-directory != '' }}"
  # The step whose id is record-plan records the plan stage.
  grep -A3 '^        id: record-plan$' "${example}" | grep -qx '          stage: plan'
}

# Prints the header comment of the example FILE as one line, with the comment marks removed.
header_text() {
  sed -n '/^[^#]/q; s/^# \{0,1\}//p' "$1" | tr '\n' ' '
}

@test "the examples that deploy Terraform with no account say the CLI leaves the pre-deploy stage out of the record's scope" {
  local file
  for file in iac/deploy.yml iac/own-terraform.yml; do
    header_text "${REPO_ROOT}/examples/${file}" | grep -qF "so the CLI leaves it out of the record's scope in this project."
  done
}

@test "each own-Terraform example reads the deployed resources twice with refresh-only plans, a minute apart" {
  local example
  for example in $(own_terraform_examples); do
    [ "$(grep -c 'terraform plan -input=false -refresh-only ' "${example}")" -eq 2 ]
    grep -A3 'network-first.json"$' "${example}" | grep -qx '          sleep 60'
  done
}

@test "no example uploads or keeps the readings of the deployed resources" {
  local file
  for file in $(examples); do
    ! grep -nE 'readings-directory|network-(first|second)\.json' "${file}" | grep -vE 'terraform show -json|^[0-9]+:            \$\{\{ runner\.temp \}\}/terraform-work/network-(first|second)\.json$' || false
    # The image build examples deploy nothing, and upload only their build and scan files.
    [[ "${file#"${REPO_ROOT}"/examples/}" == image/*build.yml ]] || ! grep -nE 's3 (cp|sync)|s3api|upload-artifact' "${file}" || false
  done
}

@test "no own-Terraform example applies a refresh-only plan" {
  local example
  for example in $(own_terraform_examples); do
    ! grep -E 'terraform apply[^#]*-refresh-only' "${example}" || false
  done
}

@test "no example passes Terraform settings to setup, which installs no Terraform" {
  local file
  for file in $(examples); do
    ! grep -A3 'iltero-actions@' "${file}" | grep -qE '^          (install-terraform|terraform-version):' || false
  done
}

# The two image deployment examples: with no account, and in a tracked run.
deployment_examples() {
  echo "${REPO_ROOT}/examples/image/deployment.yml" "${REPO_ROOT}/examples/image/tracked-deployment.yml"
}

@test "every deployment stage of the image examples names the environment" {
  local example
  for example in $(deployment_examples); do
    [ "$(grep -cE '^          stage: (pre_deploy|post_deploy|post_verify)$' "${example}")" -eq 3 ]
    [ "$(grep -A3 -E '^          stage: (pre_deploy|post_deploy|post_verify)$' "${example}" | grep -c '^          environment: production$')" -eq 3 ]
  done
}

@test "the deployment examples report the image after a failed deployment too" {
  local example
  for example in $(deployment_examples); do
    grep -qF "if: \${{ !cancelled() && steps.deploy.outcome != 'skipped' }}" "${example}"
    grep -qF "if: \${{ !cancelled() && steps.deployed.outcome == 'success' }}" "${example}"
  done
}

@test "each own-Terraform example installs a Terraform version that the actions pin" {
  local example version
  for example in $(own_terraform_examples); do
    version="$(grep -A2 'hashicorp/setup-terraform@' "${example}" | awk '$1 == "terraform_version:" { print $2 }')"
    [ -n "${version}" ]
    grep -qE "^[0-9a-f]{64}  terraform_${version}_linux_amd64\.zip$" "${REPO_ROOT}/scripts/iac/tools/terraform/checksums.sha256"
  done
}

@test "the tracked own-Terraform example keeps every stage's record in the run's artifact store, after the cloud credentials are set" {
  local example="${REPO_ROOT}/examples/iac/tracked-own-terraform.yml"
  [ "$(grep -c '^          store-records: true$' "${example}")" -eq "$(grep -c 'iltero-actions/record-iac@' "${example}")" ]
  [ "$(grep -n -m1 'configure-aws-credentials@' "${example}" | cut -d: -f1)" -lt "$(grep -n -m1 'store-records: true' "${example}" | cut -d: -f1)" ]
}

@test "each own-Terraform example records the apply also when the state could not be read" {
  local example
  for example in $(own_terraform_examples); do
    grep -qF "state: \${{ steps.state.outcome == 'success' && format('{0}/terraform-work/network-state.json', runner.temp) || '' }}" "${example}"
    grep -qxF "          state-unreadable: \${{ steps.state.outcome == 'failure' }}" "${example}"
    grep -qx "      - id: state" "${example}"
  done
}

@test "each own-Terraform example records post_deploy also after a failed apply" {
  local example condition
  for example in $(own_terraform_examples); do
    # The condition of the record-iac step whose stage is post_deploy.
    condition="$(awk '
      /^      - / { cond = "" }
      /^      (- |  )if: / { cond = $0; sub(/^      (- |  )if: /, "", cond) }
      /uses: ilterohq\/iltero-actions\/record-iac@/ { inside = 1; next }
      inside && /^          stage: / { if ($2 == "post_deploy") print cond; inside = 0 }
    ' "${example}")"
    [ "${condition}" = "\${{ !cancelled() && steps.apply.outcome != 'skipped' }}" ]
  done
}

@test "each own-Terraform example keeps Terraform's files out of the checked-out repository" {
  local example
  for example in $(own_terraform_examples); do
    # Command lines only: a comment may show a path pattern such as <prefix>.
    ! grep -vE '^ *#' "${example}" | grep -E -- '-out=|> ' | grep -v RUNNER_TEMP || false
    ! grep -E '^          (plan|saved-plan|replan|apply-log|state): ' "${example}" | grep -v 'runner.temp' || false
    grep -q '^          refresh-only-plans: |$' "${example}"
    ! grep -A2 '^          refresh-only-plans: |$' "${example}" | tail -n +2 | grep -v 'runner.temp' || false
  done
}

@test "each own-Terraform example keeps Terraform's files in a folder only the job's user can read" {
  local example
  for example in $(own_terraform_examples); do
    # Every path in the runner's temporary directory, in any form a step
    # writes it or passes it to an action, is inside the folder.
    ! grep -vE '^ *#' "${example}" | grep -oE '(RUNNER_TEMP\}|runner\.temp \}\}|\{0\})/[^"/ :]+' \
      | grep -vE '/terraform-work$' || false
    # The folder is made private before the first step that writes to it.
    local make plan
    make="$(grep -nx '        run: install -d -m 700 "${RUNNER_TEMP}/terraform-work"' "${example}" | cut -d: -f1)"
    plan="$(grep -nx '      - name: Plan' "${example}" | cut -d: -f1)"
    [ -n "${make}" ] && [ -n "${plan}" ] && [ "${make}" -lt "${plan}" ]
  done
}

@test "each own-Terraform example deletes Terraform's files in its last deploy step, whatever happened before" {
  local example step
  for example in $(own_terraform_examples); do
    # The deploy job's steps end at the next job, or at the end of the file.
    step="$(awk '/^  deploy:$/ { inside = 1 } inside && /^  [a-z-]+:$/ && !/^  deploy:$/ { exit } inside' "${example}" \
      | awk '/^      - / { step = "" } { step = step $0 "\n" } END { printf "%s", step }')"
    [[ "${step}" == *'      - name: Delete Terraform'"'"'s files'* ]]
    [[ "${step}" == *'        if: ${{ always() }}'* ]]
    [[ "${step}" == *'        run: rm -rf -- "${RUNNER_TEMP}/terraform-work"'* ]]
  done
}

# --- image/build and image/tracked-build -------------------------------------

# Prints both image build examples: the one with no account and the tracked one.
build_examples() {
  echo "${REPO_ROOT}/examples/image/build.yml" "${REPO_ROOT}/examples/image/tracked-build.yml"
}

# Prints the output names of one job of a workflow, separated by spaces.
job_outputs() {
  awk -v job="$2" '
    /^  [a-z-]+:$/ { in_job = ($1 == job ":"); in_outputs = 0; next }
    in_job && /^    outputs:$/ { in_outputs = 1; next }
    in_outputs && !/^      / { in_outputs = 0 }
    in_outputs { print $1 }
  ' "$1" | tr '\n' ' '
}

@test "each image build example's build job outputs carry only the image's reference" {
  local example
  for example in $(build_examples); do
    [ "$(job_outputs "${example}" build)" = "image: pushed: " ]
  done
}

@test "each image build example's build job may only read the source and push the image" {
  local example
  for example in $(build_examples); do
    [ "$(job_permissions "${example}" build)" = "$(printf '%s\n' 'contents: read' 'packages: write')" ]
  done
}

@test "the tracked image build example's record job may only read the repository and the image, and get its identity token" {
  [ "$(job_permissions "${REPO_ROOT}/examples/image/tracked-build.yml" record)" = "$(printf '%s\n' 'contents: read' 'packages: read' 'id-token: write')" ]
}

@test "the tracked image build example keeps the image's record in the build run's artifact store, after the cloud credentials are set" {
  local example="${REPO_ROOT}/examples/image/tracked-build.yml"
  [ "$(grep -c '^          store-records: true$' "${example}")" -eq 1 ]
  [ "$(job_actions "${example}" record | grep -v '^actions/' | tr '\n' ' ')" = "ilterohq/iltero-actions aws-actions/configure-aws-credentials ilterohq/iltero-actions/record-image ilterohq/iltero-actions/close " ]
}

# Prints the actions one job of a workflow uses, one per line, without their commits.
job_actions() {
  awk -v job="$2" '
    /^  [a-z-]+:$/ { inside = ($1 == job ":") }
    inside && /uses: / { sub(/.*uses: /, ""); sub(/@.*/, ""); print }
  ' "$1"
}

# Prints the lines of one job of a workflow.
job_lines() {
  awk -v job="$2" '/^  [a-z-]+:$/ { inside = ($1 == job ":"); next } inside' "$1"
}

# Prints the script of the step with the given name, without its indentation.
step_script() {
  awk -v name="$2" '
    /^      - |^  [a-z-]+:$/ { if (body) exit; found = 0 }
    $0 == "      - name: " name || $0 == "        name: " name { found = 1 }
    found && /^        run: \|$/ { body = 1; next }
    body && /^          / { sub(/^          /, ""); print; next }
    body && /^$/ { print ""; next }
    body { exit }
  ' "$1"
}

@test "each image build example builds for the architectures IMAGE_PLATFORMS lists, and names them nowhere else" {
  local example
  for example in $(build_examples); do
    grep -qx '  IMAGE_PLATFORMS: linux/amd64,linux/arm64' "${example}"
    job_lines "${example}" build | grep -qF 'docker buildx build --platform "${IMAGE_PLATFORMS}" --push'
    [ "$(grep -c 'linux/arm64' "${example}")" -eq 1 ]
  done
}

@test "each image build example checks IMAGE_PLATFORMS first, and refuses a list it would not build as written" {
  local example script list
  for example in $(build_examples); do
    [ "$(job_lines "${example}" build | awk '/^      - / { print; exit }')" = '      - name: Check the architectures to build' ]
    script="$(step_script "${example}" 'Check the architectures to build')"
    [ -n "${script}" ]
    for list in linux/amd64 linux/amd64,linux/arm64 linux/arm/v7,linux/arm64; do
      IMAGE_PLATFORMS="${list}" run bash -eo pipefail -c "${script}"
      [ "${status}" -eq 0 ] || { echo "refused '${list}'"; false; }
    done
    for list in "" "linux/amd64, linux/arm64" "linux/amd64," ",linux/amd64" "linux/amd64,,linux/arm64" amd64 "Linux/AMD64" $'linux/amd64\nlinux/arm64'; do
      IMAGE_PLATFORMS="${list}" run bash -eo pipefail -c "${script}"
      [ "${status}" -eq 1 ] || { echo "accepted '${list}'"; false; }
      [[ "${output}" == *"::error::IMAGE_PLATFORMS must list one or more platforms"* ]] || false
    done
  done
}

@test "no image build example has a scan job, and only the build job has outputs" {
  local example
  for example in $(build_examples); do
    [ -z "$(job_lines "${example}" scan)" ]
    [ -z "$(job_outputs "${example}" record)" ]
  done
}

@test "in the image build example with no account, the record job may only read the repository and the image, and gets no identity token" {
  [ "$(job_permissions "${REPO_ROOT}/examples/image/build.yml" record)" = "$(printf '%s\n' 'contents: read' 'packages: read')" ]
}

@test "the image build example with no account scans the pushed image with scan-image, keeps the scanners' files, then records the image" {
  local example="${REPO_ROOT}/examples/image/build.yml"
  [ "$(job_actions "${example}" record | tr '\n' ' ')" = "actions/checkout actions/download-artifact ilterohq/iltero-actions/scan-image actions/upload-artifact ilterohq/iltero-actions ilterohq/iltero-actions/record-image " ]
  [ "$(iltero_steps "${example}" | grep ' scan-image ')" = "scan scan-image  image platforms scanners registry-username registry-password" ]
  job_lines "${example}" record | grep -qxF '          image: ${{ needs.build.outputs.pushed }}'
  job_lines "${example}" record | grep -qxF '          platforms: ${{ env.IMAGE_PLATFORMS }}'
  job_lines "${example}" record | grep -qxF '          registry-password: ${{ secrets.GITHUB_TOKEN }}'
  # The scanners' own files are kept as long as the record: the repository's setting decides both.
  job_lines "${example}" record | grep -A3 'actions/upload-artifact@' | grep -qxF '          path: ${{ steps.scan.outputs.scans-directory }}'
  ! job_lines "${example}" record | grep -A4 'actions/upload-artifact@' | grep -q 'retention-days:' || false
}

@test "the image build example with no account gives record-image the image's layout and every scan file scan-image names" {
  local example="${REPO_ROOT}/examples/image/build.yml" output
  for output in image-layout scanner-reports scanner-package-lists; do
    grep -qxF "          ${output}: \${{ steps.scan.outputs.${output} }}" "${example}"
  done
  ! grep -q 'image-index:' "${example}" || false
}

@test "the image build example with no account sets the database age limit in plain sight, and has no severity gate of its own" {
  local example="${REPO_ROOT}/examples/image/build.yml"
  grep -qx '  VULNERABILITY_DATABASE_AGE_LIMIT_DAYS: 7' "${example}"
  grep -qxF '          vulnerability-database-age-limit-days: ${{ env.VULNERABILITY_DATABASE_AGE_LIMIT_DAYS }}' "${example}"
  ! grep -qE 'FAIL_ON_SCAN_SEVERITIES|--exit-code|trivy image|grype ' "${example}" || false
}

@test "the tracked image build example runs no scanner itself, and gives record-image no scan reports" {
  local example="${REPO_ROOT}/examples/image/tracked-build.yml"
  ! grep -v '^ *#' "${example}" | grep -qiE 'scan-image|scanner-|trivy|grype' || false
}

@test "the tracked image build example records the image after the build, then closes the build run of that application" {
  local example="${REPO_ROOT}/examples/image/tracked-build.yml"
  job_lines "${example}" record | grep -qxF '    needs: build'
  [ "$(job_actions "${example}" record | grep '^ilterohq/' | tr '\n' ' ')" = "ilterohq/iltero-actions ilterohq/iltero-actions/record-image ilterohq/iltero-actions/close " ]
  [ "$(grep -cE '^          application: \$\{\{ env\.APPLICATION \}\}$' "${example}")" -eq 2 ]
}

@test "the image build example with no account records the image after the build, with no application, server, run or artifact store" {
  local example="${REPO_ROOT}/examples/image/build.yml"
  job_lines "${example}" record | grep -qxF '    needs: build'
  ! grep -qE 'application:|APPLICATION|ILTERO_API_URL|id-token|store-records:' "${example}" || false
}

@test "the tracked image build example gives record-image the copy of the pushed image, and no index" {
  local example="${REPO_ROOT}/examples/image/tracked-build.yml"
  job_lines "${example}" record | grep -qxF '          PUSHED: ${{ needs.build.outputs.pushed }}'
  job_lines "${example}" record | grep -qxF '          image-layout: ${{ runner.temp }}/image-layout'
  ! grep -q 'image-index:' "${example}" || false
}

@test "the tracked image build example copies the image before it signs in to the cloud, and signs in just before record-image" {
  local steps
  steps="$(job_lines "${REPO_ROOT}/examples/image/tracked-build.yml" record \
    | grep -oE 'skopeo copy|iltero-actions@|configure-aws-credentials@|record-image@' | tr '\n' ' ')"
  [ "${steps}" = "skopeo copy iltero-actions@ configure-aws-credentials@ record-image@ " ]
}

@test "the tracked image build example copies every platform by the pushed digest, and leaves no registry login behind" {
  local script stubs="${BATS_TEST_TMPDIR}/skopeo-stub" code
  script="$(step_script "${REPO_ROOT}/examples/image/tracked-build.yml" "Copy the image from the registry")"
  [ -n "${script}" ]
  mkdir -p "${stubs}" "${BATS_TEST_TMPDIR}/runner"
  cat > "${stubs}/skopeo" << 'STUB'
#!/bin/bash
echo "skopeo $*" >> "${SKOPEO_LOG}"
if [[ "$1" == login ]]; then
  echo "password $(cat)" >> "${SKOPEO_LOG}"
  echo login > "${REGISTRY_AUTH_FILE}"
  exit 0
fi
[[ -s "${REGISTRY_AUTH_FILE}" ]] || exit 9
exit "${COPY_STATUS}"
STUB
  chmod +x "${stubs}/skopeo"
  for code in 0 1; do
    : > "${BATS_TEST_TMPDIR}/skopeo.log"
    PATH="${stubs}:${PATH}" SKOPEO_LOG="${BATS_TEST_TMPDIR}/skopeo.log" COPY_STATUS="${code}" \
      RUNNER_TEMP="${BATS_TEST_TMPDIR}/runner" PUSHED="ghcr.io/acme/api@sha256:abc" \
      REGISTRY_USERNAME=octocat REGISTRY_PASSWORD=registry-token run bash -e -c "${script}"
    [ "${status}" -eq "${code}" ]
    [ "$(cat "${BATS_TEST_TMPDIR}/skopeo.log")" = "$(printf '%s\n' \
      'skopeo login --username octocat --password-stdin ghcr.io' 'password registry-token' \
      "skopeo copy --all --preserve-digests --retry-times 3 docker://ghcr.io/acme/api@sha256:abc oci:${BATS_TEST_TMPDIR}/runner/image-layout")" ]
    [ -z "$(ls -A "${BATS_TEST_TMPDIR}/runner")" ]
  done
}

@test "each image build example records the build's metadata, which the build job passes to the record job" {
  local example
  for example in $(build_examples); do
    grep -qF 'echo "pushed=${repository}@${digest}"' "${example}"
    grep -qF 'build-metadata: ${{ runner.temp }}/build/metadata.json' "${example}"
    [ "$(grep -cE '^          name: image-build$' "${example}")" -eq 2 ]
  done
}

@test "each image build example builds from the Git repository at the pushed commit, so the build names its commit" {
  local example
  for example in $(build_examples); do
    grep -qF '"${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}.git#${GITHUB_SHA}"' "${example}"
  done
}

@test "each image build example stops when the build metadata names no image digest" {
  local example
  for example in $(build_examples); do
    grep -qF '[[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {' "${example}"
  done
}

@test "the image build example with no account checks the build as advice, so scan findings do not stop the job" {
  grep -A10 'iltero-actions/record-image@' "${REPO_ROOT}/examples/image/build.yml" | grep -qx '          fail-on-failed-assertions: false'
  [ "$(grep -c '^          fail-on-failed-assertions: false$' "${REPO_ROOT}/examples/image/build.yml")" -eq 1 ]
}

@test "the tracked image build example never checks as advice, since the run decides" {
  ! grep -q 'fail-on-failed-assertions:' "${REPO_ROOT}/examples/image/tracked-build.yml" || false
}

@test "each image build example gives the build the job's token only in a private repository" {
  local example
  for example in $(build_examples); do
    grep -qxF "          GIT_AUTH_TOKEN: \${{ github.event.repository.private && github.token || '' }}" "${example}"
    grep -qxF '          [[ -z "${GIT_AUTH_TOKEN}" ]] || source_access=(--secret "id=GIT_AUTH_TOKEN,env=GIT_AUTH_TOKEN")' "${example}"
    [ "$(grep -c -- '--secret' "${example}")" -eq 1 ]
  done
}

@test "each image build example records the build's plan stage" {
  local example
  for example in $(build_examples); do
    grep -A2 'iltero-actions/record-image@' "${example}" | grep -qx '          stage: plan'
  done
}

# --- image/deployment --------------------------------------------------------

# Prints each line of a deployment example that records a stage or deploys,
# in order: the stage's name, or "deploy" and "rollout".
deployment_order() {
  awk '
    /^          stage: / { print $2 }
    /kubectl .* set image / { print "deploy" }
    /kubectl .* rollout status / { print "rollout" }
  ' "$1"
}

@test "the deployment examples check the image before they deploy, report it after, and check the pods after the rollout" {
  local example
  for example in $(deployment_examples); do
    [ "$(deployment_order "${example}" | tr '\n' ' ')" = "pre_deploy deploy post_deploy rollout post_verify " ]
  done
}

@test "the deployment example needs no account, and sends nothing to Iltero" {
  local example="${REPO_ROOT}/examples/image/deployment.yml"
  ! grep -qE 'iltero-actions/(open|close)@|ILTERO_API_URL|application:|store-records:' "${example}" || false
}

@test "the deployment examples' deploy jobs may only read the repository and get their identity token" {
  local example
  for example in $(deployment_examples); do
    [ "$(job_permissions "${example}" deploy)" = "$(printf '%s\n' 'contents: read' 'id-token: write')" ]
  done
}

@test "the deployment example checks the pre-deploy gate as advice, since a local record reads no approvals" {
  grep -A5 'iltero-actions/record-image@' "${REPO_ROOT}/examples/image/deployment.yml" | grep -qx '          fail-on-failed-assertions: false'
  [ "$(grep -c '^          fail-on-failed-assertions: false$' "${REPO_ROOT}/examples/image/deployment.yml")" -eq 1 ]
}

@test "the deployment examples read the workload, its pods, its ReplicaSets and the workload again, in that order" {
  local example
  for example in $(deployment_examples); do
    [ "$(grep -oE '> "\$\{RUNNER_TEMP\}/[a-z-]+\.json"' "${example}" | tr '\n' ' ')" \
      = '> "${RUNNER_TEMP}/workload-before.json" > "${RUNNER_TEMP}/pods.json" > "${RUNNER_TEMP}/pod-owners.json" > "${RUNNER_TEMP}/workload-after.json" ' ]
    [ "$(grep -c 'kubectl get --raw ' "${example}")" -eq 4 ]
  done
}

@test "the deployment examples keep the readings in the runner's temporary directory, and never upload them" {
  local example
  for example in $(deployment_examples); do
    ! grep -E '^          (workload-before-pods-listing|pods|pod-owners|workload-after-pods-listing): ' "${example}" | grep -v 'runner.temp' || false
    ! grep -qE 'upload-artifact|s3 (cp|sync)' "${example}" || false
  done
}

@test "the deployment examples report the image the workload names after the deployment, not the input they were given" {
  local example
  for example in $(deployment_examples); do
    grep -A2 '^          stage: post_deploy$' "${example}" | grep -qxF '          image: ${{ steps.deployed.outputs.image }}'
    grep -qF '[[ "${image}" =~ ^[^[:space:]@]+@sha256:[0-9a-f]{64}$ ]] || {' "${example}"
  done
}

@test "the deployment examples stop when the cluster names no uid" {
  local example
  for example in $(deployment_examples); do
    grep -qF '[[ "${cluster_id}" =~ ^[0-9a-f-]{36}$ ]] || {' "${example}"
  done
}

# --- image/tracked-deployment ------------------------------------------------

@test "the tracked deployment example waits for the rollout once the image went out, also after a failed post_deploy" {
  awk '/^      - id: rollout$/ { inside = 1; next } inside && /^      - / { exit } inside { print }' \
    "${REPO_ROOT}/examples/image/tracked-deployment.yml" | grep -qxF "        if: \${{ !cancelled() && steps.deploy.outcome == 'success' }}"
}

@test "the tracked deployment example checks the pods after a failed rollout too" {
  local example="${REPO_ROOT}/examples/image/tracked-deployment.yml"
  grep -qF "if: \${{ !cancelled() && steps.rollout.outcome != 'skipped' }}" "${example}"
  grep -B1 'iltero-actions/record-image@' "${example}" | grep -qF "if: \${{ !cancelled() && steps.read.outcome == 'success' }}"
}

@test "the tracked deployment example keeps every stage's record in the run's artifact store, after the cloud credentials are set" {
  local example="${REPO_ROOT}/examples/image/tracked-deployment.yml"
  [ "$(grep -c '^          store-records: true$' "${example}")" -eq 3 ]
  [ "$(grep -n 'configure-aws-credentials@' "${example}" | cut -d: -f1)" -lt "$(grep -n 'stage: pre_deploy' "${example}" | cut -d: -f1)" ]
}

@test "the tracked deployment example names the application at every deployment stage" {
  local example="${REPO_ROOT}/examples/image/tracked-deployment.yml"
  [ "$(grep -A3 -E '^          stage: (pre_deploy|post_deploy|post_verify)$' "${example}" | grep -c '^          application: \${{ env.APPLICATION }}$')" -eq 3 ]
}

@test "the tracked deployment example deploys in the GitHub deployment environment of the environment it records" {
  local example="${REPO_ROOT}/examples/image/tracked-deployment.yml"
  [ "$(awk '/^  deploy:$/ { inside = 1; next } /^  [a-z-]+:$/ { inside = 0 } inside && /^    environment: / { print $2 }' "${example}")" \
    = "$(job_environment "${example}" deploy)" ]
  [ "$(job_environment "${example}" deploy)" = production ]
}

@test "the tracked deployment example never checks as advice, since the run decides" {
  ! grep -q 'fail-on-failed-assertions:' "${REPO_ROOT}/examples/image/tracked-deployment.yml" || false
}

@test "the tracked deployment example closes the image deploy run of its application and environment" {
  local close
  close="$(grep -A3 'iltero-actions/close@' "${REPO_ROOT}/examples/image/tracked-deployment.yml")"
  grep -qxF '          application: ${{ env.APPLICATION }}' <<< "${close}"
  grep -qx '          environment: production' <<< "${close}"
}

# Prints each definition of the scrubbed function in the example FILE, one
# definition per line with its lines joined.
scrubbed_definitions() {
  awk '/^          scrubbed\(\) \($/ { inside = 1; text = "" }
    inside { text = text $0 " " }
    inside && /^          \)$/ { print text; inside = 0 }' "$1"
}

# Prints, for each step of the example FILE that runs scrubbed terraform,
# "yes" when the step defines scrubbed and "no" when it does not.
steps_defining_scrubbed() {
  awk '/^      - / { if (runs) print (defines ? "yes" : "no"); runs = 0; defines = 0 }
    /^ +scrubbed terraform / { runs = 1 }
    /^          scrubbed\(\) \($/ { defines = 1 }
    END { if (runs) print (defines ? "yes" : "no") }' "$1"
}

@test "the tracked own-Terraform example runs every Terraform command with a scrubbed environment" {
  local example="${REPO_ROOT}/examples/iac/tracked-own-terraform.yml"
  # Every command line that runs terraform, leaving out comment lines and the
  # setup step's settings, runs it once, through scrubbed.
  grep -qE "^ +scrubbed terraform " "${example}"
  ! grep -E "^ +[^#]*\bterraform [a-z-]" "${example}" | grep -vqE "^ +scrubbed terraform " || false
  ! grep -E "^ +scrubbed terraform .*\bterraform " "${example}" || false
  # Every step that runs scrubbed terraform defines scrubbed, and every
  # definition is the same.
  [ -n "$(steps_defining_scrubbed "${example}")" ]
  [ "$(steps_defining_scrubbed "${example}" | sort -u)" = "yes" ]
  [ "$(scrubbed_definitions "${example}" | sort -u | wc -l)" -eq 1 ]
  # The list names no GITHUB_, ACTIONS_ or RUNNER_ variable.
  ! scrubbed_definitions "${example}" | grep -qE '\b(ACTIONS|GITHUB|RUNNER)' || false
}

@test "the workflows that run Terraform themselves start every run step without the settings that request the identity token or set variables and the search path for later steps" {
  local example clean_shell words
  clean_shell='        shell: env -u ACTIONS_ID_TOKEN_REQUEST_TOKEN -u ACTIONS_ID_TOKEN_REQUEST_URL -u GITHUB_ENV -u GITHUB_PATH bash --noprofile --norc -eo pipefail {0}'
  for example in own-terraform tracked-own-terraform; do
    example="${REPO_ROOT}/examples/iac/${example}.yml"
    # The deploy job sets it for all its steps, and no step sets another shell.
    [ "$(grep -A2 '^    defaults:$' "${example}")" = $'    defaults:\n      run:\n'"${clean_shell}" ]
    [ "$(grep -cE '^ *(- )?shell:' "${example}")" -eq 1 ]
    [ "$(grep -n '^    defaults:$' "${example}" | cut -d: -f1)" -lt "$(grep -n 'terraform init' "${example}" | tail -1 | cut -d: -f1)" ]
  done
  # The shell runs a command without the four settings, and fails on an error in
  # a pipe.
  printf 'env\n' > "${BATS_TEST_TMPDIR}/step.sh"
  read -r -a words <<< "${clean_shell#*shell: }"
  words=("${words[@]/"{0}"/"${BATS_TEST_TMPDIR}/step.sh"}")
  ACTIONS_ID_TOKEN_REQUEST_TOKEN=token ACTIONS_ID_TOKEN_REQUEST_URL=url GITHUB_ENV=/env GITHUB_PATH=/path \
    OTHER=kept run "${words[@]}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"OTHER=kept"* ]]
  [[ "${output}" != *"ACTIONS_ID_TOKEN"* ]]
  ! grep -qE '^GITHUB_(ENV|PATH)=' <<< "${output}" || false
  printf 'false | true\necho carried on\n' > "${BATS_TEST_TMPDIR}/step.sh"
  run "${words[@]}"
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"carried on"* ]]
}

# Prints the first definition of the scrubbed function in the example FILE,
# as a step's shell runs it.
first_scrubbed_definition() {
  awk '/^          scrubbed\(\) \($/ { inside = 1 }
    inside { sub(/^          /, ""); print }
    inside && /^\)$/ { exit }' "$1"
}

@test "the tracked own-Terraform example's scrubbed function gives Terraform only its list and the TF_VAR_ variables" {
  local definition
  definition="$(first_scrubbed_definition "${REPO_ROOT}/examples/iac/tracked-own-terraform.yml")"
  run env -i PATH="${PATH}" HOME="${HOME}" TF_DATA_DIR=/data TF_VAR_region=eu AWS_ACCESS_KEY_ID=key \
    GITHUB_TOKEN=token ACTIONS_ID_TOKEN_REQUEST_TOKEN=token RUNNER_TEMP=/temp 'A-B=1' $'MULTI_LINE=a\nb' \
    bash --noprofile --norc -eo pipefail -c "${definition}"$'\n''scrubbed env | cut -d= -f1 | sort'
  [ "${status}" -eq 0 ]
  [ "$(tr '\n' ' ' <<< "${output}")" = "AWS_ACCESS_KEY_ID HOME PATH TF_DATA_DIR TF_VAR_region " ]
}

@test "the tracked own-Terraform example's scrubbed function passes the command's exit code, and stops when the environment cannot be read" {
  local definition
  definition="$(first_scrubbed_definition "${REPO_ROOT}/examples/iac/tracked-own-terraform.yml")"
  run bash --noprofile --norc -eo pipefail -c "${definition}"$'\n''scrubbed sh -c "exit 7"'
  [ "${status}" -eq 7 ]
  # A stand-in for env that cannot list the environment.
  run bash --noprofile --norc -eo pipefail -c 'env() { [[ "$1" != -0 ]] || return 3; command env "$@"; }'$'\n'"${definition}"$'\n''scrubbed echo ran'
  [ "${status}" -eq 3 ]
  [[ "${output}" != *ran* ]]
}

@test "the examples that run Terraform themselves use the committed lock file" {
  local file
  for file in $(own_terraform_examples); do
    # Each command line that runs terraform init, leaving out comment lines.
    grep -qE "^ +(scrubbed )?terraform init" "${file}"
    ! grep -E "^ +(scrubbed )?terraform init" "${file}" | grep -vqF -- "-lockfile=readonly" || false
  done
}

@test "the image deployment examples deploy only an image named by its digest, checked before any record" {
  local example file check record
  for example in deployment tracked-deployment; do
    file="${REPO_ROOT}/examples/image/${example}.yml"
    check="$(grep -n "name: Check that the image is named by its digest" "${file}" | cut -d: -f1)"
    record="$(grep -n "stage: pre_deploy" "${file}" | cut -d: -f1)"
    [ -n "${check}" ]
    [ -n "${record}" ]
    [ "${check}" -lt "${record}" ]
  done
}

@test "the image digest check accepts a digest reference and refuses a tag" {
  local file="${REPO_ROOT}/examples/image/deployment.yml" pattern digest
  pattern="$(sed -n 's/.*\[\[ "\${IMAGE}" =~ \(.*\) \]\] \\$/\1/p' "${file}" | head -n 1)"
  [ -n "${pattern}" ]
  grep -qF "=~ ${pattern} ]]" "${REPO_ROOT}/examples/image/tracked-deployment.yml"
  digest="$(printf 'a%.0s' {1..64})"
  [[ "registry.example.com/acme/api@sha256:${digest}" =~ ${pattern} ]]
  [[ "registry.example.com:5000/acme/api@sha256:${digest}" =~ ${pattern} ]]
  [[ "api@sha256:${digest}" =~ ${pattern} ]]
  ! [[ "registry.example.com/acme/api:v1@sha256:${digest}" =~ ${pattern} ]] || false
  ! [[ "registry.example.com/acme/api:v1" =~ ${pattern} ]] || false
  ! [[ "api@sha256:$(printf 'A%.0s' {1..64})" =~ ${pattern} ]] || false
  ! [[ "api@sha256:${digest}"$'\n' =~ ${pattern} ]] || false
}

@test "each own-Terraform example gives the post-verify stage the same state file as the post-deploy stage" {
  local example post_deploy post_verify
  for example in $(own_terraform_examples); do
    post_deploy="$(awk '/stage: post_deploy/ { inside = 1 } inside && /^          state: / { print; exit }' "${example}")"
    post_verify="$(awk '/stage: post_verify/ { inside = 1 } inside && /^          state: / { print; exit }' "${example}")"
    [[ "${post_deploy}" == *"{0}/terraform-work/network-state.json"* ]]
    [ "${post_verify}" = '          state: ${{ runner.temp }}/terraform-work/network-state.json' ]
    grep -qF 'terraform show -json > "${RUNNER_TEMP}/terraform-work/network-state.json"' "${example}"
  done
}

# Prints the step named NAME of the workflow FILE, up to the next step.
step_named() {
  awk -v name="      - name: $2" '$0 == name { inside = 1; print; next } inside && /^      (- |#)/ { exit } inside' "$1"
}

@test "the own-Terraform example with no account scans the plan as JSON with Checkov and Trivy, each in its own container, before the plan stage" {
  local example="${REPO_ROOT}/examples/iac/own-terraform.yml" plan checkov trivy record
  run step_named "${example}" "Scan the plan with Checkov"
  [[ "${output}" =~ bridgecrew/checkov:[0-9.]+@sha256:[0-9a-f]{64}\ \\ ]]
  [[ "${output}" == *'-f /scan/plan.json --framework terraform_plan --output json --soft-fail \'* ]]
  [[ "${output}" == *'> "${RUNNER_TEMP}/terraform-work/network-checkov.json"'* ]]
  run step_named "${example}" "Scan the plan with Trivy"
  [[ "${output}" =~ aquasec/trivy:[0-9.]+@sha256:[0-9a-f]{64}\ \\ ]]
  [[ "${output}" == *'config --include-non-failures --skip-check-update --format json /scan/plan.json \'* ]]
  [[ "${output}" == *'> "${RUNNER_TEMP}/terraform-work/network-trivy.json"'* ]]
  ! grep -qE -- '--quiet|--exit-code' "${example}" || false
  ! grep -q 'aquasecurity/setup-trivy' "${example}" || false
  plan="$(grep -n 'terraform show -json "${RUNNER_TEMP}/terraform-work/network.tfplan"' "${example}" | cut -d: -f1)"
  checkov="$(grep -n 'name: Scan the plan with Checkov' "${example}" | cut -d: -f1)"
  trivy="$(grep -n 'name: Scan the plan with Trivy' "${example}" | cut -d: -f1)"
  record="$(grep -n '^          stage: plan$' "${example}" | cut -d: -f1)"
  [ "${plan}" -lt "${checkov}" ]
  [ "${checkov}" -lt "${trivy}" ]
  [ "${trivy}" -lt "${record}" ]
}

@test "each scanner of the own-Terraform example with no account runs with no network, only the plan mounted, and no other container setting" {
  local example="${REPO_ROOT}/examples/iac/own-terraform.yml" scanner image
  for scanner in Checkov Trivy; do
    [ "${scanner}" = Checkov ] && image='bridgecrew/checkov:' || image='aquasec/trivy:'
    run step_named "${example}" "Scan the plan with ${scanner}"
    run awk -v image="${image}" 'index($0, image) { exit } /^          / && !/^          run: \|$/' <<< "${output}"
    [ "${output}" = '          docker run --rm --network none \'$'\n''            --volume "${RUNNER_TEMP}/terraform-work/network-plan.json:/scan/plan.json:ro" \' ]
  done
}

@test "the own-Terraform example with no account gives the plan stage both scan reports, and no other stage any" {
  local example="${REPO_ROOT}/examples/iac/own-terraform.yml"
  run awk '/^          stage: plan$/ { inside = 1; next } inside && /^      - / { exit } inside' "${example}"
  [[ "${output}" == *'          scanner-reports: |'$'\n''            checkov ${{ runner.temp }}/terraform-work/network-checkov.json'$'\n''            trivy ${{ runner.temp }}/terraform-work/network-trivy.json'* ]]
  [ "$(grep -c 'scanner-reports:' "${example}")" -eq 1 ]
}

# In a tracked run, the CLI refuses scanner reports: the run's settings on the server decide which checks run.
@test "the tracked own-Terraform example runs no scanner and gives record-iac no scan reports" {
  local example="${REPO_ROOT}/examples/iac/tracked-own-terraform.yml"
  ! grep -qiE 'scanner-reports|checkov|trivy' "${example}" || false
}

@test "the examples that run Checkov or Trivy in a container all use one image of each, named by its version and digest" {
  local image
  for image in bridgecrew/checkov aquasec/trivy; do
    [[ "$(grep -ho "${image}:[^ ]*" "${REPO_ROOT}"/examples/*/*.yml | sort -u)" =~ ^${image}:[0-9]+\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}$ ]]
  done
}

@test "the deploy action's workflows give it the cloud identity and region, and set no other AWS credentials" {
  local file
  for file in iac/deploy.yml iac/tracked-deploy.yml; do
    file="${REPO_ROOT}/examples/${file}"
    [ "$(grep -c 'iltero-actions/deploy@' "${file}")" -eq "$(grep -c '^          cloud-identity: arn:' "${file}")" ]
    [ "$(grep -c 'iltero-actions/deploy@' "${file}")" -eq "$(grep -c '^          cloud-region: ' "${file}")" ]
    ! grep -q 'configure-aws-credentials@' "${file}" || false
  done
}

@test "the workflows that run Terraform themselves sign in again before the apply, before the state is read and before the readings" {
  local file
  for file in iac/own-terraform.yml iac/tracked-own-terraform.yml; do
    run bash -c "grep -oE 'configure-aws-credentials@|name: (Plan|Apply|Read the state|Read the deployed resources back)$' '${REPO_ROOT}/examples/${file}' | tr '\n' ','"
    [ "${output}" = "configure-aws-credentials@,name: Plan,configure-aws-credentials@,name: Apply,configure-aws-credentials@,name: Read the state,configure-aws-credentials@,name: Read the deployed resources back," ]
    # Only the sign-in after the apply may fail without stopping the job.
    [ "$(grep -c 'continue-on-error: true' "${REPO_ROOT}/examples/${file}")" -eq 1 ]
    grep -A1 'continue-on-error: true' "${REPO_ROOT}/examples/${file}" | grep -q 'configure-aws-credentials@'
  done
}

# Runs the end of the "Read the state" step of the workflow FILE, from the
# check for a state the apply could not save, after an apply with OUTCOME.
read_the_state() {
  mkdir -p "${RUNNER_TEMP}/terraform-work" "${BATS_TEST_TMPDIR}/unit"
  sed -n '/^          if \[\[ "${APPLY_OUTCOME}" == failure/,/terraform show -json > /p' "${REPO_ROOT}/examples/$1" | sed -E 's/^ {10}//' > "${BATS_TEST_TMPDIR}/step.sh"
  (cd "${BATS_TEST_TMPDIR}/unit" && APPLY_OUTCOME="$2" PATH="${STUBS}:${PATH}" bash -ec 'scrubbed() { "$@"; }; source "$1"' - "${BATS_TEST_TMPDIR}/step.sh")
}

@test "the workflows that run Terraform themselves save a state the apply could not save before they read the state, and never read an older one" {
  make_runner
  stub terraform 'echo "terraform $*" >> "${STUB_LOG}"; [[ "$1" != state || ! -e "${BATS_TEST_TMPDIR}/refuse" ]] || exit 1; echo "{}"'
  local file unsaved="${BATS_TEST_TMPDIR}/unit/errored.tfstate"
  local moved="${RUNNER_TEMP}/terraform-work/network-errored.tfstate" log="${RUNNER_TEMP}/terraform-work/network-apply.ndjson"
  mkdir -p "${RUNNER_TEMP}/terraform-work" "${BATS_TEST_TMPDIR}/unit"
  for file in iac/own-terraform.yml iac/tracked-own-terraform.yml; do
    # Terraform saved the state itself.
    : > "${STUB_LOG}"
    echo '{"@level":"error","diagnostic":{"summary":"creating bucket"}}' > "${log}"
    read_the_state "${file}" failure
    [ "$(cat "${STUB_LOG}")" = "terraform show -json" ]
    # The log does not say how the apply ended.
    : > "${STUB_LOG}"
    echo '{"@level":"info"}' > "${log}"
    run read_the_state "${file}" failure
    [ "${status}" -ne 0 ]
    [ ! -s "${STUB_LOG}" ]
    # The log reports another error, and nothing about the file that is there.
    echo '{"@level":"error","diagnostic":{"summary":"creating bucket"}}' > "${log}"
    echo "raw state" > "${unsaved}"
    run read_the_state "${file}" failure
    [ "${status}" -ne 0 ]
    [ ! -s "${STUB_LOG}" ]
    rm "${unsaved}"
    # Terraform could not write the file either.
    echo '{"@level":"error","diagnostic":{"summary":"Failed to persist state to backend"}}' > "${log}"
    run read_the_state "${file}" failure
    [ "${status}" -ne 0 ]
    [ ! -s "${STUB_LOG}" ]
    # Terraform wrote the file, and the state is saved.
    echo "raw state" > "${unsaved}"
    read_the_state "${file}" failure
    [ "$(cat "${STUB_LOG}")" = "$(printf 'terraform state push %s\nterraform show -json' "${moved}")" ]
    [ ! -e "${unsaved}" ]
    # The state is refused.
    : > "${STUB_LOG}"
    echo "raw state" > "${unsaved}"
    touch "${BATS_TEST_TMPDIR}/refuse"
    run read_the_state "${file}" failure
    [ "${status}" -ne 0 ]
    [ "$(cat "${STUB_LOG}")" = "terraform state push ${moved}" ]
    rm "${BATS_TEST_TMPDIR}/refuse"
    # After an apply that worked, no file is pushed.
    : > "${STUB_LOG}"
    echo "planted" > "${unsaved}"
    read_the_state "${file}" success
    [ "$(cat "${STUB_LOG}")" = "terraform show -json" ]
    rm "${unsaved}"
  done
}

@test "the workflows that run Terraform themselves stop before init when an earlier apply left its state unsaved" {
  local file check
  for file in iac/own-terraform.yml iac/tracked-own-terraform.yml; do
    check="$(grep -A1 -F '[[ ! -e ./errored.tfstate' "${REPO_ROOT}/examples/${file}")"
    grep -A2 -F '[[ ! -e ./errored.tfstate' "${REPO_ROOT}/examples/${file}" | tail -1 | grep -q 'terraform init '
    mkdir -p "${BATS_TEST_TMPDIR}/unit"
    (cd "${BATS_TEST_TMPDIR}/unit" && bash -ec "${check}")
    ln -s /nonexistent "${BATS_TEST_TMPDIR}/unit/errored.tfstate"
    run bash -ec "cd '${BATS_TEST_TMPDIR}/unit'; ${check}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"already holds errored.tfstate"* ]]
    rm "${BATS_TEST_TMPDIR}/unit/errored.tfstate"
  done
}
