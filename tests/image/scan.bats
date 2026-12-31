#!/usr/bin/env bats
#
# Tests for scripts/image/scan.sh, the body of the `scan-image` action. Each
# test runs a copy of the scripts, so it can pin checksums of its own.

# The stubs these tests write expand their variables when they run, not here.
# shellcheck disable=SC2016

load ../test_helper

readonly GRYPE_ARCHIVE="grype_0.122.1_linux_amd64.tar.gz"
readonly TRIVY_ARCHIVE="trivy_0.76.2_Linux-64bit.tar.gz"

setup() {
  make_runner
  stub_curl
  cp -r "${REPO_ROOT}/scripts" "${BATS_TEST_TMPDIR}/scripts"
  SCAN="${BATS_TEST_TMPDIR}/scripts/image/scan.sh"
  # The copy finds skopeo in a system folder of the test's own.
  SYSTEM="${BATS_TEST_TMPDIR}/system"
  mkdir -p "${SYSTEM}"
  sed -i "s|^readonly SCRUBBED_PATH=.*|readonly SCRUBBED_PATH=\"${SYSTEM}:/usr/bin:/bin\"|" "${SCAN}"
  grep -qx "readonly SCRUBBED_PATH=\"${SYSTEM}:/usr/bin:/bin\"" "${SCAN}"
  CHECKSUMS="${BATS_TEST_TMPDIR}/scripts/image/scanners/checksums.sha256"
  DIGEST="$(printf 'b%.0s' {1..64})"
  export IMAGE="ghcr.io/acme/api@sha256:${DIGEST}"
  export PLATFORMS="linux/amd64,linux/arm64"
  export SCANNERS="grype,trivy"
  export REGISTRY_USERNAME="" REGISTRY_PASSWORD=""
  FOLDER="${RUNNER_TEMP}/iltero-image-scan/${DIGEST}"
  : > "${CHECKSUMS}"
  scanner_release grype "${GRYPE_ARCHIVE}" "0.122.1"
  scanner_release trivy "${TRIVY_ARCHIVE}" "0.76.2"
  stub_skopeo
}

# Writes a release archive ARCHIVE of SCANNER whose program reports VERSION
# and logs each call with its arguments, its folder and its environment's
# names. Pins it in the copied checksums.
scanner_release() {
  local scanner="$1" archive="$2" version="$3"
  local build="${BATS_TEST_TMPDIR}/build-${scanner}"
  mkdir -p "${build}"
  cat > "${build}/${scanner}" << STUB
#!/bin/bash
echo "${scanner} \$* | \$(pwd) | \$(env | cut -d= -f1 | sort | tr '\n' ' ')" >> "${STUB_LOG}"
input="\$(cat)"
echo "${scanner} stdin=\${input}" >> "${STUB_LOG}"
[[ ! -d "${FOLDER}/databases" ]] || echo "${scanner} beside: \$(ls "${FOLDER}/databases" | tr '\n' ' ')" >> "${STUB_LOG}"
[[ ! -e "${BATS_TEST_TMPDIR}/leave-${scanner}" ]] || { sleep 300 & echo "\$!" >> "${BATS_TEST_TMPDIR}/left-${scanner}"; }
case "\$*" in
  version | --version) echo "Version:   ${version}" ;;
  *download-db-only*) mkdir -p "\${4}/db" && echo '{"built":"db"}' > "\${4}/db/metadata.json" ;;
  *download-java-db-only*) mkdir -p "\${4}/java-db" && echo '{"built":"java"}' > "\${4}/java-db/metadata.json" ;;
  "db update") ;;
  layout*) echo '{"grype":"report"}'; echo '{"packages":true}' > packages.json ;;
  image*) echo '{"trivy":"report"}' ;;
esac
[[ "\$*" != *--input* || ! -e "${BATS_TEST_TMPDIR}/fail-scan-${scanner}" ]] || { echo "::warning::${scanner} <failed>" >&2; exit 3; }
[[ ! -e "${BATS_TEST_TMPDIR}/fail-${scanner}" ]] || { echo "::warning::${scanner} <failed>" >&2; exit 3; }
exit 0
STUB
  chmod +x "${build}/${scanner}"
  tar -czf "${FIXTURES}/${archive}" -C "${build}" "${scanner}"
  echo "$(sha256_of "${FIXTURES}/${archive}")  ${archive}" >> "${CHECKSUMS}"
}

