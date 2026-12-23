# erc_model_package.R - run a logic network model outside the browser and bring it back as a model package
# (r-runner-2026-12-23). Design: claude/DESIGN-model-package-import-2026-12-22.md.
#
# For a model too big for the browser (a westwide 30 m run, tens of millions of features) or data that can't go
# online. In the logic network: Export for R (the R button). That zip holds the model and a metrics sheet: one row per
# metric the model reads, saying how it was made there (source, field, summary, filter, weight, join, ramp).
# This script:
#   1. reads the export and your units (any polygon file with an ID field: HUC10s for the West, say);
#   2. finds each metric's data: a column already on the units; else a file you name (FILES below, or the sheet's
#      "file" column, a path or a name pattern searched for in SEARCH_DIRS); else, for catalog rows, the source read
#      straight from the web (Cloud-Optimized GeoTIFFs, FlatGeobufs, ArcGIS layers) for your units only.
#      Anything it can't find is listed before any heavy work, with where to get it; run interactively, it asks you
#      to pick each file;
#   3. summarizes each metric to the units as the logic network does (mean, area- or length-weighted mean, sum, max,
#      min, count, shares, totals; filters; weights; joins), one saved step per metric, so a stopped run picks up
#      where it left off;
#   4. scores the model with erc_score.R (the tool's own scoring, in R), ramps from the model or proposed from these
#      units' values;
#   5. writes a model package (.zip). Drop it on the Shell: it is checked, re-scored and compared, then opened as a
#      project.
#
# Differences from the browser, all small: raster cells are weighted by how much of each lies in a unit
# (exactextractr) where the browser counts cells by their centre; lengths and areas are planar in CRS_WORK
# (equal-area Albers) where the browser's are on the sphere. A metric whose sheet row has "prepare" steps or
# "score_first" is not computed here: give it as a column on the units, or a file of unit values (see FILES).
#
# Packages: sf, terra, exactextractr, jsonlite; zip if you have it (else Windows PowerShell zips the package).
# NACC, Riverscape and other Sensitive data: the package holds their values. Keep it on your machine.

# =====================================================================================================================
# 1. Settings
# =====================================================================================================================
MAIN_DRIVE <- "D:" # the drive the data are on; on another computer change only this
BASE <- file.path(MAIN_DRIVE, "BarrierRemoval")

# The Export for R zip (or the folder it unzips to)
EXPORT <- file.path(BASE, "barrier-removal-west-huc10_for_r.zip")
# The units: any polygon file ("path" or "path|layer"), with an ID field and, ideally, a name field
UNITS <- file.path(BASE, "huc10.geojson")
UNIT_ID <- "huc10"
UNIT_NAME <- "name"
OUT_DIR <- file.path(BASE, "runner_out")
# Where local files (the sheet's name patterns, e.g. NACC) are looked for, folders searched recursively
SEARCH_DIRS <- c(BASE)
# A file for any metric, by its column name; overrides the sheet. A .csv here is a table of unit values with the
# unit ID and the column (for metrics computed elsewhere, or rows with prepare steps).
FILES <- list(
  # gain_sum = file.path(BASE, "nacc44_barriers_dams_only_metrics_west.fgb")
)
# Ramps: "model" uses the model's (and proposes only where it has none); "propose" proposes every one from these units'
# values (p10 to p90, flipped for less is better; bands keep the model's)
RAMPS <- "model"
CRS_WORK <- 5070 # equal-area Albers: areas and lengths in m
TILES <- 4 # big vector sources are read in TILES x TILES tiles over the units (more tiles, less memory)
LINE_ASSIGN <- "clip" # lines: "clip" to units (as the browser), or "point" (whole line to the unit holding a point on it; faster)
ASK <- interactive() # ask for missing files with a file picker; FALSE: stop with the list
PACKAGE_ZIP <- file.path(OUT_DIR, "model_package.zip")
TITLE <- NULL # the package's title; NULL: the model's name and the units
AUTHOR <- ""
# Data layers in the package (package-layers-2026-12-23): display copies of each source the model read, for the Shell
# map and the viewer (overlays, filters): vectors with the fields the model reads (lines and polygons simplified by
# LAYER_SIMPLIFY_M), rasters resampled to LAYER_CELL m in CRS_WORK. FALSE for none.
PACKAGE_LAYERS <- TRUE
LAYER_SIMPLIFY_M <- 30
LAYER_CELL <- 270
# Ramps by zone (zone-ramps-2026-12-23), for a model whose ramps vary by zone (the export has zone_ramps.csv): each
# unit's zone. ZONES: a polygon file of the zones ("path" or "path|layer"), each unit taking the zone covering most
# of its area; NULL to read ZONE_FIELD from the units. EPA ecoregions carry Levels I-III (Level II is NA_L2CODE).
ZONES <- NULL
ZONE_FIELD <- "NA_L2CODE"
ZONE_NAME_FIELD <- "NA_L2NAME"
ZONE_MIN_UNITS <- 20 # RAMPS = "propose": a zone with fewer units keeps the default ramp

if (exists(".SETTINGS", inherits = FALSE)) for (k in names(.SETTINGS)) assign(k, .SETTINGS[[k]])

# =====================================================================================================================
# 2. Helpers
# =====================================================================================================================
suppressPackageStartupMessages({
  library(sf)
  library(terra)
  library(exactextractr)
})
sf_use_s2(FALSE)
# No datum-grid downloads mid-run: loading terra turns them on, and where the download fails (offline, a proxy) a
# reprojection can silently drop vertices. Lon/lat <-> Albers needs no grid.
invisible(sf_proj_network(FALSE))
here <- local({
  a <- commandArgs(FALSE)
  f <- sub("^--file=", "", a[grepl("^--file=", a)])
  of <- NULL
  for (fr in rev(sys.frames())) if (!is.null(fr$ofile)) { of <- fr$ofile; break }
  if (length(f)) dirname(normalizePath(f)) else if (!is.null(of)) dirname(normalizePath(of)) else getwd()
})
source(file.path(here, "erc_score.R"))
dir.create(file.path(OUT_DIR, "steps"), recursive = TRUE, showWarnings = FALSE)
log_lines <- character()
say <- function(...) {
  m <- paste0(...)
  message(m)
  log_lines <<- c(log_lines, m)
}
`%||%` <- function(a, b) if (is.null(a) || (length(a) == 1 && (is.na(a) || identical(a, "")))) b else a

