#!/usr/bin/env python3
"""Synthetic cache and actual Copilot wellness-hook integration."""
import contextlib
import base64
import datetime as dt
import fcntl
import importlib.util
import io
import json
import os
import re
import select
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
from unittest.mock import patch
from urllib.parse import urlencode

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "adapters/copilot-cli/scripts"
HOOKS = ROOT / "adapters/copilot-cli/modules/wellness-coach/hooks"
def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

m = load("calendar_m365", SCRIPTS / "forge-calendar-m365.py")
sys.path.insert(0, str(HOOKS))
hook = load("wellness_timer", HOOKS / "wellness-timer.py")
location = load("wellness_location_fixture", HOOKS / "wellness_location.py")


class CalendarTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=Path(tempfile.gettempdir()).resolve())
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name)
        self.vault = self.home / "vault"
        self.shared = self.vault / "_shared"
        self.shared.mkdir(parents=True)
        self.git("init", "-q")
        (self.vault / ".gitignore").write_text("_shared/calendar-cache.json*\n")
        self.cache = self.shared / "calendar-cache.json"
        self.ledger = self.cache.with_suffix(".json.operations")
        copilot = self.home / "copilot"
        copilot.mkdir()
        (copilot / "scripts").symlink_to(SCRIPTS, target_is_directory=True)
        hooks = copilot / "skills/wellness-coach/hooks"
        hooks.mkdir(parents=True)
        (hooks / "wellness_location.py").symlink_to(HOOKS / "wellness_location.py")
        conf = copilot / "forge.conf"
        conf.write_text(f"VAULT_PATH={self.vault}\nCALENDAR_PROVIDER=m365\n"
                        "CALENDAR_NATIVE_HISTORY_ALLOWED=true\n"
                        "CALENDAR_M365_PREVIEW_CONFIRMED=true\n")
        self.env = patch.dict(os.environ, HOME=str(self.home), FAKEHOME=str(self.home),
                              COPILOT_HOME=str(copilot), FORGE_CONF_OVERRIDE=str(conf))
        self.env.start()
        self.addCleanup(self.env.stop)
        (self.shared / "wellness-coach").mkdir()
        (self.shared / "wellness-location.json").write_text('{"directory":"wellness-coach"}')
        location.file_path("wellness-preferences.json").write_text('{"calendar_enabled":true}')
        self.now = dt.datetime.now().astimezone()

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.vault), *args],
                              capture_output=True, text=True, check=True)

    def cli(self, command, payload=None, *args):
        return subprocess.run(["bash", str(SCRIPTS / "forge-calendar.sh"), command, *args],
                              input=json.dumps(payload) if payload is not None else None,
                              capture_output=True, text=True)

    def event(self, start=-2, end=20, **fields):
        return dict(title="Synthetic", start=(self.now + dt.timedelta(minutes=start)).isoformat(),
                    end=(self.now + dt.timedelta(minutes=end)).isoformat(),
                    status="busy", all_day=False, **fields)

    def request(self):
        result = self.cli("m365-refresh-request")
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def publish(self, events):
        payload = self.request()
        payload.update(events=events, complete=True)
        result = self.cli("m365-import", payload)
        self.assertEqual(result.returncode, 0, result.stderr)
        return payload

    def workiq_url(self, request):
        return "/me/calendarView?" + urlencode(dict(
            startDateTime=request["window"]["start"], endDateTime=request["window"]["end"],
            **{"$select": "subject,start,end,showAs,isAllDay,isCancelled,responseStatus", "$top": 50}))

    def workiq_event(self, event):
        return dict(subject=event["title"], showAs=event["status"], isAllDay=event["all_day"],
                    isCancelled=False, responseStatus={"response": "accepted"},
                    **{key: dict(dateTime=m.iso(event[key]).astimezone(dt.timezone.utc)
                                 .strftime("%Y-%m-%dT%H:%M:%S.%f") + "7", timeZone="UTC")
                       for key in ("start", "end")})

    def workiq_page(self, url, events, next_link=None):
        data = {"value": events}
        if next_link is not None:
            data["@odata.nextLink"] = next_link
        return dict(entity_url=url, response={"results": [{"statusCode": 200, "data": data}]})

    def workiq_payload(self, request, events):
        return dict(request_id=request["request_id"], window=request["window"],
                    pages=[self.workiq_page(self.workiq_url(request), events)])

    def native(self, action, purpose="entry", *args, payload=None, session="session-1"):
        result = self.cli("m365-native-" + action, payload, purpose, session, *args)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def identity(self, claim):
        return claim["operation_id"], claim["request_id"]

    def test_native_lookup_is_read_only_and_session_scoped(self):
        self.assertEqual(self.native("lookup"), {"status": "unavailable"})
        self.assertFalse(self.cache.with_suffix(".json.lock").exists())
        claim = self.native("claim")
        before = self.cache.read_bytes(), self.ledger.read_bytes()
        lookup = self.native("lookup")
        self.assertEqual(self.identity(lookup), self.identity(claim))
        self.assertEqual(lookup["status"], "pending")
        self.assertNotIn("entity_url", lookup)
        self.assertEqual(self.native("lookup", session="other-session"), {"status": "unavailable"})
        self.assertEqual((self.cache.read_bytes(), self.ledger.read_bytes()), before)

    def test_native_lifecycle_claim_requires_recorded_confirmation(self):
        path = Path(os.environ["FORGE_CONF_OVERRIDE"])
        confirmed = "CALENDAR_M365_PREVIEW_CONFIRMED=true\n"
        base = path.read_text().removesuffix(confirmed)
        for config in ("", confirmed.replace("true", "false"), confirmed.replace("true", '"true"'),
                       confirmed * 2, confirmed + " CALENDAR_M365_PREVIEW_CONFIRMED =true\n"):
            with self.subTest(config=config):
                path.write_text(base + config)
                for purpose in ("entry", "exit"):
                    self.assertEqual(self.native("claim", purpose), {"status": "unconfirmed"})
                self.assertFalse(self.ledger.exists())
                self.assertFalse(self.cache.exists())
                self.assertFalse(self.cache.with_suffix(".json.lock").exists())
        path.write_text(base)
        self.assertEqual(self.native("claim", "manual", "setup-call", m.clock().isoformat())["status"],
                         "pending")
        path.write_text(base + "#" + confirmed + confirmed)
        for purpose in ("entry", "exit"):
            self.assertEqual(self.native("claim", purpose)["status"], "pending")

    def test_native_claim_race_replay_and_reset(self):
        command = ["bash", str(SCRIPTS / "forge-calendar.sh"), "m365-native-claim", "entry", "session-1"]
        with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as first:
            second = self.native("claim")
            output, error = first.communicate(timeout=10)
        self.assertEqual(first.returncode, 0, error)
        winner, replay = sorted((json.loads(output), second), key=lambda claim: claim["duplicate"])
        self.assertFalse(winner["duplicate"])
        self.assertTrue(replay["duplicate"])
        self.assertEqual(self.identity(winner), self.identity(replay))
        self.assertNotIn("entity_url", replay)
        self.assertEqual(self.ledger.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.cli("reset").returncode, 0)
        self.assertEqual(self.native("claim")["status"], "unavailable")
        issued = m.clock().isoformat()
        manual = self.native("claim", "manual", "call-1", issued)
        self.assertEqual(self.identity(self.native("claim", "manual", "call-1", issued)), self.identity(manual))

    def test_native_cancel_import_lock_order(self):
        observe_lock = """
import fcntl, runpy, sys
flock = fcntl.flock
def observe(fd, operation):
    try:
        return flock(fd, operation | fcntl.LOCK_NB)
    except BlockingIOError:
        print("contended", file=sys.stderr, flush=True)
        return flock(fd, operation)
fcntl.flock = observe
runpy.run_path(sys.argv.pop(1), run_name="__main__")
"""
        for purpose, first, first_status, second, second_status in (
                ("entry", "cancel", "interrupted", "import", "receipt-not-pending"),
                ("exit", "import", "success", "cancel", "already_committed")):
            with self.subTest(first=first):
                claim = self.native("claim", purpose)
                ids = self.identity(claim)
                payload = self.workiq_payload(claim, [])
                command = [sys.executable, "-c", observe_lock, str(SCRIPTS / "forge-calendar-m365.py"),
                           "m365-native-" + second,
                           purpose, "session-1", *ids]
                with self.cache.with_suffix(".json.lock").open() as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX)
                    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                          stderr=subprocess.PIPE, text=True,
                                          env=dict(os.environ, VAULT_PATH=str(self.vault))) as worker:
                        try:
                            self.assertTrue(select.select([worker.stderr], [], [], 5)[0])
                            self.assertEqual(worker.stderr.readline().strip(), "contended")
                            stdin = io.TextIOWrapper(io.BytesIO(json.dumps(payload).encode()))
                            with patch.object(sys, "stdin", stdin):
                                winner = m.native_update(self.cache, m.read(self.cache), "m365-native-" + first,
                                                         [purpose, "session-1", *ids])
                            self.assertEqual(winner["status"], first_status)
                        finally:
                            fcntl.flock(lock, fcntl.LOCK_UN)
                        output, error = worker.communicate(json.dumps(payload) if second == "import" else None,
                                                           timeout=10)
                self.assertEqual(worker.returncode, 0, error)
                self.assertEqual(json.loads(output)["status"], second_status)
                self.assertEqual(json.loads(self.ledger.read_text())["operations"][-1]["status"], first_status)
                expected = "success" if first == "import" else "failed"
                self.assertEqual(json.loads(self.cache.read_text())["refresh_state"]["status"], expected)

    def test_native_supersession_ownership_and_paging(self):
        old = self.native("claim")
        current = self.native("claim", "exit")
        ids = self.identity(current)
        before = self.cache.read_bytes(), self.ledger.read_bytes()
        self.assertEqual(self.native("failed", "entry", *self.identity(old), "fetch")["status"],
                         "superseded")
        bad = self.cli("m365-native-cancel", None, "exit", "wrong-session", *ids)
        self.assertNotEqual(bad.returncode, 0)
        late = self.native("import", "exit", *ids, payload=self.workiq_payload(old, []))
        self.assertEqual(late["status"], "request-mismatch")
        self.assertEqual((self.cache.read_bytes(), self.ledger.read_bytes()), before)
        payload = self.workiq_payload(current, [])
        empty = dict(payload, pages=[])
        self.assertEqual(self.native("next", "exit", *ids, payload=empty)["entity_url"], current["entity_url"])
        self.assertEqual(self.native("next", "entry", *self.identity(old),
                                     payload=dict(self.workiq_payload(old, []), pages=[]))["status"], "superseded")
        for legacy in ("m365-fetch-next", "m365-import-workiq", "m365-failed"):
            result = self.cli(legacy, payload, current["request_id"])
            self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.cache.read_bytes(), self.ledger.read_bytes()), before)
        url = payload["pages"][0]["entity_url"]
        next_url = url + "&%24skiptoken=opaque%2Btoken"
        payload["pages"] = [self.workiq_page(url, [], next_url)]
        self.assertEqual(self.native("next", "exit", *ids, payload=payload)["entity_url"], next_url)
        result = self.native("import", "exit", *ids, payload=payload)
        self.assertEqual((result["status"], result["reason"]), ("failed", "paging"))

    def test_native_insight_sanitizes_and_presents_only_matching_snapshot(self):
        claim = self.native("claim", "exit")
        ids = self.identity(claim)
        today = m.iso(claim["window"]["start"]).date()
        tomorrow = dt.datetime.combine(today + dt.timedelta(days=1), dt.time()).astimezone()
        start = dt.datetime.combine(today, dt.time(23, 30)).astimezone()
        end = tomorrow + dt.timedelta(minutes=30)
        event = dict(start=start.isoformat(), end=end.isoformat(), title="<tag>\nSubject",
                     status="oof", all_day=None)
        events = [self.workiq_event(event), self.workiq_event(dict(event, all_day=True, status="free")),
                  dict(self.workiq_event(dict(event, title="Hidden")), isCancelled=True)]
        result = self.native("import", "exit", *ids, payload=self.workiq_payload(claim, events))
        self.assertEqual(result["status"], "success")
        insight = self.native("insight", "exit", *ids)
        self.assertEqual(insight["day"], tomorrow.date().isoformat())
        for text in ("coverage unverified", r"\<tag\> Subject", "23:30", "00:30",
                     "all-day unknown", "[oof]", "All day [free]"):
            self.assertIn(text, insight["block"])
        self.assertNotIn("Hidden", insight["block"])
        self.assertEqual(self.native("presentation", "exit", *ids, "started")["presentation"], "started")
        self.assertEqual(self.native("presentation", "exit", *ids, "started")["status"], "not-reserved")
        self.assertEqual(self.native("presentation", "exit", *ids, "generated")["presentation"], "generated")
        replay = self.native("claim", "exit")
        self.assertEqual(replay["status"], "already-generated")
        self.native("claim", "manual", "call-next", m.clock().isoformat())
        self.assertEqual(self.native("insight", "exit", *ids)["status"], "superseded")

    def test_native_text_response_rejects_duplicates_and_unexpected_fields(self):
        for purpose, text in (
            ("entry", '[{"statusCode":401,"statusCode":200,"data":{"value":[]}}]'),
            ("exit", '[{"statusCode":200,"data":{"value":[{"body":"unexpected"}]}}]'),
        ):
            claim = self.native("claim", purpose)
            payload = self.workiq_payload(claim, [])
            payload["pages"] = [dict(entity_url=claim["entity_url"], response_json=text)]
            result = self.native("next", purpose, *self.identity(claim), payload=payload)
            self.assertEqual(result["status"], "failed")
            self.assertNotIn("entity_url", result)
            self.assertIsNone(json.loads(self.cache.read_text())["last_valid_snapshot"])

    def test_native_receipt_fail_closed_on_capacity_and_partial_writes(self):
        data = m.read(self.cache)
        original = m.write

        def fail_cache(path, data, **kwargs):
            if path == self.cache:
                raise OSError("synthetic cache write failure")
            original(path, data, **kwargs)

        with patch.object(m, "write", side_effect=fail_cache), self.assertRaises(OSError):
            m.native_update(self.cache, data, "m365-native-claim", ["entry", "session-1"])
        self.assertEqual(self.native("claim")["status"], "unavailable")
        ledger = json.loads(self.ledger.read_text())
        seed = ledger["operations"][0]
        ledger["operations"] += [dict(seed, session_id=f"other-{i}", request_id=f"{i:032x}")
                                  for i in range(127)]
        self.ledger.write_text(json.dumps(ledger))
        before = self.ledger.read_bytes()
        self.assertNotEqual(self.cli("m365-native-claim", None, "exit", "session-1").returncode, 0)
        self.assertEqual(self.ledger.read_bytes(), before)
        self.ledger.write_text('{"version":1,"operations":[{}]}')
        self.assertNotEqual(self.cli("m365-native-claim", None, "exit", "session-1").returncode, 0)

    def test_native_claim_reserves_terminal_ledger_bytes(self):
        self.native("claim")
        ledger = json.loads(self.ledger.read_text())
        seed = dict(ledger["operations"][0], operation_id="o" * 128)
        ledger["operations"] = [dict(seed, session_id=str(i).zfill(128), request_id=f"{i:032x}")
                                for i in range(120)]
        raw = json.dumps(ledger).encode()
        self.assertLess(len(raw) + 600, m.RECEIPT_LIMIT)
        self.assertGreater(len(raw) + 120 * 64, m.RECEIPT_LIMIT)
        self.ledger.write_bytes(raw)
        self.assertNotEqual(self.cli("m365-native-claim", None, "exit", "session-1").returncode, 0)
        self.assertEqual(self.ledger.read_bytes(), raw)

    def test_native_cache_first_crash_does_not_promote_pending_receipt(self):
        claim = self.native("claim")
        ids = self.identity(claim)
        pending = self.ledger.read_bytes()
        self.native("import", "entry", *ids, payload=self.workiq_payload(claim, []))
        self.ledger.write_bytes(pending)
        self.assertEqual(self.native("claim")["status"], "unavailable")
        self.assertEqual(self.native("cancel", "entry", *ids)["status"], "already_committed")
        self.assertEqual(self.native("insight", "entry", *ids)["status"], "unavailable")
        self.assertEqual(self.ledger.read_bytes(), pending)

    def test_native_expiry_and_pruning(self):
        past = dt.datetime.combine(self.now.date() - dt.timedelta(days=3), dt.time(12)).astimezone()
        manual = ["manual", "session-1", "old-call", past.isoformat()]
        with patch.object(m, "clock", return_value=past):
            m.native_update(self.cache, m.read(self.cache), "m365-native-claim", manual)
            old = m.native_update(self.cache, m.read(self.cache), "m365-native-claim",
                                  ["entry", "session-1"])
        self.assertEqual(self.native("cancel", "entry", *self.identity(old))["status"], "expired")
        current = self.native("claim")
        self.assertFalse(current["duplicate"])
        self.native("claim", "exit")
        self.assertNotIn(old["request_id"], self.ledger.read_text())
        self.assertNotIn("old-call", self.ledger.read_text())
        self.assertEqual(self.native("claim", manual[0], *manual[2:])["status"], "expired")
        self.assertNotEqual(self.cli("m365-native-claim", None, *manual[:-1]).returncode, 0)

    def test_native_requires_consent_and_ignored_receipt(self):
        prefs = location.file_path("wellness-preferences.json")
        prefs.write_text('{"calendar_enabled":"true"}')
        self.assertEqual(self.native("claim"), {"status": "disabled"})
        prefs.write_text('{"calendar_enabled":true}')
        ignore = self.vault / ".gitignore"
        ignore.write_text("_shared/calendar-cache.json*\n!_shared/calendar-cache.json.operations.tmp?*\n")
        self.assertNotEqual(self.cli("m365-native-claim", None, "entry", "session-1").returncode, 0)
        self.assertFalse(self.ledger.exists())
        self.assertFalse(self.cache.exists())

    def test_workiq_normalization_and_classification(self):
        for fields, expected in (({}, "busy"), ({"isCancelled": True}, "cancelled"),
                                 ({"responseStatus": {"response": "declined"}}, "declined"),
                                 ({"showAs": "oof"}, "oof"),
                                 ({"showAs": "workingElsewhere"}, "workingElsewhere"),
                                 ({"isCancelled": None}, "unknown"),
                                 ({"responseStatus": None}, "unknown"),
                                 ({"isAllDay": None}, "busy"), ({"isAllDay": True}, "busy")):
            with self.subTest(fields=fields):
                request = self.request()
                self.assertEqual(request["entity_url"], self.workiq_url(request))
                event = self.event()
                raw = dict(self.workiq_event(event), **fields)
                result = self.cli("m365-import-workiq", self.workiq_payload(request, [raw]))
                self.assertEqual(result.returncode, 0, result.stderr)
                data = json.loads(self.cache.read_text())
                normalized = data["last_valid_snapshot"]["events"][0]
                self.assertEqual(m.iso(normalized["start"]), m.iso(event["start"]))
                self.assertEqual(normalized["status"], expected)
                self.assertEqual(normalized["all_day"], raw["isAllDay"])
                self.assertEqual(data["provider"], "workiq-fetch")
                self.assertEqual(bool(self.cli("in-meeting").stdout),
                                 expected == "busy" and raw["isAllDay"] is False)

    def test_workiq_validated_page_chain(self):
        request = self.request()
        url = self.workiq_url(request)
        next_url = url + "&%24skiptoken=opaque%2Btoken"
        payload = self.workiq_payload(request, [])
        payload["pages"][0] = self.workiq_page(url, [], "https://graph.microsoft.com/v1.0" + next_url)
        result = self.cli("m365-fetch-next", payload)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), {"entity_url": next_url})
        self.assertEqual(json.loads(self.cache.read_text())["refresh_state"]["status"], "pending")
        payload["pages"].append(self.workiq_page(next_url, [
            self.workiq_event(self.event(start=8)), self.workiq_event(self.event(start=2))]))
        self.assertEqual(json.loads(self.cli("m365-fetch-next", payload).stdout), {"entity_url": None})
        self.assertEqual(self.cli("m365-import-workiq", payload).returncode, 0)
        events = json.loads(self.cache.read_text())["last_valid_snapshot"]["events"]
        self.assertLess(m.iso(events[0]["start"]), m.iso(events[1]["start"]))

    def test_workiq_failure_retention_and_legacy_provenance(self):
        self.publish([self.event()])
        before = json.loads(self.cache.read_text())["last_valid_snapshot"]
        for failure in ("unfinished", "cycle", "host", "window", "selection", "chain",
                        "limit", "status", "error", "zone", "collapsed", "extra-page", "bool"):
            with self.subTest(failure=failure):
                request = self.request()
                url = self.workiq_url(request)
                payload = self.workiq_payload(request, [self.workiq_event(self.event())])
                page = payload["pages"][0]
                body = page["response"]["results"][0]["data"]
                command = "m365-fetch-next"
                if failure in ("unfinished", "cycle", "host", "window", "selection", "chain"):
                    link = url + "&%24skiptoken=next"
                    if failure == "cycle":
                        link = url
                    elif failure == "host":
                        link = "https://example.com/v1.0" + link
                    elif failure == "window":
                        link = link.replace("startDateTime=", "otherStart=")
                    elif failure == "selection":
                        link = link.replace("subject", "attendees")
                    body["@odata.nextLink"] = link
                    if failure == "chain":
                        payload["pages"].append(self.workiq_page(url + "&%24skiptoken=wrong", []))
                    if failure == "unfinished":
                        command = "m365-import-workiq"
                elif failure == "limit":
                    payload["pages"] = [self.workiq_page(
                        url if index == 0 else url + "&%24skiptoken=" + str(index), [],
                        url + "&%24skiptoken=" + str(index + 1)) for index in range(50)]
                elif failure == "status":
                    page["response"]["results"][0]["statusCode"] = 403
                elif failure == "error":
                    body["error"] = {"code": "synthetic"}
                elif failure == "zone":
                    body["value"][0]["start"]["timeZone"] = "Unsupported synthetic zone"
                elif failure == "collapsed":
                    stamp = body["value"][0]["start"]["dateTime"].split(".")[0]
                    body["value"][0]["start"]["dateTime"] = stamp + ".0000001"
                    body["value"][0]["end"]["dateTime"] = stamp + ".0000002"
                elif failure == "extra-page":
                    payload["pages"].append(self.workiq_page(None, []))
                elif failure == "bool":
                    body["value"][0]["isAllDay"] = "false"
                result = self.cli(command, payload)
                self.assertNotEqual(result.returncode, 0)
                data = json.loads(self.cache.read_text())
                self.assertEqual(data["provider"], "workiq-ask")
                self.assertEqual(data["last_valid_snapshot"], before)
                self.assertEqual(data["refresh_state"]["status"], "failed")
                self.assertIn(data["refresh_state"]["reason"],
                              ("fetch-failed", "incomplete-fetch", "invalid-import"))
                self.unavailable()
        request = self.request()
        self.assertEqual(self.cli("m365-import-workiq", self.workiq_payload(request, [])).returncode, 0)
        self.assertEqual(json.loads(self.cache.read_text())["provider"], "workiq-fetch")
        self.publish([])
        self.assertEqual(json.loads(self.cache.read_text())["provider"], "workiq-ask")

    def transport(self, token):
        # Preflight the WHOLE token before substituting any MCP-derived data.
        if not (0 < len(token) <= 65536 and len(token) % 4 == 0 and re.fullmatch(
                r"(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?", token)):
            raise ValueError("invalid calendar transport")
        reference = (ROOT / "adapters/copilot-cli/references/calendar-m365.md").read_text()
        blocks = re.findall(r"```bash\n(.*?)```", reference, re.S)
        pipeline = next(textwrap.dedent(block) for block in blocks if "set -o pipefail" in block)
        self.assertEqual(pipeline.count("'VALIDATED_BASE64_TOKEN'"), 1)
        return subprocess.run(["bash", "-c", pipeline.replace(
            "'VALIDATED_BASE64_TOKEN'", "'" + token + "'")], capture_output=True, text=True)

    def test_documented_transport_roundtrip(self):
        request = self.request()
        event = self.event()
        event["title"] = f"Synthetic 'quote'\n| $(touch {self.home / 'sentinel'}) `exit 9`; ${{HOME}}"
        payload = self.workiq_payload(request, [self.workiq_event(event)])
        token = base64.b64encode(json.dumps(payload).encode("utf-8")).decode("ascii")
        result = self.transport(token)
        self.assertEqual(result.returncode, 0, result.stderr)
        snapshot = json.loads(self.cache.read_text())["last_valid_snapshot"]
        expected = dict(event, **{key: m.iso(event[key]).astimezone(dt.timezone.utc).isoformat()
                                 for key in ("start", "end")})
        self.assertEqual(snapshot["events"], [expected])
        self.assertEqual(json.loads(self.cache.read_text())["refresh_state"]["status"], "success")
        self.assertFalse((self.home / "sentinel").exists())
        self.assertNotIn(token, result.stdout + result.stderr)

    def test_documented_transport_failures(self):
        self.publish([self.event()])
        before = json.loads(self.cache.read_text())["last_valid_snapshot"]
        for raw in (b"not-json", b"\xff", b'{"events":[]}', b"x" * 49152):
            with self.subTest(raw_length=len(raw)):
                self.request()
                result = self.transport(base64.b64encode(raw).decode("ascii"))
                self.assertNotEqual(result.returncode, 0)
                data = json.loads(self.cache.read_text())
                self.assertEqual(data["last_valid_snapshot"], before)
                self.assertEqual(data["refresh_state"]["status"], "failed")
        for token in ("", "AAAA=", "AAAA\n", "AAAA'; exit 9", "A" * 65540):
            with self.subTest(token_length=len(token)):
                request = self.request()
                with self.assertRaises(ValueError):
                    self.transport(token)
                self.assertEqual(json.loads(self.cache.read_text())["refresh_state"]["status"], "pending")
                self.assertEqual(self.cli("m365-failed", None, request["request_id"]).returncode, 0)
                data = json.loads(self.cache.read_text())
                self.assertEqual(data["refresh_state"]["status"], "failed")
                self.assertEqual(data["last_valid_snapshot"], before)

    def unavailable(self):
        for command in ("in-meeting", "next-meeting"):
            result = self.cli(command)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")
            self.assertIn("unavailable", result.stderr)
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            self.assertFalse(hook.should_defer_for_meeting()[0])
        self.assertIn("failed", stderr.getvalue())

    def test_actual_hook_protocol(self):
        for start, command, fields in ((-2, "in-meeting", 2), (2, "next-meeting", 3)):
            with self.subTest(start=start):
                event = self.event(start=start)
                event["title"] = "Synthetic|\n\t\x00title"
                self.publish([event])
                result = self.cli(command)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(len(result.stdout.strip().split("|")), fields)
                self.assertRegex(result.stdout, r"^(?:\d\d:\d\d\|)?[^|\n]*\|\d+\n$")
                self.assertNotIn("\x00", result.stdout)
                self.assertEqual(len(result.stdout.splitlines()), 1)
                self.assertTrue(hook.should_defer_for_meeting()[0])

    def test_none_known(self):
        for updates in ({"status": None}, {"status": "unknown"}, {"all_day": True},
                        {"all_day": None}, dict(m.local_window(self.now)),
                        {"status": "free"}, {"status": "cancelled"}, {"status": "declined"}, None):
            with self.subTest(updates=updates):
                event = self.event()
                if updates:
                    event.update(updates)
                self.publish([event] if updates else [])
                self.assertEqual(self.cli("in-meeting").stdout, "")
                self.assertFalse(hook.should_defer_for_meeting()[0])
                status = json.loads(self.cli("m365-status").stdout)
                self.assertEqual(status["coverage"], "unverified")

    def test_refresh_failure_retains_snapshot(self):
        for failure in ("pending", "ask", "import", "expired"):
            with self.subTest(failure=failure):
                self.publish([self.event()])
                before = json.loads(self.cache.read_text())["last_valid_snapshot"]
                if failure == "expired":
                    data = json.loads(self.cache.read_text())
                    data["last_valid_snapshot"]["retrieved_at"] = (
                        self.now - dt.timedelta(days=1)).isoformat()
                    self.cache.write_text(json.dumps(data))
                else:
                    request = self.request()
                    if failure == "ask":
                        self.assertEqual(self.cli("m365-failed", None, request["request_id"]).returncode, 0)
                    elif failure == "import":
                        self.assertNotEqual(self.cli("m365-import", {"events": "bad"}).returncode, 0)
                    self.assertEqual(json.loads(self.cache.read_text())["last_valid_snapshot"], before)
                self.unavailable()
                status = json.loads(self.cli("m365-status").stdout)
                self.assertTrue(status["stale"])
                self.assertIsInstance(status["retrieval_age_seconds"], (int, float))

    def test_validation_and_late_requests(self):
        self.publish([self.event()])
        old = self.request()
        current = self.request()
        old["events"] = []
        self.assertNotEqual(self.cli("m365-import", old).returncode, 0)
        self.assertEqual(json.loads(self.cache.read_text())["refresh_state"]["request_id"], current["request_id"])
        for change in ({"events": [self.event(end=-3)]}, {"events": [{}]},
                       {"events": [self.event()] * 1001}, {"events": [], "window": {}},
                       {"events": [dict(self.event(), all_day="false")]},
                       {"events": [dict(self.event(), start="2026-12-08T12:00:00")]}):
            with self.subTest(change=list(change)):
                request = self.request()
                request.update(change)
                before = json.loads(self.cache.read_text())["last_valid_snapshot"]
                self.assertNotEqual(self.cli("m365-import", request).returncode, 0)
                self.assertEqual(json.loads(self.cache.read_text())["last_valid_snapshot"], before)

    def test_path_and_malformed_zero_write(self):
        self.publish([])
        good = self.cache.read_bytes()
        for bad in ("not-json", "x" * (1024 * 1024 + 1), '{"version":1}'):
            self.cache.write_text(bad)
            self.assertNotEqual(self.cli("m365-refresh-request").returncode, 0)
            self.assertEqual(self.cache.read_text(), bad)
        self.cache.write_bytes(good)
        for unsafe in ("unignored", "tracked", "symlink"):
            with self.subTest(unsafe=unsafe):
                if unsafe == "unignored":
                    (self.vault / ".gitignore").write_text("")
                elif unsafe == "tracked":
                    (self.vault / ".gitignore").write_text("_shared/calendar-cache.json*\n")
                    self.git("add", "-f", "_shared/calendar-cache.json")
                else:
                    self.git("rm", "--cached", "-f", "_shared/calendar-cache.json")
                    self.cache.unlink()
                    self.cache.symlink_to(self.home / "sentinel")
                self.assertNotEqual(self.cli("m365-refresh-request").returncode, 0)
                self.assertFalse((self.home / "sentinel").exists())
        self.assertEqual(list(self.shared.glob("calendar-cache.json.tmp*")), [])

    def test_bad_input_and_atomic_loss_prevention(self):
        for raw in ('not-json', '["bad"]', "x" * (1024 * 1024 + 1)):
            self.publish([self.event()])
            before = json.loads(self.cache.read_text())["last_valid_snapshot"]
            self.request()
            result = subprocess.run(["bash", str(SCRIPTS / "forge-calendar.sh"), "m365-import"],
                                    input=raw, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(json.loads(self.cache.read_text())["last_valid_snapshot"], before)
            self.unavailable()
        before = self.cache.read_bytes()
        with patch.object(m.os, "replace", side_effect=OSError("synthetic")):
            with self.assertRaises(OSError):
                m.write(self.cache, json.loads(before))
        self.assertEqual(self.cache.read_bytes(), before)
        self.assertEqual(list(self.shared.glob("calendar-cache.json.tmp*")), [])
        self.assertEqual(self.cli("reset").returncode, 0)
        self.assertFalse(self.cache.exists())
        self.assertTrue(location.file_path("wellness-preferences.json").exists())

    def test_clock_atomic_sort_and_halfopen(self):
        self.publish([self.event(start=8), self.event(start=2)])
        self.assertEqual(self.cache.stat().st_mode & 0o777, 0o600)
        with patch.object(m, "clock", return_value=self.now):
            data = json.loads(self.cache.read_text())
            self.assertIn("|2", m.meeting(data, "next-meeting", 30))
            data["last_valid_snapshot"]["events"] = [self.event(end=0)]
            self.assertEqual(m.meeting(data, "in-meeting", 30), "")
        with patch.dict(os.environ, TZ="Europe/Stockholm"):
            time.tzset()
            try:
                for day, hours in ((dt.datetime(2026, 3, 28, 12), 47),
                                   (dt.datetime(2026, 10, 24, 12), 49)):
                    window = m.local_window(day.astimezone())
                    self.assertEqual((m.iso(window["end"]) - m.iso(window["start"])).total_seconds()/3600, hours)
            finally:
                os.environ.pop("TZ", None)
                time.tzset()

    def test_negated_ignore_zero_writes(self):
        ignore = self.vault / ".gitignore"
        ignore.write_text("_shared/calendar-cache.json*\n!_shared/calendar-cache.json*\n")
        self.assertNotEqual(self.cli("m365-refresh-request").returncode, 0)
        self.assertEqual(list(self.shared.glob("calendar-cache.json*")), [])
        ignore.write_text("_shared/calendar-cache.json*\n")
        payload = self.publish([self.event()])
        payload.update(self.request())
        before = {p: p.read_bytes() for p in self.shared.glob("calendar-cache.json*")}
        ignore.write_text("_shared/calendar-cache.json*\n!_shared/calendar-cache.json*\n")
        self.assertNotEqual(self.cli("m365-import", payload).returncode, 0)
        self.assertEqual({p: p.read_bytes() for p in self.shared.glob("calendar-cache.json*")}, before)

    def test_actual_temporary_ignore_before_bytes(self):
        self.publish([self.event()])
        before = self.cache.read_bytes()
        unlink, sizes = Path.unlink, []
        def cleanup(path, **kwargs):
            sizes.append(path.stat().st_size if path.exists() else -1)
            return unlink(path, **kwargs)
        for rule in ("_shared/calendar-cache.json\n_shared/calendar-cache.json.lock\n"
                     "_shared/calendar-cache.json.tmp\n",
                     "_shared/calendar-cache.json*\n!_shared/calendar-cache.json.tmp?*\n"):
            with self.subTest(rule=rule):
                (self.vault / ".gitignore").write_text(rule)
                m.safe_path(self.vault)  # Literal .tmp is ignored; the random sibling is not.
                with patch.object(Path, "unlink", autospec=True, side_effect=cleanup):
                    with self.assertRaises(ValueError):
                        m.write(self.cache, json.loads(before))
                self.assertEqual(sizes[-1], 0)
                self.assertEqual(self.cache.read_bytes(), before)
                self.assertEqual(list(self.shared.glob("calendar-cache.json.tmp*")), [])

    def test_explicit_local_clock_and_retrieval_age(self):
        request = self.request()
        self.assertEqual(m.iso(request["local_now"]), m.iso(request["requested_at"]))
        self.assertIsNone(request["retrieval_age_seconds"])
        self.publish([self.event()])
        data = json.loads(self.cache.read_text())
        retrieved = self.now.replace(hour=11, minute=0, second=0, microsecond=0)
        data["last_valid_snapshot"]["retrieved_at"] = retrieved.isoformat()
        now = retrieved + dt.timedelta(hours=1)
        with patch.object(m, "clock", return_value=now):
            metadata = m.timing(data)
            self.assertFalse(m.stale(data))  # An hour of local age is not a short TTL.
        self.assertEqual(metadata["local_now"], now.isoformat())
        self.assertEqual(metadata["retrieval_age_seconds"], 3600)
        status = json.loads(self.cli("m365-status").stdout)
        self.assertGreaterEqual(status["retrieval_age_seconds"], 0)
        self.assertLess(abs((m.iso(status["local_now"]) - dt.datetime.now().astimezone()).total_seconds()), 10)


if __name__ == "__main__":
    unittest.main()
