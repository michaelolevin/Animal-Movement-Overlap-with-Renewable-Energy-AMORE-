library("move2")
library("sf")
library("dplyr")
library("purrr")
library("rmarkdown")

# ---------------------------------------------------------------------------
# CONFIG: bundled auxiliary files (MoveApps providedAppFiles, see appspec.json)
# ---------------------------------------------------------------------------
# All three are the SAME prepared files the AMORE Catalog workflow uses, so a
# MoveApp run and a catalog run give identical numbers for the same data:
#   gmseus_arrays   gmseus_arrays_2025_v2_1.gpkg   (GM-SEUS solar arrays, Conus Albers)
#   uswtdb_turbines uswtdb_V9_1_20260928.gpkg      (USWTDB wind turbines, Conus Albers)
#   us_region       us_analysis_region.gpkg        (US land + EEZ, lon/lat; the clip region)
GMSEUS_AUX_SETTING_ID <- "gmseus_arrays"
USWTDB_AUX_SETTING_ID <- "uswtdb_turbines"
REGION_AUX_SETTING_ID <- "us_region"

# Working CRS for all buffering/distance maths: NAD83 / Conus Albers (as the
# catalog workflow). Alaska and Hawaii are distorted somewhat in this CRS; this
# is accepted and matches the catalog.
WORKING_CRS <- 5070

# Sensor tiers (same as the catalog workflow, R/config.R). Anything not listed as
# primary or flagged (bird-ring, natural-mark, solar-geolocator, sigfox-geolocation)
# is excluded.
SENSORS_PRIMARY <- c("gps", "gnss", "atlas-geolocation", "geolocation-api")
SENSORS_FLAGGED <- c("acoustic-telemetry", "radio-transmitter", "argos-doppler-shift")

# Movebank sensor_type_id -> external_id
sensor_id_lookup <- c(
  "397"        = "bird-ring",
  "653"        = "gps",
  "673"        = "radio-transmitter",
  "82798"      = "argos-doppler-shift",
  "2365682"    = "natural-mark",
  "3886361"    = "solar-geolocator",
  "1239574236" = "acoustic-telemetry",
  "2299894820" = "sigfox-geolocation",
  "3090218812" = "geolocation-api",
  "3090218818" = "gnss",
  "4342918458" = "atlas-geolocation"
)

# Logging wrappers so the code shared with the catalog workflow (which uses
# log_info/log_warn/log_error) runs unchanged on the MoveApps SDK logger.
log_info  <- function(...) logger.info(paste0(...))
log_warn  <- function(...) logger.warn(paste0(...))
log_error <- function(...) logger.error(paste0(...))

# Setting helper: MoveApps may pass NULL/NA for an unset checkbox
flag_setting <- function(x, default) {
  if (is.null(x) || length(x) == 0 || is.na(x[1])) default else isTRUE(x[1])
}

# ---------------------------------------------------------------------------
# MAIN ENTRY POINT
# ---------------------------------------------------------------------------

