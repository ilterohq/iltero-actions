#!/usr/bin/env bats
#
# Rules every action and workflow in the repository must follow.

load test_helper

# Prints every action, workflow and example workflow file, one per line.
yaml_files() {
  cd "${REPO_ROOT}" && git ls-files --cached --others --exclude-standard -- 'action.yml' '*/action.yml' '.github/workflows/*.yml' 'examples/*/*.yml'
}

# Prints every action file: the setup action at the repository's root, and
# each other action in its own folder.
action_files() {
  cd "${REPO_ROOT}" && git ls-files --cached --others --exclude-standard -- 'action.yml' '*/action.yml'
}

@test "the setup action is the action at the repository's root, and the action files include it" {
  grep -qx 'name: Iltero Setup' "${REPO_ROOT}/action.yml"
  action_files | grep -qx 'action.yml'
  [ ! -e "${REPO_ROOT}/setup" ]
}

@test "Dependabot lists only folders that exist" {
  local directory count=0
  while IFS= read -r directory; do
    [ -d "${REPO_ROOT}${directory}" ] || { echo "${directory} does not exist"; false; }
    count=$((count + 1))
  done < <(sed -n 's/^      - "\(\/[^"]*\)"$/\1/p' "${REPO_ROOT}/.github/dependabot.yml")
  [ "${count}" -gt 0 ]
}

@test "every action runs the shared scripts of its own commit, found from its own folder" {
  local file prefix bad=""
  while IFS= read -r file; do
    if [ "${file}" = "action.yml" ]; then prefix='${GITHUB_ACTION_PATH}/scripts/'; else prefix='${GITHUB_ACTION_PATH}/../scripts/'; fi
    bad+="$(grep -nE 'scripts/[A-Za-z0-9_/.-]+\.(sh|py)' "${REPO_ROOT}/${file}" | grep -vF "${prefix}" | sed "s|^|${file}:|")"
  done < <(action_files)
  [ -z "${bad}" ] || { echo "${bad}"; false; }
}

@test "every uses: names a full commit SHA with a version comment" {
  local file bad=""
  while IFS= read -r file; do
    bad+="$(grep -nE '^\s*-?\s*uses:' "${REPO_ROOT}/${file}" \
      | grep -vE 'uses: [^@[:space:]]+@[0-9a-f]{40} # v[0-9]' \
      | grep -vE 'uses: \./' | sed "s|^|${file}:|")"
  done < <(yaml_files)
  [ -z "${bad}" ] || { echo "${bad}"; false; }
}

@test "no action calls another action of this repository through uses:" {
  local file bad=""
  while IFS= read -r file; do
    bad+="$(grep -nE 'uses: (\./|ilterohq/iltero-actions)' "${REPO_ROOT}/${file}" | sed "s|^|${file}:|")"
  done < <(action_files)
  [ -z "${bad}" ] || { echo "${bad}"; false; }
}

