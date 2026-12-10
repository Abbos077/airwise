#!/usr/bin/env python3
"""Refresh data.json and districts.json from Open-Meteo.

Run from the repository root:

    python scripts/update_data.py

It only replaces the time series (air quality, weather, river discharge).
Everything else in the files stays as it is: city and district coordinates,
district boundaries, and the long-term river percentiles (p50 ... max) that
the flood score compares today's discharge against.

index.html fetches the same data live from Open-Meteo when the page loads;
these files are its fallback. The GitHub Action in
.github/workflows/update-data.yml runs this weekly so the fallback stays
recent. The request parameters here must stay in step with LIVE in index.html.

One-time setup (already done, kept for reference):

    python scripts/update_data.py --calibrate-districts

finds, for each district, the GloFAS river cell that its stored percentiles
were computed for, and saves it as river.lat / river.lng in districts.json.
"""
import json
import sys
import time
import urllib.parse
import urllib.request

AQ = "https://air-quality-api.open-meteo.com/v1/air-quality"
WX = "https://api.open-meteo.com/v1/forecast"
FLOOD = "https://flood-api.open-meteo.com/v1/flood"

# Must match CITIES in index.html (id, lat, lng).
CITIES = [
    ("kl", 3.139, 101.687), ("pj", 3.107, 101.607), ("sa", 3.073, 101.519),
    ("kg", 3.044, 101.445), ("pt", 2.926, 101.696), ("sb", 2.725, 101.938),
    ("ip", 4.597, 101.090), ("pg", 5.414, 100.329), ("jb", 1.492, 103.741),
    ("kb", 6.125, 102.238), ("kt", 5.329, 103.137), ("kn", 3.808, 103.326),
    ("kc", 1.553, 110.359),
]

# Hourly window for cities: 31 days of history (model training + trends)
# plus 4 days of CAMS forecast. Districts: 3 days back, 3 days ahead.
CITY_PAST, CITY_FUT = 31, 4
DIST_PAST, DIST_FUT = 3, 3
RIVER_CITY_PAST, RIVER_DIST_PAST, RIVER_FUT = 30, 3, 7
CHUNK = 50  # locations per request


def get(url, params, tries=6, wait429=65):
    q = urllib.parse.urlencode(params, safe=",")
    for i in range(tries):
        try:
            with urllib.request.urlopen(f"{url}?{q}", timeout=60) as r:
                j = json.load(r)
            return j if isinstance(j, list) else [j]
        except Exception as e:  # network error or HTTP 429/5xx
            if i == tries - 1:
                raise
            # 429 means the per-minute quota is used up; wait for it to reset.
            wait = wait429 if getattr(e, "code", None) == 429 else 5 * (i + 1)
            print(f"  retry {i + 1} in {wait}s after error: {e}", file=sys.stderr)
            time.sleep(wait)


def multi(url, pts, params, **kw):
    """Request many coordinates at once (Open-Meteo accepts comma lists)."""
    out = []
    for k in range(0, len(pts), CHUNK):
        part = pts[k:k + CHUNK]
        out += get(url, {
            "latitude": ",".join(str(p[0]) for p in part),
            "longitude": ",".join(str(p[1]) for p in part),
            **params,
        }, **kw)
    return out


def hourly(pts, past, fut):
    common = {"past_days": past, "forecast_days": fut,
              "timeformat": "unixtime", "timezone": "GMT"}
    aq = multi(AQ, pts, {**common, "hourly": "pm2_5,pm10,ozone,nitrogen_dioxide,carbon_monoxide,sulphur_dioxide"})
    wx = multi(WX, pts, {**common, "hourly": "temperature_2m,relative_humidity_2m,wind_speed_10m,precipitation",
                         "wind_speed_unit": "ms"})
    res = []
    for a, w in zip(aq, wx):
        a, w = a["hourly"], w["hourly"]
        # The two APIs normally return the same hours; keep only the overlap.
        n = min(len(a["time"]), len(w["time"]))
        if a["time"][:n] != w["time"][:n]:
            raise RuntimeError("air-quality and weather time axes differ")
        res.append({
            "time": a["time"][:n],
            "pm": a["pm2_5"][:n], "pm10": a["pm10"][:n], "o3": a["ozone"][:n],
            "no2": a["nitrogen_dioxide"][:n], "co": a["carbon_monoxide"][:n],
            "so2": a["sulphur_dioxide"][:n],
            "temp": w["temperature_2m"][:n], "hum": w["relative_humidity_2m"][:n],
            "wind": w["wind_speed_10m"][:n], "rain": w["precipitation"][:n],
        })
    return res


def river(pts, past):
    r = multi(FLOOD, pts, {"daily": "river_discharge", "past_days": past, "forecast_days": RIVER_FUT})
    return [(x["daily"]["time"], x["daily"]["river_discharge"]) for x in r]


