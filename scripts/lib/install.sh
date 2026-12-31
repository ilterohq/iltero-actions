#!/bin/bash
#
# Downloads a pinned tool and checks it. Source this file after common.sh.

readonly CURL_OPTIONS=(-fsSL --proto "=https" --tlsv1.2 --retry 3 --retry-all-errors --retry-delay 2)

# Downloads a file and keeps it only if its SHA-256 matches the pinned value.
download_checked() {
  local url="$1"
  local sha="$2"
  local destination="$3"
  local partial="${destination}.part"
  curl "${CURL_OPTIONS[@]}" -o "${partial}" "${url}" || die "Download failed: ${url} (curl's message in the log says why). Check the runner's network access, then run the job again. When the runner uses a proxy, set HTTPS_PROXY."
  if ! echo "${sha}  ${partial}" | sha256sum -c --quiet - > /dev/null 2>&1; then
    rm -f "${partial}"
    die "The file downloaded from ${url} does not match its pinned checksum, so the action deleted it and stopped. Find out why before you run the job again: check any proxy or mirror the runner uses. If you cannot explain it, report it to security@iltero.com."
  fi
  mv "${partial}" "${destination}"
}

# Prints the platform name of this runner, as Terraform's releases name it,
# or stops on an unsupported runner. Only Linux runners on x64 or ARM64 are
# supported.
runner_platform() {
  [[ "${RUNNER_OS:-}" == "Linux" ]] || die "Unsupported runner OS '${RUNNER_OS:-}'. Use a Linux runner."
  case "${RUNNER_ARCH:-}" in
    X64) echo "linux_amd64" ;;
    ARM64) echo "linux_arm64" ;;
    *) die "Unsupported runner architecture '${RUNNER_ARCH:-}'. Use an X64 or ARM64 runner." ;;
  esac
}
