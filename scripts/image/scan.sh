#!/bin/bash
#
# Scans a pushed container image for known vulnerabilities, for the record of
# a local run. It copies the image from its registry into a folder on the
# runner, then runs each chosen scanner once for each platform image, at the
# version and with the settings the Iltero CLI reads. The scanners run with a
# scrubbed environment and fixed settings, and scan offline. Every file stays
# in the runner's temporary folder.
#
# Usage:
#   image/scan.sh check     Refuse untrusted events; check the inputs, the runner and skopeo.
#   image/scan.sh install   Install the chosen scanners, checked against the pinned checksums.
#   image/scan.sh copy      Copy the image from its registry with all its platforms, then
#                           copy each platform image into a folder of its own.
#   image/scan.sh scan      Download each scanner's database, scan each platform image and
#                           write the outputs.
#
# Environment:
#   IMAGE              The pushed image: repository@sha256:<digest>. The repository starts
#                      with its registry's host.
#   PLATFORMS          The platforms to scan, separated by commas, such as linux/amd64,linux/arm64.
#   SCANNERS           The scanners to run, separated by commas: grype, trivy or both.
#   REGISTRY_USERNAME  The user name that reads the image from its registry.
#   REGISTRY_PASSWORD  The password or token that reads the image from its registry. Both
#                      empty: the image is read without logging in.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/install.sh"

SCANNER_ADAPTER_DIRECTORY="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/scanners" > /dev/null && pwd)"
readonly SCANNER_ADAPTER_DIRECTORY
readonly SCANNER_CHECKSUMS="${SCANNER_ADAPTER_DIRECTORY}/checksums.sha256"
# The scanners scan-image can run. Each has an adapter in scanners/.
readonly SUPPORTED_SCANNERS=(grype trivy)
# The functions every adapter defines, each as <scanner>_<name>, so only
# the list above names a scanner. PROGRAM is the installed scanner, WORK the
# folder it runs in, and LOG the file that keeps its messages.
#   archive PLATFORM              Print the name of the release archive.
#   release_url ARCHIVE           Print the address to download ARCHIVE from.
#   version                       Print the version the scanner must report.
#   print_version PROGRAM WORK LOG
#                                 Print the scanner's version into LOG.
#   update_database PROGRAM DATABASE WORK LOG
#                                 Download the vulnerability database.
#   keep_database_files DATABASE SCANS
#                                 Keep the files that describe the database.
#                                 Set VULNERABILITY_DATABASE_METADATA and
#                                 JAVA_DATABASE_METADATA to those it has.
#   scan PROGRAM DATABASE FOLDER NAME SCANS LOG
#                                 Scan one platform's image. Add the report to
#                                 SCANNER_REPORT_LINES, and a package list,
#                                 when it writes one, to PACKAGE_LIST_PATHS.
readonly SCANNER_INTERFACE_FUNCTIONS=(archive release_url version print_version update_database keep_database_files scan)
# The folder, in the runner's temporary folder, that holds one folder for
# each image the job scans.
readonly SCAN_FOLDER_NAME="iltero-image-scan"
# The system folders where the action finds skopeo, and where skopeo and the
# scanners find programs. They get no folder of the job's own.
readonly SCRUBBED_PATH="/usr/bin:/bin"
# The program that runs each tool in a process group of its own.
readonly SETSID_PROGRAM="/usr/bin/setsid"
# How many times skopeo tries again when reading the image from its registry
# fails.
readonly REGISTRY_RETRY_TIMES=3
# The shortest line of a registry password that the action masks in the log.
# A shorter line, such as the { of a key file, would hide that text in every
# line of the log.
readonly MINIMUM_MASKED_LINE_LENGTH=4
# One platform as docker buildx build --platform takes it: the operating
# system, the architecture and, optionally, the variant.
readonly PLATFORM_PATTERN="[${LOWERCASE_LETTERS}${DIGITS}]+/[${LOWERCASE_LETTERS}${DIGITS}]+(/v[${DIGITS}]+)?"
# One part of a registry's host name, between two dots.
readonly HOST_LABEL_PATTERN="[${LOWERCASE_LETTERS}${DIGITS}]([${LOWERCASE_LETTERS}${DIGITS}-]*[${LOWERCASE_LETTERS}${DIGITS}])?"
# An image by its digest, from a registry named by its host: a name with a
# dot, a name with a port, or localhost.
readonly IMAGE_PATTERN="^((${HOST_LABEL_PATTERN}\.)+${HOST_LABEL_PATTERN}(:[${DIGITS}]+)?|${HOST_LABEL_PATTERN}:[${DIGITS}]+|localhost)/[${LOWERCASE_LETTERS}${DIGITS}._/-]+@sha256:[${LOWERCASE_HEX_DIGITS}]{64}$"

