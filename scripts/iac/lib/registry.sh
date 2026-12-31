#!/bin/bash
#
# The private module registry: a short-lived token for it, and the check that
# the project may use it. The registry accepts the job's GitHub identity
# token, minted for the registry host's own origin. Source this file after
# common.sh and identity-token.sh, and load the tool's adapter before calling
# it.

# Stops unless HOST is a registry host name, with no scheme and no path.
check_registry_host() {
  local host="$1"
  [[ "${host}" =~ ^[${LOWERCASE_LETTERS}0-9-]+(\.[${LOWERCASE_LETTERS}0-9-]+)+$ ]] \
    || die "The registry-host input must be a host name such as registry.example.com, with no https:// or path. It is '${host}'."
}

# Mints a registry token for the audience https://<host>, and sets
# REGISTRY_TOKEN_ENV to "<variable>=<token>", where the IaC tool's adapter
# names the variable (tool_registry_token_variable), for the one call of the
# tool that downloads modules. Returns non-zero, with an error annotation,
# when no token can be minted, so the caller can still write its summary.
mint_registry_token() {
  local host="$1"
  local variable
  # The check steps have already refused a host that is not a host name.
  variable="$(tool_registry_token_variable "${host}")" || return 1
  request_identity_token "https://${host}" "the registry" || return 1
  # Read by the caller, which passes it to the init process alone.
  # shellcheck disable=SC2034
  REGISTRY_TOKEN_ENV="${variable}=${IDENTITY_TOKEN}"
  IDENTITY_TOKEN=""
}

# Stops unless LINKED is true: only a linked project can use the Iltero
# module registry.
require_linked_for_registry() {
  local linked="$1"
  [[ "${linked}" == true ]] \
    || die "This project is not linked to Iltero, so it cannot use the Iltero module registry. Add a platform section to .iltero/config.yml, or leave registry-host empty."
}
