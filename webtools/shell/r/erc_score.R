# erc_score.R - the logic network's scoring, in R (r-scorer-2026-12-23).
#
# A re-implementation of the tool's own engine (packages/logic: evaluate.ts curveTruth/evalNode, fuzzyOps.ts), so a
# model exported from the logic network (Export for R: model.json) scores the same here as in the browser. The
# tool checks it: a model package's scores are re-made on import and compared node by node.
#
#   source("erc_score.R")
#   model  <- erc_read_model("model.json")
#   truth  <- erc_score(model, units_df)          # one column per node, truth -1..1, NA = undetermined
#   points <- erc_points(truth)                   # the same as 0-100 scores
#
# Truth runs from -1 (false) to 1 (true); a score is (truth + 1) * 50. NA is "undetermined" and is left out by every
# operator, as the tool does. Rows switched off in the model (`off`) are left out, as the tool scores them.
# Contract tests: tools/r/test_erc_score.R against tools/r/fixtures/score_cases.json (the tool's own scores for
# random models over every operator, ramp, band and transform); tests/rScoreFixture.test.ts keeps the tool to it.
#
# Needs: jsonlite (for erc_read_model only).

# ---- Reading a model ----------------------------------------------------------------------------------------------

#' A model file (Save model, or Export for R's model.json) as a list: name, rootId, nodes, calibration.
erc_read_model <- function(path) {
  if (!requireNamespace("jsonlite", quietly = TRUE)) stop("erc_read_model needs jsonlite: install.packages(\"jsonlite\")")
  m <- jsonlite::fromJSON(path, simplifyVector = FALSE)
  erc_model(m)
}

#' A model already parsed from JSON (a list), checked and tidied.
erc_model <- function(m) {
  if (is.null(m$rootId) || is.null(m$nodes)) stop("Not a logic network model: it has no rootId or nodes.")
  if (is.null(m$nodes[[m$rootId]])) stop("The model's root (", m$rootId, ") is not among its nodes.")
  if (is.null(m$calibration)) m$calibration <- list()
  # Ramps by zone (zone-ramps-2026-12-23): metric -> zone key -> curve, keys normalized as the tool does.
  if (!is.null(m$zoneCalibration)) {
    m$zoneCalibration <- lapply(m$zoneCalibration, function(z) {
      if (!length(z)) return(z)
      setNames(z, erc_zone_key(names(z)))
    })
  }
  m
}

#' Zone keys normalized as the tool does (zone-ramps-2026-12-23): text trimmed and lower case, a whole number written
#' with ".0" without it; NA for no value. Numbers are written as JavaScript writes them (6.2, 7, not 7.0).
erc_zone_key <- function(v) {
  if (is.null(v)) return(character())
  if (is.factor(v)) v <- as.character(v)
  k <- if (is.numeric(v)) {
    vapply(v, function(x) if (is.finite(x)) format(x, digits = 15, scientific = FALSE, trim = TRUE) else NA_character_, character(1), USE.NAMES = FALSE)
  } else trimws(as.character(v))
  k[!is.na(k) & k == ""] <- NA_character_
  w <- !is.na(k) & grepl("^-?[0-9]+\\.0+$", k)
  k[w] <- sub("\\.0+$", "", k[w])
  tolower(k)
}

# ---- Ramps, bands and transforms (evaluate.ts) ------------------------------------------------------------------

.num <- function(v) if (is.null(v)) NA_real_ else as.numeric(v)

#' Linear ramp from "false at" (-1) to "true at" (1), clamped; equal ends: 1 at or above, else -1.
erc_ramp <- function(x, f, t) {
  if (f == t) return(ifelse(x >= t, 1, -1))
  pmax(-1, pmin(1, (x - f) / (t - f) * 2 - 1))
}

.is_band <- function(c) {
  a <- .num(c$falseAt); b <- .num(c$trueAt); c2 <- .num(c$trueTo); d <- .num(c$falseTo)
  is.finite(c2) && is.finite(d) && a <= b && b <= c2 && c2 <= d && a < d
}

