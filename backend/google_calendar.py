"""Direct Google Calendar OAuth and read-only API access; no EventKit dependency."""
from __future__ import annotations

import base64
import contextlib
import datetime as dt
import fcntl
import hashlib
import hmac
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
import re
from pathlib import Path
import secrets
import subprocess
import tempfile
import time
import urllib.parse


class GoogleError(Exception):
    pass


SCOPES = "openid email https://www.googleapis.com/auth/calendar.readonly"
SUPPORT = Path.home() / "Library/Application Support/MeetingNotes"


def plain_description(value):
    """An invite's description as plain text: Google sends HTML. Kept short; it is context for meeting prep."""
    import html
    text = re.sub(r"<br\s*/?>|</p>|</li>", "\n", str(value or ""), flags=re.IGNORECASE)
    text = html.unescape(re.sub(r"<[^>]+>", " ", text))
    text = re.sub(r"[ \t]+", " ", text)
    return re.sub(r"\n\s*\n+", "\n\n", text).strip()[:2000]


def truth(value):
    return str(value).lower() in ("true", "yes", "1")


def write_private(path, value):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, name = tempfile.mkstemp(dir=path.parent, prefix=".google-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(value, handle, ensure_ascii=False)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)


MEETING_HOSTS = ("meet.google.com", "zoom.us", "teams.microsoft.com", "teams.live.com", "webex.com", "whereby.com", "around.co")
MEETING_LINK = re.compile(r"https://[^\s<>\"'\\]+")


def meeting_link(*sources):
    """First https video-call link (Meet, Zoom, Teams, ...) in the given text, else None."""
    for source in sources:
        for match in MEETING_LINK.finditer(str(source or "")):
            url = match.group(0).rstrip(").,;>")
            host = (urllib.parse.urlsplit(url).hostname or "").casefold()
            if any(host == h or host.endswith("." + h) for h in MEETING_HOSTS):
                return url
    return None


def parse_date(value):
    try:
        result = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
        return result if result.tzinfo else None
    except (ValueError, AttributeError):
        return None


def pkce():
    verifier = secrets.token_urlsafe(64)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")
    return verifier, challenge


def validate_callback(path, expected_state):
    parsed = urllib.parse.urlparse(path)
    values = urllib.parse.parse_qs(parsed.query)
    if parsed.path != "/oauth2callback" or not hmac.compare_digest(values.get("state", [""])[0], expected_state):
        raise GoogleError("Google sign-in callback failed state validation.")
    if values.get("error"):
        raise GoogleError("Google sign-in was canceled or denied. No account was connected.")
    code = values.get("code", [""])[0]
    if not code:
        raise GoogleError("Google sign-in returned no authorization code.")
    return code


class TokenVault:
    def __init__(self, config, namespace="google"):
        self.namespace = namespace
        script = Path(__file__).resolve()
        bundled = script.parents[2] / "MacOS/MeetingNotesTokenStore"
        source = script.parent.parent / "dist/Meeting Notes.app/Contents/MacOS/MeetingNotesTokenStore"
        self.helper = Path(config.get("GOOGLE_TOKEN_HELPER") or (bundled if bundled.exists() else source))

    def call(self, command, value=None):
        if not self.helper.is_file():
            raise GoogleError("Build the app first; its macOS Keychain helper is missing.")
        payload = {"command": command, "namespace": self.namespace}
        if value is not None:
            payload["value"] = value
        try:
            response = subprocess.run([str(self.helper)], input=json.dumps(payload).encode(),
                capture_output=True, timeout=90)
            result = json.loads(response.stdout)
        except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
            raise GoogleError("Could not access Google credentials in macOS Keychain.") from exc
        if not result.get("ok"):
            raise GoogleError(result.get("error", "Keychain access failed."))
        return result.get("value", {})

    def read(self):
        return self.call("get")

    def write(self, value):
        self.call("set", value)


class GoogleCalendar:
    def __init__(self, config, request):
        self.config = config
        self.request = request
        self.support = Path(config.get("GOOGLE_STATE_DIR") or SUPPORT).expanduser()
        self.support.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.metadata = self.support / "google-accounts.json"
        self.cache_path = self.support / "google-calendar-cache.json"
        self.vault = TokenVault(config)

    @contextlib.contextmanager
    def lock(self):
        with (self.support / ".google.lock").open("a") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX)
            yield

    def read_json(self, path, default):
        try:
            return json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return default

    def client(self):
        client_id = self.config.get("GOOGLE_CLIENT_ID", "")
        secret = self.config.get("GOOGLE_CLIENT_SECRET", "")
        path = self.config.get("GOOGLE_OAUTH_CREDENTIALS")
        if path:
            try:
                value = json.loads(Path(path).expanduser().read_text(encoding="utf-8"))
                installed = value.get("installed", {})
                client_id = installed.get("client_id", "")
                secret = installed.get("client_secret", "")
            except (ValueError, OSError) as exc:
                raise GoogleError("Cannot read the Google desktop OAuth credentials JSON file.") from exc
        if not client_id.endswith(".apps.googleusercontent.com"):
            raise GoogleError("Google sign-in is not configured for this app yet. Open Calendars & reminders, follow Set up Google sign-in once, and import a Desktop app OAuth client JSON before connecting your account.")
        return client_id, secret

    def status(self):
        try:
            self.client()
            configured = True
        except GoogleError:
            configured = False
        return {"configured": configured, "accounts": self.read_json(self.metadata, []),
                "offline": truth(self.config.get("OFFLINE"))}

    def token_request(self, fields):
        if truth(self.config.get("OFFLINE")):
            raise GoogleError("Google sign-in and token refresh are disabled in offline mode.")
        return self.request(self.config, "https://oauth2.googleapis.com/token",
            urllib.parse.urlencode(fields).encode(), {"Content-Type": "application/x-www-form-urlencoded"}, timeout=45)

    def connect(self):
        if truth(self.config.get("OFFLINE")):
            raise GoogleError("Turn off OFFLINE in .env to connect a Google account.")
        client_id, secret = self.client()
        state = secrets.token_urlsafe(32)
        verifier, challenge = pkce()
        outcome = {}
        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass  # Callback URLs contain authorization codes; never log them.

            def do_GET(self):
                try:
                    outcome["code"] = validate_callback(self.path, state)
                    body = b"Authorization received. Return to Meeting Notes to finish connecting. You can close this window."
                    self.send_response(200)
                except GoogleError as exc:
                    if urllib.parse.urlparse(self.path).path != "/oauth2callback":
                        self.send_error(404)
                        return
                    # A bad state must not let a stray local request cancel a legitimate login.
                    values = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
                    if hmac.compare_digest(values.get("state", [""])[0], state):
                        outcome["error"] = str(exc)
                    body = b"Sign-in was not completed. Return to Meeting Notes to try again."
                    self.send_response(400)
                self.send_header("Content-Type", "text/plain; charset=utf-8")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
        with HTTPServer(("127.0.0.1", 0), Handler) as server:
            server.timeout = 1
            redirect = "http://127.0.0.1:" + str(server.server_port) + "/oauth2callback"
            url = "https://accounts.google.com/o/oauth2/v2/auth?" + urllib.parse.urlencode({
                "client_id": client_id, "redirect_uri": redirect, "response_type": "code", "scope": SCOPES,
                "state": state, "code_challenge": challenge, "code_challenge_method": "S256",
                "access_type": "offline", "prompt": "select_account consent"})
            try:
                subprocess.run(["/usr/bin/open", url], check=True, capture_output=True, timeout=10)
            except (OSError, subprocess.SubprocessError) as exc:
                raise GoogleError("Could not open your browser for Google sign-in.") from exc
            deadline = time.monotonic() + 180
            while not outcome and time.monotonic() < deadline:
                server.handle_request()
        if outcome.get("error"):
            raise GoogleError(outcome["error"])
        if not outcome.get("code"):
            raise GoogleError("Google sign-in timed out. Click Connect Google account to try again.")
        fields = {"client_id": client_id, "grant_type": "authorization_code", "code": outcome["code"],
                  "redirect_uri": redirect, "code_verifier": verifier}
        if secret:
            fields["client_secret"] = secret
        token = self.token_request(fields)
        if "https://www.googleapis.com/auth/calendar.readonly" not in token.get("scope", SCOPES).split():
            raise GoogleError("Google Calendar read access was not approved. Reconnect and approve calendar access.")
        access = token.get("access_token")
        if not access:
            raise GoogleError("Google returned no access token.")
        profile = self.request(self.config, "https://openidconnect.googleapis.com/v1/userinfo", None,
            {"Authorization": "Bearer " + access}, method="GET", timeout=30)
        if not profile.get("sub") or not profile.get("email"):
            raise GoogleError("Google did not return an account identity.")
        account_id = hashlib.sha256(profile["sub"].encode()).hexdigest()[:32]
        with self.lock():
            accounts = self.vault.read()
            previous = accounts.get(account_id, {})
            refresh = token.get("refresh_token") or previous.get("refresh_token")
            if not refresh:
                raise GoogleError("Google returned no offline refresh token. Remove the app grant in Google Account permissions, then reconnect.")
            accounts[account_id] = {"id": account_id, "email": profile["email"], "client_id": client_id,
                "access_token": access, "refresh_token": refresh, "expires_at": time.time() + token.get("expires_in", 3600)}
            self.vault.write(accounts)
            self.save_metadata(accounts)
        return self.status()

    def save_metadata(self, accounts):
        write_private(self.metadata, [{"id": account["id"], "email": account["email"]} for account in accounts.values()])

    def disconnect(self, account_id):
        with self.lock():
            accounts = self.vault.read()
            accounts.pop(account_id, None)
            self.vault.write(accounts)
            self.save_metadata(accounts)
            # Clear cached calendar titles/events for removed accounts immediately.
            cache = self.read_json(self.cache_path, {})
            ids = {account["email"] for account in accounts.values()}
            cache["calendars"] = [c for c in cache.get("calendars", []) if c.get("account") in ids]
            cache["events"] = [e for e in cache.get("events", []) if e.get("account") in ids]
            write_private(self.cache_path, cache)
        return self.status()

    def access_token(self, accounts, account):
        if account.get("expires_at", 0) > time.time() + 90:
            return account["access_token"]
        client_id, secret = self.client()
        if account.get("client_id") != client_id:
            raise GoogleError("Google OAuth client changed. Reconnect " + account["email"] + ".")
        fields = {"grant_type": "refresh_token", "client_id": client_id, "refresh_token": account["refresh_token"]}
        if secret:
            fields["client_secret"] = secret
        result = self.token_request(fields)
        if not result.get("access_token"):
            raise GoogleError("Google token refresh failed. Reconnect " + account["email"] + ".")
        account.update({"access_token": result["access_token"], "expires_at": time.time() + result.get("expires_in", 3600)})
        if result.get("refresh_token"):
            account["refresh_token"] = result["refresh_token"]
        self.vault.write(accounts)
        return account["access_token"]

    def pages(self, token, path, query):
        result, page_token = [], None
        while True:
            params = {**query, **({"pageToken": page_token} if page_token else {})}
            data = self.request(self.config, "https://www.googleapis.com/calendar/v3/" + path + "?" + urllib.parse.urlencode(params),
                None, {"Authorization": "Bearer " + token}, method="GET", timeout=30)
            result.extend(data.get("items", []))
            page_token = data.get("nextPageToken")
            if not page_token:
                return result

    def refresh(self, selected):
        if not isinstance(selected, list) or not all(isinstance(value, str) for value in selected):
            raise GoogleError("Calendar selection must be a list of calendar IDs.")
        status = self.status()
        if truth(self.config.get("OFFLINE")):
            cache = self.read_json(self.cache_path, {})
            return {**cache, **status, "calendars": cache.get("calendars", []),
                    "events": [event for event in cache.get("events", []) if event.get("calendar_id") in selected],
                    "stale": True, "errors": ["Offline mode: showing previously cached Google events."]}
        now = dt.datetime.now(dt.timezone.utc)
        horizon = now + dt.timedelta(days=7)
        previous = self.read_json(self.cache_path, {})
        calendars, events, errors = [], [], []
        with self.lock():
            accounts = self.vault.read() if status["accounts"] else {}
            for account_id, account in accounts.items():
                try:
                    token = self.access_token(accounts, account)
                    listed = self.pages(token, "users/me/calendarList", {"maxResults": 250, "minAccessRole": "reader"})
                    for calendar in listed:
                        key = account_id + ":" + calendar["id"]
                        choice = {"id": key, "title": calendar.get("summaryOverride") or calendar.get("summary") or calendar["id"],
                                  "account": account["email"], "color_hex": calendar.get("backgroundColor", "#336b50")}
                        calendars.append(choice)
                        if key not in selected:
                            continue
                        path = "calendars/" + urllib.parse.quote(calendar["id"], safe="") + "/events"
                        try:
                            rows = self.pages(token, path, {"singleEvents": "true", "orderBy": "startTime", "showDeleted": "false",
                                "timeMin": now.isoformat(timespec="seconds"), "timeMax": horizon.isoformat(timespec="seconds"),
                                "maxResults": 250, "maxAttendees": 1})
                            events.extend(self.normalize(rows, choice, now))
                        except Exception:
                            # Retained events are explicitly labeled stale instead of silently disappearing.
                            errors.append("Could not refresh " + choice["title"] + " (" + account["email"] + "). Cached reminders may be stale.")
                            events.extend(e for e in previous.get("events", []) if e.get("calendar_id") == key)
                except Exception:
                    errors.append("Could not refresh " + account["email"] + ". Reconnect if Google access expired; cached reminders may be stale.")
                    calendars.extend(c for c in previous.get("calendars", []) if c.get("account") == account["email"])
                    events.extend(e for e in previous.get("events", []) if e.get("account") == account["email"] and e.get("calendar_id") in selected)
        seen = set()
        events = [event for event in sorted(events, key=lambda event: event["start"])
                  if not (event["id"] in seen or seen.add(event["id"]))]
        result = {**status, "calendars": calendars, "events": events, "errors": errors,
                  "stale": bool(errors), "fetched_at": now.isoformat(timespec="seconds")}
        write_private(self.cache_path, result)
        return result

    @staticmethod
    def normalize(rows, calendar, now):
        result = []
        for row in rows:
            start = parse_date(row.get("start", {}).get("dateTime"))
            end = parse_date(row.get("end", {}).get("dateTime"))
            if not start or not end or end <= now or row.get("status") == "cancelled":  # keep meetings in progress
                continue
            if any(person.get("self") and person.get("responseStatus") == "declined" for person in row.get("attendees", [])):
                continue
            external = row.get("iCalUID") or calendar["id"] + ":" + row["id"]
            key = external + ":" + str(int(start.timestamp()))
            video = [point.get("uri") for point in (row.get("conferenceData") or {}).get("entryPoints", [])
                     if point.get("entryPointType") == "video"]
            result.append({"id": hashlib.sha256(key.encode()).hexdigest(), "title": row.get("summary") or "Upcoming meeting",
                "start": start.astimezone(dt.timezone.utc).isoformat(timespec="seconds"),
                "end": end.astimezone(dt.timezone.utc).isoformat(timespec="seconds"), "calendar_id": calendar["id"],
                "calendar": calendar["title"], "account": calendar["account"],
                "meeting_url": meeting_link(row.get("hangoutLink"), *video, row.get("location"), row.get("description")),
                "attendees": [{"name": person.get("displayName") or "", "email": person.get("email") or ""}
                              for person in row.get("attendees", []) if not person.get("self") and not person.get("resource")
                              and person.get("responseStatus") != "declined"][:40],
                "organizer": (row.get("organizer") or {}).get("email", ""),
                "description": plain_description(row.get("description"))})
        return result

    def import_credentials(self, source):
        path = Path(source).expanduser()
        try:
            value = json.loads(path.read_text(encoding="utf-8"))
            installed = value.get("installed", {})
            if not installed.get("client_id", "").endswith(".apps.googleusercontent.com"):
                raise ValueError("Not a Desktop app OAuth client")
        except (OSError, ValueError) as exc:
            raise GoogleError("Choose a Google OAuth Desktop app client JSON downloaded from Google Cloud Console.") from exc
        destination = self.support / "google-oauth-client.json"
        write_private(destination, value)
        # Credentials are separate from .env, but optional environment client settings still work.
        return {"credentials_path": str(destination)}


