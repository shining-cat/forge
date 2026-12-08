#!/usr/bin/env python3
"""Private, advisory Work IQ calendar cache; never fetches from the network."""
import datetime as dt
import fcntl
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import unicodedata
import uuid

LIMIT = 1024 * 1024
STATUSES = (None, "unknown", "busy", "tentative", "free", "cancelled", "declined")


def require(condition):
    if not condition:
        raise ValueError("invalid calendar data")


def clock():
    return dt.datetime.now().astimezone()


def iso(value):
    require(isinstance(value, str) and bool(re.fullmatch(
        r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:\d\d)", value)))
    return dt.datetime.fromisoformat(value.replace("Z", "+00:00"))


def local_window(now):
    day = now.astimezone().date()
    # Convert each naive local midnight independently, not using now's offset.
    return {key: dt.datetime.combine(day + dt.timedelta(days=days), dt.time())
            .astimezone().isoformat() for key, days in (("start", 0), ("end", 2))}


def window_valid(window):
    require(isinstance(window, dict) and set(window) == {"start", "end"})
    require(window == local_window(iso(window["start"])))


def events_valid(events, window):
    require(isinstance(events, list) and len(events) <= 1000)
    normalized = []
    for event in events:
        require(isinstance(event, dict))
        start, end = iso(event.get("start")), iso(event.get("end"))
        require(start < end and start < iso(window["end"]) and end > iso(window["start"]))
        title, status, all_day = event.get("title"), event.get("status"), event.get("all_day")
        require(title is None or isinstance(title, str))
        require(status in STATUSES and (all_day is None or type(all_day) is bool))
        normalized.append(dict(start=start.isoformat(), end=end.isoformat(),
                               title=title, status=status, all_day=all_day))
    return sorted(normalized, key=lambda event: iso(event["start"]))


def decode(raw):
    require(len(raw) <= LIMIT)
    def unique(pairs):
        require(len(dict(pairs)) == len(pairs))
        return dict(pairs)
    return json.loads(raw, object_pairs_hook=unique, parse_constant=lambda _: require(False))


def ignored(vault, target):
    result = subprocess.run(["git", "-C", str(vault), "check-ignore", "-v", "-z",
                             "--no-index", "--stdin"], input=str(target) + "\0",
                            capture_output=True, text=True)
    fields = result.stdout.split("\0")
    require(result.returncode == 0 and len(fields) == 5 and
            "calendar-cache.json" in fields[2] and not fields[2].startswith("!"))


def safe_path(vault):
    require(vault.is_absolute() and ".." not in vault.parts and vault.is_dir())
    path = vault / "_shared/calendar-cache.json"
    for parent in (path.parent, *path.parents):
        require(not parent.is_symlink() and parent.is_dir())
    git = ["git", "-C", str(vault)]
    for target in (path, Path(str(path) + ".lock"), Path(str(path) + ".tmp")):
        ignored(vault, target)
    tracked = subprocess.run(git + ["ls-files", "--", "_shared/calendar-cache.json*"],
                             capture_output=True, text=True)
    require(tracked.returncode == 0 and not tracked.stdout)
    for target in path.parent.glob("calendar-cache.json*"):
        info = target.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and
                stat.S_IMODE(info.st_mode) == 0o600 and info.st_uid == os.getuid())
    return path


def read(path):
    if not path.exists():
        return dict(version=1, provider="workiq-ask", last_valid_snapshot=None, refresh_state=None)
    with path.open("rb") as stream:
        data = decode(stream.read(LIMIT + 1))
    require(isinstance(data, dict) and set(data) == {
        "version", "provider", "last_valid_snapshot", "refresh_state"} and
            type(data.get("version")) is int and data.get("version") == 1 and
            data.get("provider") == "workiq-ask")
    state, snapshot = data.get("refresh_state"), data.get("last_valid_snapshot")
    require(isinstance(state, dict) and state.get("status") in ("pending", "failed", "success"))
    require(set(state) == {"status", "request_id", "requested_at", "window", "completed_at", "reason"})
    require(isinstance(state.get("request_id"), str) and
            re.fullmatch(r"[0-9a-f]{32}", state["request_id"]))
    iso(state.get("requested_at"))
    window_valid(state.get("window"))
    require(state.get("reason") in (None, "ask-failed", "invalid-import"))
    if state.get("completed_at") is not None:
        iso(state["completed_at"])
    require((state["status"] == "pending") == (state["completed_at"] is None))
    require(state["status"] != "success" or (snapshot is not None and state["reason"] is None))
    if snapshot is not None:
        require(isinstance(snapshot, dict) and set(snapshot) == {
            "window", "retrieved_at", "coverage", "events"} and snapshot.get("coverage") == "unverified")
        iso(snapshot.get("retrieved_at"))
        window_valid(snapshot.get("window"))
        snapshot["events"] = events_valid(snapshot.get("events"), snapshot["window"])
    return data


def write(path, data):
    raw = json.dumps(data).encode()
    require(len(raw) <= LIMIT)
    fd, name = tempfile.mkstemp(prefix=path.name + ".tmp", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            ignored(path.parent.parent, Path(name))  # Check the actual sibling before any bytes.
            stream.write(raw)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(name, path)
    finally:
        Path(name).unlink(missing_ok=True)


def stale(data):
    snapshot, state = data["last_valid_snapshot"], data["refresh_state"]
    return (not snapshot or not state or state["status"] != "success" or
            snapshot["window"] != local_window(clock()) or
            iso(snapshot["retrieved_at"]).astimezone().date() != clock().date() or
            snapshot["window"] != state["window"])


def meeting(data, command, minutes):
    require(not stale(data))
    now = clock()
    for event in data["last_valid_snapshot"]["events"]:
        start, end = iso(event["start"]), iso(event["end"])
        if (event["status"] not in ("busy", "tentative") or event["all_day"] is not False or
                start.astimezone().date() != end.astimezone().date()):
            continue
        title = "".join(" " if char == "|" or unicodedata.category(char)[0] == "C" or
                        char in "\u2028\u2029" else char for char in event["title"] or "")
        if command == "in-meeting" and start <= now < end:
            return f"{title}|{int((end - now).total_seconds() // 60)}"
        if command == "next-meeting" and now <= start <= now + dt.timedelta(minutes=minutes):
            return f"{start.astimezone():%H:%M}|{title}|{int((start - now).total_seconds() // 60)}"
    return ""


def timing(data, now=None):
    now = now or clock()
    snapshot = data["last_valid_snapshot"]
    age = (now - iso(snapshot["retrieved_at"])).total_seconds() if snapshot else None
    return dict(local_now=now.isoformat(), retrieval_age_seconds=age)


def update(path, data, command, args):
    now = clock().isoformat()
    if command == "m365-refresh-request":
        state = dict(status="pending", request_id=uuid.uuid4().hex, requested_at=now,
                     window=local_window(clock()), completed_at=None, reason=None)
        data["refresh_state"] = state
        write(path, data)
        return dict(request_id=state["request_id"], window=state["window"],
                    requested_at=now, **timing(data, iso(now)))
    state = data["refresh_state"]
    require(state is not None and state["status"] == "pending")
    if command == "m365-failed":
        require(len(args) == 1 and args[0] == state["request_id"])
        state.update(status="failed", completed_at=now, reason="ask-failed")
    else:
        try:
            payload = decode(sys.stdin.buffer.read(LIMIT + 1))
            require(isinstance(payload, dict))
            # A late response must not poison a newer request or promote any data.
            if payload.get("request_id") not in (None, state["request_id"]):
                raise RuntimeError("late request")
            require(payload.get("request_id") == state["request_id"] and
                    payload.get("window") == state["window"] == local_window(clock()))
            events = events_valid(payload.get("events"), state["window"])
            snapshot = dict(window=state["window"], retrieved_at=now,
                            coverage="unverified", events=events)
            require(len(json.dumps(dict(data, last_valid_snapshot=snapshot)).encode()) <= LIMIT - 1024)
        except (ValueError, TypeError, KeyError, RecursionError):
            state.update(status="failed", completed_at=now, reason="invalid-import")
            write(path, data)
            raise ValueError("invalid import")
        data["last_valid_snapshot"] = snapshot
        state.update(status="success", completed_at=now, reason=None)
    write(path, data)
    return dict(refresh_state=state, coverage="unverified")


def main():
    try:
        command, *args = sys.argv[1:]
        require(command in ("m365-refresh-request", "m365-import", "m365-failed",
                            "m365-status", "cache-agenda", "entry-fetch", "delta-check",
                            "next-meeting", "in-meeting", "reset"))
        path = safe_path(Path(os.environ["VAULT_PATH"]))
        data = read(path)  # Refuse malformed state before creating even a lock.
        if command in ("m365-status", "cache-agenda", "entry-fetch", "delta-check"):
            print(json.dumps(dict(data, **timing(data), coverage="unverified", stale=stale(data),
                                  advisory="STALE: refresh unavailable" if stale(data) else
                                  "advisory; none known is not confirmed free")))
        elif command in ("next-meeting", "in-meeting"):
            output = meeting(data, command, int(args[0]) if args else 30)
            if output:
                print(output)
        else:
            lockpath = Path(str(path) + ".lock")
            with os.fdopen(os.open(lockpath, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600), "r+") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                safe_path(Path(os.environ["VAULT_PATH"]))
                data = read(path)
                if command == "reset":
                    path.unlink(missing_ok=True)  # Keep the lock inode for concurrent waiters.
                else:
                    print(json.dumps(update(path, data, command, args)))
    except (ValueError, TypeError, KeyError, OSError, RuntimeError, RecursionError):
        print("[forge-calendar] M365 unavailable: invalid, unsafe, stale or refresh failed/pending",
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
