"""Generates Vectors/alerts/*.json and Vectors/reconciliation/*.json from model.py (RFC 0003).

Usage: python3 generate.py [vectors-folder]   (default: the Vectors folder above this one)

The cases below are the vectors' inputs. Every expectation is computed by model.py, which
follows RFC 0003 §4.3-§4.5 and RFC 0001 §4.4/§4.6 without reading the Swift implementation.
"""

import json
import os
import sys
from datetime import date, timedelta
from zoneinfo import ZoneInfo

from model import (
    KINDS, ORDER, Center, Clock, FixedDays, Memory, PlanningError, Timetable, alert_schedule,
    apply_plan, deliver_alerts, iso, notification_plan, parse_instant,
    retained_notification_exclusions,
)

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.dirname(HERE))

RFC = "RFC 0003"


# Places and sources ---------------------------------------------------------------------------

RIYADH = ZoneInfo("Asia/Riyadh")
LONDON = ZoneInfo("Europe/London")
MOSCOW = ZoneInfo("Europe/Moscow")

MAKKAH = {"latitude": 21.4225, "longitude": 39.8262, "timeZone": "Asia/Riyadh"}
EDINBURGH = {"latitude": 55.9533, "longitude": -3.1883, "timeZone": "Europe/London"}
KAZAN = {"latitude": 55.7963, "longitude": 49.1088, "timeZone": "Europe/Moscow",
         "countryCode": "RU", "name": "Kazan"}

# The fixture of Salah's characterization tests (salah-kit/Salah at a0206dd): Makkah, Tuesday
# 2 June 2026, every day the same.
MAKKAH_TIMES = {"fajr": "04:11", "sunrise": "05:38", "dhuhr": "12:19", "asr": "15:35",
                "maghrib": "19:00", "isha": "20:30"}
# Synthetic midsummer times for Edinburgh: Isha after midnight belongs to the evening before.
EDINBURGH_TIMES = {"fajr": "02:35", "sunrise": "04:26", "dhuhr": "13:14", "asr": "17:43",
                   "maghrib": "22:03", "isha": "00:15+1"}


def days(first, last):
    d = date.fromisoformat(first)
    end = date.fromisoformat(last)
    while d <= end:
        yield d
        d += timedelta(days=1)


def rows(first, last, times, changes=None):
    """One row per day with the same times; `changes` maps a day to its own times dict, or to
    None for a day the timetable leaves out, or adds `observances`."""
    changes = changes or {}
    result = []
    for d in days(first, last):
        text = d.isoformat()
        if text in changes:
            change = changes[text]
            if change is None:
                continue
            row = {"day": text, "times": dict(change.get("times", times))}
            for kind in change.get("drop", []):
                del row["times"][kind]
            if "observances" in change:
                row["observances"] = change["observances"]
            result.append(row)
        else:
            result.append({"day": text, "times": dict(times)})
    return result


def makkah(first="2026-05-25", last="2026-06-20", changes=None, expected=KINDS):
    return Timetable(RIYADH, expected, rows(first, last, MAKKAH_TIMES, changes))


def edinburgh(first="2026-06-15", last="2026-06-28", changes=None):
    return Timetable(LONDON, KINDS, rows(first, last, EDINBURGH_TIMES, changes))


KAZAN_PARAMETERS = {"parameters": {
    "fajr": {"angle": 18}, "isha": {"angle": 17}, "maghrib": "sunset", "madhab": "shafi",
    "highLatitudeRule": "middleOfTheNight", "nightSpan": "sunsetToFajr", "rounding": "nearest"}}


def kazan_day(day, previous):
    return [("fajr", parse_instant(f"{previous}T23:45:00+03:00")),
            ("sunrise", parse_instant(f"{day}T02:58:00+03:00")),
            ("dhuhr", parse_instant(f"{day}T11:45:00+03:00")),
            ("asr", parse_instant(f"{day}T16:17:00+03:00")),
            ("maghrib", parse_instant(f"{day}T20:32:00+03:00")),
            ("isha", parse_instant(f"{day}T23:45:00+03:00"))]


# Kazan under the middle-of-the-night rule (Vectors/calculation/owning-days.json, from SalahTimes'
# reference): on 19 and 20 June every time is the same, and each day's Fajr falls at 23:45 the
# evening before, the same instant as the previous Isha. The vectors below only read events from
# the evening of the 19th, so the context days before it hold no alert and no gap.
KAZAN_SOURCE = FixedDays(MOSCOW, KINDS, 12 * 3600, {
    date(2026, 6, d): kazan_day(f"2026-06-{d:02d}", f"2026-06-{d - 1:02d}") for d in range(16, 23)
}, None)


# Settings -------------------------------------------------------------------------------------

def every(at_time=True, before=None, after=None, **sounds):
    s = {"atTime": at_time}
    if before is not None:
        s["before"] = before
    if after is not None:
        s["after"] = after
    s.update(sounds)
    return s


FIVE = ["fajr", "dhuhr", "asr", "maghrib", "isha"]
ALL_THREE = {"kinds": {k: every(before=600, after=300) for k in FIVE}}
AT_TIME_ONLY = {"kinds": {k: every() for k in FIVE}}

MIN = 60
HOUR = 3600
DAY = 86400


# Output helpers -------------------------------------------------------------------------------

def t(text):
    return parse_instant(text)


def alert_ref(alert, zone):
    return {"id": f"{alert['day'].isoformat()}/{alert['prayer']}/{alert['kind']}",
            "fireDate": iso(alert["fireDate"], zone), "event": iso(alert["event"], zone),
            "observance": alert["observance"], "sound": alert["sound"]}


def short_ref(alert, zone):
    return {"id": f"{alert['day'].isoformat()}/{alert['prayer']}/{alert['kind']}",
            "fireDate": iso(alert["fireDate"], zone)}


def gap_ref(gap, zone):
    return {"start": iso(gap["start"], zone), "end": iso(gap["end"], zone), "kind": gap["kind"],
            "day": gap["day"].isoformat(),
            "prayers": sorted(gap["prayers"], key=ORDER.get), "reason": gap["reason"]}


FILES = {}


def add(folder, name, description, vector):
    file = FILES.setdefault((folder, name), {"schemaVersion": 1, "description": description,
                                              "vectors": []})
    assert file["description"] == description
    file["vectors"].append(vector)


def location_zone(location):
    return ZoneInfo(location["timeZone"])


def source_input(source):
    if isinstance(source, FixedDays):
        return {"calculation": KAZAN_PARAMETERS}
    return {"source": source.json}


# Alert vectors --------------------------------------------------------------------------------

def alert_vector(file, description, vid, text, provenance, location, source, settings, query,
                 namespace="prayers", maximum=None):
    zone = location_zone(location)
    inp = {"location": location}
    inp.update(source_input(source))
    inp["namespace"] = namespace
    inp["alertSettings"] = settings
    if maximum is not None:
        inp["maximumReminderOffset"] = maximum
    inp["query"] = query
    m = 2 * HOUR if maximum is None else maximum
    try:
        schedule = alert_schedule(source, namespace, t(query["from"]), t(query["to"]), m, settings)
    except PlanningError as error:
        expected = {"error": error.value}
    else:
        if query["type"] == "schedule":
            expected = {
                "requested": [iso(schedule["requested"][0], zone), iso(schedule["requested"][1], zone)],
                "alerts": [alert_ref(a, zone) for a in schedule["alerts"]],
                "gaps": [gap_ref(g, zone) for g in schedule["gaps"]],
            }
        else:
            budget = {"maxPending": 60, "nearTermWindow": 2 * DAY, "horizon": 14 * DAY}
            budget.update(query.get("budget", {}))
            excluding = query.get("excluding", [])
            engine_excluded, engine_reported = None, None
            if "engineSteps" in query:
                engine_excluded, engine_reported = retained_notification_exclusions(
                    schedule, query["engineSteps"], t(query["now"]))
                excluding = [{**record, "fireDate": iso(record["fireDate"], zone)}
                             for record in engine_excluded] + excluding
            plan = notification_plan(schedule, t(query["now"]), budget, excluding)
            expected = {
                "effectiveRange": [iso(plan["effectiveRange"][0], zone),
                                   iso(plan["effectiveRange"][1], zone)],
                "alerts": [alert_ref(a, zone) for a in plan["alerts"]],
                "omitted": [short_ref(a, zone) for a in plan["omitted"]],
                "coveredUntil": iso(plan["coveredUntil"], zone),
                "coverageByKind": {k: iso(v, zone) for k, v in
                                   sorted(plan["coverageByKind"].items(),
                                          key=lambda kv: ["atTime", "before", "after"].index(kv[0]))},
            }
            if engine_excluded is not None:
                expected["exclusions"] = [{"id": record["id"],
                                           "fireDate": iso(record["fireDate"], zone)}
                                          for record in engine_excluded]
                expected["engineReported"] = [short_ref(alert, zone) for alert in engine_reported]
    add("alerts", file, description,
        {"id": vid, "description": text, "provenance": provenance, "input": inp,
         "expected": expected})
    return expected


SCHEDULE = ("Alert schedules (RFC 0003 §4.3): candidate alerts from known events, the half-open "
            "range, the query bounded by maximumReminderOffset, owning days across midnight, "
            "Jumu'ah and per-day settings, and the canonical order.")
GAPS = ("Alert gaps (RFC 0003 §4.3): source gaps moved by each alert kind's offset, only for "
        "prayers whose alerts are on, with both observances on a Friday's Dhuhr.")
PLANS = ("Notification plans (RFC 0003 §4.4): near-term reservation, at-time fill, the budget, "
         "equal-time ties, the horizon, ranges that start after or end before now, and coverage "
         "per alert kind with source gaps.")
ERRORS = "Planning errors (RFC 0003 §4.3), in the order they are checked."
HANDLED = ("Notification plans after a clock rollback (RFC 0003 §10.3): exact excluded "
           "occurrences, request capacity and coverage.")
RETAINED = ("Engine-owned notification exclusions: marks survive ordinary checks until report "
            "retention ends, marking reports nothing, newly due early reports remain eligible, "
            "and a relaunch starts empty.")


def q_schedule(start_, end_):
    return {"type": "schedule", "from": start_, "to": end_}


def q_plan(start_, end_, now, **budget):
    q = {"type": "plan", "from": start_, "to": end_, "now": now}
    if budget:
        q["budget"] = budget
    return q


def schedule_vectors():
    v = lambda *a, **k: alert_vector("schedule", SCHEDULE, *a, **k)

    v("alerts.schedule.every-kind-one-day",
      "Every prayer with an at-time alert, a 10-minute before-reminder and a 5-minute "
      "after-reminder over one day: fifteen alerts by fire date. Sunrise has no settings.",
      "RFC 0003 §4.3 Candidates; §4.4's arithmetic example counts fifteen alerts a day.",
      MAKKAH, makkah(), ALL_THREE,
      q_schedule("2026-06-02T00:00:00+03:00", "2026-06-03T00:00:00+03:00"))

    v("alerts.schedule.half-open-range",
      "The range starts at Dhuhr and ends at Asr: Dhuhr's at-time alert at the start is in, "
      "Asr's at-time alert at the end is out, and the reminders between are in.",
      "RFC 0003 §4.3: the fire-date range [start, end) is half-open.",
      MAKKAH, makkah(), ALL_THREE,
      q_schedule("2026-06-02T12:19:00+03:00", "2026-06-02T15:35:00+03:00"))

    v("alerts.schedule.reminders-of-events-outside-the-range",
      "A short range holds only Dhuhr's before-reminder, though Dhuhr is after the range "
      "(alerts.schedule.after-reminder-of-an-earlier-prayer is the other direction).",
      "RFC 0003 §4.3 Candidates: the query reaches before and after the range to include "
      "after-reminders of earlier prayers and before-reminders of later ones.",
      MAKKAH, makkah(), ALL_THREE,
      q_schedule("2026-06-02T12:05:00+03:00", "2026-06-02T12:15:00+03:00"))
    v("alerts.schedule.after-reminder-of-an-earlier-prayer",
      "The range holds only Isha's after-reminder at 20:35; Isha at 20:30 is before it.",
      "RFC 0003 §4.3 Candidates.",
      MAKKAH, makkah(), ALL_THREE,
      q_schedule("2026-06-02T20:31:00+03:00", "2026-06-02T20:40:00+03:00"))

    two_hours = {"kinds": {"fajr": every(before=2 * HOUR), "isha": every(after=2 * HOUR)}}
    v("alerts.schedule.offsets-at-the-maximum",
      "Fajr's before-reminder and Isha's after-reminder are exactly maximumReminderOffset (two "
      "hours) away from their prayers, which the planner accepts: 02:11 and 22:30.",
      "RFC 0003 §4.3 Errors 3: an offset may equal maximumReminderOffset.",
      MAKKAH, makkah(), two_hours,
      q_schedule("2026-06-02T00:00:00+03:00", "2026-06-03T00:00:00+03:00"))
    v("alerts.schedule.offset-at-the-maximum-on-the-range-end",
      "The range ends at 02:11, the fire date of Fajr's two-hour before-reminder: the "
      "reminder is at the excluded end, so the range holds no alert.",
      "RFC 0003 §4.3: the fire-date range [start, end) excludes its end.",
      MAKKAH, makkah(), two_hours,
      q_schedule("2026-06-02T00:00:00+03:00", "2026-06-02T02:11:00+03:00"))
    v("alerts.schedule.after-reminder-from-the-query-start",
      "The range starts at 22:30, exactly two hours after Isha. Isha is read at the query's "
      "first instant (start − m), and its two-hour after-reminder fires at the range's start, "
      "which is included.",
      "RFC 0003 §4.3 Candidates: events(from: start − m, through: end + m) includes its start.",
      MAKKAH, makkah(), two_hours,
      q_schedule("2026-06-02T22:30:00+03:00", "2026-06-03T00:00:00+03:00"))
    v("alerts.schedule.before-reminder-from-near-the-query-end",
      "The range ends at 02:12. Fajr at 04:11 is a minute inside the query's end (end + m), "
      "and its two-hour before-reminder at 02:11 is in the range.",
      "RFC 0003 §4.3 Candidates: the query reaches m past the range's end.",
      MAKKAH, makkah(), two_hours,
      q_schedule("2026-06-02T00:00:00+03:00", "2026-06-02T02:12:00+03:00"))

    edinburgh_settings = {"kinds": {
        "isha": every(before=30 * MIN, after=15 * MIN),
        "fajr": every(before=HOUR),
    }}
    v("alerts.schedule.isha-after-midnight-keeps-its-day",
      "In Edinburgh at midsummer, 21 June's Isha is at 00:15 on the 22nd. Its before-reminder "
      "at 23:45, its alert and its after-reminder at 00:30 all belong to 21 June. The 22nd's "
      "Fajr reminder at 01:35 belongs to the 22nd.",
      "RFC 0003 §4.2: the identity's day is the event's owning day, even after midnight "
      "(RFC 0001 §4.3).",
      EDINBURGH, edinburgh(), edinburgh_settings,
      q_schedule("2026-06-21T22:00:00+01:00", "2026-06-22T03:00:00+01:00"))

    kazan_settings = {"kinds": {"fajr": every(before=15 * MIN), "isha": every(after=10 * MIN)}}
    v("alerts.schedule.fajr-before-midnight-belongs-to-the-next-day",
      "In Kazan under the middle-of-the-night rule, 20 June's Fajr is at 23:45 on the 19th, the "
      "instant of the 19th's Isha. Fajr's alerts belong to 20 June though they fire on the "
      "19th, and at 23:45 the 19th's Isha alert comes first.",
      "RFC 0003 §4.2 (owning days; order by day, then prayer, then kind); "
      "Vectors/calculation/owning-days.json for the instants.",
      KAZAN, KAZAN_SOURCE, kazan_settings,
      q_schedule("2026-06-19T23:00:00+03:00", "2026-06-20T00:30:00+03:00"))

    jumuah = {"kinds": {"dhuhr": every(before=10 * MIN)},
              "jumuah": every(before=45 * MIN, sound={"named": "jumuah.caf"},
                              beforeSound="none")}
    friday = makkah(changes={"2026-06-05": {"observances": {"dhuhr": "jumuah"}}})
    v("alerts.schedule.jumuah-has-its-own-settings",
      "Friday 5 June declares Jumu'ah: its Dhuhr uses the Jumu'ah settings (45-minute "
      "reminder, a named sound, a silent reminder). Thursday's Dhuhr uses Dhuhr's.",
      "RFC 0003 §4.1: settings are asked per subject, whose observance comes from the event.",
      MAKKAH, friday, jumuah,
      q_schedule("2026-06-04T00:00:00+03:00", "2026-06-06T00:00:00+03:00"))
    v("alerts.schedule.an-ordinary-friday-is-dhuhr",
      "The same settings on a Friday whose timetable declares nothing: Dhuhr's settings apply.",
      "RFC 0003 §4.1; RFC 0001 §4.3 rule 11: a Friday is a date, Jumu'ah is declared.",
      MAKKAH, makkah(), jumuah,
      q_schedule("2026-06-05T00:00:00+03:00", "2026-06-06T00:00:00+03:00"))

    by_day = {"kinds": {"fajr": every(), "isha": every()},
              "days": {"2026-06-03": {"kinds": {"fajr": every(before=45 * MIN),
                                                "isha": every(after=20 * MIN)}}}}
    v("alerts.schedule.settings-can-depend-on-the-day",
      "One day has its own settings (a reminder before Fajr, after Isha); the days around it "
      "use the usual ones.",
      "RFC 0003 §4.1: the subject carries its owning day.",
      MAKKAH, makkah(), by_day,
      q_schedule("2026-06-02T12:00:00+03:00", "2026-06-04T12:00:00+03:00"))

    ties = {"kinds": {"maghrib": every(at_time=False, after=45 * MIN),
                      "isha": every(before=45 * MIN)}}
    v("alerts.schedule.equal-fire-dates-by-identity",
      "Maghrib's 45-minute after-reminder and Isha's 45-minute before-reminder both fire at "
      "19:45: Maghrib's comes first, by prayer order.",
      "RFC 0003 §4.2 Order: fire date, then identity (day, prayer, kind).",
      MAKKAH, makkah(), ties,
      q_schedule("2026-06-02T19:00:00+03:00", "2026-06-02T21:00:00+03:00"))

    sunrise = {"kinds": {"sunrise": every(before=20 * MIN, sound="none"),
                         "fajr": every(sound={"named": "fajr.caf"})}}
    v("alerts.schedule.sunrise-alerts-and-sounds",
      "Sunrise can have alerts too (here a silent alert and a reminder 20 minutes before), and "
      "each alert carries the sound of its kind.",
      "RFC 0003 §4.1: subjects are any PrayerKind; each kind has its own sound.",
      MAKKAH, makkah(), sunrise,
      q_schedule("2026-06-02T00:00:00+03:00", "2026-06-02T12:00:00+03:00"))

    v("alerts.schedule.end-before-start",
      "An end before the start counts as the start: no alerts, and an empty requested range.",
      "RFC 0003 §4.3.",
      MAKKAH, makkah(), ALL_THREE,
      q_schedule("2026-06-02T12:00:00+03:00", "2026-06-02T11:00:00+03:00"))

    v("alerts.schedule.no-settings-no-alerts",
      "Settings that are nil for every prayer: no alerts and no gaps, though the timetable "
      "has a missing day in range.",
      "RFC 0003 §4.3: a gap of a prayer whose settings are nil makes no alert gap.",
      MAKKAH, makkah(changes={"2026-06-03": None}), {"kinds": {}},
      q_schedule("2026-06-02T00:00:00+03:00", "2026-06-05T00:00:00+03:00"))