def check(series, label, key="pm", min_ok=0.8):
    vals = series[key]
    good = sum(v is not None for v in vals)
    if not vals or good / len(vals) < min_ok:
        raise RuntimeError(f"{label}: only {good}/{len(vals)} {key} values, refusing to overwrite")


def update_cities(path="data.json"):
    data = json.load(open(path))
    pts = [(lat, lng) for _, lat, lng in CITIES]
    series = hourly(pts, CITY_PAST, CITY_FUT)
    rpts = [(data["cities"][cid]["river"]["lat"], data["cities"][cid]["river"]["lng"]) for cid, _, _ in CITIES]
    rivers = river(rpts, RIVER_CITY_PAST)
    for (cid, _, _), s, (dates, q) in zip(CITIES, series, rivers):
        check(s, cid)
        rv = data["cities"][cid]["river"]
        rv["dates"], rv["q"] = dates, q
        data["cities"][cid] = {**s, "river": rv}
    data["fetchedAt"] = int(time.time())
    json.dump(data, open(path, "w"), separators=(",", ":"), ensure_ascii=False)
    print(f"{path}: {len(CITIES)} cities, {len(series[0]['time'])} hours")


def update_districts(path="districts.json"):
    data = json.load(open(path))
    ds = data["districts"]
    s = hourly([(d["lat"], d["lng"]) for d in ds], DIST_PAST, DIST_FUT)
    for d, x in zip(ds, s):
        check(x, d["name"])
        d["t0"] = x["time"][0]
        for k in ("pm", "hum", "wind", "rain"):
            d[k] = x[k]
    # River flow only where the matching GloFAS cell is known (see
    # --calibrate-districts); others keep their stored values, because another
    # cell's flow compared with these percentiles would give a wrong flood score.
    rv = [d for d in ds if "lat" in d["river"]]
    for d, (dates, q) in zip(rv, river([(d["river"]["lat"], d["river"]["lng"]) for d in rv], RIVER_DIST_PAST) if rv else []):
        d["river"]["dates"], d["river"]["q"] = dates, q
    data["fetchedAt"] = int(time.time())
    json.dump(data, open(path, "w"), separators=(",", ":"), ensure_ascii=False)
    print(f"{path}: {len(ds)} districts, {len(s[0]['time'])} hours, river refreshed for {len(rv)}")


def calibrate_districts(path="districts.json"):
    """Find the river cell whose discharge matches what is stored for each district.

    Resumable: progress is saved after every request, and districts that
    already have river.lat / river.lng are skipped on the next run.
    """
    data = json.load(open(path))
    ds = data["districts"]
    todo = [d for d in ds if "lat" not in d["river"]]
    if not todo:
        print("all districts already calibrated")
        return
    start, end = ds[0]["river"]["dates"][0], ds[0]["river"]["dates"][2]

    def matches(d, q):
        want = d["river"]["q"][:3]
        return q and all(a is not None and b is not None and abs(a - b) <= max(0.02, 0.005 * b) for a, b in zip(q, want))

    prev = -1
    for radius in (0, 2, 4):  # grid steps of 0.05 deg (GloFAS cell size)
        # Only the rings not searched in the previous pass.
        offs = [(i * 0.05, j * 0.05) for i in range(-radius, radius + 1) for j in range(-radius, radius + 1)
                if max(abs(i), abs(j)) > prev]
        prev = radius
        left = [d for d in ds if "lat" not in d["river"]]
        if not left:
            break
        jobs = [(d, (round(d["lat"] + a, 3), round(d["lng"] + b, 3))) for d in left for a, b in offs]
        print(f"radius {radius}: {len(left)} districts, {len(jobs)} points", flush=True)
        for k in range(0, len(jobs), CHUNK):
            part = jobs[k:k + CHUNK]
            res = multi(FLOOD, [p for _, p in part], {"daily": "river_discharge", "start_date": start, "end_date": end},
                        tries=20, wait429=300)
            for (d, _), x in zip(part, res):
                if "lat" not in d["river"] and matches(d, x["daily"]["river_discharge"]):
                    d["river"]["lat"], d["river"]["lng"] = round(x["latitude"], 3), round(x["longitude"], 3)
            json.dump(data, open(path, "w"), separators=(",", ":"), ensure_ascii=False)
            done = sum("lat" in d["river"] for d in ds)
            print(f"  {min(k + CHUNK, len(jobs))}/{len(jobs)} points, {done}/{len(ds)} placed", flush=True)
    miss = [d["name"] for d in ds if "lat" not in d["river"]]
    print(f"calibrated {len(ds) - len(miss)}/{len(ds)}; unmatched: {miss}")


if __name__ == "__main__":
    if "--calibrate-districts" in sys.argv:
        calibrate_districts()
    else:
        update_cities()
        update_districts()
