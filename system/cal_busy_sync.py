#!/usr/bin/env python3
"""Push busy times from a fruux (CalDAV) calendar to Cal.com as date overrides.

Cal.com can write bookings to fruux but cannot read busy times back. This tool
reads your fruux events, subtracts them from the working hours of a Cal.com
schedule, and writes the result to that schedule as date overrides, so Cal.com
stops offering slots that clash with your calendar.

Standard library only (Python 3.9+).

    python3 /path/to/tools/cal_busy_sync.py --dry-run

Exit codes: 0 ok, 1 usage or configuration error, 2 reading fruux failed
(nothing was written), 3 writing to Cal.com failed or could not be verified.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from datetime import date, datetime, time as dtime, timedelta, timezone, tzinfo
from pathlib import Path
from zoneinfo import ZoneInfo

REPO_ROOT = Path(__file__).resolve().parent.parent

CALDAV_BASE = "https://dav.fruux.com/"
CALCOM_API = "https://api.cal.com/v2"
SCHEDULES_API_VERSION = "2024-06-11"

ENV_KEYS = ("FRUUX_USER", "FRUUX_PASSWORD", "CALCOM_API_KEY")
WEEKDAYS = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

# An override of 00:00-00:00 makes a whole date unavailable (verified against
# the live API; the Cal.com docs do not say so).
BLOCK_DAY = ("00:00", "00:00")

NS = {
    "d": "DAV:",
    "c": "urn:ietf:params:xml:ns:caldav",
}


class SyncError(Exception):
    """A failure with a message that is safe to print (never holds secrets)."""

    def __init__(self, message: str, code: int = 1):
        super().__init__(message)
        self.code = code


# --------------------------------------------------------------------------
# Configuration
# --------------------------------------------------------------------------

def parse_env_file(path: Path) -> dict[str, str]:
    """Parse KEY=VALUE lines. Not a shell: values are taken literally."""
    values: dict[str, str] = {}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        key = key.strip()
        if key.startswith("export "):
            key = key[len("export "):].strip()
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
            value = value[1:-1]
        values[key] = value
    return values


def load_config(env_file: str | None) -> dict[str, str]:
    """Environment variables win, then --env-file, then the default files."""
    if env_file:
        path = Path(env_file).expanduser()
        if not path.is_file():
            raise SyncError(f"--env-file not found: {path}")
        candidates = [path]
    else:
        candidates = [Path.home() / ".config" / "cal-busy-sync" / "env", REPO_ROOT / ".env"]

    values: dict[str, str] = {}
    for path in reversed(candidates):  # earlier candidates override later ones
        if path.is_file():
            values.update(parse_env_file(path))
    for key in ENV_KEYS + ("CALCOM_SCHEDULE_ID",):
        if key in os.environ:
            values[key] = os.environ[key]

    missing = [k for k in ENV_KEYS if not values.get(k)]
    if missing:
        raise SyncError(
            "Missing settings: " + ", ".join(missing) + ". Set them as environment "
            "variables or in ~/.config/cal-busy-sync/env or the repository .env "
            "(see tools/README.md)."
        )
    return values


# --------------------------------------------------------------------------
# HTTP
# --------------------------------------------------------------------------

def http(method: str, url: str, headers: dict[str, str], body: str | None = None,
         retries: int = 3, timeout: int = 30, fail_code: int = 1) -> str:
    """One request with retry on 429/5xx and network errors. Returns the body."""
    data = body.encode("utf-8") if body is not None else None
    # Cloudflare in front of the Cal.com API rejects Python's default
    # user agent with HTTP 403 (error 1010), so send a generic client name.
    headers = {"User-Agent": "cal-busy-sync/1.0", **headers}
    for attempt in range(retries + 1):
        request = urllib.request.Request(url, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                return response.read().decode("utf-8")
        except urllib.error.HTTPError as err:
            text = err.read().decode("utf-8", "replace")
            if err.code in (429, 500, 502, 503, 504) and attempt < retries:
                time.sleep(2 ** attempt)
                continue
            raise SyncError(f"{method} {url} failed: HTTP {err.code} {text[:300]}", fail_code) from None
        except (urllib.error.URLError, TimeoutError, OSError) as err:
            if attempt < retries:
                time.sleep(2 ** attempt)
                continue
            raise SyncError(f"{method} {url} failed: {err}", fail_code) from None
    raise AssertionError("unreachable")


# --------------------------------------------------------------------------
# CalDAV (fruux)
# --------------------------------------------------------------------------

class Dav:
    def __init__(self, user: str, password: str):
        token = base64.b64encode(f"{user}:{password}".encode("utf-8")).decode("ascii")
        self.headers = {"Authorization": f"Basic {token}", "Content-Type": "application/xml; charset=utf-8"}

    def request(self, method: str, path: str, body: str, depth: str) -> ET.Element:
        url = urllib.parse.urljoin(CALDAV_BASE, path)
        text = http(method, url, {**self.headers, "Depth": depth}, body, fail_code=2)
        try:
            return ET.fromstring(text)
        except ET.ParseError as err:
            raise SyncError(f"fruux returned invalid XML for {method} {path}: {err}", 2) from None

    def principal(self) -> str:
        root = self.request(
            "PROPFIND", "/",
            '<d:propfind xmlns:d="DAV:"><d:prop><d:current-user-principal/></d:prop></d:propfind>', "0")
        href = root.findtext(".//d:current-user-principal/d:href", namespaces=NS)
        if not href:
            raise SyncError("fruux did not return a user principal (wrong login?)", 2)
        return href

    def calendar_home(self, principal: str) -> str:
        root = self.request(
            "PROPFIND", principal,
            '<d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:prop>'
            "<c:calendar-home-set/></d:prop></d:propfind>", "0")
        href = root.findtext(".//c:calendar-home-set/d:href", namespaces=NS)
        if not href:
            raise SyncError("fruux did not return a calendar home", 2)
        return href

    def calendars(self, home: str) -> list[tuple[str, str]]:
        """(href, display name) of every collection that holds events."""
        root = self.request(
            "PROPFIND", home,
            '<d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:prop>'
            "<d:displayname/><c:supported-calendar-component-set/></d:prop></d:propfind>", "1")
        found = []
        for response in root.findall("d:response", NS):
            comps = [c.get("name") for c in response.findall(".//c:comp", NS)]
            if "VEVENT" in comps:
                found.append((response.findtext("d:href", namespaces=NS) or "",
                              response.findtext(".//d:displayname", namespaces=NS) or ""))
        return found

    def events_ics(self, calendar_href: str, start: datetime, end: datetime) -> list[str]:
        """iCalendar text per object, recurring events expanded by the server."""
        fmt = lambda dt: dt.astimezone(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        body = (
            '<c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:prop>'
            f'<c:calendar-data><c:expand start="{fmt(start)}" end="{fmt(end)}"/></c:calendar-data></d:prop>'
            '<c:filter><c:comp-filter name="VCALENDAR"><c:comp-filter name="VEVENT">'
            f'<c:time-range start="{fmt(start)}" end="{fmt(end)}"/>'
            "</c:comp-filter></c:comp-filter></c:filter></c:calendar-query>"
        )
        root = self.request("REPORT", calendar_href, body, "1")
        return [el.text for el in root.iter("{urn:ietf:params:xml:ns:caldav}calendar-data") if el.text]


# --------------------------------------------------------------------------
# iCalendar parsing
# --------------------------------------------------------------------------

@dataclass
class Event:
    summary: str
    start: datetime | date
    end: datetime | date
    all_day: bool
    transparent: bool
    cancelled: bool
    declined: bool


def unfold(text: str) -> list[str]:
    lines: list[str] = []
    for raw in text.replace("\r\n", "\n").replace("\r", "\n").split("\n"):
        if raw[:1] in (" ", "\t") and lines:
            lines[-1] += raw[1:]
        elif raw:
            lines.append(raw)
    return lines


def split_property(line: str) -> tuple[str, dict[str, str], str]:
    """'DTSTART;TZID=X:2026...' -> ('DTSTART', {'TZID': 'X'}, '2026...')."""
    # Parameter values may be quoted and contain ':', so split on the first
    # colon that is outside double quotes.
    match = re.match(r'^((?:[^":]|"[^"]*")*):(.*)$', line)
    if not match:
        return line.upper(), {}, ""
    head, value = match.group(1), match.group(2)
    name, *params = head.split(";")
    parsed = {}
    for param in params:
        key, _, val = param.partition("=")
        parsed[key.upper()] = val.strip('"')
    return name.upper(), parsed, value


def parse_when(params: dict[str, str], value: str, default_tz: tzinfo) -> tuple[datetime | date, bool]:
    if params.get("VALUE") == "DATE" or re.fullmatch(r"\d{8}", value):
        return datetime.strptime(value, "%Y%m%d").date(), True
    if value.endswith("Z"):
        return datetime.strptime(value, "%Y%m%dT%H%M%SZ").replace(tzinfo=timezone.utc), False
    tz: tzinfo = default_tz
    if "TZID" in params:
        try:
            tz = ZoneInfo(params["TZID"])
        except Exception:  # unknown zone name: fall back to the schedule's zone
            tz = default_tz
    return datetime.strptime(value, "%Y%m%dT%H%M%S").replace(tzinfo=tz), False


def parse_duration(value: str) -> timedelta:
    match = re.fullmatch(r"([+-])?P(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?", value)
    if not match:
        raise ValueError(f"bad DURATION {value!r}")
    sign, weeks, days, hours, minutes, seconds = match.groups()
    delta = timedelta(weeks=int(weeks or 0), days=int(days or 0), hours=int(hours or 0),
                      minutes=int(minutes or 0), seconds=int(seconds or 0))
    return -delta if sign == "-" else delta


def parse_events(ics: str, user_email: str, default_tz: tzinfo) -> list[Event]:
    events: list[Event] = []
    props: dict[str, list[tuple[dict[str, str], str]]] | None = None
    nested = 0  # depth inside VALARM etc., whose properties must be ignored

    for line in unfold(ics):
        name, params, value = split_property(line)
        if name == "BEGIN":
            if value.upper() == "VEVENT" and props is None:
                props, nested = {}, 0
            elif props is not None:
                nested += 1
        elif name == "END":
            if props is not None and nested:
                nested -= 1
            elif value.upper() == "VEVENT" and props is not None:
                event = build_event(props, user_email, default_tz)
                if event:
                    events.append(event)
                props = None
        elif props is not None and not nested:
            props.setdefault(name, []).append((params, value))
    return events


def build_event(props: dict, user_email: str, default_tz: tzinfo) -> Event | None:
    if "DTSTART" not in props:
        return None
    start, all_day = parse_when(*props["DTSTART"][0], default_tz)
    if "DTEND" in props:
        end, _ = parse_when(*props["DTEND"][0], default_tz)
    elif "DURATION" in props:
        end = start + parse_duration(props["DURATION"][0][1])
    else:
        end = start + timedelta(days=1) if all_day else start

    def first(name: str) -> str:
        return props[name][0][1] if name in props else ""

    declined = any(
        params.get("PARTSTAT", "").upper() == "DECLINED" and user_email.lower() in value.lower()
        for params, value in props.get("ATTENDEE", [])
    )
    return Event(
        summary=first("SUMMARY"),
        start=start,
        end=end,
        all_day=all_day,
        transparent=first("TRANSP").upper() == "TRANSPARENT",
        cancelled=first("STATUS").upper() == "CANCELLED",
        declined=declined,
    )


# --------------------------------------------------------------------------
# Availability maths (pure functions, covered by test_cal_busy_sync.py)
# --------------------------------------------------------------------------

Interval = tuple[datetime, datetime]


def busy_from_events(events: list[Event], skip_summary: list[re.Pattern]) -> tuple[list[Interval], set[date], dict[str, int]]:
    """Split events into timed busy intervals and fully blocked days.

    All-day events always block every day they cover (their end date is
    exclusive), whatever their free/busy flag. Cancelled and declined events
    never block. Timed events marked free (TRANSP:TRANSPARENT) never block.
    """
    skipped = {"cancelled": 0, "declined": 0, "free": 0, "summary": 0}
    intervals: list[Interval] = []
    blocked: set[date] = set()
    for event in events:
        if event.cancelled:
            skipped["cancelled"] += 1
        elif event.declined:
            skipped["declined"] += 1
        elif any(p.search(event.summary) for p in skip_summary):
            skipped["summary"] += 1
        elif event.all_day:
            day = event.start
            while day < event.end:
                blocked.add(day)
                day += timedelta(days=1)
        elif event.transparent:
            skipped["free"] += 1
        elif isinstance(event.start, datetime) and isinstance(event.end, datetime) and event.end > event.start:
            intervals.append((event.start, event.end))
    return intervals, blocked, skipped


def working_hours(availability: list[dict]) -> dict[int, list[tuple[dtime, dtime]]]:
    """Cal.com weekly availability -> {weekday number: [(start, end), ...]}."""
    hours: dict[int, list[tuple[dtime, dtime]]] = {}
    for rule in availability:
        start = dtime.fromisoformat(rule["startTime"])
        end = dtime.fromisoformat(rule["endTime"])
        for day in rule["days"]:
            hours.setdefault(WEEKDAYS.index(day), []).append((start, end))
    for ranges in hours.values():
        ranges.sort()
    return hours


def subtract(window: Interval, busy: list[Interval]) -> list[Interval]:
    """The parts of `window` not covered by any interval in `busy`."""
    pieces = [window]
    for b_start, b_end in sorted(busy):
        next_pieces: list[Interval] = []
        for p_start, p_end in pieces:
            if b_end <= p_start or b_start >= p_end:
                next_pieces.append((p_start, p_end))
                continue
            if b_start > p_start:
                next_pieces.append((p_start, b_start))
            if b_end < p_end:
                next_pieces.append((b_end, p_end))
        pieces = next_pieces
    return pieces


def hhmm(dt: datetime, tz: tzinfo) -> str:
    return dt.astimezone(tz).strftime("%H:%M")


def build_overrides(hours: dict[int, list[tuple[dtime, dtime]]], tz: tzinfo, days: list[date],
                    busy: list[Interval], blocked_days: set[date], min_length: timedelta) -> list[dict]:
    """Date overrides that equal the weekly hours minus everything busy.

    Only dates that actually change get an override. Days without working
    hours never get one (an override would *open* hours on that day).
    A fully blocked day is written as 00:00-00:00. Free fragments shorter
    than `min_length` are dropped because nothing can be booked in them.
    """
    overrides: list[dict] = []
    for day in days:
        ranges = hours.get(day.weekday())
        if not ranges:
            continue
        iso = day.isoformat()
        if day in blocked_days:
            overrides.append({"date": iso, "startTime": BLOCK_DAY[0], "endTime": BLOCK_DAY[1]})
            continue

        touched = False
        pieces: list[Interval] = []
        for start, end in ranges:
            window = (datetime.combine(day, start, tzinfo=tz), datetime.combine(day, end, tzinfo=tz))
            overlapping = [b for b in busy if b[0] < window[1] and b[1] > window[0]]
            if overlapping:
                touched = True
            pieces.extend(p for p in subtract(window, overlapping) if p[1] - p[0] >= min_length)
        if not touched:
            continue
        if not pieces:
            overrides.append({"date": iso, "startTime": BLOCK_DAY[0], "endTime": BLOCK_DAY[1]})
        for p_start, p_end in pieces:
            overrides.append({"date": iso, "startTime": hhmm(p_start, tz), "endTime": hhmm(p_end, tz)})
    return sorted(overrides, key=lambda o: (o["date"], o["startTime"]))


def normalise(overrides: list[dict]) -> list[tuple[str, str, str]]:
    return sorted((o["date"], o["startTime"], o["endTime"]) for o in overrides)


# --------------------------------------------------------------------------
# Cal.com
# --------------------------------------------------------------------------

class CalCom:
    def __init__(self, api_key: str):
        self.headers = {
            "Authorization": f"Bearer {api_key}",
            "cal-api-version": SCHEDULES_API_VERSION,
            "Content-Type": "application/json",
        }

    def schedules(self) -> list[dict]:
        text = http("GET", f"{CALCOM_API}/schedules", self.headers, fail_code=3)
        data = json.loads(text)
        if data.get("status") != "success":
            raise SyncError(f"Cal.com did not return schedules: {text[:300]}", 3)
        return data["data"]

    def set_overrides(self, schedule_id: int, overrides: list[dict]) -> None:
        text = http("PATCH", f"{CALCOM_API}/schedules/{schedule_id}", self.headers,
                    json.dumps({"overrides": overrides}), fail_code=3)
        if json.loads(text).get("status") != "success":
            raise SyncError(f"Cal.com rejected the update: {text[:300]}", 3)


def pick_schedule(schedules: list[dict], schedule_id: str | None) -> dict:
    if schedule_id:
        for schedule in schedules:
            if str(schedule["id"]) == str(schedule_id):
                return schedule
        raise SyncError(f"No Cal.com schedule with id {schedule_id}. Found: "
                        + ", ".join(f"{s['id']} ({s['name']})" for s in schedules))
    for schedule in schedules:
        if schedule.get("isDefault"):
            return schedule
    raise SyncError("No default Cal.com schedule; pass --schedule-id.")


# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------

def parse_args(argv: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Push busy times from fruux (CalDAV) to Cal.com as date overrides.")
    parser.add_argument("--dry-run", action="store_true",
                        help="read fruux and Cal.com, print what would change, write nothing")
    parser.add_argument("--days", type=int, default=60, help="days ahead to cover (default 60)")
    parser.add_argument("--schedule-id", help="Cal.com schedule to update (default: CALCOM_SCHEDULE_ID, "
                        "else the default schedule)")
    parser.add_argument("--calendar", action="append", default=[], metavar="NAME",
                        help="fruux calendar name to read; repeatable (default: every calendar with events)")
    parser.add_argument("--min-minutes", type=int, default=30,
                        help="drop free gaps shorter than this (default 30, the event length)")
    parser.add_argument("--skip-summary", action="append", default=[], metavar="REGEX",
                        help="ignore events whose title matches (e.g. bookings Cal.com wrote); repeatable")
    parser.add_argument("--env-file", help="read settings from this file")
    args = parser.parse_args(argv)
    if args.days < 1 or args.days > 365:
        parser.error("--days must be between 1 and 365")
    return args


def run(args: argparse.Namespace) -> int:
    config = load_config(args.env_file)
    try:
        skip_summary = [re.compile(p, re.IGNORECASE) for p in args.skip_summary]
    except re.error as err:
        raise SyncError(f"bad --skip-summary pattern: {err}") from None

    cal = CalCom(config["CALCOM_API_KEY"])
    schedule = pick_schedule(cal.schedules(), args.schedule_id or config.get("CALCOM_SCHEDULE_ID"))
    tz = ZoneInfo(schedule["timeZone"])
    print(f"Schedule: {schedule['name']} (id {schedule['id']}, {schedule['timeZone']})")

    today = datetime.now(tz).date()
    days = [today + timedelta(days=i) for i in range(args.days)]
    window_start = datetime.combine(days[0], dtime.min, tzinfo=tz) - timedelta(days=1)
    window_end = datetime.combine(days[-1], dtime.min, tzinfo=tz) + timedelta(days=2)

    # Everything below can fail; nothing is written until it has all succeeded.
    dav = Dav(config["FRUUX_USER"], config["FRUUX_PASSWORD"])
    calendars = dav.calendars(dav.calendar_home(dav.principal()))
    if args.calendar:
        wanted = {n.lower() for n in args.calendar}
        calendars = [c for c in calendars if c[1].lower() in wanted]
        if not calendars:
            raise SyncError("None of the --calendar names matched a fruux calendar.", 2)
    if not calendars:
        raise SyncError("fruux has no calendars that hold events.", 2)

    events: list[Event] = []
    for href, name in calendars:
        objects = dav.events_ics(href, window_start, window_end)
        parsed = [e for ics in objects for e in parse_events(ics, config["FRUUX_USER"], tz)]
        print(f"fruux calendar {name!r}: {len(parsed)} events")
        events.extend(parsed)

    busy, blocked, skipped = busy_from_events(events, skip_summary)
    blocked = {d for d in blocked if d in set(days)}
    wanted = build_overrides(working_hours(schedule["availability"]), tz, days, busy, blocked,
                             timedelta(minutes=args.min_minutes))

    old = normalise(schedule.get("overrides", []))
    new = normalise(wanted)
    added = [o for o in new if o not in old]
    removed = [o for o in old if o not in new]
    skipped_text = ", ".join(f"{n} {k}" for k, n in skipped.items() if n) or "none"
    print(f"Events read: {len(events)}; timed busy: {len(busy)}; all-day days blocked: {len(blocked)}; "
          f"skipped: {skipped_text}")
    print(f"Overrides: {len(new)} wanted, {len(old)} existing; +{len(added)} -{len(removed)}")
    for label, group in (("+", added), ("-", removed)):
        for date_, start, end in group:
            print(f"  {label} {date_} {start}-{end}" + ("  (whole day)" if (start, end) == BLOCK_DAY else ""))

    if not added and not removed:
        print("Already up to date; nothing to write.")
        return 0
    if args.dry_run:
        print("Dry run: nothing written.")
        return 0

    cal.set_overrides(schedule["id"], wanted)
    after = pick_schedule(cal.schedules(), str(schedule["id"]))
    if normalise(after.get("overrides", [])) != new:
        raise SyncError("Cal.com accepted the update but the stored overrides differ from what was sent.", 3)
    print("Written and verified. (The public slots list can lag a few seconds behind.)")
    return 0


def main(argv: list[str] | None = None) -> int:
    try:
        return run(parse_args(argv))
    except SyncError as err:
        print(f"error: {err}", file=sys.stderr)
        return err.code


if __name__ == "__main__":
    sys.exit(main())