# The tool's missing values: NA, blank, "NA", "N/A", "null", "NaN"
is_missing <- function(v) is.na(v) | (is.character(v) & grepl("^\\s*(|na|n/a|null|nan)\\s*$", v, ignore.case = TRUE))
as_num <- function(v) {
  out <- suppressWarnings(as.numeric(as.character(v)))
  out[is_missing(v)] <- NA_real_
  out
}

# ---- Filters, as the logic network reads them (buildColumns.ts parseWhere/passes) ----------------------------------
split_outside <- function(s, sep) {
  out <- character(); quoted <- FALSE; start <- 1; i <- 1; n <- nchar(s)
  while (i <= n) {
    ch <- substr(s, i, i)
    if (ch == "\"") {
      if (quoted && i < n && substr(s, i + 1, i + 1) == "\"") i <- i + 1 else quoted <- !quoted
      i <- i + 1
      next
    }
    if (!quoted) {
      m <- regexpr(paste0("^(", sep, ")"), substr(s, i, n), ignore.case = TRUE, perl = TRUE)
      if (m > 0 && attr(m, "match.length") > 0) {
        out <- c(out, substr(s, start, i - 1))
        i <- i + attr(m, "match.length")
        start <- i
        next
      }
    }
    i <- i + 1
  }
  c(out, substr(s, start, n))
}
unquote <- function(v) {
  t <- trimws(v)
  ifelse(nchar(t) >= 2 & startsWith(t, "\"") & endsWith(t, "\""), gsub("\"\"", "\"", substr(t, 2, nchar(t) - 1)), t)
}
parse_where <- function(where) {
  if (is.null(where) || is.na(where) || !nzchar(trimws(where))) return(list())
  lapply(split_outside(where, "\\s+and\\s+"), function(part) {
    m <- regmatches(part, regexec("^\\s*(.+?)\\s+(not\\s+in|in|!=|<=|>=|=|<|>)\\s+(.+?)\\s*$", part, ignore.case = TRUE, perl = TRUE))[[1]]
    if (!length(m)) stop("Cannot read the filter \"", trimws(part), "\" (use field = value, !=, <, <=, >, >=, in a,b or not in a,b)")
    op <- gsub("\\s+", " ", tolower(m[3]))
    vals <- if (op %in% c("in", "not in")) { v <- unquote(split_outside(m[4], ",")); v[nzchar(v)] } else unquote(m[4])
    list(field = trimws(m[2]), op = op, values = vals)
  })
}
# Which rows of a data frame pass the clauses (a missing value passes none)
passes <- function(df, clauses) {
  ok <- rep(TRUE, nrow(df))
  for (cl in clauses) {
    v <- df[[cl$field]]
    if (is.null(v)) stop("Field \"", cl$field, "\" is not in this layer")
    miss <- is_missing(v)
    if (cl$op %in% c("<", "<=", ">", ">=")) {
      a <- as_num(v); b <- suppressWarnings(as.numeric(cl$values[1]))
      hit <- switch(cl$op, "<" = a < b, "<=" = a <= b, ">" = a > b, ">=" = a >= b)
      hit[is.na(hit)] <- FALSE
    } else {
      vn <- as_num(v); vs <- tolower(trimws(as.character(v)))
      hit <- rep(FALSE, length(v))
      for (w in cl$values) {
        wn <- suppressWarnings(as.numeric(w))
        numeric_ok <- nzchar(w) & !is.na(wn) & !is.na(vn) & nzchar(trimws(as.character(v)))
        hit <- hit | ifelse(numeric_ok, vn == wn, vs == tolower(w))
      }
      hit[is.na(hit)] <- FALSE
      if (cl$op %in% c("!=", "not in")) hit <- !hit
    }
    ok <- ok & hit & !miss
  }
  ok
}
# A field's real name in a layer, matched without regard to case; NULL when absent
field_in <- function(names, f) {
  if (is.null(f) || is.na(f) || !nzchar(f)) return(NULL)
  hit <- names[tolower(names) == tolower(f)]
  if (length(hit)) hit[1] else NULL
}

# ---- Reading ------------------------------------------------------------------------------------------------------
read_vec <- function(spec, wkt = NULL, query = NULL) {
  p <- strsplit(spec, "|", fixed = TRUE)[[1]]
  args <- list(dsn = p[1], quiet = TRUE)
  if (length(p) > 1) args$layer <- p[2]
  if (!is.null(wkt)) args$wkt_filter <- wkt
  if (!is.null(query)) args$query <- query
  do.call(st_read, args)
}
is_raster_path <- function(f) grepl("\\.(tif|tiff|vrt|img|asc|nc)$", f, ignore.case = TRUE)
is_table_path <- function(f) grepl("\\.(csv|tsv|txt)$", f, ignore.case = TRUE)
layer_crs <- function(spec) {
  p <- strsplit(spec, "|", fixed = TRUE)[[1]]
  l <- st_layers(p[1])
  i <- if (length(p) > 1) match(p[2], l$name) else 1
  l$crs[[i]]
}
# An ArcGIS REST layer's features within a lon/lat box, page by page
read_arcgis <- function(url, box, where = "1=1") {
  pages <- list(); off <- 0; n <- 2000
  repeat {
    q <- paste0(sub("/+$", "", url), "/query?where=", utils::URLencode(where %||% "1=1", reserved = TRUE),
                "&geometry=", paste(box, collapse = ","), "&geometryType=esriGeometryEnvelope&inSR=4326",
                "&spatialRel=esriSpatialRelIntersects&outFields=*&outSR=4326&f=geojson",
                "&resultOffset=", off, "&resultRecordCount=", n)
    pg <- tryCatch(st_read(q, quiet = TRUE), error = function(e) stop("ArcGIS layer could not be read: ", url, " (", conditionMessage(e), ")"))
    if (!nrow(pg)) break
    pages[[length(pages) + 1]] <- pg
    if (nrow(pg) < n) break
    off <- off + nrow(pg)
  }
  if (!length(pages)) return(NULL)
  do.call(rbind, pages)
}

# ---- The units's grid of tiles ------------------------------------------------------------------------------------
tile_boxes <- function(units_w, k) {
  bb <- st_bbox(units_w)
  xs <- seq(bb["xmin"], bb["xmax"], length.out = k + 1)
  ys <- seq(bb["ymin"], bb["ymax"], length.out = k + 1)
  out <- list()
  for (i in seq_len(k)) for (j in seq_len(k)) {
    out[[length(out) + 1]] <- st_as_sfc(st_bbox(c(xmin = xs[i], ymin = ys[j], xmax = xs[i + 1], ymax = ys[j + 1]), crs = st_crs(units_w)))
  }
  out
}
# A box in the work CRS as WKT in another CRS (densified, so its edges follow the projection)
box_wkt <- function(box, crs) st_as_text(st_transform(st_segmentize(box, 5000), crs))