rFunction <- function(data,
                       sdk,
                       buffer_distance_m = 1000,
                       include_wind = TRUE,
                       include_solar = TRUE,
                       clip_to_us = TRUE,
                       sensor_filter_enabled = TRUE,
                       mix_flagged_with_primary = FALSE,
                       enable_thinning = FALSE,
                       thinning_max_locations = 20000,
                       include_height_analysis = TRUE,
                       min_locations = NA_real_,
                       min_duration_days = NA_real_,
                       max_fix_interval_hours = NA_real_,
                       solar_assumed_panel_height_m = 3,
                       ...) {

  logger.info("Starting Renewable Energy Infrastructure Overlap App")
  logger.info(paste("Buffer distance:", buffer_distance_m, "m"))

  # integer64 IDs need bit64 loaded for as.character() to give digits, not garbage
  requireNamespace("bit64", quietly = TRUE)

  cfg <- list(
    clip_to_us               = flag_setting(clip_to_us, TRUE),
    sensor_filter_enabled    = flag_setting(sensor_filter_enabled, TRUE),
    mix_flagged_with_primary = flag_setting(mix_flagged_with_primary, FALSE),
    sensors_primary          = SENSORS_PRIMARY,
    sensors_flagged          = SENSORS_FLAGGED
  )
  include_wind            <- flag_setting(include_wind, TRUE)
  include_solar           <- flag_setting(include_solar, TRUE)
  include_height_analysis <- flag_setting(include_height_analysis, TRUE)
  logger.info(paste0("Clip to US region: ", cfg$clip_to_us, "; sensor filter: ", cfg$sensor_filter_enabled,
                     " (mix flagged with primary: ", cfg$mix_flagged_with_primary, ")"))

  track_data_tbl <- tryCatch(move2::mt_track_data(data), error = function(e) NULL)

  study_name <- tryCatch({
    candidates <- c("study_name", "study", "name")
    found <- intersect(candidates, names(track_data_tbl))
    if (length(found) > 0) as.character(unique(track_data_tbl[[found[1]]])[1]) else NA_character_
  }, error = function(e) NA_character_)

  study_id <- tryCatch({
    if (!is.null(track_data_tbl) && "study_id" %in% names(track_data_tbl)) {
      as.character(unique(track_data_tbl$study_id)[1])
    } else NA_character_
  }, error = function(e) NA_character_)

  # Per-track taxon, pulled from Movebank's standard reference-data columns.
  track_taxa <- tryCatch({
    tid_col <- move2::mt_track_id_column(data)
    taxon_candidates <- c("taxon_canonical_name", "individual_taxon_canonical_name",
                           "taxon_ids", "individual_taxon", "taxon")
    taxon_col <- intersect(taxon_candidates, names(track_data_tbl))

    if (length(taxon_col) == 0) {
      logger.warn("No recognized taxon column found in track data; taxon will be NA")
      tibble::tibble(track_id = as.character(track_data_tbl[[tid_col]]), taxon = NA_character_)
    } else {
      tibble::tibble(track_id = as.character(track_data_tbl[[tid_col]]),
                      taxon = as.character(track_data_tbl[[taxon_col[1]]]))
    }
  }, error = function(e) {
    logger.warn(paste("Could not extract taxon metadata:", conditionMessage(e)))
    tibble::tibble(track_id = character(0), taxon = character(0))
  })

  data_sf <- sf::st_as_sf(data)

  # Filter out locations with missing/empty coordinates before anything else
  n_locations_raw <- nrow(data_sf)
  empty_idx <- sf::st_is_empty(data_sf)
  if (any(empty_idx)) {
    logger.warn(paste0(
      sum(empty_idx), " of ", n_locations_raw,
      " location(s) have missing/empty coordinates and were excluded"
    ))
    data_sf <- data_sf[!empty_idx, ]
  }

  # Bundled reference layers (all prepared in the working CRS / lon-lat; see CONFIG).
  # A missing file is a hard error: silently running without a layer would report
  # "no overlap" for everything.
  region    <- if (cfg$clip_to_us) load_us_region() else NULL
  solar_all <- if (include_solar)  load_gmseus()    else NULL
  wind_all  <- if (include_wind)   load_uswtdb()    else NULL

  track_ids <- unique(as.character(move2::mt_track_id(data_sf)))
  n_tracks <- length(track_ids)
  logger.info(paste("Processing", n_tracks, "track(s)"))
  all_track_ids <- as.character(move2::mt_track_id(data_sf))

  track_outputs <- purrr::imap(track_ids, function(tid, i) {
    logger.info(paste0("Processing track ", i, " of ", n_tracks, " (", tid, ")"))
    taxon_i <- track_taxa$taxon[match(tid, track_taxa$track_id)]
    tryCatch(
      analyze_track(
        track_sf = data_sf[all_track_ids == tid, ], track_id = tid, study_id = study_id,
        study_name = study_name, taxon = taxon_i,
        wind_all = wind_all, solar_all = solar_all, region = region, cfg = cfg,
        buffer_distance_m = buffer_distance_m, enable_thinning = enable_thinning,
        thinning_max_locations = thinning_max_locations,
        include_height_analysis = include_height_analysis,
        panel_height_m = solar_assumed_panel_height_m
      ),
      error = function(e) {
        logger.error(paste0("Track ", tid, " failed and is omitted from the results: ", conditionMessage(e)))
        NULL
      }
    )
  })
  track_outputs <- purrr::compact(track_outputs)

  track_results <- purrr::map_dfr(track_outputs, "summary")
  height_points <- purrr::map_dfr(track_outputs, "height_points")
  map_list <- purrr::compact(purrr::map(track_outputs, "map_points"))
  track_points_map <- if (length(map_list) > 0) do.call(rbind, map_list) else NULL

  # -------------------------------------------------------------------------
  # Write standardized CSV artifact (one row per track; stacks into the catalog)
  # -------------------------------------------------------------------------
  csv_artifact_path <- appArtifactPath("renewable_overlap_summary.csv")
  utils::write.csv(track_results, file = csv_artifact_path, row.names = FALSE)
  logger.info(paste("Wrote artifact:", csv_artifact_path))

  # -------------------------------------------------------------------------
  # Render narrative PDF artifact
  # -------------------------------------------------------------------------
  # The CSV summary artefact above is the primary output of this App. The
  # PDF report is a secondary, human-readable artefact; if it fails to
  # render (typically because of a missing LaTeX package on the host
  # image), we log the error but do not fail the App run.
  tryCatch({
    # Every LaTeX package the report template needs is baked into the
    # Docker image (see Dockerfile). Disabling tinytex's automatic package
    # install makes a missing package fail fast with a clear error.
    options(tinytex.install_packages = FALSE)

    report_template_path <- resolve_app_file("report_template")
    if (is.na(report_template_path) || !file.exists(report_template_path)) {
      stop(paste0(
        "report_template auxiliary file not found",
        if (!is.na(report_template_path)) paste0(" at '", report_template_path, "'") else "",
        ". Confirm data/auxiliary/user-files/provided-app-files/report_template/ ",
        "contains exactly one file (report_template.Rmd), and that it's ",
        "declared under providedAppFiles in appspec.json."
      ))
    }

    pdf_artifact_path <- appArtifactPath("renewable_overlap_report.pdf")

    rmarkdown::render(
      input       = report_template_path,
      output_file = basename(pdf_artifact_path),
      output_dir  = dirname(pdf_artifact_path),
      intermediates_dir = getwd(),
      params      = list(
        study_name    = study_name,
        track_results = track_results,
        track_points  = track_points_map,
        wind_pts      = wind_all,
        solar_polys   = solar_all,
        buffer_distance_m = buffer_distance_m,
        height_points = height_points,
        min_locations = min_locations,
        min_duration_days = min_duration_days,
        max_fix_interval_hours = max_fix_interval_hours
      ),
      envir = new.env(),
      quiet = TRUE
    )
    logger.info(paste("Wrote artifact:", pdf_artifact_path))
  }, error = function(e) {
    logger.error(paste(
      "PDF rendering failed:", conditionMessage(e),
      "-- CSV summary artefact was still written and is the primary output."
    ))
  })

  # Pass tracking data through unchanged to the next App in the workflow
  return(data)
}

# ---------------------------------------------------------------------------
# ONE TRACK (same order of operations as the catalog workflow's analyze_track_file):
#   (1) clip to the US analysis region, (2) sensor filter, (3) overlap metrics.
# n_locations + n_locations_sensor_dropped + n_locations_outside_us = fixes on file.
# ---------------------------------------------------------------------------
analyze_track <- function(track_sf, track_id, study_id, study_name, taxon,
                          wind_all, solar_all, region, cfg, buffer_distance_m,
                          enable_thinning, thinning_max_locations,
                          include_height_analysis, panel_height_m) {

  cres <- clip_to_us_region(track_sf, region, cfg)
  dsf  <- cres$data
  sres <- filter_by_sensor(dsf, cfg)
  dsf  <- sres$data

  hf <- list(field = NA_character_, is_agl = NA)
  if (include_height_analysis) hf <- detect_height_field(names(dsf))

  height_points <- NULL
  map_points <- NULL

  if (nrow(dsf) == 0) {
    out <- empty_track_summary(study_name, track_id)
    out$n_locations <- 0L
  } else {
    data_proj <- sf::st_transform(dsf, WORKING_CRS)

    # Infrastructure near this track for the within-buffer tests; the full
    # national layers are used for the nearest-distance metrics
    wind_local  <- if (!is.null(wind_all))  infra_near_track(wind_all,  data_proj, buffer_distance_m) else NULL
    solar_local <- if (!is.null(solar_all)) infra_near_track(solar_all, data_proj, buffer_distance_m) else NULL

    res <- summarize_track(
      track_pts = data_proj, track_id = track_id, study_name = study_name,
      wind_pts = wind_local, solar_polys = solar_local,
      buffer_distance_m = buffer_distance_m,
      enable_thinning = enable_thinning, thinning_max_locations = thinning_max_locations,
      height_field = hf$field, height_is_agl = hf$is_agl, panel_height_m = panel_height_m,
      wind_full = wind_all, solar_full = solar_all
    )
    out <- res$summary
    height_points <- res$height_points

    # Extra columns for mapping/filtering (WGS84), as in the catalog
    wgs <- sf::st_transform(data_proj, 4326)
    bb <- sf::st_bbox(wgs)
    ctr <- colMeans(sf::st_coordinates(wgs)[, c("X", "Y"), drop = FALSE], na.rm = TRUE)
    out$centroid_lon <- unname(ctr["X"])
    out$centroid_lat <- unname(ctr["Y"])
    out$bbox_xmin <- unname(bb["xmin"]); out$bbox_ymin <- unname(bb["ymin"])
    out$bbox_xmax <- unname(bb["xmax"]); out$bbox_ymax <- unname(bb["ymax"])

    # Lightweight, chronologically ordered points for the report's map, with the
    # segment id so lines can be broken at excursions outside the US
    thin <- thin_points_for_overlap(wgs, max_locations = 1000)
    seg <- if ("amore_segment" %in% names(thin)) thin$amore_segment else rep(1L, nrow(thin))
    map_points <- sf::st_sf(track_id = as.character(track_id), segment = as.integer(seg),
                            geometry = sf::st_geometry(thin))
  }

  out$study_id <- as.character(study_id)
  out$taxon <- taxon
  out$buffer_distance_m <- buffer_distance_m
  out$source_file <- NA_character_

  # AMORE filter columns (sensor, then US clip), appended after the MoveApp ones
  out <- dplyr::bind_cols(out, sres$info, cres$info)
  out <- dplyr::relocate(out, study_id, study_name, track_id, taxon)

  list(summary = out, height_points = height_points, map_points = map_points)
}

