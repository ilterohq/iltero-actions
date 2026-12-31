"""Print the ID of the state lock that this job's own apply left behind.

Usage: own_lock.py OUTPUT LOG

OUTPUT is the file that holds Terraform's output after it refused a state push because the state was locked. LOG is
Terraform's JSON log of the failed apply. Prints the lock's ID and exits with 0 only when all of this holds:
  - the log says that the apply could not release its lock;
  - Terraform's output describes exactly one lock;
  - that lock was taken by an apply, by this user on this computer, between the log's first message and the message that
    says the lock could not be released.
Exits with 3 in every other case, so a lock that may belong to another run is never named.
"""

from __future__ import annotations

import os
import pwd
import re
import socket
import sys
from datetime import datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from apply_log import LOCK_NOT_RELEASED, error_messages, read_messages  # noqa: E402

NOT_OWN_LOCK_CODE = 3
APPLY_OPERATION = "OperationTypeApply"
# Terraform may draw a border before each line of an error.
FIELD = re.compile(r"^[\s│|]*(ID|Operation|Who|Created):[ \t]*(.*?)\s*$")
LOCK_ID = re.compile(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}")
CREATED = re.compile(r"(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})(?:\.(\d{1,9}))? \+0000 UTC")


def lock_period(messages: list[dict]) -> tuple[datetime, datetime] | None:
    """Return when the apply started and when it failed to release its lock, or None when the log does not say so."""
    failure = error_messages(messages).get(LOCK_NOT_RELEASED)
    if failure is None:
        return None
    return datetime.fromisoformat(str(messages[0]["@timestamp"])), datetime.fromisoformat(str(failure["@timestamp"]))


def own_lock_id(output: str, messages: list[dict]) -> str | None:
    """Return the lock's ID when the log and every field show that this job's apply took it and still holds it."""
    fields: dict[str, list[str]] = {}
    for line in output.splitlines():
        if match := FIELD.match(line):
            fields.setdefault(match[1], []).append(match[2])
    if any(len(fields.get(name, [])) != 1 for name in ("ID", "Operation", "Who", "Created")):
        return None
    lock_id, created = fields["ID"][0], CREATED.fullmatch(fields["Created"][0])
    period = lock_period(messages)
    if period is None or created is None or LOCK_ID.fullmatch(lock_id) is None:
        return None
    # Terraform prints nanoseconds and no trailing zeros. Python keeps microseconds.
    taken = datetime.fromisoformat(f"{created[1]}.{(created[2] or '').ljust(6, '0')[:6]}+00:00")
    who = f"{pwd.getpwuid(os.getuid()).pw_name}@{socket.gethostname()}"
    if fields["Operation"][0] != APPLY_OPERATION or fields["Who"][0] != who or not period[0] <= taken <= period[1]:
        return None
    return lock_id


def main() -> None:
    try:
        output = Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace")
        lock_id = own_lock_id(output, read_messages(sys.argv[2]) or [])
    except (OSError, ValueError, TypeError, KeyError):
        lock_id = None
    if lock_id is None:
        sys.exit(NOT_OWN_LOCK_CODE)
    print(lock_id)


if __name__ == "__main__":
    main()