# A skopeo stub in the test's system folder that logs each call with its
# arguments, its environment's names and what it reads on standard input, and
# makes the folder of each oci: destination. skopeo runs with a scrubbed
# environment, so the stub holds the paths it needs.
stub_skopeo() {
  stub skopeo '
if [[ "$*" == "copy --help" ]]; then
  [[ -e "'"${BATS_TEST_TMPDIR}"'/old-skopeo" ]] || echo "  --preserve-digests   fail when a digest would change"
  exit 0
fi
input=""
[[ "$*" != *--password-stdin* ]] || input="$(cat)"
echo "skopeo $* | stdin=${input} | $(env | cut -d= -f1 | sort | tr "\n" " ")" >> "'"${STUB_LOG}"'"
for arg in "$@"; do last="${arg}"; done
[[ "${last}" != oci:* ]] || mkdir -p "${last#oci:}"
[[ ! -e "'"${BATS_TEST_TMPDIR}"'/fail-skopeo" ]] || { echo "::warning::skopeo <failed>" >&2; exit 1; }
exit 0'
  mv "${STUBS}/skopeo" "${SYSTEM}/skopeo"
}

# Runs every step of the action in order.
scan_all() {
  "${SCAN}" check && "${SCAN}" install && "${SCAN}" copy && "${SCAN}" scan
}

# Prints the value of the multi-line output NAME.
lines_output() {
  awk -v name="$1" '
    index($0, name "<<") == 1 { delimiter = substr($0, length(name) + 3); inside = 1; next }
    inside && $0 == delimiter { exit }
    inside { print }' "${GITHUB_OUTPUT}"
}

# --- check -------------------------------------------------------------------

@test "check refuses pull_request_target and workflow_run events" {
  local event
  for event in pull_request_target workflow_run; do
    GITHUB_EVENT_NAME="${event}" run "${SCAN}" check
    [ "${status}" -eq 1 ]
  done
}

@test "the action checks the event first and passes each input to its step" {
  local file="${REPO_ROOT}/scan-image/action.yml" step
  for step in check install copy scan; do
    grep -qF "image/scan.sh\" ${step}'" "${file}"
  done
  [ "$(grep -c '        IMAGE: ${{ inputs.image }}' "${file}")" -eq 4 ]
  [ "$(grep -c '        PLATFORMS: ${{ inputs.platforms }}' "${file}")" -eq 4 ]
  [ "$(grep -c '        SCANNERS: ${{ inputs.scanners }}' "${file}")" -eq 4 ]
  [ "$(grep -c '        REGISTRY_PASSWORD: ${{ inputs.registry-password }}' "${file}")" -eq 2 ]
}

@test "only the steps that check the inputs and copy the image get the registry login" {
  local file="${REPO_ROOT}/scan-image/action.yml"
  run awk '/^    - name:/ { step = $0 } /REGISTRY_(USERNAME|PASSWORD):/ { print step }' "${file}"
  [ "$(sort -u <<< "${output}")" = "$(printf '%s\n' '    - name: Check the event and the inputs' '    - name: Copy the image from its registry')" ]
}

@test "check refuses an image that is not named by its digest with its registry's host" {
  local image
  for image in "ghcr.io/acme/api:1.0" "acme/api@sha256:${DIGEST}" "ghcr.io/acme/api:1.0@sha256:${DIGEST}" \
    "ghcr.io/acme/api@sha256:abc" "-ghcr.io/acme/api@sha256:${DIGEST}" $'ghcr.io/acme/api@sha256:'"${DIGEST}"$'\nx'; do
    IMAGE="${image}" run "${SCAN}" check
    [ "${status}" -eq 1 ]
  done
  [[ "${output}" == *"The image input must be one line"* ]]
}

@test "check accepts a registry named by a host with a port, or localhost" {
  local image
  for image in "registry.example.com:5000/api@sha256:${DIGEST}" "localhost:5000/api@sha256:${DIGEST}" \
    "localhost/api@sha256:${DIGEST}"; do
    IMAGE="${image}" run "${SCAN}" check
    [ "${status}" -eq 0 ]
  done
}

@test "check refuses a platform list that is not platforms separated by commas, or names one twice" {
  local platforms
  for platforms in "" "linux/amd64, linux/arm64" "linux/amd64," "linux" "linux/amd64,linux/amd64"; do
    PLATFORMS="${platforms}" run "${SCAN}" check
    [ "${status}" -eq 1 ]
  done
}

