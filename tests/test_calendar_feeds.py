import datetime as dt
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
import google_calendar as google
import calendar_feeds as feeds

NOW = dt.datetime(2026, 12, 4, tzinfo=dt.timezone.utc)
CHOICE = {"id": "feed:test", "title": "Work", "owner_email": "me@example.com"}
URL = "https://calendar.google.com/calendar/ical/me%40example.com/private-abcd1234/basic.ics"


def calendar(events, settings=""):
    return "BEGIN:VCALENDAR\r\nVERSION:2.0\r\n" + settings + "\r\n" + events + "\r\nEND:VCALENDAR\r\n"


def event(uid="meeting", start="20261205T100000Z", extra="", end="20261205T110000Z"):
    return ("BEGIN:VEVENT\r\nUID:" + uid + "\r\nSUMMARY:Planning\r\nDTSTART:" + start +
            "\r\nDTEND:" + end + "\r\n" + extra + "\r\nEND:VEVENT")


class FeedParserTests(unittest.TestCase):
    def test_google_secret_url_validation_does_not_accept_other_hosts_or_public_links(self):
        self.assertEqual(feeds.validate_url(URL), URL)
        self.assertEqual(feeds.validate_url(URL.replace("https://", "webcal://")), URL)
        for value in ("https://calendar.google.com.evil.test/calendar.ics", "http://calendar.google.com/calendar.ics",
                      URL + "#fragment", URL + "?redirect=https://evil.test", URL.replace("private-abcd1234", "public"),
                      URL.replace("calendar.google.com", "user:pass@calendar.google.com")):
            with self.assertRaises(google.GoogleError): feeds.validate_url(value)

    def test_guests_and_description_come_through_for_meeting_prep(self):
        extra = ("ATTENDEE;CN=Alex Ho;PARTSTAT=ACCEPTED:mailto:alex@nomello.com\r\n"
                 "ATTENDEE;CN=Me;PARTSTAT=ACCEPTED:mailto:me@example.com\r\n"
                 "ATTENDEE;CN=Declined;PARTSTAT=DECLINED:mailto:no@acme.com\r\n"
                 "ATTENDEE;CUTYPE=ROOM;CN=Room 1:mailto:room@resource.calendar.google.com\r\n"
                 "DESCRIPTION:Coffee chat about the internship\\nBring CV")
        found = feeds.parse_feed(calendar(event(extra=extra)), CHOICE, NOW)[0]
        self.assertEqual(found["attendees"], [{"name": "Alex Ho", "email": "alex@nomello.com"}])
        self.assertEqual(found["description"], "Coffee chat about the internship\nBring CV")

    def test_meetings_in_progress_stay_listed_until_they_end(self):
        live = calendar(event(uid="live", start="20261203T233000Z", end="20261204T003000Z"))
        self.assertEqual([e["title"] for e in feeds.parse_feed(live, CHOICE, NOW)], ["Planning"])
        weekly = calendar(event(uid="weekly", start="20261126T233000Z", end="20261127T003000Z", extra="RRULE:FREQ=WEEKLY"))
        self.assertEqual(feeds.parse_feed(weekly, CHOICE, NOW)[0]["start"], "2026-12-03T23:30:00+00:00")
        ended = calendar(event(uid="ended", start="20261203T220000Z", end="20261203T230000Z"))
        self.assertEqual(feeds.parse_feed(ended, CHOICE, NOW), [])

    def test_meeting_link_comes_from_conference_or_description_only(self):
        meet = feeds.parse_feed(calendar(event(extra="X-GOOGLE-CONFERENCE:https://meet.google.com/abc-defg-hij")), CHOICE, NOW)
        self.assertEqual(meet[0]["meeting_url"], "https://meet.google.com/abc-defg-hij")
        zoom = feeds.parse_feed(calendar(event(extra="DESCRIPTION:Agenda https://evil.test/x then https://acme.zoom.us/j/123?pwd=x\\nThanks")), CHOICE, NOW)
        self.assertEqual(zoom[0]["meeting_url"], "https://acme.zoom.us/j/123?pwd=x")
        self.assertIsNone(feeds.parse_feed(calendar(event(extra="LOCATION:https://meet.google.com.evil.test/x")), CHOICE, NOW)[0]["meeting_url"])
        self.assertIsNone(google.meeting_link("http://meet.google.com/insecure"))

    def test_timed_event_is_normalized_and_full_title_retained(self):
        source = calendar(event(extra="DESCRIPTION:" + "Agenda " * 600))
        result = feeds.parse_feed(source, CHOICE, NOW)
        self.assertEqual(len(result), 1)
        self.assertEqual(result[0]["start"], "2026-12-05T10:00:00+00:00")
        self.assertEqual(result[0]["calendar_id"], "feed:test")
        # Only what meeting prep needs is cached: guests' names and emails, and a capped description.
        self.assertEqual(set(result[0]), {"id", "title", "start", "end", "calendar_id", "calendar", "account",
                                          "meeting_url", "attendees", "description"})
        self.assertLessEqual(len(result[0]["description"]), 2000)

    def test_recurrence_exclusions_moved_and_cancelled_occurrences(self):
        master = event(extra="RRULE:FREQ=DAILY;COUNT=3\r\nEXDATE:20261206T100000Z")
        moved = event(start="20261207T120000Z", end="20261207T130000Z", extra="RECURRENCE-ID:20261207T100000Z")
        canceled = "BEGIN:VEVENT\r\nUID:meeting\r\nRECURRENCE-ID:20261205T100000Z\r\nSTATUS:CANCELLED\r\nEND:VEVENT"
        result = feeds.parse_feed(calendar(master + "\r\n" + moved + "\r\n" + canceled), CHOICE, NOW)
        self.assertEqual([item["start"] for item in result], ["2026-12-07T12:00:00+00:00"])

    def test_melbourne_daylight_saving_transition_preserves_local_meeting_time(self):
        source = calendar("BEGIN:VEVENT\r\nUID:dst\r\nSUMMARY:Standup\r\n"
            "DTSTART;TZID=Australia/Melbourne:20260404T090000\r\nDTEND;TZID=Australia/Melbourne:20260404T093000\r\n"
            "RRULE:FREQ=DAILY;COUNT=3\r\nEND:VEVENT", "X-WR-TIMEZONE:Australia/Melbourne")
        result = feeds.parse_feed(source, CHOICE, dt.datetime(2026, 4, 3, tzinfo=dt.timezone.utc))
        self.assertEqual([item["start"] for item in result], ["2026-04-03T22:00:00+00:00", "2026-04-04T23:00:00+00:00", "2026-04-05T23:00:00+00:00"])

    def test_embedded_timezone_definitions_are_respected(self):
        zone = ("BEGIN:VTIMEZONE\r\nTZID:Custom/Adelaide\r\nBEGIN:STANDARD\r\nDTSTART:19700101T000000\r\n"
                "TZOFFSETFROM:+0930\r\nTZOFFSETTO:+0930\r\nTZNAME:ACST\r\nEND:STANDARD\r\nEND:VTIMEZONE\r\n")
        data = "BEGIN:VEVENT\r\nUID:custom\r\nDTSTART;TZID=Custom/Adelaide:20261205T100000\r\nDURATION:PT30M\r\nSUMMARY:Local\r\nEND:VEVENT"
        result = feeds.parse_feed(calendar(zone + data), CHOICE, NOW)
        self.assertEqual(result[0]["start"], "2026-12-05T00:30:00+00:00")
        self.assertEqual(result[0]["end"], "2026-12-05T01:00:00+00:00")

    def test_all_day_past_declined_and_cancelled_events_are_skipped(self):
        rows = [event(uid="past", start="20261105T100000Z", end="20261105T110000Z"),
                event(uid="canceled", extra="STATUS:CANCELLED"),
                event(uid="declined", extra="ATTENDEE;PARTSTAT=DECLINED:MAILTO:me@example.com"),
                "BEGIN:VEVENT\r\nUID:all-day\r\nDTSTART;VALUE=DATE:20261205\r\nDTEND;VALUE=DATE:20261206\r\nEND:VEVENT"]
        self.assertEqual(feeds.parse_feed(calendar("\r\n".join(rows)), CHOICE, NOW), [])

    def test_folded_text_escaping_and_nested_alarms(self):
        source = calendar(event(extra="BEGIN:VALARM\r\nSUMMARY:Do not replace the meeting title\r\nEND:VALARM"))
        source = source.replace("SUMMARY:Planning", "SUMMARY:A long\r\n  title\\, with\\; punctuation\\nSecond line")
        result = feeds.parse_feed(source, CHOICE, NOW)
        self.assertEqual(result[0]["title"], "A long title, with; punctuation\nSecond line")

    def test_rdate_and_revision_sequence(self):
        older = event(extra="SEQUENCE:0")
        latest = event(extra="SEQUENCE:2\r\nRDATE:20261206T100000Z\r\nEXDATE:20261205T100000Z")
        result = feeds.parse_feed(calendar(older + "\r\n" + latest), CHOICE, NOW)
        self.assertEqual([item["start"] for item in result], ["2026-12-06T10:00:00+00:00"])

    def test_calendar_copies_share_occurrence_identity(self):
        one = feeds.parse_feed(calendar(event()), CHOICE, NOW)[0]
        two = feeds.parse_feed(calendar(event()), {**CHOICE, "id": "other"}, NOW)[0]
        self.assertEqual(one["id"], two["id"])

    def test_unsupported_recurrence_fails_explicitly(self):
        source = calendar(event(extra="RRULE:FREQ=SECONDLY;COUNT=10"))
        with self.assertRaises(google.GoogleError): feeds.parse_feed(source, CHOICE, NOW)
        with self.assertRaises(google.GoogleError): feeds.parse_feed("<html>Login required</html>", CHOICE, NOW)


