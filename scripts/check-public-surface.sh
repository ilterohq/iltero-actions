#!/bin/bash
#
# Checks that the repository publishes nothing internal. Every tracked byte is
# public, so the check fails when a tracked file must stay internal, when
# tracked text holds a credential, a personal path, a cloud account ID or a
# reference to internal material, or when a document links to a gitignored
# path.
#
# The rules written here are generic. The words that would themselves reveal
# internal material are the private patterns: one extended regular expression
# per line, read from PUBLIC_SURFACE_PRIVATE_PATTERNS or from the gitignored
# file scripts/public-surface-private-patterns.txt. The check applies them to
# every tracked path and every tracked file. A message about a private pattern
# names it only by its number, and never shows what it matched. In CI the
# patterns come from a secret. A run in CI without them fails, unless
# PUBLIC_SURFACE_PRIVATE_PATTERNS_OPTIONAL is 1: a pull request from a fork
# cannot read secrets.
#
# Usage: scripts/check-public-surface.sh

set -euo pipefail
# Match bytes, the same way on every platform and whatever a file's encoding.
export LC_ALL=C

cd "$(git rev-parse --show-toplevel)"
failures=0
work="$(mktemp -d)"
trap 'rm -rf -- "${work}"' EXIT
git ls-files -z > "${work}/tracked"

fail() {
  echo "public surface: $*" >&2
  failures=$((failures + 1))
}

# Prints the tracked paths, NUL-separated, from the list read once below.
tracked() {
  cat "${work}/tracked"
}

# 1. The private patterns.
readonly PRIVATE_PATTERN_FILE="scripts/public-surface-private-patterns.txt"
private_patterns=()
if [[ -n "${PUBLIC_SURFACE_PRIVATE_PATTERNS:-}" ]]; then
  source_name="PUBLIC_SURFACE_PRIVATE_PATTERNS"
  private_text="${PUBLIC_SURFACE_PRIVATE_PATTERNS}"
elif [[ -f "${PRIVATE_PATTERN_FILE}" ]]; then
  source_name="${PRIVATE_PATTERN_FILE}"
  private_text="$(cat "${PRIVATE_PATTERN_FILE}")"
else
  source_name=""
  private_text=""
