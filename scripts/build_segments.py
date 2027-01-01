#!/usr/bin/env python3
"""
build_segments.py — Build NYCParking/NYCParking/segments.db from NYC Open Data.

Each row in the output is one *block face*: one side of one street between two
intersections, with the curb line as a polyline and the parking rules posted on
that side.

Why the street centerline is needed
-----------------------------------
A parking-sign "order" often spans several blocks (e.g. E 20 St from 1 Av to
Av C), so grouping signs by order gives one centroid for a multi-block stretch,
which is why the old markers landed mid-block, in parks, or at intersections.
Instead, every sign is snapped to the nearest NYC street-centerline segment
(CSCL, which is split at intersections) with a matching street name, and signs
are grouped by (centerline segment, side of centerline). The curb polyline is the
centerline offset by half the street width, trimmed back from each intersection
by half the cross street's width.

Metered curbs (from the ParkNYC block-face dataset) and every other curb
sign (no standing, stopping or parking, for set hours or anytime; truck loading
zones, bus stops, fire zones, Authorized Vehicles Only, free parking with a
time limit) are snapped to the same (centerline block, side) keys, so a face
can carry any mix of cleaning rules, a meter and restrictions.

Sources
-------
  Signs:       https://data.cityofnewyork.us/resource/nfid-uabd  (Parking Regulation Signs)
  Centerline:  https://data.cityofnewyork.us/resource/inkn-q76z  (CSCL)
  Meters:      https://data.cityofnewyork.us/resource/e7yp-wx55  (ParkNYC Block Faces)

Usage
-----
    python3 scripts/build_segments.py [--cache DIR] [--out PATH]

Raw downloads are cached in --cache (default: ./.data_cache) so re-runs are fast;
delete the directory to force a fresh download. No third-party packages needed.
"""

import argparse
import datetime
import difflib
import heapq
import json
import math
import os
import re
import sqlite3
import sys
import urllib.parse
import urllib.request
from collections import Counter, defaultdict

SIGNS_URL = "https://data.cityofnewyork.us/resource/nfid-uabd.json"
CSCL_URL = "https://data.cityofnewyork.us/resource/inkn-q76z.json"
METERS_URL = "https://data.cityofnewyork.us/resource/e7yp-wx55.json"
DATASET_META_URL = "https://data.cityofnewyork.us/api/views/{id}.json"
PAGE = 50_000

# CSCL roadway types that can carry curbside parking: 1 = street, 10 = alley.
PARKABLE_RW_TYPES = {"1", "10"}

SNAP_RADIUS_M = 30.0       # max sign → centerline distance
SIMILAR_RADIUS_M = 20.0    # tighter radius when the street name only loosely matches
DEFAULT_WIDTH_FT = 34.0    # typical one-way side street, used when width is missing
PARKING_LANE_M = 2.4       # the stripe is drawn down the middle of the parking lane
CORNER_CLEARANCE_M = 2.0   # extra gap between the stripe end and the cross street's curb
METER_SAMPLE_M = 15.0      # spacing of the points snapped along a metered curb
PARTIAL_BLOCK_M = 40.0     # a no-standing rule signed once on a longer block covers part of it
WHOLE_BLOCK_SHARE = 0.75   # a rule whose signs cover this much of the block counts for all of it
STACK_RADIUS_M = 3.0       # signs this close together share a coordinate
STACK_SPREAD_M = 30.0      # …which can't be right when their distances along the street differ this much
ROUTE_CHECK_M = 30.0       # a sign's coordinates and its distance along the order agree within this
ROUTE_OVERRUN_M = 30.0     # how far past the end of its order a sign's distance may run


# ── Download ──────────────────────────────────────────────────────────────────

def fetch_paged(url, params, cache_path):
    if os.path.exists(cache_path):
        with open(cache_path) as f:
            return json.load(f)
    rows, offset = [], 0
    while True:
        q = dict(params, **{"$limit": PAGE, "$offset": offset, "$order": ":id"})
        full = url + "?" + urllib.parse.urlencode(q)
        with urllib.request.urlopen(full, timeout=300) as r:
            page = json.load(r)
        rows.extend(page)
        print(f"  {os.path.basename(cache_path)}: {len(rows)} rows", flush=True)
        if len(page) < PAGE:
            break
        offset += PAGE
    with open(cache_path, "w") as f:
        json.dump(rows, f)
    return rows


def fetch_signs(cache_dir):
    return fetch_paged(SIGNS_URL, {
        "$where": "upper(sign_description) LIKE '%NO PARKING%'",
        "$select": "order_number,borough,on_street,from_street,to_street,side_of_street,"
                   "sign_description,sign_x_coord,sign_y_coord,distance_from_intersection,sign_code,"
                   "arrow_direction",
    }, os.path.join(cache_dir, "signs.json"))


def fetch_centerline(cache_dir):
    return fetch_paged(CSCL_URL, {
        "$select": "physicalid,full_street_name,stname_label,boroughcode,streetwidth,"
                   "number_park_lanes,rw_type,the_geom",
    }, os.path.join(cache_dir, "centerline.json"))


def fetch_standing_signs(cache_dir):
    return fetch_paged(SIGNS_URL, {
        "$where": "upper(sign_description) LIKE '%NO STANDING%' OR upper(sign_description) LIKE '%NO STOPPING%'",
        "$select": "order_number,borough,on_street,from_street,to_street,side_of_street,"
                   "sign_description,sign_x_coord,sign_y_coord,distance_from_intersection,sign_code,"
                   "arrow_direction",
    }, os.path.join(cache_dir, "standing.json"))


def fetch_loading_signs(cache_dir):
    return fetch_paged(SIGNS_URL, {
        "$where": "upper(sign_description) LIKE '%LOADING ONLY%' OR upper(sign_description) LIKE '%EXCEPT TRUCKS LOADING%'",
        "$select": "order_number,borough,on_street,from_street,to_street,side_of_street,"
                   "sign_description,sign_x_coord,sign_y_coord,distance_from_intersection,sign_code,"
                   "arrow_direction",
    }, os.path.join(cache_dir, "loading.json"))


def fetch_no_parking_signs(cache_dir):
    """Time-limited No Parking signs that aren't street cleaning ("NO PARKING
    MONDAY-FRIDAY 8AM-6PM"), with the fields the standing signs have."""
    return fetch_paged(SIGNS_URL, {
        "$where": "upper(sign_description) LIKE '%NO PARKING%' AND upper(sign_description) NOT LIKE '%BROOM%'"
                  " AND upper(sign_description) NOT LIKE '%BRROM%' AND upper(sign_description) NOT LIKE '%SANITATION%'",
        "$select": "order_number,borough,on_street,from_street,to_street,side_of_street,"
                   "sign_description,sign_x_coord,sign_y_coord,distance_from_intersection,sign_code,"
                   "arrow_direction",
    }, os.path.join(cache_dir, "no_parking.json"))


def fetch_other_signs(cache_dir):
    """Curbs kept for one use or one kind of vehicle (Authorized Vehicles Only,
    taxi stands, EV charging), free parking with a time limit, and back-in
    parking, none of which say "no standing" or "no parking"."""
    likes = ["% AVO %", "%AUTHORIZED%", "%PLATES ONLY%", "%AMBULANCE%", "%AMBULETTE%", "%ROAD TEST%",
             "%FARMERS MARKET%", "%TAXI%STAND%", "%CHARGING ONLY%", "%HOUR PARKING%", "%MINUTE PARKING%",
             "%PARKING ONLY%", "%BUS LAYOVER%"]
    return fetch_paged(SIGNS_URL, {
        "$where": " OR ".join(f"upper(sign_description) LIKE '{l}'" for l in likes),
        "$select": "order_number,borough,on_street,from_street,to_street,side_of_street,"
                   "sign_description,sign_x_coord,sign_y_coord,distance_from_intersection,sign_code,"
                   "arrow_direction",
    }, os.path.join(cache_dir, "other.json"))


def fetch_meters(cache_dir):
    return fetch_paged(METERS_URL, {}, os.path.join(cache_dir, "meters.json"))


def fetch_updated_dates(cache_dir):
    """When NYC last updated each source, shown in the app as "data as of"."""
    path = os.path.join(cache_dir, "updated.json")
    if os.path.exists(path):
        with open(path) as f:
            return json.load(f)
    dates = {}
    for key, dataset in (("signs_updated", "nfid-uabd"), ("meters_updated", "e7yp-wx55")):
        with urllib.request.urlopen(DATASET_META_URL.format(id=dataset), timeout=60) as r:
            ts = json.load(r).get("rowsUpdatedAt")
        if ts:
            dates[key] = datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).strftime("%Y-%m-%d")
    with open(path, "w") as f:
        json.dump(dates, f)
    return dates


# ── State Plane (EPSG:2263, US ft) → WGS84 ────────────────────────────────────

_a, _e2 = 6_378_137.0, 0.006_694_379_990_14
_e = math.sqrt(_e2)
_mPF = 1_200.0 / 3_937.0
_lon0 = math.radians(-74.0)
_lat0 = math.radians(40.0 + 10 / 60)
_phi1 = math.radians(40.0 + 40 / 60)
_phi2 = math.radians(41.0 + 2 / 60)
_fe = 300_000.0


def _mf(phi):
    s = math.sin(phi)
    return math.cos(phi) / math.sqrt(1 - _e2 * s * s)


