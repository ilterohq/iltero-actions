#!/usr/bin/env bats
#
# Tests for scripts/check-public-surface.sh. Each test builds a throwaway
# repository that holds the gate, its allowlist and a few files, commits it
# and runs the gate with a made-up set of private patterns, so the real ones
# are never written here. The offending strings are put together at run time,
# so this file passes the gate itself.

load test_helper

setup() {
  REPO="${BATS_TEST_TMPDIR}/repo"
  USERS="/Use""rs/"
  HOME_FOLDER="/ho""me/"
  ACCOUNT="1111""2222""3333"
  OTHER_ACCOUNT="9999""8888""7777"
  ARN="arn:""aws:s3:::placeholder-bucket"
  ROLE_ARN="arn:""aws:iam::${ACCOUNT}:role/x"
  PRIVATE=$'# test\nsecret_garden\nProject Nightjar\n'
  new_repo
}

# Makes a fresh repository with the gate, an allowlist of one token and a file
# that uses it.
new_repo() {
  rm -rf -- "${REPO}"
  mkdir -p "${REPO}/scripts"
  cp "${REPO_ROOT}/scripts/check-public-surface.sh" "${REPO}/scripts/"
  printf '# test constants\n%salice\n' "${USERS}" > "${REPO}/scripts/public-surface-allowlist.txt"
  printf 'home="%salice"\n' "${USERS}" > "${REPO}/scripts/clean.sh"
  git -C "${REPO}" init -q
}

# Writes CONTENT to PATH in the repository.
write() {
  mkdir -p "$(dirname "${REPO}/$1")"
  printf '%s' "$2" > "${REPO}/$1"
}

# Commits the repository and runs the gate, with NAME=VALUE settings.
gate() {
  git -C "${REPO}" add -A
  git -C "${REPO}" -c user.name=t -c user.email=t@example.com commit -q -m x --allow-empty
  run_gate "$@"
}

# Runs the gate without committing, with NAME=VALUE settings.
run_gate() {
  run env -u GITHUB_ACTIONS -u PUBLIC_SURFACE_PRIVATE_PATTERNS_OPTIONAL \
    PUBLIC_SURFACE_PRIVATE_PATTERNS="${PRIVATE}" "$@" \
    bash -c 'cd "$1" && scripts/check-public-surface.sh' _ "${REPO}"
}

@test "a clean tree passes" {
  gate
  [ "${status}" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "public surface: ok" ]
}

@test "the root action and the pins folder may be published" {
  write action.yml "name: x"
  write pins/cli-requirements.txt "x"
  gate
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "the repository itself passes the check" {
  run env -u GITHUB_ACTIONS PUBLIC_SURFACE_PRIVATE_PATTERNS= bash -c 'cd "$1" && scripts/check-public-surface.sh' _ "${REPO_ROOT}"
  [ "${status}" -eq 0 ]
}

@test "each rule refuses its case" {
  local cases=(
    "notes.txt|x|outside the folders and files the repository publishes"
    "setup/x.txt|x|outside the folders and files the repository publishes"
    "docs/CLAUDE.md|x|agent instruction file is tracked"
    "docs/AGE""NTS.md|x|agent instruction file is tracked"
    "scripts/deploy.pem|x|credential file is tracked"
    "docs/secret_garden.md|x|a tracked path matches private pattern 1"
    "scripts/x.sh|x=${OTHER_ACCOUNT}|pattern \\b[0-9]{12}\\b"
    "scripts/x.sh|k='AKIA""ZZZZZZZZZZZZZZZZ'|pattern AKIA"
    "scripts/x.sh|u='http://local""host:9000'|pattern localhost"
    "scripts/x.sh|p='/ho""me/bob'|pattern /ho""me/"
    "scripts/x.sh|p='C:\\Use""rs\\bob'|pattern C:"
    "scripts/x.sh|k='ASIA""ZZZZZZZZZZZZZZZZ'|pattern ASIA"
    "scripts/x.sh|t='gh""p_ABCDEFGHIJKLMNOPQRSTUVWX'|pattern gh[pousr]_"
    "scripts/x.sh|t='il""t_abcdefghijk'|ilt_[a-z]"
    "scripts/x.sh|-----BEGIN RSA PRIV""ATE KEY-----|PRIVATE KEY"
    "scripts/x.sh|t='ey""Jabcdefghijkl.eyJabc'|pattern eyJ"
    "scripts/x.sh|r='arn:""aws:iam::${ACCOUNT}:role/x'|pattern arn:aws"
    "scripts/x.sh|# see the secret_garden notes|line 1: matches private pattern 1"
    "docs/x.md|as agreed for Project Nightjar|line 1: matches private pattern 2"
    "docs/x.md|design $(printf '\302\247')3|forbidden content in docs/x.md"
  )
  local entry rel content message
  for entry in "${cases[@]}"; do
    IFS='|' read -r rel content message <<< "${entry}"
    new_repo
    write "${rel}" "${content}"
    gate
    [ "${status}" -eq 1 ] || { echo "passed: ${rel}"; false; }
    [[ "${output}" == *"${message}"* ]] || { echo "${rel}: ${output}"; false; }
  done
}

@test "a name that only ends in ilt_ is not taken for a token" {
  write scripts/x.sh "rebuilt_units_list=1"
  gate
  [ "${status}" -eq 0 ]
}

@test "a tracked compiled program is refused" {
  printf '\177ELF\0\0\0\0' > "${REPO}/scripts/tool"
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"tracked compiled program: scripts/tool"* ]]
}

