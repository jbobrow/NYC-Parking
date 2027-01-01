# NYC Parking

An iOS app that shows alternate-side parking restrictions on a live map, so you can find free street parking in New York City at a glance.

## What it does

NYC alternate-side parking rules are notoriously hard to remember — different days, different times, different sides of the street for every block. This app visualizes all of it on the map so you never have to guess.

**Color-coded markers** appear on every block face that has a no-parking restriction. Each color represents a day of the week. Zoom in to see the full schedule; zoom out to see the whole neighborhood as a dot-per-block overview.

**Mark your car** by tapping a block. The app tracks which block you parked on, shows the next date you need to move, and can set a reminder for 8 AM that morning.

**Holiday awareness** — the app knows NYC's alternate-side parking holiday calendar. If the next restriction day falls on a holiday, it automatically finds the next real enforcement day. On the major legal holidays, meters and the No Parking, No Standing and No Stopping signs that don't run seven days a week are off too, and a block's sheet and drive mode say which rule the holiday sets aside.

## Features

- **Live map overlay** — parking restriction markers on every block, updated from NYC Open Data
- **Zoom levels**
  - Far out: a run of day-colored dots on each block face
  - Mid: day-colored stripes down each curb, with day-name pills (Mon, Tue, Wed…) lying along the street
  - Close in: pills + restriction time (e.g. 8 AM–11 AM)
- **Fire hydrants** — zoomed in close, the countdown and day parking views show the 15 feet either side of each hydrant in red, with the other no-standing zones. They're for the eye only: the rule isn't counted in a block's countdown, its day parking or its sheet
- **Day parking** — for a stay of a few hours (now, or a time picked to plan a trip into the city; 2 hours to start, − / + to change), every block is colored by whether a car can stay the whole time: free (green), paid (meter blue), commercial-only (orange) or no parking (red). Anything that means moving — street cleaning, no standing or stopping, commercial hours, or a stay longer than the meter's limit ("2 HR MAX") — outranks the meter. Pills give the meter's rate and limit ("$2.50 · 2 HR"), or what's in the way and when; meters are off on Sundays and the holidays DOT suspends them
- **Pay with ParkNYC** — a metered block's sheet shows its limit, hours, rate and six-digit ParkNYC zone, and hands off to ParkNYC with the zone copied
- **Long-term parking** — recolors every block by how soon a car parked there now would have to move, or pay the meter: red 0–1 days, yellow 2–6, green 7+. Counts street cleaning, rush-hour / school / overnight no-standing and no-stopping rules, and meter hours, each skipping the holidays it's suspended on. Metered curbs are drawn in meter blue, with the countdown on their pills ("P · 1 DAY")
- **Curb verdict** — a block's sheet leads with what its rules mean right now, strictest first ("No standing until 7 PM", "Free until tomorrow 8:30 AM · then street cleaning")
- **"Park here" mode** — tap any marker to record where you left your car; drag it along the block to the exact spot
- **Next move date** — banner shows the next day you need to move, skipping holidays
- **Reminders** — notifications the evening before, an hour before and ten minutes before the next cleaning, no-standing rule or meter start
- **Double-parking** — from half an hour before street cleaning on your car's block until it ends, the app offers an alarm to repark a set time before it ends (15 minutes to start; your choice is remembered): an alert when the app is open, a notice when cleaning starts, and a toggle on the car's sheet. On iOS 26 it's an AlarmKit alarm that rings through silent mode and Focus, counting down on the Lock Screen and in the Dynamic Island (the `NYCParkingWidgets` extension); earlier, a notification
- **What's New** — a page shown once to people who update, listing that version's highlights (`WhatsNew.releases`)
- **Driving mode** — a 3D view with the parking rules on each side of you, led by the map's view: days until the move, free / paid / no parking for the planned stay, or the cleaning days in their colors. On a holiday it names the day, and a card that's free because of it says so ("Holiday · No Parking is off")
- **Holiday calendar** — browse the full NYC ASP holiday list, a day to a row: both days of Passover, July 4 and the Monday it's observed
- **New York time, five boroughs** — rules, deadlines, reminders and holidays are worked out and shown in New York time, as posted on the signs, whatever the phone's time zone. Outside the area the data covers (`SegmentIndex.covers`), the map stays on NYC with a note, and drive mode says "NO DATA" rather than "no rules"

## Data