def gap_vectors():
    v = lambda *a, **k: alert_vector("gaps", GAPS, *a, **k)
    no_isha = makkah(changes={"2026-06-03": {"drop": ["isha"]}})
    isha_all = {"kinds": {"isha": every(before=15 * MIN, after=10 * MIN),
                          "maghrib": every(), "fajr": every()}}
    v("alerts.gaps.missing-isha-per-kind",
      "3 June publishes no Isha, so Isha may fall anywhere from Maghrib (19:00) to the next "
      "Fajr (04:11). Isha's alert is unknown in that interval, its 15-minute before-reminder "
      "15 minutes earlier, and its 10-minute after-reminder 10 minutes later.",
      "RFC 0003 §4.3 Gaps: an unknown Isha makes its before-reminder unknown earlier than its "
      "alert; RFC 0001 §4.6 missing-event windows.",
      MAKKAH, no_isha, isha_all,
      q_schedule("2026-06-03T00:00:00+03:00", "2026-06-05T00:00:00+03:00"))
    v("alerts.gaps.no-alerts-for-the-missing-prayer",
      "The same missing Isha, with no settings for Isha: no alert gap, and the other alerts "
      "are unaffected.",
      "RFC 0003 §4.3: missing data for a prayer the app doesn't alert never shortens coverage.",
      MAKKAH, no_isha, {"kinds": {"maghrib": every(), "fajr": every(before=30 * MIN)}},
      q_schedule("2026-06-03T00:00:00+03:00", "2026-06-05T00:00:00+03:00"))

    missing_day = makkah(changes={"2026-06-04": None})
    v("alerts.gaps.missing-day",
      "No row for 4 June: every kind of the day may fall from its midnight to the 5th's Fajr. "
      "The at-time gap lists the five alerted prayers; Fajr's 30-minute before-reminder is "
      "unknown from 23:30 on the 3rd.",
      "RFC 0003 §4.3; RFC 0001 §4.6 (an unavailable day's window).",
      MAKKAH, missing_day, {"kinds": {"fajr": every(before=30 * MIN), "dhuhr": every(),
                                      "asr": every(), "maghrib": every(), "isha": every()}},
      q_schedule("2026-06-03T00:00:00+03:00", "2026-06-06T00:00:00+03:00"))

    friday_no_dhuhr = makkah(changes={"2026-06-05": {"drop": ["dhuhr"]}})
    v("alerts.gaps.friday-dhuhr-asks-both-observances",
      "Friday 5 June publishes no Dhuhr. The source might have declared Jumu'ah, so both "
      "settings count: the at-time gaps coincide and merge, and the before-reminder is "
      "unknown 10 minutes (ordinary) and 45 minutes (Jumu'ah) before the window.",
      "RFC 0003 §4.3 Gaps: .ordinary, and .jumuah too for Dhuhr on a Friday.",
      MAKKAH, friday_no_dhuhr, {"kinds": {"dhuhr": every(before=10 * MIN)},
                                "jumuah": every(before=45 * MIN)},
      q_schedule("2026-06-05T00:00:00+03:00", "2026-06-06T00:00:00+03:00"))

    no_sunrise = makkah(changes={"2026-06-02": {"drop": ["sunrise"]}})
    v("alerts.gaps.missing-sunrise-without-sunrise-alerts",
      "A missing sunrise makes no alert gap when sunrise has no alerts.",
      "RFC 0003 §4.3.",
      MAKKAH, no_sunrise, AT_TIME_ONLY,
      q_schedule("2026-06-02T00:00:00+03:00", "2026-06-03T00:00:00+03:00"))
    v("alerts.gaps.missing-sunrise-with-sunrise-alerts",
      "With a sunrise alert, the missing sunrise is an at-time gap from Fajr to Dhuhr.",
      "RFC 0003 §4.3; RFC 0001 §4.6.",
      MAKKAH, no_sunrise, {"kinds": {"sunrise": every(), "fajr": every()}},
      q_schedule("2026-06-02T00:00:00+03:00", "2026-06-03T00:00:00+03:00"))

    expired = makkah(last="2026-06-03")
    v("alerts.gaps.expired-timetable",
      "The timetable ends on 3 June. Each later day is unknown from its midnight, so the "
      "gaps start at the 4th's midnight, and Fajr's 30-minute reminder 30 minutes before it.",
      "RFC 0003 §4.3; RFC 0001 §4.6 (unavailable days, one gap per day).",
      MAKKAH, expired, {"kinds": {"fajr": every(before=30 * MIN), "isha": every()}},
      q_schedule("2026-06-03T00:00:00+03:00", "2026-06-05T12:00:00+03:00"))

    v("alerts.gaps.clipped-to-the-range",
      "The range ends at 23:00 on 3 June, inside the missing Isha's window: the gaps end at "
      "the range's end.",
      "RFC 0003 §4.3: each interval is clipped to the requested range.",
      MAKKAH, no_isha, isha_all,
      q_schedule("2026-06-03T12:00:00+03:00", "2026-06-03T23:00:00+03:00"))


def plan_vectors():
    v = lambda *a, **k: alert_vector("plans", PLANS, *a, **k)
    fourteen = ("2026-06-01T00:00:00+03:00", "2026-06-15T00:00:00+03:00")
    d7 = v("alerts.plan.d7-two-complete-days-and-eight-days-at-time",
           "RFC 0003 §4.4's arithmetic example: five prayers, each with an at-time alert, a "
           "10-minute before- and a 5-minute after-reminder; now at midnight; the default "
           "budget (60 requests, two near-term days, a 14-day horizon). The two near-term days "
           "reserve 30 requests and the other 30 go to the at-time alerts of the next six days: "
           "eight days of at-time alerts, two of reminders. Coverage ends at the third day's "
           "first reminder; at-time coverage runs to the ninth day's Fajr.",
           "RFC 0003 §4.4, the arithmetic example: 30 near-term requests and 30 later at-time "
           "requests make eight days of at-time alerts and two days of reminders.",
           MAKKAH, makkah(), ALL_THREE, q_plan(*fourteen, now=fourteen[0]))
    assert len(d7["alerts"]) == 60
    assert d7["coveredUntil"] == "2026-06-03T04:01:00+03:00", d7["coveredUntil"]
    assert d7["coverageByKind"] == {"atTime": "2026-06-09T04:11:00+03:00",
                                    "before": "2026-06-03T04:01:00+03:00",
                                    "after": "2026-06-03T04:16:00+03:00"}, d7["coverageByKind"]

    v("alerts.plan.insufficient-near-term-capacity",
      "The same fixture with a budget of 20: the 30 near-term alerts don't fit, so the first "
      "20 are kept in order and nothing later is selected. Coverage ends at the first omitted "
      "alert, 2 June's Dhuhr after-reminder; each kind's coverage ends at its own first "
      "omitted alert.",
      "RFC 0003 §4.4 Selection 1 (more near-term alerts than maxPending: the first are kept and "
      "nothing else is selected) and Coverage (a kind's cutoff is its first alert not selected).",
      MAKKAH, makkah(), ALL_THREE, q_plan(*fourteen, now=fourteen[0], maxPending=20))

    ties = {"kinds": {"maghrib": every(after=45 * MIN), "isha": every(before=45 * MIN)}}
    v("alerts.plan.equal-fire-dates-at-the-budget-edge",
      "Maghrib's after-reminder and Isha's before-reminder both fire at 19:45, and the budget "
      "of two ends between them. Identity order keeps Maghrib's; Isha's is the first omitted "
      "alert, so coverage ends at 19:45 though an alert at 19:45 was selected.",
      "RFC 0003 §4.2 Order (the canonical logical identifier breaks equal-time ties), §4.4.",
      MAKKAH, makkah(), ties,
      q_plan("2026-06-02T19:00:00+03:00", "2026-06-03T00:00:00+03:00",
             now="2026-06-02T19:00:00+03:00", maxPending=2))

    edinburgh_settings = {"kinds": {"isha": every(before=30 * MIN, after=15 * MIN)}}
    v("alerts.plan.reminders-across-midnight-keep-the-evening",
      "Edinburgh at 23:00 on 21 June, with a one-hour near-term window ending at midnight. The "
      "Isha before-reminder at 23:45 is near-term; Isha's alert at 00:15 is selected as a later "
      "at-time alert; its after-reminder at 00:30 is omitted. All three belong to 21 June.",
      "RFC 0003 §4.2 (owning days), §4.4 (reservation, at-time fill).",
      EDINBURGH, edinburgh(), edinburgh_settings,
      q_plan("2026-06-21T23:00:00+01:00", "2026-06-24T00:00:00+01:00",
             now="2026-06-21T23:00:00+01:00", nearTermWindow=HOUR))

    v("alerts.plan.horizon-clips-the-range",
      "A 14-day range with a 3-day horizon: nothing after the third day can be selected, so "
      "at-time coverage ends at the horizon, not at an omitted alert.",
      "RFC 0003 §4.4 Effective range: [now, E) with E = max(now, min(requestedRange.end, "
      "now + horizon)).",
      MAKKAH, makkah(), ALL_THREE, q_plan(*fourteen, now=fourteen[0], horizon=3 * DAY))
    v("alerts.plan.near-window-longer-than-the-horizon",
      "A five-day near-term window with a one-day horizon: the window is clipped to the "
      "horizon, which ends coverage of every kind.",
      "RFC 0003 §4.4 Effective range: N = min(now + nearTermWindow, E), so a window longer than "
      "the horizon can't extend the plan.",
      MAKKAH, makkah(), ALL_THREE,
      q_plan(*fourteen, now=fourteen[0], nearTermWindow=5 * DAY, horizon=DAY))

    v("alerts.plan.range-starts-after-now",
      "The range starts at noon, twelve hours after now: alerts from noon are selected, but "
      "nothing is known before noon, so every cutoff is now.",
      "RFC 0003 §4.4 Coverage: when the requested range starts after now, nothing is known "
      "before its start, so every cutoff is now.",
      MAKKAH, makkah(), ALL_THREE,
      q_plan("2026-06-01T12:00:00+03:00", "2026-06-03T00:00:00+03:00",
             now="2026-06-01T00:00:00+03:00"))
    v("alerts.plan.range-ends-before-now",
      "A range that ended before now: an empty effective range, no alerts, coverage at now.",
      "RFC 0003 §4.4 Effective range: a requested range that ends at or before now gives an "
      "empty effective range and an empty plan.",
      MAKKAH, makkah(), ALL_THREE,
      q_plan("2026-06-01T00:00:00+03:00", "2026-06-03T00:00:00+03:00",
             now="2026-06-05T00:00:00+03:00"))
    v("alerts.plan.range-ends-at-now",
      "A range that ends exactly at now is empty too.",
      "RFC 0003 §4.4 Effective range: a range that ends at or before now gives an empty plan.",
      MAKKAH, makkah(), ALL_THREE,
      q_plan("2026-06-01T00:00:00+03:00", "2026-06-03T00:00:00+03:00",
             now="2026-06-03T00:00:00+03:00"))

    missing_isha_1 = makkah(changes={"2026-06-01": {"drop": ["isha"]}})
    isha_settings = {"kinds": {k: every(before=15 * MIN, after=10 * MIN) for k in FIVE}}
    v("alerts.plan.past-only-gap",
      "1 June's Isha is missing, but now is 06:00 on the 2nd, after every interval that gap "
      "makes: it doesn't shorten coverage. The range starts at midnight, as an in-process "
      "caller's would, and alerts before now aren't selected.",
      "RFC 0003 §4.4 Coverage: a gap entirely before now changes nothing.",
      MAKKAH, missing_isha_1, isha_settings,
      q_plan("2026-06-01T00:00:00+03:00", "2026-06-04T00:00:00+03:00",
             now="2026-06-02T06:00:00+03:00", nearTermWindow=DAY))
    v("alerts.plan.gap-containing-now",
      "At 01:00 on 2 June, 1 June's Isha may still be to come: every kind's interval contains "
      "now, so coverage is now.",
      "RFC 0003 §4.4 Coverage: a gap that contains now gives now.",
      MAKKAH, missing_isha_1, isha_settings,
      q_plan("2026-06-01T00:00:00+03:00", "2026-06-04T00:00:00+03:00",
             now="2026-06-02T01:00:00+03:00", nearTermWindow=DAY))

    missing_isha_3 = makkah(changes={"2026-06-03": {"drop": ["isha"]}})
    one_hour = {"kinds": {"isha": every(before=HOUR, after=20 * MIN), "maghrib": every(),
                          "fajr": every()}}
    v("alerts.plan.coverage-differs-by-kind",
      "3 June publishes no Isha; the budget holds everything. Before-reminder coverage ends "
      "at 18:00, an hour before the window opens at Maghrib; at-time coverage runs to 19:00 "
      "and after-reminder coverage to 19:20. Overall coverage is the earliest, 18:00.",
      "RFC 0003 §4.4 Coverage: each kind's cutoff uses its own offsets, so an unknown future "
      "prayer that hides a before-reminder doesn't shorten the at-time coverage.",
      MAKKAH, missing_isha_3, one_hour,
      q_plan("2026-06-02T00:00:00+03:00", "2026-06-06T00:00:00+03:00",
             now="2026-06-02T00:00:00+03:00", maxPending=200, nearTermWindow=5 * DAY))

    expired = makkah(last="2026-06-03")
    v("alerts.plan.expired-timetable",
      "The timetable ends on 3 June: every known alert fits, and coverage ends where the "
      "first unknown day's reminder could fall (Fajr's 30-minute reminder, 23:30 on the 3rd); "
      "at-time coverage ends at the 4th's midnight.",
      "RFC 0003 §1 (a missing prayer time never becomes an alert, and it shortens the coverage "
      "the planner reports), §4.4 Coverage.",
      MAKKAH, expired, {"kinds": {"fajr": every(before=30 * MIN), "isha": every()}},
      q_plan("2026-06-02T00:00:00+03:00", "2026-06-09T00:00:00+03:00",
             now="2026-06-02T00:00:00+03:00"))

    v("alerts.plan.zero-budget",
      "A budget of zero selects nothing; each kind's coverage ends at its first alert.",
      "RFC 0003 §4.4.",
      MAKKAH, makkah(), ALL_THREE,
      q_plan("2026-06-02T00:00:00+03:00", "2026-06-04T00:00:00+03:00",
             now="2026-06-02T00:00:00+03:00", maxPending=0))
    v("alerts.plan.negative-budget-counts-as-zero",
      "A negative horizon counts as zero: the effective range is empty, so nothing is selected "
      "and every kind's coverage is now.",
      "RFC 0003 §4.4: negative budget values count as zero.",
      MAKKAH, makkah(), ALL_THREE,
      q_plan("2026-06-02T00:00:00+03:00", "2026-06-04T00:00:00+03:00",
             now="2026-06-02T00:00:00+03:00", maxPending=-5, nearTermWindow=-60,
             horizon=-60))
    v("alerts.plan.negative-max-pending-counts-as-zero",
      "A negative allowance with the default window and horizon selects nothing, like an "
      "allowance of zero: each kind's coverage ends at its first alert.",
      "RFC 0003 §4.4: negative budget values count as zero.",
      MAKKAH, makkah(), ALL_THREE,
      q_plan("2026-06-02T00:00:00+03:00", "2026-06-04T00:00:00+03:00",
             now="2026-06-02T00:00:00+03:00", maxPending=-5))
    v("alerts.plan.negative-near-term-window-counts-as-zero",
      "A negative near-term window reserves nothing: the allowance goes to at-time alerts, and "
      "every reminder is left out, so reminder coverage ends at the first one.",
      "RFC 0003 §4.4: negative budget values count as zero; the near-term window is [now, N).",
      MAKKAH, makkah(), ALL_THREE,
      q_plan("2026-06-02T00:00:00+03:00", "2026-06-04T00:00:00+03:00",
             now="2026-06-02T00:00:00+03:00", nearTermWindow=-60))

    fajr_two = {"kinds": {"fajr": every(before=30 * MIN)}}
    v("alerts.plan.later-reminders-stay-out-with-room-left",
      "Fajr only, with a reminder, over 14 days: the plan has room for all 28 alerts, yet "
      "after the two near-term days it selects at-time alerts only. Before-reminder coverage "
      "ends at the third day's reminder.",
      "RFC 0003 §4.4 Selection 2: later reminders are never selected; they stay in the "
      "AlertSchedule for the in-process engine.",
      MAKKAH, makkah(), fajr_two, q_plan(*fourteen, now=fourteen[0]))

    v("alerts.plan.nothing-enabled",
      "No prayer has settings: an empty plan whose coverage is the whole effective range, "
      "with no kind listed.",
      "RFC 0003 §4.4: coveredUntil is the effective range's end when no kind is present.",
      MAKKAH, makkah(), {"kinds": {}}, q_plan(*fourteen, now=fourteen[0]))

    v("alerts.plan.now-between-alerts",
      "Planning at 12:20 on 2 June: Dhuhr's alert (12:19) has passed and isn't selected, its "
      "after-reminder (12:24) is the first request, and the near-term window ends at 12:20 two "
      "days later.",
      "RFC 0003 §4.4: only fire dates in [now, E) can be selected.",
      MAKKAH, makkah(), ALL_THREE,
      q_plan("2026-06-02T12:00:00+03:00", "2026-06-09T00:00:00+03:00",
             now="2026-06-02T12:20:00+03:00"))


