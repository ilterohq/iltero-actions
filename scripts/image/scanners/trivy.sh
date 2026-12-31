#!/bin/bash
#
# The Trivy adapter: everything scan-image knows about Trivy. image/scan.sh
# sources this file when the scanners input names trivy. The version and the
# settings are the ones the Iltero CLI reads.

# The constants are read by image/scan.sh.
# shellcheck disable=SC2034

readonly TRIVY_VERSION="0.76.2"
readonly TRIVY_RELEASES_URL="https://github.com/aquasecurity/trivy/releases/download"
# The settings of every Trivy command that downloads a database or scans: no
# update check, no telemetry, no progress bar, and a limit of 60 minutes for
# each command. Trivy's own limit is 5 minutes, too short for a very large
# image.
readonly TRIVY_COMMON_OPTIONS=(--skip-version-check --disable-telemetry --no-progress --timeout 60m)

# Prints the name of Trivy's release archive for PLATFORM, linux_amd64 or
# linux_arm64.
trivy_archive() {
  case "$1" in
    linux_amd64) echo "trivy_${TRIVY_VERSION}_Linux-64bit.tar.gz" ;;
    linux_arm64) echo "trivy_${TRIVY_VERSION}_Linux-ARM64.tar.gz" ;;
    *) die "Trivy has no release for '$1'." ;;
  esac
}

# Prints the download address of ARCHIVE.
trivy_release_url() {
  echo "${TRIVY_RELEASES_URL}/v${TRIVY_VERSION}/$1"
}

# Prints the version Trivy must report.
trivy_version() {
  echo "${TRIVY_VERSION}"
}

# Runs PROGRAM, the installed Trivy, in the folder WORK, to print its version
# into LOG.
trivy_print_version() {
  run_scrubbed "$2" "$3" "" -- "$1" --version
}

# Downloads Trivy's vulnerability database and its Java database into
# DATABASE with PROGRAM, in the folder WORK. LOG keeps the output.
trivy_update_database() {
  local program="$1" database="$2" work="$3" log="$4"
  : > "${work}/empty-trivy-config.yaml"
  run_scrubbed "${work}" "${log}" "" -- "${program}" image --download-db-only --cache-dir "${database}" \
    --config empty-trivy-config.yaml "${TRIVY_COMMON_OPTIONS[@]}" || return 1
  run_scrubbed "${work}" "${log}" "" -- "${program}" image --download-java-db-only --cache-dir "${database}" \
    --config empty-trivy-config.yaml "${TRIVY_COMMON_OPTIONS[@]}"
}

# Copies the metadata of the two databases in DATABASE into SCANS, and sets
# VULNERABILITY_DATABASE_METADATA and JAVA_DATABASE_METADATA to the copies.
trivy_keep_database_files() {
  local database="$1" scans="$2"
  VULNERABILITY_DATABASE_METADATA="${scans}/trivy-vulnerability-database-metadata.json"
  JAVA_DATABASE_METADATA="${scans}/trivy-java-database-metadata.json"
  cp -- "${database}/db/metadata.json" "${VULNERABILITY_DATABASE_METADATA}" \
    || die "Trivy's vulnerability database has no metadata file."
  cp -- "${database}/java-db/metadata.json" "${JAVA_DATABASE_METADATA}" \
    || die "Trivy's Java database has no metadata file."
}

# Scans the image layout in the folder layout under FOLDER with PROGRAM and
# the databases in DATABASE. Writes the report into SCANS, named after NAME,
# the platform's name, and adds it to SCANNER_REPORT_LINES. LOG keeps
# Trivy's messages.
trivy_scan() {
  local program="$1" database="$2" folder="$3" name="$4" scans="$5" log="$6"
  local report="${scans}/trivy-${name}.json"
  : > "${folder}/empty-trivy-config.yaml"
  : > "${folder}/empty-ignore"
  run_scrubbed "${folder}" "${log}" "${report}" -- "${program}" image --input layout --format json --scanners vuln \
    --list-all-pkgs --show-suppressed --skip-db-update --skip-java-db-update --offline-scan \
    --cache-backend memory --cache-dir "${database}" --config empty-trivy-config.yaml \
    --ignorefile empty-ignore "${TRIVY_COMMON_OPTIONS[@]}" || return 1
  SCANNER_REPORT_LINES+=("trivy ${report}")
}
