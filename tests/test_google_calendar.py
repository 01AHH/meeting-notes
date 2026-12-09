import copy
import datetime as dt
import hashlib
import base64
import json
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest.mock import patch, Mock
import urllib.parse

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
import google_calendar as google


CLIENT = "test-client.apps.googleusercontent.com"


class FakeVault:
    def __init__(self, accounts):
        self.accounts = copy.deepcopy(accounts)
    def read(self):
        return copy.deepcopy(self.accounts)
    def write(self, value):
        self.accounts = copy.deepcopy(value)


class GoogleCalendarTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.config = {"GOOGLE_STATE_DIR": self.folder.name, "GOOGLE_CLIENT_ID": CLIENT,
                       "GOOGLE_CLIENT_SECRET": "desktop-client-secret"}
        self.http = Mock()
        self.client = google.GoogleCalendar(self.config, self.http)
        self.now = dt.datetime.now(dt.timezone.utc)
        self.accounts = {key: {"id": key, "email": key + "@example.com", "client_id": CLIENT,
            "access_token": "access-" + key, "refresh_token": "private-refresh-" + key,
            "expires_at": time.time() + 3600} for key in ("work", "personal")}
        self.client.vault = FakeVault(self.accounts)
        self.client.save_metadata(self.accounts)

    def tearDown(self):
        self.folder.cleanup()

    def event(self, uid="shared-event", minutes=10, **updates):
        start = self.now + dt.timedelta(minutes=minutes)
        result = {"id": "google-id", "iCalUID": uid, "summary": "Planning",
                  "start": {"dateTime": start.isoformat()},
                  "end": {"dateTime": (start + dt.timedelta(hours=1)).isoformat()}}
        result.update(updates)
        return result

    def test_pkce_and_callback_validation(self):
        verifier, challenge = google.pkce()
        self.assertTrue(43 <= len(verifier) <= 128)
        self.assertEqual(challenge, base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("="))
        self.assertEqual(google.validate_callback("/oauth2callback?code=valid&state=random", "random"), "valid")
        for path in ("/oauth2callback?code=valid&state=wrong", "/wrong?code=valid&state=random",
                     "/oauth2callback?error=access_denied&state=random"):
            with self.assertRaises(google.GoogleError):
                google.validate_callback(path, "random")

    def test_missing_oauth_client_stops_before_browser_or_listener(self):
        client = google.GoogleCalendar({"GOOGLE_STATE_DIR": self.folder.name}, self.http)
        with patch.object(google, "HTTPServer") as server, patch.object(google.subprocess, "run") as browser:
            with self.assertRaisesRegex(google.GoogleError, "not configured"):
                client.connect()
            server.assert_not_called()
            browser.assert_not_called()
        self.http.assert_not_called()

    def test_status_never_returns_tokens_or_opens_keychain(self):
        with patch.object(self.client.vault, "read") as read:
            result = self.client.status()
            read.assert_not_called()
        self.http.assert_not_called()
        self.assertEqual(len(result["accounts"]), 2)
        self.assertNotIn("private-refresh", json.dumps(result))
        self.assertNotIn("access_token", self.client.metadata.read_text())

    def test_import_requires_desktop_client_and_keeps_credentials_private(self):
        source = Path(self.folder.name) / "download.json"
        source.write_text(json.dumps({"installed": {"client_id": CLIENT, "client_secret": "secret"}}))
        result = self.client.import_credentials(str(source))
        target = Path(result["credentials_path"])
        self.assertEqual(target.stat().st_mode & 0o777, 0o600)
        source.write_text(json.dumps({"web": {"client_id": CLIENT}}))
        with self.assertRaises(google.GoogleError):
            self.client.import_credentials(str(source))

    def test_event_filters_dates_and_stable_recurring_ids(self):
        calendar = {"id": "work:primary", "title": "Work", "account": "work@example.com"}
        rows = [self.event(), self.event(uid="next-occurrence", minutes=30), self.event(status="cancelled"),
                self.event(start={"date": "2026-12-05"}), self.event(minutes=-61),
                self.event(attendees=[{"self": True, "responseStatus": "declined"}])]
        result = self.client.normalize(rows, calendar, self.now)
        self.assertEqual(len(result), 2)
        self.assertNotEqual(result[0]["id"], result[1]["id"])
        changed_calendar = {**calendar, "id": "personal:primary", "account": "personal@example.com"}
        duplicate = self.client.normalize([rows[0]], changed_calendar, self.now)[0]
        self.assertEqual(result[0]["id"], duplicate["id"])
        self.assertIsNotNone(google.parse_date(result[0]["start"]))
        # Guests are kept as name and email only (for meeting prep), never response details or yourself.
        guests = self.client.normalize([self.event(attendees=[{"self": True, "email": "work@example.com"},
            {"email": "alex@nomello.com", "displayName": "Alex Ho", "responseStatus": "accepted", "comment": "private"},
            {"email": "room@resource.calendar.google.com", "resource": True}])], calendar, self.now)[0]
        self.assertEqual(guests["attendees"], [{"name": "Alex Ho", "email": "alex@nomello.com"}])
        live = self.client.normalize([self.event(uid="live", minutes=-20)], calendar, self.now)
        self.assertEqual(len(live), 1, "A meeting in progress stays listed so it can still be joined")

    def test_pagination_continues_after_empty_page(self):
        self.http.side_effect = [{"items": [], "nextPageToken": "second"}, {"items": [{"id": "calendar"}]}]
        result = self.client.pages("token", "users/me/calendarList", {"maxResults": 250})
        self.assertEqual(result, [{"id": "calendar"}])
        self.assertIn("pageToken=second", self.http.call_args_list[1].args[1])

    def test_multiple_accounts_select_calendars_and_deduplicate_shared_meeting(self):
        def request(config, url, body=None, headers=None, method="POST", **kwargs):
            self.assertEqual(method, "GET")
            if "calendarList" in url:
                return {"items": [{"id": "primary", "summary": "Primary", "backgroundColor": "#4285f4"},
                                  {"id": "unused", "summary": "Not selected"}]}
            self.assertIn("/calendars/primary/events?", url)
            return {"items": [self.event()]}
        self.http.side_effect = request
        result = self.client.refresh(["work:primary", "personal:primary"])
        self.assertEqual(len(result["accounts"]), 2)
        self.assertEqual(len(result["calendars"]), 4)
        self.assertEqual(len(result["events"]), 1)
        self.assertFalse(result["stale"])
        cache = self.client.cache_path.read_text()
        self.assertNotIn("access_token", cache)
        self.assertNotIn("private-refresh", cache)

    def test_refresh_tokens_use_keychain_not_cache_or_process_arguments(self):
        account = self.accounts["work"]
        account["expires_at"] = 0
        self.http.return_value = {"access_token": "new-access", "expires_in": 3600}
        result = self.client.access_token(self.accounts, account)
        self.assertEqual(result, "new-access")
        self.assertEqual(self.client.vault.accounts["work"]["access_token"], "new-access")
        sent = self.http.call_args
        self.assertEqual(sent.args[1], "https://oauth2.googleapis.com/token")
        fields = urllib.parse.parse_qs(sent.args[2].decode())
        self.assertEqual(fields["refresh_token"], ["private-refresh-work"])
        self.assertNotIn("new-access", self.client.metadata.read_text())

    def test_offline_mode_uses_only_selected_cache_without_requests_or_keychain(self):
        google.write_private(self.client.cache_path, {"calendars": [], "events": [
            {"id": "a", "calendar_id": "work:primary"}, {"id": "b", "calendar_id": "personal:primary"}]})
        self.client.config["OFFLINE"] = "true"
        with patch.object(self.client.vault, "read") as read:
            result = self.client.refresh(["work:primary"])
            read.assert_not_called()
        self.http.assert_not_called()
        self.assertEqual([e["id"] for e in result["events"]], ["a"])
        self.assertTrue(result["stale"])
        with self.assertRaises(google.GoogleError):
            self.client.connect()

    def test_disconnect_removes_only_one_account_and_its_cached_events(self):
        google.write_private(self.client.cache_path, {"calendars": [
            {"account": "work@example.com"}, {"account": "personal@example.com"}], "events": [
            {"account": "work@example.com"}, {"account": "personal@example.com"}]})
        result = self.client.disconnect("work")
        self.assertEqual([x["id"] for x in result["accounts"]], ["personal"])
        self.assertNotIn("work", self.client.vault.accounts)
        self.assertNotIn("work@example.com", self.client.cache_path.read_text())
        self.http.assert_not_called()

    def test_account_failure_retains_cache_and_is_marked_stale(self):
        event = self.client.normalize([self.event()], {"id": "work:primary", "title": "Work", "account": "work@example.com"}, self.now)[0]
        google.write_private(self.client.cache_path, {"calendars": [{"id": "work:primary", "account": "work@example.com"}], "events": [event]})
        self.http.side_effect = google.GoogleError("Unavailable")
        result = self.client.refresh(["work:primary"])
        self.assertTrue(result["stale"])
        self.assertEqual(result["events"], [event])
        self.assertTrue(result["errors"])

    def test_keychain_bridge_passes_secrets_via_stdin_only(self):
        helper = Path(self.folder.name) / "helper"
        helper.touch()
        vault = google.TokenVault({"GOOGLE_TOKEN_HELPER": str(helper)})
        completed = Mock(stdout=b'{"ok":true}')
        with patch.object(google.subprocess, "run", return_value=completed) as run:
            vault.write({"refresh_token": "secret"})
        self.assertEqual(run.call_args.args[0], [str(helper)])
        self.assertIn(b"secret", run.call_args.kwargs["input"])


if __name__ == "__main__":
    unittest.main()