# =====================================================================================================================
# 3. The export and the units
# =====================================================================================================================
say("erc_model_package.R ", format(Sys.time(), "%Y-%m-%d %H:%M"))
exp_dir <- EXPORT
if (grepl("\\.zip$", EXPORT, ignore.case = TRUE)) {
  if (!file.exists(EXPORT)) stop("The Export for R zip is not at ", EXPORT, ". Set EXPORT in section 1.")
  exp_dir <- file.path(OUT_DIR, "export")
  unlink(exp_dir, recursive = TRUE)
  utils::unzip(EXPORT, exdir = exp_dir)
}
mj <- list.files(exp_dir, "^model\\.json$", recursive = TRUE, full.names = TRUE)
mc <- list.files(exp_dir, "^metrics\\.csv$", recursive = TRUE, full.names = TRUE)
if (!length(mj) || !length(mc)) stop("The export has no model.json or metrics.csv: use the logic network's Export for R zip.")
model <- erc_read_model(mj[1])
sheet <- utils::read.csv(mc[1], colClasses = "character", na.strings = character(), check.names = FALSE)
say("Model: ", model$name, " (", length(model$nodes), " nodes); ", nrow(sheet), " metrics in the sheet")

units <- read_vec(UNITS)
if (!nrow(units)) stop("No units read from ", UNITS)
idf <- field_in(names(units), UNIT_ID)
if (is.null(idf)) stop("The units have no ", UNIT_ID, " field. Fields: ", paste(setdiff(names(units), attr(units, "sf_column")), collapse = ", "))
ids <- trimws(as.character(units[[idf]]))
if (anyNA(ids) || any(!nzchar(ids))) stop(sum(is.na(ids) | !nzchar(ids)), " units have no ", UNIT_ID)
if (anyDuplicated(ids)) stop("Some ", UNIT_ID, " values appear more than once, e.g. ", ids[anyDuplicated(ids)])
nmf <- field_in(names(units), UNIT_NAME)
units_w <- st_transform(units, CRS_WORK)
bad <- !st_is_valid(units_w)
bad[is.na(bad)] <- TRUE
if (any(bad)) {
  say(sum(bad), " unit polygons were not valid and were repaired")
  st_geometry(units_w)[bad] <- st_make_valid(st_geometry(units_w)[bad])
}
units_w <- suppressWarnings(st_cast(units_w, "MULTIPOLYGON"))
unit_area_km2 <- as.numeric(st_area(units_w)) / 1e6
say(nrow(units), " units from ", UNITS)

# =====================================================================================================================
# 4. Where each metric comes from
# =====================================================================================================================
cell <- function(r, k) { v <- r[[k]]; if (is.null(v) || is.na(v)) "" else trimws(v) }
find_by_pattern <- function(pat) {
  if (!nzchar(pat)) return(NULL)
  for (d in SEARCH_DIRS) {
    if (!dir.exists(d)) next
    hits <- tryCatch(list.files(d, recursive = TRUE, full.names = TRUE, ignore.case = TRUE, pattern = pat), error = function(e) character())
    hits <- hits[!grepl("\\.(aux\\.xml|ovr|xml|qmd|cpg|dbf|shx|prj|sbn|sbx)$", hits, ignore.case = TRUE)]
    if (length(hits)) return(hits[order(nchar(hits))][1])
  }
  NULL
}
plan <- list()
missing_rows <- character()
for (i in seq_len(nrow(sheet))) {
  r <- sheet[i, ]
  col <- cell(r, "column")
  if (!nzchar(col)) next
  p <- list(column = col, label = cell(r, "label"), row = r)
  if (cell(r, "off") == "yes") {
    p$how <- "off"
  } else if (!is.null(field_in(names(units), col))) {
    p$how <- "units"
  } else if (!is.null(FILES[[col]])) {
    p$how <- "file"; p$path <- FILES[[col]]
  } else if (nzchar(cell(r, "prepare")) || cell(r, "score_first") == "yes") {
    p$how <- "missing"
    p$why <- "it has prepare steps or scores before summarizing, which this script does not do: give it as a column on the units or a .csv of unit values in FILES"
  } else {
    f <- cell(r, "file")
    acc <- cell(r, "access")
    if (nzchar(f) && file.exists(strsplit(f, "|", fixed = TRUE)[[1]][1])) {
      p$how <- "file"; p$path <- f
    } else if (nzchar(f) && !is.null(hit <- find_by_pattern(f))) {
      p$how <- "file"; p$path <- hit
    } else if (acc %in% c("cog", "fgb", "arcgis")) {
      p$how <- acc; p$path <- cell(r, "url")
    } else {
      p$how <- "missing"
      p$why <- if (acc %in% c("wcs", "pmtiles", "fgb_index", "url")) {
        sprintf("the catalog serves %s as %s, which this script does not read: add it in the Shell, download it from the layer's menu, and give the file in FILES", cell(r, "source"), acc)
      } else {
        sprintf("no file for %s%s%s", cell(r, "source") %||% "it",
                if (nzchar(f)) sprintf(" (looked for \"%s\" in SEARCH_DIRS)", f) else "",
                if (nzchar(cell(r, "get_from"))) paste0("; get it from ", cell(r, "get_from")) else "")
      }
    }
  }
  plan[[col]] <- p
}
for (col in names(plan)) if (plan[[col]]$how == "missing" && ASK) {
  message("\nPick the file for ", col, " (", plan[[col]]$label, "): ", plan[[col]]$why)
  f <- tryCatch(file.choose(), error = function(e) "")
  if (nzchar(f)) { plan[[col]]$how <- "file"; plan[[col]]$path <- f }
}
say("\nWhere each metric comes from:")
for (p in plan) say(sprintf("  %-28s %-8s %s", p$column, p$how, if (p$how == "missing") p$why else p$path %||% ""))
miss <- Filter(function(p) p$how == "missing", plan)
if (length(miss)) {
  writeLines(log_lines, file.path(OUT_DIR, "run_log.txt"))
  stop(length(miss), " metric(s) have no data (listed above). Give them in FILES, the sheet's file column, or SEARCH_DIRS, ",
       "or switch them off in the model and export again.", call. = FALSE)
}