def _tf(phi):
    s = math.sin(phi)
    es = _e * s
    return math.tan(math.pi / 4 - phi / 2) / ((1 - es) / (1 + es)) ** (_e / 2)


_n = math.log(_mf(_phi1) / _mf(_phi2)) / math.log(_tf(_phi1) / _tf(_phi2))
_F = _mf(_phi1) / (_n * _tf(_phi1) ** _n)
_r0 = _a * _F * _tf(_lat0) ** _n


def sp_to_latlon(x_ft, y_ft):
    xm = x_ft * _mPF - _fe
    ym = _r0 - y_ft * _mPF
    rp = math.copysign(math.hypot(xm, ym), _n)
    tp = (abs(rp) / (_a * _F)) ** (1 / _n)
    phi = math.pi / 2 - 2 * math.atan(tp)
    for _ in range(10):
        s = math.sin(phi)
        phi = math.pi / 2 - 2 * math.atan(tp * ((1 - _e * s) / (1 + _e * s)) ** (_e / 2))
    lam = math.atan2(xm, ym) / _n + _lon0
    return math.degrees(phi), math.degrees(lam)


# ── Local planar projection (metres) ──────────────────────────────────────────
# NYC spans < 50 km, so an equirectangular projection about 40.7°N is accurate
# to well under a metre for the distances we measure.

REF_LAT = 40.7
M_PER_DEG_LAT = 111_320.0
M_PER_DEG_LON = M_PER_DEG_LAT * math.cos(math.radians(REF_LAT))


def to_xy(lat, lon):
    return lon * M_PER_DEG_LON, lat * M_PER_DEG_LAT


def to_latlon(x, y):
    return y / M_PER_DEG_LAT, x / M_PER_DEG_LON


# ── Rule parsing (mirrors Swift SignParser) ───────────────────────────────────

_DAY_TOKENS = [("THURS", "THURS"), ("TUES", "TUES"), ("MON", "MON"),
               ("WED", "WED"), ("FRI", "FRI"), ("SAT", "SAT"), ("SUN", "SUN")]
_TIME_RE = re.compile(r'(\d{1,2}(?::\d{2})?(?:AM|PM))-(\d{1,2}(?::\d{2})?(?:AM|PM))')
_ALL_DAYS = ["MON", "TUES", "WED", "THURS", "FRI", "SAT", "SUN"]
_DAY_ORDER = {d: i for i, d in enumerate(_ALL_DAYS)}


def _match_days(text):
    days, seen = [], set()
    for token, day in _DAY_TOKENS:
        if token in text and day not in seen:
            seen.add(day)
            days.append(day)
    return days


def _extract_days(u):
    """Days a restriction is in effect, honoring "EXCEPT" language.

    Days after "EXCEPT" are exempt; with no explicit day list before it, the
    restriction covers all seven days minus the exempt ones.
    """
    idx = u.find("EXCEPT")
    if idx != -1:
        exempt = set(_match_days(u[idx + len("EXCEPT"):]))
        explicit = _match_days(u[:idx])
        base = explicit if explicit else list(_ALL_DAYS)
        days = [d for d in base if d not in exempt]
    else:
        days = _match_days(u)
    return sorted(days, key=lambda d: _DAY_ORDER[d])


def is_cleaning(desc):
    """A street cleaning sign: the broom symbol (sometimes "BRROM"), or the
    sanitation department's."""
    return bool(re.search(r"BROOM|BRROM|SANITATION", desc.upper()))


def parse_rule(desc):
    """A street cleaning rule, as (days, start, end). Other No Parking signs
    are read by `parse_curb_sign`."""
    u = desc.upper()
    if "NO PARKING" not in u or not is_cleaning(u):
        return None
    # "MIDNIGHT-3AM" (overnight cleaning), "NOON-1:30PM", "8:30-10AM",
    # "11:30AM TO 1PM", "10A M-11:30AM".
    t = re.sub(r"\b12\s*(NOON|MIDNIGHT)\b", r"\1", u)
    t = re.sub(r"(\d)\s*([AP])\s+M\b", r"\1\2M", t)
    t = re.sub(r"(\d(?:AM|PM)?|NOON|MIDNIGHT)\s+TO\s+(\d|NOON|MIDNIGHT)", r"\1-\2", t)
    m = next((m for m in _SIGN_TOKEN_RE.finditer(t) if m.group("time")), None)
    if not m:
        return None
    days = _extract_days(u)
    if not days:
        return None
    start, end = _sign_range(m)
    return (",".join(days), _clock_text(start), _clock_text(end))


def _clock_text(minutes):
    """"8AM", "11:30AM", "12PM" (noon), "12AM" (midnight)."""
    h, m = divmod(minutes % (24 * 60), 60)
    h12 = h % 12 or 12
    return f"{h12}{f':{m:02d}' if m else ''}{'AM' if h < 12 else 'PM'}"


# ── No standing / stopping / parking, truck loading (Swift CurbRestriction) ──

_SIGN_TOKEN_RE = re.compile(
    r"(?P<time>(\d{1,2}(?::\d\d)?)\s*(AM|PM)?\s*-\s*(\d{1,2}(?::\d\d)?)\s*(AM|PM)"
    r"|(MIDNIGHT|NOON|\d{1,2}(?::\d\d)?\s*(?:AM|PM))\s*-\s*(MIDNIGHT|NOON|\d{1,2}(?::\d\d)?\s*(?:AM|PM)))"
    r"|\b(?:(?P<d0>MON)(?:DAY)?|(?P<d1>TUE)(?:S|SDAY)?|(?P<d2>WED)(?:NESDAY)?|(?P<d3>THU)(?:RS|RSDAY)?"
    r"|(?P<d4>FRI)(?:DAY)?|(?P<d5>SAT)(?:URDAY)?|(?P<d6>SUN)(?:DAY)?)\b"
    r"|(?P<range>-|\bTHRU\b|\bTHROUGH\b)")
_DAY_WORDS = r"(?:MON|TUE|WED|THU|FRI|SAT|SUN)[A-Z]*"
# "EXCEPT SUNDAY", "EXCEPT SAT & SUN": only days right after EXCEPT are exempt
# ("EXCEPT TRUCKS LOADING … MON-FRI" exempts trucks, not weekdays).
_EXCEPT_DAYS_RE = re.compile(r"\bEXCEPT\s+(" + _DAY_WORDS + r"(?:\s*(?:&|,|AND|-|THRU)\s*" + _DAY_WORDS + r")*)")


def _sign_clock(t):
    t = t.replace(" ", "")
    if t == "MIDNIGHT":
        return 0
    if t == "NOON":
        return 12 * 60
    m = re.match(r"(\d{1,2})(?::(\d\d))?(AM|PM)", t)
    return _clock(m.group(1), m.group(2), m.group(3))


def _sign_range(m):
    """(start, end) minutes for a time-range token. "7-10AM" takes the end's
    half of the day for the start, unless that would put it after the end."""
    if m.group(6):
        return _sign_clock(m.group(6)), _sign_clock(m.group(7))
    end = _sign_clock(m.group(4) + m.group(5))
    if m.group(3):
        return _sign_clock(m.group(2) + m.group(3)), end
    start = _sign_clock(m.group(2) + m.group(5))
    if start >= end:
        start = _sign_clock(m.group(2) + ("AM" if m.group(5) == "PM" else "PM"))
    return start, end


def _day_bits(start, end):
    """Bits for one day, or the range start…end."""
    if start is None:
        return 1 << end
    return sum(1 << i for i in range(start, end + 1))


def _sign_days(text):
    mask, prev, dash = 0, None, False
    for m in _SIGN_TOKEN_RE.finditer(text):
        if m.group("range"):
            dash = prev is not None
        elif not m.group("time"):
            d = next(i for i in range(7) if m.group(f"d{i}"))
            mask |= _day_bits(prev if dash else None, d)
            prev, dash = d, False
    return mask


# "TRUCK LOADING ONLY", "TRUCKS LOADING ONLY", "NLZ (SYMBOL) LOADING ONLY" (a
# neighborhood loading zone), "NO STANDING EXCEPT TRUCKS LOADING & UNLOADING";
# not farmers or flea market loading, which keep to their own season.
_LOADING_RE = re.compile(r"\bTRUCKS? LOADING ONLY\b|^NLZ\b|\bEXCEPT TRUCKS LOADING\b")


def parse_loading(desc):
    """A truck loading zone limited to set hours, as ("loading", [[day mask,
    start, end], ...], False): no standing for anyone else.

    A zone with no hours is a loading zone anytime. "OTHER TIMES NO STANDING"
    (or a bus layover) after the hours is posted on its own as well.
    """
    u = desc.upper().replace("–", "-")
    if not _LOADING_RE.search(u):
        return None
    hours = u.split("OTHER TIMES")[0]
    windows, _ = _posted_hours(hours)
    if not windows and not _names_hours(hours):
        windows = ANYTIME           # "TRUCK LOADING ONLY -->"
    return ("loading", windows, False) if windows else None