# ---------------------------------------------------------------------------
# HELPERS shared verbatim with the AMORE Catalog workflow (R/overlap.R,
# R/infrastructure.R). Keep the two in step.
# ---------------------------------------------------------------------------

#' Replace missing-data sentinels (-9999 and similar) with NA in all numeric
#' columns. USWTDB and GM-SEUS both use -9999. NOTE: the MoveApp only sanitised
#' GM-SEUS year fields; USWTDB hub height / rotor diameter sentinels were left
#' in, which would corrupt rotor-swept-zone checks (hub_height - rotor/2 with
#' -9999 values). Doing it for every numeric column here avoids that.
sanitize_sentinels <- function(x, threshold = -9000) {
  geom_col <- attr(x, "sf_column")
  for (col in setdiff(names(x), geom_col)) {
    v <- x[[col]]
    if (is.numeric(v)) {
      v[!is.na(v) & v <= threshold] <- NA
      x[[col]] <- v
    }
  }
  x
}

#' Make geometries valid, keeping only the requested geometry family
repair_geometries <- function(x, keep = c("POLYGON", "POINT")) {
  keep <- match.arg(keep)
  bad <- !sf::st_is_valid(x) | sf::st_is_empty(x)
  if (any(bad)) {
    log_warn(sum(bad), " invalid/empty geometries found; repairing")
    x <- sf::st_make_valid(x)
    if (keep == "POLYGON") x <- sf::st_collection_extract(x, "POLYGON", warn = FALSE)
    x <- x[sf::st_is_valid(x) & !sf::st_is_empty(x), ]
  }
  x
}

#' Subset an infrastructure layer to features near a track (bounding box +
#' buffer). Used to keep within-distance tests fast; the full national layer
#' is still used for the nearest-distance metrics (always national).
infra_near_track <- function(infra, track_pts, buffer_distance_m) {
  if (is.null(infra) || nrow(infra) == 0 || nrow(track_pts) == 0) return(infra)
  bb <- sf::st_bbox(track_pts)
  win <- sf::st_as_sfc(bb)
  win <- sf::st_buffer(win, buffer_distance_m + 10)  # +10 m safety margin
  idx <- lengths(sf::st_intersects(infra, win)) > 0
  infra[idx, ]
}

#' Classify the temporal relationship between a track's date range and an
#' infrastructure item's operational year
classify_temporal_overlap <- function(track_start, track_end, operational_year) {
  if (is.na(operational_year)) return(NA_character_)
  op_start <- as.Date(sprintf("%d-01-01", operational_year))
  if (track_end < op_start) {
    "pre-operational"
  } else if (track_start >= op_start) {
    "post-operational"
  } else {
    "spanning"
  }
}

#' Thin a track's points for the overlap test only (optional escape hatch for
#' extremely high-frequency, long-duration tracks).
thin_points_for_overlap <- function(track_pts, max_locations) {
  n <- nrow(track_pts)
  if (n <= max_locations) return(track_pts)
  idx <- unique(floor(seq(1, n, length.out = max_locations)))
  track_pts[idx, ]
}

#' Identify distinct "visit bouts" to a buffer from chronologically sorted fixes
#' and their in-buffer status (distinguishes repeat visits from one long stay).
#' `segment` (optional, same length) marks stretches separated by excursions
#' outside the US analysis region; a bout never spans a segment change.
compute_visit_bouts <- function(in_buffer_sorted, timestamps_sorted, segment = NULL) {
  if (length(in_buffer_sorted) == 0 || !any(in_buffer_sorted)) {
    return(list(n_bouts = 0L, longest_hours = NA_real_))
  }

  idx_in <- which(in_buffer_sorted)
  # New bout at the first in-buffer fix, and at any in-buffer fix not
  # immediately preceded by the previous in-buffer fix.
  new_bout <- c(TRUE, diff(idx_in) > 1)
  if (!is.null(segment)) new_bout <- new_bout | c(TRUE, diff(segment[idx_in]) != 0)
  bout_id <- cumsum(new_bout)

  bout_durations_hours <- vapply(
    split(timestamps_sorted[idx_in], bout_id),
    function(t) as.numeric(difftime(max(t), min(t), units = "hours")),
    numeric(1)
  )

  list(n_bouts = length(bout_durations_hours), longest_hours = max(bout_durations_hours))
}

#' Per-fix distance to the nearest infrastructure feature (index-based, O(n log m))
nearest_stats <- function(track_pts, infra) {
  nearest_idx <- sf::st_nearest_feature(track_pts, infra)
  d <- suppressWarnings(as.numeric(
    sf::st_distance(track_pts, infra[nearest_idx, ], by_element = TRUE)
  ))
  dmin <- if (length(d) > 0) min(d, na.rm = TRUE) else NA_real_
  dmed <- if (length(d) > 0) stats::median(d, na.rm = TRUE) else NA_real_
  if (!is.finite(dmin)) dmin <- NA_real_
  if (!is.finite(dmed)) dmed <- NA_real_
  list(point_dist = d, min = dmin, median = dmed)
}