# =====================================================================================================================
# 5. Summaries to the units (buildColumns.ts summarizeVector / summarizeRaster)
# =====================================================================================================================
# Per unit, from pieces (unit, w, v, base, own, fmiss) as the browser's summarize()
summarize_pieces <- function(pc, kind, has_field, polygon_clip) {
  n <- nrow(units_w)
  out <- rep(NA_real_, n)
  all_pass <- pc$base & pc$own
  agg <- function(x, by, f, fill) { r <- rep(fill, n); if (length(x)) { a <- tapply(x, factor(by, levels = seq_len(n)), f); r[!is.na(a)] <- a[!is.na(a)] }; r }
  if (kind == "count") return(agg(as.numeric(all_pass), pc$unit, sum, 0))
  if (kind %in% c("length_sum", "area_sum")) return(agg(ifelse(all_pass, pc$w, 0), pc$unit, sum, 0))
  if (kind %in% c("share_area", "share_length", "share_count")) {
    pool <- pc$base & (!has_field | !pc$fmiss)
    wt <- if (kind == "share_count") rep(1, nrow(pc)) else pc$w
    hit <- agg(ifelse(pool & pc$own, wt, 0), pc$unit, sum, 0)
    den <- if (kind == "share_area" && polygon_clip) unit_area_km2 else agg(ifelse(pool, wt, 0), pc$unit, sum, 0)
    return(ifelse(den > 0, pmin(1, hit / den), NA_real_))
  }
  keep <- all_pass & !is.na(pc$v)
  v <- pc$v[keep]; w <- pc$w[keep]; u <- pc$unit[keep]
  switch(kind,
    sum = agg(v, u, sum, 0),
    max = agg(v, u, max, NA_real_),
    min = agg(v, u, min, NA_real_),
    mean = agg(v, u, mean, NA_real_),
    { # area_mean, length_mean: weighted by the piece's weight; with no weight, the plain mean
      sw <- agg(w, u, sum, 0)
      swv <- agg(w * v, u, sum, 0)
      mn <- agg(v, u, mean, NA_real_)
      ifelse(sw > 0, swv / sw, mn)
    }
  )
}

summarize_vector <- function(p) {
  r <- p$row
  field <- cell(r, "field"); weight <- cell(r, "weight"); where <- cell(r, "where")
  kind <- cell(r, "summary") %||% "mean"
  ju <- cell(r, "join_unit"); js <- cell(r, "join_source")
  clauses <- parse_where(where)
  own <- if (startsWith(kind, "share") && nzchar(field)) Filter(function(cl) cl$field == field, clauses) else list()
  base <- Filter(function(cl) !(cl$field == field && startsWith(kind, "share") && nzchar(field)), clauses)
  pieces <- list()
  polygon_clip <- FALSE
  # The pieces of one batch of features (sf), in the work CRS
  add <- function(feat) {
    if (is.null(feat) || !nrow(feat)) return(invisible())
    nm <- names(feat)
    fix <- function(f) { if (!nzchar(f)) return(f); g <- field_in(nm, f); if (is.null(g)) stop("Field \"", f, "\" is not in ", p$path, ". Its fields: ", paste(head(setdiff(nm, attr(feat, "sf_column")), 40), collapse = ", ")); g }
    fld <- fix(field); wf <- fix(weight)
    for (k in seq_along(base)) base[[k]]$field <<- fix(base[[k]]$field)
    for (k in seq_along(own)) own[[k]]$field <<- fix(own[[k]]$field)
    geo <- st_geometry_type(feat, by_geometry = TRUE)
    gk <- if (any(grepl("POINT", geo))) "point" else if (any(grepl("LINE", geo))) "line" else "polygon"
    att <- st_drop_geometry(feat)
    make <- function(unit, w, a) data.frame(
      unit = unit, w = w,
      v = if (nzchar(fld)) as_num(a[[fld]]) else rep(1, length(unit)),
      base = passes(a, base), own = passes(a, own),
      fmiss = if (nzchar(fld)) is_missing(a[[fld]]) else rep(FALSE, length(unit))
    )
    if (nzchar(ju) && nzchar(js)) {
      uf <- field_in(names(units), ju); sf_ <- field_in(nm, js)
      if (is.null(uf)) stop("Join field \"", ju, "\" is not in the units")
      if (is.null(sf_)) stop("Join field \"", js, "\" is not in ", p$path)
      key <- function(x) sub("\\.0+$", "", trimws(as.character(x)))
      at <- match(key(att[[sf_]]), key(units[[uf]]))
      ok <- !is.na(at)
      if (any(ok)) pieces[[length(pieces) + 1]] <<- make(at[ok], rep(1, sum(ok)), att[ok, , drop = FALSE])
      return(invisible())
    }
    feat <- st_transform(feat, CRS_WORK)
    if (gk == "point" || (gk == "polygon" && nzchar(wf)) || (gk == "line" && LINE_ASSIGN == "point")) {
      pt <- suppressWarnings(st_point_on_surface(st_geometry(feat)))
      hit <- st_intersects(pt, units_w)
      at <- vapply(hit, function(h) if (length(h)) h[1] else NA_integer_, integer(1))
      ok <- !is.na(at)
      if (!any(ok)) return(invisible())
      w <- if (nzchar(wf)) as_num(att[[wf]][ok]) else if (gk == "line") as.numeric(st_length(feat[ok, ])) / 1000 else rep(1, sum(ok))
      w[is.na(w)] <- 0
      pieces[[length(pieces) + 1]] <<- make(at[ok], w, att[ok, , drop = FALSE])
    } else {
      polygon_clip <<- gk == "polygon"
      feat$.k <- seq_len(nrow(feat))
      uw <- units_w[, character(0)]
      uw$.u <- seq_len(nrow(uw))
      x <- suppressWarnings(st_intersection(feat[, ".k"], uw))
      if (!nrow(x)) return(invisible())
      meas <- if (gk == "polygon") as.numeric(st_area(x)) / 1e6 else as.numeric(st_length(x)) / 1000
      w <- if (nzchar(wf)) as_num(att[[wf]][x$.k]) else meas
      w[is.na(w)] <- 0
      keep <- if (nzchar(wf)) rep(TRUE, nrow(x)) else meas > 0
      if (any(keep)) pieces[[length(pieces) + 1]] <<- make(x$.u[keep], w[keep], att[x$.k[keep], , drop = FALSE])
    }
    invisible()
  }
  ll <- as.numeric(st_bbox(st_transform(units_w, 4326)))
  if (p$how == "arcgis") {
    say("  reading the ArcGIS layer for the units' extent")
    add(read_arcgis(p$path, ll, cell(r, "server_where") %||% "1=1"))
  } else if (is_table_path(p$path)) {
    t <- utils::read.csv(p$path, check.names = FALSE)
    if (!(nzchar(ju) && nzchar(js))) stop(p$path, " is a table: its row needs a join (join_unit, join_source) to reach the units")
    add(st_sf(t, geometry = st_sfc(lapply(seq_len(nrow(t)), function(i) st_point()), crs = 4326)))
  } else {
    spec <- if (p$how == "fgb") paste0("/vsicurl/", p$path) else p$path
    if (nzchar(ju) && nzchar(js)) {
      add(read_vec(spec))
    } else {
      crs <- tryCatch(layer_crs(spec), error = function(e) NULL)
      boxes <- tile_boxes(units_w, max(1, TILES))
      for (b in seq_along(boxes)) {
        f <- read_vec(spec, wkt = if (is.null(crs)) NULL else box_wkt(boxes[[b]], crs))
        if (!nrow(f)) next
        # Each feature once: in the tile holding a point on it
        fw <- st_transform(f, CRS_WORK)
        pt <- suppressWarnings(st_point_on_surface(st_geometry(fw)))
        inb <- lengths(st_intersects(pt, boxes[[b]])) > 0
        if (b == length(boxes)) inb <- inb | lengths(st_intersects(pt, st_as_sfc(st_bbox(units_w)))) == 0
        if (any(inb)) add(f[inb, ])
        if (length(boxes) > 1) message(sprintf("    tile %d/%d: %s features", b, length(boxes), format(sum(inb), big.mark = ",")))
      }
    }
  }
  pc <- if (length(pieces)) do.call(rbind, pieces) else data.frame(unit = integer(), w = numeric(), v = numeric(), base = logical(), own = logical(), fmiss = logical())
  summarize_pieces(pc, kind, nzchar(field), polygon_clip)
}