def _posted_hours(u, all_day=False):
    """([[day mask, start, end], ...], school days?) for a sign's hours.
    `all_day`: a sign naming days but no hours runs all day on them."""
    u = re.sub(r"\([^)]*\)", " ", u)            # "(SUPERSEDES SP-1120B)", "(SYMBOLS)"
    u = re.sub(r"<?-{2,}>?|<-+|->", " ", u)     # arrows
    school = "SCHOOL DAYS" in u

    exempt = 0
    for m in _EXCEPT_DAYS_RE.finditer(u):
        exempt |= _sign_days(m.group(1))
    u = _EXCEPT_DAYS_RE.sub(" ", u)

    # Days apply to the times that follow them ("MONDAY-FRIDAY 7AM-10PM SUNDAY
    # 7AM-5PM"), or to the times before them when named last ("7-10AM MON THRU
    # FRI").
    groups = []          # [day mask, [(start, end), ...]]
    days, prev, dash, trailing = 0, None, False, False
    for m in _SIGN_TOKEN_RE.finditer(u):
        if m.group("time"):
            if days or not groups or trailing:
                groups.append([days, []])
            groups[-1][1].append(_sign_range(m))
            days, prev, dash, trailing = 0, None, False, False
        elif m.group("range"):
            dash = prev is not None
        else:
            d = next(i for i in range(7) if m.group(f"d{i}"))
            bits = _day_bits(prev if dash else None, d)
            if groups and not groups[-1][0] and not days:
                groups[-1][0] |= bits        # days named after their times
                trailing = True
            elif trailing:
                groups[-1][0] |= bits
            else:
                days |= bits
            prev, dash = d, False
    default = 0x1F if school else 0x7F
    if not groups and all_day:
        # "NO PARKING SATURDAY SUNDAY & HOLIDAYS", "NO PARKING EXCEPT SUNDAY":
        # days but no hours, so all day on them.
        mask = _sign_days(u)
        mask = (mask or (0x7F if exempt else 0)) & ~exempt
        return ([[mask, 0, 24 * 60]] if mask else []), school
    windows = []
    for mask, times in groups:
        mask = (mask or default) & ~exempt
        for start, end in times:
            if end <= start:
                end += 24 * 60      # overnight: "10PM-5AM"
            if mask:
                windows.append([mask, start, end])
    return windows, school


# ── Every other curb sign (Swift CurbRestriction) ──────────────────────────

ANYTIME = [[0x7F, 0, 24 * 60]]

_MONTHS = {m: i + 1 for i, m in enumerate(
    ["JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC"])}
_MONTH = r"(JAN|FEB|MAR|APR|MAY|JUN|JUL|AUG|SEP|OCT|NOV|DEC)[A-Z]*\.?"
# "MAY 15 - SEPT 30", "MAY-JULY", "FEB 1 - DEC 31"
_DATE = r"(?:\s*(\d{1,2})(?![\d:]|\s*(?:AM|PM)))?"     # a day, not "11AM"
_SEASON_RE = re.compile(r"\b" + _MONTH + _DATE + r"\s*(?:-|THRU|TO)\s*" + _MONTH + _DATE)


def _season(u):
    """([start, end] as month × 100 + day, the text without it), or (None, u).
    A month alone runs from its 1st, or to its end."""
    m = _SEASON_RE.search(u)
    if not m:
        return None, u
    start = _MONTHS[m.group(1)] * 100 + int(m.group(2) or 1)
    end = _MONTHS[m.group(3)] * 100 + int(m.group(4) or 31)
    return [start, end], u[:m.start()] + " " + u[m.end():]


# Who an Authorized Vehicles Only curb is for, as a short name ("Police only").
_AUTHORIZED_FOR = [
    (r"MTA POLICE", "MTA police"), (r"POLICE", "Police"), (r"FIRE DEPARTMENT|FDNY", "Fire Department"),
    (r"EDUCATION|SCHOOL|FACULTY", "School staff"), (r"SANITATION", "Sanitation"),
    (r"CONSUL|DIPLOMAT", "Diplomats"), (r"POSTAL", "Postal Service"),
    (r"NYSJ|COURT|JUDICIA|DISTRICT ATTORNEY", "Court staff"),
    (r"AMBULANCE|AMBULETTE", "Ambulances"), (r"DOCTOR", "Doctors"), (r"PRESS|\bNYP\b", "Press"),
    (r"ROAD TEST", "Road tests"), (r"FARMERS MARKET", "Farmers market"),
    (r"TRANSPORTATION", "DOT"), (r"PARKS", "Parks Dept"), (r"\bMTA\b", "MTA"),
]
_AUTHORIZED_RE = re.compile(r"\bAVO\b|AUTHORIZED VEHICLES|PLATES ONLY|AMBULANCE|AMBULETTE|ROAD TEST ONLY"
                            r"|FARMERS MARKET ONLY")

# Curbs kept for one use, no standing for anyone else; most have no hours.
_RESERVED = [
    (r"BUS STOP|HANDICAP BUS|ACCESS-A-RIDE", "Bus stop"),
    (r"CARSHARE|CAR SHARE", "Car share only"),
    (r"FIRE ZONE", "Fire zone"),
    (r"HOTEL LOADING ZONE", "Hotel loading zone"),
    (r"TAXI.*STAND", "Taxi stand"),
    (r"CHARGING ONLY", "EV charging only"),
    (r"COMMUTER VAN", "Commuter van stop"),
    (r"BUS LAYOVER", "Bus layover"),
    (r"HARD ?HAT|TEMPORARY CONSTRUCTION", "Construction zone"),
]

# Posted for information only: where to park, but nothing to move for.
_NOTICES = [
    (r"STADIUM EVENT", "No parking during stadium events"),
    (r"BACK IN ANGLE PARKING ONLY", "Back-in angle parking"),
    (r"BACK IN (\d+) DEG PARKING ONLY", "Back-in {}° parking"),
    (r"PARALLEL PARKING ONLY", "Parallel parking only"),
]

# "2 HOUR PARKING 8AM-7PM EXCEPT SUNDAY", "1/2 HOUR PARKING", "15 MINUTE PARKING"
_LIMIT_RE = re.compile(r"^(\d+)(?:/(\d+))?\s*(HOUR|MINUTE)S?\s+PARKING\b")
_NOT_PASSENGER = re.compile(r"TRAILER|BUSES|METER|\bHMP\b|\bMMP\b|IDLING")


def parse_curb_sign(desc):
    """Any curb sign other than street cleaning, as (kind, [[day mask, start,
    end], ...], school days?, extras), or None.

    Kinds: "standing", "stopping", "parking" (no standing / stopping / parking
    for a time, anytime, or kept for one use: a bus stop, fire zone, taxi stand),
    "loading" (truck loading zones), "authorized" (Authorized Vehicles Only:
    police, schools, diplomats, ambulances), "limit" (free parking up to a time
    limit) and "notice" (no hours: back-in parking, stadium event days).
    Extras, each only when it applies: "label" (what the sign is for), "season"
    ([start, end], month × 100 + day), "holidays" (also on major holidays) and
    "limit" (minutes).

    "School days" are read as Monday to Friday; there's no school calendar to
    narrow them, so they err toward the rule applying.
    """
    u = desc.upper().replace("–", "-")
    if "NO PARKING" in u and is_cleaning(u):
        return None
    loading = parse_loading(desc)
    if loading:
        return loading + ({},)
    if "CODING RIDER" in u or "INFORMATION" in u:
        return None
    for pattern, label in _NOTICES:
        m = re.search(pattern, u)
        if m:
            return ("notice", [], False, {"label": label.format(*m.groups())})

    season, u = _season(u)
    extras = {}
    if season:
        extras["season"] = season
    if re.search(r"HOLIDAYS|HOILDAYS", u):
        extras["holidays"] = 1
    other_times = re.search(r"OTHER TIMES NO (STANDING|STOPPING|PARKING)", u)

    m = _LIMIT_RE.match(u)
    if m and not _NOT_PASSENGER.search(u):
        n = int(m.group(1)) / int(m.group(2) or 1)
        extras["limit"] = round(n * (60 if m.group(3) == "HOUR" else 1))
        windows, school = _posted_hours(u, all_day=True)
        return ("limit", windows or ANYTIME, school, extras)

    if _AUTHORIZED_RE.search(u) and "COMMUTER VAN" not in u:
        label = next((l for p, l in _AUTHORIZED_FOR if re.search(p, u)), None)
        if label:
            extras["label"] = label
        windows, school = _posted_hours(u.split("OTHER TIMES")[0], all_day=True)
        if other_times or not windows or "ANYTIME" in u:
            windows, school = ANYTIME, False
            if other_times:
                extras.pop("season", None)      # no standing out of season too
        return ("authorized", windows, school, extras)

    label = next((l for p, l in _RESERVED if re.search(p, u)), None)
    if "NO STOPPING" in u:
        kind = "stopping"
    elif "NO STANDING" in u:
        kind = "standing"
    elif "NO PARKING" in u:
        kind = "parking"
    elif label:
        kind = "standing"
    else:
        return None
    if label:
        extras["label"] = label
    if other_times:
        return None     # hours, then no standing anytime: read as their hours elsewhere
    if "ANYTIME" in u or label and (not _names_hours(u) or "OTHER TIMES" in u):
        return (kind, ANYTIME, False, extras)
    windows, school = _posted_hours(u, all_day=True)
    if not windows:
        # "NO STANDING -->": no hours, no days, so anytime.
        if re.fullmatch(r"NO (STANDING|STOPPING|PARKING)\s*(<?-+>?|W/ SINGLE ARROW|\(SINGLE ARROW\))?\s*",
                        re.sub(r"\([^)]*\)", " ", u).strip() if "SINGLE ARROW" not in u else u.split("(SUPER")[0].strip()):
            return (kind, ANYTIME, False, extras)
        return None
    return (kind, windows, school, extras)


