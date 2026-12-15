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
from urllib.parse import parse_qs, urlencode, urlsplit

LIMIT = 1024 * 1024
STATUSES = (None, "unknown", "busy", "tentative", "free", "cancelled", "declined",
            "oof", "workingElsewhere")
FIELDS = "subject,start,end,showAs,isAllDay,isCancelled,responseStatus"
REASONS = (None, "ask-failed", "fetch-failed", "incomplete-fetch", "invalid-import")


class FetchFailure(ValueError):
    def __init__(self, reason="fetch-failed"):
        super().__init__(reason)
        self.reason = reason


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


def workiq_url(window):
    return "/me/calendarView?" + urlencode(dict(
        startDateTime=window["start"], endDateTime=window["end"],
        **{"$select": FIELDS, "$top": 50}))


def workiq_link(url, window):
    try:
        require(isinstance(url, str) and all(32 < ord(char) < 127 for char in url))
        parts = urlsplit(url)
        require(not parts.fragment and not parts.username and not parts.password and not parts.port)
        path = parts.path
        if parts.scheme or parts.netloc:
            require(parts.scheme == "https" and parts.netloc == "graph.microsoft.com")
            require(path == "/v1.0/me/calendarView")
            path = path.removeprefix("/v1.0")
        require(path == "/me/calendarView")
        query = parse_qs(parts.query, keep_blank_values=True, strict_parsing=True)
        require(set(query) >= {"startDateTime", "endDateTime", "$select", "$top"} and
                set(query) <= {"startDateTime", "endDateTime", "$select", "$top",
                               "$skiptoken", "$skip"} and all(len(values) == 1 for values in query.values()))
        require(iso(query["startDateTime"][0]) == iso(window["start"]) and
                iso(query["endDateTime"][0]) == iso(window["end"]) and
                query["$select"] == [FIELDS] and query["$top"] == ["50"])
        # Preserve the opaque query verbatim; parsing above is validation only.
        return path + "?" + parts.query
    except (ValueError, TypeError, KeyError):
        raise FetchFailure("incomplete-fetch") from None


def workiq_time(value):
    require(isinstance(value, dict) and value.get("timeZone") == "UTC")
    text = value.get("dateTime")
    require(isinstance(text, str))
    stamp = iso(text if re.search(r"(?:Z|[+-]\d\d:\d\d)$", text) else text + "Z")
    require(stamp.utcoffset() == dt.timedelta(0))
    return stamp.isoformat()


