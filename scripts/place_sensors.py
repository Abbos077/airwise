#!/usr/bin/env python3
"""Choose where to put N air-quality sensors with Google OR-Tools (CP-SAT).

Run from the repository root (needs: pip install ortools):

    python scripts/place_sensors.py

Maximum coverage problem:
  * Demand points are the populated places in places.json (GeoNames).
  * Each place is weighted by its population times its district's risk:
    risk = 1 + mean PM2.5 / 35 + flood (0.5 if the river reached its 90th
    percentile in the data window, 1 if it reached the 95th).
  * A place is covered when a sensor is within RADIUS_KM of it.
  * Choose exactly N sensor sites (from the same places) to maximise the
    risk-weighted population covered.
A second plan adds a fairness rule: every state gets at least one sensor.
Both are compared with the naive plan of putting sensors in the N biggest towns.

Writes sensors.json, which the admin "Sensor planning" page reads.
"""
import json
import math
import time

from ortools.sat.python import cp_model

RADIUS_KM = 25
SIZES = [5, 10, 15, 20, 25, 30, 40, 50]
TIME_LIMIT_S = 20


def km(a, b):
    la1, lo1, la2, lo2 = map(math.radians, (a[0], a[1], b[0], b[1]))
    h = math.sin((la2 - la1) / 2) ** 2 + math.cos(la1) * math.cos(la2) * math.sin((lo2 - lo1) / 2) ** 2
    return 2 * 6371 * math.asin(math.sqrt(h))


def district_risk(d):
    pm = [v for v in d["pm"] if v is not None]
    pm_mean = sum(pm) / len(pm) if pm else 0
    rv, q = d["river"], [v for v in d["river"]["q"] if v is not None]
    peak = max(q) if q else 0
    flood = 1 if peak >= rv["p95"] else 0.5 if peak >= rv["p90"] else 0
    return 1 + pm_mean / 35 + flood, pm_mean, flood


def solve(n, places, weight, covers, fair_states=None):
    m = cp_model.CpModel()
    x = [m.NewBoolVar(f"site{i}") for i in range(len(places))]
    y = [m.NewBoolVar(f"cov{j}") for j in range(len(places))]
    m.Add(sum(x) == n)
    for j in range(len(places)):
        m.AddBoolOr([x[i] for i in covers[j]]).OnlyEnforceIf(y[j])
    if fair_states:
        for st, idx in fair_states.items():
            m.Add(sum(x[i] for i in idx) >= 1)
    m.Maximize(sum(weight[j] * y[j] for j in range(len(places))))
    s = cp_model.CpSolver()
    s.parameters.max_time_in_seconds = TIME_LIMIT_S
    s.parameters.num_workers = 8
    status = s.Solve(m)
    if status not in (cp_model.OPTIMAL, cp_model.FEASIBLE):
        return None
    chosen = [i for i in range(len(places)) if s.Value(x[i])]
    return chosen, status == cp_model.OPTIMAL, s.ObjectiveValue(), s.BestObjectiveBound()


def main():
    ds = json.load(open("districts.json"))["districts"]
    raw = json.load(open("places.json"))["places"]
    places = [p for p in raw if p[4]]  # name, lat, lng, district index, population
    risk = [district_risk(d) for d in ds]
    # integer weights keep CP-SAT exact
    weight = [round(p[4] * risk[p[3]][0]) for p in places]
    pts = [(p[1], p[2]) for p in places]
    covers = [[i for i in range(len(places)) if km(pts[i], pts[j]) <= RADIUS_KM] for j in range(len(places))]
    states = {}
    for i, p in enumerate(places):
        states.setdefault(ds[p[3]]["state"], []).append(i)
    total_people, total_weight = sum(p[4] for p in places), sum(weight)

    def score(chosen):
        on = set(chosen)
        cov = [j for j in range(len(places)) if any(i in on for i in covers[j])]
        return sum(places[j][4] for j in cov), sum(weight[j] for j in cov)

    def sites(chosen):
        # each covered place counts once, for its nearest sensor
        people = dict.fromkeys(chosen, 0)
        for j in range(len(places)):
            near = [i for i in covers[j] if i in people]
            if near:
                people[min(near, key=lambda i: km(pts[i], pts[j]))] += places[j][4]
        out = []
        for i in chosen:
            p, d = places[i], ds[places[i][3]]
            out.append({"name": p[0], "lat": p[1], "lng": p[2], "district": d["id"], "state": d["state"], "people": people[i]})
        return sorted(out, key=lambda s: -s["people"])

    biggest = sorted(range(len(places)), key=lambda i: -places[i][4])
    plans = []
    for n in SIZES:
        for fair in (False, True):
            if fair and n < len(states):
                continue
            t0 = time.time()
            r = solve(n, places, weight, covers, states if fair else None)
            if not r:
                print(f"N={n} fair={fair}: no solution")
                continue
            chosen, optimal, obj, bound = r
            people, wsum = score(chosen)
            naive_people, naive_w = score(biggest[:n])
            plans.append({
                "n": n, "fair": fair, "optimal": optimal,
                "gap": round(1 - obj / bound, 4) if bound else 0,
                "seconds": round(time.time() - t0, 2),
                "people": people, "weighted": wsum,
                "naive": {"people": naive_people, "weighted": naive_w},
                "sites": sites(chosen),
            })
            print(f"N={n:>2} fair={fair!s:5} {'optimal' if optimal else 'feasible'} "
                  f"people {people / total_people:6.1%} (naive {naive_people / total_people:6.1%}) "
                  f"risk-weighted {wsum / total_weight:6.1%} (naive {naive_w / total_weight:6.1%})  {time.time() - t0:.1f}s")

    out = {
        "generatedAt": int(time.time()),
        "method": "OR-Tools CP-SAT maximum coverage",
        "radiusKm": RADIUS_KM,
        "states": len(states),
        "demand": {"places": len(places), "people": total_people, "weighted": total_weight},
        "districtRisk": {d["id"]: {"risk": round(r[0], 3), "pm": round(r[1], 1), "flood": r[2]} for d, r in zip(ds, risk)},
        "plans": plans,
    }
    json.dump(out, open("sensors.json", "w"), separators=(",", ":"), ensure_ascii=False)
    print(f"sensors.json: {len(plans)} plans")


if __name__ == "__main__":
    main()