@test "check refuses a scanner list that is empty, names an unknown scanner, or names one twice" {
  local scanners
  for scanners in "" "clair" "grype trivy" "grype,grype"; do
    SCANNERS="${scanners}" run "${SCAN}" check
    [ "${status}" -eq 1 ]
  done
}

@test "check refuses a registry user name without a password, and a password without a user name" {
  REGISTRY_USERNAME="octocat" run "${SCAN}" check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Give both registry-username and registry-password, or neither."* ]]
  REGISTRY_PASSWORD="token" run "${SCAN}" check
  [ "${status}" -eq 1 ]
}

@test "check stops when the runner has no skopeo, or one that cannot keep an image's digests" {
  touch "${BATS_TEST_TMPDIR}/old-skopeo"
  run "${SCAN}" check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The runner's skopeo cannot keep an image's digests when it copies it."* ]]
  rm "${SYSTEM}/skopeo"
  # Search only the test's system folder, so the test does not find a skopeo installed on the machine.
  sed -i "s|^readonly SCRUBBED_PATH=.*|readonly SCRUBBED_PATH=\"${SYSTEM}\"|" "${SCAN}"
  grep -qx "readonly SCRUBBED_PATH=\"${SYSTEM}\"" "${SCAN}"
  run "${SCAN}" check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"scan-image requires skopeo in the runner's system folders"* ]]
}

@test "the action uses only the skopeo in the runner's system folders, never one on the job's PATH" {
  stub skopeo 'echo "planted $*" >> "'"${STUB_LOG}"'"; echo --preserve-digests'
  REGISTRY_USERNAME="octocat" REGISTRY_PASSWORD="s3cret-token" run bash -c '"$0" check && "$0" copy' "${SCAN}"
  [ "${status}" -eq 0 ]
  ! grep -q '^planted' "${STUB_LOG}" || false
  grep -q '^skopeo login ' "${STUB_LOG}"
}

@test "check starts each scan of an image in an empty folder" {
  mkdir -p "${FOLDER}/scans"
  touch "${FOLDER}/scans/old.json"
  run "${SCAN}" check
  [ "${status}" -eq 0 ]
  [ -d "${FOLDER}" ]
  [ ! -e "${FOLDER}/scans/old.json" ]
}

# --- install -----------------------------------------------------------------

@test "install downloads only the chosen scanners, checks each against its pinned checksum, and checks its version" {
  SCANNERS=grype run "${SCAN}" install
  [ "${status}" -eq 0 ]
  grep -qx "curl https://github.com/anchore/grype/releases/download/v0.122.1/${GRYPE_ARCHIVE}" "${STUB_LOG}"
  ! grep -q "curl .*trivy" "${STUB_LOG}" || false
  [ -x "${FOLDER}/tools/grype" ]
  [ ! -e "${FOLDER}/tools/${GRYPE_ARCHIVE}" ]
  [[ "${output}" == *"Installed grype 0.122.1, checked against its pinned checksum."* ]]
}

@test "install downloads each scanner's archive for an ARM64 runner" {
  scanner_release grype grype_0.122.1_linux_arm64.tar.gz 0.122.1
  scanner_release trivy trivy_0.76.2_Linux-ARM64.tar.gz 0.76.2
  RUNNER_ARCH=ARM64 run "${SCAN}" install
  [ "${status}" -eq 0 ]
  grep -q "curl .*/grype_0.122.1_linux_arm64.tar.gz" "${STUB_LOG}"
  grep -q "curl https://github.com/aquasecurity/trivy/releases/download/v0.76.2/trivy_0.76.2_Linux-ARM64.tar.gz" "${STUB_LOG}"
}

@test "install stops when a download does not match its pinned checksum" {
  sed -i "s/^[0-9a-f]*  ${TRIVY_ARCHIVE}$/$(printf '0%.0s' {1..64})  ${TRIVY_ARCHIVE}/" "${CHECKSUMS}"
  run "${SCAN}" install
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"does not match its pinned checksum"* ]]
  [ ! -e "${FOLDER}/tools/trivy" ]
}

@test "install stops when no checksum is pinned for the scanner's archive" {
  sed -i "/${GRYPE_ARCHIVE}/d" "${CHECKSUMS}"
  run "${SCAN}" install
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"This release has no checksum for ${GRYPE_ARCHIVE}, so the action cannot check the download. This is a fault in this release of the Iltero actions, not in your workflow."* ]]
}

