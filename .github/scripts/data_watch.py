#!/usr/bin/env python3
"""Monthly check for new data behind the Fire statistics app (northcoastxy.com/webtools/fire_stats).

    python data_watch.py STATE_FILE

Asks each source, without downloading data, for its newest year or version:
  MTBS perimeters and the MTBS severity image service (newest fire year), Annual NLCD (next year's file),
  USFS tree canopy cover (newest year), the NIFC interagency perimeter history (newest year),
  WUMI on Dryad (version), FPA FOD (a newer edition), TerraClimate (next year's file) and RCMAP (newest year).
Compares with STATE_FILE (the last answers), writes the new answers there, and writes watch_issue.md
when something is new, saying which update_fires.R step to run. The workflow opens the issue; GitHub
emails it to you.

Standard library only. A source that doesn't answer is skipped and keeps its last value, so a site
being down never raises a false alarm.
"""
import datetime as dt
import json
import re
import sys
import urllib.parse
import urllib.request
from pathlib import Path

HEADERS = {"User-Agent": "northcoastxy-data-watch/1.1 (+https://northcoastxy.com)"}
MTBS_PERIMS = "https://apps.fs.usda.gov/arcx/rest/services/EDW/EDW_MTBS_01/MapServer/63/query"
SEV_SERVICE = "https://imagery.geoplatform.gov/iipp/rest/services/Fire_Aviation/USFS_EDW_MTBS_CONUS/ImageServer/query"
TCC_SERVICE = "https://imagery.geoplatform.gov/iipp/rest/services/Vegetation/USFS_EDW_NLCD_TCC_CONUS/ImageServer/query"
IAFPH = "https://services3.arcgis.com/T4QMspbfLg3qTGWY/arcgis/rest/services/InterAgencyFirePerimeterHistory_All_Years_View/FeatureServer/0/query"
NLCD_URL = "https://data.source.coop/kylebarron/usgs-landcover/annual-nlcd/c1/v1/cu/mosaic/Annual_NLCD_LndCov_{y}_CU_C1V1.tif"
WUMI_API = "https://datadryad.org/api/v2/datasets/doi%3A10.5061%2Fdryad.63xsj3vd4"
FOD_PAGE = "https://www.fs.usda.gov/rds/archive/catalog/RDS-2013-0009.{v}"
TERRACLIMATE = "http://thredds.northwestknowledge.net:8080/thredds/fileServer/TERRACLIMATE_ALL/data/TerraClimate_vpd_{y}.nc"
RCMAP_PAGE = "https://www.mrlc.gov/node/551"

# What to do for each kind of news (update_fires.R sets, in tools/fire/UPDATING.md).
TODO = {
    "mtbs": 'Download the new MTBS perimeters and mosaics to E:, then in R: `update_fires("mtbs")`.',
    "sev": "Raise `SEV_SERVICE_LAST_YEAR` in `apps/fire-stats/src/fires.ts` and `service_last` in `tools/fire/build_sev_pngs.R`.",
    "nlcd": 'In R: `update_fires("nlcd")` (download the new NLCD year to nlcd_dir first for the underlay and change maps).',
    "tcc": 'In R: `update_fires("canopy")`.',
    "year": 'In R: `update_fires("year")` (fire records, zones, the fuller fire set, aridity, trends).',
    "wumi": 'Download the new WUMI files from Dryad to tools/fire/Data/wumi, then in R: `update_fires("wumi")`.',
    "fod": "A new FPA FOD edition: download its geodatabase, point `fod_gdb` in paths.R at it, then in R: `update_fires(\"year\")`.",
    "rcmap": 'Download the new RCMAP annual herbaceous zip to rcmap_dir, then in R: `update_fires("rcmap")`.',
}


def fetch(url: str, params: dict | None = None, method: str = "GET", timeout: int = 90):
    if params:
        url = f"{url}?{urllib.parse.urlencode(params)}"
    req = urllib.request.Request(url, headers=HEADERS, method=method)
    return urllib.request.urlopen(req, timeout=timeout)


def get_json(url: str, params: dict | None = None) -> dict:
    with fetch(url, params) as r:
        j = json.loads(r.read())
    if isinstance(j, dict) and "error" in j:
        raise RuntimeError(j["error"].get("message", "service error"))
    return j


def as_year(v) -> int:
    """A year from a year number or a date in milliseconds since 1970."""
    v = float(v)
    if v > 3000:
        return dt.datetime.fromtimestamp(v / 1000, dt.timezone.utc).year
    return int(v)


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
                return as_year(v)
        except Exception as e:  # noqa: BLE001 - try the next name
            last = e
    raise RuntimeError(f"no year field answered ({last})")