summarize_raster <- function(p) {
  r <- p$row
  kind <- cell(r, "summary") %||% "mean"
  where <- cell(r, "where")
  src <- if (p$how == "cog") paste0("/vsicurl/", p$path) else p$path
  rr <- terra::rast(src)
  band <- cell(r, "field")
  if (nzchar(band) && terra::nlyr(rr) > 1) rr <- rr[[if (band %in% names(rr)) band else as.integer(band)]] else rr <- rr[[1]]
  nd <- suppressWarnings(as.numeric(cell(r, "nodata")))
  if (is.finite(nd)) terra::NAflag(rr) <- nd
  u <- st_transform(units_w, terra::crs(rr))
  if (nzchar(where) || kind %in% c("share_area", "share_count", "share_length", "count")) {
    if (!kind %in% c("share_area", "share_count", "share_length", "count")) {
      stop("With a class filter a raster gives a share of area, a share of cells with a value, or a count of cells, not \"", kind, "\"")
    }
    clauses <- parse_where(where)
    for (k in seq_along(clauses)) clauses[[k]]$field <- ".v"
    res <- exact_extract(rr, u, function(vals, cov) {
      ok <- !is.na(vals)
      pass <- if (length(clauses)) passes(data.frame(.v = vals), clauses) else ok
      c(hit = sum(cov[pass & ok]), valued = sum(cov[ok]), cells = sum(cov))
    }, progress = FALSE)
    res <- matrix(unlist(res), ncol = 3, byrow = TRUE)
    if (kind == "count") return(res[, 1])
    den <- if (kind == "share_area") res[, 3] else res[, 2]
    return(ifelse(den > 0, res[, 1] / den, NA_real_))
  }
  stat <- c(mean = "mean", area_mean = "mean", min = "min", max = "max", sum = "sum")[kind]
  if (is.na(stat)) stop("A raster gives the mean, minimum, maximum, sum or count of its cells, not \"", kind, "\"")
  v <- exact_extract(rr, u, stat, progress = FALSE)
  v[!is.finite(v)] <- NA_real_
  if (stat %in% c("mean", "min", "max")) {
    n <- exact_extract(rr, u, "count", progress = FALSE)
    v[!(n > 0)] <- NA_real_
  }
  v
}

values <- list()
for (p in plan) {
  if (p$how == "off") next
  if (p$how == "units") {
    values[[p$column]] <- as_num(units[[field_in(names(units), p$column)]])
    next
  }
  step <- file.path(OUT_DIR, "steps", paste0(gsub("[^A-Za-z0-9_.-]", "_", p$column), ".rds"))
  if (file.exists(step)) {
    values[[p$column]] <- readRDS(step)
    say("  ", p$column, ": from the saved step")
    next
  }
  say("Summarizing ", p$column, " (", p$label, ") from ", p$path)
  t0 <- Sys.time()
  expects <- cell(p$row, "expects")
  v <- if (p$how == "file" && is_table_path(p$path) && !nzchar(cell(p$row, "join_unit"))) {
    # A table of unit values: the unit ID and the column
    t <- utils::read.csv(p$path, check.names = FALSE, colClasses = "character")
    kf <- field_in(names(t), UNIT_ID) %||% names(t)[1]
    vf <- field_in(names(t), p$column)
    if (is.null(vf)) stop(p$path, " has no column ", p$column)
    as_num(t[[vf]][match(ids, trimws(t[[kf]]))])
  } else if (p$how == "cog" || expects == "raster" || (p$how == "file" && is_raster_path(p$path))) {
    summarize_raster(p)
  } else {
    summarize_vector(p)
  }
  mv <- suppressWarnings(as.numeric(cell(p$row, "missing")))
  if (is.finite(mv)) v[is.na(v)] <- mv
  saveRDS(v, step)
  values[[p$column]] <- v
  say(sprintf("  %s units with a value (%.1f min)", format(sum(!is.na(v)), big.mark = ","), as.numeric(difftime(Sys.time(), t0, units = "mins"))))
}