@test "install stops when a scanner reports another version than the pinned one" {
  : > "${CHECKSUMS}"
  scanner_release grype "${GRYPE_ARCHIVE}" "0.122.2"
  scanner_release trivy "${TRIVY_ARCHIVE}" "0.76.2"
  run "${SCAN}" install
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The installed grype does not report version 0.122.1. This is a fault in this release of the Iltero actions, not in your workflow. Report it at https://github.com/ilterohq/iltero-actions/issues."* ]]
}

@test "install stops when the download does not hold the scanner's program" {
  : > "${CHECKSUMS}"
  echo "other" > "${BATS_TEST_TMPDIR}/other"
  tar -czf "${FIXTURES}/${GRYPE_ARCHIVE}" -C "${BATS_TEST_TMPDIR}" other
  echo "$(sha256_of "${FIXTURES}/${GRYPE_ARCHIVE}")  ${GRYPE_ARCHIVE}" >> "${CHECKSUMS}"
  SCANNERS=grype run "${SCAN}" install
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"The action could not unpack grype from its download. tar's message in the log says why."* ]]
}

@test "install stops when a scanner does not run on the runner" {
  touch "${BATS_TEST_TMPDIR}/fail-grype"
  SCANNERS=grype run "${SCAN}" install
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"grype is installed, but it did not run on this runner. The log says why."* ]]
  commands_paused_around "::warning::grype <failed>"
}

# --- copy --------------------------------------------------------------------

@test "copy reads the image with all its platforms by its digest, keeping every digest, then copies each platform image" {
  PLATFORMS="linux/amd64,linux/arm/v7" run "${SCAN}" copy
  [ "${status}" -eq 0 ]
  grep -q "^skopeo --policy ${FOLDER}/policy.json copy --authfile ${FOLDER}/registry-login/auth.json --all --preserve-digests --retry-times 3 docker://${IMAGE} oci:${FOLDER}/layout |" "${STUB_LOG}"
  grep -q "^skopeo --policy ${FOLDER}/policy.json --override-os linux --override-arch amd64 copy --preserve-digests oci:${FOLDER}/layout oci:${FOLDER}/platforms/linux-amd64/layout |" "${STUB_LOG}"
  grep -q "^skopeo --policy ${FOLDER}/policy.json --override-os linux --override-arch arm --override-variant v7 copy --preserve-digests oci:${FOLDER}/layout oci:${FOLDER}/platforms/linux-arm-v7/layout |" "${STUB_LOG}"
}

@test "copy logs in with the password on standard input only, and removes the login when the step ends" {
  REGISTRY_USERNAME="octocat" REGISTRY_PASSWORD="s3cret-token" run "${SCAN}" copy
  [ "${status}" -eq 0 ]
  grep -q "^skopeo login --authfile ${FOLDER}/registry-login/auth.json --username octocat --password-stdin ghcr.io | stdin=s3cret-token |" "${STUB_LOG}"
  [ "$(grep -c 's3cret-token' "${STUB_LOG}")" -eq 1 ]
  [[ "${output}" == *"::add-mask::s3cret-token"* ]]
  [ ! -e "${FOLDER}/registry-login" ]
}

@test "copy masks every line of a registry password of several lines, except lines too short to mask" {
  REGISTRY_USERNAME="_json_key" REGISTRY_PASSWORD=$'{\n  "private_key": "k3y"\n  "id": "abcd"\n}' run "${SCAN}" copy
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'::add-mask::  "private_key": "k3y"'* ]]
  [[ "${output}" == *'::add-mask::  "id": "abcd"'* ]]
  [ "$(grep -c '^::add-mask::' <<< "${output}")" -eq 2 ]
  grep -qF 'stdin={' "${STUB_LOG}"
  [ ! -e "${FOLDER}/registry-login" ]
}

@test "copy reads the image without logging in when no registry login is given" {
  run "${SCAN}" copy
  [ "${status}" -eq 0 ]
  ! grep -q "^skopeo login" "${STUB_LOG}" || false
  [ ! -e "${FOLDER}/registry-login" ]
}

@test "skopeo and the scanners run with a scrubbed environment that keeps only the job's network settings" {
  export GITHUB_TOKEN=token DOCKER_CONFIG=/docker REGISTRY_AUTH_FILE=/auth.json GRYPE_DB_AUTO_UPDATE=true \
    TRIVY_SEVERITY=CRITICAL TRIVY_IGNOREFILE=/ignore HTTPS_PROXY=http://proxy:3128
  run scan_all
  [ "${status}" -eq 0 ]
  ! grep -E 'GITHUB_TOKEN|DOCKER_CONFIG|REGISTRY_AUTH_FILE|TRIVY_|GITHUB_OUTPUT|RUNNER_TEMP' "${STUB_LOG}" || false
  ! grep -E '^trivy .*GRYPE_' "${STUB_LOG}" || false
  [ "$(grep -c '^skopeo .* HTTPS_PROXY ' "${STUB_LOG}")" -eq 3 ]
  [ "$(grep -c 'GRYPE_DB_AUTO_UPDATE' "${STUB_LOG}")" -eq 2 ]
}

