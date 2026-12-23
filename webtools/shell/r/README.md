# Running a logic network model in R

For a model too big for the browser (the western US at 30 m, tens of millions of features), or data that can't go
online. You build and tune the model in a project, run it in R over a larger area (or another state), and bring the
result back as a new project with the same model, live.

Files here:
- `erc_model_package.R` - the runner: summarizes each metric to your units, scores the model, writes a model package.
- `erc_score.R` - the logic network's scoring in R (the runner sources it; keep the two side by side).

R packages: `install.packages(c("sf", "terra", "exactextractr", "jsonlite", "zip"))`

## 1. Prepare and export the model (logic network)
1. Open the model in its project and check it scores there.
2. Copy it if you want to keep the original; remove branches or switch links off that you don't want. A switched-off
   link is skipped in R and left out of the scores, as in the tool.
3. Check each link's source (Sheet, Data column):
   - catalog (web) data: nothing to do; R reads Cloud-Optimized GeoTIFFs, FlatGeobufs and ArcGIS layers itself, for
     your units only;
   - local files (NACC, Riverscape) and layers you uploaded: you need the larger area's copy;
   - links with Prepare steps or "score before summarizing": R does not do these; simplify the link, or compute the
     metric yourself and give it as a column on the units or a CSV of unit values.
4. Save the model and press **R** (beside Save model), or Export for R (.zip) in the menu. The zip holds the model
   and `metrics.csv`, one row per metric: how it was made, and for web data how to read it.

## 2. Gather the units and data
1. Units: any polygon file with an ID field (and a name field). For the West by HUC10: a Shell project over the 11
   states, add HUC10 watersheds from Data from the web, download the layer from its menu.
2. Local data: copy into one folder tree on a local drive (not a syncing folder). Keep names that match the sheet's
   `file` patterns, or name each file in `FILES`.
3. Web data R can't read (access `wcs`, `pmtiles`, `fgb_index`): add it in a Shell project over the area, download
   it from the layer's menu, name it in `FILES`.
4. Metrics made elsewhere: a column on the units named as the sheet's `column`, or a CSV (unit ID + that column) in
   `FILES`.

## 3. Run it
1. Put `erc_model_package.R` and `erc_score.R` in one folder.
2. Edit section 1 of `erc_model_package.R`: `MAIN_DRIVE`/`BASE`, `EXPORT` (the zip), `UNITS`, `UNIT_ID`,
   `UNIT_NAME`, `SEARCH_DIRS`, `FILES`, `RAMPS` ("model" keeps the model's ramps; "propose" sets them from the larger
   area's p10-p90), `TILES` (more tiles, less memory), `OUT_DIR`, `TITLE`, `AUTHOR`.
3. `source("erc_model_package.R")`. It prints where each metric comes from (units, file, cog, fgb, arcgis or
   missing). Missing files: run in RStudio it asks for each; otherwise it stops before any heavy work and says where
   to get them.
4. Each metric is saved as it finishes: a stopped run picks up where it left off. To redo one, delete its file in
   `OUT_DIR/steps/`.
5. Output: `run_log.txt`, `package/` and the package zip.

## 4. Bring it back
1. Copy the zip to a local folder (Downloads).
2. Drop it on the Shell's Open a project file card. The Shell checks it, re-scores the model and compares every node
   with R's scores, and shows a report.
3. Confirm the Sensitive columns and press Create the project. Set a grid now or later (only rasters need one).
4. Logic tool: Open models in project, then choose the units layer. Adjust ramps and weights, save scores, explore,
   export, as with any model.

## Notes
- Ramps: "model" scores the larger area against the original's ramps (comparable with it); "propose" spreads scores
  across the larger area (a score then means high for that area).
- Raster cells are weighted by how much of each lies in a unit (the browser counts cell centres); lengths and areas
  are planar in equal-area Albers (the browser's are on the sphere).
- Sensitive data (NACC, Riverscape, TNC FRCN): the package holds their values. Keep it on your machine.
- Memory: if R stalls, stop it, raise `TILES`, set `LINE_ASSIGN = "point"` for huge line networks, run again.
- Ramps by zone: when the model's ramps vary by zone (the export has `zone_ramps.csv`), set `ZONES` to a polygon file
  of the same zones over the larger area (EPA ecoregions carry Levels I-III; Level II is `NA_L2CODE`) and
  `ZONE_FIELD` to its code field; each unit takes the zone covering most of its area. Or give the units a
  `ZONE_FIELD` column and leave `ZONES` as NULL. With `RAMPS = "propose"`, each zone gets its own p10-p90 (zone
  ramps set by hand are kept; zones with fewer than `ZONE_MIN_UNITS` units keep the default). The package carries
  each unit's zone (`z_zone`), so the tool scores with the same zones.