# Prints the folder that holds every file of this image's scan.
scan_folder() {
  local temp
  temp="$(runner_temp)" || return 1
  echo "${temp}/${SCAN_FOLDER_NAME}/${IMAGE##*@sha256:}"
}

# Prints the items of LIST, a list separated by commas, one per line.
list_items() {
  local items=()
  IFS=, read -r -a items <<< "$1"
  [[ ${#items[@]} -eq 0 ]] || printf '%s\n' "${items[@]}"
}

# Prints the platforms of the platforms input, one per line.
platforms() {
  list_items "${PLATFORMS}"
}

# Prints the scanners of the scanners input, one per line.
scanners() {
  list_items "${SCANNERS}"
}

# Prints the name of a platform's files and folder: the platform with each /
# as -.
platform_name() {
  echo "${1//\//-}"
}

# Stops unless the image, platforms and scanners inputs are valid.
check_inputs() {
  require_one_line image "${IMAGE:-}"
  [[ "${IMAGE:-}" =~ ${IMAGE_PATTERN} ]] \
    || die "The image input must name the pushed image by its digest, with its registry's host: registry.example.com/team/app@sha256:<64 hexadecimal digits>. It is '${IMAGE:-}'."
  [[ "${PLATFORMS:-}" =~ ^${PLATFORM_PATTERN}(,${PLATFORM_PATTERN})*$ ]] \
    || die "The platforms input must list one or more platforms, such as linux/amd64, separated by commas with no spaces. It is '${PLATFORMS:-}'."
  [[ -z "$(platforms | sort | uniq -d)" ]] || die "The platforms input names a platform more than once."
  local scanner supported
  [[ "${SCANNERS:-}" =~ ^[${LOWERCASE_LETTERS}]+(,[${LOWERCASE_LETTERS}]+)*$ ]] \
    || die "The scanners input must name one or more scanners, separated by commas with no spaces, such as grype,trivy. It is '${SCANNERS:-}'."
  while IFS= read -r scanner; do
    for supported in "${SUPPORTED_SCANNERS[@]}"; do
      [[ "${scanner}" != "${supported}" ]] || continue 2
    done
    die "scan-image cannot run the scanner '${scanner}'. It runs: ${SUPPORTED_SCANNERS[*]}."
  done < <(scanners)
  [[ -z "$(scanners | sort | uniq -d)" ]] || die "The scanners input names a scanner more than once."
  require_one_line registry-username "${REGISTRY_USERNAME:-}"
  if [[ -n "${REGISTRY_USERNAME:-}" && -z "${REGISTRY_PASSWORD:-}" ]] || [[ -z "${REGISTRY_USERNAME:-}" && -n "${REGISTRY_PASSWORD:-}" ]]; then
    die "Give both registry-username and registry-password, or neither."
  fi
}

# Prints the absolute path of skopeo, or stops when the runner has none that
# keeps an image's digests when it copies it.
skopeo_path() {
  local skopeo
  skopeo="$(PATH="${SCRUBBED_PATH}" command -v skopeo)" \
    || die "scan-image requires skopeo in the runner's system folders (${SCRUBBED_PATH}). Install it from the runner's system packages, for example with apt-get install skopeo."
  local help
  help="$("${skopeo}" copy --help 2> /dev/null)" || true
  [[ "${help}" == *--preserve-digests* ]] \
    || die "The runner's skopeo cannot keep an image's digests when it copies it. Install skopeo 1.6 or later."
  echo "${skopeo}"
}

cmd_check() {
  refuse_untrusted_event
  check_inputs
  runner_platform > /dev/null
  [[ -x "${SETSID_PROGRAM}" ]] || die "scan-image requires ${SETSID_PROGRAM} on the runner. Install the runner's util-linux package, which provides it."
  skopeo_path > /dev/null
  local folder
  folder="$(scan_folder)" || exit 1
  [[ "${folder}" != *:* ]] || die "The runner's temporary folder has a ':' in its path, which skopeo cannot read: ${folder}."
  rm -rf -- "${folder}"
  mkdir -p "${folder}"
}

# Loads the adapter of SCANNER, and checks that it defines the whole interface.
load_scanner() {
  local scanner="$1" name
  # shellcheck source=/dev/null
  source "${SCANNER_ADAPTER_DIRECTORY}/${scanner}.sh"
  for name in "${SCANNER_INTERFACE_FUNCTIONS[@]}"; do
    declare -F "${scanner}_${name}" > /dev/null \
      || die "The adapter of the scanner '${scanner}' does not define ${scanner}_${name}."
  done
}

# Prints the pinned SHA-256 of ARCHIVE, or stops when it is not pinned.
pinned_archive_sha256() {
  local archive="$1"
  local sha name
  # A last line with no newline at its end is read too.
  while read -r sha name || [[ -n "${sha}" ]]; do
    if [[ "${name}" == "${archive}" ]]; then
      echo "${sha}"
      return 0
    fi
  done < "${SCANNER_CHECKSUMS}"
  die_release_fault "This release has no checksum for ${archive}, so the action cannot check the download."
}

# Prints the path of SCANNER's program, installed in the scan's folder.
scanner_program() {
  echo "$(scan_folder)/tools/$1"
}

# Prints the variables every scanner and skopeo run with, as NAME=VALUE: a
# PATH that holds only system folders, a home folder and a temporary folder
# of their own, and the job's network settings.
scrubbed_environment() {
  local folder home name
  folder="$(scan_folder)" || return 1
  home="${folder}/home"
  echo "PATH=${SCRUBBED_PATH}"
  echo "HOME=${home}"
  echo "TMPDIR=${folder}/temporary"
  echo "XDG_CONFIG_HOME=${home}/.config"
  echo "XDG_CACHE_HOME=${home}/.cache"
  echo "XDG_DATA_HOME=${home}/.local/share"
  for name in "${NETWORK_SETTINGS[@]}"; do
    [[ -z "${!name:-}" ]] || echo "${name}=${!name}"
  done
}

# The file a tool reads as its standard input: none, except the registry
# password that skopeo login reads.
SCRUBBED_INPUT="/dev/null"

# Runs COMMAND with ARGS in the folder WORK, with only the scrubbed
# environment and the NAME=VALUE pairs given before "--", in a process group
# of its own, reading SCRUBBED_INPUT. Appends its messages to LOG. Writes its
# standard output to OUTPUT, or to LOG when OUTPUT is empty. When the command
# ends, stops every process it left running in its group. Returns the
# command's exit code.
run_scrubbed() {
  local work="$1" log="$2" output="$3"
  shift 3
  local pairs=() line
  while IFS= read -r line; do
    pairs+=("${line}")
  done < <(scrubbed_environment)
  while [[ $# -gt 0 && "$1" != "--" ]]; do
    pairs+=("$1")
    shift
  done
  [[ $# -gt 1 ]] || die "run_scrubbed requires -- and a command."
  shift
  mkdir -p "$(scan_folder)/home" "$(scan_folder)/temporary"
  local pid status=0
  (
    cd -- "${work}"
    if [[ -n "${output}" ]]; then
      exec > "${output}" 2>> "${log}"
    else
      exec >> "${log}" 2>&1
    fi
    exec "${SETSID_PROGRAM}" --wait env -i "${pairs[@]}" "$@"
  ) < "${SCRUBBED_INPUT}" &
  pid=$!
  wait "${pid}" || status=$?
  kill -s KILL -- "-${pid}" 2> /dev/null || true
  return "${status}"
}

# Prints LOG, a tool's output, with workflow commands off, then stops with
# MESSAGE.
stop_with_log() {
  local log="$1" message="$2"
  [[ ! -s "${log}" ]] || print_untrusted "${log}"
  die "${message}"
}

cmd_install() {
  check_inputs
  local platform folder scanner archive sha program work log version
  platform="$(runner_platform)" || exit 1
  folder="$(scan_folder)" || exit 1
  work="${folder}/work"
  mkdir -p "${folder}/tools" "${work}"
  while IFS= read -r scanner; do
    load_scanner "${scanner}"
    archive="$("${scanner}_archive" "${platform}")" || exit 1
    sha="$(pinned_archive_sha256 "${archive}")" || exit 1
    program="$(scanner_program "${scanner}")"
    download_checked "$("${scanner}_release_url" "${archive}")" "${sha}" "${folder}/tools/${archive}"
    tar -xzf "${folder}/tools/${archive}" -C "${folder}/tools" "${scanner}" \
      || die "The action could not unpack ${scanner} from its download. tar's message in the log says why."
    rm -f -- "${folder}/tools/${archive}"
    chmod 0755 "${program}"
    version="$("${scanner}_version")"
    log="${work}/${scanner}-version.log"
    : > "${log}"
    "${scanner}_print_version" "${program}" "${work}" "${log}" || stop_with_log "${log}" "${scanner} is installed, but it did not run on this runner. The log says why."
    grep -qE "^Version:[[:space:]]+${version//./\\.}$" "${log}" \
      || stop_with_log "${log}" "The installed ${scanner} does not report version ${version}. ${RELEASE_FAULT_NOTE}"
    echo "Installed ${scanner} ${version}, checked against its pinned checksum."
  done < <(scanners)
}

# Prints the host of the registry that holds the image.
registry_host() {
  echo "${IMAGE%%/*}"
}

cmd_copy() {
  check_inputs
  local skopeo folder work log policy authfile platform name os architecture variant
  skopeo="$(skopeo_path)" || exit 1
  folder="$(scan_folder)" || exit 1
  work="${folder}/work"
  log="${work}/copy.log"
  policy="${folder}/policy.json"
  authfile="${folder}/registry-login/auth.json"
  mkdir -p "${work}" "${folder}/registry-login"
  : > "${log}"
  # skopeo needs a signature policy. The image is read by its digest, and
  # skopeo stops when a copy would change a digest, so the policy accepts any
  # image.
  echo '{"default": [{"type": "insecureAcceptAnything"}]}' > "${policy}"
  # The registry login lives only in this step's own file, readable only by
  # the job's user, and is removed when the step ends.
  REGISTRY_LOGIN_FOLDER="${authfile%/*}"
  trap 'rm -rf -- "${REGISTRY_LOGIN_FOLDER}"' EXIT
  (umask 077 && echo '{}' > "${authfile}")
  if [[ -n "${REGISTRY_USERNAME:-}" ]]; then
    local password_line
    while IFS= read -r password_line; do
      [[ ${#password_line} -lt ${MINIMUM_MASKED_LINE_LENGTH} ]] || echo "::add-mask::${password_line}"
    done <<< "${REGISTRY_PASSWORD}"
    (umask 077 && printf '%s' "${REGISTRY_PASSWORD}" > "${REGISTRY_LOGIN_FOLDER}/password")
    SCRUBBED_INPUT="${REGISTRY_LOGIN_FOLDER}/password"
    run_scrubbed "${work}" "${log}" "" -- "${skopeo}" login --authfile "${authfile}" \
      --username "${REGISTRY_USERNAME}" --password-stdin "$(registry_host)" \
      || stop_with_log "${log}" "skopeo could not log in to $(registry_host) with the registry-username and registry-password inputs. Check both values. skopeo's output in the log says why."
    SCRUBBED_INPUT="/dev/null"
    rm -f -- "${REGISTRY_LOGIN_FOLDER}/password"
  fi
  run_scrubbed "${work}" "${log}" "" -- "${skopeo}" --policy "${policy}" copy --authfile "${authfile}" \
    --all --preserve-digests --retry-times "${REGISTRY_RETRY_TIMES}" "docker://${IMAGE}" "oci:${folder}/layout" \
    || stop_with_log "${log}" "skopeo could not copy ${IMAGE} from its registry. Check that the image was pushed. A private image also requires the registry-username and registry-password inputs. skopeo's output in the log says why."
  echo "Copied ${IMAGE} with all its platforms."
  while IFS= read -r platform; do
    name="$(platform_name "${platform}")"
    IFS=/ read -r os architecture variant <<< "${platform}"
    local overrides=(--override-os "${os}" --override-arch "${architecture}")
    [[ -z "${variant}" ]] || overrides+=(--override-variant "${variant}")
    mkdir -p "${folder}/platforms/${name}"
    run_scrubbed "${work}" "${log}" "" -- "${skopeo}" --policy "${policy}" "${overrides[@]}" copy \
      --preserve-digests "oci:${folder}/layout" "oci:${folder}/platforms/${name}/layout" \
      || stop_with_log "${log}" "skopeo could not copy the ${platform} image. Check that the build pushed this platform, or remove it from the platforms input. skopeo's output in the log says why."
    echo "Copied the ${platform} image."
  done < <(platforms)
}

cmd_scan() {
  check_inputs
  local folder work scans scanner platform name database log program
  folder="$(scan_folder)" || exit 1
  work="${folder}/work"
  scans="${folder}/scans"
  rm -rf -- "${scans}"
  mkdir -p "${work}" "${scans}"
  SCANNER_REPORT_LINES=()
  PACKAGE_LIST_PATHS=()
  VULNERABILITY_DATABASE_METADATA=""
  JAVA_DATABASE_METADATA=""
  while IFS= read -r scanner; do
    load_scanner "${scanner}"
    program="$(scanner_program "${scanner}")"
    database="${folder}/databases/${scanner}"
    log="${work}/${scanner}-database.log"
    mkdir -p "${database}"
    : > "${log}"
    echo "Downloading the ${scanner} vulnerability database."
    "${scanner}_update_database" "${program}" "${database}" "${work}" "${log}" \
      || stop_with_log "${log}" "${scanner} could not download its vulnerability database. Its output in the log says why. Check the runner's network access and free disk space, then run the job again."
    "${scanner}_keep_database_files" "${database}" "${scans}"
    echo "Downloaded the ${scanner} vulnerability database."
    while IFS= read -r platform; do
      name="$(platform_name "${platform}")"
      log="${work}/${scanner}-${name}.log"
      : > "${log}"
      echo "Scanning the ${platform} image with ${scanner}."
      "${scanner}_scan" "${program}" "${database}" "${folder}/platforms/${name}" "${name}" "${scans}" "${log}" \
        || stop_with_log "${log}" "${scanner} could not scan the ${platform} image. Its output in the log says why."
      rm -rf -- "${folder}/temporary"
      echo "Scanned the ${platform} image with ${scanner}."
    done < <(platforms)
    # A database takes several gigabytes, so each one is removed before the
    # next scanner downloads its own.
    rm -rf -- "${database}"
  done < <(scanners)
  # The platforms' copies are only for their scans. The record reads the copy
  # with every platform.
  rm -rf -- "${folder}/platforms" "${folder}/databases"
  write_lines_output scanner-reports "${SCANNER_REPORT_LINES[@]}"
  write_lines_output scanner-package-lists ${PACKAGE_LIST_PATHS[@]+"${PACKAGE_LIST_PATHS[@]}"}
  write_output vulnerability-database-metadata "${VULNERABILITY_DATABASE_METADATA}"
  write_output java-database-metadata "${JAVA_DATABASE_METADATA}"
  write_output image-layout "${folder}/layout"
  write_output scans-directory "${scans}"
  echo "The scans are done. This action does not decide whether the image passes. Give its outputs to record-image, which records the scans."
}

main() {
  local command="${1:-}"
  shift || true
  [[ $# -eq 0 ]] || die "Usage: image/scan.sh check | install | copy | scan"
  case "${command}" in
    check) cmd_check ;;
    install) cmd_install ;;
    copy) cmd_copy ;;
    scan) cmd_scan ;;
    *) die "Unknown command '${command}'. Use: check | install | copy | scan" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
