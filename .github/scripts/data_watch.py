#!/usr/bin/env python3
"""Monthly check for new data behind the Fire statistics app (northcoastxy.com/webtools/fire_stats).

    python data_watch.py STATE_FILE

Asks, without downloading anything:
  - the MTBS perimeter service for its newest fire year;
  - the MTBS severity image service for its newest year;
  - Annual NLCD (source.coop) whether next year's land cover file exists.
Compares with STATE_FILE (the last answers), writes the new answers there, and prints a GitHub issue
body to watch_issue.md when something is new. The workflow opens the issue; GitHub emails it.

Standard library only. A source that doesn't answer is skipped and keeps its last value.
"""
import datetime as dt
import json
import sys
import urllib.parse
import urllib.request
from pathlib import Path

HEADERS = {"User-Agent": "northcoastxy-data-watch/1.0 (+https://northcoastxy.com)"}
MTBS_PERIMS = "https://apps.fs.usda.gov/arcx/rest/services/EDW/EDW_MTBS_01/MapServer/63/query"
SEV_SERVICE = "https://imagery.geoplatform.gov/iipp/rest/services/Fire_Aviation/USFS_EDW_MTBS_CONUS/ImageServer/query"
NLCD_URL = "https://data.source.coop/kylebarron/usgs-landcover/annual-nlcd/c1/v1/cu/mosaic/Annual_NLCD_LndCov_{y}_CU_C1V1.tif"


def get_json(url: str, params: dict) -> dict:
    req = urllib.request.Request(f"{url}?{urllib.parse.urlencode(params)}", headers=HEADERS)
    with urllib.request.urlopen(req, timeout=90) as r:
        j = json.loads(r.read())
    if "error" in j:
        raise RuntimeError(j["error"].get("message", "service error"))
    return j


def max_year(url: str, field_names: list) -> int:
    """The largest year a service holds, trying each field name until one works."""
    last = None
    for f in field_names:
        try:
            j = get_json(url, {
                "where": "1=1",
                "outStatistics": json.dumps([{"statisticType": "max", "onStatisticField": f, "outStatisticFieldName": "mx"}]),
                "f": "json",
            })
            feats = j.get("features") or []
            v = feats[0]["attributes"].get("mx") if feats else None
            if v is not None:
                return int(v)
        except Exception as e:  # noqa: BLE001 - try the next name
            last = e
    raise RuntimeError(f"no year field answered ({last})")


def exists(url: str) -> bool:
    req = urllib.request.Request(url, headers=HEADERS, method="HEAD")
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status == 200
    except Exception:  # noqa: BLE001 - not there (or not reachable): treat as not yet
        return False


def main(state_file: str) -> None:
    path = Path(state_file)
    old = json.loads(path.read_text(encoding="utf-8")) if path.exists() else {}
    new = dict(old)
    news = []

    checks = {
        "mtbsPerimYear": ("MTBS perimeters", lambda: max_year(MTBS_PERIMS, ["YEAR", "Year", "FIRE_YEAR"])),
        "sevServiceYear": ("MTBS severity image service", lambda: max_year(SEV_SERVICE, ["year", "Year", "YEAR"])),
    }
    for key, (label, fn) in checks.items():
        try:
            v = fn()
            print(f"{label}: newest year {v}")
            if old.get(key) is not None and v > old[key]:
                news.append(f"- **{label}** now has **{v}** (was {old[key]}).")
            new[key] = v
        except Exception as e:  # noqa: BLE001 - keep the last value
            print(f"WARNING: {label} skipped: {e}")

    # Annual NLCD: is the next year there yet?
    nl = old.get("nlcdLatest", 2024)
    while exists(NLCD_URL.format(y=nl + 1)) and nl < dt.date.today().year:
        nl += 1
    print(f"Annual NLCD: newest year {nl}")
    if nl > old.get("nlcdLatest", 2024):
        news.append(f"- **Annual NLCD** now has **{nl}** (was {old.get('nlcdLatest', 2024)}).")
    new["nlcdLatest"] = nl

    new["checked"] = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(new, indent=1) + "\n", encoding="utf-8")

    if news:
        body = "New data for the Fire statistics app:\n\n" + "\n".join(news) + (
            "\n\nTo refresh, in C:\\dev\\erc-tools with E: connected, run in R:\n"
            "`build_mtbs.R`, `build_perims.R`, `build_sev_pngs.R`, `build_nlcd_change.R`, `build_reburn.R`, "
            "then `npm run map -w apps/fire-stats` and `.\\deploy-all.ps1 fire_stats`.\n\n"
            "If the severity service gained a year, raise `SEV_SERVICE_LAST_YEAR` in `apps/fire-stats/src/fires.ts` "
            "and `service_last` in `tools/fire/build_sev_pngs.R` (keeping its newest year on local images).\n"
        )
        Path("watch_issue.md").write_text(body, encoding="utf-8")
        print("New data found: watch_issue.md written.")
    else:
        print("Nothing new.")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: data_watch.py STATE_FILE")
    main(sys.argv[1])