# =====================================================================================================================
# 5b. Zones (ramps by zone, zone-ramps-2026-12-23)
# =====================================================================================================================
zone_sortkey <- function(k) vapply(k, function(x) {
  parts <- regmatches(x, gregexpr("[0-9]+|[^0-9]+", x))[[1]]
  paste(ifelse(grepl("^[0-9]+$", parts), formatC(as.numeric(parts), width = 12, flag = "0", format = "f", digits = 0), parts), collapse = "")
}, "", USE.NAMES = FALSE)
zkey <- NULL
zone_labels <- list()
has_zone_ramps <- length(model$zoneCalibration) > 0
if (has_zone_ramps || !is.null(ZONES)) {
  zstep <- file.path(OUT_DIR, "steps", "zones.rds")
  zsig <- list(ZONES, ZONE_FIELD, ZONE_NAME_FIELD, UNITS, length(ids))
  zc <- if (file.exists(zstep)) readRDS(zstep) else NULL
  if (!is.null(zc) && identical(zc$sig, zsig)) {
    zkey <- zc$zkey
    zone_labels <- zc$labels
    say("Zones reused from ", zstep)
  } else if (!is.null(ZONES)) {
    say("Zones: each unit by the zone covering most of its area, from ", ZONES)
    zs <- read_vec(ZONES)
    zf <- field_in(names(zs), ZONE_FIELD)
    if (is.null(zf)) stop("The zones have no ", ZONE_FIELD, " field. Fields: ", paste(setdiff(names(zs), attr(zs, "sf_column")), collapse = ", "))
    nf <- field_in(names(zs), ZONE_NAME_FIELD)
    zs$.key <- erc_zone_key(zs[[zf]])
    zs <- zs[!is.na(zs$.key), ]
    if (!is.null(nf)) for (i in seq_len(nrow(zs))) if (is.null(zone_labels[[zs$.key[i]]])) zone_labels[[zs$.key[i]]] <- as.character(zs[[nf]][i])
    zz <- st_sf(.key = zs$.key, geometry = st_geometry(st_transform(zs, CRS_WORK)))
    zbad <- !st_is_valid(zz)
    zbad[is.na(zbad)] <- TRUE
    if (any(zbad)) st_geometry(zz)[zbad] <- st_make_valid(st_geometry(zz)[zbad])
    uu <- st_sf(.uid = seq_len(nrow(units_w)), geometry = st_geometry(units_w))
    ix <- suppressWarnings(st_intersection(uu, zz))
    if (!nrow(ix)) stop("No unit meets the zones in ", ZONES, ": check that they cover the units.")
    ag <- stats::aggregate(list(a = as.numeric(st_area(ix))), by = list(uid = ix$.uid, key = ix$.key), FUN = sum)
    zkey <- rep(NA_character_, nrow(units_w))
    ties <- 0
    for (g in split(ag, ag$uid)) {
      best <- g$key[g$a > 0 & g$a == max(g$a)]
      if (!length(best)) next
      if (length(best) > 1) {
        ties <- ties + 1
        best <- best[order(zone_sortkey(best))]
      }
      zkey[g$uid[1]] <- best[1]
    }
    if (ties) say("  ", ties, " units split evenly between zones: the lower code taken")
  } else {
    zf <- field_in(names(units), ZONE_FIELD)
    if (is.null(zf)) stop("The model's ramps vary by zone: set ZONES to a polygon file of the zones (e.g. EPA ecoregions), or give the units a ", ZONE_FIELD, " field.")
    zkey <- erc_zone_key(units[[zf]])
    nf <- field_in(names(units), ZONE_NAME_FIELD)
    if (!is.null(nf)) for (i in which(!is.na(zkey))) if (is.null(zone_labels[[zkey[i]]])) zone_labels[[zkey[i]]] <- as.character(units[[nf]][i])
  }
  saveRDS(list(sig = zsig, zkey = zkey, labels = zone_labels), zstep)
  zn <- table(zkey)
  say(sprintf("Zones: %s units in %d zones; %s in none (default ramps)", format(sum(!is.na(zkey)), big.mark = ","), length(zn), format(sum(is.na(zkey)), big.mark = ",")))
  if (has_zone_ramps) {
    known <- unique(unlist(lapply(model$zoneCalibration, names)))
    missing_z <- setdiff(known, names(zn))
    if (length(missing_z)) say("  Zone ramps for zones none of these units are in (not used): ", paste(head(missing_z, 10), collapse = ", "))
  }
}

# =====================================================================================================================
# 6. Ramps and scores
# =====================================================================================================================
proposed <- character()
for (p in plan) {
  if (p$how == "off") next
  m <- p$column
  cal <- model$calibration[[m]]
  shape <- cell(p$row, "curve")
  if (!is.null(cal) && (RAMPS == "model" || shape == "band")) next
  v <- values[[m]]
  v <- v[is.finite(v)]
  if (length(unique(v)) < 2) next
  q <- unname(stats::quantile(v, c(0.1, 0.9)))
  if (q[1] == q[2]) next
  cal <- if (shape == "decreasing") list(falseAt = q[2], trueAt = q[1]) else list(falseAt = q[1], trueAt = q[2])
  cal$source <- "proposed"
  model$calibration[[m]] <- cal
  proposed <- c(proposed, m)
}
if (length(proposed)) say("Ramps proposed from these units' values (p10 to p90): ", paste(proposed, collapse = ", "))
# Zone ramps (zone-ramps-2026-12-23): with RAMPS = "propose", each zone of a metric that has zone ramps gets its own
# p10 to p90 from its own units, in the default ramp's direction, as Propose by zone does in the tool. Zone ramps set
# by hand are kept, and zones with fewer than ZONE_MIN_UNITS units keep the default. Optimal ranges are kept as they are.
if (RAMPS == "propose" && !is.null(zkey) && has_zone_ramps) {
  zmade <- 0
  for (m in names(model$zoneCalibration)) {
    base <- model$calibration[[m]]
    v <- values[[m]]
    if (is.null(v) || is.null(base) || !is.null(base$trueTo)) next
    down <- isTRUE(base$trueAt < base$falseAt)
    for (k in unique(stats::na.omit(zkey))) {
      had <- model$zoneCalibration[[m]][[k]]
      if (!is.null(had) && !identical(had$source, "proposed")) next
      vk <- v[!is.na(zkey) & zkey == k]
      vk <- vk[is.finite(vk)]
      if (length(vk) < ZONE_MIN_UNITS) next
      q <- signif(unname(stats::quantile(vk, c(0.1, 0.9))), 4)
      if (q[1] == q[2]) next
      z <- if (down) list(falseAt = q[2], trueAt = q[1]) else list(falseAt = q[1], trueAt = q[2])
      if (!is.null(base$transform) && !identical(base$transform$kind, "rank")) z$transform <- list(kind = base$transform$kind)
      z$source <- "proposed"
      model$zoneCalibration[[m]][[k]] <- z
      zmade <- zmade + 1
    }
  }
  if (zmade) say("Zone ramps proposed from each zone's units (p10 to p90): ", zmade)
}