class FakeVault:
    def __init__(self): self.value = {}
    def read(self): return dict(self.value)
    def write(self, value): self.value = dict(value)


class FeedConnectionTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.config = {"GOOGLE_STATE_DIR": self.folder.name}
        self.http = Mock(return_value=calendar(event()))
        self.google = google.GoogleCalendar(self.config, self.http)
        self.feeds = feeds.CalendarFeeds(self.google)
        self.feeds.vault = FakeVault()

    def tearDown(self): self.folder.cleanup()

    def test_feed_connects_without_oauth_and_secret_only_goes_into_keychain(self):
        self.assertFalse(self.google.status()["configured"])
        added = self.feeds.add("Work", URL)
        self.assertEqual(self.feeds.vault.value[added["id"]]["url"], URL)
        self.assertNotIn("private-abcd1234", self.feeds.metadata.read_text())
        self.assertNotIn("private-abcd1234", json.dumps(added))
        self.assertEqual(self.feeds.status()[0]["name"], "Work")
        self.assertEqual(self.http.call_args.args[1], URL)
        self.assertTrue(self.http.call_args.kwargs["raw"])

    def test_duplicate_link_updates_name_and_removal_clears_secret_and_cache(self):
        one = self.feeds.add("Work", URL)
        two = self.feeds.add("Renamed work", URL)
        self.assertEqual(one["id"], two["id"])
        self.assertEqual(len(self.feeds.status()), 1)
        self.feeds.remove(one["id"])
        self.assertEqual(self.feeds.status(), [])
        self.assertEqual(self.feeds.vault.value, {})
        self.assertEqual(json.loads(self.feeds.cache.read_text()), [])

    def test_offline_mode_and_invalid_urls_never_make_requests(self):
        self.config["OFFLINE"] = "true"
        with self.assertRaises(google.GoogleError): self.feeds.add("Work", URL)
        with self.assertRaises(google.GoogleError): self.feeds.add("Work", "https://evil.test/calendar.ics")
        self.http.assert_not_called()

    def test_error_messages_never_expose_the_secret_address(self):
        self.http.side_effect = RuntimeError("Cannot fetch " + URL)
        with self.assertRaises(google.GoogleError) as raised: self.feeds.add("Work", URL)
        self.assertNotIn(URL, str(raised.exception))
        self.assertNotIn("private-abcd1234", str(raised.exception))

    def test_offline_refresh_never_opens_the_vault(self):
        added = self.feeds.add("Work", URL)
        self.config["OFFLINE"] = "true"
        self.http.reset_mock()
        with patch.object(self.feeds.vault, "read") as read:
            result = self.feeds.refresh([added["id"]])
            read.assert_not_called()
        self.http.assert_not_called()
        self.assertEqual(result["calendars"][0]["title"], "Work")
        self.assertTrue(result["errors"])


if __name__ == "__main__": unittest.main()
