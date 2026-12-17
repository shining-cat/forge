#!/usr/bin/env python3
"""Private, advisory Work IQ calendar cache; never fetches from the network."""
import datetime as dt
import fcntl
import json
import os
from pathlib import Path
import re
import stat
import string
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
NATIVE_FIELDS = set(FIELDS.split(",")) | {"id", "etag", "@odata.etag", "@odata.type"}
REASONS = (None, "ask-failed", "fetch-failed", "incomplete-fetch", "invalid-import")
NATIVE = tuple("m365-native-" + action for action in
               ("guard", "lookup", "claim", "next", "import", "failed", "cancel", "insight", "presentation"))
RECEIPT_LIMIT = 64 * 1024
MANUAL_PROOF_AGE = dt.timedelta(hours=48)
PURPOSES = ("entry", "exit", "manual")
FAILURES = ("fetch", "paging", "import", "superseded", "bookkeeping", "unavailable")
RECEIPT_FIELDS = {"session_id", "local_day", "purpose", "operation_id", "request_id",
                  "status", "reason", "created_at", "completed_at", "presentation"}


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


def workiq_events(pages, window, final, native=False):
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
        if native:
            require(("response" in page) != ("response_json" in page))
            if "response_json" in page:
                require(isinstance(page["response_json"], str))
                response = decode(page["response_json"])
            if isinstance(response, list):
                response = {"results": response}
        require(isinstance(response, dict))
        if "error" in response or (native and response.get("isError") is True):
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
        require(not native or len(records) <= 50)
        for record in records:
            require(isinstance(record, dict))
            if native:
                require(set(record) <= NATIVE_FIELDS)
                for key in ("start", "end"):
                    require(isinstance(record.get(key), dict) and set(record[key]) <= {"dateTime", "timeZone"})
            cancelled, all_day = record.get("isCancelled"), record.get("isAllDay")
            require((cancelled is None or type(cancelled) is bool) and
                    (all_day is None or type(all_day) is bool))
            response_status = record.get("responseStatus")
            require(response_status is None or isinstance(response_status, dict))
            require(not native or response_status is None or set(response_status) <= {"response", "time"})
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
    require(len(raw.encode() if isinstance(raw, str) else raw) <= LIMIT)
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


def safe_path(vault, native=False):
    require(vault.is_absolute() and ".." not in vault.parts and vault.is_dir())
    path = vault / "_shared/calendar-cache.json"
    for parent in (path.parent, *path.parents):
        require(not parent.is_symlink() and parent.is_dir())
    git = ["git", "-C", str(vault)]
    suffixes = ("", ".lock", ".tmp")
    if native:
        suffixes += (".operations", ".operations.tmp")
    for suffix in suffixes:
        ignored(vault, Path(str(path) + suffix))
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


def write(path, data, limit=LIMIT):
    raw = json.dumps(data).encode()
    require(len(raw) <= limit)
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


def token(value):
    return isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9_-]{1,128}", value)


def receipt_key(receipt):
    purpose = receipt["purpose"]
    key = receipt["session_id"], purpose
    return key + (receipt["operation_id"] if purpose == "manual" else receipt["local_day"],)


def read_receipts(path):
    if not path.exists():
        return []
    with path.open("rb") as stream:
        raw = stream.read(RECEIPT_LIMIT + 1)
    require(len(raw) <= RECEIPT_LIMIT)
    ledger = decode(raw)
    require(isinstance(ledger, dict) and set(ledger) == {"version", "operations"} and
            type(ledger["version"]) is int and ledger["version"] == 1)
    receipts = ledger["operations"]
    require(isinstance(receipts, list) and len(receipts) <= 128)
    for receipt in receipts:
        require(isinstance(receipt, dict) and set(receipt) == RECEIPT_FIELDS)
        status, reason = receipt["status"], receipt["reason"]
        presentation = receipt["presentation"]
        require(token(receipt["session_id"]) and token(receipt["operation_id"]) and
                token(receipt["request_id"]) and re.fullmatch(r"[0-9a-f]{32}", receipt["request_id"]) and
                receipt["purpose"] in PURPOSES and status in ("pending", "success", "failed", "interrupted"))
        created = iso(receipt["created_at"])
        require(receipt["local_day"] == created.date().isoformat())
        completed = receipt["completed_at"]
        require(completed is None if status == "pending" else completed is not None)
        if completed is not None:
            iso(completed)
        require(presentation == "none" or
                (status == "success" and presentation in ("started", "generated", "failed")))
        reasons = {"pending": (None,), "success": ("presentation",) if presentation == "failed"
                   else (None,), "failed": FAILURES, "interrupted": ("interrupted",)}
        require(reason in reasons[status])
    for key in (receipt_key, lambda receipt: receipt["request_id"]):
        require(len({key(receipt) for receipt in receipts}) == len(receipts))
    return receipts


