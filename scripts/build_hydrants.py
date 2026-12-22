#!/usr/bin/env python3
"""
build_hydrants.py — Build NYCParking/NYCParking/hydrants.bin from NYC Open Data.

Every fire hydrant in the city. The app gives each to the curb of the nearest
block face and draws the 15 feet either side of it up close. Kept apart from
segments.db so the app can load it after the block faces, without parsing.

Format: consecutive pairs of little-endian Int32, latitude then longitude, in
millionths of a degree (about 10 cm). Sorted, so nearby hydrants compress well.

Source
------
  Hydrants:  https://data.cityofnewyork.us/resource/5bgh-vtsn  (DEP Citywide Hydrants)

Usage
-----
    python3 scripts/build_hydrants.py [--cache DIR] [--out PATH]

The raw download is cached in --cache (default: ./.data_cache); delete
hydrants.json there to force a fresh one. No third-party packages needed.
"""

import argparse
import os
import struct
import sys

from build_segments import fetch_paged

HYDRANTS_URL = "https://data.cityofnewyork.us/resource/5bgh-vtsn.json"

# Around the five boroughs: anything outside is a bad coordinate.
LAT_RANGE = (40.4, 41.0)
LON_RANGE = (-74.3, -73.6)


def points(rows):
    """Sorted, distinct (lat, lon) in millionths of a degree, and how many rows
    had no usable location."""
    out, bad = set(), 0
    for r in rows:
        try:
            lat, lon = float(r["latitude"]), float(r["longitude"])
        except (KeyError, TypeError, ValueError):
            bad += 1
            continue
        if not (LAT_RANGE[0] < lat < LAT_RANGE[1] and LON_RANGE[0] < lon < LON_RANGE[1]):
            bad += 1
            continue
        out.add((round(lat * 1e6), round(lon * 1e6)))
    return sorted(out), bad


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--cache", default=".data_cache")
    ap.add_argument("--out", default="NYCParking/NYCParking/hydrants.bin")
    args = ap.parse_args()
    os.makedirs(args.cache, exist_ok=True)
    print("Fetching hydrants…")
    rows = fetch_paged(HYDRANTS_URL, {"$select": "latitude,longitude"},
                       os.path.join(args.cache, "hydrants.json"))
    pts, bad = points(rows)
    print(f"  {len(rows)} rows, {len(pts)} distinct locations, {bad} without a usable one")
    tmp = args.out + ".tmp"
    with open(tmp, "wb") as f:
        for lat, lon in pts:
            f.write(struct.pack("<ii", lat, lon))
    os.replace(tmp, args.out)
    print(f"Wrote {args.out} ({os.path.getsize(args.out) / 1024:.0f} KB)")


if __name__ == "__main__":
    sys.exit(main())