def dispatch(config, request, command, args):
    config = dict(config)
    support = Path(config.get("GOOGLE_STATE_DIR") or SUPPORT).expanduser()
    imported = support / "google-oauth-client.json"
    if not config.get("GOOGLE_OAUTH_CREDENTIALS") and not config.get("GOOGLE_CLIENT_ID") and imported.is_file():
        config["GOOGLE_OAUTH_CREDENTIALS"] = str(imported)
    client = GoogleCalendar(config, request)
    from calendar_feeds import CalendarFeeds
    feeds = CalendarFeeds(client)
    if command == "google-status":
        return {**client.status(), "feeds": feeds.status()}
    if command == "google-connect":
        return client.connect()
    if command == "google-disconnect":
        return client.disconnect(str(args.get("account_id", "")))
    if command == "google-refresh":
        selected = args.get("selected", [])
        google = client.refresh(selected)
        links = feeds.refresh(selected)
        combined = google["events"] + links["events"]
        seen = set()
        combined = [event for event in sorted(combined, key=lambda item: item["start"])
                    if not (event["id"] in seen or seen.add(event["id"]))]
        # One list of the meetings you chose to see, for meeting prep and the assistants' upcoming_meetings tool.
        write_private(support / "upcoming-cache.json", combined)
        return {**google, "feeds": feeds.status(), "calendars": google["calendars"] + links["calendars"],
                "events": combined, "errors": google["errors"] + links["errors"]}
    if command == "google-feed-add":
        return feeds.add(args.get("name", ""), args.get("url", ""))
    if command == "google-feed-remove":
        return feeds.remove(str(args.get("id", "")))
    if command == "google-import-client":
        return client.import_credentials(str(args.get("path", "")))
    raise GoogleError("Unknown Google Calendar command.")