Parking restriction data comes from the [NYC Open Data alternate-side parking sign dataset](https://data.cityofnewyork.us/resource/nfid-uabd.json), and meters from [ParkNYC Block Faces](https://data.cityofnewyork.us/d/e7yp-wx55) (hours, limits, rates and zone per metered curb). The app ships with a pre-built SQLite database (`segments.db`), built offline by `scripts/build_segments.py`: each sign, and points along each metered curb, are snapped to their block on the [NYC street centerline](https://data.cityofnewyork.us/resource/inkn-q76z) and grouped by block face, giving every face a curb polyline trimmed back from the intersections. Meter hours shared by many curbs are stored once in a `meter_profiles` table. The dates NYC last updated each dataset are stored too, and shown in the app as "data as of".

About one sign order in fifteen has signs with no coordinates, or one point for all of them (18 signs over half a mile of Parkside Av, all at one corner), which used to leave their blocks bare. Every sign also gives its distance along its order, from `from_street` toward `to_street`, so those signs are placed by walking that far down the centerline instead. Where an order's other signs have coordinates, most have to agree with their distances first; where none do, the distances have to fit the stretch. Orders whose stretch can't be found (a cross street the centerline doesn't name, a loop signed from one street back to itself) stay as they were.

Meter holidays come from the same DOT holiday calendar as ASP holidays: each entry says whether meters are in effect. A holiday of two or three days is one entry in DOT's file, and counts on each of its days.

The app checks for holiday calendars on launch and when it comes back to the foreground (every 6 hours at most), so next year's calendar arrives once DOT publishes it, no app update needed. A weekly GitHub Action (`.github/workflows/holidays.yml`) keeps `docs/data/holidays.json` current from DOT too; if DOT ever moves its file, fixing `ICS_URL` in `scripts/build_web_data.py` (or editing that JSON by hand) fixes the app.

No-standing and no-stopping signs limited to set hours (rush hour, school days, overnight) are parsed and snapped the same way. "Anytime" signs, bus stops and fire zones mark a stretch of curb whose reach isn't in the data, so they're left to the posted signs. A rule signed only once on a longer block is flagged as covering part of it, shown on the block's sheet but not counted on the map. School days are read as Monday to Friday, since there's no school calendar to narrow them.

Hydrants come from [DEP's citywide hydrants](https://data.cityofnewyork.us/d/5bgh-vtsn), built by `scripts/build_hydrants.py` into `hydrants.bin`: just coordinates. After the block faces load, the app gives each hydrant to the curb of the nearest block face (within 6 m) and keeps 30 feet of it clear, so they don't hold up the launch.

## Architecture

| File | Role |
|---|---|
| `ParkingDataService` | Loads every block face from SQLite in the background into a `SegmentIndex` |
| `ParkingDatabase` | Read-only SQLite wrapper for the bundled `segments.db` |
| `ParkingSegment` | One block face: street, cross streets, bearing, rules, curb polyline; `SegmentIndex` grid for spatial queries |
| `ParkingMapView` | `MKMapView` wrapper: vector stripe/dot overlays, rotating pill annotations with overlap culling, tap hit-testing, draggable parked car |
| `Hydrants` | The bundled hydrants, each matched to its block's curb as a 30-foot zone |
| `ParkingLabel` | SwiftUI pill design, rendered once per unique label into a cached image |
| `MoveCountdown` | Days-until-move per block (holiday-aware) and the countdown color buckets |
| `CurbRules` | Day windows, no-standing / no-stopping rules, and the move-or-pay windows countdowns and reminders run on |
| `Meters` | Meter profiles, free/paid/commercial-only status at a moment, and the ParkNYC hand-off |
| `DayParking` | A planned stay, each block's free / paid / commercial / no-parking verdict for it, and the planner |
| `SignParser` | Parses raw NYC sign descriptions into structured `ParkingRule` objects |
| `ASPHolidayService` | The NYC ASP holiday calendar, this year and next: from DOT, else the website's copy (`docs/data/holidays.json`), else the last one saved, else estimated until DOT publishes |
| `NewYorkTime` | The New York calendar and formatters rules are worked out and shown in (shared with the widget extension) |

## Scripts

```bash
python3 scripts/build_segments.py
```

Downloads the sign and centerline datasets (cached in `.data_cache/`), snaps signs to block faces, and writes `NYCParking/NYCParking/segments.db`. Rebuild the app afterwards to bundle the new data.

```bash
python3 scripts/build_hydrants.py
```

Downloads the hydrant locations (cached the same way) and writes `NYCParking/NYCParking/hydrants.bin`.

```bash
swift scripts/draw_hydrant_symbol.swift --preview /tmp/hydrant.png
```

Draws the app's fire hydrant symbol (SF Symbols has none) into `Assets.xcassets/hydrant.symbolset`, as a template Xcode can blend across weights. `--preview` shows it beside Apple's symbols.

```bash
python3 scripts/build_web_data.py
```

Exports the same block faces to `docs/data/blocks.json` for the website's live map.

## Website

`docs/` is the GitHub Pages site at [nycparking.jonbobrow.com](https://nycparking.jonbobrow.com): a live, simplified version of the app's cleaning-days map (MapLibre GL on OpenFreeMap's dark style), plus the privacy and support pages. Preview it locally with:

```bash
python3 -m http.server 8765 --directory docs
```

## Requirements

- iOS 17+
- Xcode 15+
- Python 3 (standard library only, for the data script)