def exists(url: str) -> bool:
    try:
        with fetch(url, method="HEAD", timeout=60) as r:
            return r.status == 200
    except Exception:  # noqa: BLE001 - not there (or not reachable): treat as not yet
        return False


def newest_by_probe(url: str, start: int) -> int:
    """Step a year at a time while next year's file exists."""
    y = start
    while y < dt.date.today().year and exists(url.format(y=y + 1)):
        y += 1
    return y


def wumi_version() -> str:
    j = get_json(WUMI_API)
    v = j.get("versionNumber") or j.get("version")
    when = j.get("lastModificationDate") or j.get("publicationDate") or ""
    title = j.get("title", "")
    m = re.search(r"WUMI(\d{4}[a-z]?)", title)
    return f"{m.group(1) if m else 'v' + str(v)} ({when[:10]})" if when or m else str(v)


def fod_edition(start: int) -> int:
    """The newest FPA FOD edition (RDS-2013-0009.N) whose catalog page names itself."""
    v = start
    while v < start + 5:
        try:
            with fetch(FOD_PAGE.format(v=v + 1), timeout=60) as r:
                page = r.read().decode("utf-8", "replace")
            if f"RDS-2013-0009.{v + 1}" not in page or "Spatial wildfire occurrence" not in page:
                break
            v += 1
        except Exception:  # noqa: BLE001
            break
    return v


def rcmap_latest() -> int:
    with fetch(RCMAP_PAGE) as r:
        page = r.read().decode("utf-8", "replace")
    ys = [int(b) for _, b in re.findall(r"\b(19[89]\d|20[0-4]\d)\s*[-–]\s*(20[0-4]\d)\b", page)]
    if not ys:
        raise RuntimeError("no year ranges on the RCMAP page")
    return max(ys)


def main(state_file: str) -> None:
    path = Path(state_file)
    old = json.loads(path.read_text(encoding="utf-8")) if path.exists() else {}
    new = dict(old)
    news: list[tuple[str, str]] = []

    def check(key: str, label: str, fn, todo: str, default=None):
        try:
            v = fn()
        except Exception as e:  # noqa: BLE001 - keep the last value
            print(f"WARNING: {label} skipped: {e}")
            return
        print(f"{label}: {v}")
        was = old.get(key, default)
        if was is not None and v != was and (not isinstance(v, int) or v > was):
            news.append((f"- **{label}** now: **{v}** (was {was}).", todo))
        new[key] = v

    check("mtbsPerimYear", "MTBS perimeters, newest fire year", lambda: max_year(MTBS_PERIMS, ["YEAR", "Year", "FIRE_YEAR"]), "mtbs")
    check("sevServiceYear", "MTBS severity image service, newest year", lambda: max_year(SEV_SERVICE, ["year", "Year", "YEAR"]), "sev")
    check("nlcdLatest", "Annual NLCD, newest year", lambda: newest_by_probe(NLCD_URL, old.get("nlcdLatest", 2024)), "nlcd", 2024)
    check("tccLatest", "USFS tree canopy cover service, newest year", lambda: max_year(TCC_SERVICE, ["beginyear", "BeginYear", "year"]), "tcc")
    check("iafphYear", "NIFC interagency perimeter history, newest year", lambda: max_year(IAFPH, ["FIRE_YEAR_INT", "FIRE_YEAR"]), "year")
    check("wumiVersion", "WUMI on Dryad", wumi_version, "wumi")
    check("fodEdition", "FPA FOD edition (RDS-2013-0009.N)", lambda: fod_edition(old.get("fodEdition", 6)), "fod", 6)
    check("terraclimateLatest", "TerraClimate, newest year", lambda: newest_by_probe(TERRACLIMATE, old.get("terraclimateLatest", 2025)), "year", 2025)
    check("rcmapLatest", "RCMAP time series, newest year", rcmap_latest, "rcmap")

    new["checked"] = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(new, indent=1) + "\n", encoding="utf-8")

    if news:
        todos = []
        for _, t in news:
            if TODO[t] not in todos:
                todos.append(TODO[t])
        body = (
            "New data for the Fire statistics app:\n\n" + "\n".join(n for n, _ in news)
            + "\n\n**What to do** (in C:\\dev\\erc-tools; see tools/fire/UPDATING.md):\n\n"
            + "\n".join(f"- {t}" for t in todos)
            + "\n\nThen `.\\deploy-all.ps1 fire_stats` and commit the data files `update_fires()` lists.\n"
        )
        Path("watch_issue.md").write_text(body, encoding="utf-8")
        print("New data found: watch_issue.md written.")
    else:
        print("Nothing new.")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: data_watch.py STATE_FILE")
    main(sys.argv[1])