def handled_vectors():
    v = lambda *a, **k: alert_vector("handled", HANDLED, *a, **k)
    start_ = "2026-06-02T15:00:00+03:00"
    end_ = "2026-06-02T21:00:00+03:00"
    now = "2026-06-02T15:15:00+03:00"
    occurrence = {"id": "2026-06-02/asr/atTime", "fireDate": "2026-06-02T15:35:00+03:00"}
    provenance = "RFC 0003 §10.3 (#18): exclude every exact occurrence supplied by the caller."

    def query(instant=now, excluded=None, **budget):
        value = q_plan(start_, end_, instant, **budget)
        value["excluding"] = [occurrence] if excluded is None else excluded
        return value

    result = v("alerts.handled.rollback-does-not-spend-capacity",
               "Asr was handled and is explicitly excluded after a clock rollback to 15:15. "
               "The allowance of one selects Maghrib, not Asr; coverage ends at Isha.",
               provenance, MAKKAH, makkah(), AT_TIME_ONLY, query(maxPending=1))
    assert [a["id"] for a in result["alerts"]] == ["2026-06-02/maghrib/atTime"]
    assert result["coveredUntil"] == "2026-06-02T20:30:00+03:00"

    only_asr = {"kinds": {"asr": every()}}
    result = v("alerts.handled.all-resolved-with-no-budget",
               "Only Asr is enabled and it is excluded. Even with no request allowance, "
               "the whole effective range is complete: no pending alert remains to omit.",
               provenance, MAKKAH, makkah(), only_asr, query(maxPending=0))
    assert result["alerts"] == [] and result["omitted"] == []
    assert result["coveredUntil"] == end_

    v("alerts.handled.at-fire-date-excludes",
      "The planning instant is exactly Asr's fire date. An explicit excluded occurrence "
      "isn't selected, even though an alert at now is otherwise in the effective range.",
      provenance, MAKKAH, makkah(), only_asr, query(instant=occurrence["fireDate"]))
    v("alerts.handled.early-window-rollback-excludes",
      "Asr was reported a second early, delivered at 15:35, and the clock returned to "
      "15:34:59.500. The caller's prior-report snapshot excludes this occurrence even "
      "though the planning instant is after the report time; the planner doesn't compare it.",
      provenance, MAKKAH, makkah(), only_asr,
      query(instant="2026-06-02T15:34:59.500+03:00"))

    moved = makkah(changes={"2026-06-02": {"times": {**MAKKAH_TIMES, "asr": "15:40"}}})
    v("alerts.handled.changed-fire-date-is-new-occurrence",
      "The caller excludes Asr at 15:35, but Asr is recalculated to 15:40. The same "
      "logical identity at the new fire date remains selectable.",
      provenance, MAKKAH, moved, only_asr, query())
    v("alerts.handled.another-namespace-does-not-exclude",
      "An excluded Asr with the same owning day, kind and fire date in another namespace "
      "doesn't exclude this schedule's Asr.",
      provenance, MAKKAH, makkah(), only_asr,
      query(excluded=[{**occurrence, "namespace": "other"}]))

    before = {"id": "2026-06-02/asr/before", "fireDate": "2026-06-02T15:25:00+03:00"}
    v("alerts.handled.reminder-leaves-room-for-at-time",
      "Asr's before-reminder is excluded, its at-time alert isn't. A budget of one "
      "selects the at-time alert with complete coverage of both kinds to 21:00.",
      provenance, MAKKAH, makkah(), {"kinds": {"asr": every(before=600)}},
      query(excluded=[before], maxPending=1))
    v("alerts.handled.source-gap-still-shortens-coverage",
      "Asr is now missing from the source. Its excluded old occurrence resolves no source "
      "gap: an unknown changed fire date could still be ahead, so coverage ends at now.",
      provenance, MAKKAH, makkah(changes={"2026-06-02": {"drop": ["asr"]}}),
      only_asr, query())
    v("alerts.handled.later-fill-does-not-spend-capacity",
      "With no near-term window, Asr is excluded before the at-time fill spends its "
      "allowance of one on Maghrib; Isha ends the coverage.",
      provenance, MAKKAH, makkah(), AT_TIME_ONLY, query(maxPending=1, nearTermWindow=0))


def retained_vectors():
    v = lambda *a, **k: alert_vector("retained", RETAINED, *a, **k)
    start_ = "2026-06-02T15:00:00+03:00"
    end_ = "2026-06-02T21:00:00+03:00"
    early = "2026-06-02T15:34:59+03:00"
    back = "2026-06-02T15:34:59.500+03:00"
    expiry = "2026-06-03T15:34:59+03:00"
    settings = {"kinds": {"asr": every()}}
    provenance = "RFC 0003 §4.6/§10.2–§10.3: the engine owns retained notification exclusions."

    def query(now, steps):
        value = q_plan(start_, end_, now)
        value["engineSteps"] = steps
        return value

    v("alerts.retained.ordinary-checks-keep-the-mark",
      "Asr is reported a second early. A clock-change mark half a second before its fire "
      "date excludes it across an ordinary update and resync; neither reports Asr again.",
      provenance, MAKKAH, makkah(), settings, query(back, [
          {"action": "update", "now": early}, {"action": "mark", "now": back},
          {"action": "update"}, {"action": "resync"}]))
    v("alerts.retained.marking-never-checks-due-alerts",
      "The engine has Asr in its schedule but hasn't reported it. Marking at a second "
      "before Asr doesn't check due alerts or exclude its future system request.",
      provenance, MAKKAH, makkah(), settings, query(early, [
          {"action": "update", "now": "2026-06-02T15:34:00+03:00"},
          {"action": "mark", "now": early}]))
    v("alerts.retained.a-new-early-report-remains-eligible",
      "An explicit clock-change mark precedes Asr's first early report. The subsequent "
      "resync reports it, while a plan half a second before its fire date still includes it.",
      provenance, MAKKAH, makkah(), settings, query(back, [
          {"action": "update", "now": "2026-06-02T15:34:00+03:00"},
          {"action": "mark", "now": early}, {"action": "resync"},
          {"action": "idle", "now": back}]))
    v("alerts.retained.query-expires-without-another-check",
      "Asr is reported and marked, then the clock reaches exactly one day after its "
      "report without another update or resync. Querying ignores the expired mark.",
      provenance, MAKKAH, makkah(), settings, query(expiry, [
          {"action": "update", "now": early}, {"action": "mark", "now": back},
          {"action": "idle", "now": expiry}]))
    v("alerts.retained.a-relaunch-starts-with-no-exclusions",
      "Asr is reported and marked before a relaunch. The new engine has no report or "
      "mark to restore; a future Asr remains eligible. Report history records the old engine.",
      provenance, MAKKAH, makkah(), settings, query(back, [
          {"action": "update", "now": early}, {"action": "mark", "now": back},
          {"action": "relaunch"}]))


def error_vectors():
    v = lambda *a, **k: alert_vector("errors", ERRORS, *a, **k)
    one_day = q_schedule("2026-06-02T00:00:00+03:00", "2026-06-03T00:00:00+03:00")
    v("alerts.errors.empty-namespace", "An empty namespace is invalid.",
      "RFC 0003 §4.2 Namespaces, §4.3 Errors 1.", MAKKAH, makkah(), ALL_THREE, one_day,
      namespace="")
    v("alerts.errors.namespace-with-a-slash", "A namespace can't contain a slash.",
      "RFC 0003 §4.2 Namespaces, §4.3 Errors 1.", MAKKAH, makkah(), ALL_THREE, one_day,
      namespace="a/b")
    v("alerts.errors.namespace-checked-first",
      "An invalid namespace is reported before an invalid maximum offset.",
      "RFC 0003 §4.3 Errors (order).", MAKKAH, makkah(), ALL_THREE, one_day, namespace="",
      maximum=-1)
    v("alerts.errors.negative-maximum-offset", "A negative maximumReminderOffset is invalid.",
      "RFC 0003 §4.3 Errors 2.", MAKKAH, makkah(), ALL_THREE, one_day, maximum=-60)
    v("alerts.errors.maximum-offset-above-the-limit",
      "A maximumReminderOffset longer than seven days is invalid.",
      "RFC 0003 §4.3 Errors 2.", MAKKAH, makkah(), ALL_THREE, one_day, maximum=7 * DAY + 1)
    v("alerts.errors.maximum-offset-at-the-limit",
      "Seven days exactly is accepted.",
      "RFC 0003 §4.3 Errors 2.", MAKKAH, makkah(), ALL_THREE, one_day, maximum=7 * DAY)
    v("alerts.errors.maximum-offset-checked-before-settings",
      "An invalid maximum is reported before any settings are asked.",
      "RFC 0003 §4.3 Errors (order).", MAKKAH, makkah(),
      {"kinds": {"dhuhr": every(before=0)}}, one_day, maximum=-1)
    v("alerts.errors.zero-offset", "A before-reminder of zero isn't positive.",
      "RFC 0003 §4.3 Errors 3: an offset that isn't positive is rejected.", MAKKAH, makkah(),
      {"kinds": {"dhuhr": every(before=0)}}, one_day)
    v("alerts.errors.negative-offset", "A negative after-reminder is rejected.",
      "RFC 0003 §4.3 Errors 3.", MAKKAH, makkah(), {"kinds": {"asr": every(after=-300)}},
      one_day)
    v("alerts.errors.offset-above-the-maximum",
      "A before-reminder longer than maximumReminderOffset is rejected.",
      "RFC 0003 §4.3 Errors 3.", MAKKAH, makkah(),
      {"kinds": {"fajr": every(before=2 * HOUR + 1)}}, one_day)
    v("alerts.errors.offset-at-the-maximum-is-accepted",
      "An after-reminder exactly maximumReminderOffset long is accepted.",
      "RFC 0003 §4.3 Errors 3.", MAKKAH, makkah(),
      {"kinds": {"isha": every(after=30 * MIN)}}, one_day, maximum=30 * MIN)
    v("alerts.errors.first-subject-in-events-order",
      "Two prayers have bad offsets; the first known event in events order (the query's "
      "first Isha, the evening before the range) is reported, before-reminder first.",
      "RFC 0003 §4.3 Errors 3 (subjects in events order, before before after).", MAKKAH,
      makkah(), {"kinds": {"isha": every(before=0, after=0), "fajr": every(after=0)}}, one_day,
      maximum=6 * HOUR)
    v("alerts.errors.jumuah-gap-subject",
      "Friday 5 June publishes no Dhuhr, and the Jumu'ah settings have a zero reminder: the "
      "gap's .jumuah subject is rejected.",
      "RFC 0003 §4.3 Errors 3 (a Friday's Dhuhr gap asks both observances).", MAKKAH,
      makkah(changes={"2026-06-05": {"drop": ["dhuhr"]}}),
      {"kinds": {"dhuhr": every(before=600)}, "jumuah": every(before=0)},
      q_schedule("2026-06-05T11:00:00+03:00", "2026-06-05T13:00:00+03:00"))
    v("alerts.errors.gap-subject-ordinary-before-jumuah",
      "Both the ordinary and the Jumu'ah settings for Friday's missing Dhuhr have bad "
      "reminders: the ordinary subject is asked first and reported.",
      "RFC 0003 §4.3 Errors 3 (gap subjects, .ordinary before .jumuah).", MAKKAH,
      makkah(changes={"2026-06-05": {"drop": ["dhuhr"]}}),
      {"kinds": {"dhuhr": every(before=-1)}, "jumuah": every(before=0)},
      q_schedule("2026-06-05T11:00:00+03:00", "2026-06-05T13:00:00+03:00"))
    v("alerts.errors.gap-subjects-are-checked-too",
      "A bad offset for a prayer that only a gap holds is rejected as well.",
      "RFC 0003 §4.3 Errors 3 (gap subjects follow the events).", MAKKAH,
      makkah(changes={"2026-06-02": {"drop": ["asr"]}}),
      {"kinds": {"asr": every(before=-1), "dhuhr": every()}},
      q_schedule("2026-06-02T13:00:00+03:00", "2026-06-02T14:00:00+03:00"))


# Reconciliation vectors -----------------------------------------------------------------------

RECON_FILES = {
    "apply": "Applying plans (RFC 0003 §4.5): a fresh install, unchanged requests, and the "
             "calls a batch makes.",
    "identity": "Stable identities (RFC 0003 §4.2, §4.5): changed times and offsets replace "
                "a request under the same identifier, never remove it first; occurrences "
                "differ by fire date.",
    "obsolete": "Obsolete requests (RFC 0003 §4.5 step 4): only owned requests the plan no "
                "longer wants are removed.",
    "namespaces": "Plan validation (RFC 0003 §4.5): a foreign plan or alert, including an "
                  "empty plan, and a repeated identity are rejected before any call.",
    "failures": "Failures and read-back (RFC 0003 §4.5): failed, ignored and dropped adds, a "
                "failed read-back, and alerts that fire before it. The report claims only "
                "what the read-back confirmed.",
    "authorization": "Authorization (RFC 0003 §4.5 step 1): without it nothing is added and "
                     "owned requests are removed; the scheduler never asks for it.",
    "housekeeping": "Delivered-notification retention (RFC 0003 §4.5 step 5), limited to the "
                    "owned prefix and namespace.",
    "pump": "The update pump (RFC 0003 §4.5): serialized batches, and overlapping applies "
            "reconciled toward the latest plan.",
    "deliver": "Delivering due alerts (RFC 0003 §4.5): posted at once unless pending or "
               "already delivered.",
    "center": "The center's alerts (RFC 0003 §4.5): an alert the center has gets one banner, "
              "whatever its lists say, and deliver posts the others unless it's too late.",
}

SCHEDULER = {"identifierPrefix": "salah.", "namespace": "prayers", "threadIdentifier": "prayers",
             "deliveredRetention": 2 * DAY}


def pend(rid, fire, title, body, thread="prayers"):
    return {"id": rid, "fireDate": fire, "title": title, "body": body, "thread": thread}


def rid(alert_id, namespace="prayers"):
    return f"salah.{namespace}/{alert_id}"


def a(alert_id, fire, namespace=None):
    alert = {"id": alert_id, "fireDate": fire}
    if namespace:
        alert["namespace"] = namespace
    return alert


def plan(alerts, covered, namespace="prayers"):
    return {"namespace": namespace, "coveredUntil": covered, "alerts": alerts}


def valid_plan(scheduler, plan_):
    namespace = scheduler["namespace"]
    ids = [x["id"] for x in plan_["alerts"]]
    return (plan_["namespace"] == namespace
            and all(x.get("namespace", namespace) == namespace for x in plan_["alerts"])
            and len(ids) == len(set(ids)))