.plain_truth <- function(x, c) {
  if (.is_band(c)) {
    lo <- erc_ramp(x, .num(c$falseAt), .num(c$trueAt))
    hi <- erc_ramp(x, .num(c$falseTo), .num(c$trueTo))
    return(ifelse(x <= .num(c$trueTo), lo, hi))
  }
  erc_ramp(x, .num(c$falseAt), .num(c$trueAt))
}

# A value's place in sorted quantiles p0..pN, 0 to 1, linear between them.
.quantile_place <- function(q, x) {
  n <- length(q) - 1
  out <- numeric(length(x))
  lo <- findInterval(x, q) # how many quantiles are at or below x
  mid <- x > q[1] & x < q[n + 1]
  out[x <= q[1]] <- 0
  out[x >= q[n + 1]] <- 1
  if (any(mid)) {
    i <- lo[mid] # 1-based index of the last quantile at or below x
    a <- q[i]; b <- q[i + 1]; xm <- x[mid]
    out[mid] <- ((i - 1) + ifelse(b > a, (xm - a) / (b - a), 0.5)) / n
  }
  out
}

#' The function a transform applies to values, given the curve's ends; NULL for none or when it cannot apply.
erc_transform_fn <- function(tr, ends) {
  if (is.null(tr) || is.null(tr$kind) || tr$kind == "none") return(NULL)
  if (tr$kind == "rank") {
    q <- as.numeric(unlist(tr$q))
    q <- q[is.finite(q)]
    if (length(q) < 2) return(NULL)
    return(function(x) .quantile_place(q, x))
  }
  fin <- ends[is.finite(ends)]
  if (!length(fin)) return(NULL)
  lo <- min(fin); hi <- max(fin)
  if (!(hi > lo)) return(NULL)
  place <- function(x) pmin(1, pmax(0, (x - lo) / (hi - lo)))
  switch(tr$kind,
    log = if (lo > 0) function(x) log10(pmin(hi, pmax(lo, x))) else function(x) log10(1 + 9 * place(x)),
    sqrt = function(x) sqrt(place(x)),
    square = function(x) place(x)^2,
    exp = function(x) (10^place(x) - 1) / 9,
    NULL
  )
}

#' A calibration's truth for values x (NA stays NA): the ramp or the optimal range; with a transform, x and the ends
#' pass through it first.
erc_curve_truth <- function(x, c) {
  out <- rep(NA_real_, length(x))
  ok <- is.finite(x)
  if (!any(ok)) return(out)
  tr <- c$transform
  if (!is.null(tr) && !is.null(tr$kind) && tr$kind != "none") {
    band <- !is.null(c$trueTo) && !is.null(c$falseTo)
    ends <- c(.num(c$falseAt), .num(c$trueAt), if (band) c(.num(c$trueTo), .num(c$falseTo)))
    f <- erc_transform_fn(tr, ends)
    if (!is.null(f)) {
      c2 <- list(falseAt = f(.num(c$falseAt)), trueAt = f(.num(c$trueAt)))
      if (band) {
        c2$trueTo <- f(.num(c$trueTo))
        c2$falseTo <- f(.num(c$falseTo))
      }
      out[ok] <- .plain_truth(f(x[ok]), c2)
      return(out)
    }
  }
  out[ok] <- .plain_truth(x[ok], c)
  out
}

#' A declared scale's value as truth (a band already standardized bypasses its ramp).
erc_truth_from_scale <- function(scale, v) {
  switch(scale,
    fuzzy_0_100 = v / 50 - 1,
    fuzzy_neg1_1 = v,
    unit = v * 2 - 1,
    rep(NA_real_, length(v))
  )
}

# ---- Operators (evaluate.ts evalNode, fuzzyOps.ts fuzzyCombine) ----------------------------------------------------

.FUZZY <- c("PRODUCT", "PROBOR", "GEOMEAN", "GAMMA", "BONUS", "PENALTY", "LOGODDS")
.PARAM_DEFAULT <- c(GAMMA = 0.5, BONUS = 0.5, PENALTY = 0.5)