data <- as.data.frame(values, check.names = FALSE)
truth <- erc_score(model, data, zones = zkey)
pts <- erc_points(truth)
root <- model$rootId
say(sprintf("Scored %s units: %s with a score at the root (%s)", format(nrow(units), big.mark = ","), format(sum(!is.na(pts[[root]])), big.mark = ","),
            model$nodes[[root]]$label %||% root))

# =====================================================================================================================
# 7. The model package
# =====================================================================================================================
pkg <- file.path(OUT_DIR, "package")
unlink(pkg, recursive = TRUE)
dir.create(file.path(pkg, "provenance"), recursive = TRUE, showWarnings = FALSE)
out <- data.frame(id = ids, check.names = FALSE)
names(out) <- idf
if (!is.null(nmf)) out[[nmf]] <- as.character(units[[nmf]])
for (m in names(values)) out[[m]] <- values[[m]]
# Each unit's zone (zone-ramps-2026-12-23), as a column, and in the model so the tool scores with it on import.
if (!is.null(zkey)) {
  out$z_zone <- zkey
  model$zones <- c(
    list(source = list(kind = "field", field = "z_zone"), assign = "majority"),
    if (length(zone_labels)) list(labels = zone_labels),
    list(minUnits = ZONE_MIN_UNITS, units = as.list(setNames(zkey[!is.na(zkey)], ids[!is.na(zkey)])), assignedAt = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))
  )
} else if (!is.null(model$zones)) {
  # Zones named the export's units, not these: dropped, with their assignment.
  model$zones <- NULL
}
scores <- list()
for (id in names(pts)) {
  cn <- paste0(if (identical(model$nodes[[id]]$kind, "data")) "t_" else "s_", id)
  out[[cn]] <- pts[[id]]
  scores[[id]] <- cn
}
u_out <- st_sf(out, geometry = st_geometry(st_transform(units_w, 4326)))
st_write(u_out, file.path(pkg, "units.fgb"), driver = "FlatGeobuf", quiet = TRUE)
js <- function(x, f) jsonlite::write_json(x, file.path(pkg, f), auto_unbox = TRUE, pretty = TRUE, digits = NA, null = "null", na = "null")
made_by <- sprintf("erc_model_package.R (%s)", format(Sys.Date()))
for (id in names(model$nodes)) if (identical(model$nodes[[id]]$kind, "data") && !is.null(values[[model$nodes[[id]]$metric %||% ""]]) && is.null(model$nodes[[id]]$madeBy)) {
  model$nodes[[id]]$madeBy <- made_by
}
js(model, "model.json")
columns <- list()
columns[[idf]] <- list(label = UNIT_ID, sensitive = FALSE)
if (!is.null(nmf)) columns[[nmf]] <- list(label = "Name", sensitive = FALSE)
if (!is.null(zkey)) columns$z_zone <- list(label = paste0("Zone (ramps by zone", if (!is.null(ZONES)) paste0(", from ", basename(sub("\\|.*$", "", ZONES)), " ", ZONE_FIELD) else "", ")"), sensitive = FALSE)
for (p in plan) {
  if (is.null(values[[p$column]])) next
  r <- p$row
  sens <- cell(r, "sensitive")
  columns[[p$column]] <- list(
    label = p$label %||% p$column, direction = cell(r, "curve"), source = cell(r, "source"),
    method = paste0(cell(r, "summary") %||% "value", if (nzchar(cell(r, "where"))) paste0(" where ", cell(r, "where")) else "",
                    if (nzchar(cell(r, "weight"))) paste0(", weighted by ", cell(r, "weight")) else "", "; from ", p$how, " ", basename(p$path %||% "")),
    sensitive = sens != "no", missingAsZero = identical(cell(r, "missing"), "0")
  )
}
for (id in names(scores)) {
  # A link's score is as sensitive as its metric; a proposition's is a score, shareable.
  met <- if (identical(model$nodes[[id]]$kind, "data")) columns[[model$nodes[[id]]$metric %||% ""]] else NULL
  columns[[scores[[id]]]] <- list(label = paste0(model$nodes[[id]]$label %||% id, " (score 0-100)"), units = "score 0-100", sensitive = isTRUE(met$sensitive))
}
js(columns, "columns.json")
file.copy(mc[1], file.path(pkg, "provenance", "metrics.csv"))
js(list(units = UNITS, unit_id = UNIT_ID, ramps = RAMPS, crs_work = CRS_WORK, tiles = TILES, line_assign = LINE_ASSIGN,
        sources = lapply(plan, function(p) list(how = p$how, path = p$path %||% NULL)), proposed = I(proposed)),
   file.path("provenance", "settings.json"))