def _names_hours(u):
    """Whether a sign names any days or times."""
    return any(m.group("time") or not m.group("range")
               for m in _SIGN_TOKEN_RE.finditer(re.sub(r"\([^)]*\)", " ", u)))


# ── Meter parsing (read by Swift MeterInfo) ───────────────────────────────────

_WEEKDAYS = ["MONDAY", "TUESDAY", "WEDNESDAY", "THURSDAY", "FRIDAY", "SATURDAY", "SUNDAY"]
# Time ranges before days, so a range's own dash isn't read as a day range.
_METER_TOKEN_RE = re.compile(
    r"(?P<time>(\d{1,2})(?::(\d\d))?\s*(AM|PM)\s*-\s*(\d{1,2})(?::(\d\d))?\s*(AM|PM))"
    r"|(?P<day>MONDAY|TUESDAY|WEDNESDAY|THURSDAY|FRIDAY|SATURDAY|SUNDAY)(?:DAY)?"
    r"|(?P<dash>-)")
_VEHICLES = {"All Vehicles": "all", "Dual (Commercial / All Vehicles)": "dual",
             "Commercial Only": "commercial"}


def _clock(h, m, ampm):
    return (int(h) % 12 + (12 if ampm == "PM" else 0)) * 60 + int(m or 0)


def parse_meter_hours(text):
    """"Monday-Friday 8:30 AM-12 PM, 2 PM-7 PM, Saturday 8 AM-7 PM" →
    [[day mask, start, end], ...] with Monday as bit 0 and minutes after
    midnight; an end at or before the start runs past midnight.

    A time range applies to the days most recently named. Seasonal variants
    ("… Jan-May, … June-Aug") keep every window, so the union errs toward
    meters being on.
    """
    windows, days, prev_day, dash, after_time = [], 0, None, False, False
    for m in _METER_TOKEN_RE.finditer((text or "").upper()):
        if m.group("time"):
            g = m.groups()
            start, end = _clock(g[1], g[2], g[3]), _clock(g[4], g[5], g[6])
            if end <= start:
                end += 24 * 60
            windows.append([days or 0x7F, start, end])
            after_time, dash = True, False
        elif m.group("day"):
            d = _WEEKDAYS.index(m.group("day"))
            if after_time:
                days, after_time = 0, False
            if dash and prev_day is not None:
                for i in range(prev_day, d + 1):
                    days |= 1 << i
            else:
                days |= 1 << d
            prev_day, dash = d, False
        else:
            dash = prev_day is not None and not after_time
    return windows


def _first_hour_cents(rate):
    m = re.search(r"\$(\d+(?:\.\d\d)?) (?:1st Hour|per Hour|per 30 Minutes)", rate or "")
    if not m:
        return None
    cents = round(float(m.group(1)) * 100)
    return cents * 2 if "per 30 Minutes" in m.group(0) else cents


def _limit_minutes(limit):
    m = re.search(r"(\d+) (Hour|Minute)", limit or "")
    return int(m.group(1)) * (60 if m.group(2) == "Hour" else 1) if m else None


def _na(value):
    value = (value or "").strip()
    return None if value in ("", "N/A") else value


def parse_meter(row):
    """Compact meter record for one ParkNYC block face, or None if unusable."""
    vehicles = _VEHICLES.get((row.get("vehicle_ty") or "").strip())
    zone = (row.get("pay_by_cel") or "").strip()
    if not vehicles or not zone:
        return None
    meter = {"zone": zone, "vehicles": vehicles}
    for prefix, fields in (("", ("all_vehicl", "all_vehi_1", "all_vehi_2")),
                           ("commercial_", ("commercial", "commerci_1", "commerci_2"))):
        limit, hours, rate = (_na(row.get(f)) for f in fields)
        windows = parse_meter_hours(hours)
        if not windows:
            continue
        meter[prefix + "windows"] = windows
        meter[prefix + "hours"] = hours
        if limit:
            meter[prefix + "limit"] = limit
            meter[prefix + "limit_min"] = _limit_minutes(limit)
        if rate:
            meter[prefix + "rate"] = rate
            meter[prefix + "first_hour"] = _first_hour_cents(rate)
    if "windows" not in meter and "commercial_windows" not in meter:
        return None
    return {k: v for k, v in meter.items() if v is not None}


# ── Street-name normalisation ─────────────────────────────────────────────────

_WORDS = {
    "EAST": "E", "WEST": "W", "NORTH": "N", "SOUTH": "S",
    "STREET": "ST", "STR": "ST", "AVENUE": "AV", "AVE": "AV", "PLACE": "PL",
    "ROAD": "RD", "BOULEVARD": "BLVD", "DRIVE": "DR", "LANE": "LN",
    "PARKWAY": "PKWY", "SQUARE": "SQ", "TERRACE": "TER", "COURT": "CT",
    "EXPRESSWAY": "EXPWY", "EXPY": "EXPWY", "HIGHWAY": "HWY", "TURNPIKE": "TPKE",
    "CRESCENT": "CRES", "CIRCLE": "CIR", "PLAZA": "PLZ", "SAINT": "ST",
    "FORT": "FT", "MOUNT": "MT", "CONCOURSE": "CONC", "HEIGHTS": "HTS",
    "EXTENSION": "EXT", "WALK": "WK", "LOOP": "LOOP", "ALLEY": "ALY",
    "SLIP": "SLIP", "ROW": "ROW", "GARDENS": "GDNS", "POINT": "PT",
    "BEACH": "BCH", "VILLAGE": "VLG", "HILL": "HL", "SOUTHWEST": "SW",
    "SOUTHEAST": "SE", "NORTHWEST": "NW", "NORTHEAST": "NE",
    "FIRST": "1", "SECOND": "2", "THIRD": "3", "FOURTH": "4", "FIFTH": "5",
    "SIXTH": "6", "SEVENTH": "7", "EIGHTH": "8", "NINTH": "9", "TENTH": "10",
    "ELEVENTH": "11", "TWELFTH": "12",
}
_ORDINAL_RE = re.compile(r"^(\d+)(ST|ND|RD|TH)$")


def norm_name(name):
    if not name:
        return ""
    tokens = []
    for t in re.split(r"[\s\-\.']+", name.upper()):
        if not t:
            continue
        m = _ORDINAL_RE.match(t)
        if m:
            t = m.group(1)
        tokens.append(_WORDS.get(t, t))
    # "B 69 ST" is the sign dataset's shorthand for Beach 69 St (Rockaways).
    if len(tokens) >= 2 and tokens[0] == "B" and tokens[1].isdigit():
        tokens[0] = "BCH"
    return " ".join(tokens)


def name_key(name):
    """Spacing-insensitive key: MAC DOUGAL ST == MACDOUGAL ST, DE KALB == DEKALB."""
    return norm_name(name).replace(" ", "")


def names_similar(a, b):
    """Loose match for spelling variants (KOSCIUSKO/KOSCIUSZKO, FRED/FREDERICK
    DOUGLASS). Only used for a sign with no exact-name candidate nearby."""
    if not a or not b:
        return False
    if a in b or b in a:
        return True
    return difflib.SequenceMatcher(None, a, b).ratio() >= 0.8


SIDE_VECTORS = {"N": (0.0, 1.0), "S": (0.0, -1.0), "E": (1.0, 0.0), "W": (-1.0, 0.0)}

BORO_CODES = {"MANHATTAN": "1", "BRONX": "2", "BROOKLYN": "3", "QUEENS": "4",
              "STATEN ISLAND": "5"}


# ── Geometry helpers ──────────────────────────────────────────────────────────

def project_on_polyline(px, py, pts):
    """(distance, arclength, signed side, (dx, dy)) of point onto polyline.

    side > 0 means the point is to the LEFT of the digitised direction; (dx, dy)
    is the unit direction of the polyline at the projection.
    """
    best = (float("inf"), 0.0, 0.0, (1.0, 0.0))
    run = 0.0
    for (x1, y1), (x2, y2) in zip(pts, pts[1:]):
        dx, dy = x2 - x1, y2 - y1
        seg2 = dx * dx + dy * dy
        seg = math.sqrt(seg2)
        if seg2 == 0:
            continue
        t = max(0.0, min(1.0, ((px - x1) * dx + (py - y1) * dy) / seg2))
        qx, qy = x1 + t * dx, y1 + t * dy
        d = math.hypot(px - qx, py - qy)
        if d < best[0]:
            cross = dx * (py - y1) - dy * (px - x1)
            best = (d, run + t * seg, cross, (dx / seg, dy / seg))
        run += seg
    return best


def polyline_length(pts):
    return sum(math.hypot(x2 - x1, y2 - y1) for (x1, y1), (x2, y2) in zip(pts, pts[1:]))


def offset_polyline(pts, dist):
    """Offset a polyline to the LEFT by dist metres (negative = right), mitred joins."""
    n = len(pts)
    normals = []
    for (x1, y1), (x2, y2) in zip(pts, pts[1:]):
        L = math.hypot(x2 - x1, y2 - y1) or 1.0
        normals.append((-(y2 - y1) / L, (x2 - x1) / L))
    out = []
    for i in range(n):
        if i == 0:
            nx, ny = normals[0]
        elif i == n - 1:
            nx, ny = normals[-1]
        else:
            ax, ay = normals[i - 1]
            bx, by = normals[i]
            mx, my = ax + bx, ay + by
            ml = math.hypot(mx, my)
            if ml < 1e-6:
                nx, ny = bx, by
            else:
                mx, my = mx / ml, my / ml
                cos_half = max(0.3, mx * ax + my * ay)   # clamp mitre on sharp turns
                nx, ny = mx / cos_half, my / cos_half
        out.append((pts[i][0] + nx * dist, pts[i][1] + ny * dist))
    return out