#' Shared overlap/distance/temporal-classification logic for one infrastructure
#' layer (wind points or solar polygons). See the MoveApp for the full rationale:
#'  - point-based overlap: fixes within the buffer (direct evidence)
#'  - track-based overlap: interpolated path within the buffer (inferred evidence);
#'    features caught only by the path are reported as "track only"
#'  - nearest distance: per-fix, via spatial index
#'  - heights only classified when height is true AGL (rotor-swept zone for wind,
#'    assumed panel height for solar)
#'
#' @param infra       infrastructure features used for within-buffer tests
#'                    (may be a local subset near the track)
#' @param infra_full  optional full layer used ONLY for nearest-distance metrics.
#'                    NULL => use `infra`.
summarize_infra_overlap <- function(track_pts, track_line, infra, buffer_distance_m,
                                    year_field, track_start, track_end, est_year_field = NULL,
                                    heights_m = NULL, height_is_agl = NULL,
                                    hub_height_field = NULL, rotor_diameter_field = NULL,
                                    panel_height_m = NULL, infra_full = NULL,
                                    timestamps = NULL) {
  empty <- list(overlaps = FALSE, n_overlap = 0L, nearest_dist_m = NA_real_,
                dist_median_m = NA_real_,
                temporal_relation = NA_character_, year_estimate_max_diff = NA_real_,
                n_pre = NA_integer_, n_post = NA_integer_, n_spanning = NA_integer_,
                n_fix_pre = NA_integer_, n_fix_post = NA_integer_, n_fix_unknown = NA_integer_,
                fix_timing = NA_character_,
                n_points_in_buffer = 0L, n_track_only = 0L,
                in_buffer_flags = logical(nrow(track_pts)),
                point_dist_m = rep(NA_real_, nrow(track_pts)),
                n_points_in_rotor_zone = NA_integer_,
                in_zone_flags = rep(NA, nrow(track_pts)),
                n_points_at_or_below_panel = NA_integer_,
                n_points_above_panel = NA_integer_,
                at_or_below_panel_flags = rep(NA, nrow(track_pts)),
                height_median_relative_to_panel_m = NA_real_,
                height_min_m = NA_real_, height_median_m = NA_real_, height_max_m = NA_real_)

  if (is.null(infra_full)) infra_full <- infra
  if (is.null(infra_full) || nrow(infra_full) == 0 || nrow(track_pts) == 0) return(empty)

  # Nearest-distance metrics (national or local depending on infra_full)
  nn <- nearest_stats(track_pts, infra_full)
  empty$nearest_dist_m <- nn$min
  empty$dist_median_m  <- nn$median
  empty$point_dist_m   <- nn$point_dist

  # Nothing within the search window => no overlap, but distances are still reported
  if (is.null(infra) || nrow(infra) == 0) return(empty)

  # Point-based evidence
  pts_within <- sf::st_is_within_distance(track_pts, infra, dist = buffer_distance_m)
  n_points_in_buffer <- sum(lengths(pts_within) > 0)
  point_infra_idx <- sort(unique(unlist(pts_within)))

  # Track-based evidence
  track_infra_idx <- integer(0)
  if (!is.null(track_line)) {
    line_within <- sf::st_is_within_distance(infra, track_line, dist = buffer_distance_m)
    track_infra_idx <- which(lengths(line_within) > 0)
  }

  n_track_only <- length(setdiff(track_infra_idx, point_infra_idx))

  overlap_idx <- union(point_infra_idx, track_infra_idx)
  hits <- infra[overlap_idx, ]
  n_overlap <- length(overlap_idx)

  temporal_relation <- NA_character_
  year_estimate_max_diff <- NA_real_
  n_pre <- n_post <- n_spanning <- NA_integer_

  if (n_overlap > 0 && year_field %in% names(hits)) {
    years <- suppressWarnings(as.integer(hits[[year_field]]))
    relations <- purrr::map_chr(years, ~classify_temporal_overlap(track_start, track_end, .x))
    relations <- relations[!is.na(relations)]
    if (length(relations) > 0) {
      temporal_relation <- if (length(unique(relations)) == 1) unique(relations) else "mixed"
      # Keep the per-class counts that the single label above collapses.
      # Basis: whole track date range vs each facility's operational year.
      n_pre      <- sum(relations == "pre-operational")
      n_post     <- sum(relations == "post-operational")
      n_spanning <- sum(relations == "spanning")
    }

    if (!is.null(est_year_field) && est_year_field %in% names(hits)) {
      years_est <- suppressWarnings(as.integer(hits[[est_year_field]]))
      diffs <- abs(years - years_est)
      diffs <- diffs[!is.na(diffs)]
      if (length(diffs) > 0) year_estimate_max_diff <- max(diffs)
    }
  }

  # --- Fix-level timing: when was the animal actually in the buffer? ---
  # For each in-buffer fix, find the EARLIEST operational year among the facilities
  # whose buffer contains it. The fix is "post-operational" if its year is >= that
  # year (some facility in range was already operating), else "pre-operational".
  # Facilities with an unknown year are ignored; fixes with no known year are
  # counted as unknown. Same 1 January convention as classify_temporal_overlap().
  # Path-only overlap has no in-buffer fixes, so it is NA here by design.
  n_fix_pre <- n_fix_post <- n_fix_unknown <- NA_integer_
  fix_timing <- NA_character_
  in_buf_idx <- which(lengths(pts_within) > 0)
  if (!is.null(timestamps) && length(in_buf_idx) > 0 && year_field %in% names(infra)) {
    yrs <- suppressWarnings(as.integer(infra[[year_field]]))
    first_op <- vapply(in_buf_idx, function(i) {
      y <- yrs[pts_within[[i]]]
      y <- y[!is.na(y)]
      if (length(y) == 0) NA_integer_ else min(y)
    }, integer(1))
    fix_year <- as.integer(format(timestamps[in_buf_idx], "%Y", tz = "UTC"))
    known <- !is.na(first_op) & !is.na(fix_year)
    n_fix_post    <- sum(known & fix_year >= first_op)
    n_fix_pre     <- sum(known & fix_year <  first_op)
    n_fix_unknown <- sum(!known)
    fix_timing <- if (n_fix_post > 0 && n_fix_pre > 0) "both"
                  else if (n_fix_post > 0) "post-operational"
                  else if (n_fix_pre > 0)  "pre-operational"
                  else NA_character_
  }

  # --- Height ---
  n_points_in_rotor_zone <- NA_integer_
  in_zone_flags <- rep(NA, nrow(track_pts))
  n_points_at_or_below_panel <- NA_integer_
  n_points_above_panel <- NA_integer_
  at_or_below_panel_flags <- rep(NA, nrow(track_pts))
  height_median_relative_to_panel_m <- NA_real_
  height_min_m <- NA_real_
  height_median_m <- NA_real_
  height_max_m <- NA_real_

  if (!is.null(heights_m)) {
    in_buffer_idx <- which(lengths(pts_within) > 0)
    valid_heights <- heights_m[in_buffer_idx]
    valid_heights <- valid_heights[!is.na(valid_heights)]

    if (length(valid_heights) > 0) {
      height_min_m <- min(valid_heights)
      height_median_m <- stats::median(valid_heights)
      height_max_m <- max(valid_heights)

      has_turbine_geometry <- !is.null(hub_height_field) && hub_height_field %in% names(infra) &&
        !is.null(rotor_diameter_field) && rotor_diameter_field %in% names(infra)
      has_assumed_panel_height <- !is.null(panel_height_m) && !is.na(panel_height_m)

      if (isTRUE(height_is_agl) && has_turbine_geometry) {
        # Is the fix's AGL height within hub_height +/- rotor_radius of ANY nearby
        # turbine? Unknown (NA) hub height/rotor diameter can't be classified.
        in_zone <- purrr::map_lgl(in_buffer_idx, function(i) {
          h <- heights_m[i]
          if (is.na(h)) return(FALSE)
          nearby_idx <- pts_within[[i]]
          if (length(nearby_idx) == 0) return(FALSE)
          nearby <- infra[nearby_idx, ]
          hh <- suppressWarnings(as.numeric(nearby[[hub_height_field]]))
          rd <- suppressWarnings(as.numeric(nearby[[rotor_diameter_field]]))
          any(h >= hh - rd / 2 & h <= hh + rd / 2, na.rm = TRUE)
        })
        n_points_in_rotor_zone <- sum(in_zone)
        in_zone_flags[in_buffer_idx] <- in_zone
      } else if (isTRUE(height_is_agl) && has_assumed_panel_height) {
        # Single assumed panel height (GM-SEUS has no per-array height). NA is
        # preserved so unclassifiable points stay out of both counts.
        at_or_below <- purrr::map_lgl(in_buffer_idx, function(i) {
          h <- heights_m[i]
          if (is.na(h)) return(NA)
          h <= panel_height_m
        })
        n_points_at_or_below_panel <- sum(at_or_below, na.rm = TRUE)
        n_points_above_panel <- sum(!at_or_below, na.rm = TRUE)
        at_or_below_panel_flags[in_buffer_idx] <- at_or_below
        height_median_relative_to_panel_m <- height_median_m - panel_height_m
      }
    }
  }

  list(
    overlaps = n_overlap > 0,
    n_overlap = n_overlap,
    nearest_dist_m = nn$min,
    dist_median_m = nn$median,
    temporal_relation = temporal_relation,
    year_estimate_max_diff = year_estimate_max_diff,
    n_pre = n_pre, n_post = n_post, n_spanning = n_spanning,
    n_fix_pre = n_fix_pre, n_fix_post = n_fix_post, n_fix_unknown = n_fix_unknown,
    fix_timing = fix_timing,
    n_points_in_buffer = n_points_in_buffer,
    n_track_only = n_track_only,
    in_buffer_flags = lengths(pts_within) > 0,
    point_dist_m = nn$point_dist,
    n_points_in_rotor_zone = n_points_in_rotor_zone,
    in_zone_flags = in_zone_flags,
    n_points_at_or_below_panel = n_points_at_or_below_panel,
    n_points_above_panel = n_points_above_panel,
    at_or_below_panel_flags = at_or_below_panel_flags,
    height_median_relative_to_panel_m = height_median_relative_to_panel_m,
    height_min_m = height_min_m,
    height_median_m = height_median_m,
    height_max_m = height_max_m
  )
}