@test "a failed copy stops the step and shows skopeo's output with workflow commands off" {
  touch "${BATS_TEST_TMPDIR}/fail-skopeo"
  run "${SCAN}" copy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"skopeo could not copy ${IMAGE} from its registry. Check that the image was pushed. A private image also requires the registry-username and registry-password inputs. skopeo's output in the log says why."* ]]
  commands_paused_around "::warning::skopeo <failed>"
}

@test "a failed login says which inputs to check" {
  touch "${BATS_TEST_TMPDIR}/fail-skopeo"
  REGISTRY_USERNAME="octocat" REGISTRY_PASSWORD="s3cret-token" run "${SCAN}" copy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"skopeo could not log in to ghcr.io with the registry-username and registry-password inputs. Check both values. skopeo's output in the log says why."* ]]
}

@test "a platform that skopeo cannot copy is named, with the input to check" {
  sed -i '$d' "${SYSTEM}/skopeo"
  echo '[[ "$*" != *--override-arch* ]]' >> "${SYSTEM}/skopeo"
  run "${SCAN}" copy
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"skopeo could not copy the linux/amd64 image. Check that the build pushed this platform, or remove it from the platforms input. skopeo's output in the log says why."* ]]
}

# --- scan --------------------------------------------------------------------

@test "each scanner downloads its databases, then scans each platform image offline with the settings the CLI reads" {
  run scan_all
  [ "${status}" -eq 0 ]
  local platform="${FOLDER}/platforms/linux-amd64"
  grep -q "^grype db update | ${FOLDER}/work | " "${STUB_LOG}"
  grep -q "^trivy image --download-db-only --cache-dir ${FOLDER}/databases/trivy --config empty-trivy-config.yaml --skip-version-check --disable-telemetry --no-progress --timeout 60m | ${FOLDER}/work | " "${STUB_LOG}"
  grep -q "^trivy image --download-java-db-only --cache-dir ${FOLDER}/databases/trivy .* --timeout 60m | " "${STUB_LOG}"
  grep -q "^grype layout --from oci-dir --by-cve -o json -o cyclonedx-json=packages.json -c empty-grype-config.yaml | ${platform} | GRYPE_ALERTS_ENABLE_EOL_DISTRO_WARNINGS GRYPE_CHECK_FOR_APP_UPDATE GRYPE_DB_AUTO_UPDATE GRYPE_DB_CACHE_DIR GRYPE_DB_REQUIRE_UPDATE_CHECK GRYPE_DB_VALIDATE_AGE GRYPE_DB_VALIDATE_BY_HASH_ON_START GRYPE_EXTERNAL_SOURCES_ENABLE HOME " "${STUB_LOG}"
  grep -q "^trivy image --input layout --format json --scanners vuln --list-all-pkgs --show-suppressed --skip-db-update --skip-java-db-update --offline-scan --cache-backend memory --cache-dir ${FOLDER}/databases/trivy --config empty-trivy-config.yaml --ignorefile empty-ignore --skip-version-check --disable-telemetry --no-progress --timeout 60m | ${platform} | " "${STUB_LOG}"
  [ "$(grep -c '^grype layout ' "${STUB_LOG}")" -eq 2 ]
  [ "$(grep -c '^trivy image --input ' "${STUB_LOG}")" -eq 2 ]
}

@test "no scanner reads the list of platforms or scanners as its input, so none is skipped" {
  run scan_all
  [ "${status}" -eq 0 ]
  ! grep -E '^(grype|trivy) stdin=.' "${STUB_LOG}" || false
  [ "$(lines_output scanner-reports | wc -l)" -eq 4 ]
}

@test "a process a scanner leaves running is stopped when the scanner ends" {
  touch "${BATS_TEST_TMPDIR}/leave-grype"
  run scan_all
  [ "${status}" -eq 0 ]
  local pid
  [ -s "${BATS_TEST_TMPDIR}/left-grype" ]
  while read -r pid; do
    ! kill -0 "${pid}" 2> /dev/null || { echo "process ${pid} still runs"; false; }
  done < "${BATS_TEST_TMPDIR}/left-grype"
}

