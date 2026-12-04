#!/bin/bash
#
# The Grype adapter: everything scan-image knows about Grype. image/scan.sh
# sources this file when the scanners input names grype. The version and the
# settings are the ones the Iltero CLI expects. Grype states its settings in
# its report.

# The constants are read by image/scan.sh.
# shellcheck disable=SC2034

readonly GRYPE_VERSION="0.122.1"
readonly GRYPE_RELEASES_URL="https://github.com/anchore/grype/releases/download"
# Grype's settings while it scans: no update check, no database download, no
# online source, and the database checked on start.
readonly GRYPE_SCAN_SETTINGS=(
  GRYPE_ALERTS_ENABLE_EOL_DISTRO_WARNINGS=true
  GRYPE_CHECK_FOR_APP_UPDATE=false
  GRYPE_DB_AUTO_UPDATE=false
  GRYPE_DB_REQUIRE_UPDATE_CHECK=false
  GRYPE_DB_VALIDATE_AGE=false
  GRYPE_DB_VALIDATE_BY_HASH_ON_START=true
  GRYPE_EXTERNAL_SOURCES_ENABLE=false
)

# Prints the name of Grype's release archive for PLATFORM, linux_amd64 or
# linux_arm64.
grype_archive() {
  echo "grype_${GRYPE_VERSION}_$1.tar.gz"
}

# Prints the download address of ARCHIVE.
grype_release_url() {
  echo "${GRYPE_RELEASES_URL}/v${GRYPE_VERSION}/$1"
}

# Prints the version Grype must report.
grype_version() {
  echo "${GRYPE_VERSION}"
}

# Runs PROGRAM, the installed Grype, in the folder WORK, to print its version
# into LOG.
grype_print_version() {
  run_scrubbed "$2" "$3" "" GRYPE_CHECK_FOR_APP_UPDATE=false -- "$1" version
}

# Downloads Grype's vulnerability database into DATABASE with PROGRAM, in the
# folder WORK. LOG keeps the output.
grype_update_database() {
  local program="$1" database="$2" work="$3" log="$4"
  run_scrubbed "${work}" "${log}" "" GRYPE_CHECK_FOR_APP_UPDATE=false "GRYPE_DB_CACHE_DIR=${database}" -- \
    "${program}" db update
}

# Keeps the files that describe Grype's database in SCANS. Grype's report
# states its database itself, so there are none.
grype_keep_database_files() {
  :
}

# Scans the image layout in the folder layout under FOLDER with PROGRAM and
# the database in DATABASE. Writes the report and its package list into
# SCANS, named after NAME, the platform's name, and adds them to
# SCANNER_REPORT_LINES and PACKAGE_LIST_PATHS. LOG keeps Grype's messages.
grype_scan() {
  local program="$1" database="$2" folder="$3" name="$4" scans="$5" log="$6"
  local report="${scans}/grype-${name}.json" packages="${scans}/grype-${name}-packages.json"
  : > "${folder}/empty-grype-config.yaml"
  # The command is the one the CLI's documentation gives, file names included.
  run_scrubbed "${folder}" "${log}" "${report}" "${GRYPE_SCAN_SETTINGS[@]}" "GRYPE_DB_CACHE_DIR=${database}" -- \
    "${program}" layout --from oci-dir --by-cve -o json -o cyclonedx-json=packages.json \
    -c empty-grype-config.yaml || return 1
  mv -- "${folder}/packages.json" "${packages}" || return 1
  SCANNER_REPORT_LINES+=("grype ${report}")
  PACKAGE_LIST_PATHS+=("${packages}")
}