.param_of <- function(op, p) {
  if (!op %in% names(.PARAM_DEFAULT)) return(NA_real_)
  v <- if (is.numeric(p) && length(p) == 1 && is.finite(p)) p else .PARAM_DEFAULT[[op]]
  max(0, min(1, v))
}

# Combine the children's truths (matrix V: units x children, NA = undetermined) with weights w (raw node weights).
.combine <- function(op, V, w, param) {
  n <- nrow(V); k <- ncol(V)
  if (k == 0) return(rep(NA_real_, n))
  fin <- is.finite(V)
  anyf <- rowSums(fin) > 0
  u <- (V + 1) / 2
  tt <- function(x) x * 2 - 1
  out <- rep(NA_real_, n)
  if (op %in% c("AND", "OR", "UNION", "WEIGHTED", "NOT") && !any(anyf)) return(out)
  switch(op,
    AND = {
      out[anyf] <- apply(V[anyf, , drop = FALSE], 1, min, na.rm = TRUE)
    },
    OR = {
      out[anyf] <- apply(V[anyf, , drop = FALSE], 1, max, na.rm = TRUE)
    },
    NOT = {
      # The first input with a value, negated.
      first <- apply(V, 1, function(r) { f <- r[is.finite(r)]; if (length(f)) f[1] else NA_real_ })
      out <- -first
    },
    WEIGHTED = {
      W <- matrix(pmax(0, w), n, k, byrow = TRUE)
      W[!fin] <- 0
      sw <- rowSums(W)
      s <- rowSums(ifelse(fin, V, 0) * W)
      out <- ifelse(sw > 0, s / sw, NA_real_)
    },
    PRODUCT = , PROBOR = , GAMMA = {
      m <- ifelse(fin, u, 1)
      co <- ifelse(fin, 1 - u, 1)
      prodm <- apply(m, 1, prod)
      prodc <- apply(co, 1, prod)
      r <- switch(op,
        PRODUCT = tt(prodm),
        PROBOR = tt(1 - prodc),
        GAMMA = tt(prodm^(1 - param) * (1 - prodc)^param)
      )
      out <- ifelse(anyf, r, NA_real_)
    },
    GEOMEAN = {
      wv <- pmax(0, w)
      use <- fin & matrix(wv > 0, n, k, byrow = TRUE)
      W <- matrix(wv, n, k, byrow = TRUE) * use
      sw <- rowSums(W)
      zero <- rowSums(use & u <= 0) > 0
      lg <- ifelse(use & u > 0, log(pmax(u, .Machine$double.xmin)), 0)
      sl <- rowSums(W * lg)
      out <- ifelse(sw > 0, ifelse(zero, -1, tt(exp(sl / sw))), NA_real_)
    },
    LOGODDS = {
      EPS <- 1e-3
      W <- matrix(pmax(0, w), n, k, byrow = TRUE)
      mm <- pmin(1 - EPS, pmax(EPS, u))
      s <- rowSums(ifelse(fin, W * log(mm / (1 - mm)), 0))
      out <- ifelse(anyf, tt(1 / (1 + exp(-s))), NA_real_)
    },
    BONUS = , PENALTY = {
      b <- V[, 1]
      B <- (b + 1) / 2
      if (k > 1) {
        R <- V[, -1, drop = FALSE]
        fr <- is.finite(R)
        W <- matrix(pmax(0, w[-1]), n, k - 1, byrow = TRUE)
        W[!fr] <- 0
        sw <- rowSums(W)
        s <- rowSums(ifelse(fr, (R + 1) / 2, 0) * W)
      } else {
        sw <- rep(0, n); s <- rep(0, n)
      }
      r <- ifelse(sw > 0, s / sw, 0)
      v <- if (op == "BONUS") tt(B + param * r * (1 - B)) else tt(B * (1 - param * (1 - r)))
      out <- ifelse(!is.finite(b), NA_real_, ifelse(sw > 0, v, b))
    },
    { # UNION, and any operator not named: the mean of the inputs with a value
      out[anyf] <- rowMeans(V[anyf, , drop = FALSE], na.rm = TRUE)
    }
  )
  out[!is.finite(out)] <- NA_real_
  out
}

# ---- Scoring --------------------------------------------------------------------------------------------------------