#' One-row summary tibble for a track with no valid locations (all NA, same columns)
empty_track_summary <- function(study_name, track_id) {
  tibble::tibble(
    study_name = study_name, track_id = as.character(track_id),
    n_locations = 0L, track_start = as.Date(NA), track_end = as.Date(NA),
    duration_days = NA_real_, median_fix_interval_hours = NA_real_,
    n_days_monitored = NA_integer_,
    overlaps_wind = NA, n_turbines_overlap = NA_integer_,
    n_wind_points_in_buffer = NA_integer_, n_turbines_track_only = NA_integer_,
    pct_wind_points_in_buffer = NA_real_, pct_wind_days_in_buffer = NA_real_,
    n_wind_visit_bouts = NA_integer_, wind_longest_buffer_bout_hours = NA_real_,
    nearest_turbine_dist_m = NA_real_, wind_dist_median_m = NA_real_,
    wind_temporal_relation = NA_character_,
    wind_n_pre_operational = NA_integer_, wind_n_post_operational = NA_integer_,
    wind_n_spanning = NA_integer_, wind_n_fixes_pre_operational = NA_integer_,
    wind_n_fixes_post_operational = NA_integer_, wind_n_fixes_unknown_year = NA_integer_,
    wind_fix_timing = NA_character_,
    wind_height_field_used = NA_character_, wind_height_is_agl = NA,
    n_wind_points_in_rotor_zone = NA_integer_,
    wind_height_min_m = NA_real_, wind_height_median_m = NA_real_, wind_height_max_m = NA_real_,
    overlaps_solar = NA, n_solar_arrays_overlap = NA_integer_,
    n_solar_points_in_buffer = NA_integer_, n_solar_arrays_track_only = NA_integer_,
    pct_solar_points_in_buffer = NA_real_, pct_solar_days_in_buffer = NA_real_,
    n_solar_visit_bouts = NA_integer_, solar_longest_buffer_bout_hours = NA_real_,
    nearest_solar_dist_m = NA_real_, solar_dist_median_m = NA_real_,
    solar_temporal_relation = NA_character_,
    solar_n_pre_operational = NA_integer_, solar_n_post_operational = NA_integer_,
    solar_n_spanning = NA_integer_, solar_n_fixes_pre_operational = NA_integer_,
    solar_n_fixes_post_operational = NA_integer_, solar_n_fixes_unknown_year = NA_integer_,
    solar_fix_timing = NA_character_,
    solar_instYr_confidence_diff = NA_real_,
    solar_height_field_used = NA_character_, solar_height_is_agl = NA,
    solar_height_min_m = NA_real_, solar_height_median_m = NA_real_, solar_height_max_m = NA_real_,
    solar_assumed_panel_height_m = NA_real_,
    n_solar_points_at_or_below_panel_height = NA_integer_,
    n_solar_points_above_panel_height = NA_integer_,
    solar_height_median_relative_to_panel_m = NA_real_
  )
}