@test "a file over one mebibyte is refused" {
  mkdir -p "${REPO}/tests"
  head -c 1048577 /dev/zero | tr '\0' x > "${REPO}/tests/big.txt"
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"larger than 1 MiB"* ]]
}

@test "an allowlisted token is exempt, and only that token" {
  write tests/x.sh "p=\"${USERS}alice\""
  gate
  [ "${status}" -eq 0 ]
  printf 'p="%salice"\nq="%sbob"\n' "${USERS}" "${USERS}" > "${REPO}/tests/x.sh"
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"${USERS}bob"* ]]
  [[ "${output}" != *"${USERS}alice"* ]]
}

@test "a file grep would take for binary is still read" {
  mkdir -p "${REPO}/tests"
  printf '\0\np="%sbob"\n' "${USERS}" > "${REPO}/tests/x.sh"
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"${USERS}bob"* ]]
}

@test "a pattern matches across a byte that is not UTF-8" {
  mkdir -p "${REPO}/tests"
  printf '# secret\351garden\n' > "${REPO}/tests/x.sh"
  gate PUBLIC_SURFACE_PRIVATE_PATTERNS=secret.garden
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"line 1: matches private pattern 1"* ]]
}

@test "a comment in the allowlist is checked like any text" {
  printf '# an example: %scarol\n' "${HOME_FOLDER}" >> "${REPO}/scripts/public-surface-allowlist.txt"
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"${HOME_FOLDER}carol"* ]]
}

@test "a cloud identifier is refused even when allowlisted" {
  local token
  for token in "${ARN}" "${ACCOUNT}" "arn:""aws:"; do
    new_repo
    write scripts/x.sh "x=\"${token}\""
    printf '%s\n' "${token}" >> "${REPO}/scripts/public-surface-allowlist.txt"
    gate
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"forbidden content in scripts/x.sh"* ]]
  done
}

@test "the placeholder account and its ARNs pass in the documents, the reference workflows and the tests" {
  local rel
  for rel in docs/README.md examples/iac/deploy.yml tests/iac/preview.bats; do
    new_repo
    write "${rel}" "a: arn:""aws:rds:us-east-1:${ACCOUNT}:db:orders b: ${ARN} c: ${ACCOUNT} d: ${ROLE_ARN}"
    gate
    [ "${status}" -eq 0 ] || { echo "${rel}: ${output}"; false; }
  done
}

@test "the placeholder account is refused outside the documents, the reference workflows and the tests" {
  local rel
  for rel in scripts/x.sh deploy/action.yml README.md .github/workflows/ci.yml; do
    new_repo
    write "${rel}" "\"${ACCOUNT}\""
    gate
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"forbidden content in ${rel}"* ]] || { echo "${rel}: ${output}"; false; }
  done
}

@test "another account is refused where the placeholder account passes" {
  local content
  for content in \
    "\"${OTHER_ACCOUNT}\"" \
    "\"arn:""aws:rds:us-east-1:${OTHER_ACCOUNT}:db:orders\"" \
    "\"arn:""aws:rds:us-east-1:${ACCOUNT}:db:x,arn:""aws:rds:us-east-1:${OTHER_ACCOUNT}:db:x\"" \
    "\"arn:""aws:s3:::logs-${OTHER_ACCOUNT}\"" \
    "\"${ROLE_ARN}-${OTHER_ACCOUNT}\"" \
    "\"${ROLE_ARN}/${OTHER_ACCOUNT}\"" \
    "\"arn:""aws:s3:::b;${OTHER_ACCOUNT}\"" \
    "\"arn:""aws:rds:${OTHER_ACCOUNT}:${ACCOUNT}:db:x\""; do
    new_repo
    write examples/iac/deploy.yml "${content}"
    gate
    [ "${status}" -eq 1 ] || { echo "passed: ${content}"; false; }
    [[ "${output}" == *"forbidden content in examples/iac/deploy.yml"* ]]
  done
}