#' Score every node of `model` for each row of `data` (a data frame, or an sf object; the metric columns the model's
#' links read). Returns a data frame of truths (-1..1, NA = undetermined), one column per node, root first.
#' `declared`: a named list of metric -> scale ("fuzzy_0_100", "fuzzy_neg1_1", "unit") for bands already
#' standardized, which bypass their ramps.
#' `zones` (zone-ramps-2026-12-23): each row's zone, for models with ramps by zone: a vector as long as `data`, or the
#' name of a column of `data`. A row in a zone with its own ramp for a metric is scored on it; other rows on the
#' default. NULL: every row on the defaults.
erc_score <- function(model, data, declared = list(), zones = NULL) {
  model <- erc_model(model)
  if (inherits(data, "sf")) data <- sf::st_drop_geometry(data)
  data <- as.data.frame(data)
  if (is.character(zones) && length(zones) == 1 && nrow(data) != 1) {
    if (!zones %in% names(data)) stop("No column ", zones, " in the data for the zones.")
    zones <- data[[zones]]
  }
  zkey <- if (is.null(zones)) NULL else erc_zone_key(if (is.list(zones)) vapply(zones, function(z) if (is.null(z)) NA_character_ else as.character(z), character(1)) else zones)
  if (!is.null(zkey) && length(zkey) != nrow(data)) stop("zones has ", length(zkey), " values for ", nrow(data), " rows.")
  nodes <- model$nodes
  # Rows switched off are left out, and so are references to them and to nodes not in the model.
  live <- names(nodes)[!vapply(nodes, function(n) isTRUE(n$off), logical(1))]
  kids_of <- function(id) {
    k <- unlist(nodes[[id]]$children)
    if (is.null(k)) character() else k[k %in% live]
  }
  weight_of <- function(id) { w <- .num(nodes[[id]]$weight); if (is.finite(w)) w else 1 }
  n <- nrow(data)
  memo <- list()
  visiting <- character()
  eval_node <- function(id) {
    if (!is.null(memo[[id]])) return(memo[[id]])
    if (id %in% visiting) return(rep(NA_real_, n)) # a cycle is undetermined, as in the tool
    visiting <<- c(visiting, id)
    nd <- nodes[[id]]
    v <- rep(NA_real_, n)
    if (identical(nd$kind, "data")) {
      m <- nd$metric
      if (!is.null(m) && m %in% names(data)) {
        raw <- suppressWarnings(as.numeric(data[[m]]))
        raw[!is.finite(raw)] <- NA_real_
        zc <- model$zoneCalibration[[m]]
        if (!is.null(declared[[m]])) {
          v <- erc_truth_from_scale(declared[[m]], raw)
        } else {
          if (!is.null(model$calibration[[m]])) v <- erc_curve_truth(raw, model$calibration[[m]])
          # no ramp: undetermined, not a guess
          if (!is.null(zkey) && length(zc)) {
            # Rows in a zone with its own ramp for this metric are scored on it.
            for (k in names(zc)) {
              w <- which(!is.na(zkey) & zkey == k)
              if (length(w)) v[w] <- erc_curve_truth(raw[w], zc[[k]])
            }
          }
        }
      }
    } else {
      kids <- kids_of(id)
      V <- if (length(kids)) do.call(cbind, lapply(kids, eval_node)) else matrix(NA_real_, n, 0)
      V <- matrix(V, nrow = n)
      op <- if (is.null(nd$op)) "UNION" else nd$op
      v <- .combine(op, V, vapply(kids, weight_of, numeric(1)), .param_of(op, .num(nd$param)))
    }
    visiting <<- setdiff(visiting, id)
    memo[[id]] <<- v
    v
  }
  ids <- unique(c(model$rootId, live))
  ids <- ids[ids %in% live]
  out <- as.data.frame(lapply(setNames(ids, ids), eval_node), check.names = FALSE)
  out
}

#' Truths as 0-100 scores (NA stays NA), rounded to `digits`.
erc_points <- function(truth, digits = 2) {
  as.data.frame(lapply(truth, function(t) round((t + 1) * 50, digits)), check.names = FALSE)
}
