#!/bin/bash
#
# Checks that a commit can be released, and prints a release's notes. The
# Release workflow runs it before it creates the tag, so nothing is published
# unless every check passes. Run it from the repository root.
#
# Usage:
#   release-check.sh check VERSION
#       Succeeds when the run is on main, VERSION is vMAJOR.MINOR.PATCH (with
#       an optional pre-release or build suffix), no tag VERSION exists yet,
#       CHANGELOG.md has a section for VERSION, and the Open Policy Agent
#       (OPA) release that the iltero-schemas package pinned in
#       pins/cli-requirements.txt names has been public for at least the
#       waiting period.
#   release-check.sh notes VERSION
#       Prints the body of CHANGELOG.md's section for VERSION.
#
# Environment:
#   GITHUB_REF                The branch the run is on (check only).
#   SKIP_OPA_WAITING_PERIOD   true to release before the OPA waiting period has
#                             ended, otherwise false (check only).

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

# The form of a release version.
readonly RELEASE_VERSION_PATTERN='^v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?(\+[A-Za-z0-9.]+)?$'
# The branch every release is made from.
readonly RELEASE_BRANCH="main"
readonly CHANGELOG_FILE="CHANGELOG.md"
readonly REQUIREMENTS_FILE="pins/cli-requirements.txt"
# The pinned package that names the OPA release the actions install, and the
# file that names it there.
readonly OPA_PIN_PACKAGE="iltero-schemas"
readonly OPA_PIN_FILE="iltero_schemas/opa/PIN.json"
# How many days an OPA release must have been public before the actions are
# released with it, so that a faulty one has time to be found.
readonly OPA_WAITING_PERIOD_DAYS=14

# Stops unless VERSION has the form of a release version.
require_release_version() {
  [[ "$1" =~ ${RELEASE_VERSION_PATTERN} ]] \
    || die "The version must look like v1.2.3, with an optional suffix such as -rc.1. It is '$1'."
}

# Prints the body of CHANGELOG.md's section for VERSION: the lines after its
# "## [X.Y.Z]" heading, up to the next "## " heading. Fails when there is no
# such section, or when it is empty.
changelog_section() {
  local number="${1#v}"
  awk -v heading="## [${number}]" '
    index($0, heading) == 1 && (length($0) == length(heading) || substr($0, length(heading) + 1, 1) == " ") {
      inside = 1
      next
    }
    inside && /^## / { exit }
    inside { print; if ($0 ~ /[^[:space:]]/) found = 1 }
    END { exit found ? 0 : 1 }
  ' "${CHANGELOG_FILE}"
}

# Prints the OPA pin file of the pinned iltero-schemas package. Downloads the
# package into FOLDER, and stops when it does not match its pinned hash.
pinned_opa_file() {
  local folder="$1"
  local requirement="${folder}/requirement.txt"
  # The package's own lines: its name and version, then its hashes. Every line
  # but the last ends with a backslash.
  awk -v start="${OPA_PIN_PACKAGE}==" '
    index($0, start) == 1 { inside = 1 }
    inside { print; if ($0 !~ /\\$/) exit }
  ' "${REQUIREMENTS_FILE}" > "${requirement}"
  [[ -s "${requirement}" ]] || die "${REQUIREMENTS_FILE} does not pin ${OPA_PIN_PACKAGE}."
  python3 -I -m pip download --quiet --no-input --disable-pip-version-check --no-deps --require-hashes \
    --only-binary ":all:" --dest "${folder}/wheels" -r "${requirement}" >&2 \
    || die "The release check could not download the pinned ${OPA_PIN_PACKAGE} package. pip's output in the log says why."
  python3 -I -c '
import pathlib, sys, zipfile

(wheel,) = pathlib.Path(sys.argv[1]).glob("*.whl")
sys.stdout.write(zipfile.ZipFile(wheel).read(sys.argv[2]).decode("utf-8"))
' "${folder}/wheels" "${OPA_PIN_FILE}" 2> /dev/null \
    || die "The pinned ${OPA_PIN_PACKAGE} package has no file ${OPA_PIN_FILE}."
}