def recon(file, vid, text, provenance, steps, center=None, scheduler=None, zone=RIYADH):
    scheduler = dict(scheduler or SCHEDULER)
    center = center or {}
    clock = Clock(t(steps[0]["now"]))
    model = Center(center, clock)
    memory = Memory()
    reports = []
    index = 0
    while index < len(steps):
        step = steps[index]
        group = [step]
        while index + len(group) < len(steps) and steps[index + len(group)].get("duringPrevious"):
            group.append(steps[index + len(group)])
        if step.get("late"):
            assert index, "a center is late with what came due since the step before"
            model.fall_behind(step["late"])
        clock.value = t(step["now"])
        clock.read_back = t(step["readBackAt"]) if "readBackAt" in step else None
        if step.get("restart"):
            memory = Memory()
        if step.get("lost"):
            model.lose(step["lost"])
        if step.get("cleared"):
            model.clear()
        if len(group) == 1:
            model.begin_batch()
            if "apply" in step:
                reports.append(apply_plan(scheduler, memory, model, step["apply"],
                                          step.get("wording", "v1")))
            else:
                reports.append(deliver_alerts(scheduler, memory, model, step["deliver"],
                                              step.get("wording", "v1")))
        else:
            # The first batch makes `suspendAtCall` calls. A plan that validation rejects never
            # enters the pump. If a valid plan arrived, the first batch finds it before its next
            # call, if it has one, and stops; every valid plan but the last is superseded, and
            # the last runs. An overlapping group never sets `readBackAt`.
            assert all("readBackAt" not in s for s in group), group
            later = []
            for step_ in group[1:]:
                rejected = apply_plan(scheduler, Memory(), Center({}, clock), step_["apply"], "v1") \
                    if not valid_plan(scheduler, step_["apply"]) else None
                later.append((step_, rejected))
            valid = [s for s, rejected in later if rejected is None]
            model.begin_batch(step["suspendAtCall"] if valid else None)
            first = apply_plan(scheduler, memory, model, step["apply"], step.get("wording", "v1"))
            if not valid:
                assert not first.get("superseded"), first
            reports.append(first)
            for step_, rejected in later:
                if rejected is not None:
                    reports.append(rejected)
                elif step_ is not valid[-1]:
                    reports.append({"superseded": True, "verifiedAt": clock.value,
                                    "confirmed": [], "failures": {},
                                    "confirmedCoveredUntil": None})
                else:
                    model.begin_batch()
                    reports.append(apply_plan(scheduler, memory, model, step_["apply"],
                                              step_.get("wording", "v1")))
        model.catch_up()
        index += len(group)
    model.pass_time(every_delivery=True)

    def report_json(r):
        if "error" in r:
            return {"error": r["error"]}
        if "posted" in r:
            return {"posted": [{"id": o["id"], "fireDate": iso(o["fireDate"], zone)} for o in r["posted"]],
                    "skipped": [{"id": o["id"], "fireDate": iso(o["fireDate"], zone)} for o in r["skipped"]],
                    "failures": dict(sorted(r["failures"].items()))}
        return {"superseded": r["superseded"], "verifiedAt": iso(r["verifiedAt"], zone),
                "confirmed": [{"id": o["id"], "fireDate": iso(o["fireDate"], zone)}
                              for o in r["confirmed"]],
                "failures": dict(sorted(r["failures"].items())),
                "confirmedCoveredUntil": (iso(r["confirmedCoveredUntil"], zone)
                                          if r["confirmedCoveredUntil"] else None)}

    def call_json(c):
        if isinstance(c, dict) and "fireDate" in c:
            return {"add": c["add"], "fireDate": iso(c["fireDate"], zone)}
        return c

    expected = {
        "reports": [report_json(r) for r in reports],
        "pending": [{"id": r.id, "fireDate": iso(r.fire, zone), "title": r.title, "body": r.body,
                     "thread": r.thread} for _, r in sorted(model.pending.items())],
        "delivered": [{"id": d, "date": iso(when, zone)} for d, when in model.delivered],
        "calls": [call_json(c) for c in model.calls],
    }
    if file == "center":
        expected["shown"] = model.shown
    inp = {"scheduler": scheduler, "center": center, "steps": steps}
    FILES.setdefault(("reconciliation", file), {"schemaVersion": 1,
                                                 "description": RECON_FILES[file], "vectors": []})
    FILES[("reconciliation", file)]["vectors"].append(
        {"id": vid, "description": text, "provenance": provenance, "input": inp,
         "expected": expected})
    return expected


D = "2026-06-02"
DHUHR = f"{D}T12:19:00+03:00"
DHUHR_BEFORE_10 = f"{D}T12:09:00+03:00"
DHUHR_BEFORE_15 = f"{D}T12:04:00+03:00"
DHUHR_AFTER = f"{D}T12:24:00+03:00"
ASR = f"{D}T15:35:00+03:00"
MAGHRIB = f"{D}T19:00:00+03:00"
ISHA = f"{D}T20:30:00+03:00"
MORNING = f"{D}T06:00:00+03:00"
COVER = "2026-06-04T00:00:00+03:00"

DHUHR_THREE = [a(f"{D}/dhuhr/before", DHUHR_BEFORE_10), a(f"{D}/dhuhr/atTime", DHUHR),
               a(f"{D}/dhuhr/after", DHUHR_AFTER)]