@test "a link in a file grep would take for binary is still checked" {
  printf 'notes/\n' > "${REPO}/.gitignore"
  mkdir -p "${REPO}/docs"
  printf '\0\n[notes](../notes/a.md)\n' > "${REPO}/docs/x.md"
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"docs/x.md"* ]]
}

@test "the allowlist cannot carry a token of its own" {
  printf '%snobody-uses-this\n' "${HOME_FOLDER}" >> "${REPO}/scripts/public-surface-allowlist.txt"
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"allowlisted text does not appear in a file"* ]]
}

@test "a link to a gitignored path or outside the tree is refused" {
  write .gitignore $'private/\n'
  write docs/x.md "[a](../private/x.md) [b](../../elsewhere.md) [ok](../README.md)"
  write README.md x
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"docs/x.md links to an internal location (target not shown)"* ]]
  [[ "${output}" != *"../private/x.md"* ]]
  [[ "${output}" == *"docs/x.md links outside the repository: ../../elsewhere.md"* ]]
  [[ "${output}" != *"../README.md"* ]]
  [[ "${output}" != *"fatal:"* ]]
}

@test "the private pattern file is never tracked" {
  write scripts/public-surface-private-patterns.txt $'x\n'
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"the private pattern file is tracked"* ]]
}

@test "the private patterns may come from the gitignored file" {
  write docs/x.md $'Project Nightjar\n'
  write .gitignore $'scripts/public-surface-private-patterns.txt\n'
  write scripts/public-surface-private-patterns.txt "${PRIVATE}"
  gate PUBLIC_SURFACE_PRIVATE_PATTERNS=
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"private pattern(s) from scripts/"* ]]
}

@test "a run in CI without private patterns fails, unless it is a pull request from a fork" {
  gate PUBLIC_SURFACE_PRIVATE_PATTERNS= GITHUB_ACTIONS=true
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"set the PUBLIC_SURFACE_PRIVATE_PATTERNS secret"* ]]
  run_gate PUBLIC_SURFACE_PRIVATE_PATTERNS= GITHUB_ACTIONS=true PUBLIC_SURFACE_PRIVATE_PATTERNS_OPTIONAL=1
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"generic rules only"* ]]
}

@test "the check checks its own text and its allowlist for private words" {
  printf '# secret_garden\n' >> "${REPO}/scripts/check-public-surface.sh"
  printf '# Project Nightjar\n' >> "${REPO}/scripts/public-surface-allowlist.txt"
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"forbidden content in scripts/check-public-surface.sh: line"*": matches private pattern 1"* ]]
  [[ "${output}" == *"forbidden content in scripts/public-surface-allowlist.txt: line 3: matches private pattern 2"* ]]
}

@test "a private pattern hit names neither the pattern nor the match" {
  write docs/x.md $'ok\nas agreed for Project Nightjar\n'
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"forbidden content in docs/x.md: line 2: matches private pattern 2"* ]]
  [[ "${output}" != *Nightjar* && "${output}" != *secret_garden* ]]
}

@test "a private path hit names neither the path nor the pattern" {
  write docs/secret_garden.md x
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a tracked path matches private pattern 1"* ]]
  [[ "${output}" != *secret_garden* ]]
}

@test "a link to an internal location does not name it" {
  write .gitignore $'private/\n'
  write docs/x.md "[a](../private/x.md) [b](../secret_garden/y.md)"
  gate
  [ "${status}" -eq 1 ]
  [ "$(grep -c "docs/x.md links to an internal location (target not shown)" <<< "${output}")" -eq 2 ]
  [[ "${output}" != *"private/x.md"* && "${output}" != *secret_garden* ]]
}

@test "an invalid private pattern is refused by its number" {
  write docs/x.md $'Project Nightjar\n'
  gate PUBLIC_SURFACE_PRIVATE_PATTERNS=$'secret_garden\n(unclosed\nProject Nightjar\n'
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"private pattern 2 is not a valid regular expression"* ]]
  [[ "${output}" == *"line 1: matches private pattern 3"* ]]
  [[ "${output}" == *"2 private pattern(s)"* ]]
  [[ "${output}" != *unclosed* && "${output}" != *Nightjar* ]]
}

