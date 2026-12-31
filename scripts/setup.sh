#!/bin/bash
#
# Installs the Iltero CLI, which the other actions use. The CLI's package holds
# its evaluator, the program that runs the assertions. The deploy and preview
# actions install the Terraform they run themselves.
#
# Usage:
#   setup.sh check    Refuse untrusted events and unsupported runners.
#   setup.sh cli      Install the Iltero CLI at the pinned version.
#
# The pins are in the repository's pins/ folder:
#   cli-requirements.txt      The Iltero CLI and every package it needs, each
#                             with its version and hashes. Written by
#                             scripts/lock-cli.py.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/install.sh"

# The folder that holds the pins. It is found relative to this script, so the
# pins always come from the same commit as the script.
PINS_DIR="$(dirname "${BASH_SOURCE[0]}")/../pins"
readonly PINS_DIR

cmd_check() {
  refuse_untrusted_event
  runner_platform > /dev/null
}

# Runs pip quietly. On failure it prints pip's log and stops.
pip_install() {
  local venv="$1"
  shift
  local log="${venv}.pip.log"
  if ! "${venv}/bin/python" -I -m pip install --no-input --disable-pip-version-check "$@" > "${log}" 2>&1; then
    cat "${log}" >&2
    die "Installing the Iltero CLI failed. pip's output in the log says why. If a download failed, check that the runner can reach pypi.org and files.pythonhosted.org, then run the job again. When the runner uses a proxy, set HTTPS_PROXY. If a package does not match its pinned hash, find out why before you run the job again: check any proxy or mirror the runner uses. If you cannot explain it, report it to security@iltero.com."
  fi
}

# Prints the version of the Iltero CLI installed in VENV.
installed_cli_version() {
  local venv="$1"
  "${venv}/bin/python" -I -c 'from importlib.metadata import version; print(version("iltero-cli"))' \
    || die_release_fault "Cannot read the version of the installed Iltero CLI."
}

cmd_cli() {
  local requirements="${PINS_DIR}/cli-requirements.txt"
  [[ -f "${requirements}" ]] || die_release_fault "This release of the actions pins no Iltero CLI: ${requirements} is missing."

  local dir venv version
  dir="$(tools_dir)"
  venv="${dir}/venv"

  python3 -I -m venv "${venv}"
  # Every package, the CLI included, comes from the requirements file, as a
  # wheel (a ready-to-install file) with a matching hash.
  pip_install "${venv}" --require-hashes --no-deps --only-binary ":all:" -r "${requirements}"
  version="$(installed_cli_version "${venv}")"
  # Check that every package the CLI needs is installed, at a version it
  # accepts.
  local log="${venv}.pip-check.log"
  if ! "${venv}/bin/python" -I -m pip check --disable-pip-version-check > "${log}" 2>&1; then
    cat "${log}" >&2
    die_release_fault "The packages installed with the Iltero CLI are not the ones it requires. pip's output in the log names them."
  fi

  local status=0
  "${venv}/bin/iltero" doctor || status=$?
  [[ "${status}" -eq 0 ]] \
    || exit_with_error "${status}" "The Iltero CLI is installed but not ready to run checks. The CLI's output in the log says why."

  write_output cli-version "${version}"
  write_output cli-path "${venv}/bin/iltero"
}

main() {
  local command="${1:-}"
  shift || true
  case "${command}" in
    check) cmd_check ;;
    cli) cmd_cli ;;
    *) die "Unknown command '${command}'. Use: check | cli" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