fi
while IFS= read -r line; do
  line="${line%$'\r'}"
  [[ -z "${line}" || "${line}" == \#* ]] && continue
  private_patterns+=("${line}")
done <<< "${private_text}"
# A private pattern is known by its number in the list, counting from 1. A
# pattern that grep refuses or warns about is reported by its number and left
# out of every later check. The other patterns keep their numbers.
private_options=()
valid_count=0
for k in "${!private_patterns[@]}"; do
  status=0
  problem="$(grep -E -- "${private_patterns[k]}" < /dev/null 2>&1 > /dev/null)" || status=$?
  # A space at either end usually comes from pasting the list, and changes
  # what the pattern matches.
  [[ "${private_patterns[k]}" =~ ^[[:space:]]|[[:space:]]$ ]] && problem="space at an end"
  if ((status <= 1)) && [[ -z "${problem}" ]]; then
    private_options+=(-e "${private_patterns[k]}")
    valid_count=$((valid_count + 1))
  else
    fail "private pattern $((k + 1)) is not a valid regular expression, or starts or ends with a space"
    private_patterns[k]=""
  fi
done

# True when a valid private pattern matches TEXT.
matches_private() {
  local text="$1"
  ((${#private_options[@]} > 0)) && grep -qE "${private_options[@]}" <<< "${text}" 2> /dev/null
}

# Prints PATH, or a description when a private pattern matches the path.
shown() {
  local path="$1"
  if matches_private "${path}"; then
    echo "a file whose path matches a private pattern"
  else
    echo "${path}"
  fi
}

# Prints the number of every private pattern that matches TEXT.
private_numbers() {
  local text="$1"
  local k
  for k in "${!private_patterns[@]}"; do
    [[ -n "${private_patterns[k]}" ]] || continue
    if grep -qE -- "${private_patterns[k]}" <<< "${text}" 2> /dev/null; then
      echo "$((k + 1))"
    fi
  done
}

if ((valid_count == 0)); then
  if [[ -n "${GITHUB_ACTIONS:-}" && "${PUBLIC_SURFACE_PRIVATE_PATTERNS_OPTIONAL:-}" != 1 ]]; then
    fail "no private patterns: set the PUBLIC_SURFACE_PRIVATE_PATTERNS secret"
  else
    echo "public surface: no private patterns loaded; generic rules only" >&2
  fi
else
  echo "public surface: ${valid_count} private pattern(s) from ${source_name}" >&2
fi

# 2. Every tracked path is one the repository may publish. No tracked path is
#    the private pattern file, a credential file, an instruction file for
#    coding agents, or a match of a private pattern.
readonly ALLOWED_PATHS='^(action\.yml$|close/|comment/|deploy/|preview/|record-iac/|record-image/|scan-image/|verify/|pins/|scripts/|examples/|docs/|tests/|\.github/|README\.md$|CHANGELOG\.md$|CONTRIBUTING\.md$|CODE_OF_CONDUCT\.md$|SECURITY\.md$|LICENSE$|\.gitignore$|\.gitattributes$|\.editorconfig$|\.markdownlint\.json$|\.shellcheckrc$|\.yamllint\.yml$)'
readonly CREDENTIAL_FILES='(^|/)(\.env[^/]*|[^/]*\.(pem|key|p12|pfx)|id_(rsa|ed25519|ecdsa)[^/]*)$'
readonly AGENT_FILES='(^|/)(CLAUDE|AGENTS)\.md$'
while IFS= read -r -d '' path; do
  if ! [[ "${path}" =~ ${ALLOWED_PATHS} ]]; then
    fail "tracked path is outside the folders and files the repository publishes (ALLOWED_PATHS in this script): $(shown "${path}")"
  fi
  if [[ "${path}" == "${PRIVATE_PATTERN_FILE}" ]]; then
    fail "the private pattern file is tracked: ${path}"
  fi
  if [[ "${path}" =~ ${CREDENTIAL_FILES} ]]; then
    fail "credential file is tracked: $(shown "${path}")"
  fi
  if [[ "${path}" =~ ${AGENT_FILES} ]]; then
    fail "agent instruction file is tracked: $(shown "${path}")"
  fi
done < <(tracked)
for k in "${!private_patterns[@]}"; do
  [[ -n "${private_patterns[k]}" ]] || continue
  status=0
  count="$(tracked | grep -azcE -- "${private_patterns[k]}" 2> /dev/null)" || status=$?
  if ((status > 1)); then
    fail "private pattern $((k + 1)) could not be applied to the tracked paths"
  elif [[ "${count}" != 0 ]]; then
    fail "a tracked path matches private pattern $((k + 1))"
  fi
done

# 3. No tracked compiled program and no tracked file over 1 MiB. One pass reads
#    each file's size and first four bytes.
if ! tracked | perl -0ne '
  chomp;
  next if -l $_ || !-f $_;
  my $size = (-s $_) || 0;
  print "big\0$_\0" if $size > 1048576;
  open(my $fh, "<:raw", $_) or do { print "unreadable\0$_\0"; next };
  read($fh, my $bytes, 4);
  print "executable\0$_\0" if unpack("H*", $bytes) =~ /^(7f454c46|4d5a....|feedface|feedfacf|cffaedfe|cefaedfe)$/;
' > "${work}/files"; then
  fail "the check of file sizes and compiled programs did not run"
fi
while IFS= read -r -d '' kind && IFS= read -r -d '' path; do
  case "${kind}" in
    unreadable) fail "tracked file could not be read: $(shown "${path}")" ;;
    big) fail "tracked file larger than 1 MiB: $(shown "${path}")" ;;
    executable) fail "tracked compiled program: $(shown "${path}")" ;;
  esac
done < "${work}/files"

# 4. No forbidden content in tracked text: credentials, personal paths, cloud
#    account IDs, a local service address, section signs (§) and the private
#    patterns. A token listed in the allowlist file is exempt from the generic
#    rules only. Every listed token must also appear in a file under scripts/
#    or tests/, so the allowlist cannot carry anything on its own.
readonly ALLOWLIST_FILE="scripts/public-surface-allowlist.txt"
generic_patterns=(
  '/Users/[^/[:space:]"'"'"']+'
  '/home/[^/[:space:]"'"'"']+'
  'C:\\Users\\[^\\[:space:]"'"'"']+'
  'AKIA[0-9A-Z]{16}'
  'ASIA[0-9A-Z]{16}'
  'gh[pousr]_[A-Za-z0-9]{20,}'
  '(^|[^A-Za-z0-9_])ilt_[a-z][A-Za-z0-9_-]{8,}'
  '-----BEGIN [A-Z ]*PRIVATE KEY-----'
  'eyJ[A-Za-z0-9_-]{10,}\.eyJ'
  'localhost:[0-9]{4,5}'
  '§'
)
# A cloud account ID and an Amazon Resource Name (ARN). Never allowlisted.
cloud_id_patterns=(
  '\b[0-9]{12}\b'
  'arn:aws[a-z-]*:'
)
# The documents, the reference workflows and the tests show ARNs. In those
# paths, the account AWS uses in its own documentation, and the prefix of an
# ARN whose account is that account or empty, are not cloud identifiers. Only
# the prefix is removed: the rest of the ARN is still checked. Any other
# account, and that account anywhere else, still fails.
readonly PLACEHOLDER_ACCOUNT='111122223333'
readonly PLACEHOLDER_PATHS='^(docs|examples|tests)/'

# Prints the file at PATH without the placeholder account and its ARN prefixes.
without_placeholder() {
  local path="$1"
  perl -pe "s/arn:aws[a-z-]*:[a-z0-9-]+:(?:[a-z]{2}(?:-[a-z]+)+-[0-9]{1,2})?:(?:${PLACEHOLDER_ACCOUNT})?://g; s/(?<![0-9])${PLACEHOLDER_ACCOUNT}(?![0-9])//g" "${path}"
}

# The file that keeps internal material out of the tree may name it.
readonly PRIVATE_EXEMPT='^\.gitignore$'

# True when TOKEN is listed in the allowlist file.
allowlisted() {
  local token="$1"
  [[ -f "${ALLOWLIST_FILE}" ]] && grep -qxF -- "${token}" "${ALLOWLIST_FILE}"
}

# Prints the first 80 bytes of TOKEN, unless a private pattern matches it.
masked_token() {
  local token="$1"
  if matches_private "${token}"; then
    echo "(token not shown)"
  else
    echo "${token:0:80}"
  fi
}

# Reports TOKEN on line LINE of PATH, matched by PATTERN, unless EXEMPTABLE is
# yes and the token is allowlisted.
report_generic() {
  local path="$1" pattern="$2" exemptable="$3" line="$4" token="$5"
  if [[ "${exemptable}" == yes ]] && allowlisted "${token}"; then
    return 0
  fi
  fail "forbidden content in $(shown "${path}") (pattern ${pattern}): line ${line}: $(masked_token "${token}")"
}

# Searches the files named in LIST, a file of NUL-separated paths, 200 at a
# time, with grep OPTIONS and PATTERN. Prints "path<NUL>line:text" per hit.
grep_listed() {
  local list="$1" options="$2" pattern="$3"
  local batch=() file
  while IFS= read -r -d '' file; do
    batch+=("${file}")
    if ((${#batch[@]} >= 200)); then
      grep_batch "${options}" "${pattern}" "${batch[@]}"
      batch=()
    fi
  done < "${list}"
  if ((${#batch[@]} > 0)); then
    grep_batch "${options}" "${pattern}" "${batch[@]}"
  fi
}

# Searches FILES with grep OPTIONS and PATTERN. A file grep cannot read is a
# failure.
grep_batch() {
  local options="$1" pattern="$2"
  shift 2
  local status=0
  # shellcheck disable=SC2086 # OPTIONS is a list of single-word options.
  grep ${options} --null -- "${pattern}" "$@" 2> /dev/null || status=$?
  if ((status > 1)); then
    fail "a file could not be searched for a pattern"
  fi
}

# Reports every token that PATTERN matches in the files named in LIST.
scan_generic() {
  local list="$1" pattern="$2" exemptable="$3"
  local hit_path hit
  grep_listed "${list}" -anoHE "${pattern}" > "${work}/hits"
  while IFS= read -r -d '' hit_path && IFS= read -r hit; do
    report_generic "${hit_path}" "${pattern}" "${exemptable}" "${hit%%:*}" "${hit#*:}"
  done < "${work}/hits"
}

# Reports each line that private pattern NUMBER, PATTERN, matches in the files
# named in LIST, by file and line number only.
scan_private() {
  local list="$1" number="$2" pattern="$3"
  local hit_path hit
  grep_listed "${list}" -anHE "${pattern}" > "${work}/hits"
  while IFS= read -r -d '' hit_path && IFS= read -r hit; do
    fail "forbidden content in $(shown "${hit_path}"): line ${hit%%:*}: matches private pattern ${number}"
  done < "${work}/hits"
}

exec 3> "${work}/all" 4> "${work}/cloud" 5> "${work}/private" 6> "${work}/placeholder"
while IFS= read -r -d '' path; do
  # A symbolic link is never followed: only the text of its target is checked.
  if [[ -L "${path}" ]]; then
    target="$(readlink "${path}")"
    for number in $(private_numbers "${target}"); do
      fail "the tracked symbolic link $(shown "${path}") has a target that matches private pattern ${number}"
    done
    for pattern in "${generic_patterns[@]}" "${cloud_id_patterns[@]}"; do
      if grep -qE -- "${pattern}" <<< "${target}" 2> /dev/null; then
        fail "the tracked symbolic link $(shown "${path}") has a target that matches the forbidden pattern ${pattern}"
      fi
    done
    continue
  fi
  [[ -f "${path}" ]] || continue
  case "${path}" in *.png | *.jpg | *.gif | *.ico | *.woff*) continue ;; esac
  if ! [[ "${path}" =~ ${PRIVATE_EXEMPT} ]]; then
    printf '%s\0' "${path}" >&5
  fi
  # This script states the generic patterns, so only the private ones apply
  # to it.
  [[ "${path}" == scripts/check-public-surface.sh ]] && continue
  printf '%s\0' "${path}" >&3
  if [[ "${path}" =~ ${PLACEHOLDER_PATHS} ]]; then
    printf '%s\0' "${path}" >&6
  else
    printf '%s\0' "${path}" >&4
  fi
done < <(tracked)
exec 3>&- 4>&- 5>&- 6>&-
for pattern in "${generic_patterns[@]}"; do
  scan_generic "${work}/all" "${pattern}" yes
done
for pattern in "${cloud_id_patterns[@]}"; do
  scan_generic "${work}/cloud" "${pattern}" no
done
while IFS= read -r -d '' path; do
  without_placeholder "${path}" > "${work}/filtered"
  for pattern in "${cloud_id_patterns[@]}"; do
    status=0
    grep -anoE -- "${pattern}" "${work}/filtered" > "${work}/hits" 2> /dev/null || status=$?
    if ((status > 1)); then
      fail "a file could not be searched for a pattern"
    fi
    while IFS= read -r hit; do
      report_generic "${path}" "${pattern}" no "${hit%%:*}" "${hit#*:}"
    done < "${work}/hits"
  done
done < "${work}/placeholder"
for k in "${!private_patterns[@]}"; do
  if [[ -n "${private_patterns[k]}" ]]; then
    scan_private "${work}/private" "$((k + 1))" "${private_patterns[k]}"
  fi
done
if [[ -f "${ALLOWLIST_FILE}" ]]; then
  while IFS= read -r token; do
    [[ -z "${token}" || "${token}" == \#* ]] && continue
    if ! git grep -qF -- "${token}" -- scripts tests ":(exclude)${ALLOWLIST_FILE}"; then
      fail "allowlisted text does not appear in a file under scripts/ or tests/: $(masked_token "${token}")"
    fi
  done < "${ALLOWLIST_FILE}"
fi

# 5. No document links to a gitignored path or outside the tree. A target that
#    matches a private pattern or is gitignored is never named. A target that
#    is absolute or leaves the tree is reported by its text, and git is never
#    asked about a path outside the tree.
while IFS= read -r -d '' path; do
  [[ "${path}" == *.md && ! -L "${path}" ]] || continue
  while IFS= read -r target; do
    [[ -z "${target}" ]] && continue
    case "${target}" in http://* | https://* | mailto:* | \#*) continue ;; esac
    resolved="$(python3 -I -c 'import os, sys; print(os.path.normpath(os.path.join(sys.argv[1], sys.argv[2])))' "$(dirname -- "${path}")" "${target%%#*}")"
    if matches_private "${target}" || matches_private "${resolved}"; then
      fail "$(shown "${path}") links to an internal location (target not shown)"
    elif [[ "${resolved}" == ../* || "${resolved}" == .. || "${resolved}" == /* ]]; then
      fail "$(shown "${path}") links outside the repository: ${target}"
    else
      status=0
      git check-ignore -q -- "${resolved}" 2> /dev/null || status=$?
      if ((status == 0)); then
        fail "$(shown "${path}") links to an internal location (target not shown)"
      elif ((status > 1)); then
        fail "$(shown "${path}") has a link whose target could not be checked (target not shown)"
      fi
    fi
  done < <(grep -aoE '\]\([^)]+\)' "${path}" | sed -E 's/^\]\(//; s/\)$//' || true)
done < <(tracked)

if ((failures > 0)); then
  echo "public surface: ${failures} problem(s)" >&2
  exit 1
fi
echo "public surface: ok"
