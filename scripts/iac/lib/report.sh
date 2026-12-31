#!/bin/bash
#
# The CLI's report of a record, for a person to read. Source this file after
# common.sh.

# The files `iltero record report --format FORMAT --out DIR` writes in DIR.
readonly REPORT_HTML_FILE="record-report.html"
readonly REPORT_MARKDOWN_FILE="record-report.md"

# Prints WRITE_REPORT. Stops the job unless it is true or false.
report_enabled() {
  require_true_or_false write-report "${WRITE_REPORT:-}"
  echo "${WRITE_REPORT}"
}

# Has the CLI write a report of the record or record package at TARGET, as an
# HTML page and as Markdown, into REPORT_DIR/NAME, for the report artifact.
# ARGS are passed on to the CLI's report. The report exits with the record's
# verification code: a code other than 0 is only a warning. Returns 1 when the
# CLI did not write both files, so the caller fails the job.
write_report() {
  local name="$1"
  local target="$2"
  local report_dir="$3"
  local log="$4"
  shift 4
  local args=("$@")
  local dir="${report_dir}/${name}" cli status=0 format
  cli="$(cli_path)"
  rm -rf "${dir}"
  mkdir -p "${dir}"
  : > "${log}"
  for format in html markdown; do
    "${cli}" record report "${target}" --format="${format}" --out="${dir}" ${args[@]+"${args[@]}"} >> "${log}" 2>&1 \
      || status=$?
  done
  print_untrusted "${log}"
  [[ "${status}" -eq 0 ]] || echo "::warning::The CLI reported a problem while it wrote the report of unit '${name}'. The CLI's output in the log says why."
  local file
  for file in "${REPORT_HTML_FILE}" "${REPORT_MARKDOWN_FILE}"; do
    if [[ ! -f "${dir}/${file}" ]]; then
      echo "::error::The CLI wrote no ${file} for unit '${name}'. The CLI's output in the log says why."
      return 1
    fi
  done
}
