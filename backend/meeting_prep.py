"""Meeting prep, written into a note before the meeting starts.

Two parts, kept apart so one never overwrites the other:
- prep: who's coming, the invite's agenda, and what you discussed with them before. Built straight from your
  calendar and past notes, not by a model, so it cannot invent anything about anyone.
- research: background on the people and their company from the web. Written by ChatGPT or Claude through the
  save_meeting_prep tool, or in the app when OpenAI is your summary provider (it has web search).
"""
from __future__ import annotations

import datetime as dt
import json
from pathlib import Path
import re

import meeting_notes as mn

UPCOMING = "upcoming-cache.json"
PERSONAL_DOMAINS = {"gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com", "icloud.com", "me.com",
                    "mac.com", "yahoo.com", "proton.me", "protonmail.com", "aol.com", "msn.com", "fastmail.com",
                    "group.calendar.google.com", "resource.calendar.google.com"}


def _support(config):
    return Path(config.get("GOOGLE_STATE_DIR") or mn.SUPPORT).expanduser()


def _date(value):
    try:
        parsed = dt.datetime.fromisoformat(str(value).replace("Z", "+00:00"))
        return parsed if parsed.tzinfo else parsed.replace(tzinfo=dt.timezone.utc)
    except ValueError:
        return None


def upcoming(config, days=7):
    """Meetings from the calendars you chose to see, from now (including ones in progress) for `days` days."""
    try:
        events = json.loads((_support(config) / UPCOMING).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []
    now = dt.datetime.now(dt.timezone.utc)
    until = now + dt.timedelta(days=days)
    return [e for e in events if isinstance(e, dict) and (_date(e.get("end")) or now) > now and (_date(e.get("start")) or until) < until]


def find_event(config, event_id):
    return next((e for e in upcoming(config, days=60) if e.get("id") == event_id), None) if event_id else None


def context(event):
    """What a note keeps about its calendar event."""
    keep = {"event_id": event.get("event_id") or event.get("id", ""), "title": event.get("title", ""),
            "start": event.get("start", ""), "end": event.get("end", ""), "calendar": event.get("calendar", ""),
            "account": event.get("account", "")}
    for key in ("attendees", "organizer", "description"):
        if event.get(key):
            keep[key] = event[key]
    return keep


def enrich(config, event):
    """Add attendees and the description from the calendar to a note's event, when the event is still there."""
    found = find_event(config, event.get("event_id"))
    return context({**event, **{k: found[k] for k in ("attendees", "organizer", "description") if found and found.get(k)}})


def note_for_event(store, event_id):
    matches = [n for n in store.all() if (n.get("calendar") or {}).get("event_id") == event_id]
    return max(matches, key=lambda n: n.get("created_at", ""), default=None)


def ensure_note(config, store, event):
    """The note for this meeting: the one already prepped or started, or a new one."""
    note = note_for_event(store, event["id"])
    if not note:
        note = store.create(event.get("title", ""), "meeting")
    return store.update(note["id"], {"calendar": enrich(config, context(event))})


def _domain(email):
    domain = email.rpartition("@")[2].casefold()
    return domain if "." in domain and domain not in PERSONAL_DOMAINS else ""


def _own_domains(note, event):
    return {d for d in (_domain(event.get("account", "")),) if d}


def history(store, note, event, limit=4):
    """Earlier notes with the same people or company, newest first."""
    people = event.get("attendees") or []
    emails = {p["email"].casefold() for p in people if p.get("email")}
    names = {p["name"].casefold() for p in people if len((p.get("name") or "").split()) >= 2}
    domains = {_domain(p.get("email", "")) for p in people} - {""} - _own_domains(note, event)
    found = []
    for past in store.all():
        if past["id"] == note["id"] or (past.get("calendar") or {}).get("event_id") == event.get("event_id"):
            continue
        if not (past.get("summary") or past.get("notes", "").strip() or past.get("transcript", "").strip()):
            continue
        their = {(p.get("email") or "").casefold() for p in (past.get("calendar") or {}).get("attendees", [])}
        text = " ".join([past.get("title", ""), past.get("notes", ""), past.get("transcript", "")]).casefold()
        if emails & their or any(name in text for name in names) or domains & {_domain(e) for e in their}:
            found.append(past)
    found.sort(key=lambda n: n.get("created_at", ""), reverse=True)
    return found[:limit]


def _when(value):
    parsed = _date(value)
    return parsed.astimezone().strftime("%-d %b %Y") if parsed else ""


# Dial-in and joining boilerplate that video tools add to invites: nothing to prepare from.
CALL_BOILERPLATE = re.compile(
    r"(meet\.google\.com|tel\.meet|zoom\.us|teams\.microsoft|webex\.com|join with google meet|or dial|"
    r"more phone numbers|learn more about meet|join (zoom|the) meeting|meeting id|passcode|\bpin\b|"
    r"dial[- ]in|one tap mobile|find your local number|microsoft teams|click here to join|^[-_=─━\s]+$)", re.I)


def invite_text(description):
    """The invite's own words, without call links and dial-in numbers."""
    kept = [line for line in (description or "").splitlines() if not CALL_BOILERPLATE.search(line)]
    return re.sub(r"\n{3,}", "\n\n", "\n".join(kept)).strip()


def local_brief(store, note, event):
    lines = []
    people = event.get("attendees") or []
    if people:
        lines += ["### Who's coming", ""]
        for person in people:
            name, email = (person.get("name") or "").strip(), (person.get("email") or "").strip()
            company = _domain(email)
            label = "**" + name + "** · " + email if name and "@" not in name else "**" + (email or name) + "**"
            lines.append("- " + label + (" (" + company + ")" if company and company not in _own_domains(note, event) else ""))
        lines.append("")
    invite = invite_text(event.get("description"))
    if invite:
        lines += ["### From the invite", "", invite, ""]
    earlier = history(store, note, event)
    if earlier:
        lines += ["### Last time with them", ""]
        for past in earlier:
            lines.append("**" + past.get("title", "Untitled") + "** · " + _when(past.get("created_at")))
            lines += ["- " + item for item in past.get("summary", [])[:3]]
            for task in [t for t in past.get("tasks", []) if t.get("status") != "done"][:4]:
                lines.append("- Open: " + task["title"] + (" (" + task["owner"] + ")" if task.get("owner") not in (None, "", "Unassigned") else ""))
            lines.append("")
    if not lines:
        lines = ["Nothing on file yet: the invite has no other guests or description, and there are no earlier notes with these people."]
    return "\n".join(lines).strip()


RESEARCH_PROMPT = """You prepare a busy person for a meeting. Search the web for each external guest and their
company. Write short Markdown: a "### <Name>" section per person with 3-6 bullets (current role and company,
relevant background, what they or their company are working on now, recent news), then "### Worth asking" with
2-4 questions. Only state what you found in sources; if you can't confidently identify someone, say so in one
line rather than guessing. No preamble."""


def web_research(config, event):
    """Web background on the guests, with OpenAI's web search. Only when OpenAI already writes your summaries."""
    key = config.get("OPENAI_API_KEY")
    if mn.provider(config, "LLM") != "openai" or not key or mn.enabled(config, "OFFLINE"):
        return None
    people = event.get("attendees") or []
    if not people:
        return None
    payload = {"model": config.get("OPENAI_RESEARCH_MODEL") or config.get("OPENAI_LLM_MODEL") or "gpt-4.1-mini",
               "tools": [{"type": "web_search"}],
               "input": [{"role": "system", "content": RESEARCH_PROMPT},
                         {"role": "user", "content": json.dumps({"meeting": event.get("title", ""), "guests": people,
                                                                 "invite": event.get("description", "")[:1500]}, ensure_ascii=False)}]}
    response = mn.request(config, "https://api.openai.com/v1/responses", payload, {"Authorization": "Bearer " + key}, timeout=300)
    text, sources = "", []
    for item in response.get("output", []) if isinstance(response, dict) else []:
        for part in item.get("content", []) if item.get("type") == "message" else []:
            if part.get("type") == "output_text":
                text += part.get("text", "")
                sources += [(a.get("title") or a["url"], a["url"]) for a in part.get("annotations", [])
                            if a.get("type") == "url_citation" and str(a.get("url", "")).startswith("https://")]
    if not text.strip():
        return None
    unique = list(dict.fromkeys(sources))[:12]
    if unique:
        text += "\n\n**Sources:** " + " · ".join("[" + title.replace("]", "") + "](" + url + ")" for title, url in unique)
    return text.strip()


def write_brief(config, store, note_id):
    note = store.get(note_id)
    event = enrich(config, note["calendar"]) if note.get("calendar") else {}
    updates = {"prep": local_brief(store, note, event), "prepped_at": mn.now()}
    if event:
        updates["calendar"] = event
    note = store.update(note_id, updates)
    research = web_research(config, event)
    if research:
        note = store.update(note_id, {"research": research, "research_by": "OpenAI web search", "researched_at": mn.now()})
    return note


def save_research(config, store, event_id, research, by):
    """For assistants: save web research on a meeting's guests into its note, creating the note if needed."""
    research = (research or "").strip()
    if not research:
        raise mn.AppError("Research is empty.")
    if len(research) > 20000:
        raise mn.AppError("Keep research under 20,000 characters.")
    note = note_for_event(store, event_id)
    if not note:
        event = find_event(config, event_id)
        if not event:
            raise mn.AppError("No upcoming meeting has that event_id. Call upcoming_meetings for current IDs.")
        note = ensure_note(config, store, event)
    if not note.get("prep"):
        write_brief({**config, "OPENAI_API_KEY": ""}, store, note["id"])  # who's coming and history, no second web search
    return store.update(note["id"], {"research": research, "research_by": by, "researched_at": mn.now()})


def upcoming_for_agents(config, store, days=7):
    result = []
    for event in upcoming(config, days):
        note = note_for_event(store, event["id"])
        result.append({"event_id": event["id"], "title": event.get("title", ""), "start": event.get("start"), "end": event.get("end"),
                       "calendar": event.get("calendar", ""), "attendees": event.get("attendees", []),
                       "description": event.get("description", ""), "note_id": note["id"] if note else None,
                       "has_research": bool(note and note.get("research"))})
    return result