def receipt_status(receipt, status=None):
    return dict(status=status or receipt["status"], local_day=receipt["local_day"],
                operation_id=receipt["operation_id"], presentation=receipt["presentation"])


def matching_state(data, receipt, now):
    state = data["refresh_state"]
    if (state and state["request_id"] == receipt["request_id"] and
            state["requested_at"] == receipt["created_at"] and state["window"] == local_window(now)):
        return state
    return None


def committed(data, state, receipt):
    snapshot = data["last_valid_snapshot"]
    return (receipt["status"] in ("pending", "success") and state and
            state["status"] == "success" and snapshot and
            (receipt["status"] == "pending" or receipt["completed_at"] == state["completed_at"]) and
            snapshot["window"] == state["window"] and snapshot["retrieved_at"] == state["completed_at"])


def native_status(data, receipt, state):
    status = receipt["status"]
    if status in ("pending", "success"):
        if state is None:
            latest = data["refresh_state"]
            return ("superseded" if latest and iso(latest["requested_at"]) >= iso(receipt["created_at"])
                    else "unavailable")
        if status == "pending" and state["status"] != "pending":
            return "unavailable"
        if status == "success" and not committed(data, state, receipt):
            return "unavailable"
    return status


def native_insight(data, receipt, state, now):
    status = native_status(data, receipt, state)
    result = receipt_status(receipt, status)
    if status != "success":
        return result
    day = now.date() + dt.timedelta(days=receipt["purpose"] == "exit")
    start, end = (dt.datetime.combine(day + dt.timedelta(days=offset), dt.time()).astimezone()
                  for offset in (0, 1))
    lines = []
    for event in data["last_valid_snapshot"]["events"]:
        begins, ends = (iso(event[key]).astimezone() for key in ("start", "end"))
        if begins >= end or ends <= start or event["status"] in ("cancelled", "declined"):
            continue
        if event["all_day"] is True:
            when = "All day"
        else:
            when = f"{begins:%b %d %H:%M}–{ends:%b %d %H:%M}"
            if event["all_day"] is None:
                when += " (all-day unknown)"
        title = "".join(" " if unicodedata.category(char)[0] in "CZ" else char
                        for char in event["title"] or "").strip()
        title = (title[:120] + "...") if len(title) > 120 else title
        title = "".join("\\" + char if char in string.punctuation else char
                        for char in title) or "(no title)"
        lines.append(f"- {when} [{event['status'] or 'unknown'}]: {title}")
    header = f"Calendar for {day}: coverage unverified"
    return dict(result, day=day.isoformat(), coverage="unverified",
                retrieval_age_seconds=timing(data, now)["retrieval_age_seconds"],
                block="\n".join([header, *lines]) if lines else
                f"{header}\nNo events known; coverage unverified")


