"""Read Google's private iCalendar feeds without an OAuth client. URLs live in Keychain."""
from __future__ import annotations

import datetime as dt
import hashlib
import io
from pathlib import Path
import re
import sys
import urllib.parse

sys.path.insert(0, str(Path(__file__).resolve().parent / "vendor"))
from dateutil import rrule, tz
from google_calendar import GoogleError, TokenVault, meeting_link, plain_description, write_private, truth


def validate_url(value):
    value = value.strip()
    if value.startswith("webcal://"):
        value = "https://" + value[9:]
    try:
        url = urllib.parse.urlsplit(value)
        valid = (url.scheme == "https" and url.hostname == "calendar.google.com" and
                 url.port in (None, 443) and not url.username and not url.password and not url.query and not url.fragment and
                 re.fullmatch(r"/calendar/ical/[^/]+/private-[A-Za-z0-9]+/basic\.ics", url.path))
    except ValueError:
        valid = False
    if not valid:
        raise GoogleError("Paste Google Calendar’s Secret address in iCal format. Find it under Settings → your calendar → Integrate calendar.")
    return value


def text(value):
    return re.sub(r"\\([nN,;\\])", lambda match: "\n" if match[1].lower() == "n" else match[1], value)


def property_line(line):
    # RFC 5545 parameters may quote colons and semicolons.
    quoted, split = False, None
    for index, char in enumerate(line):
        if char == '"': quoted = not quoted
        if char == ":" and not quoted:
            split = index
            break
    if split is None:
        return None
    head, value = line[:split], line[split + 1:]
    pieces = re.split(r';(?=(?:[^"]*"[^"]*")*[^"]*$)', head)
    params = {}
    for piece in pieces[1:]:
        key, sep, setting = piece.partition("=")
        if sep: params[key.upper()] = setting.strip('"')
    return pieces[0].split(".")[-1].upper(), params, value


def components(source):
    source = re.sub(r"\r?\n[ \t]", "", source.lstrip("\ufeff"))
    if "BEGIN:VCALENDAR" not in source or "END:VCALENDAR" not in source:
        raise GoogleError("Google did not return a calendar feed. Check the secret iCal link.")
    stack, events, current, settings = [], [], None, {}
    for line in source.splitlines():
        parsed = property_line(line)
        if not parsed: continue
        key, params, value = parsed
        if key == "BEGIN":
            stack.append(value.upper())
            if value.upper() == "VEVENT": current = {}
        elif key == "END":
            if value.upper() == "VEVENT" and current is not None:
                events.append(current)
                current = None
            if stack: stack.pop()
        elif stack == ["VCALENDAR"]:
            settings[key] = text(value)
        elif stack and stack[-1] == "VEVENT" and current is not None:
            current.setdefault(key, []).append((params, value))
    return events, settings, source