@test "no run: block in an action, workflow or example contains an expression" {
  local file
  for file in $(yaml_files); do
    run awk '
      /^[[:space:]]*(-[[:space:]]+)?run:/ { in_run = 1; indent = match($0, /[^ ]/); if (index($0, "${{")) { print FILENAME ":" NR; bad = 1 } next }
      in_run && NF && match($0, /[^ ]/) <= indent { in_run = 0 }
      in_run && index($0, "${{") { print FILENAME ":" NR; bad = 1 }
      END { exit bad }' "${REPO_ROOT}/${file}"
    [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  done
}

@test "no action or action script uses jq or yq" {
  run bash -c "cd '${REPO_ROOT}' && grep -rnwE 'jq|yq' --include='*.sh' --include='*.py' --include=action.yml scripts action.yml */action.yml"
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
}

@test "every script runs Python isolated from the folder it runs in" {
  run bash -c "cd '${REPO_ROOT}' && grep -rnE --include='*.sh' --include=action.yml 'python[0-9.]*\"? ' scripts action.yml */action.yml | grep -vE 'python[0-9.]*\"? -I '"
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
}

# The pinned checksums of the Terraform adapter.
TERRAFORM_CHECKSUMS="${REPO_ROOT}/scripts/iac/tools/terraform/checksums.sha256"

@test "deploy and preview default to terraform at the adapter's default version, pinned for each runner architecture" {
  local action version
  for action in deploy preview; do
    awk '/^  tool:$/ { inside = 1 } inside && /^    default: / { print $2; exit }' "${REPO_ROOT}/${action}/action.yml" \
      | grep -qx terraform
    awk '/^  tool-version:$/ { inside = 1 } inside && /^    default: / { print $2; exit }' "${REPO_ROOT}/${action}/action.yml" \
      | grep -qx '""'
  done
  version="$(sed -n 's/^readonly TOOL_DEFAULT_VERSION="\(.*\)"$/\1/p' "${REPO_ROOT}/scripts/iac/tools/terraform/tool.sh")"
  [ -n "${version}" ]
  grep -qE "^[0-9a-f]{64}  terraform_${version}_linux_amd64\.zip$" "${TERRAFORM_CHECKSUMS}"
  grep -qE "^[0-9a-f]{64}  terraform_${version}_linux_arm64\.zip$" "${TERRAFORM_CHECKSUMS}"
}

@test "every records and report upload keeps its artifact for the retention-days input, empty by default" {
  local file
  for file in deploy verify record-iac record-image; do
    [ "$(grep -c 'uses: actions/upload-artifact@' "${REPO_ROOT}/${file}/action.yml")" -eq \
      "$(grep -cx '        retention-days: ${{ inputs.retention-days }}' "${REPO_ROOT}/${file}/action.yml")" ]
    grep -A5 '^  retention-days:$' "${REPO_ROOT}/${file}/action.yml" | grep -qx '    default: ""'
    # The check step gets the input, so a bad value stops the job before anything runs.
    grep -A5 'name: Check the event and the job' "${REPO_ROOT}/${file}/action.yml" \
      | grep -qx '        RETENTION_DAYS: ${{ inputs.retention-days }}'
  done
}

@test "record-image fails on failed assertions unless the workflow says otherwise" {
  grep -A10 '^  fail-on-failed-assertions:$' "${REPO_ROOT}/record-image/action.yml" | grep -qx '    default: "true"'
}

@test "an empty records upload of record-iac and record-image gives a warning" {
  local file
  for file in record-iac record-image; do
    grep -A8 'name: Upload the records' "${REPO_ROOT}/${file}/action.yml" | grep -qx '        if-no-files-found: warn'
  done
}

@test "no script that an action runs reads the CLI's records or contract package itself" {
  # The one line allowed is in release-check.sh, which runs only in this
  # repository's Release workflow. The test below keeps it out of the actions.
  run bash -c "cd '${REPO_ROOT}' && grep -rE 'iltero_schemas|expected_stages|json\.load\(record' --include='*.sh' --include=action.yml scripts action.yml */action.yml"
  [ "${output}" = 'scripts/release-check.sh:readonly OPA_PIN_FILE="iltero_schemas/opa/PIN.json"' ] || { echo "${output}"; false; }
}

@test "no action runs the release check" {
  run bash -c "cd '${REPO_ROOT}' && grep -rnI 'release-check' --exclude-dir=__pycache__ scripts action.yml */action.yml | grep -v '^scripts/release-check.sh:'"
  [ "${status}" -eq 1 ] && [ -z "${output}" ] || { echo "${output}"; false; }
}

@test "no tracked file holds a NUL byte" {
  run bash -c "cd '${REPO_ROOT}' && git ls-files -z | python3 -I scripts/find-nul-bytes.py"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "the NUL-byte check finds a file that holds one, and fails on a missing file" {
  printf 'echo "\0"\n' > "${BATS_TEST_TMPDIR}/with-nul.sh"
  echo 'clean' > "${BATS_TEST_TMPDIR}/clean.sh"
  run bash -c "printf '%s\0' '${BATS_TEST_TMPDIR}/clean.sh' '${BATS_TEST_TMPDIR}/with-nul.sh' | python3 -I '${REPO_ROOT}/scripts/find-nul-bytes.py'"
  [ "${status}" -eq 1 ]
  [ "${output}" = "${BATS_TEST_TMPDIR}/with-nul.sh" ]
  run bash -c "printf '%s\0' '${BATS_TEST_TMPDIR}/missing.sh' | python3 -I '${REPO_ROOT}/scripts/find-nul-bytes.py'"
  [ "${status}" -ne 0 ]
}

@test "no file names an Iltero secret" {
  run bash -c "cd '${REPO_ROOT}' && git grep -nE 'ILTERO_(TOKEN|REGISTRY_TOKEN|RUN_TOKEN|OIDC_TOKEN)' -- ':!tests/structure.bats'"
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
}

@test "every action checks the event before anything else" {
  local file first
  for file in $(action_files); do
    first="$(grep -m1 -E '^\s*(run|uses):' "${REPO_ROOT}/${file}")"
    [[ "${first}" == *'scripts/'*'.sh" check'* ]] || { echo "${file}: first step is '${first}'"; false; }
  done
}

@test "every pinned Terraform checksum is well formed, and there is at least one" {
  [ -s "${TERRAFORM_CHECKSUMS}" ]
  run grep -vcE '^[0-9a-f]{64}  terraform_[0-9]+\.[0-9]+\.[0-9]+_linux_(amd64|arm64)\.zip$' "${TERRAFORM_CHECKSUMS}"
  [ "${output}" = "0" ]
}

@test "CI pins the secret scanner's image to the same release as its action, and to a digest" {
  local ci="${REPO_ROOT}/.github/workflows/ci.yml" release
  release="$(sed -n 's/^ *uses: trufflesecurity\/trufflehog@[0-9a-f]\{40\} # v\([0-9.]*\)$/\1/p' "${ci}")"
  [[ "${release}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
  grep -A 2 "uses: trufflesecurity/trufflehog@" "${ci}" | grep -qE "^ +version: ${release//./\\.}@sha256:[0-9a-f]{64}$"
}

@test "the CLI and iltero-schemas are pinned once each, and every package has a version and SHA-256 hashes" {
  local requirements="${REPO_ROOT}/pins/cli-requirements.txt"
  [ "$(grep -cE '^iltero-cli==[0-9]+\.[0-9]+\.[0-9]+((a|b|rc)[0-9]+)? \\$' "${requirements}")" -eq 1 ]
  [ "$(grep -cE '^iltero-schemas==[0-9]+\.[0-9]+\.[0-9]+((a|b|rc)[0-9]+)? \\$' "${requirements}")" -eq 1 ]
  run grep -vE '^(#.*|[a-z0-9._-]+==[a-z0-9.]+( ; .+)? \\|    --hash=sha256:[0-9a-f]{64}( \\)?)$' "${requirements}"
  [ -z "${output}" ] || { echo "${output}"; false; }
}

@test "every run: step of a composite action names its shell" {
  local file bad=""
  for file in $(action_files); do
    bad+="$(awk '
      /^    - / { if (step && has_run && !has_shell) print FILENAME ":" start; step = 1; start = NR; has_run = 0; has_shell = 0 }
      /^      run:/ || /^    - run:/ { has_run = 1 }
      /^      shell: / || /^    - shell: / { has_shell = 1 }
      END { if (step && has_run && !has_shell) print FILENAME ":" start }' "${REPO_ROOT}/${file}")"
  done
  [ -z "${bad}" ] || { echo "${bad}"; false; }
}

@test "every action that runs in the project takes its directory as project-directory, '.' by default, and runs its steps there" {
  local action file
  for action in close deploy preview record-iac record-image verify; do
    file="${REPO_ROOT}/${action}/action.yml"
    grep -q '^  project-directory:$' "${file}" || { echo "${action} has no project-directory input"; false; }
    awk '/^  project-directory:$/ { inside = 1; next } inside && /^  [^ ]/ { exit } inside && /^    default:/ { print $2 }' \
      "${file}" | grep -qx '"\."' || { echo "${action}'s project-directory does not default to '.'"; false; }
    [ "$(grep -c 'working-directory: ${{ inputs.project-directory }}' "${file}")" -ge 1 ] \
      || { echo "${action} does not run in project-directory"; false; }
    [ "$(grep -c '^ *working-directory:' "${file}")" = "$(grep -c 'working-directory: ${{ inputs.project-directory }}' "${file}")" ] \
      || { echo "${action} has a step that does not run in project-directory"; false; }
  done
  run grep -rn 'inputs\.working-directory\|^  working-directory:' "${REPO_ROOT}"/action.yml "${REPO_ROOT}"/*/action.yml
  [ "${status}" -eq 1 ]
}

@test "every tool adapter is supported, and every supported tool has an adapter that defines the whole interface" {
  local adapters supported tool
  adapters="$(cd "${REPO_ROOT}/scripts/iac/tools" && ls -d -- */ | tr -d / | sort | paste -sd' ' -)"
  supported="$(bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; source '${REPO_ROOT}/scripts/iac/lib/tool.sh'; printf '%s\\n' \"\${SUPPORTED_TOOLS[@]}\" | sort | paste -sd' ' -")"
  [ "${adapters}" = "${supported}" ]
  for tool in ${supported}; do
    # load_tool stops when the adapter misses any function or constant of the interface.
    run bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; source '${REPO_ROOT}/scripts/iac/lib/tool.sh'; load_tool '${tool}'"
    [ "${status}" -eq 0 ] || { echo "${tool}: ${output}"; false; }
  done
}

@test "an adapter that misses part of the interface is refused" {
  local copy="${BATS_TEST_TMPDIR}/scripts"
  cp -R "${REPO_ROOT}/scripts" "${copy}"
  sed -i '/^tool_apply() {/,/^}/d' "${copy}/iac/tools/terraform/tool.sh"
  run bash -c "source '${copy}/lib/common.sh'; source '${copy}/iac/lib/tool.sh'; load_tool terraform"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The adapter of the tool 'terraform' does not define tool_apply."* ]]
}

@test "the cloud adapters give deploy credential names and preview mock credentials" {
  run bash -c "source '${REPO_ROOT}/scripts/lib/common.sh'; source '${REPO_ROOT}/scripts/iac/lib/cloud-credentials.sh'
    [[ \${#CLOUD_CREDENTIAL_ENV[@]} -gt 0 && \${#PREVIEW_CREDENTIAL_ENV[@]} -gt 0 ]]"
  [ "${status}" -eq 0 ]
}

# Runs COMMANDS, which load an adapter, and expects them to stop with MESSAGE.
refuses_adapter() {
  local commands="$1" message="$2"
  run bash -c "${commands}"
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
  [[ "${output}" == *"${message}"* ]] || { echo "${output}"; false; }
}

@test "a cloud adapter that signs in but misses part of the interface is refused" {
  local copy="${BATS_TEST_TMPDIR}/scripts" name
  for name in accepts_identity check_sign_in sign_in; do
    rm -rf "${copy}"
    cp -R "${REPO_ROOT}/scripts" "${copy}"
    sed -i "/^aws_${name}() {/,/^}/d" "${copy}/iac/clouds/aws.sh"
    refuses_adapter "source '${copy}/lib/common.sh'; source '${copy}/iac/lib/cloud-credentials.sh'" \
      "The adapter of the cloud 'aws' does not define aws_${name}."
  done
}

@test "a file of a Terraform provider that does not define its function is refused" {
  local copy="${BATS_TEST_TMPDIR}/scripts"
  cp -R "${REPO_ROOT}/scripts" "${copy}"
  : > "${copy}/iac/tools/terraform/providers/example.sh"
  refuses_adapter "source '${copy}/lib/common.sh'; source '${copy}/iac/lib/tool.sh'; load_tool terraform" \
    "The file of Terraform's provider 'example' does not define terraform_preview_provider_example."
}

@test "every image scanner's adapter is supported, and every supported scanner has an adapter that defines the whole interface" {
  local adapters supported scanner copy="${BATS_TEST_TMPDIR}/scripts"
  adapters="$(cd "${REPO_ROOT}/scripts/image/scanners" && ls -- *.sh | sed 's/\.sh$//' | sort | paste -sd' ' -)"
  supported="$(bash -c "source '${REPO_ROOT}/scripts/image/scan.sh'; printf '%s\\n' \"\${SUPPORTED_SCANNERS[@]}\" | sort | paste -sd' ' -")"
  [ "${adapters}" = "${supported}" ]
  for scanner in ${supported}; do
    run bash -c "source '${REPO_ROOT}/scripts/image/scan.sh'; load_scanner '${scanner}'"
    [ "${status}" -eq 0 ] || { echo "${scanner}: ${output}"; false; }
  done
  cp -R "${REPO_ROOT}/scripts" "${copy}"
  sed -i '/^grype_scan() {/,/^}/d' "${copy}/image/scanners/grype.sh"
  refuses_adapter "source '${copy}/image/scan.sh'; load_scanner grype" "The adapter of the scanner 'grype' does not define grype_scan."
}

@test "the shared scripts name no cloud and no IaC tool: only the adapters do" {
  # The list of supported tools, and the examples of an adapter's private
  # prefix, are the only places outside the adapters.
  cd "${REPO_ROOT}/scripts"
  # The search works: it finds the adapters themselves.
  grep -rqEi '(^|[^a-z])aws([^a-z]|$)' iac/clouds
  run bash -c "grep -rnEi '(^|[^a-z])(aws|amazon|azure|gcp|google|terraform|tofu)([^a-z]|$)' --include='*.sh' --include='*.py' \
    iac image lib setup.sh close.sh | grep -vE '^iac/(clouds|tools)/|SUPPORTED_TOOLS=|for example (terraform_ and TERRAFORM_|aws_ and AWS_)|# example aws_ and AWS_'"
  [ -z "${output}" ] || { echo "${output}"; false; }
}

@test "Terraform's default version is the newest one pinned, and the docs name it" {
  local default newest
  default="$(sed -n 's/^readonly TOOL_DEFAULT_VERSION="\(.*\)"$/\1/p' "${REPO_ROOT}/scripts/iac/tools/terraform/tool.sh")"
  newest="$(sed -E 's/.*terraform_([0-9.]+)_linux.*/\1/' "${TERRAFORM_CHECKSUMS}" | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)"
  [ "${default}" = "${newest}" ]
  grep -q "Terraform ${default}" "${REPO_ROOT}/docs/README.md"
}

@test "the end-to-end test stack needs no Iltero account and runs no starter assertion" {
  local config="${REPO_ROOT}/tests/e2e/stack/.iltero/config.yml"
  ! grep -q '^platform:' "${config}" || false
  grep -qx '  include_starter_assertions: false' "${config}"
}

@test "the end-to-end CI job, which runs pull request code, may only read the repository and keeps no credential" {
  local ci="${REPO_ROOT}/.github/workflows/ci.yml" job
  job="$(awk '/^  [a-z-]+:$/ { inside = ($1 == "end-to-end:") } inside' "${ci}")"
  [ -n "${job}" ]
  [ "$(grep -E '^      [a-z-]+: (read|write)' <<< "${job}")" = "      contents: read" ]
  ! grep -q 'id-token' <<< "${job}" || false
  [ "$(grep -c 'persist-credentials: false' <<< "${job}")" -eq "$(grep -c 'actions/checkout@' <<< "${job}")" ]
}

@test "the end-to-end CI job always runs, and its failure fails CI" {
  local ci="${REPO_ROOT}/.github/workflows/ci.yml" job
  job="$(awk '/^  [a-z-]+:$/ { inside = ($1 == "end-to-end:") } inside' "${ci}")"
  [ -n "${job}" ]
  ! grep -qE '^    (if|needs|continue-on-error):' <<< "${job}" || false
  ! grep -q 'continue-on-error' <<< "${job}" || false
}

@test "every action that names a work folder says what to do when the runner has no sha256sum" {
  local script
  while IFS= read -r script; do
    grep -qF 'stack="$(stack_work_folder_name)" || die "The action could not run sha256sum, which it requires to name its work folder. Install it on the runner."' "${script}" \
      || { echo "${script}"; false; }
  done < <(grep -rlF 'stack="$(stack_work_folder_name)"' "${REPO_ROOT}/scripts")
}

@test "verify passes its run statement to its script" {
  grep -qxF '        RUN_STATEMENT: ${{ inputs.run-statement }}' "${REPO_ROOT}/verify/action.yml"
}

@test "every script an action runs loads the shared helpers, which clear the signing keys file setting" {
  local script count=0
  while IFS= read -r script; do
    grep -qE '^source "\$\(dirname "\$\{BASH_SOURCE\[0\]\}"\)/(\.\./)?lib/common\.sh"$' "${REPO_ROOT}/${script}"
    count=$((count + 1))
  done < <(cat "${REPO_ROOT}"/action.yml "${REPO_ROOT}"/*/action.yml | grep -oE 'scripts/[A-Za-z0-9_/.-]+\.sh' | sort -u)
  [ "${count}" -gt 0 ]
}