# Reads the OPA pin file on stdin. Prints three words: the OPA version, the
# time its waiting period of DAYS ends, and "ended" or "waiting". Fails when
# the file does not give the version and the publication time.
opa_waiting_period() {
  python3 -I -c '
import json, re, sys
from datetime import datetime, timedelta, timezone

try:
    pin = json.load(sys.stdin)
    version = pin["version"]
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError
    published = datetime.strptime(pin["published_at"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
except (ValueError, KeyError, TypeError):
    sys.exit(1)
end = published + timedelta(days=int(sys.argv[1]))
state = "ended" if datetime.now(timezone.utc) >= end else "waiting"
print(version, end.strftime("%Y-%m-%dT%H:%M:%SZ"), state)
' "$1"
}

# Stops when the OPA release that the pinned iltero-schemas package names is
# still in its waiting period, unless SKIP is true. Downloads the package into
# FOLDER.
require_opa_waited() {
  local folder="$1" skip="$2"
  local pin answer version end state
  pin="$(pinned_opa_file "${folder}")" || exit 1
  answer="$(opa_waiting_period "${OPA_WAITING_PERIOD_DAYS}" <<< "${pin}")" \
    || die "The release check could not read the Open Policy Agent version and its publication date from ${OPA_PIN_FILE} in the pinned ${OPA_PIN_PACKAGE} package."
  read -r version end state <<< "${answer}"
  [[ "${state}" != ended ]] || return 0
  [[ "${skip}" == true ]] \
    || die "Open Policy Agent ${version} has been public for less than ${OPA_WAITING_PERIOD_DAYS} days. Release after ${end}, or start the workflow with skip_opa_waiting_period set to true."
  echo "::warning::This release installs Open Policy Agent ${version}, which has been public for less than ${OPA_WAITING_PERIOD_DAYS} days, because skip_opa_waiting_period is true. The wait ends at ${end}."
}

cmd_check() {
  local version="$1"
  local skip_opa_waiting_period="${SKIP_OPA_WAITING_PERIOD:-}"
  require_true_or_false skip_opa_waiting_period "${skip_opa_waiting_period}"
  [[ "${GITHUB_REF:-}" == "refs/heads/${RELEASE_BRANCH}" ]] \
    || die "A release is made from the ${RELEASE_BRANCH} branch only. This run is on '${GITHUB_REF:-}'."
  require_release_version "${version}"
  ! git rev-parse -q --verify "refs/tags/${version}" > /dev/null \
    || die "The tag ${version} already exists. Choose a new version."
  changelog_section "${version}" > /dev/null \
    || die "${CHANGELOG_FILE} has no section for ${version#v}. Add a '## [${version#v}]' section that lists the changes."
  [[ -f "${REQUIREMENTS_FILE}" ]] || die "${REQUIREMENTS_FILE} is missing."
  # The package is downloaded into one folder, removed however the check ends.
  local folder
  folder="$(mktemp -d)"
  # shellcheck disable=SC2064 # The folder is fixed when the trap is set.
  trap "rm -rf '${folder}'" EXIT
  require_opa_waited "${folder}" "${skip_opa_waiting_period}"
  echo "${version} can be released."
}

cmd_notes() {
  local version="$1"
  require_release_version "${version}"
  changelog_section "${version}" || die "${CHANGELOG_FILE} has no section for ${version#v}."
}

main() {
  local command="${1:-}"
  shift || true
  case "${command}" in
    check) [[ $# -eq 1 ]] || die "Usage: release-check.sh check VERSION"; cmd_check "$@" ;;
    notes) [[ $# -eq 1 ]] || die "Usage: release-check.sh notes VERSION"; cmd_notes "$@" ;;
    *) die "Unknown command '${command}'. Use: check VERSION | notes VERSION" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