def trim_polyline(pts, start, end):
    """Sub-polyline from arclength `start` to `total - end`."""
    total = polyline_length(pts)
    a, b = start, total - end
    if b - a < 1.0:
        return None
    out, run = [], 0.0
    for (x1, y1), (x2, y2) in zip(pts, pts[1:]):
        seg = math.hypot(x2 - x1, y2 - y1)
        if seg == 0:
            continue
        s0, s1 = run, run + seg
        if s1 >= a and s0 <= b:
            t0 = max(0.0, (a - s0) / seg)
            t1 = min(1.0, (b - s0) / seg)
            p0 = (x1 + (x2 - x1) * t0, y1 + (y2 - y1) * t0)
            p1 = (x1 + (x2 - x1) * t1, y1 + (y2 - y1) * t1)
            if not out:
                out.append(p0)
            out.append(p1)
        run = s1
    return out if len(out) >= 2 else None


def point_and_bearing_at(pts, s):
    run = 0.0
    for (x1, y1), (x2, y2) in zip(pts, pts[1:]):
        seg = math.hypot(x2 - x1, y2 - y1)
        if seg == 0:
            continue
        if run + seg >= s:
            t = (s - run) / seg
            bearing = (math.degrees(math.atan2(x2 - x1, y2 - y1)) + 360) % 360
            return (x1 + (x2 - x1) * t, y1 + (y2 - y1) * t), bearing
        run += seg
    (x1, y1), (x2, y2) = pts[-2], pts[-1]
    return pts[-1], (math.degrees(math.atan2(x2 - x1, y2 - y1)) + 360) % 360


def order_chain(members, segs, node_key):
    """Order same-street pieces end-to-end into one path.

    Returns [(piece id, reversed)] from one end to the other, or None when the
    pieces don't form a simple path (loops, forks), in which case each piece is
    treated as its own block.
    """
    if len(members) == 1:
        return [(members[0], False)]
    at_node = defaultdict(list)
    for pid in members:
        at_node[node_key(segs[pid]["pts"][0])].append(pid)
        at_node[node_key(segs[pid]["pts"][-1])].append(pid)
    ends = [n for n, ps in at_node.items() if len(ps) == 1]
    if len(ends) != 2 or any(len(ps) > 2 for ps in at_node.values()):
        return None
    chain, used, node = [], set(), ends[0]
    while True:
        nxt = [p for p in at_node[node] if p not in used]
        if not nxt:
            break
        pid = nxt[0]
        used.add(pid)
        rev = node_key(segs[pid]["pts"][0]) != node
        chain.append((pid, rev))
        node = node_key(segs[pid]["pts"][0] if rev else segs[pid]["pts"][-1])
    return chain if len(chain) == len(members) else None