#' Compute overlap + exposure-intensity metrics for one track.
#'
#' `wind_pts` / `solar_polys` are the infrastructure used for within-buffer
#' tests (typically a local subset); `wind_full` / `solar_full` (optional) are
#' used only for nearest-distance metrics.
summarize_track <- function(track_pts, track_id, study_name, wind_pts, solar_polys,
                            buffer_distance_m, enable_thinning = FALSE,
                            thinning_max_locations = 5000, height_field = NA_character_,
                            height_is_agl = NA, panel_height_m = NA_real_,
                            wind_full = NULL, solar_full = NULL) {

  if (nrow(track_pts) == 0) {
    log_warn("Track ", track_id, " has zero valid locations after filtering; skipping")
    return(list(summary = empty_track_summary(study_name, track_id), height_points = NULL))
  }

  timestamps <- move2::mt_time(track_pts)
  n_locations <- nrow(track_pts)
  track_start <- as.Date(min(timestamps))
  track_end   <- as.Date(max(timestamps))
  duration_days <- as.numeric(difftime(track_end, track_start, units = "days"))

  fix_intervals_h <- as.numeric(diff(sort(timestamps)), units = "hours")
  median_fix_interval_h <- if (length(fix_intervals_h) > 0) stats::median(fix_intervals_h) else NA_real_

  # Quality metrics above use the full, unthinned track. Thinning (if enabled)
  # affects the point-based overlap test and the track line below.
  overlap_pts <- if (enable_thinning) {
    thin_points_for_overlap(track_pts, thinning_max_locations)
  } else {
    track_pts
  }

  # Sort chronologically once; track_line, days-monitored and bout detection
  # all depend on a consistent time order.
  overlap_pts <- overlap_pts[order(move2::mt_time(overlap_pts)), ]
  overlap_timestamps <- move2::mt_time(overlap_pts)

  n_days_monitored <- length(unique(as.Date(overlap_timestamps)))

  # Segments: stretches of fixes not separated by an excursion outside the US
  # analysis region (see clip_to_us_region). Without a clip it is one segment.
  seg <- if ("amore_segment" %in% names(overlap_pts)) {
    overlap_pts$amore_segment
  } else {
    rep(1L, nrow(overlap_pts))
  }

  # Chronological path as a line, BROKEN at excursions abroad so the path never
  # cuts straight across the US between the exit and re-entry fixes.
  # Each segment needs >= 2 points to form a line.
  crd <- sf::st_coordinates(overlap_pts)[, c("X", "Y"), drop = FALSE]
  line_mats <- lapply(split(seq_len(nrow(crd)), seg),
                      function(ix) if (length(ix) >= 2) crd[ix, , drop = FALSE] else NULL)
  line_mats <- Filter(Negate(is.null), unname(line_mats))
  track_line <- if (length(line_mats) > 0) {
    sf::st_sfc(sf::st_multilinestring(line_mats), crs = sf::st_crs(overlap_pts))
  } else {
    NULL
  }

  # Heights aligned 1:1 with overlap_pts
  heights_m <- NULL
  if (!is.na(height_field) && height_field %in% names(overlap_pts)) {
    heights_m <- suppressWarnings(as.numeric(sf::st_drop_geometry(overlap_pts)[[height_field]]))
  }

  # --- Wind ---
  wind_overlap <- summarize_infra_overlap(
    overlap_pts, track_line, wind_pts, buffer_distance_m, year_field = "p_year",
    track_start = track_start, track_end = track_end,
    heights_m = heights_m, height_is_agl = height_is_agl,
    hub_height_field = "t_hh", rotor_diameter_field = "t_rd",
    infra_full = wind_full, timestamps = overlap_timestamps
  )

  # --- Solar ---
  solar_overlap <- summarize_infra_overlap(
    overlap_pts, track_line, solar_polys, buffer_distance_m, year_field = "instYr",
    track_start = track_start, track_end = track_end,
    est_year_field = "instYrEst",
    heights_m = heights_m, height_is_agl = height_is_agl,
    panel_height_m = panel_height_m,
    infra_full = solar_full, timestamps = overlap_timestamps
  )

  # --- Days-in-buffer and visit-bout metrics ---
  n_points_tested <- nrow(overlap_pts)

  wind_days_in_buffer <- length(unique(as.Date(overlap_timestamps[wind_overlap$in_buffer_flags])))
  wind_bouts <- compute_visit_bouts(wind_overlap$in_buffer_flags, overlap_timestamps, seg)

  solar_days_in_buffer <- length(unique(as.Date(overlap_timestamps[solar_overlap$in_buffer_flags])))
  solar_bouts <- compute_visit_bouts(solar_overlap$in_buffer_flags, overlap_timestamps, seg)

  pct_wind_points_in_buffer <- if (n_points_tested > 0) 100 * wind_overlap$n_points_in_buffer / n_points_tested else NA_real_
  pct_solar_points_in_buffer <- if (n_points_tested > 0) 100 * solar_overlap$n_points_in_buffer / n_points_tested else NA_real_
  pct_wind_days_in_buffer <- if (n_days_monitored > 0) 100 * wind_days_in_buffer / n_days_monitored else NA_real_
  pct_solar_days_in_buffer <- if (n_days_monitored > 0) 100 * solar_days_in_buffer / n_days_monitored else NA_real_

  summary_row <- tibble::tibble(
    study_name = study_name,
    track_id = as.character(track_id),
    n_locations = n_locations,
    track_start = track_start,
    track_end = track_end,
    duration_days = duration_days,
    median_fix_interval_hours = median_fix_interval_h,
    n_days_monitored = n_days_monitored,
    overlaps_wind = wind_overlap$overlaps,
    n_turbines_overlap = wind_overlap$n_overlap,
    n_wind_points_in_buffer = wind_overlap$n_points_in_buffer,
    n_turbines_track_only = wind_overlap$n_track_only,
    pct_wind_points_in_buffer = pct_wind_points_in_buffer,
    pct_wind_days_in_buffer = pct_wind_days_in_buffer,
    n_wind_visit_bouts = wind_bouts$n_bouts,
    wind_longest_buffer_bout_hours = wind_bouts$longest_hours,
    nearest_turbine_dist_m = wind_overlap$nearest_dist_m,
    wind_dist_median_m = wind_overlap$dist_median_m,
    wind_temporal_relation = wind_overlap$temporal_relation,
    wind_n_pre_operational = wind_overlap$n_pre,
    wind_n_post_operational = wind_overlap$n_post,
    wind_n_spanning = wind_overlap$n_spanning,
    wind_n_fixes_pre_operational = wind_overlap$n_fix_pre,
    wind_n_fixes_post_operational = wind_overlap$n_fix_post,
    wind_n_fixes_unknown_year = wind_overlap$n_fix_unknown,
    wind_fix_timing = wind_overlap$fix_timing,
    wind_height_field_used = if (!is.null(heights_m)) height_field else NA_character_,
    wind_height_is_agl = if (!is.null(heights_m)) height_is_agl else NA,
    n_wind_points_in_rotor_zone = wind_overlap$n_points_in_rotor_zone,
    wind_height_min_m = wind_overlap$height_min_m,
    wind_height_median_m = wind_overlap$height_median_m,
    wind_height_max_m = wind_overlap$height_max_m,
    overlaps_solar = solar_overlap$overlaps,
    n_solar_arrays_overlap = solar_overlap$n_overlap,
    n_solar_points_in_buffer = solar_overlap$n_points_in_buffer,
    n_solar_arrays_track_only = solar_overlap$n_track_only,
    pct_solar_points_in_buffer = pct_solar_points_in_buffer,
    pct_solar_days_in_buffer = pct_solar_days_in_buffer,
    n_solar_visit_bouts = solar_bouts$n_bouts,
    solar_longest_buffer_bout_hours = solar_bouts$longest_hours,
    nearest_solar_dist_m = solar_overlap$nearest_dist_m,
    solar_dist_median_m = solar_overlap$dist_median_m,
    solar_temporal_relation = solar_overlap$temporal_relation,
    solar_n_pre_operational = solar_overlap$n_pre,
    solar_n_post_operational = solar_overlap$n_post,
    solar_n_spanning = solar_overlap$n_spanning,
    solar_n_fixes_pre_operational = solar_overlap$n_fix_pre,
    solar_n_fixes_post_operational = solar_overlap$n_fix_post,
    solar_n_fixes_unknown_year = solar_overlap$n_fix_unknown,
    solar_fix_timing = solar_overlap$fix_timing,
    solar_instYr_confidence_diff = solar_overlap$year_estimate_max_diff,
    solar_height_field_used = if (!is.null(heights_m)) height_field else NA_character_,
    solar_height_is_agl = if (!is.null(heights_m)) height_is_agl else NA,
    solar_height_min_m = solar_overlap$height_min_m,
    solar_height_median_m = solar_overlap$height_median_m,
    solar_height_max_m = solar_overlap$height_max_m,
    solar_assumed_panel_height_m = if (!is.null(heights_m) && isTRUE(height_is_agl) &&
                                       !is.na(panel_height_m)) panel_height_m else NA_real_,
    n_solar_points_at_or_below_panel_height = solar_overlap$n_points_at_or_below_panel,
    n_solar_points_above_panel_height = solar_overlap$n_points_above_panel,
    solar_height_median_relative_to_panel_m = solar_overlap$height_median_relative_to_panel_m
  )

  # Per-point height/distance detail (only when a usable height column exists).
  # Not persisted by default (large); returned so callers can use it if wanted.
  height_points <- if (!is.null(heights_m)) {
    tibble::tibble(
      track_id = as.character(track_id),
      height_m = heights_m,
      height_is_agl = height_is_agl,
      wind_dist_m = wind_overlap$point_dist_m,
      wind_in_buffer = wind_overlap$in_buffer_flags,
      wind_in_rotor_zone = wind_overlap$in_zone_flags,
      solar_dist_m = solar_overlap$point_dist_m,
      solar_in_buffer = solar_overlap$in_buffer_flags,
      solar_at_or_below_panel = solar_overlap$at_or_below_panel_flags
    ) %>%
      dplyr::filter(!is.na(height_m))
  } else {
    NULL
  }

  list(summary = summary_row, height_points = height_points)
}