def parse_feed(source, calendar, now=None):
    now = now or dt.datetime.now(dt.timezone.utc)
    horizon = now + dt.timedelta(days=7)
    events, settings, unfolded = components(source)
    embedded = {}
    if "BEGIN:VTIMEZONE" in unfolded:
        try:
            definitions = tz.tzical(io.StringIO(unfolded))
            embedded = {key: definitions.get(key) for key in definitions.keys()}
        except (ValueError, TypeError):
            # Known IANA TZIDs remain usable even when a provider's VTIMEZONE is malformed.
            pass
    default_zone = tz.gettz(settings.get("X-WR-TIMEZONE", "")) or tz.tzlocal()

    def date_value(prop):
        params, value = prop
        if params.get("VALUE") == "DATE" or re.fullmatch(r"\d{8}", value):
            return dt.datetime.strptime(value, "%Y%m%d").date()
        is_utc = value.endswith("Z")
        value = value.rstrip("Z")
        try:
            parsed = dt.datetime.strptime(value, "%Y%m%dT%H%M%S")
        except ValueError:
            parsed = dt.datetime.strptime(value, "%Y%m%dT%H%M")
        zone_id = params.get("TZID")
        zone = dt.timezone.utc if is_utc else (embedded.get(zone_id) or tz.gettz(zone_id) if zone_id else default_zone)
        if zone is None:
            raise GoogleError("A calendar event uses an unknown time zone. Use Google sign-in for this calendar.")
        return parsed.replace(tzinfo=zone)

    def value(event, key, default=""):
        return event.get(key, [({}, default)])[0][1]

    def duration(event, start):
        if event.get("DTEND"):
            end = date_value(event["DTEND"][0])
            return end - start
        raw = value(event, "DURATION")
        if raw:
            match = re.fullmatch(r"P(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?", raw)
            if not match: raise GoogleError("A calendar event has an unsupported duration.")
            weeks, days, hours, minutes, seconds = (int(x or 0) for x in match.groups())
            return dt.timedelta(weeks=weeks, days=days, hours=hours, minutes=minutes, seconds=seconds)
        return dt.timedelta(minutes=30)

    def canceled(event):
        if value(event, "STATUS").upper() == "CANCELLED": return True
        owner = calendar.get("owner_email", "").casefold()
        return bool(owner) and any(params.get("PARTSTAT", "").upper() == "DECLINED" and
            re.sub(r"^mailto:", "", attendee, flags=re.IGNORECASE).casefold() == owner for params, attendee in event.get("ATTENDEE", []))

    # Google supplies master VEVENTs and recurrence exceptions. Resolve revisions before expansion.
    masters, exceptions = {}, {}
    def rank(event):
        return int(value(event, "SEQUENCE", "0") or 0), value(event, "DTSTAMP")
    for event in events:
        uid = text(value(event, "UID"))
        if not uid: continue
        if not event.get("DTSTART"):
            if event.get("RECURRENCE-ID"):
                event["DTSTART"] = event["RECURRENCE-ID"]
            elif canceled(event):
                if uid not in masters or rank(event) >= rank(masters[uid]): masters[uid] = event
                continue
            else: continue
        start = date_value(event["DTSTART"][0])
        if not isinstance(start, dt.datetime): continue  # all-day events
        if event.get("RECURRENCE-ID"):
            recurrence = event["RECURRENCE-ID"][0]
            if recurrence[0].get("RANGE"):
                raise GoogleError("This feed contains a recurring-event range change. Use Google sign-in for complete reminders from this calendar.")
            original = date_value(recurrence)
            if not isinstance(original, dt.datetime): continue
            key = (uid, int(original.timestamp()))
            if key not in exceptions or rank(event) >= rank(exceptions[key]): exceptions[key] = event
        elif uid not in masters or rank(event) >= rank(masters[uid]):
            masters[uid] = event

    result = []
    def append(uid, event, start, end):
        if not (end > now and start < horizon) or canceled(event): return  # keep meetings in progress
        signature = uid + ":" + str(int(start.timestamp()))
        result.append({"id": hashlib.sha256(signature.encode()).hexdigest(), "title": text(value(event, "SUMMARY", "Upcoming meeting")),
            "start": start.astimezone(dt.timezone.utc).isoformat(timespec="seconds"),
            "end": end.astimezone(dt.timezone.utc).isoformat(timespec="seconds"),
            "calendar_id": calendar["id"], "calendar": calendar["title"], "account": "Calendar links",
            "meeting_url": meeting_link(value(event, "X-GOOGLE-CONFERENCE"), value(event, "URL"), text(value(event, "LOCATION")),
                                        text(value(event, "DESCRIPTION"))),
            "attendees": attendees(event), "description": plain_description(text(value(event, "DESCRIPTION")))})

    def attendees(event):
        owner = calendar.get("owner_email", "").casefold()
        people = []
        for params, address in event.get("ATTENDEE", []):
            email = re.sub(r"^mailto:", "", address, flags=re.IGNORECASE).strip()
            if email.casefold() == owner or params.get("PARTSTAT", "").upper() == "DECLINED" or params.get("CUTYPE", "").upper() in ("RESOURCE", "ROOM"):
                continue
            people.append({"name": text(params.get("CN", "")).strip('"'), "email": email})
        return people[:40]

    for uid, event in masters.items():
        if canceled(event): continue
        start = date_value(event["DTSTART"][0])
        length = duration(event, start)
        rule_set = rrule.rruleset()
        if event.get("RRULE"):
            for _, rule in event["RRULE"]:
                # Minute/second recurrences are not meeting schedules and may expand without useful bounds.
                if re.search(r"(?:^|;)FREQ=(?:SECONDLY|MINUTELY)(?:;|$)", rule):
                    raise GoogleError("This calendar has very frequent recurring events. Use Google sign-in for this calendar.")
                rule_set.rrule(rrule.rrulestr(rule, dtstart=start))
        else: rule_set.rdate(start)
        for params, dates in event.get("RDATE", []):
            for date in dates.split(","):
                if "/" in date: raise GoogleError("This feed uses period-based recurrence dates. Use Google sign-in for this calendar.")
                parsed = date_value((params, date))
                if isinstance(parsed, dt.datetime): rule_set.rdate(parsed)
        for params, dates in event.get("EXDATE", []):
            for date in dates.split(","):
                parsed = date_value((params, date))
                if isinstance(parsed, dt.datetime): rule_set.exdate(parsed)
        for occurrence in rule_set.between(now - length, horizon, inc=True):
            if (uid, int(occurrence.timestamp())) in exceptions: continue
            append(uid, event, occurrence, occurrence + length)
            if len(result) > 20000: raise GoogleError("This calendar has too many occurrences to process as a feed.")
    for (uid, _), event in exceptions.items():
        start = date_value(event["DTSTART"][0])
        append(uid, event, start, start + duration(event, start))
    return sorted(result, key=lambda item: item["start"])