writeLines(log_lines, file.path(pkg, "provenance", "run_log.txt"))
# Data layers (package-layers-2026-12-23): one display copy per source, written once to <OUT_DIR>/layers
layer_info <- list()
if (isTRUE(PACKAGE_LAYERS)) {
  dir.create(file.path(OUT_DIR, "layers"), showWarnings = FALSE)
  dir.create(file.path(pkg, "layers"), showWarnings = FALSE)
  say("Data layers for the package")
  srcs <- list()
  for (p in plan) {
    if (!p$how %in% c("file", "cog", "fgb", "arcgis") || is.null(p$path) || (p$how == "file" && is_table_path(p$path))) next
    k <- p$path
    r <- p$row
    flds <- c(cell(r, "field"), cell(r, "weight"), cell(r, "join_source"), vapply(parse_where(cell(r, "where")), function(cl) cl$field, ""))
    raster <- p$how == "cog" || cell(r, "expects") == "raster" || (p$how == "file" && is_raster_path(p$path))
    if (is.null(srcs[[k]])) srcs[[k]] <- list(p = p, fields = character(), raster = raster, classes = FALSE, sensitive = FALSE, label = cell(r, "source") %||% basename(k))
    srcs[[k]]$fields <- unique(c(srcs[[k]]$fields, flds[nzchar(flds)]))
    srcs[[k]]$classes <- srcs[[k]]$classes || nzchar(cell(r, "where")) || startsWith(cell(r, "summary"), "share")
    srcs[[k]]$sensitive <- srcs[[k]]$sensitive || cell(r, "sensitive") != "no"
  }
  used <- character()
  for (k in names(srcs)) {
    sx <- srcs[[k]]
    key <- gsub("[^A-Za-z0-9_]+", "_", tolower(sx$label))
    while (key %in% used) key <- paste0(key, "_2")
    used <- c(used, key)
    out <- file.path(OUT_DIR, "layers", paste0(key, if (sx$raster) ".tif" else ".fgb"))
    ok <- tryCatch({
      if (!file.exists(out)) {
        if (sx$raster) {
          rr <- terra::rast(if (sx$p$how == "cog") paste0("/vsicurl/", k) else k)[[1]]
          nd <- suppressWarnings(as.numeric(cell(sx$p$row, "nodata")))
          if (is.finite(nd)) terra::NAflag(rr) <- nd
          box <- terra::ext(terra::vect(st_transform(st_as_sfc(st_bbox(units_w)), terra::crs(rr))))
          rr <- terra::crop(rr, box)
          tmpl <- terra::rast(terra::ext(terra::vect(st_as_sfc(st_bbox(units_w)))), resolution = LAYER_CELL, crs = paste0("EPSG:", CRS_WORK))
          rr <- terra::project(rr, tmpl, method = if (sx$classes) "near" else "average")
          terra::writeRaster(rr, out, overwrite = TRUE, gdal = c("COMPRESS=DEFLATE", "TILED=YES"))
        } else {
          tmp <- file.path(OUT_DIR, "layers", paste0(key, "_work.gpkg"))
          unlink(tmp)
          n <- 0
          put_part <- function(f) {
            if (is.null(f) || !nrow(f)) return()
            keepf <- unique(unlist(lapply(sx$fields, function(x) field_in(names(f), x))))
            f <- st_transform(f[, keepf], CRS_WORK)
            if (!all(st_geometry_type(f) %in% c("POINT", "MULTIPOINT")) && LAYER_SIMPLIFY_M > 0) {
              f <- st_simplify(f, preserveTopology = TRUE, dTolerance = LAYER_SIMPLIFY_M)
              f <- f[!st_is_empty(f), ]
            }
            if (nrow(f)) st_write(st_transform(f, 4326), tmp, layer = key, append = file.exists(tmp), quiet = TRUE)
            n <<- n + nrow(f)
          }
          if (sx$p$how == "arcgis") {
            put_part(read_arcgis(k, as.numeric(st_bbox(st_transform(units_w, 4326))), cell(sx$p$row, "server_where") %||% "1=1"))
          } else {
            spec <- if (sx$p$how == "fgb") paste0("/vsicurl/", k) else k
            lcrs <- tryCatch(layer_crs(spec), error = function(e) NULL)
            boxes <- tile_boxes(units_w, max(1, TILES))
            for (b in seq_along(boxes)) {
              f <- read_vec(spec, wkt = if (is.null(lcrs)) NULL else box_wkt(boxes[[b]], lcrs))
              if (!nrow(f)) next
              pt <- suppressWarnings(st_point_on_surface(st_geometry(st_transform(f, CRS_WORK))))
              inb <- lengths(st_intersects(pt, boxes[[b]])) > 0
              if (any(inb)) put_part(f[inb, ])
            }
          }
          if (!n) stop("nothing inside the units")
          sf::gdal_utils("vectortranslate", tmp, out, options = c("-f", "FlatGeobuf", "-nln", key))
          unlink(tmp)
        }
      }
      TRUE
    }, error = function(e) { say("  layer ", sx$label, " not made: ", conditionMessage(e)); FALSE })
    if (!ok) next
    file.copy(out, file.path(pkg, "layers", basename(out)), overwrite = TRUE)
    info <- list(file = paste0("layers/", basename(out)), name = sx$label, kind = if (sx$raster) "raster" else "vector",
                 bytes = file.size(out), sensitive = sx$sensitive, source = sx$label)
    if (!sx$raster) {
      g <- st_layers(out)
      info$geometryType <- as.character(unlist(g$geomtype)[1])
      info$features <- g$features[1]
      info$fields <- I(sx$fields)
    } else {
      info$cell <- LAYER_CELL
      info$classes <- sx$classes
    }
    say(sprintf("  layer %s: %s, %.1f MB", sx$label, if (sx$raster) paste0(LAYER_CELL, " m raster") else paste(format(info$features, big.mark = ","), "features"), file.size(out) / 1e6))
    layer_info[[length(layer_info) + 1]] <- info
  }
  if (length(layer_info)) js(layer_info, "layers.json")
}
title <- TITLE %||% paste0(model$name, " | ", basename(strsplit(UNITS, "|", fixed = TRUE)[[1]][1]))
js(list(
  format = "erc-model-package", formatVersion = 1, title = title, author = AUTHOR,
  created = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"), writtenBy = made_by, crs = "EPSG:4326",
  units = list(file = "units.fgb", idField = idf, nameField = nmf %||% NULL, count = nrow(u_out)),
  model = "model.json", columns = "columns.json", scores = scores, scale = "0-100",
  sensitive = any(vapply(columns, function(c) isTRUE(c$sensitive), logical(1))),
  files = Filter(Negate(is.null), list(list(path = "units.fgb", role = "units"), list(path = "model.json", role = "model"), list(path = "columns.json", role = "columns"),
               list(path = "provenance/metrics.csv", role = "provenance"), list(path = "provenance/settings.json", role = "provenance"),
               list(path = "provenance/run_log.txt", role = "provenance"),
               if (length(layer_info)) list(path = "layers.json", role = "layers")))
), "manifest.json")

dir.create(dirname(PACKAGE_ZIP), showWarnings = FALSE, recursive = TRUE)
zipfile <- file.path(normalizePath(dirname(PACKAGE_ZIP)), basename(PACKAGE_ZIP))
if (file.exists(zipfile)) file.remove(zipfile)
rel <- list.files(pkg, recursive = TRUE)
if (requireNamespace("zip", quietly = TRUE)) {
  zip::zip(zipfile, rel, root = pkg)
} else if (.Platform$OS.type == "windows") {
  system(paste0("powershell -NoProfile -Command \"Compress-Archive -Path '", normalizePath(pkg), "\\*' -DestinationPath '", zipfile, "' -Force\""))
} else {
  old <- setwd(pkg); utils::zip(zipfile, rel, flags = "-r9Xq"); setwd(old)
}
say(if (file.exists(zipfile)) sprintf("Wrote the model package %s (%.1f MB). Copy it to a local folder and drop it on the Shell.", zipfile, file.size(zipfile) / 1e6)
    else paste0("The package could not be zipped: zip the contents of ", pkg, " by hand."))
writeLines(log_lines, file.path(OUT_DIR, "run_log.txt"))