#' Detect which height column (if any) a track's data has. Priority follows
#' Movebank's vocabulary: true AGL first; MSL/ellipsoid are informational only.
#' height_raw is deliberately excluded (free-text, study-specific).
detect_height_field <- function(data_cols) {
  if ("height_above_ground_level" %in% data_cols) {
    return(list(field = "height_above_ground_level", is_agl = TRUE))
  }
  other <- intersect(c("height_above_mean_sea_level", "height_above_ellipsoid"), data_cols)
  if (length(other) > 0) return(list(field = other[1], is_agl = FALSE))
  list(field = NA_character_, is_agl = NA)
}

#' Map raw sensor_type_id values (numeric IDs or external_id strings) to
#' external_id names and tiers. Unrecognized/missing IDs are named "unknown"
#' and treated as flagged, never silently accepted or silently dropped.
classify_sensors <- function(sensor_raw, cfg) {
  # integer64 IDs need bit64 loaded for as.character() to give digits, not garbage
  if (inherits(sensor_raw, "integer64")) requireNamespace("bit64", quietly = TRUE)
  s <- trimws(as.character(sensor_raw))
  name <- unname(sensor_id_lookup[s])                      # numeric-ID match
  # name / external_id match: "Argos Doppler Shift", "argos-doppler-shift" -> same key
  norm <- tolower(gsub("[[:space:]_]+", "-", s))
  by_name <- !is.na(norm) & norm %in% sensor_id_lookup
  name[is.na(name) & by_name] <- norm[is.na(name) & by_name]
  name[is.na(name)] <- "unknown"
  tier <- dplyr::case_when(
    name %in% cfg$sensors_primary ~ "primary",
    name %in% cfg$sensors_flagged | name == "unknown" ~ "flagged",
    TRUE ~ "excluded"
  )
  list(name = name, tier = tier)
}

#' Keep only fixes inside the US analysis region. Fixes are sorted by time and
#' tagged with `amore_segment`: fixes sharing a segment id were NOT separated by
#' an out-of-region fix. summarize_track() uses it to break the track line and
#' the visit bouts at excursions abroad (otherwise the line would cut straight
#' across the US between the exit and re-entry points).
#'
#' @param region single lon/lat geometry from load_us_region()
#' @return list(data = clipped, info = one-row tibble of clip columns)
clip_to_us_region <- function(data_sf, region, cfg) {
  blank <- tibble::tibble(region_flag = NA_character_, n_locations_outside_us = NA_integer_,
                          pct_locations_in_us = NA_real_)
  if (!isTRUE(cfg$clip_to_us)) return(list(data = data_sf, info = blank))
  if (is.null(region)) stop("cfg$clip_to_us is TRUE but no US region was supplied.", call. = FALSE)

  if (nrow(data_sf) == 0) {
    return(list(data = data_sf,
                info = tibble::tibble(region_flag = "no_us_locations", n_locations_outside_us = 0L,
                                      pct_locations_in_us = NA_real_)))
  }

  pts <- if (isTRUE(sf::st_crs(data_sf) == sf::st_crs(region))) data_sf else
    sf::st_transform(data_sf, sf::st_crs(region))
  in_us <- lengths(sf::st_intersects(pts, region)) > 0

  ord <- order(move2::mt_time(data_sf))
  data_sf <- data_sf[ord, ]
  in_us   <- in_us[ord]
  run_id  <- cumsum(c(TRUE, diff(as.integer(in_us)) != 0))

  kept <- data_sf[in_us, ]
  if (nrow(kept) > 0) kept$amore_segment <- run_id[in_us]

  list(
    data = kept,
    info = tibble::tibble(
      region_flag = if (!any(in_us)) "no_us_locations" else if (all(in_us)) "in_us_only" else "partly_outside_us",
      n_locations_outside_us = sum(!in_us),
      pct_locations_in_us = 100 * mean(in_us)
    )
  )
}

