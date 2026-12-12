#!/usr/bin/env python3
"""Weekly national fire totals for the Fire statistics app (northcoastxy.com/webtools/fire_stats).

    python fire_weekly.py OUT_DIR

Writes OUT_DIR/current.json (read by the app) and appends to OUT_DIR/nfn_history.json:
  - this year's fires and acres to date, and acres against the ten-year average for the same date,
    parsed from NIFC National Fire News;
  - this year's wildfire acres in WFIGS, cumulative by week of discovery, through the same date,
    nationally and for each state of origin (the shape of the year's line; the app scales it to the
    year's total).

Standard library only. Exits non-zero, writing nothing, when National Fire News cannot be read,
so a failed week shows as a failed run and the last good file stays in place.
"""
import datetime as dt
import html
import json
import re
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path

NFN_URL = "https://www.nifc.gov/fire-information/nfn"
WFIGS_YTD = (
    "https://services3.arcgis.com/T4QMspbfLg3qTGWY/arcgis/rest/services/"
    "WFIGS_Incident_Locations_YearToDate/FeatureServer/0/query"
)
HEADERS = {"User-Agent": "northcoastxy-fire-weekly/1.0 (+https://northcoastxy.com)"}
WEEKS = 53

YTD_ROW = re.compile(
    r"(20\d\d)\s*\(\s*(\d{1,2})/(\d{1,2})/(\d{2,4})\s*-\s*(\d{1,2})/(\d{1,2})/(\d{2,4})\s*\)"
    r"\s*\|?\s*Fires:\s*([\d,]+)\s*\|?\s*Acres:\s*([\d,]+)"
)
TEN_YEAR = re.compile(r"10-year average.{0,80}?Fires:\s*([\d,]+)\s*(%?)\s*\|?\s*Acres:\s*([\d,]+)\s*(%?)", re.S | re.I)


def get(url: str, tries: int = 3) -> bytes:
    for i in range(tries):
        try:
            with urllib.request.urlopen(urllib.request.Request(url, headers=HEADERS), timeout=60) as r:
                return r.read()
        except Exception:  # noqa: BLE001 - retried, then raised
            if i == tries - 1:
                raise
            time.sleep(5 * (i + 1))
    raise RuntimeError("unreachable")


def page_text(raw: bytes) -> str:
    s = raw.decode("utf-8", "replace")
    s = re.sub(r"(?is)<(script|style)\b.*?</\1>", " ", s)
    s = re.sub(r"<[^>]+>", " ", s)
    return re.sub(r"\s+", " ", html.unescape(s))


def num(s: str) -> int:
    return int(s.replace(",", ""))


def full_year(y: str) -> int:
    n = int(y)
    return n + 2000 if n < 100 else n


def parse_nfn(text: str) -> dict:
    """This year's row of the year-to-date table, and acres against the ten-year average."""
    rows = []
    for m in YTD_ROW.finditer(text):
        year = int(m.group(1))
        end = dt.date(full_year(m.group(7)), int(m.group(5)), int(m.group(6)))
        rows.append({"year": year, "asOf": end.isoformat(), "fires": num(m.group(8)), "acres": num(m.group(9))})
    if not rows:
        raise ValueError("no year-to-date row found in National Fire News")
    cur = max(rows, key=lambda r: (r["year"], r["asOf"]))
    if cur["acres"] <= 0:
        raise ValueError("year-to-date acres are zero")
    out = dict(cur)
    m = TEN_YEAR.search(text)
    if m:
        if m.group(4) == "%":
            out["acresVsTenYearSameDate"] = round(int(m.group(3)) / 100, 3)
        elif num(m.group(3)) > 0:
            out["acresVsTenYearSameDate"] = round(cur["acres"] / num(m.group(3)), 3)
    return out


def week_of(d: dt.date) -> int:
    return min(WEEKS - 1, (d.timetuple().tm_yday - 1) // 7)


def wfigs_week_cum(as_of: dt.date) -> tuple:
    """Wildfire acres by week of discovery, cumulative, Jan 1 through as_of: national, and by state of origin."""
    weekly = [0.0] * WEEKS
    by_state = {}
    offset = 0
    while True:
        q = urllib.parse.urlencode({
            "where": "IncidentTypeCategory = 'WF'",
            "outFields": "FireDiscoveryDateTime,IncidentSize,POOState",
            "returnGeometry": "false",
            "orderByFields": "OBJECTID",
            "resultOffset": offset,
            "resultRecordCount": 2000,
            "f": "json",
        })
        j = json.loads(get(f"{WFIGS_YTD}?{q}"))
        if "error" in j:
            raise RuntimeError(j["error"].get("message", "WFIGS query failed"))
        feats = j.get("features") or []
        for f in feats:
            a = f.get("attributes") or {}
            t, size = a.get("FireDiscoveryDateTime"), a.get("IncidentSize")
            if t is None or not size:
                continue
            d = dt.datetime.fromtimestamp(t / 1000, dt.timezone.utc).date()
            if d.year == as_of.year and d <= as_of:
                w = week_of(d)
                weekly[w] += float(size)
                m = re.match(r"^(?:US-)?([A-Z]{2})$", str(a.get("POOState") or "").strip().upper())
                if m:
                    by_state.setdefault(m.group(1), [0.0] * WEEKS)[w] += float(size)
        offset += len(feats)
        print(f"  WFIGS: {offset} incidents read", flush=True)
        if not feats or not j.get("exceededTransferLimit"):
            break
    end = week_of(as_of)

    def cumulate(series):
        out, total = [], 0.0
        for w in range(end + 1):
            total += series[w]
            out.append(round(total))
        return out

    return cumulate(weekly), {st: cumulate(v) for st, v in sorted(by_state.items())}


def main(out_dir: str) -> None:
    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    snap = parse_nfn(page_text(get(NFN_URL)))
    print(f"National Fire News: {snap['year']} through {snap['asOf']}: {snap['fires']:,} fires, {snap['acres']:,} acres", flush=True)

    cur_path = out / "current.json"
    if cur_path.exists():
        old = json.loads(cur_path.read_text(encoding="utf-8"))
        if old.get("asOf", "") > snap["asOf"]:
            print(f"Kept current.json: it already runs through {old['asOf']}.")
            return

    rec = {"year": snap["year"], "asOf": snap["asOf"], "fires": snap["fires"], "acres": snap["acres"]}
    if "acresVsTenYearSameDate" in snap:
        rec["acresVsTenYearSameDate"] = snap["acresVsTenYearSameDate"]
    rec["source"] = "NIFC National Fire News"
    try:
        rec["weekCum"], rec["stateWeekCum"] = wfigs_week_cum(dt.date.fromisoformat(snap["asOf"]))
    except Exception as e:  # noqa: BLE001 - the totals still stand without the line's shape
        print(f"WARNING: WFIGS weekly shape skipped: {e}", flush=True)
    rec["fetched"] = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    cur_path.write_text(json.dumps(rec, indent=1) + "\n", encoding="utf-8")

    hist_path = out / "nfn_history.json"
    hist = json.loads(hist_path.read_text(encoding="utf-8")) if hist_path.exists() else []
    if not any(h.get("asOf") == snap["asOf"] for h in hist):
        hist.append({k: snap[k] for k in ("year", "asOf", "fires", "acres", "acresVsTenYearSameDate") if k in snap})
        hist_path.write_text(json.dumps(hist, indent=1) + "\n", encoding="utf-8")
    print("Wrote current.json and nfn_history.json")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: fire_weekly.py OUT_DIR")
    main(sys.argv[1])