class CalendarFeeds:
    def __init__(self, google):
        self.google = google
        self.config = google.config
        self.metadata = google.support / "calendar-links.json"
        self.cache = google.support / "calendar-links-cache.json"
        self.vault = TokenVault(self.config, namespace="feeds")

    def status(self):
        return [{"id": item["id"], "name": item["name"]} for item in self.google.read_json(self.metadata, [])]

    # One colour per calendar link, in the order they were added, so meetings show which calendar they're from.
    PALETTE = ("#f59e38", "#5b8def", "#a56be0", "#e0607e", "#2fa39a", "#c9a227")

    def choices(self):
        return [{"id": item["id"], "title": item["name"], "account": "Calendar links",
                 "color_hex": self.PALETTE[index % len(self.PALETTE)]}
                for index, item in enumerate(self.google.read_json(self.metadata, []))]

    def download(self, url, choice):
        validate_url(url)
        if truth(self.config.get("OFFLINE")): raise GoogleError("Turn off strict offline mode once to connect this calendar link.")
        try:
            content = self.google.request(self.config, url, None, method="GET", raw=True, timeout=45, max_bytes=64 * 1024 * 1024)
            return parse_feed(content, choice)
        except GoogleError: raise
        except Exception as exc:
            # Never include a secret URL, feed body, or urllib exception in a visible error.
            raise GoogleError("Could not read this Google calendar link. Check that you copied its Secret address in iCal format, then retry.") from exc

    def add(self, name, url):
        name = str(name).strip()
        if not name: raise GoogleError("Give this calendar a name, such as Work or Personal.")
        url = validate_url(str(url))
        key = "feed:" + hashlib.sha256(url.encode()).hexdigest()[:32]
        owner = urllib.parse.unquote(urllib.parse.urlsplit(url).path.split("/")[3])
        owner = owner if "@" in owner and not owner.endswith("group.calendar.google.com") else ""
        choice = {"id": key, "title": name, "owner_email": owner}
        events = self.download(url, choice)  # Verify before storing an unusable connection.
        with self.google.lock():
            secrets = self.vault.read()
            secrets[key] = {"url": url}
            self.vault.write(secrets)
            items = [item for item in self.google.read_json(self.metadata, []) if item["id"] != key]
            items.append({"id": key, "name": name[:160], "owner_email": owner})
            write_private(self.metadata, items)
            cached = self.google.read_json(self.cache, [])
            write_private(self.cache, [event for event in cached if event.get("calendar_id") != key] + events)
        return {"id": key, "feeds": self.status()}

    def remove(self, key):
        with self.google.lock():
            secrets = self.vault.read()
            secrets.pop(key, None)
            self.vault.write(secrets)
            write_private(self.metadata, [item for item in self.google.read_json(self.metadata, []) if item["id"] != key])
            write_private(self.cache, [event for event in self.google.read_json(self.cache, []) if event.get("calendar_id") != key])
        return {"feeds": self.status()}

    def refresh(self, selected):
        choices = self.choices()
        previous = self.google.read_json(self.cache, [])
        if truth(self.config.get("OFFLINE")):
            return {"calendars": choices, "events": [event for event in previous if event.get("calendar_id") in selected],
                    "errors": ["Offline mode: calendar links use cached events."] if choices else []}
        errors, events = [], []
        if not choices: return {"calendars": [], "events": [], "errors": []}
        with self.google.lock():
            credentials = self.vault.read()
        metadata = {item["id"]: item for item in self.google.read_json(self.metadata, [])}
        for choice in choices:
            if choice["id"] not in selected: continue
            try:
                url = credentials[choice["id"]]["url"]
                events.extend(self.download(url, {**choice, "owner_email": metadata[choice["id"]].get("owner_email", "")}))
            except Exception:
                errors.append("Could not refresh " + choice["title"] + ". Cached reminders may be stale.")
                events.extend(event for event in previous if event.get("calendar_id") == choice["id"])
        with self.google.lock():
            current = self.google.read_json(self.cache, [])
            active = {item["id"] for item in self.status()}
            events = [event for event in events if event.get("calendar_id") in active]
            write_private(self.cache, [event for event in current if event.get("calendar_id") not in selected and event.get("calendar_id") in active] + events)
        return {"calendars": choices, "events": events, "errors": errors}