@test "a word-boundary pattern matches at the start and the end of a line" {
  write docs/x.md $'nightjar\nsee nightjar\nnightjars\nxnightjar\n'
  gate 'PUBLIC_SURFACE_PRIVATE_PATTERNS=(^|[^[:alnum:]_])nightjar([^[:alnum:]_]|$)'
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"line 1: matches private pattern 1"* ]]
  [[ "${output}" == *"line 2: matches private pattern 1"* ]]
  [[ "${output}" != *"line 3"* && "${output}" != *"line 4"* ]]
}

@test "a message about a file with a private word in its path does not show the word" {
  local entry rel
  for entry in docs/secret_garden.pem docs/secret_garden/CLAUDE.md tests/secret_garden.sh secret_garden.txt; do
    new_repo
    rel="${entry}"
    write "${rel}" "p=\"${USERS}bob\""
    gate
    [ "${status}" -eq 1 ]
    [[ "${output}" != *secret_garden* ]] || { echo "${rel}: ${output}"; false; }
  done
  new_repo
  mkdir -p "${REPO}/tests"
  printf '\177ELF\0\0\0\0' > "${REPO}/tests/secret_garden"
  head -c 1048577 /dev/zero > "${REPO}/tests/secret_garden.txt"
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" != *secret_garden* ]]
}

@test "a forbidden token that holds a private word is not shown" {
  write tests/x.sh "p=\"${USERS}secret_garden\""
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"(token not shown)"* && "${output}" != *secret_garden* ]]
}

@test "an allowlisted token with a private word is not shown" {
  printf '%ssecret_garden\n' "${HOME_FOLDER}" >> "${REPO}/scripts/public-surface-allowlist.txt"
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"allowlisted text does not appear in a file"* && "${output}" != *secret_garden* ]]
}

@test "the target of a tracked symbolic link is checked, never followed" {
  mkdir -p "${REPO}/docs"
  ln -s secret_garden "${REPO}/docs/a"
  ln -s "${USERS}bob" "${REPO}/docs/b"
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"has a target that matches private pattern 1"* ]]
  [[ "${output}" == *"matches the forbidden pattern"* && "${output}" != *secret_garden* ]]
}

@test "a hit in a file past the first batch of files is caught" {
  local number
  mkdir -p "${REPO}/tests"
  for number in $(seq -w 0 200); do
    printf 'x=1\n' > "${REPO}/tests/f${number}.sh"
  done
  printf '# secret_garden\n' > "${REPO}/tests/f200.sh"
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"tests/f200.sh: line 1: matches private pattern 1"* ]]
  [[ "${output}" != *"tests/f000.sh"* ]]
}

@test "a path with a dash or a colon is checked" {
  local rel
  for rel in tests/-x.sh "docs/a:b.md"; do
    new_repo
    write "${rel}" "p=\"${USERS}bob\""
    gate
  [ "${status}" -eq 1 ]
    [[ "${output}" == *"forbidden content in ${rel} (pattern"* ]] || { echo "${rel}: ${output}"; false; }
  done
}

@test "an unreadable file is a failure" {
  [ "$(id -u)" -ne 0 ] || skip "root can read every file"
  write docs/x.md $'x\n'
  gate
  chmod 0 "${REPO}/docs/x.md"
  run_gate
  chmod 644 "${REPO}/docs/x.md"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a file could not be searched"* && "${output}" == *"tracked file could not be read"* ]]
}

@test "a pattern line that ends in a carriage return still matches" {
  write docs/x.md $'secret_garden\n'
  gate PUBLIC_SURFACE_PRIVATE_PATTERNS=$'secret_garden\r\n'
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"line 1: matches private pattern 1"* ]]
}

@test "a private pattern with a space at either end is refused by its number" {
  gate PUBLIC_SURFACE_PRIVATE_PATTERNS=$'secret_garden\n Project Nightjar\nnightjar \n'
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"private pattern 2 is not a valid regular expression, or starts or ends with a space"* ]]
  [[ "${output}" == *"private pattern 3 is not a valid regular expression, or starts or ends with a space"* ]]
  [[ "${output}" != *Nightjar* && "${output}" != *nightjar* ]]
}

@test "a link whose target git cannot check is a failure" {
  mkdir -p "${REPO}/docs" "${REPO}/elsewhere"
  ln -s ../elsewhere "${REPO}/docs/linked"
  write docs/x.md "[a](linked/y.md)"
  gate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"docs/x.md has a link whose target could not be checked (target not shown)"* ]]
}
