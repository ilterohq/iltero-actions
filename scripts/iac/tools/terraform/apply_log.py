"""Say from Terraform's JSON log of a failed apply whether Terraform saved the state.

Usage: apply_log.py LOG

Prints one word:
  saved    Terraform reported its errors, and a failure to save the state is not among them.
  unsaved  Terraform reported that it could not save the state.
  unknown  The log does not show how the apply ended: it is missing or cut short, or holds no error. Terraform may have
           been stopped before it could save the state or say so.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

# The summaries of the errors Terraform logs when it could not save the state, with or without a recovery file, and
# when it could not release its lock on the state.
STATE_NOT_SAVED = "Failed to persist state to backend"
LOCK_NOT_RELEASED = "Error releasing the state lock"
# How each line of Terraform's JSON log starts.
MESSAGE_START = '{"@level"'


def read_messages(path: str) -> list[dict] | None:
    """Return the messages of Terraform's JSON log, or None when one of them is cut short."""
    messages = []
    for line in Path(path).read_text(encoding="utf-8", errors="replace").split("\n"):
        try:
            message = json.loads(line)
        except (ValueError, RecursionError):
            if MESSAGE_START in line:
                return None
            continue
        if isinstance(message, dict):
            messages.append(message)
    return messages


def error_messages(messages: list[dict]) -> dict[str, dict]:
    """Return each message that reports an error, by the error's summary."""
    errors = {}
    for message in messages:
        diagnostic = message.get("diagnostic")
        if isinstance(diagnostic, dict) and diagnostic.get("severity") == "error":
            errors[str(diagnostic.get("summary"))] = message
    return errors


def main() -> None:
    try:
        messages = read_messages(sys.argv[1])
    except OSError:
        messages = None
    errors = error_messages(messages or [])
    if STATE_NOT_SAVED in errors:
        print("unsaved")
    elif errors:
        print("saved")
    else:
        print("unknown")


if __name__ == "__main__":
    main()