def workiq_events(pages, window, final):
    require(isinstance(pages, list) and bool(pages))
    if len(pages) > 50:
        raise FetchFailure("incomplete-fetch")
    expected, seen, events = workiq_url(window), set(), []
    for page in pages:
        require(isinstance(page, dict))
        url = page.get("entity_url")
        if expected is None or not isinstance(url, str) or url != expected or url in seen:
            raise FetchFailure("incomplete-fetch")
        seen.add(url)
        response = page.get("response")
        require(isinstance(response, dict))
        if "error" in response:
            raise FetchFailure()
        results = response.get("results")
        require(isinstance(results, list) and len(results) == 1 and isinstance(results[0], dict))
        result = results[0]
        body = result.get("data")
        if type(result.get("statusCode")) is not int or result["statusCode"] != 200 or "error" in result:
            raise FetchFailure()
        require(isinstance(body, dict))
        if "error" in body:
            raise FetchFailure()
        records = body.get("value")
        require(isinstance(records, list) and len(events) + len(records) <= 1000)
        for record in records:
            require(isinstance(record, dict))
            cancelled, all_day = record.get("isCancelled"), record.get("isAllDay")
            require((cancelled is None or type(cancelled) is bool) and
                    (all_day is None or type(all_day) is bool))
            response_status = record.get("responseStatus")
            require(response_status is None or isinstance(response_status, dict))
            response_value = response_status.get("response") if response_status is not None else None
            require(response_value in (None, "none", "organizer", "tentativelyAccepted",
                                       "accepted", "declined", "notResponded"))
            show_as = record.get("showAs")
            require(show_as in (None, "unknown", "free", "tentative", "busy", "oof", "workingElsewhere"))
            status = ("cancelled" if cancelled else "declined" if response_value == "declined"
                      else show_as if cancelled is False and response_value is not None else "unknown")
            events.append(dict(start=workiq_time(record.get("start")),
                               end=workiq_time(record.get("end")), title=record.get("subject"),
                               status=status, all_day=all_day))
        link = body.get("@odata.nextLink")
        expected = workiq_link(link, window) if link is not None else None
        if expected in seen:
            raise FetchFailure("incomplete-fetch")
    if expected is not None and (final or len(pages) == 50):
        raise FetchFailure("incomplete-fetch")
    return events_valid(events, window), expected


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
        return dict(version=1, provider="workiq-fetch", last_valid_snapshot=None, refresh_state=None)
    with path.open("rb") as stream:
        data = decode(stream.read(LIMIT + 1))
    require(isinstance(data, dict) and set(data) == {
        "version", "provider", "last_valid_snapshot", "refresh_state"} and
            type(data.get("version")) is int and data.get("version") == 1 and
            data.get("provider") in ("workiq-ask", "workiq-fetch"))
    state, snapshot = data.get("refresh_state"), data.get("last_valid_snapshot")
    require(isinstance(state, dict) and state.get("status") in ("pending", "failed", "success"))
    require(set(state) == {"status", "request_id", "requested_at", "window", "completed_at", "reason"})
    require(isinstance(state.get("request_id"), str) and
            re.fullmatch(r"[0-9a-f]{32}", state["request_id"]))
    iso(state.get("requested_at"))
    window_valid(state.get("window"))
    require(state.get("reason") in REASONS)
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
                    requested_at=now, entity_url=workiq_url(state["window"]), **timing(data, iso(now)))
    state = data["refresh_state"]
    require(state is not None and state["status"] == "pending")
    if command == "m365-failed":
        require(len(args) in (1, 2) and args[0] == state["request_id"])
        reason = args[1] if len(args) == 2 else "fetch-failed"
        require(reason in ("fetch-failed", "incomplete-fetch", "invalid-import"))
        state.update(status="failed", completed_at=now, reason=reason)
    else:
        try:
            payload = decode(sys.stdin.buffer.read(LIMIT + 1))
            require(isinstance(payload, dict))
            # A late response must not poison a newer request or promote any data.
            if payload.get("request_id") not in (None, state["request_id"]):
                raise RuntimeError("late request")
            require(payload.get("request_id") == state["request_id"] and
                    payload.get("window") == state["window"] == local_window(clock()))
            if command in ("m365-fetch-next", "m365-import-workiq"):
                events, next_url = workiq_events(payload.get("pages"), state["window"],
                                                final=command == "m365-import-workiq")
                if command == "m365-fetch-next":
                    return dict(entity_url=next_url)
            else:
                events = events_valid(payload.get("events"), state["window"])
            snapshot = dict(window=state["window"], retrieved_at=now,
                            coverage="unverified", events=events)
            require(len(json.dumps(dict(data, last_valid_snapshot=snapshot)).encode()) <= LIMIT - 1024)
        except (ValueError, TypeError, KeyError, RecursionError) as error:
            state.update(status="failed", completed_at=now,
                         reason=error.reason if isinstance(error, FetchFailure) else "invalid-import")
            write(path, data)
            raise ValueError("invalid import")
        data["last_valid_snapshot"] = snapshot
        data["provider"] = "workiq-fetch" if command == "m365-import-workiq" else "workiq-ask"
        state.update(status="success", completed_at=now, reason=None)
    write(path, data)
    return dict(refresh_state=state, coverage="unverified")


def main():
    try:
        command, *args = sys.argv[1:]
        require(command in ("m365-refresh-request", "m365-import", "m365-failed",
                            "m365-fetch-next", "m365-import-workiq",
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