@test "scan writes each report, package list and database file into the scans folder, and names them in its outputs" {
  run scan_all
  [ "${status}" -eq 0 ]
  local scans="${FOLDER}/scans"
  [ "$(lines_output scanner-reports)" = "$(printf '%s\n' "grype ${scans}/grype-linux-amd64.json" "grype ${scans}/grype-linux-arm64.json" "trivy ${scans}/trivy-linux-amd64.json" "trivy ${scans}/trivy-linux-arm64.json")" ]
  [ "$(lines_output scanner-package-lists)" = "$(printf '%s\n' "${scans}/grype-linux-amd64-packages.json" "${scans}/grype-linux-arm64-packages.json")" ]
  [ "$(output_value vulnerability-database-metadata)" = "${scans}/trivy-vulnerability-database-metadata.json" ]
  [ "$(output_value java-database-metadata)" = "${scans}/trivy-java-database-metadata.json" ]
  [ "$(output_value image-layout)" = "${FOLDER}/layout" ]
  [ "$(output_value scans-directory)" = "${scans}" ]
  [ "$(cat "${scans}/grype-linux-amd64.json")" = '{"grype":"report"}' ]
  [ "$(cat "${scans}/grype-linux-amd64-packages.json")" = '{"packages":true}' ]
  [ "$(cat "${scans}/trivy-java-database-metadata.json")" = '{"built":"java"}' ]
  [ "$(find "${scans}" -type f | wc -l)" -eq 8 ]
}

@test "a scan with Grype alone names no Trivy database file" {
  SCANNERS=grype run scan_all
  [ "${status}" -eq 0 ]
  [ "$(output_value vulnerability-database-metadata)" = "" ]
  [ "$(output_value java-database-metadata)" = "" ]
  ! grep -q '^trivy ' "${STUB_LOG}" || false
}

@test "scan removes each platform's copy and the databases, and keeps the image's layout and the scans" {
  run scan_all
  [ "${status}" -eq 0 ]
  [ ! -e "${FOLDER}/platforms" ]
  [ ! -e "${FOLDER}/databases" ]
  [ -d "${FOLDER}/layout" ]
  [ -d "${FOLDER}/scans" ]
}

@test "scan keeps only one scanner's databases on the disk at a time" {
  run scan_all
  [ "${status}" -eq 0 ]
  [ "$(grep ' beside: ' "${STUB_LOG}" | sort -u)" = "$(printf '%s\n' "grype beside: grype " "trivy beside: trivy ")" ]
}

@test "a failed database download stops the step and shows the scanner's output with workflow commands off" {
  "${SCAN}" check && "${SCAN}" install && "${SCAN}" copy
  touch "${BATS_TEST_TMPDIR}/fail-trivy"
  run "${SCAN}" scan
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"trivy could not download its vulnerability database. Its output in the log says why. Check the runner's network access and free disk space, then run the job again."* ]]
  commands_paused_around "::warning::trivy <failed>"
}

@test "a scan that fails after another scanner has finished stops the step, shows the scanner's output with workflow commands off, and writes no output" {
  "${SCAN}" check && "${SCAN}" install && "${SCAN}" copy
  touch "${BATS_TEST_TMPDIR}/fail-scan-trivy"
  : > "${GITHUB_OUTPUT}"
  run "${SCAN}" scan
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Scanned the linux/arm64 image with grype."* ]] || false
  [[ "${output}" == *"trivy could not scan the linux/amd64 image. Its output in the log says why."* ]] || false
  [[ "${output}" != *"The scans are done."* ]] || false
  commands_paused_around "::warning::trivy <failed>"
  [ ! -s "${GITHUB_OUTPUT}" ]
}

@test "scan says what it starts before each download and each scan, and ends by saying that record-image comes next" {
  "${SCAN}" check && "${SCAN}" install && "${SCAN}" copy
  PLATFORMS=linux/amd64 SCANNERS=grype run "${SCAN}" scan
  [ "${status}" -eq 0 ]
  [ "${output}" = "$(printf '%s\n' \
    "Downloading the grype vulnerability database." \
    "Downloaded the grype vulnerability database." \
    "Scanning the linux/amd64 image with grype." \
    "Scanned the linux/amd64 image with grype." \
    "The scans are done. This action does not decide whether the image passes. Give its outputs to record-image, which records the scans.")" ]
}