def native_update(path, data, command, args):
    now = clock()
    day = now.date().isoformat()
    ledger_path = path.with_suffix(".json.operations")
    receipts = read_receipts(ledger_path)

    def save_receipts():
        write(ledger_path, dict(version=1, operations=receipts), limit=RECEIPT_LIMIT)

    action = command.removeprefix("m365-native-")
    purpose, session, *identifiers = args
    require(purpose in PURPOSES and token(session))
    if action == "lookup":
        require(not identifiers)
        receipt = next((item for item in receipts if (item["session_id"], item["purpose"],
                        item["local_day"]) == (session, purpose, day)), None)
        if receipt is None:
            return dict(status="unavailable")
        status = native_status(data, receipt, matching_state(data, receipt, now))
        return dict(receipt_status(receipt, status), request_id=receipt["request_id"])
    if action == "claim":
        require(len(identifiers) == (2 if purpose == "manual" else 0))
        operation = identifiers[0] if identifiers else uuid.uuid4().hex
        require(token(operation))
        if purpose == "manual":
            issued = iso(identifiers[1])
            if issued.astimezone().date() != now.date() or not dt.timedelta(0) <= now - issued < MANUAL_PROOF_AGE:
                return dict(status="expired", local_day=day, operation_id=operation, presentation="none")
        receipt = dict(session_id=session, local_day=day, purpose=purpose, operation_id=operation,
                       request_id=uuid.uuid4().hex, status="pending", reason=None,
                       created_at=now.isoformat(), completed_at=None, presentation="none")
        key = receipt_key(receipt)
        existing = next((item for item in receipts if receipt_key(item) == key), None)
        if existing:
            status = ("expired" if existing["local_day"] != day else
                      "already-generated" if existing["presentation"] == "generated" else
                      native_status(data, existing, matching_state(data, existing, now)))
            return dict(receipt_status(existing, status), duplicate=True,
                        request_id=existing["request_id"])
        previous = data["refresh_state"]
        receipts[:] = [item for item in receipts if item["local_day"] >= day or
                       (item["purpose"] == "manual" and now - iso(item["created_at"]) < MANUAL_PROOF_AGE) or
                       (previous and item["request_id"] == previous["request_id"])]
        require(len(receipts) < 128)
        receipts.append(receipt)
        # Reserve growth for completion timestamps, reasons and presentation.
        growth = sum(64 if item["status"] == "pending" else
                     16 if item["status"] == "success" and item["presentation"] in ("none", "started") else 0
                     for item in receipts)
        require(len(json.dumps(dict(version=1, operations=receipts)).encode()) + growth <= RECEIPT_LIMIT)
        save_receipts()  # The attempt is consumed even if writing the cache fails.
        window = local_window(now)
        data["refresh_state"] = dict(status="pending", request_id=receipt["request_id"],
                                     requested_at=receipt["created_at"], window=window,
                                     completed_at=None, reason=None)
        write(path, data)
        return dict(receipt_status(receipt), duplicate=False, request_id=receipt["request_id"],
                    window=window, entity_url=workiq_url(window))

    expected = 3 if action in ("failed", "presentation") else 2
    require(len(identifiers) == expected)
    operation, request, *outcome = identifiers
    receipt = next((item for item in receipts if (item["purpose"], item["session_id"],
                    item["operation_id"], item["request_id"]) == (purpose, session, operation, request)), None)
    require(receipt is not None)
    if receipt["local_day"] != day:
        return receipt_status(receipt, "expired")
    state = matching_state(data, receipt, now)
    if action == "insight":
        return native_insight(data, receipt, state, now)
    if action == "cancel" and committed(data, state, receipt):
        return receipt_status(receipt, "already_committed")
    if action == "presentation":
        require(outcome[0] in ("started", "generated", "failed"))
        expected = "none" if outcome[0] == "started" else "started"
        if not committed(data, state, receipt) or receipt["status"] != "success":
            return receipt_status(receipt, "unavailable")
        if receipt["presentation"] != expected:
            return receipt_status(receipt, "not-reserved")
        receipt.update(presentation=outcome[0], reason="presentation" if outcome[0] == "failed" else None)
        save_receipts()
        return receipt_status(receipt)
    if receipt["status"] != "pending":
        return receipt_status(receipt, "receipt-not-pending")
    if not state or state["status"] != "pending":
        return receipt_status(receipt, "superseded" if state is None else "unavailable")

    reason = status = None
    if action == "cancel":
        status, reason = "interrupted", "interrupted"
    elif action == "failed":
        require(outcome[0] in FAILURES)
        status, reason = "failed", outcome[0]
    else:
        try:
            payload = decode(sys.stdin.buffer.read(LIMIT + 1))
            require(isinstance(payload, dict))
            if payload.get("request_id") != request or payload.get("window") != state["window"]:
                return receipt_status(receipt, "request-mismatch")
            pages = payload.get("pages")
            if action == "next" and pages == []:
                events, next_url = [], workiq_url(state["window"])
            else:
                events, next_url = workiq_events(pages, state["window"], final=action == "import", native=True)
            if matching_state(data, receipt, clock()) is None:
                return receipt_status(receipt, "expired")
            if action == "next":
                return dict(receipt_status(receipt), entity_url=next_url)
            snapshot = dict(window=state["window"], retrieved_at=now.isoformat(),
                            coverage="unverified", events=events)
            require(len(json.dumps(dict(data, last_valid_snapshot=snapshot)).encode()) <= LIMIT - 1024)
        except (ValueError, TypeError, KeyError, RecursionError) as error:
            status = "failed"
            if isinstance(error, FetchFailure):
                reason = "paging" if error.reason == "incomplete-fetch" else "fetch"
            else:
                reason = "import"
        else:
            status = "success"
            data.update(last_valid_snapshot=snapshot, provider="workiq-fetch")
    if matching_state(data, receipt, clock()) is None:
        return receipt_status(receipt, "expired")
    cache_reason = {"fetch": "fetch-failed", "paging": "incomplete-fetch", "import": "invalid-import"}
    state.update(status="success" if status == "success" else "failed", completed_at=now.isoformat(),
                 reason=cache_reason.get(reason, "fetch-failed") if reason else None)
    write(path, data)
    receipt.update(status=status, reason=reason, completed_at=now.isoformat())
    save_receipts()  # Do not promote a pending receipt if this write fails after the cache commit.
    return dict(receipt_status(receipt), reason=reason)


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
    ledger_path = path.with_suffix(".json.operations")
    if ledger_path.exists():
        require(not any(receipt["request_id"] == state["request_id"]
                        for receipt in read_receipts(ledger_path)))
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
        native = command in NATIVE
        require(command in ("m365-refresh-request", "m365-import", "m365-failed",
                            "m365-fetch-next", "m365-import-workiq",
                            "m365-status", "cache-agenda", "entry-fetch", "delta-check",
                            "next-meeting", "in-meeting", "reset") or native)
        vault = Path(os.environ["VAULT_PATH"])
        path = safe_path(vault, native=native)
        data = read(path)  # Refuse malformed state before creating even a lock.
        if command == "m365-native-guard":
            require(not args)
            print('{"status":"enabled"}')
        elif command in ("m365-status", "cache-agenda", "entry-fetch", "delta-check"):
            print(json.dumps(dict(data, **timing(data), coverage="unverified", stale=stale(data),
                                  advisory="STALE: refresh unavailable" if stale(data) else
                                  "advisory; none known is not confirmed free")))
        elif command in ("next-meeting", "in-meeting"):
            output = meeting(data, command, int(args[0]) if args else 30)
            if output:
                print(output)
        else:
            lockpath = Path(str(path) + ".lock")
            lookup = command == "m365-native-lookup"
            if lookup and not lockpath.exists():
                require(not path.with_suffix(".json.operations").exists())
                print('{"status":"unavailable"}')
                return 0
            flags, mode = (os.O_RDONLY, "r") if lookup else (os.O_CREAT | os.O_RDWR, "r+")
            with os.fdopen(os.open(lockpath, flags | os.O_NOFOLLOW, 0o600), mode) as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                safe_path(vault, native=native)
                data = read(path)
                if command == "reset":
                    path.unlink(missing_ok=True)  # Keep the lock inode for concurrent waiters.
                else:
                    handler = native_update if native else update
                    print(json.dumps(handler(path, data, command, args)))
    except (ValueError, TypeError, KeyError, OSError, RuntimeError, RecursionError):
        print("[forge-calendar] M365 unavailable: invalid, unsafe, stale or refresh failed/pending",
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