def compass_side(nx, ny):
    """Cardinal letter for an outward normal vector (x east, y north)."""
    ang = (math.degrees(math.atan2(nx, ny)) + 360) % 360
    return "NESW"[int(((ang + 45) % 360) // 90)]


# ── Placing signs by their distance along the order ───────────────────────────
#
# Every sign gives its distance, in feet, from the order's `from_street` along
# `on_street` toward `to_street`, and the dataset's coordinates are worked out
# from it (they agree within 5 m for the typical sign). But about one order in
# fifteen has signs with no coordinates, or one point for all of them: Parkside
# Av from Ocean Av to Park Circle has 18 signs over half a mile, all at one
# corner, which put every rule on one block and left the others bare. Those
# signs are placed from their distances instead.

_DEAD_END_RE = re.compile(r"^(DEAD ?END|CUL DE SAC)")


def _cross_similar(a, b):
    """A cross street under a variant spelling (FRED/FREDERICK DOUGLASS, ADAM
    C/CLAYTON POWELL). Numbered streets have to match exactly: E 126 ST is a
    block from E 127 ST."""
    if not a or not b or re.search(r"\d", a + b):
        return 0.0
    ratio = difflib.SequenceMatcher(None, a, b).ratio()
    return ratio if ratio >= 0.75 else 0.0


class StreetRoutes:
    """The centerline as a graph of named streets, to find the stretch of
    street an order covers."""

    def __init__(self, cscl_raw):
        self.pieces = {}                           # id → (points, length)
        self.street_nodes = defaultdict(set)       # (boro, street) → nodes on it
        self.node_names = defaultdict(set)         # node → streets meeting there
        self.node_degree = Counter()               # node → pieces meeting there
        self.links = defaultdict(lambda: defaultdict(list))   # (boro, street) → node → [(node, piece)]
        for r in cscl_raw:
            pts = []
            for line in (r.get("the_geom") or {}).get("coordinates") or []:
                for lon, lat in line:
                    p = to_xy(lat, lon)
                    if not pts or p != pts[-1]:
                        pts.append(p)
            if len(pts) < 2:
                continue
            pid = r["physicalid"]
            self.pieces[pid] = (pts, polyline_length(pts))
            a, b = self.node(pts[0]), self.node(pts[-1])
            self.node_degree[a] += 1
            self.node_degree[b] += 1
            name = name_key(r.get("full_street_name"))
            if not name:
                continue
            street = (r.get("boroughcode"), name)
            self.street_nodes[street].update((a, b))
            self.node_names[a].add(name)
            self.node_names[b].add(name)
            self.links[street][a].append((b, pid))
            self.links[street][b].append((a, pid))

    @staticmethod
    def node(p):
        return (round(p[0], 1), round(p[1], 1))

    def _ends(self, boro, on, cross_raw):
        """Nodes where `on` meets the cross street: by name, else by its
        closest variant spelling. For "DEAD END", where the street stops with
        nothing else there, or failing that, no other named street."""
        nodes = self.street_nodes.get((boro, on), set())
        if _DEAD_END_RE.match(" ".join((cross_raw or "").upper().split())):
            links = self.links[(boro, on)]
            ends = {n for n in nodes if len(links[n]) == 1}
            return ({n for n in ends if self.node_degree[n] == 1}
                    or {n for n in ends if not any(name != on and not name.startswith("UNNAMED")
                                                   for name in self.node_names[n])})
        cross = name_key(cross_raw)
        if not cross or cross == on:
            return set()
        exact = nodes & self.street_nodes.get((boro, cross), set())
        if exact:
            return exact
        names = sorted({name for n in nodes for name in self.node_names[n]} - {on})
        best = max(names, key=lambda name: _cross_similar(cross, name), default=None)
        if not best or not _cross_similar(cross, best):
            return set()
        return {n for n in nodes if best in self.node_names[n]}

    def routes(self, borough, on_street, from_street, to_street):
        """The ways an order can run along `on_street` from where it meets
        `from_street` to where it meets `to_street`, each as [(piece, node
        it's entered at), ...]. One, the shortest when the streets meet more
        than once; two for a loop or crescent that meets the same cross street
        at both ends, which could be signed either way round; none when the
        street isn't in the centerline under that name, or an end isn't found.
        """
        boro = BORO_CODES.get((borough or "").strip().upper())
        on = name_key(on_street)
        links = self.links.get((boro, on))
        if not links:
            return []
        if name_key(from_street) == name_key(to_street):
            ends = sorted(self._ends(boro, on, from_street))
            if len(ends) != 2:
                return []
            ways = [self._path(links, {ends[0]}, {ends[1]}), self._path(links, {ends[1]}, {ends[0]})]
        else:
            starts = self._ends(boro, on, from_street)
            ways = [self._path(links, starts, self._ends(boro, on, to_street) - starts)]
        return [way for way in ways if way]

    def _path(self, links, starts, ends):
        """The shortest way along a street from any of `starts` to any of
        `ends` (Dijkstra, from every start at once), or None."""
        if not starts or not ends:
            return None
        best = {n: 0.0 for n in starts}
        came = {}
        queue = [(0.0, n) for n in starts]
        heapq.heapify(queue)
        while queue:
            d, n = heapq.heappop(queue)
            if d > best.get(n, float("inf")):
                continue
            if n in ends:
                path = []
                while n in came:
                    n, pid = came[n]
                    path.append((pid, n))
                return path[::-1]
            for m, pid in links[n]:
                dm = d + self.pieces[pid][1]
                if dm < best.get(m, float("inf")):
                    best[m] = dm
                    came[m] = (n, pid)
                    heapq.heappush(queue, (dm, m))
        return None

    def length(self, path):
        return sum(self.pieces[pid][1] for pid, _ in path)

    def polyline(self, path):
        """A route's points, end to end."""
        line = []
        for pid, entered in path:
            pts = self.pieces[pid][0]
            if self.node(pts[0]) != entered:
                pts = pts[::-1]
            line.extend(pts if not line else pts[1:])
        return line

    def locate(self, path, d):
        """(point, piece it's on) `d` metres along a route."""
        run = 0.0
        for i, (pid, entered) in enumerate(path):
            pts, length = self.pieces[pid]
            if run + length >= d or i == len(path) - 1:
                if self.node(pts[0]) != entered:
                    pts = pts[::-1]
                return point_and_bearing_at(pts, min(max(d - run, 0.0), length))[0], pid
            run += length

    def point_at(self, path, d):
        """The point `d` metres along a route."""
        return self.locate(path, d)[0]


def _sign_coords(sg):
    """A sign's coordinates in metres (see `to_xy`), or None."""
    try:
        x_ft = float(sg.get("sign_x_coord") or 0)
        y_ft = float(sg.get("sign_y_coord") or 0)
    except ValueError:
        return None
    if not x_ft or not y_ft:
        return None
    return to_xy(*sp_to_latlon(x_ft, y_ft))


def _sign_distance(sg):
    """A sign's distance along its order in metres, or None."""
    try:
        return float(sg.get("distance_from_intersection")) * 0.3048
    except (TypeError, ValueError):
        return None


def place_by_distance(sign_lists, routes, stats):
    """Sets "_xy" (metres) and "_piece" (the centerline piece it's on) on each
    sign to be placed by its distance along its order rather than by its
    coordinates: signs with no coordinates, and "stacked" signs, three or more
    sharing a point though their distances put them far apart.

    The order's route has to be trusted first. Where the order has signs with
    coordinates of their own, most of them have to sit where their distances
    say. Where it has none, the distances have to fit within the route, and
    the shared point has to be somewhere along it.
    """
    orders = defaultdict(list)
    for signs in sign_lists:
        for sg in signs:
            orders[(sg.get("borough"), sg.get("order_number"))].append(sg)

    for signs in orders.values():
        xy = [_sign_coords(sg) for sg in signs]
        dist = [_sign_distance(sg) for sg in signs]
        stacked = set()
        if len(signs) >= 3:
            for i, p in enumerate(xy):
                if p is None or dist[i] is None:
                    continue
                near = {round(dist[j]) for j, q in enumerate(xy)
                        if q is not None and dist[j] is not None
                        and math.hypot(p[0] - q[0], p[1] - q[1]) <= STACK_RADIUS_M}
                if len(near) >= 3 and max(near) - min(near) >= STACK_SPREAD_M:
                    stacked.add(i)
        need = [i for i in range(len(signs)) if xy[i] is None or i in stacked]
        if not need:
            continue
        stats["by_distance wanted"] += len(need)

        first = signs[0]
        ways = routes.routes(first.get("borough"), first.get("on_street"),
                             first.get("from_street"), first.get("to_street"))
        if not ways:
            stats["by_distance no_route"] += len(need)
            continue
        known = [i for i in range(len(signs))
                 if xy[i] is not None and i not in stacked and dist[i] is not None]
        path = None
        if known:
            def agreeing(way):
                length = routes.length(way)
                points = [routes.point_at(way, min(dist[i], length)) for i in known]
                return sum(math.hypot(xy[i][0] - x, xy[i][1] - y) <= ROUTE_CHECK_M
                           for i, (x, y) in zip(known, points))
            best = max(ways, key=agreeing)
            if agreeing(best) * 2 >= len(known):
                path = best
        elif len(ways) == 1:
            line = routes.polyline(ways[0])
            furthest = max((dist[i] for i in need if dist[i] is not None), default=0.0)
            if (furthest <= routes.length(ways[0]) + ROUTE_OVERRUN_M
                    and all(project_on_polyline(xy[i][0], xy[i][1], line)[0] <= 2 * ROUTE_CHECK_M
                            for i in stacked)):
                path = ways[0]
        if not path:
            stats["by_distance route_untrusted"] += len(need)
            continue
        length = routes.length(path)
        for i in need:
            if dist[i] is None or dist[i] > length + ROUTE_OVERRUN_M:
                stats["by_distance past_the_route"] += 1
                continue
            signs[i]["_xy"], signs[i]["_piece"] = routes.locate(path, min(dist[i], length))
            stats["by_distance placed"] += 1


def sign_position(sg):
    """Where a sign stands, in metres: by its distance along its order when
    its coordinates can't be used (`place_by_distance`), else its coordinates."""
    return sg.get("_xy") or _sign_coords(sg)


# ── Main build ────────────────────────────────────────────────────────────────

def build(signs_raw, cscl_raw, meters_raw, standing_raw):
    # Centerline segments, in metres.
    segs = {}
    for r in cscl_raw:
        if r.get("rw_type") not in PARKABLE_RW_TYPES:
            continue
        geom = r.get("the_geom") or {}
        lines = geom.get("coordinates") or []
        if not lines:
            continue
        # MultiLineStrings are almost always a single part; chain parts in order.
        pts = []
        for line in lines:
            for lon, lat in line:
                p = to_xy(lat, lon)
                if not pts or p != pts[-1]:
                    pts.append(p)
        if len(pts) < 2:
            continue
        pid = r["physicalid"]
        try:
            width_ft = float(r.get("streetwidth") or 0) or DEFAULT_WIDTH_FT
        except ValueError:
            width_ft = DEFAULT_WIDTH_FT
        segs[pid] = {
            "pts": pts,
            "name": name_key(r.get("full_street_name")),
            "label": (r.get("stname_label") or r.get("full_street_name") or "").strip(),
            "boro": r.get("boroughcode"),
            "width_m": width_ft * 0.3048,
        }
    print(f"Centerline segments: {len(segs)}")

    # Grid index of polyline vertices' bounding boxes.
    CELL = 60.0
    grid = defaultdict(list)
    for pid, s in segs.items():
        xs = [p[0] for p in s["pts"]]
        ys = [p[1] for p in s["pts"]]
        for gx in range(int(min(xs) // CELL), int(max(xs) // CELL) + 1):
            for gy in range(int(min(ys) // CELL), int(max(ys) // CELL) + 1):
                grid[(gx, gy)].append(pid)

    # Node → segments, for cross-street names and intersection trimming.
    def node_key(p):
        return (round(p[0], 1), round(p[1], 1))

    node_segs = defaultdict(set)
    for pid, s in segs.items():
        node_segs[node_key(s["pts"][0])].add(pid)
        node_segs[node_key(s["pts"][-1])].add(pid)

    # Merge centerline pieces into whole blocks. CSCL splits a street at every
    # node, including mid-block ones (width changes, driveways, turn bays). Where
    # a node joins exactly two pieces of the same street, both belong to one block.
    parent = {pid: pid for pid in segs}

    def find(a):
        while parent[a] != a:
            parent[a] = parent[parent[a]]
            a = parent[a]
        return a

    for pids in node_segs.values():
        if len(pids) == 2:
            a, b = pids
            if segs[a]["name"] and segs[a]["name"] == segs[b]["name"]:
                parent[find(a)] = find(b)

    groups = defaultdict(list)
    for pid in segs:
        groups[find(pid)].append(pid)

    blocks = {}      # block id → {"pts", "name", "label", "width_m", "members"}
    seg_block = {}   # piece id → (block id, piece runs against block direction)
    for members in groups.values():
        chain = order_chain(members, segs, node_key)
        if chain is None:
            chain_list = [[(pid, False)] for pid in members]
        else:
            chain_list = [chain]
        for ch in chain_list:
            bid = min(pid for pid, _ in ch)
            pts = []
            wsum = lsum = 0.0
            for pid, rev in ch:
                piece = segs[pid]["pts"][::-1] if rev else segs[pid]["pts"]
                pts.extend(piece if not pts else piece[1:])
                L = polyline_length(segs[pid]["pts"])
                wsum += segs[pid]["width_m"] * L
                lsum += L
                seg_block[pid] = (bid, rev)
            first = segs[ch[0][0]]
            blocks[bid] = {"pts": pts, "name": first["name"], "label": first["label"],
                           "width_m": wsum / lsum if lsum else first["width_m"],
                           "members": {pid for pid, _ in ch}}
    print(f"Blocks after merging mid-block nodes: {len(blocks)}")

    # Display names in the sign dataset's style ("EAST 20 STREET"), keyed by
    # normalised name, so cross streets read the same as the street itself.
    display = defaultdict(Counter)
    for sg in signs_raw:
        for field in ("on_street", "from_street", "to_street"):
            raw = " ".join((sg.get(field) or "").upper().split())
            if raw:
                display[name_key(raw)][raw] += 1

    def display_name(key, fallback):
        c = display.get(key)
        return c.most_common(1)[0][0] if c else " ".join(fallback.upper().split())

    def face_key(px, py, street, borough, side_label, stats, kind, piece=None):
        """(block id, "L"/"R") of the block face nearest a point, or None.
        `piece`: the centerline piece a sign placed by its distance is on
        (`place_by_distance`), which a point at a corner can't tell from the
        next block's."""
        want = name_key(street)
        boro = BORO_CODES.get((borough or "").strip().upper())
        gx, gy = int(px // CELL), int(py // CELL)
        cands = set()
        if piece not in segs:       # no piece, or one that isn't a street to park on
            piece = None
            for dx in (-1, 0, 1):
                for dy in (-1, 0, 1):
                    cands.update(grid.get((gx + dx, gy + dy), ()))

        # Equally near pieces go by id, so every build reads the same.
        best_named, best_similar = None, None
        for pid in cands:
            s = segs[pid]
            if boro is not None and s["boro"] != boro:
                continue
            d, along, side, direction = project_on_polyline(px, py, s["pts"])
            if d > SNAP_RADIUS_M:
                continue
            item = (d, pid, side, direction)
            if want and s["name"] == want:
                if best_named is None or item[:2] < best_named[:2]:
                    best_named = item
            elif d <= SIMILAR_RADIUS_M and names_similar(want, s["name"]):
                if best_similar is None or item[:2] < best_similar[:2]:
                    best_similar = item

        if piece:
            d, _, side, direction = project_on_polyline(px, py, segs[piece]["pts"])
            hit = (d, piece, side, direction)
            stats[f"{kind} placed_by_distance"] += 1
        elif best_named:
            hit = best_named
            stats[f"{kind} snapped_named"] += 1
        elif best_similar:
            hit = best_similar
            stats[f"{kind} snapped_similar"] += 1
        else:
            stats[f"{kind} unmatched"] += 1
            return None

        _, pid, side, (dx, dy) = hit
        # Which side of the street: the posted side_of_street. Sign coordinates
        # are geocoded onto the centerline (median ~1 m from it), so their
        # position only decides the side when the label is missing or runs
        # along the street.
        label = SIDE_VECTORS.get((side_label or "").strip().upper())
        left_dot = (-dy * label[0] + dx * label[1]) if label else 0.0
        if abs(left_dot) >= 0.15:
            on_left = left_dot > 0
            stats[f"{kind} side_from_label"] += 1
            if (side > 0) != on_left:
                stats[f"{kind} side_label_overrode_position"] += 1
        elif abs(side) > 1e-9:
            on_left = side > 0
            stats[f"{kind} side_from_position"] += 1
        else:
            stats[f"{kind} side_unknown"] += 1
            return None
        bid, rev = seg_block[pid]
        return (bid, "L" if on_left != rev else "R")

    # Snap signs.
    faces = defaultdict(lambda: {"rules": [], "rule_keys": set(), "names": Counter(),
                                 "n": 0, "meter": None, "meter_len": 0.0,
                                 "standing": defaultdict(list), "anytime": [], "poles": []})
    stats = Counter()
    # Signs whose coordinates are missing, or shared by a whole order, go by
    # their distance along the order instead.
    place_by_distance([signs_raw, standing_raw], StreetRoutes(cscl_raw), stats)
    for sg in signs_raw:
        rule = parse_rule(sg.get("sign_description") or "")
        if not rule:
            stats["signs no_rule"] += 1
            continue
        position = sign_position(sg)
        if not position:
            stats["signs no_coord"] += 1
            continue
        px, py = position
        key = face_key(px, py, sg.get("on_street"), sg.get("borough"),
                       sg.get("side_of_street"), stats, "signs", sg.get("_piece"))
        if not key:
            continue
        f = faces[key]
        f["n"] += 1
        f["names"][sg.get("on_street") or ""] += 1
        f["poles"].append(project_on_polyline(px, py, blocks[key[0]]["pts"])[1])
        if rule not in f["rule_keys"]:
            f["rule_keys"].add(rule)
            f["rules"].append(rule)
    print(f"Block faces with rules: {len(faces)}")

    # Snap every other curb sign (no standing, stopping or parking, loading
    # zones, Authorized Vehicles Only, time limits…), keeping where along the
    # block each one stands, to judge how much of the block a rule covers.
    # Anytime zones also tell how much of the rest of the block a rule covers.
    for sg in standing_raw:
        desc = sg.get("sign_description") or ""
        parsed = parse_curb_sign(desc)
        if not parsed:
            stats["standing unread"] += 1
            continue
        position = sign_position(sg)
        if not position:
            stats["standing no_coord"] += 1
            continue
        px, py = position
        key = face_key(px, py, sg.get("on_street"), sg.get("borough"),
                       sg.get("side_of_street"), stats, "standing", sg.get("_piece"))
        if not key:
            continue
        pts = blocks[key[0]]["pts"]
        _, along, _, _ = project_on_polyline(px, py, pts)
        reach = sign_reach(desc, sg.get("arrow_direction"), pts, along)
        kind, windows, _, extras = parsed
        if windows == ANYTIME and kind not in ("limit", "notice") and "season" not in extras:
            faces[key]["anytime"].append((along, reach))
        faces[key]["poles"].append(along)
        rule = json.dumps(parsed, separators=(",", ":"))
        faces[key]["standing"][rule].append((along, reach))

    # Snap metered curbs. One ParkNYC face can span several blocks, so sample
    # points along it; each block face that collects enough samples gets the
    # meter. Where two meters land on one face (a block split between zones),
    # the one covering more of it wins.
    for row in meters_raw:
        meter = parse_meter(row)
        lines = (row.get("the_geom") or {}).get("coordinates") or []
        pts = [to_xy(lat, lon) for line in lines for lon, lat in line]
        if not meter or len(pts) < 2:
            stats["meters unusable"] += 1
            continue
        length = polyline_length(pts)
        n = max(1, round(length / METER_SAMPLE_M))
        hits = Counter()
        for i in range(n):
            (px, py), _ = point_and_bearing_at(pts, (i + 0.5) * length / n)
            key = face_key(px, py, row.get("on_street"), row.get("borough"),
                           row.get("side_of_st"), Counter(), "meters")
            if key:
                hits[key] += 1
        # Ignore strays near the ends that fall on the next block.
        keys = [k for k, c in hits.items() if c >= min(2, n) or c == max(hits.values())]
        stats["meters snapped" if keys else "meters unmatched"] += 1
        stats["meter faces"] += len(keys)
        for key in keys:
            f = faces[key]
            covered = hits[key] * length / n
            if f["meter"] is not None:
                stats["meters sharing_a_face"] += 1
            if covered > f["meter_len"]:
                f["meter"], f["meter_len"] = meter, covered

    for k, v in sorted(stats.items()):
        print(f"  {k}: {v}")
    print(f"Block faces with rules or meters: "
          f"{sum(1 for f in faces.values() if f['rules'] or f['meter'] is not None or f['standing'])}")

    # Build geometry per face.
    out = []
    for (bid, side), f in faces.items():
        if not f["rules"] and f["meter"] is None and not f["standing"]:
            continue
        s = blocks[bid]
        pts = s["pts"]
        sign = 1 if side == "L" else -1
        curb_offset = max(2.0, s["width_m"] / 2 - PARKING_LANE_M / 2)
        curb = offset_polyline(pts, sign * curb_offset)

        def trim_at(end_pt):
            others = node_segs.get(node_key(end_pt), set()) - s["members"]
            if not others:
                return 0.0, ""
            widths = [segs[o]["width_m"] for o in others]
            # The widest cross street names the corner; by name, then id, between equals.
            cross = sorted({o for o in others
                            if segs[o]["name"] and segs[o]["name"] != s["name"]
                            and not segs[o]["name"].startswith("UNNAMED")},
                           key=lambda o: (-segs[o]["width_m"], segs[o]["name"], o))
            name = display_name(segs[cross[0]]["name"], segs[cross[0]]["label"]) if cross else ""
            return max(widths) / 2 + CORNER_CLEARANCE_M, name

        trim_a, from_name = trim_at(pts[0])
        trim_b, to_name = trim_at(pts[-1])
        total = polyline_length(curb)
        # Never trim away more than 70% of a short block.
        scale = min(1.0, 0.7 * total / max(trim_a + trim_b, 1e-6))
        curb_t = trim_polyline(curb, trim_a * scale, trim_b * scale)
        if not curb_t:
            continue
        length = polyline_length(curb_t)
        (mx, my), bearing = point_and_bearing_at(curb_t, length / 2)
        mlat, mlon = to_latlon(mx, my)

        # Outward (sidewalk-facing) normal at the midpoint → compass side letter.
        br = math.radians(bearing)
        tx, ty = math.sin(br), math.cos(br)
        nx, ny = (-ty * sign, tx * sign)
        compass = compass_side(nx, ny)

        # Rules sorted by first weekday for stable display.
        rules = sorted(f["rules"], key=lambda r: (_DAY_ORDER[r[0].split(",")[0]], r[1]))
        geom = [[round(la, 6), round(lo, 6)] for la, lo in (to_latlon(x, y) for x, y in curb_t)]
        rs = restrictions(f["standing"], f["anytime"], f["poles"], polyline_length(pts),
                          lambda along: curb_fraction(along, polyline_length(pts), total,
                                                      trim_a * scale, trim_b * scale),
                          metered=f["meter"] is not None)
        # A block with only short anytime zones, or notices, isn't shown.
        if not rules and f["meter"] is None and all(
                r[0] == "notice" or (r[3] and r[1] == ANYTIME) for r in rs):
            continue

        out.append({
            "id": f"{bid}{side}",
            "street": display_name(s["name"], s["label"]),
            "from": from_name,
            "to": to_name,
            "side": compass,
            "lat": round(mlat, 6),
            "lon": round(mlon, 6),
            "bearing": round(bearing, 2),
            "half_len": round(length / 2, 1),
            "rules": [list(r) for r in rules],
            "meter": f["meter"],
            "restrictions": rs,
            "geom": geom,
        })
    print(f"Block faces written: {len(out)}")
    return out


_COMPASS = {"EAST": (1, 0), "WEST": (-1, 0), "NORTH": (0, 1), "SOUTH": (0, -1)}


def sign_reach(desc, arrow_direction, pts, along):
    """Which way along the block a sign's rule runs from it: +1 toward the
    block's end, -1 toward its start, 0 both ways, None when it can't be told.

    Every single arrow reads "-->" in the description; the way it points is
    the compass `arrow_direction`, matched against the street's direction at
    the sign. A double arrow, or none, runs both ways.
    """
    u = re.sub(r"\([^)]*\)", " ", desc.upper())
    if re.search(r"<-+>", u) or not re.search(r"-->|<--|SINGLE ARROW|\(ARROW\)", desc.upper()):
        return 0
    cx, cy = _COMPASS.get((arrow_direction or "").upper(), (0, 0))
    _, bearing = point_and_bearing_at(pts, along)
    dot = math.sin(math.radians(bearing)) * cx + math.cos(math.radians(bearing)) * cy
    return 1 if dot > 0.3 else -1 if dot < -0.3 else None


def sign_coverage(signs, block_len, zones=()):
    """[(start, end), ...] along the block that a rule's signs cover, or None
    when a sign's direction is unknown. Each runs from the sign the way its
    arrow points, to the rule's next sign or the end of the block, and no
    further than the next no-standing-anytime zone (`zones`: [(start, end),
    ...]): a rule that carries on past one is signed again on its far side.
    Ocean Av by Prospect Park has one "No Standing 10AM-10PM All Days" sign,
    pointing at 110 feet of curb that end at a hydrant's zone; read to the end
    of the block, it closed a third of a mile to parking."""
    if any(reach is None for _, reach in signs):
        return None
    signs = sorted(signs)
    spans = []
    for i, (at, reach) in enumerate(signs):
        if reach >= 0:
            end = next((p for p, _ in signs[i + 1:] if p > at + 1), block_len)
            spans.append((at, min([end] + [za for za, _ in zones if at + 1 < za < end])))
        if reach <= 0:
            start = max((p for p, _ in signs[:i] if p < at - 1), default=0.0)
            spans.append((max([start] + [zb for _, zb in zones if start < zb < at - 1]), at))
    merged = []
    for a, b in sorted(spans):
        if merged and a <= merged[-1][1] + 1:
            merged[-1][1] = max(merged[-1][1], b)
        else:
            merged.append([a, b])
    return merged


def _union_length(spans):
    total, end = 0.0, None
    for a, b in sorted(spans):
        if end is None or a > end:
            total += b - a
            end = b
        elif b > end:
            total += b - end
            end = b
    return total


def curb_fraction(along, block_len, curb_len, trim_a, trim_b):
    """Where a point `along` the centerline falls on the drawn curb, 0…1."""
    at = along * curb_len / max(block_len, 1e-6) - trim_a
    return min(1.0, max(0.0, at / max(curb_len - trim_a - trim_b, 1e-6)))


def zone_coverage(signs, poles, block_len):
    """[(start, end), ...] along the block that an anytime zone's signs cover,
    or None when a sign's direction is unknown. Each runs from the sign the way
    its arrow points to the next sign of any kind (a zone by a corner, hydrant
    or bus stop ends where the next rule's sign stands) or the end of the
    block. A double-arrow sign alone on the block doesn't say how far it
    reaches, so it's left out."""
    if any(reach is None for _, reach in signs):
        return None
    spans = []
    for at, reach in signs:
        after = min((p for p in poles if p > at + 1), default=None)
        before = max((p for p in poles if p < at - 1), default=None)
        if reach == 0 and after is None and before is None:
            continue
        if reach >= 0:
            spans.append((at, block_len if after is None else after))
        if reach <= 0:
            spans.append((0.0 if before is None else before, at))
    merged = []
    for a, b in sorted(spans):
        if merged and a <= merged[-1][1] + 1:
            merged[-1][1] = max(merged[-1][1], b)
        else:
            merged.append([a, b])
    return merged


def restrictions(standing, anytime, poles, block_len, to_curb, metered=False):
    """[[kind, windows, school days?, part of block?, stretches?, extras?], ...]
    for a face (see `parse_curb_sign`; stretches is [] when extras follow).

    A rule covers the block when its signs reach across most of it, as their
    arrows say, counting curb that's no standing anytime (`anytime` signs: bus
    stops, hydrant and corner zones) as covered already. Where a sign's
    direction isn't known, a rule posted only once on a longer block is taken
    as a short zone (by a school entrance, say). An anytime zone reaches only
    to the next sign (`poles`: where every sign on the face stands). A short
    zone's stretches are [start, end] fractions of the drawn curb, when
    they're known. Time limits on a metered curb are the meter's to set, so
    they're left out.
    """
    always = sign_coverage(anytime, block_len) or []
    zones = zone_coverage(anytime, poles, block_len) or []
    out = []
    for rule, signs in sorted(standing.items()):
        kind, windows, school, extras = json.loads(rule)
        if kind == "limit" and metered:
            continue
        if windows == ANYTIME and kind not in ("limit", "notice"):
            # A whole block of it is signed more than once, unless it's short.
            spans = zone_coverage(signs, poles, block_len)
            partial = (spans is None or _union_length(spans) < WHOLE_BLOCK_SHARE * block_len
                       or len({round(at) for at, _ in signs}) < 2 and block_len > PARTIAL_BLOCK_M)
        else:
            spans = sign_coverage(signs, block_len, zones)
            if block_len <= PARTIAL_BLOCK_M:
                partial = False
            elif spans is None:
                partial = len(signs) == 1
            else:
                partial = _union_length(spans + always) < WHOLE_BLOCK_SHARE * block_len
        entry = [kind, windows, int(school), int(partial)]
        stretches = []
        if partial and spans:
            stretches = [[round(to_curb(a), 3), round(to_curb(b), 3)] for a, b in spans]
            stretches = [st for st in stretches if st[1] - st[0] >= 0.02]
        if stretches or extras:
            entry.append(stretches)
        if extras:
            entry.append(extras)
        out.append(entry)
    return out


def write_db(faces, path, updated):
    tmp = path + ".tmp"
    if os.path.exists(tmp):
        os.remove(tmp)
    conn = sqlite3.connect(tmp)
    c = conn.cursor()
    c.executescript("""
        CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
        CREATE TABLE segments (
            id TEXT PRIMARY KEY,
            street TEXT, from_st TEXT, to_st TEXT, side TEXT,
            lat REAL NOT NULL, lon REAL NOT NULL,
            bearing REAL,
            half_len REAL NOT NULL,
            rules TEXT NOT NULL,
            geom TEXT,
            meter_zone TEXT,
            meter_profile INTEGER,
            restrictions TEXT
        );
        CREATE INDEX idx_bbox ON segments(lat, lon);
        -- Meter hours, limits and rates, shared by every curb that has them
        -- (a few hundred distinct profiles across ~12k metered curbs).
        CREATE TABLE meter_profiles (id INTEGER PRIMARY KEY, spec TEXT NOT NULL);
    """)
    generated_at = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    c.execute("INSERT INTO meta VALUES ('generated_at', ?)", (generated_at,))
    c.execute("INSERT INTO meta VALUES ('schema', '4')")
    for key, value in updated.items():
        c.execute("INSERT INTO meta VALUES (?, ?)", (key, value))
    profiles = {}
    for f in faces:
        zone = profile = None
        if f["meter"]:
            spec = dict(f["meter"])
            zone = spec.pop("zone")
            key = json.dumps(spec, separators=(",", ":"), sort_keys=True)
            profile = profiles.setdefault(key, len(profiles))
        c.execute("INSERT OR REPLACE INTO segments VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)", (
            f["id"], f["street"], f["from"], f["to"], f["side"],
            f["lat"], f["lon"], f["bearing"], f["half_len"],
            json.dumps(f["rules"], separators=(",", ":")),
            # "lat,lon;lat,lon;…" — compact and trivial to parse in Swift.
            ";".join(f"{la},{lo}" for la, lo in f["geom"]),
            zone, profile,
            json.dumps(f["restrictions"], separators=(",", ":")) if f["restrictions"] else None,
        ))
    c.executemany("INSERT INTO meter_profiles VALUES (?, ?)",
                  [(i, spec) for spec, i in profiles.items()])
    conn.commit()
    c.execute("VACUUM")
    conn.close()
    os.replace(tmp, path)
    print(f"Wrote {path} ({os.path.getsize(path) / 1_048_576:.1f} MB)")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--cache", default=".data_cache")
    ap.add_argument("--out", default="NYCParking/NYCParking/segments.db")
    args = ap.parse_args()
    os.makedirs(args.cache, exist_ok=True)
    print("Fetching signs…")
    signs = fetch_signs(args.cache)
    print(f"  {len(signs)} signs")
    print("Fetching street centerline…")
    cscl = fetch_centerline(args.cache)
    print(f"  {len(cscl)} centerline segments")
    print("Fetching metered block faces…")
    meters = fetch_meters(args.cache)
    print("Fetching no-standing / no-stopping signs…")
    standing = fetch_standing_signs(args.cache)
    print(f"  {len(standing)} signs")
    print("Fetching truck loading zone signs…")
    loading = fetch_loading_signs(args.cache)
    print(f"  {len(loading)} signs")
    print("Fetching no-parking signs other than street cleaning…")
    no_parking = fetch_no_parking_signs(args.cache)
    print(f"  {len(no_parking)} signs")
    print("Fetching Authorized Vehicles Only, time limit and other curb signs…")
    other = fetch_other_signs(args.cache)
    print(f"  {len(other)} signs")
    # A few signs are in more than one ("TRUCK LOADING ONLY … OTHER TIMES NO STANDING").
    seen = {json.dumps(sg, sort_keys=True) for sg in standing}
    for sg in loading + no_parking + other:
        key = json.dumps(sg, sort_keys=True)
        if key not in seen:
            seen.add(key)
            standing.append(sg)
    print(f"  {len(meters)} metered block faces")
    updated = fetch_updated_dates(args.cache)
    print(f"  source dates: {updated}")
    faces = build(signs, cscl, meters, standing)
    write_db(faces, args.out, updated)


if __name__ == "__main__":
    sys.exit(main())