def reconciliation_vectors():
    recon("apply", "reconciliation.apply.fresh-install",
          "An empty center: the batch reads authorization, pending and delivered "
          "notifications, adds the three requests in plan order and reads them back. All "
          "three are confirmed, and confirmed coverage is the plan's.",
          "RFC 0003 §4.5 (the batch's calls, Requests, Matching, The report).",
          [{"apply": plan(DHUHR_THREE, COVER), "now": MORNING}])
    recon("apply", "reconciliation.apply.unchanged-requests-are-kept",
          "The center already holds the three requests exactly as the plan wants them: nothing "
          "is added or removed, and all three are confirmed.",
          "RFC 0003 §4.5 step 6: a matching owned request isn't added again.",
          [{"apply": plan(DHUHR_THREE, COVER), "now": MORNING}],
          center={"pending": [pend(rid(f"{D}/dhuhr/before"), DHUHR_BEFORE_10, "dhuhr", "v1 before"),
                              pend(rid(f"{D}/dhuhr/atTime"), DHUHR, "dhuhr", "v1 atTime"),
                              pend(rid(f"{D}/dhuhr/after"), DHUHR_AFTER, "dhuhr", "v1 after")]})
    recon("apply", "reconciliation.apply.fractional-second-rounds-up",
          "A fire date a quarter of a second past 12:19 gets a trigger at 12:19:01, never before "
          "the fire date (rounding to the nearest second would give 12:19:00); the read-back "
          "matches it, and the confirmed occurrence keeps the plan's fire date.",
          "RFC 0003 §4.5 Requests (rounded up to a whole second) and Matching.",
          [{"apply": plan([a(f"{D}/dhuhr/atTime", "2026-06-02T12:19:00.250+03:00")], COVER),
            "now": MORNING}])
    recon("apply", "reconciliation.apply.confirmed-in-plan-order",
          "A hand-made plan lists Isha before Maghrib: both are added and confirmed, in plan "
          "order.",
          "RFC 0003 §4.5 step 6 (adds in plan order) and The report (confirmed in plan order).",
          [{"apply": plan([a(f"{D}/isha/atTime", ISHA), a(f"{D}/maghrib/atTime", MAGHRIB)],
                          COVER), "now": MORNING}])
    recon("apply", "reconciliation.apply.no-thread",
          "A scheduler without a thread identifier leaves the content's own (none here); a "
          "pending request with a thread no longer matches and is replaced.",
          "RFC 0003 §4.5 Requests (the thread), Matching.",
          [{"apply": plan([a(f"{D}/asr/atTime", ASR)], COVER), "now": MORNING}],
          center={"pending": [pend(rid(f"{D}/asr/atTime"), ASR, "asr", "v1 atTime")]},
          scheduler={**SCHEDULER, "threadIdentifier": None})

    recon("identity", "reconciliation.identity.moved-reminder-keeps-its-identifier",
          "Dhuhr's before-reminder moves from 10 to 15 minutes (12:09 to 12:04). Its identifier "
          "has no time in it, so the request is replaced by one add and never removed; the "
          "confirmed occurrence carries the new fire date.",
          "RFC 0003 §4.2, §4.5 step 4 and 6. Corrects Salah's characterization tests "
          "characterizesAMovedAlertIsRemovedBeforeItsReplacementIsAdded and "
          "characterizesIdentifiersCarryTheFireTimestamp (salah-kit/Salah at a0206dd), as "
          "RFC 0003 §6 records.",
          [{"apply": plan([a(f"{D}/dhuhr/before", DHUHR_BEFORE_10)], COVER), "now": MORNING},
           {"apply": plan([a(f"{D}/dhuhr/before", DHUHR_BEFORE_15)], COVER), "now": MORNING}])
    recon("identity", "reconciliation.identity.changed-prayer-time",
          "A recalculation moves Asr from 15:35 to 15:41: the same request is replaced with "
          "the new trigger.",
          "RFC 0003 §4.2: changing a calculation keeps the identity; §4.5 step 6 replaces the "
          "request.",
          [{"apply": plan([a(f"{D}/asr/atTime", ASR)], COVER), "now": MORNING},
           {"apply": plan([a(f"{D}/asr/atTime", f"{D}T15:41:00+03:00")], COVER), "now": MORNING}])
    recon("identity", "reconciliation.identity.changed-wording",
          "Only the wording changes: the content no longer matches, so the request is added "
          "again under the same identifier.",
          "RFC 0003 §4.5 Matching (content).",
          [{"apply": plan([a(f"{D}/maghrib/atTime", MAGHRIB)], COVER), "now": MORNING},
           {"apply": plan([a(f"{D}/maghrib/atTime", MAGHRIB)], COVER), "now": MORNING,
            "wording": "v2"}])
    recon("identity", "reconciliation.identity.isha-after-midnight",
          "In Edinburgh, 21 June's Isha after-reminder moves from 23:55 to 00:05 on the 22nd. "
          "It stays the 21st's request.",
          "RFC 0003 §4.2: the owning day, even after midnight.",
          [{"apply": plan([a("2026-06-21/isha/after", "2026-06-21T23:55:00+01:00")],
                          "2026-06-23T00:00:00+01:00"), "now": "2026-06-21T20:00:00+01:00"},
           {"apply": plan([a("2026-06-21/isha/after", "2026-06-22T00:05:00+01:00")],
                          "2026-06-23T00:00:00+01:00"), "now": "2026-06-21T20:00:00+01:00"}],
          zone=LONDON)
    recon("identity", "reconciliation.identity.fajr-before-midnight",
          "In Kazan, 20 June's Fajr alert fires at 23:45 on the 19th, the same instant as the "
          "19th's Isha alert. They are two requests, each of its own day.",
          "RFC 0003 §4.2 (owning days, order): a calculated Fajr at 23:45, and its at-time alert "
          "before midnight, belong to the next day; RFC 0001 §10 #1 (maximumLead).",
          [{"apply": plan([a("2026-06-19/isha/atTime", "2026-06-19T23:45:00+03:00"),
                           a("2026-06-20/fajr/atTime", "2026-06-19T23:45:00+03:00")],
                          "2026-06-21T00:00:00+03:00"), "now": "2026-06-19T22:00:00+03:00"}],
          zone=MOSCOW)

    recon("obsolete", "reconciliation.obsolete.only-owned-requests-are-removed",
          "The center holds an owned request the plan no longer wants (Asr), an owned request "
          "it still wants (Maghrib), another app's request, a request of another namespace "
          "under the same prefix, and one under the prefix that isn't an identity. Only Asr's "
          "is removed, in one call; Isha's is added.",
          "RFC 0003 §4.2 Request identifiers, §4.5 step 4; retains Salah's characterization test "
          "obsoleteOwnRequestsAreRemovedAndOthersKept (salah-kit/Salah at a0206dd).",
          [{"apply": plan([a(f"{D}/maghrib/atTime", MAGHRIB), a(f"{D}/isha/atTime", ISHA)],
                          COVER), "now": "2026-06-02T13:00:00+03:00"}],
          center={"pending": [
              pend(rid(f"{D}/asr/atTime"), ASR, "asr", "v1 atTime"),
              pend(rid(f"{D}/maghrib/atTime"), MAGHRIB, "maghrib", "v1 atTime"),
              pend("com.example.other", ASR, "Other", "Another app's request", ""),
              pend(rid(f"{D}/asr/atTime", namespace="mosque"), ASR, "asr", "v1 atTime"),
              pend("salah.prayers/legacy", ASR, "asr", "An older format", ""),
          ]})
    recon("obsolete", "reconciliation.obsolete.removals-sorted-by-identifier",
          "Dhuhr's and Asr's requests are obsolete: one removal call lists them sorted by "
          "identifier as text, Asr first, though Dhuhr comes first in identity order.",
          "RFC 0003 §4.5 step 4: sorted by identifier as text.",
          [{"apply": plan([a(f"{D}/isha/atTime", ISHA)], COVER), "now": MORNING}],
          center={"pending": [pend(rid(f"{D}/dhuhr/atTime"), DHUHR, "dhuhr", "v1 atTime"),
                              pend(rid(f"{D}/asr/atTime"), ASR, "asr", "v1 atTime")]})
    recon("obsolete", "reconciliation.obsolete.empty-plan-clears-the-namespace",
          "An empty plan of the scheduler's namespace removes every owned request and nothing "
          "else.",
          "RFC 0003 §4.5 step 4; retains Salah's characterization test "
          "emptyScheduleClearsOwnRequestsAndDeliveries (salah-kit/Salah at a0206dd) for pending "
          "requests.",
          [{"apply": plan([], COVER), "now": MORNING}],
          center={"pending": [pend(rid(f"{D}/isha/atTime"), ISHA, "isha", "v1 atTime"),
                              pend(rid("2026-06-03/fajr/before", namespace="mosque"),
                                   "2026-06-03T04:01:00+03:00", "fajr", "v1 before"),
                              pend("com.example.other", ISHA, "Other", "Another app", "")]})
    recon("obsolete", "reconciliation.obsolete.passed-alert-with-a-stale-request",
          "The plan was made at 12:00 and is applied at 12:21: Dhuhr's alert (12:19) has "
          "passed and isn't desired, so its stale request for 12:30 is obsolete and removed. "
          "It is neither confirmed nor a failure.",
          "RFC 0003 §4.5: the desired alerts are the plan's alerts after the batch's start.",
          [{"apply": plan([a(f"{D}/dhuhr/atTime", DHUHR), a(f"{D}/asr/atTime", ASR)], COVER),
            "now": "2026-06-02T12:21:00+03:00"}],
          center={"pending": [pend(rid(f"{D}/dhuhr/atTime"), f"{D}T12:30:00+03:00", "dhuhr",
                                   "v1 atTime")]})

    recon("namespaces", "reconciliation.namespaces.foreign-plan",
          "A plan of another namespace is rejected before any call.",
          "RFC 0003 §4.5 Validation: the plan's namespace is checked before any call to the "
          "center.",
          [{"apply": plan([a(f"{D}/asr/atTime", ASR)], COVER, namespace="mosque"),
            "now": MORNING}],
          center={"pending": [pend(rid(f"{D}/isha/atTime"), ISHA, "isha", "v1 atTime")]})
    recon("namespaces", "reconciliation.namespaces.empty-foreign-plan",
          "An empty plan of another namespace is rejected too, so it can't clear this "
          "scheduler's requests.",
          "RFC 0003 §4.5 Validation: before any call to the center, including for an empty plan.",
          [{"apply": plan([], COVER, namespace="mosque"), "now": MORNING}],
          center={"pending": [pend(rid(f"{D}/isha/atTime"), ISHA, "isha", "v1 atTime")]})
    recon("namespaces", "reconciliation.namespaces.foreign-alert-in-a-plan",
          "A plan of this namespace holding one alert of another namespace is rejected whole.",
          "RFC 0003 §4.5 Validation: every alert's namespace must equal the scheduler's.",
          [{"apply": plan([a(f"{D}/asr/atTime", ASR),
                           a(f"{D}/maghrib/atTime", MAGHRIB, namespace="mosque")], COVER),
            "now": MORNING}])
    recon("namespaces", "reconciliation.namespaces.duplicate-identity-in-a-plan",
          "A hand-made plan holds Asr's alert twice, at two times: it is rejected before any "
          "call, since one identifier can hold only one request.",
          "RFC 0003 §4.5 Validation.",
          [{"apply": plan([a(f"{D}/asr/atTime", ASR), a(f"{D}/asr/atTime", f"{D}T15:41:00+03:00")],
                          COVER), "now": MORNING}])
    recon("namespaces", "reconciliation.namespaces.duplicate-identity-to-deliver",
          "Delivering the same identity twice, at two fire dates, is rejected too.",
          "RFC 0003 §4.5 Validation.",
          [{"deliver": [a(f"{D}/asr/atTime", ASR), a(f"{D}/asr/atTime", f"{D}T15:36:00+03:00")],
            "now": "2026-06-02T15:36:30+03:00"}])
    recon("namespaces", "reconciliation.namespaces.foreign-alert-before-repeated-identity",
          "A plan repeats Asr's identity and holds a foreign alert after it: the namespace is "
          "checked first.",
          "RFC 0003 §4.5 Validation: namespaces are checked first.",
          [{"apply": plan([a(f"{D}/asr/atTime", ASR), a(f"{D}/asr/atTime", f"{D}T15:41:00+03:00"),
                           a(f"{D}/maghrib/atTime", MAGHRIB, namespace="mosque")], COVER),
            "now": MORNING}])
    recon("namespaces", "reconciliation.namespaces.deliver-foreign-alert",
          "Delivering an alert of another namespace is rejected before any call.",
          "RFC 0003 §4.5 Validation.",
          [{"deliver": [a(f"{D}/asr/atTime", ASR, namespace="mosque")],
            "now": "2026-06-02T15:35:30+03:00"}])

    recon("failures", "reconciliation.failures.failed-add-keeps-the-old-request",
          "Asr moves to 15:41, but adding the new request fails. The old request (15:35) is "
          "still there with the same identifier; it isn't removed, and it isn't confirmed. "
          "Confirmed coverage ends at Asr's new time.",
          "RFC 0003 §4.5 Matching and The report: an older request under the same identifier "
          "with a different fire date doesn't match, so it confirms nothing.",
          [{"apply": plan([a(f"{D}/dhuhr/atTime", DHUHR),
                           a(f"{D}/asr/atTime", f"{D}T15:41:00+03:00"),
                           a(f"{D}/maghrib/atTime", MAGHRIB)], COVER), "now": MORNING}],
          center={"pending": [pend(rid(f"{D}/asr/atTime"), ASR, "asr", "v1 atTime")],
                  "failAdds": [rid(f"{D}/asr/atTime")]})
    recon("failures", "reconciliation.failures.stale-content-on-read-back",
          "The center accepts the new wording for Maghrib but still holds the old content on "
          "read-back: Maghrib is unconfirmed, and confirmed coverage ends at its time.",
          "RFC 0003 §4.5 Matching: the trigger's instant and the content must match.",
          [{"apply": plan([a(f"{D}/asr/atTime", ASR), a(f"{D}/maghrib/atTime", MAGHRIB)], COVER),
            "now": MORNING, "wording": "v2"}],
          center={"pending": [pend(rid(f"{D}/asr/atTime"), ASR, "asr", "v1 atTime"),
                              pend(rid(f"{D}/maghrib/atTime"), MAGHRIB, "maghrib", "v1 atTime")],
                  "ignoreAdds": [rid(f"{D}/maghrib/atTime")]})
    recon("failures", "reconciliation.failures.request-missing-on-read-back",
          "The center accepts Isha's request and then drops it, as a system does when an app "
          "has more pending requests than it keeps: Isha is unconfirmed.",
          "RFC 0003 §4.5 The report (unconfirmed).",
          [{"apply": plan([a(f"{D}/maghrib/atTime", MAGHRIB), a(f"{D}/isha/atTime", ISHA)],
                          COVER), "now": MORNING}],
          center={"dropAdds": [rid(f"{D}/isha/atTime")]})
    recon("failures", "reconciliation.failures.read-back-fails",
          "The read-back fails: every add succeeded, but nothing is confirmed, every alert is "
          "unconfirmed, and confirmed coverage is unknown.",
          "RFC 0003 §4.5 The report: a failed read-back confirms nothing, every alert without a "
          "failure fails with unconfirmed, and confirmedCoveredUntil is nil.",
          [{"apply": plan(DHUHR_THREE, COVER), "now": MORNING}],
          center={"failReads": [2]})
    recon("failures", "reconciliation.failures.first-read-fails",
          "The first read fails: no request is known to be owned, so nothing is removed and "
          "every desired request is added, even one that already matched. The read-back "
          "confirms them.",
          "RFC 0003 §4.5 step 2.",
          [{"apply": plan([a(f"{D}/asr/atTime", ASR), a(f"{D}/maghrib/atTime", MAGHRIB)], COVER),
            "now": MORNING}],
          center={"pending": [pend(rid(f"{D}/asr/atTime"), ASR, "asr", "v1 atTime"),
                              pend(rid("2026-06-03/fajr/atTime"), "2026-06-03T04:11:00+03:00",
                                   "fajr", "v1 atTime")],
                  "failReads": [1]})
    recon("failures", "reconciliation.failures.alert-fires-before-read-back",
          "Dhuhr's after-reminder fires at 12:24, after the batch starts (12:23) and before its "
          "read-back (12:25): it was added, the center delivered it, and it is neither "
          "confirmed nor a failure. Confirmed coverage is measured from the read-back.",
          "RFC 0003 §4.5 The report: a desired alert whose fire date has passed by verifiedAt "
          "is neither, and confirmedCoveredUntil is never before verifiedAt.",
          [{"apply": plan([a(f"{D}/dhuhr/after", DHUHR_AFTER), a(f"{D}/asr/atTime", ASR)],
                          COVER), "now": "2026-06-02T12:23:00+03:00",
            "readBackAt": "2026-06-02T12:25:00+03:00"}])
    recon("failures", "reconciliation.failures.unsorted-plan-coverage",
          "A hand-made plan lists Isha (20:30) before Maghrib (19:00), and both adds fail. "
          "Confirmed coverage ends at the earliest unconfirmed alert, Maghrib, not at the first "
          "one listed.",
          "RFC 0003 §4.5 The report: u is the earliest fire date of a desired alert after "
          "verifiedAt that isn't confirmed.",
          [{"apply": plan([a(f"{D}/isha/atTime", ISHA), a(f"{D}/maghrib/atTime", MAGHRIB)],
                          COVER), "now": MORNING}],
          center={"failAdds": [rid(f"{D}/isha/atTime"), rid(f"{D}/maghrib/atTime")]})
    recon("failures", "reconciliation.failures.coverage-ends-at-the-plans",
          "Every request is confirmed, but the plan's own coverage ends at 16:00 (a gap or an "
          "omitted alert): confirmed coverage is the plan's, not later.",
          "RFC 0003 §4.5 The report: confirmedCoveredUntil is at most the plan's coveredUntil, "
          "or verifiedAt when that is later.",
          [{"apply": plan([a(f"{D}/asr/atTime", ASR)], f"{D}T16:00:00+03:00"), "now": MORNING}])

    recon("authorization", "reconciliation.authorization.denied",
          "Notifications are denied: the owned request is removed, nothing is added, and every "
          "desired alert fails with notAuthorized. Confirmed coverage ends at the first one.",
          "RFC 0003 §4.5 step 4; retains Salah's characterization test "
          "deniedAuthorizationRemovesOwnRequestsAndAddsNone (salah-kit/Salah at a0206dd).",
          [{"apply": plan([a(f"{D}/isha/atTime", ISHA), a("2026-06-03/fajr/atTime",
                                                         "2026-06-03T04:11:00+03:00")], COVER),
            "now": "2026-06-02T13:00:00+03:00"}],
          center={"authorization": "denied",
                  "pending": [pend(rid(f"{D}/isha/atTime"), ISHA, "isha", "v1 atTime"),
                              pend("com.example.other", ISHA, "Other", "Another app", "")]})
    recon("authorization", "reconciliation.authorization.denied-confirms-nothing",
          "Notifications are denied and the first read fails, so nothing is known to be owned "
          "and the matching Isha request stays. The read-back holds it, but nothing is confirmed "
          "without authorization: Isha fails with notAuthorized.",
          "RFC 0003 §4.5 The report: confirmed only when alerts are allowed.",
          [{"apply": plan([a(f"{D}/isha/atTime", ISHA)], COVER),
            "now": "2026-06-02T13:00:00+03:00"}],
          center={"authorization": "denied", "failReads": [1],
                  "pending": [pend(rid(f"{D}/isha/atTime"), ISHA, "isha", "v1 atTime")]})
    recon("authorization", "reconciliation.authorization.not-determined",
          "Authorization not determined: the scheduler doesn't ask (that's the app's), adds "
          "nothing and reports notAuthorized.",
          "RFC 0003 §4.5 Authorization: the app requests it and the scheduler never asks; Salah's "
          "characterization test authorizationIsRequestedOnlyWithSomethingToSchedule "
          "(salah-kit/Salah at a0206dd) is app policy.",
          [{"apply": plan([a(f"{D}/isha/atTime", ISHA)], COVER),
            "now": "2026-06-02T13:00:00+03:00"}],
          center={"authorization": "notDetermined"})
    recon("authorization", "reconciliation.authorization.provisional",
          "Provisional authorization allows requests.",
          "RFC 0003 §4.5 step 1.",
          [{"apply": plan([a(f"{D}/isha/atTime", ISHA)], COVER),
            "now": "2026-06-02T13:00:00+03:00"}],
          center={"authorization": "provisional"})

    recon("housekeeping", "reconciliation.housekeeping.delivered-retention",
          "At 13:00 the two-day retention cutoff is 13:00 on 31 May. An owned notification "
          "delivered a second before it is removed; one delivered at the cutoff, a recent one, "
          "another app's and another namespace's old ones stay.",
          "RFC 0003 §4.5 step 5; retains Salah's characterization test "
          "launchHousekeepingRemovesOnlyOldOwnDeliveredNotifications (salah-kit/Salah at "
          "a0206dd).",
          [{"apply": plan([a(f"{D}/isha/atTime", ISHA)], COVER),
            "now": "2026-06-02T13:00:00+03:00"}],
          center={"delivered": [
              {"id": rid("2026-05-31/dhuhr/atTime"), "date": "2026-05-31T12:59:59+03:00"},
              {"id": rid("2026-05-31/asr/atTime"), "date": "2026-05-31T13:00:00+03:00"},
              {"id": rid(f"{D}/dhuhr/atTime"), "date": "2026-06-02T12:19:00+03:00"},
              {"id": "com.example.other", "date": "2026-05-30T09:00:00+03:00"},
              {"id": rid("2026-05-30/fajr/atTime", namespace="mosque"),
               "date": "2026-05-30T04:11:00+03:00"},
          ]})
    recon("housekeeping", "reconciliation.housekeeping.retention-off",
          "With no retention, delivered notifications aren't read or removed.",
          "RFC 0003 §4.5 step 3.",
          [{"apply": plan([a(f"{D}/isha/atTime", ISHA)], COVER),
            "now": "2026-06-02T13:00:00+03:00"}],
          center={"delivered": [{"id": rid("2026-05-20/dhuhr/atTime"),
                                 "date": "2026-05-20T12:19:00+03:00"}]},
          scheduler={**SCHEDULER, "deliveredRetention": None})

    recon("pump", "reconciliation.pump.serialized-applies",
          "Two applies, one after the other: the second sees what the first installed and "
          "changes only what differs.",
          "RFC 0003 §4.5 The update pump: apply calls run one at a time, in the order they "
          "arrive.",
          [{"apply": plan(DHUHR_THREE, COVER), "now": MORNING},
           {"apply": plan([a(f"{D}/dhuhr/before", DHUHR_BEFORE_15), a(f"{D}/dhuhr/atTime", DHUHR)],
                          COVER), "now": "2026-06-02T06:05:00+03:00"}])
    recon("pump", "reconciliation.pump.overlapping-applies-reconcile-to-the-latest",
          "A first apply is suspended in its fourth call, its first add. Two more plans arrive "
          "meanwhile. The first finishes its add, finds a later plan and stops; the second "
          "never makes a call; the third reconciles the center to itself, keeping the request "
          "the first added because it still matches. The first two reports say superseded "
          "and confirm nothing.",
          "RFC 0003 §4.5 The update pump: a call already made always finishes first, nothing "
          "undoes an accepted add, and the pump reconciles toward the latest plan.",
          [{"apply": plan(DHUHR_THREE, COVER), "now": MORNING, "suspendAtCall": 4},
           {"apply": plan([a(f"{D}/asr/atTime", ASR)], COVER), "now": MORNING,
            "duringPrevious": True},
           {"apply": plan([a(f"{D}/dhuhr/before", DHUHR_BEFORE_10), a(f"{D}/asr/atTime", ASR)],
                          COVER), "now": MORNING, "duringPrevious": True}])

    recon("pump", "reconciliation.pump.superseded-batch-reports-what-it-saw",
          "The first apply's first add fails, and a later plan arrives while it is in flight. The "
          "superseded report still names the failed add; the latest plan then fails the same "
          "add and confirms the rest.",
          "RFC 0003 §4.5 The report: a superseded batch reports the failures it saw.",
          [{"apply": plan(DHUHR_THREE, COVER), "now": MORNING, "suspendAtCall": 4},
           {"apply": plan([a(f"{D}/dhuhr/before", DHUHR_BEFORE_10), a(f"{D}/dhuhr/atTime", DHUHR)],
                          COVER), "now": MORNING, "duringPrevious": True}],
          center={"failAdds": [rid(f"{D}/dhuhr/before")]})

    recon("pump", "reconciliation.pump.superseded-before-step-6-reports-no-denial",
          "Notifications are denied. The first apply is held in its third call, its delivered "
          "read, and a valid plan arrives: the first stops before its removals and, not having "
          "reached step 6, reports no failure. The second removes the owned request and reports "
          "notAuthorized.",
          "RFC 0003 §4.5: notAuthorized is recorded at step 6; a superseded batch reports the "
          "failures it saw.",
          [{"apply": plan([a(f"{D}/isha/atTime", ISHA)], COVER),
            "now": "2026-06-02T13:00:00+03:00", "suspendAtCall": 3},
           {"apply": plan([a(f"{D}/maghrib/atTime", MAGHRIB)], COVER),
            "now": "2026-06-02T13:00:00+03:00", "duringPrevious": True}],
          center={"authorization": "denied",
                  "pending": [pend(rid(f"{D}/isha/atTime"), ISHA, "isha", "v1 atTime")]})
    recon("pump", "reconciliation.pump.rejected-plan-supersedes-nothing",
          "While a valid apply is held in its first add, an empty plan of another namespace "
          "arrives. Validation rejects it before it enters the pump, so it supersedes nothing: "
          "the first apply finishes and confirms both requests.",
          "RFC 0003 §4.5 The update pump: a call that validation rejects never enters the pump.",
          [{"apply": plan(DHUHR_THREE[:2], COVER), "now": MORNING, "suspendAtCall": 4},
           {"apply": plan([], COVER, namespace="mosque"), "now": MORNING,
            "duringPrevious": True}])

    recon("deliver", "reconciliation.deliver.due-alerts",
          "The app's first call, at 19:40, passes no alerts. At 19:46 it passes four. Isha's "
          "before-reminder was left out of the plan "
          "and is posted at once. Maghrib's after-reminder still has its pending request and is "
          "skipped. Maghrib's alert was delivered at 19:00 and is skipped. Dhuhr's "
          "after-reminder moved to 19:45 after its earlier occurrence was delivered at 12:24, so "
          "it is posted, and its new delivery replaces the old one.",
          "RFC 0003 §4.5 Delivering due alerts; Salah's characterization test catchUpWindows "
          "(salah-kit/Salah at a0206dd): caught-up alerts get an immediate request.",
          [{"deliver": [], "now": "2026-06-02T19:40:00+03:00"},
           {"deliver": [a(f"{D}/isha/before", "2026-06-02T19:45:00+03:00"),
                        a(f"{D}/maghrib/after", "2026-06-02T19:50:00+03:00"),
                        a(f"{D}/maghrib/atTime", MAGHRIB),
                        a(f"{D}/dhuhr/after", "2026-06-02T19:45:00+03:00")],
            "now": "2026-06-02T19:46:00+03:00"}],
          center={"pending": [pend(rid(f"{D}/maghrib/after"), "2026-06-02T19:50:00+03:00",
                                   "maghrib", "v1 after")],
                  "delivered": [{"id": rid(f"{D}/maghrib/atTime"), "date": MAGHRIB},
                                {"id": rid(f"{D}/dhuhr/after"), "date": DHUHR_AFTER}]})
    recon("deliver", "reconciliation.deliver.just-delivered-by-the-system",
          "Asr's request fired at 15:35 and the center delivers it on the first read; the "
          "alert is skipped. An immediate post that fails is reported.",
          "RFC 0003 §4.5 Delivering due alerts.",
          [{"deliver": [a(f"{D}/asr/atTime", ASR), a(f"{D}/asr/after", "2026-06-02T15:40:00+03:00")],
            "now": "2026-06-02T15:40:01+03:00"}],
          center={"pending": [pend(rid(f"{D}/asr/atTime"), ASR, "asr", "v1 atTime")],
                  "failAdds": [rid(f"{D}/asr/after")]})
    recon("deliver", "reconciliation.deliver.failed-pending-read",
          "The pending read fails: no request counts as pending, so a due alert with no "
          "delivered notification is posted.",
          "RFC 0003 §4.5 Delivering due alerts: a pending read that throws leaves nothing "
          "pending.",
          [{"deliver": [a(f"{D}/isha/before", "2026-06-02T19:45:00+03:00")],
            "now": "2026-06-02T19:45:30+03:00"}],
          center={"failReads": [1]})
    recon("deliver", "reconciliation.deliver.failed-read-still-sees-deliveries",
          "Isha's request fires at 20:30 and the first read, which fails, delivers it first. "
          "Nothing counts as pending, but the delivered notification still shows the occurrence "
          "was delivered, so it is skipped rather than posted twice.",
          "RFC 0003 §4.5 Delivering due alerts; Vectors/README.md: a read in failReads delivers "
          "first, then throws.",
          [{"deliver": [a(f"{D}/isha/atTime", ISHA)], "now": "2026-06-02T20:30:30+03:00"}],
          center={"pending": [pend(rid(f"{D}/isha/atTime"), ISHA, "isha", "v1 atTime")],
                  "failReads": [1]})
    recon("deliver", "reconciliation.deliver.delivered-within-the-leeway",
          "Two alerts fire at 19:45. Maghrib's after-reminder was delivered at 19:44:58.500, 1.5 "
          "seconds early, which counts as this occurrence: skipped. Isha's before-reminder was "
          "delivered at 19:44:58.400, earlier than that, so it was another occurrence: posted.",
          "RFC 0003 §4.5 Delivering due alerts: a delivered notification dated no earlier than "
          "1.5 seconds before the fire date.",
          [{"deliver": [a(f"{D}/maghrib/after", "2026-06-02T19:45:00+03:00"),
                        a(f"{D}/isha/before", "2026-06-02T19:45:00+03:00")],
            "now": "2026-06-02T19:45:10+03:00"}],
          center={"delivered": [
              {"id": rid(f"{D}/maghrib/after"), "date": "2026-06-02T19:44:58.500+03:00"},
              {"id": rid(f"{D}/isha/before"), "date": "2026-06-02T19:44:58.400+03:00"}]})
    recon("deliver", "reconciliation.deliver.equal-fire-dates-by-identity",
          "Maghrib's after-reminder and Isha's before-reminder both fire at 19:45 and neither has "
          "a request: they are posted in identity order, Maghrib first, though Isha's identifier "
          "sorts first as text.",
          "RFC 0003 §4.5 Delivering due alerts (by fire date and identity); §4.2 Order.",
          [{"deliver": [a(f"{D}/isha/before", "2026-06-02T19:45:00+03:00"),
                        a(f"{D}/maghrib/after", "2026-06-02T19:45:00+03:00")],
            "now": "2026-06-02T19:45:05+03:00"}])
    recon("deliver", "reconciliation.deliver.reads-deliveries-without-retention",
          "A scheduler without a delivered-notification retention still reads the delivered "
          "notifications to deliver: Asr's alert was delivered at its time and is skipped.",
          "RFC 0003 §4.5 Delivering due alerts: it reads the pending requests and the delivered "
          "notifications, whatever the retention.",
          [{"deliver": [a(f"{D}/asr/atTime", ASR)], "now": "2026-06-02T15:36:00+03:00"}],
          center={"delivered": [{"id": rid(f"{D}/asr/atTime"), "date": ASR}]},
          scheduler={**SCHEDULER, "deliveredRetention": None})
    recon("deliver", "reconciliation.deliver.not-authorized",
          "Without authorization nothing is posted.",
          "RFC 0003 §4.5 Delivering due alerts.",
          [{"deliver": [a(f"{D}/asr/atTime", ASR)], "now": "2026-06-02T15:36:00+03:00"}],
          center={"authorization": "denied"})

    # The points at which a batch checks for a later plan, the report's boundaries, and deliver's
    # own rules (RFC 0003 §4.5).
    recon("pump", "reconciliation.pump.denied-batch-stops-before-its-read-back",
          "Notifications are denied, the scheduler keeps no delivered-notification retention and "
          "no owned request is pending. The first apply is held in its second call, the pending "
          "read, and a valid plan arrives. With nothing to remove and no delivered read, its "
          "next call is the read-back: it stops just before it, having recorded notAuthorized "
          "at step 6, which makes no call. The second plan runs and reports notAuthorized too.",
          "RFC 0003 §4.5 The update pump: a batch checks immediately before each call to the "
          "center, and only then; notAuthorized is recorded at step 6.",
          [{"apply": plan([a(f"{D}/isha/atTime", ISHA)], COVER),
            "now": "2026-06-02T13:00:00+03:00", "suspendAtCall": 2},
           {"apply": plan([a(f"{D}/maghrib/atTime", MAGHRIB)], COVER),
            "now": "2026-06-02T13:00:00+03:00", "duringPrevious": True}],
          center={"authorization": "denied"},
          scheduler={**SCHEDULER, "deliveredRetention": None})
    recon("pump", "reconciliation.pump.plan-arriving-during-the-read-back",
          "The first apply is held in its last call, the read-back, when a second plan arrives "
          "that moves Dhuhr's alert to 12:20. A batch checks for a later plan only before a "
          "call, so the first finishes unsuperseded and confirms its three requests; then the "
          "second runs, replaces Dhuhr's alert and confirms all three.",
          "RFC 0003 §4.5 The update pump: there is no check after the read-back.",
          [{"apply": plan(DHUHR_THREE, COVER), "now": MORNING, "suspendAtCall": 7},
           {"apply": plan([DHUHR_THREE[0], a(f"{D}/dhuhr/atTime", f"{D}T12:20:00+03:00"),
                           DHUHR_THREE[2]], COVER),
            "now": MORNING, "duringPrevious": True}])
    recon("deliver", "reconciliation.deliver.a-late-delivery-counts",
          "At 19:47 the app delivers Isha's before-reminder of 19:45, two minutes late, and the "
          "center dates it 19:47. A second deliver of the same occurrence at 19:48 finds that "
          "delivery, dated no earlier than 1.5 seconds before the fire date, and skips it.",
          "RFC 0003 §4.5 Delivering due alerts: an occurrence with a delivered notification "
          "dated no earlier than 1.5 seconds before its fire date was delivered.",
          [{"deliver": [a(f"{D}/isha/before", "2026-06-02T19:45:00+03:00")],
            "now": "2026-06-02T19:47:00+03:00"},
           {"deliver": [a(f"{D}/isha/before", "2026-06-02T19:45:00+03:00")],
            "now": "2026-06-02T19:48:00+03:00"}])
    recon("deliver", "reconciliation.deliver.a-future-alert-is-posted-at-once",
          "deliver doesn't decide whether an alert is due; the engine does. Isha's alert, passed "
          "an hour before its fire date with no pending request or delivery, is posted at once.",
          "RFC 0003 §4.5 Delivering due alerts: every other alert is posted at once.",
          [{"deliver": [a(f"{D}/isha/atTime", ISHA)], "now": "2026-06-02T19:30:00+03:00"}])
    recon("failures", "reconciliation.failures.an-alert-at-the-batch-start",
          "Asr's alert fires at 15:35:00, exactly when the batch starts. Desired alerts fire "
          "after the start, so Asr's isn't added, confirmed or failed; Maghrib's is added and "
          "confirmed.",
          "RFC 0003 §4.5 An apply batch: the desired alerts fire after t.",
          [{"apply": plan([a(f"{D}/asr/atTime", ASR), a(f"{D}/maghrib/atTime", MAGHRIB)], COVER),
            "now": ASR}])
    recon("failures", "reconciliation.failures.an-alert-firing-at-the-read-back",
          "Dhuhr's after-reminder fires at 12:24:00, the instant of the read-back. It was added, "
          "the center delivers it on the read-back, and since it doesn't fire after verifiedAt "
          "it is neither confirmed nor a failure.",
          "RFC 0003 §4.5 The report: only alerts that fire after verifiedAt are confirmed or "
          "unconfirmed.",
          [{"apply": plan([a(f"{D}/dhuhr/after", DHUHR_AFTER), a(f"{D}/asr/atTime", ASR)], COVER),
            "now": "2026-06-02T12:23:00+03:00", "readBackAt": DHUHR_AFTER}])
    recon("failures", "reconciliation.failures.a-passed-alert-keeps-its-failure",
          "Adding Dhuhr's after-reminder (12:24) fails, and by the read-back at 12:25 it has "
          "passed. It is neither confirmed nor unconfirmed, but its addFailed stays; a passed "
          "alert doesn't shorten confirmed coverage.",
          "RFC 0003 §4.5 The report: an alert that doesn't fire after verifiedAt keeps the "
          "failure it has.",
          [{"apply": plan([a(f"{D}/dhuhr/after", DHUHR_AFTER), a(f"{D}/asr/atTime", ASR)], COVER),
            "now": "2026-06-02T12:23:00+03:00", "readBackAt": "2026-06-02T12:25:00+03:00"}],
          center={"failAdds": [rid(f"{D}/dhuhr/after")]})
    recon("failures", "reconciliation.failures.a-confirmed-alert-drops-its-add-failure",
          "The first pending read fails, so no request is known to match and Asr's is added "
          "again; that add fails. The read-back finds the original request, which matches: Asr "
          "is confirmed, and its addFailed is dropped.",
          "RFC 0003 §4.5 The report: a confirmed alert has no failure.",
          [{"apply": plan([a(f"{D}/asr/atTime", ASR)], COVER), "now": MORNING}],
          center={"pending": [pend(rid(f"{D}/asr/atTime"), ASR, "asr", "v1 atTime")],
                  "failReads": [1], "failAdds": [rid(f"{D}/asr/atTime")]})
    recon("apply", "reconciliation.apply.empty-plan-coverage-starts-at-the-read-back",
          "An empty plan covers until 06:00, when its batch starts; the read-back is at 06:01. "
          "Confirmed coverage never ends before verifiedAt, so it is 06:01.",
          "RFC 0003 §4.5 The report: confirmedCoveredUntil is max(verifiedAt, min(coveredUntil, "
          "u)).",
          [{"apply": plan([], MORNING), "now": MORNING, "readBackAt": f"{D}T06:01:00+03:00"}])
    # An empty deliver (RFC 0003 §4.5).
    recon("deliver", "reconciliation.deliver.nothing-to-deliver",
          "An empty list still takes its turn: deliver reads authorization, the pending requests "
          "and the delivered notifications, posts nothing and changes nothing.",
          "RFC 0003 §4.5 Delivering due alerts: the reads come before the alerts are considered.",
          [{"deliver": [], "now": "2026-06-02T15:36:00+03:00"}],
          center={"pending": [pend(rid(f"{D}/maghrib/atTime"), MAGHRIB, "maghrib", "v1 atTime")],
                  "delivered": [{"id": rid(f"{D}/asr/atTime"), "date": ASR}]})
    # deliver's order, and the order of its validation (RFC 0003 §4.5).
    recon("deliver", "reconciliation.deliver.fire-date-before-identity",
          "At 19:46 the app delivers Dhuhr's after-reminder, moved to 19:45, and Asr's alert of "
          "15:35, in that order. They are posted by fire date, Asr's first, although Dhuhr's "
          "identity comes first.",
          "RFC 0003 §4.5 Delivering due alerts: by fire date, then identity.",
          [{"deliver": [a(f"{D}/dhuhr/after", "2026-06-02T19:45:00+03:00"),
                        a(f"{D}/asr/atTime", ASR)],
            "now": "2026-06-02T19:46:00+03:00"}])
    recon("namespaces", "reconciliation.namespaces.deliver-foreign-alert-after-repeated-identity",
          "Delivering Asr's identity twice and then an alert of another namespace is rejected "
          "for the namespace: deliver checks namespaces first too.",
          "RFC 0003 §4.5 Validation: namespaces are checked first.",
          [{"deliver": [a(f"{D}/asr/atTime", ASR), a(f"{D}/asr/atTime", f"{D}T15:36:00+03:00"),
                        a(f"{D}/maghrib/atTime", MAGHRIB, namespace="mosque")],
            "now": "2026-06-02T15:36:30+03:00"}])