#' Drop fixes from sensors that don't meet the resolution criteria and
#' summarise what happened (one-row tibble, appended to the catalog row).
filter_by_sensor <- function(data_sf, cfg) {
  blank <- tibble::tibble(sensor_quality_flag = NA_character_, sensor_types_used = NA_character_,
                          sensor_types_dropped = NA_character_, n_locations_sensor_dropped = NA_integer_)
  if (!isTRUE(cfg$sensor_filter_enabled)) return(list(data = data_sf, info = blank))
  # Everything was clipped away (or the file was empty): not a sensor problem, so
  # don't label it "none_accepted". Script 04 removes these via region_flag.
  if (nrow(data_sf) == 0 && isTRUE(cfg$clip_to_us)) return(list(data = data_sf, info = blank))

  raw <- if ("sensor_type_id" %in% names(data_sf)) data_sf$sensor_type_id else rep(NA, nrow(data_sf))
  cls <- classify_sensors(raw, cfg)

  has_primary <- any(cls$tier == "primary")
  keep <- cls$tier == "primary" |
    (cls$tier == "flagged" & (isTRUE(cfg$mix_flagged_with_primary) || !has_primary))

  collapse <- function(x) if (length(x) == 0) NA_character_ else paste(sort(unique(x)), collapse = ";")
  kept_tiers <- unique(cls$tier[keep])
  flag <- if (!any(keep)) {
    "none_accepted"
  } else if (length(kept_tiers) == 2) {
    "mixed"
  } else if (kept_tiers == "primary") {
    "high_resolution"
  } else {
    "coarse_flagged"
  }

  list(
    data = data_sf[keep, ],
    info = tibble::tibble(
      sensor_quality_flag        = flag,
      sensor_types_used          = collapse(cls$name[keep]),
      sensor_types_dropped       = collapse(cls$name[!keep]),
      n_locations_sensor_dropped = sum(!keep)
    )
  )
}


# ---------------------------------------------------------------------------
# BUNDLED LAYERS (MoveApps-specific loading; processing identical to the catalog)
# ---------------------------------------------------------------------------

#' Resolve a providedAppFiles settingId to a single file path.
resolve_app_file <- function(setting_id) {
  path <- getAuxiliaryFilePath(setting_id)
  if (is.na(path) || !nzchar(path)) return(NA_character_)

  if (dir.exists(path)) {
    candidates <- list.files(path, full.names = TRUE)
    candidates <- candidates[!grepl("^\\.", basename(candidates))]
    if (length(candidates) == 0) return(NA_character_)
    if (length(candidates) > 1) {
      logger.warn(paste0(
        "providedAppFiles folder for '", setting_id, "' contains more than ",
        "one non-hidden file; using the first one found (", basename(candidates[1]), ")."
      ))
    }
    return(candidates[1])
  }

  path
}

#' Resolve a bundled file or stop with an actionable message.
require_app_file <- function(setting_id, what, from_dir) {
  p <- tryCatch(resolve_app_file(setting_id), error = function(e) NA_character_)
  if (is.na(p) || !file.exists(p)) {
    stop(paste0("Bundled ", what, " ('", setting_id, "') not found. Confirm ",
                "data/auxiliary/user-files/provided-app-files/", from_dir,
                "/ contains exactly one file and that it is declared under providedAppFiles in appspec.json."),
         call. = FALSE)
  }
  p
}

#' Load the bundled GM-SEUS solar arrays (prepared by the catalog's
#' prepare_gmseus(): sentinels -> NA, geometries repaired, Conus Albers).
load_gmseus <- function() {
  p <- require_app_file(GMSEUS_AUX_SETTING_ID, "GM-SEUS auxiliary file", GMSEUS_AUX_SETTING_ID)
  x <- sf::st_read(p, quiet = TRUE)
  if (nrow(x) == 0) stop("Bundled GM-SEUS file has no features.", call. = FALSE)
  x <- sanitize_sentinels(x)
  x <- repair_geometries(x, "POLYGON")
  if (is.na(sf::st_crs(x)) || sf::st_crs(x) != sf::st_crs(WORKING_CRS)) x <- sf::st_transform(x, WORKING_CRS)
  log_info("Loaded ", nrow(x), " solar array(s) from the bundled GM-SEUS file")
  x
}

#' Load the bundled USWTDB wind turbines (prepared by the catalog's
#' prepare_uswtdb(): sentinels -> NA, geometries repaired, Conus Albers).
load_uswtdb <- function() {
  p <- require_app_file(USWTDB_AUX_SETTING_ID, "USWTDB auxiliary file", USWTDB_AUX_SETTING_ID)
  x <- sf::st_read(p, quiet = TRUE)
  if (nrow(x) == 0) stop("Bundled USWTDB file has no features.", call. = FALSE)
  x <- sanitize_sentinels(x)
  x <- repair_geometries(x, "POINT")
  if (is.na(sf::st_crs(x)) || sf::st_crs(x) != sf::st_crs(WORKING_CRS)) x <- sf::st_transform(x, WORKING_CRS)
  log_info("Loaded ", nrow(x), " wind turbine(s) from the bundled USWTDB file")
  x
}

#' Load the bundled US analysis region (US land + EEZ) as one lon/lat geometry.
load_us_region <- function() {
  p <- require_app_file(REGION_AUX_SETTING_ID, "US analysis region file", REGION_AUX_SETTING_ID)
  x <- sf::st_union(sf::st_geometry(sf::st_read(p, quiet = TRUE)))
  if (is.na(sf::st_crs(x)) || sf::st_crs(x) != sf::st_crs(4326)) x <- sf::st_transform(x, 4326)
  log_info("Loaded the US analysis region")
  x
}
