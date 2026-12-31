#!/bin/bash
#
# The job's GitHub identity token, for a service that accepts it in place of a
# stored secret. Source this file after common.sh.

# How long the request for the job's identity token may take.
readonly ID_TOKEN_REQUEST_TIMEOUT_SECONDS=30

# Requests a new identity token of the job for AUDIENCE, the service that will
# read it, and sets IDENTITY_TOKEN to it. PURPOSE names the service in
# messages. The token is masked first, and is never written to a file, an
# output or the log. Call it directly, never inside $(...), and with workflow
# commands on, so GitHub reads the mask. Returns non-zero, with an error
# annotation, when no token can be had, so the caller can still write its
# summary. Callers have already checked that setup ran.
request_identity_token() {
  local audience="$1"
  local purpose="$2"
  local token
  IDENTITY_TOKEN=""
  # Each step returns on failure explicitly: callers may run this where bash
  # ignores set -e.
  [[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" && -n "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]] || {
    echo "::error::The job cannot request its GitHub identity token. Add 'id-token: write' to the job's permissions."
    return 1
  }
  token="$(AUDIENCE="${audience}" TIMEOUT_SECONDS="${ID_TOKEN_REQUEST_TIMEOUT_SECONDS}" "$(tools_dir)/venv/bin/python" -I -c '
import json, os, urllib.parse, urllib.request
url = os.environ["ACTIONS_ID_TOKEN_REQUEST_URL"] + "&audience=" + urllib.parse.quote(os.environ["AUDIENCE"], safe="")
request = urllib.request.Request(url, headers={"Authorization": "bearer " + os.environ["ACTIONS_ID_TOKEN_REQUEST_TOKEN"]})
with urllib.request.urlopen(request, timeout=int(os.environ["TIMEOUT_SECONDS"])) as response:
    print(json.load(response)["value"])
')" || {
    echo "::error::The action could not get the job's GitHub identity token for ${purpose}. The log says why."
    return 1
  }
  [[ -n "${token}" && "${token}" != *[[:space:]]* ]] || {
    echo "::error::The action cannot use the job's GitHub identity token for ${purpose}. Run the job again."
    return 1
  }
  echo "::add-mask::${token}"
  # Read by the caller.
  # shellcheck disable=SC2034
  IDENTITY_TOKEN="${token}"
}