ASR_ALERT = a(f"{D}/asr/atTime", ASR)
MAGHRIB_ALERT = a(f"{D}/maghrib/atTime", MAGHRIB)


def center_vectors():
    """The center's alerts (RFC 0003 §4.5). The center begins with a request at its time, and the
    alert comes out half a second later (Vectors/README.md). `shown` has the banners that a person
    gets in each vector.
    """
    morning = {"apply": plan([ASR_ALERT, MAGHRIB_ALERT], COVER), "now": MORNING}
    # The engine's wake-up reports an alert 0.15 seconds after its fire date (RFC 0003 §4.6).
    on_time = {"deliver": [ASR_ALERT], "now": f"{D}T15:35:00.150+03:00"}

    recon("center", "reconciliation.center.on-time",
          "The morning's plan has Asr's alert. At 15:35:00.150 the engine has reported it, and "
          "the center is delivering it: the request isn't pending any more, and the alert comes "
          "out at 15:35:00.500. The center has the alert, so it is skipped, and gets one banner. "
          "A post at that moment would cost both.",
          "RFC 0003 §4.5 The center's alerts, Delivering due alerts.",
          [morning, on_time])
    recon("center", "reconciliation.center.never-listed",
          "The center shows Asr's alert and never lists it as delivered. An app has to expect "
          "that when Notification Center is off for it. A minute later the alert is skipped all "
          "the same.",
          "RFC 0003 §4.5 The center's alerts: whatever the lists say.",
          [morning, {"deliver": [ASR_ALERT], "now": f"{D}T15:36:00+03:00"}],
          center={"listsDelivered": False})
    recon("center", "reconciliation.center.cleared-by-the-person",
          "The person has cleared Asr's alert before the app passes it to deliver: neither list "
          "has it, and it is skipped.",
          "RFC 0003 §4.5 The center's alerts: whatever the lists say.",
          [morning, {"deliver": [ASR_ALERT], "now": f"{D}T15:36:00+03:00", "cleared": True}])
    recon("center", "reconciliation.center.started-again-before-its-time",
          "The app is started again at 15:30. Its new scheduler finds Asr's request pending and "
          "adds nothing; it knows from that read that the center has the alert, and skips it at "
          "15:35:00.150.",
          "RFC 0003 §4.5 The center's alerts: a new scheduler learns them from its first pending "
          "read.",
          [morning,
           {"apply": plan([ASR_ALERT, MAGHRIB_ALERT], COVER), "now": f"{D}T15:30:00+03:00",
            "restart": True},
           on_time])
    started = {"deliver": [ASR_ALERT], "now": f"{D}T15:35:00.150+03:00", "restart": True}
    recon("center", "reconciliation.center.started-again-while-it-comes-out",
          "The app is started again right after Asr's time, and its new scheduler reads the "
          "pending requests for the first time at 15:35:00.150. They list Maghrib's, which an "
          "earlier run has scheduled, so Asr's alert may be on its way too: deliver looks again. "
          "Half a second later the alert is delivered, and deliver skips it.",
          "RFC 0003 §4.5 The center's alerts (uncertain); Delivering due alerts (rule 7).",
          [morning, started])
    recon("center", "reconciliation.center.started-again-with-an-alert-left-out",
          "The same start, but the plan had left Asr's alert out. The new scheduler can't know "
          "that. It looks 60 times, and then posts the alert, 30 seconds after the report.",
          "RFC 0003 §4.5 Delivering due alerts (rule 7); Looking again.",
          [{"apply": plan([MAGHRIB_ALERT], COVER), "now": MORNING}, started])
    left_out = [{"apply": plan([MAGHRIB_ALERT], COVER), "now": MORNING}]
    recon("center", "reconciliation.center.too-late-after-a-sleep",
          "The plan had left Asr's alert out, and the app is started again right after its time. "
          "While deliver pauses before its first look, the Mac goes to sleep, and the clock reads "
          "15:40:00.150 then, exactly five minutes after the first read. The alert is too late: "
          "it is skipped, and nothing more is read.",
          "RFC 0003 §4.5 Looking again: too late after five minutes.",
          left_out + [dict(started, readBackAt=f"{D}T15:40:00.150+03:00")])
    recon("center", "reconciliation.center.not-too-late-after-a-sleep",
          "The same, but the first look comes a tenth of a second sooner. It isn't too late, and "
          "the next looks follow right after it, so deliver posts the alert in the end.",
          "RFC 0003 §4.5 Looking again: too late after five minutes, counted from the last read.",
          left_out + [dict(started, readBackAt=f"{D}T15:40:00.050+03:00")])
    recon("center", "reconciliation.center.not-too-late-after-a-withdrawal",
          "The center is late with Asr's alert as the Mac wakes at 15:36, and never gets to it. "
          "The Mac sleeps again until 15:40:50. The 30th look withdraws the request, and "
          "deliver posts the alert after the last one. By then more than five minutes have "
          "passed since the call, but never between two looks.",
          "RFC 0003 §4.5 Looking again: counted from the last read, so that a withdrawn alert "
          "isn't given up.",
          [morning, {"deliver": [ASR_ALERT], "now": f"{D}T15:36:00+03:00",
                     "readBackAt": f"{D}T15:40:50+03:00", "late": 99}])
    recon("center", "reconciliation.center.too-late-and-still-pending",
          "The center is late with Asr's alert as the Mac wakes at 15:36, and the Mac sleeps again "
          "until 15:41. deliver leaves the request alone, and the center shows the alert in the "
          "end.",
          "RFC 0003 §4.5 Looking again: a request that is still pending stays the center's.",
          [morning, {"deliver": [ASR_ALERT], "now": f"{D}T15:36:00+03:00",
                     "readBackAt": f"{D}T15:41:00+03:00", "late": 3}])
    recon("center", "reconciliation.center.too-late-and-the-look-fails",
          "The first look after the sleep fails, but its clock counts: the alert is too late.",
          "RFC 0003 §4.5 Looking again: also one that throws.",
          left_out + [dict(started, readBackAt=f"{D}T15:41:00+03:00")],
          center={"failReads": [4]})
    recon("center", "reconciliation.center.started-for-the-first-time",
          "The first read of the app's first scheduler lists only a request of another namespace. "
          "No earlier run has scheduled an alert, so nothing is on its way, and deliver posts "
          "Asr's alert at once.",
          "RFC 0003 §4.5 The center's alerts (uncertain): an owned request at the first read.",
          [{"deliver": [ASR_ALERT], "now": f"{D}T15:35:00.150+03:00"}],
          center={"pending": [pend("salah.other/2026-06-02/maghrib/atTime", MAGHRIB, "maghrib",
                                   "v1 atTime")]})
    recon("center", "reconciliation.center.started-again-and-the-first-read-fails",
          "The app is started again at 15:30, and its first pending read fails. The next one, at "
          "15:35:00.150, is the first that tells anything, and it comes after Asr's time. So "
          "the alert may be on its way: deliver looks again, and finds it delivered.",
          "RFC 0003 §4.5 The center's alerts (uncertain): a read that throws doesn't count.",
          [morning, {"deliver": [], "now": f"{D}T15:30:00+03:00", "restart": True}, on_time],
          center={"failReads": [3]})
    recon("center", "reconciliation.center.its-own-requests-are-no-earlier-run",
          "The app's first plan leaves Asr's alert out. Both its reads fail. The first read that "
          "tells anything comes at 15:35:00.150 and lists Maghrib's request, but the scheduler "
          "added that itself. Nothing is on its way, and deliver posts Asr's alert at once.",
          "RFC 0003 §4.5 The center's alerts (uncertain): before the scheduler had added any.",
          [{"apply": plan([MAGHRIB_ALERT], COVER), "now": f"{D}T15:34:00+03:00"}, on_time],
          center={"failReads": [1, 2]})
    recon("center", "reconciliation.center.a-read-before-its-time-after-all",
          "The app is started again while the clock is five minutes ahead, so its first read comes "
          "at 15:38. The clock is set right, and the next read comes at 15:34, before Asr's time. "
          "It doesn't list Asr's alert, which the plan left out. So the center doesn't have the "
          "alert, and deliver posts it at once.",
          "RFC 0003 §4.5 The center's alerts (uncertain): no pending read before the alert's "
          "time.",
          [{"apply": plan([MAGHRIB_ALERT], COVER), "now": MORNING},
           {"deliver": [], "now": f"{D}T15:38:00+03:00", "restart": True},
           {"deliver": [], "now": f"{D}T15:34:00+03:00"}, on_time])
    recon("center", "reconciliation.center.posted-early-by-an-earlier-run",
          "The engine reports Asr's alert 1.5 seconds early, and deliver posts it, because the plan "
          "left it out. The app is started again at 15:34:58.800, while the alert comes out, and "
          "the engine reports it once more. The first read of the new scheduler comes when the "
          "alert is already due, so it may be on its way: deliver looks again and finds it.",
          "RFC 0003 §4.5 The center's alerts (uncertain): or the earlier run has posted it.",
          [{"apply": plan([MAGHRIB_ALERT], COVER), "now": MORNING},
           {"deliver": [ASR_ALERT], "now": f"{D}T15:34:58.500+03:00"},
           {"deliver": [ASR_ALERT], "now": f"{D}T15:34:58.800+03:00", "restart": True}])
    recon("center", "reconciliation.center.started-again-when-it-became-due",
          "The plan left Asr's alert out, and the app is started again. The first read of the new "
          "scheduler comes exactly 2.5 seconds before the alert's time. An earlier run may have "
          "posted the alert by then, so deliver looks for it, and posts it in the end.",
          "RFC 0003 §4.5 The center's alerts (uncertain): more than 2.5 seconds before.",
          [{"apply": plan([MAGHRIB_ALERT], COVER), "now": MORNING},
           {"deliver": [ASR_ALERT], "now": f"{D}T15:34:57.500+03:00", "restart": True}])
    recon("center", "reconciliation.center.started-again-before-it-was-due",
          "The same, a tenth of a second sooner: nobody can have posted the alert yet, and no "
          "request is pending for it, so deliver posts it at once.",
          "RFC 0003 §4.5 The center's alerts (uncertain): more than 2.5 seconds before.",
          [{"apply": plan([MAGHRIB_ALERT], COVER), "now": MORNING},
           {"deliver": [ASR_ALERT], "now": f"{D}T15:34:57.400+03:00", "restart": True}])
    recon("center", "reconciliation.center.new-right-after-a-start",
          "The app is started again a second before Asr's time, with a plan that has the alert; the "
          "earlier run's had left it out. The alert is uncertain, but its time is still ahead, so "
          "the batch adds it. The center shows it at its time, and deliver skips it.",
          "RFC 0003 §4.5 step 6: an uncertain alert is left to the center only once its time has "
          "come.",
          [{"apply": plan([MAGHRIB_ALERT], COVER), "now": MORNING},
           {"apply": plan([ASR_ALERT, MAGHRIB_ALERT], COVER), "now": f"{D}T15:34:59+03:00",
            "restart": True}, on_time])
    recon("center", "reconciliation.center.a-due-request-is-not-removed",
          "Exactly 2.5 seconds before Asr's time the app applies a plan without its alert, which "
          "the engine has reported early. The request is due, so it isn't removed, and the "
          "center shows it at its time. deliver skips it.",
          "RFC 0003 §4.5 step 4; The center's alerts: due from 2.5 seconds before its time.",
          [morning,
           {"apply": plan([MAGHRIB_ALERT], COVER), "now": f"{D}T15:34:57.500+03:00"}, on_time])
    recon("center", "reconciliation.center.a-withdrawn-alert-is-posted",
          "The same plan 2.6 seconds before Asr's time: the request isn't due yet, so it is "
          "obsolete and removed. The center doesn't have the alert any more, and deliver posts "
          "it at once.",
          "RFC 0003 §4.5 step 4; The center's alerts: removing pending requests drops their "
          "alerts.",
          [morning,
           {"apply": plan([MAGHRIB_ALERT], COVER), "now": f"{D}T15:34:57.400+03:00"}, on_time])
    recon("center", "reconciliation.center.a-due-alert-is-not-added-again",
          "A second before Asr's time the wording changes. Maghrib's request is replaced. Asr's "
          "is due and the center has it, so the alert is left to the center with its old words. "
          "The report mentions it neither as confirmed nor as a failure, and the coverage "
          "reaches the plan's.",
          "RFC 0003 §4.5 step 6: not added when it is due and the center has it, whatever its "
          "content; The report (left to the center).",
          [morning,
           {"apply": plan([ASR_ALERT, MAGHRIB_ALERT], COVER), "now": f"{D}T15:34:59+03:00",
            "wording": "v2"}, on_time])
    recon("center", "reconciliation.center.a-due-alert-and-a-failed-read-back",
          "The same change of wording, and the read-back fails. Maghrib's alert is unconfirmed "
          "and the coverage unknown. Asr's alert is left to the center as before, so it has no "
          "failure, and deliver skips it: a read that throws doesn't drop it.",
          "RFC 0003 §4.5 The report (left to the center); The center's alerts: a read that "
          "throws.",
          [morning,
           {"apply": plan([ASR_ALERT, MAGHRIB_ALERT], COVER), "now": f"{D}T15:34:59+03:00",
            "wording": "v2"}, on_time],
          center={"failReads": [4]})
    recon("center", "reconciliation.center.new-at-that-very-moment",
          "Alerts are turned on a tenth of a second before Asr's time. The center accepts Asr's "
          "request and is delivering it when the read-back at 15:35:00.100 doesn't list it. Its time "
          "has come, so the center has it: deliver skips it.",
          "RFC 0003 §4.5 The center's alerts: a read that doesn't confirm an add drops only an "
          "alert whose time is after the read.",
          [{"apply": plan([ASR_ALERT, MAGHRIB_ALERT], COVER), "now": f"{D}T15:34:59.900+03:00",
            "readBackAt": f"{D}T15:35:00.100+03:00"}, on_time])
    recon("center", "reconciliation.center.late-center-then-apply-then-deliver",
          "The Mac sleeps through Asr and wakes at 15:37. The center still has the request "
          "pending when the app applies its new plan, which starts after the alert. The request "
          "is due, so it isn't removed; the center shows it, and deliver skips it.",
          "RFC 0003 §4.5 step 4, and the order of apply and deliver.",
          [morning,
           {"apply": plan([MAGHRIB_ALERT], COVER), "now": f"{D}T15:37:00+03:00", "late": 1},
           {"deliver": [ASR_ALERT], "now": f"{D}T15:37:00.200+03:00"}])
    recon("center", "reconciliation.center.late-center-then-deliver-then-apply",
          "The same wake, with deliver first. Asr's request is pending after its time, so the "
          "center is late. deliver first posts Asr's after-reminder, which the plan left out. "
          "Then it looks again, twice in vain. At the third look the request is gone, so the "
          "center has taken Asr's alert, and deliver skips it. The new plan changes nothing about "
          "either.",
          "RFC 0003 §4.5 Delivering due alerts (rule 2), Looking again.",
          [morning,
           {"deliver": [ASR_ALERT, a(f"{D}/asr/after", f"{D}T15:36:00+03:00")],
            "now": f"{D}T15:37:00+03:00", "late": 3},
           {"apply": plan([MAGHRIB_ALERT], COVER), "now": f"{D}T15:37:02+03:00"}])
    recon("center", "reconciliation.center.late-at-exactly-its-time",
          "deliver runs at 15:35:00 exactly, and Asr's request is still pending. Its time has "
          "come, so the center is late: deliver looks again, finds the request gone and skips the "
          "alert.",
          "RFC 0003 §4.5 Delivering due alerts (rule 2): from the request's time on.",
          [morning, {"deliver": [ASR_ALERT], "now": ASR, "late": 1}])
    recon("center", "reconciliation.center.late-center-and-overlapping-plans",
          "The same wake, and the app plans twice. The second plan arrives while the first "
          "batch reads the pending requests, so that batch stops there. Asr's request is still "
          "pending at the second batch's first read, after which the center shows the alert. It "
          "is due, so neither batch removes it, and deliver skips it.",
          "RFC 0003 §4.5 The update pump; step 4.",
          [morning,
           {"apply": plan([MAGHRIB_ALERT], COVER), "now": f"{D}T15:37:00+03:00", "late": 2,
            "suspendAtCall": 2},
           {"apply": plan([MAGHRIB_ALERT], COVER), "now": f"{D}T15:37:00+03:00",
            "duringPrevious": True},
           {"deliver": [ASR_ALERT], "now": f"{D}T15:37:00.200+03:00"}])
    recon("center", "reconciliation.center.a-stuck-center",
          "The center doesn't get to Asr's request at all. deliver looks 60 times, half a second "
          "apart. After the 30th look it withdraws the request, so the center can't begin with it "
          "any more, and after the 60th it posts the alert, which gets one banner.",
          "RFC 0003 §4.5 Looking again: the withdrawal, the last look and the post.",
          [morning, {"deliver": [ASR_ALERT], "now": f"{D}T15:36:00+03:00", "late": 99}])
    recon("center", "reconciliation.center.a-stuck-center-rejects-the-post",
          "An earlier plan left Asr's request, and the center is stuck again. It rejects the "
          "post too, and the report says so. deliver had withdrawn the request, so the center "
          "doesn't have the alert any more, and a second deliver tries again at once. This center "
          "rejects that request as well.",
          "RFC 0003 §4.5 Looking again: a withdrawn request isn't the center's; The center's "
          "alerts: an add that throws adds nothing.",
          [{"deliver": [], "now": MORNING},
           {"deliver": [ASR_ALERT], "now": f"{D}T15:36:00+03:00", "late": 99},
           {"deliver": [ASR_ALERT], "now": f"{D}T15:36:40+03:00"}],
          center={"failAdds": [rid(f"{D}/asr/atTime")],
                  "pending": [pend(rid(f"{D}/asr/atTime"), ASR, "asr", "v1 atTime")]})
    recon("center", "reconciliation.center.begun-right-before-the-withdrawal",
          "The center gets going right after the 30th look has read the pending requests, and "
          "begins with Asr's. The withdrawal comes too late to stop it. The 31st look finds the "
          "alert delivered, and deliver skips it.",
          "RFC 0003 §4.5 Looking again: a withdrawal doesn't stop a delivery that has begun.",
          [morning, {"deliver": [ASR_ALERT], "now": f"{D}T15:36:00+03:00", "late": 31}])
    recon("center", "reconciliation.center.a-look-that-can-not-read",
          "The center is stuck, and the 30th look's pending read fails. That look tells nothing: "
          "it makes no delivered read and withdraws nothing. The 31st look withdraws the request.",
          "RFC 0003 §4.5 Looking again: a pending read that throws.",
          [morning, {"deliver": [ASR_ALERT], "now": f"{D}T15:36:00+03:00", "late": 99}],
          center={"failReads": [33]})
    recon("center", "reconciliation.center.no-later-look-can-read",
          "The center is stuck, and from the 30th look on every pending read fails. The last read "
          "that didn't throw still listed Asr's request, so the alert stays the center's: deliver "
          "neither withdraws it nor posts it. It comes out when the center gets to it.",
          "RFC 0003 §4.5 Looking again: a request that was pending at the last read.",
          [morning, {"deliver": [ASR_ALERT], "now": f"{D}T15:36:00+03:00", "late": 99}],
          center={"failReads": list(range(33, 64))})
    recon("center", "reconciliation.center.withdrawn-and-no-later-look-can-read",
          "The 30th look withdraws Asr's request, and from the 31st on every pending read fails. "
          "The last read that didn't throw listed the request, but deliver has withdrawn it since. "
          "So the alert isn't the center's any more, and deliver posts it after the last look.",
          "RFC 0003 §4.5 Looking again: a request that deliver hasn't withdrawn since.",
          [morning, {"deliver": [ASR_ALERT], "now": f"{D}T15:36:00+03:00", "late": 99}],
          center={"failReads": list(range(34, 64))})
    recon("center", "reconciliation.center.only-the-last-look-can-read",
          "Every pending read from the 30th look to the 59th fails. The 60th look can read again, "
          "and still finds Asr's request overdue. It's the last look, so it withdraws nothing, and "
          "the alert stays the center's.",
          "RFC 0003 §4.5 Looking again: no withdrawal after the last look.",
          [morning, {"deliver": [ASR_ALERT], "now": f"{D}T15:36:00+03:00", "late": 99}],
          center={"failReads": list(range(33, 63))})
    recon("center", "reconciliation.center.late-with-the-alert-s-other-time",
          "The Mac sleeps through Asr and wakes at 15:36, and the app finds that Asr's alert has "
          "moved to 15:34. The center is late with the request of 15:35. It can begin with it at "
          "any moment, so deliver looks again. At the second look the request is gone and the "
          "alert delivered, after its new time, so deliver skips it.",
          "RFC 0003 §4.5 Delivering due alerts (rule 2): the request for another time; Looking "
          "again.",
          [morning,
           {"deliver": [a(f"{D}/asr/atTime", f"{D}T15:34:00+03:00")],
            "now": f"{D}T15:36:00+03:00", "late": 2}])
    recon("center", "reconciliation.center.a-posted-alert-is-not-repeated",
          "The plan left Asr's alert out, so deliver posts it at once. A second deliver 0.15 "
          "seconds later finds it on neither list, and skips it: the center has it from the "
          "first.",
          "RFC 0003 §4.5 The center's alerts: an immediate request counts with its alert's time.",
          [{"apply": plan([MAGHRIB_ALERT], COVER), "now": MORNING}, on_time,
           {"deliver": [ASR_ALERT], "now": f"{D}T15:35:00.300+03:00"}])
    recon("center", "reconciliation.center.a-failed-post-is-tried-again",
          "The plan left Asr's alert out, and the center rejects the request that deliver posts. "
          "The center doesn't have the alert, so a second deliver tries again. This center "
          "rejects that request too.",
          "RFC 0003 §4.5 The center's alerts: an add that throws adds nothing.",
          [{"apply": plan([MAGHRIB_ALERT], COVER), "now": MORNING}, on_time,
           {"deliver": [ASR_ALERT], "now": f"{D}T15:35:10+03:00"}],
          center={"failAdds": [rid(f"{D}/asr/atTime")]})
    recon("center", "reconciliation.center.posted-early-and-then-planned",
          "The engine reports Asr's alert a second early, after a wake, and no plan had it: "
          "deliver posts it. The new plan has it, since it is still ahead. It is left to the "
          "center, which has it: it isn't added, and the report doesn't mention it.",
          "RFC 0003 §4.5 step 6; The report (left to the center).",
          [{"deliver": [ASR_ALERT], "now": f"{D}T15:34:59+03:00"},
           {"apply": plan([ASR_ALERT, MAGHRIB_ALERT], COVER), "now": f"{D}T15:34:59.200+03:00"}])
    recon("center", "reconciliation.center.an-alert-the-center-did-not-keep",
          "A plan is applied a second before Asr's time, and the center accepts Asr's request "
          "without keeping it. The read-back doesn't list it before its time, so the center "
          "doesn't have it: deliver posts it. This center doesn't keep the second request "
          "either, so no banner comes out.",
          "RFC 0003 §4.5 The center's alerts: the next pending read has to confirm an add, due "
          "or not.",
          [{"apply": plan([ASR_ALERT, MAGHRIB_ALERT], COVER), "now": f"{D}T15:34:59+03:00"},
           on_time],
          center={"dropAdds": [rid(f"{D}/asr/atTime")]})
    recon("center", "reconciliation.center.a-superseded-add-is-confirmed-too",
          "Two plans overlap two seconds before Asr's time. The center accepts the first one's "
          "request for Asr without keeping it, and that batch stops before its read-back. The "
          "second batch's first read doesn't list the request, so the center doesn't have the "
          "alert, and the batch adds it again although it is due. The center doesn't keep that "
          "request either.",
          "RFC 0003 §4.5 The center's alerts: the next pending read has to confirm an add, "
          "whichever batch makes it.",
          [{"apply": plan([ASR_ALERT, MAGHRIB_ALERT], COVER), "now": f"{D}T15:34:58+03:00",
            "suspendAtCall": 4},
           {"apply": plan([ASR_ALERT, MAGHRIB_ALERT], COVER), "now": f"{D}T15:34:58+03:00",
            "duringPrevious": True}],
          center={"dropAdds": [rid(f"{D}/asr/atTime")]})
    recon("center", "reconciliation.center.an-ignored-add-is-repeated",
          "A plan moves Asr's alert from 15:45 to 15:35, two seconds before its new time. The "
          "center accepts the request but keeps the older one. The read-back lists the "
          "identifier at 15:45 only, so the center doesn't have the alert of 15:35, and the next "
          "plan adds it again although it is due.",
          "RFC 0003 §4.5 The center's alerts: an alert is known by its identifier and its time.",
          [{"apply": plan([ASR_ALERT], COVER), "now": f"{D}T15:34:58+03:00"},
           {"apply": plan([ASR_ALERT], COVER), "now": f"{D}T15:34:59+03:00"}],
          center={"ignoreAdds": [rid(f"{D}/asr/atTime")],
                  "pending": [pend(rid(f"{D}/asr/atTime"), f"{D}T15:45:00+03:00", "asr",
                                   "v1 atTime")]})
    recon("center", "reconciliation.center.a-read-notices-a-lost-request",
          "Asr's request is confirmed in the morning, and by 15:00 it's gone, as when another "
          "writer removes it. A deliver without alerts reads the pending requests then. They "
          "don't list the request before its time, so the center doesn't have the alert any "
          "more, and deliver posts it at 15:35:00.150.",
          "RFC 0003 §4.5 The center's alerts: a read drops an alert it doesn't list, unless it is "
          "due.",
          [morning,
           {"deliver": [], "now": f"{D}T15:00:00+03:00", "lost": [rid(f"{D}/asr/atTime")]},
           on_time])
    recon("center", "reconciliation.center.an-unconfirmed-alert-is-posted",
          "The center accepts Asr's request in the morning without keeping it, and the read-back "
          "fails. Nothing shows that the center has the alert, so deliver posts it at "
          "15:35:00.150. This center doesn't keep that request either.",
          "RFC 0003 §4.5 The center's alerts: the next pending read has to confirm an add; one "
          "that throws doesn't.",
          [morning, on_time],
          center={"dropAdds": [rid(f"{D}/asr/atTime")], "failReads": [2]})
    recon("center", "reconciliation.center.a-later-read-confirms-an-accepted-add",
          "The morning's read-back fails, but the center has kept Asr's request. A deliver "
          "without alerts reads the pending requests at 15:00 and finds it. So the center has "
          "the alert, and deliver skips it at 15:35:00.150.",
          "RFC 0003 §4.5 The center's alerts: a pending read adds every owned request it lists.",
          [morning, {"deliver": [], "now": f"{D}T15:00:00+03:00"}, on_time],
          center={"failReads": [2]})
    recon("center", "reconciliation.center.a-failed-read-forgets-nothing",
          "Asr's request is confirmed in the morning. At 15:00 a deliver without alerts can't "
          "read the pending requests. That changes nothing: the center still has the alert, and "
          "deliver skips it at 15:35:00.150.",
          "RFC 0003 §4.5 The center's alerts: a read that throws drops only what it had to "
          "confirm.",
          [morning, {"deliver": [], "now": f"{D}T15:00:00+03:00"}, on_time],
          center={"failReads": [3]})
    recon("center", "reconciliation.center.a-moved-alert-is-another-occurrence",
          "Asr's alert comes out at 15:35. At 15:36 the plan moves it to 15:41: that is another "
          "occurrence, so its request is added, and it gets its own banner. deliver skips it at "
          "15:41:00.150, and skips the first one when it is passed again.",
          "RFC 0003 §4.5 The center's alerts: an alert is known by its identifier and its time.",
          [morning, on_time,
           {"apply": plan([a(f"{D}/asr/atTime", f"{D}T15:41:00+03:00"), MAGHRIB_ALERT], COVER),
            "now": f"{D}T15:36:00+03:00"},
           {"deliver": [a(f"{D}/asr/atTime", f"{D}T15:41:00+03:00")],
            "now": f"{D}T15:41:00.150+03:00"},
           {"deliver": [ASR_ALERT], "now": f"{D}T15:41:30+03:00"}])
    recon("center", "reconciliation.center.moved-while-it-comes-out",
          "Asr's alert is coming out. At 15:35:00.300 the person changes a setting that moves it "
          "to 15:33, and the engine reports it again. The center has the alert for 15:35 and "
          "doesn't list it yet, so it may still be delivering it: deliver looks again. Half a "
          "second later the alert is delivered, after its new time, and deliver skips it.",
          "RFC 0003 §4.5 Delivering due alerts (rule 6); Looking again.",
          [morning, on_time,
           {"deliver": [a(f"{D}/asr/atTime", f"{D}T15:33:00+03:00")],
            "now": f"{D}T15:35:00.300+03:00"}])
    recon("center", "reconciliation.center.moved-after-it-came-out",
          "Asr's alert has come out at 15:35 and is listed. At 15:37 it moves to 15:36, no plan "
          "has it, and the engine reports it. The center isn't delivering the first one any more, "
          "and the moved alert is another occurrence: deliver posts it at once.",
          "RFC 0003 §4.5 Delivering due alerts (rule 6): a delivered notification can be the "
          "other alert; The center's alerts: known by the identifier and the time.",
          [morning, on_time,
           {"deliver": [a(f"{D}/asr/atTime", f"{D}T15:36:00+03:00")],
            "now": f"{D}T15:37:00+03:00"}])
    recon("center", "reconciliation.center.moved-after-it-was-posted-early",
          "No plan has Asr's alert, and the engine reports it 1.5 seconds early: deliver posts it, "
          "and its notification is dated before the alert's time. At 15:37 the alert moves to "
          "15:36. The first one is out, so deliver posts the moved alert at once.",
          "RFC 0003 §4.5 Delivering due alerts (rule 6): a date from 2.5 seconds before the other "
          "alert's time on.",
          [{"apply": plan([MAGHRIB_ALERT], COVER), "now": MORNING},
           {"deliver": [ASR_ALERT], "now": f"{D}T15:34:58.500+03:00"},
           {"deliver": [a(f"{D}/asr/atTime", f"{D}T15:36:00+03:00")],
            "now": f"{D}T15:37:00+03:00"}])
    recon("center", "reconciliation.center.moved-after-the-person-cleared-it",
          "The same, but the person has cleared the first alert. Nothing shows that it has come "
          "out, so deliver looks for 30 seconds, and then posts the moved alert.",
          "RFC 0003 §4.5 Delivering due alerts (rule 6); Looking again: the last look.",
          [morning, on_time,
           {"deliver": [a(f"{D}/asr/atTime", f"{D}T15:36:00+03:00")],
            "now": f"{D}T15:37:00+03:00", "cleared": True}])
    recon("center", "reconciliation.center.moved-back-into-the-past",
          "Asr's alert has come out at 15:35, and the person has cleared it. They move the alert "
          "to 15:50, which a new plan gives to the center, and at 15:37 to 15:36. The center "
          "isn't delivering anything, since a request for 15:50 is pending: deliver posts the "
          "alert at once, and the post replaces that request.",
          "RFC 0003 §4.5 Delivering due alerts (rules 6 and 8): a pending request for a later "
          "time.",
          [morning, on_time,
           {"apply": plan([a(f"{D}/asr/atTime", f"{D}T15:50:00+03:00"), MAGHRIB_ALERT], COVER),
            "now": f"{D}T15:36:30+03:00", "cleared": True},
           {"deliver": [a(f"{D}/asr/atTime", f"{D}T15:36:00+03:00")],
            "now": f"{D}T15:37:00+03:00"},
           {"apply": plan([MAGHRIB_ALERT], COVER), "now": f"{D}T15:37:00.100+03:00"}])
    recon("center", "reconciliation.center.moved-just-before-its-time",
          "Asr's alert is planned for 15:35:00. Exactly 2.5 seconds before that the person moves "
          "it to 15:34, and the engine reports it. The pending request is due: the center is about "
          "to show the alert, so deliver skips it, and it comes out at 15:35.",
          "RFC 0003 §4.5 Delivering due alerts (rule 3): a request for another time that is due.",
          [morning,
           {"deliver": [a(f"{D}/asr/atTime", f"{D}T15:34:00+03:00")],
            "now": f"{D}T15:34:57.500+03:00"},
           {"deliver": [], "now": f"{D}T15:35:30+03:00"}])
    recon("center", "reconciliation.center.moved-twice-in-a-row",
          "No plan has a reminder after Asr. At 15:40 the person sets one for three minutes after "
          "Asr, which is due, so deliver posts it at once. 0.3 seconds later they set it to four "
          "minutes. The center may still be delivering the first one, so deliver looks again, "
          "finds it delivered and skips the alert.",
          "RFC 0003 §4.5 Delivering due alerts (rule 6); The center's alerts: an immediate request "
          "counts with its alert's time.",
          [{"apply": plan([MAGHRIB_ALERT], COVER), "now": MORNING},
           {"deliver": [a(f"{D}/asr/after", f"{D}T15:38:00+03:00")],
            "now": f"{D}T15:40:00+03:00"},
           {"deliver": [a(f"{D}/asr/after", f"{D}T15:39:00+03:00")],
            "now": f"{D}T15:40:00.300+03:00"}])
    recon("center", "reconciliation.center.moved-to-a-later-time-while-it-comes-out",
          "Asr's alert is coming out. At 15:35:00.300 a new plan moves it to 15:41. The center "
          "drops the delivery and shows the alert at its new time, and deliver skips it then.",
          "RFC 0003 §4.5 An apply batch: a plan that moves an alert replaces its delivery.",
          [morning, on_time,
           {"apply": plan([a(f"{D}/asr/atTime", f"{D}T15:41:00+03:00"), MAGHRIB_ALERT], COVER),
            "now": f"{D}T15:35:00.300+03:00"},
           {"deliver": [a(f"{D}/asr/atTime", f"{D}T15:41:00+03:00")],
            "now": f"{D}T15:41:00.150+03:00"}])
    moved = a(f"{D}/asr/atTime", f"{D}T15:33:00+03:00")
    later = {"deliver": [], "now": f"{D}T15:35:30+03:00"}
    recon("center", "reconciliation.center.moved-into-the-past-then-deliver-then-apply",
          "At 15:34 the person changes a setting, and Asr's alert moves from 15:35 to 15:33. The "
          "engine reports it at once, and deliver comes before the new plan. The pending request "
          "is the one of 15:35, so the center doesn't have the alert of 15:33: deliver posts it, "
          "and the post replaces the request. Nothing more comes at 15:35.",
          "RFC 0003 §4.5 Delivering due alerts: a pending request of another time doesn't count, "
          "and posting the alert replaces it.",
          [morning, {"deliver": [moved], "now": f"{D}T15:34:00+03:00"},
           {"apply": plan([MAGHRIB_ALERT], COVER), "now": f"{D}T15:34:00.100+03:00"}, later])
    recon("center", "reconciliation.center.moved-into-the-past-then-apply-then-deliver",
          "The same change, with the new plan first. It has no alert of Asr any more, so the "
          "request of 15:35 is obsolete and removed. deliver posts the alert of 15:33, and "
          "nothing more comes at 15:35.",
          "RFC 0003 §4.5 step 4, and the order of apply and deliver.",
          [morning, {"apply": plan([MAGHRIB_ALERT], COVER), "now": f"{D}T15:34:00+03:00"},
           {"deliver": [moved], "now": f"{D}T15:34:00.100+03:00"}, later])
    recon("center", "reconciliation.center.a-stale-request-of-a-later-time",
          "An older plan left Asr's request at 15:55. The morning's plan moves it to 15:35, and "
          "the center rejects the new request. At 15:35:00.150 the old request is still pending, "
          "but it isn't this alert's, so deliver doesn't skip the alert. This center rejects the "
          "post too, and the report says so.",
          "RFC 0003 §4.5 Delivering due alerts: a pending request of another time doesn't count.",
          [morning, on_time],
          center={"failAdds": [rid(f"{D}/asr/atTime")],
                  "pending": [pend(rid(f"{D}/asr/atTime"), f"{D}T15:55:00+03:00", "asr",
                                   "v1 atTime")]})
    recon("center", "reconciliation.center.moved-away-and-back",
          "Asr's after-reminder is planned for 15:36:00. At 15:35:58 the person moves it a minute "
          "later, and a second after that back again. The first change replaced the request "
          "before its time, so the center doesn't have the reminder of 15:36 any more: the second "
          "plan adds it, and it comes out on time.",
          "RFC 0003 §4.5 The center's alerts: an add drops the identifier's other alerts whose "
          "time hasn't come.",
          [{"apply": plan([a(f"{D}/asr/after", f"{D}T15:36:00+03:00")], COVER), "now": MORNING},
           {"apply": plan([a(f"{D}/asr/after", f"{D}T15:37:00+03:00")], COVER),
            "now": f"{D}T15:35:58+03:00"},
           {"apply": plan([a(f"{D}/asr/after", f"{D}T15:36:00+03:00")], COVER),
            "now": f"{D}T15:35:59+03:00"},
           {"deliver": [a(f"{D}/asr/after", f"{D}T15:36:00+03:00")],
            "now": f"{D}T15:36:00.150+03:00"}])
    recon("center", "reconciliation.center.denied-removes-a-due-request",
          "Notifications are denied a second before Asr's time. Without authorization every "
          "owned request goes, a due one too.",
          "RFC 0003 §4.5 step 4: every owned request when alerts aren't allowed.",
          [{"apply": plan([ASR_ALERT, MAGHRIB_ALERT], COVER), "now": f"{D}T15:34:59+03:00"}],
          center={"authorization": "denied",
                  "pending": [pend(rid(f"{D}/asr/atTime"), ASR, "asr", "v1 atTime"),
                              pend(rid(f"{D}/maghrib/atTime"), MAGHRIB, "maghrib", "v1 atTime")]})
    recon("center", "reconciliation.center.a-request-a-fraction-of-a-second-later",
          "Asr's fire date is 15:35:00.250, so its request's time is 15:35:01. At 15:35:00.400 "
          "the request is still pending and its time hasn't come: the center isn't late, and "
          "deliver skips the alert without looking again.",
          "RFC 0003 §4.5 Requests (rounded up); Delivering due alerts (rules 2 and 3).",
          [{"apply": plan([a(f"{D}/asr/atTime", f"{D}T15:35:00.250+03:00")], COVER),
            "now": MORNING},
           {"deliver": [a(f"{D}/asr/atTime", f"{D}T15:35:00.250+03:00")],
            "now": f"{D}T15:35:00.400+03:00"}])
    recon("center", "reconciliation.center.a-fraction-of-a-second-and-never-listed",
          "The same fire date, on a center that lists no alert. At 15:34 deliver skips the alert, "
          "since the pending request for 15:35:01 is its own. At 15:35:01.150 the center has taken "
          "the request, and deliver skips the alert without looking again.",
          "RFC 0003 §4.5 Requests (rounded up); The center's alerts: an alert's time is its "
          "request's.",
          [{"apply": plan([a(f"{D}/asr/atTime", f"{D}T15:35:00.250+03:00")], COVER),
            "now": MORNING},
           {"deliver": [a(f"{D}/asr/atTime", f"{D}T15:35:00.250+03:00")],
            "now": f"{D}T15:34:00+03:00"},
           {"deliver": [a(f"{D}/asr/atTime", f"{D}T15:35:00.250+03:00")],
            "now": f"{D}T15:35:01.150+03:00"}],
          center={"listsDelivered": False})
    recon("center", "reconciliation.center.clock-set-back-over-its-time",
          "Right after Asr's alert has come out, the clock is set back to half a second before "
          "its time. The new plan has the alert, since it is ahead again. It is due and the "
          "center has it, so it isn't added, and there is no second banner.",
          "RFC 0003 §4.5 step 6; The center's alerts: a read keeps a due alert it doesn't list.",
          [morning, on_time,
           {"apply": plan([ASR_ALERT, MAGHRIB_ALERT], COVER), "now": f"{D}T15:34:59.500+03:00"}])


def main():
    schedule_vectors()
    gap_vectors()
    plan_vectors()
    handled_vectors()
    retained_vectors()
    error_vectors()
    reconciliation_vectors()
    center_vectors()
    ids = [v["id"] for f in FILES.values() for v in f["vectors"]]
    assert len(ids) == len(set(ids)), "duplicate ids"
    for (folder, name), file in sorted(FILES.items()):
        path = os.path.join(OUT, folder, f"{name}.json")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as handle:
            json.dump(file, handle, indent=2, ensure_ascii=False)
            handle.write("\n")
        print(f"{folder}/{name}.json: {len(file['vectors'])} vectors")
    print(f"{len(ids)} vectors")


if __name__ == "__main__":
    main()
