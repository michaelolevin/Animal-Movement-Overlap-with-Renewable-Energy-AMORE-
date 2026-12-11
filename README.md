# AMORE: Animal Movement Overlap with Renewable Energy

MoveApps

Github repository: *https://github.com/michaelolevin/Animal-Movement-Overlap-with-Renewable-Energy-AMORE-.git*

## Description

MoveApp that screens animal movement datasets hosted on Movebank for their
spatio-temporal overlap with U.S. wind and solar energy infrastructure, and
flags tracks that may be good candidates for follow-up analyses of that
infrastructure's impacts on animal movement.

## Documentation

For the movement data associated with each individual tracked in the input
dataset, this MoveApp:

1. Clips locations to the **US analysis region** (US land plus the US
   Exclusive Economic Zone, so offshore turbines are covered) and, per fix,
   keeps only locations from sensor types suited to a 1 km-scale overlap test
   (GPS-type sensors; coarse sensors such as Argos or geolocators are
   dropped unless the settings say otherwise). Both steps are on by default
   and are reported per track (see *Settings*).
2. Checks for spatial overlap (within a configurable buffer distance)
   with wind turbines in the **U.S. Wind Turbine Database (USWTDB)** and
   solar arrays in the **Ground-Mounted Solar Energy in the US (GM-SEUS)**
   dataset, and reports how much of the track's exposure that represents
   (e.g. percent of tested fixes/days within the buffer, number and
   duration of distinct "visits" to the buffer, distances).
   Evidence is reported as **fix-based** (at least one recorded location in
   the buffer) or **path-only** (only the interpolated path between fixes
   passed through it), so the two are never conflated.
3. Where spatial overlap is found, classifies the tracking period relative to
   the infrastructure's operational year as `pre-operational`,
   `post-operational`, `spanning`, or `mixed` (i.e., movement data spans
   multiple facilities with different operational years).
   Timing is also classified per fix (counts of pre- and post-operational
   fixes in the buffer).
4. Reports data-quality metrics (number of locations, tracking duration,
   days monitored, median fix interval) for every track, without applying
   a fixed pass/fail threshold -- what counts as "enough" data for a
   follow-up impact analysis depends on the taxon and research question,
   so the App presents the metrics and leaves that judgment to the user.
5. Optionally (see *Height analysis* below) reports the height of locations
   near infrastructure, relative to a hazard-relevant reference: the wind
   rotor-swept zone for turbines, and a single assumed panel height for
   solar arrays (which have no per-array height field to look up the way
   turbines do).

The App does not modify the tracking data (see *Changes in output data*
below). It produces two artefacts (see *Artefacts* below) and passes the
input through unchanged to be acted upon by subsequent MoveApps in a
potential workflow.

### Application scope

#### Generality of App usability

This App was developed for any taxonomic group, as the overlap and data-
quality metrics it computes make no taxon-specific assumptions. The optional
height-relative-to-infrastructure analysis is most relevant for taxa that
fly (e.g. birds, bats), since it's meant to assess collision risk with
rotor-swept airspace (wind) or general flight-height behavior near ground-
mounted arrays (solar).

**Geographic scope:** this App is only applicable for datasets collected in
the **United States**, as both energy infrastructure datasets (USWTDB and
GM-SEUS) are U.S.-specific. GM-SEUS covers the contiguous US only. Locations
outside the US analysis region are excluded from the overlap test, and tracks
with no US locations stay in the output as a flagged row (see *Most common
errors* below).

#### Required data properties

The App works with any `move2::move2_loc` dataset with valid location
coordinates; there's no strict minimum fix rate or tracking duration
required to *run* the App. However:

- The App does not apply a fixed pass/fail data-quality threshold -- it
  reports metrics (location count, tracking duration, days monitored,
  median fix interval) for every track and leaves it to the App user to
  judge what counts as "enough" data for their taxon and research question
  (see *Data quality summary* under *Artefacts* below). Sparse or short
  tracks aren't excluded or flagged; their metrics will simply reflect
  that sparsity.
- The optional **height analysis** requires the input data to include one
  of Movebank's standard height fields (`height_above_ground_level`,
  `height_above_mean_sea_level`, or `height_above_ellipsoid`); without one
  of these, height columns are simply reported as `NA` (see *Height
  analysis* below).
- Locations with missing/empty coordinates are automatically excluded
  before analysis (see *Null or error handling* below).

### Input type

`move2::move2_loc` -- tracking data with location information.

### Output type

`move2::move2_loc` -- identical to the input; this App is a
screening/reporting step and does not alter locations, tracks, or
attributes.

### Artefacts

Both artefacts below are written to the path returned by the MoveApps
SDK's `appArtifactPath()` function (per the
[App Output](https://docs.moveapps.org/#/copilot-r-sdk?id=app-output) docs).

- `renewable_overlap_summary.csv`: one row per tracked individual, with columns
  for study name, individual ID, taxon, and:
  - **Data quality metrics**: `n_locations`, `duration_days`,
    `median_fix_interval_hours`, and `n_days_monitored` (distinct calendar
    days represented by the tested, possibly-thinned point set -- the PDF
    report additionally displays this as a percentage of `duration_days`,
    computed at display time rather than stored as its own CSV column).
  - **Overlap and exposure-intensity metrics**, separately for wind and
    solar (`wind_*`/`solar_*` or `*_wind`/`*_solar` prefixes/suffixes
    below): whether the track overlapped at all (`overlaps_wind`/
    `overlaps_solar`) and the combined count of distinct facilities with
    either point-confirmed or interpolated-path evidence
    (`n_turbines_overlap`/`n_solar_arrays_overlap`). For point-confirmed
    detections specifically: the percent of tested fixes and distinct days
    spent within the buffer (`pct_wind_points_in_buffer`/
    `pct_wind_days_in_buffer` and solar equivalents), the number of
    separate "visit bouts" and the longest one's duration in hours
    (`n_wind_visit_bouts`/`wind_longest_buffer_bout_hours` and solar
    equivalents -- see the bout definition below), and both the nearest
    and median distance to infrastructure across all tested fixes
    (`nearest_turbine_dist_m`/`wind_dist_median_m` and solar equivalents;
    always measured against the national layers).
  - **Region and sensor columns**: `region_flag` (`in_us_only`,
    `partly_outside_us`, `no_us_locations`), `n_locations_outside_us`,
    `pct_locations_in_us`, `sensor_quality_flag`, `sensor_types_used`,
    `sensor_types_dropped` and `n_locations_sensor_dropped`. Fix-level timing
    counts (`wind_`/`solar_n_pre/post_operational`) and study, buffer and
    source-file identifiers are also included.
  - **Temporal relation** (`wind_temporal_relation`/
    `solar_temporal_relation`): the track's timing relative to the
    infrastructure's operational year -- see *Documentation* above for the
    category definitions.
  - A few additional columns exist in the CSV but aren't surfaced in the
    PDF report: the raw (non-percentage) point-confirmed counts
    (`n_wind_points_in_buffer`/`n_solar_points_in_buffer` -- also the
    denominator behind the height section's rotor-zone/panel-height
    percentages, see *Height analysis* below), the raw track-only-evidence
    counts (`n_turbines_track_only`/`n_solar_arrays_track_only` --
    facilities the interpolated path passed within the buffer of but no
    single recorded fix confirmed), and `solar_instYr_confidence_diff` (the
    gap, in years, between GM-SEUS's `instYr` and its independent
    `instYrEst` field for the closest-diverging overlapping array -- a soft
    corroboration signal, not a validity flag).
  - If the optional height analysis is on (see *Height analysis* below),
    additional `wind_height_*`/`solar_height_*` columns are added.

  **Visit bout definition:** a bout is a maximal run of temporally-
  consecutive tested fixes that are each individually within the buffer.
  It ends the moment a fix in the sequence is recorded *outside* the
  buffer, so distinct bouts reflect repeat visits, while one long stay 
  (even if sampled at a coarse fix interval) stays a single bout.If there's a 
  large gap in the data with no fixes recorded at all (in or out of the buffer)
  between two in-buffer fixes, that's read as one continuous bout rather
  than being split as there is no direct evidence the animal actually
  left during an unobserved gap.

- `renewable_overlap_report.pdf`: narrative summary of the study, in this
  order:
  - **Data quality summary**: a scorecard chart (one row per track, faceted
    by metric -- N locations, duration, median fix interval) alongside the
    full numeric table. The scorecard can optionally show a dashed
    reference line per metric (see the three `min_locations`/
    `min_duration_days`/`max_fix_interval_hours` settings below) -- purely
    visual, never a filter (see *Settings* below for why).
  - **Key exposure highlights**: a bar chart of point-confirmed exposure
    intensity (% of tested fixes within the buffer) per track, wind and
    solar side by side.
  - **Infrastructure overlap summary**: an "Overview" subsection with a
    stacked bar chart of temporal-relation counts (wind vs. solar), then
    full **Wind** and **Solar** overlap tables. If height analysis is on
    (see *Height analysis* below), each also gets its own height table and
    chart: wind gets a per-track height-distribution histogram colored by
    rotor-zone membership; solar gets a height-vs-panel table plus a pooled
    height-vs-distance-to-nearest-array scatter (all tested fixes, not just
    buffer-zone ones, so the trend on both sides of the buffer line is
    visible).
  - **Map**: an overview map plus one zoomed panel per track
    (lines break at excursions outside the US region), with wind turbines as small triangles and solar arrays as shaded
    polygons. Each solar array also gets a small diamond marker at its
    centroid that stays visible at larger scales when the polygon itself may be 
    dwarfed.

### Settings

*Setting names below match what the App user sees in the Settings menu
(as defined in `appspec.json`); the argument name in parentheses is what's
used in `RFunction.R`.*

- `Overlap buffer distance (m)` (buffer_distance_m): How close a track must
  come to a turbine/array to count as "overlapping." Unit: `metres`.
  Default: `1000`.
- `Check wind turbine overlap` (include_wind): Whether to check the
  tracking data against the USWTDB. Default: `TRUE` (on).
- `Check solar array overlap` (include_solar): Whether to check the
  tracking data against the GM-SEUS dataset. Default: `TRUE` (on).
- `Analyse only locations inside the US analysis region` (clip_to_us):
  Clips each track to US land plus the US EEZ before any overlap test.
  Default: `TRUE`.
- `Filter locations by sensor (tag) type` (sensor_filter_enabled): Applies
  the per-fix sensor filter, dropping coarse-sensor locations. Default: `TRUE`.
- `Keep coarse-sensor locations alongside GPS-type locations`
  (mix_flagged_with_primary): Only matters when the filter is on; keeps
  coarse-sensor fixes in tracks that also have GPS-type fixes. Default: `FALSE`.
- `Thin locations for overlap test on very large tracks` (enable_thinning):
  For extremely high-frequency/long-duration tracks, optionally subsample
  locations before the infrastructure overlap test (data-quality metrics
  always use the full, unthinned track regardless of this setting).
  Default: `FALSE` (off).
- `Max locations per track for overlap test (if thinning enabled)`
  (thinning_max_locations): When thinning is enabled, tracks with more
  locations than this are evenly subsampled down to approximately this many
  points before the overlap test. Default: `20000`.
- `Analyze location height relative to infrastructure`
  (include_height_analysis): If the input data includes a recognized
  Movebank height field, reports the height of locations near both
  turbines and solar arrays. Default: `TRUE` (on).
- `Assumed solar panel height (m)` (solar_assumed_panel_height_m): Only
  used when height analysis (above) is on, `height_above_ground_level` is
  available, and solar overlap checking is on. GM-SEUS has no per-array
  height field to look up, so this single assumed height stands in for
  it -- see *Height analysis* below. Default: `3`.
- `Data quality scorecard: minimum locations` (min_locations),
  `Data quality scorecard: minimum duration, days` (min_duration_days),
  `Data quality scorecard: maximum median fix interval, hours`
  (max_fix_interval_hours): All three optional and unset by default. Each
  draws a dashed reference line at that value on the PDF report's data
  quality scorecard chart, for its respective metric -- purely a visual
  aid, **not** a filter or pass/fail flag (see immediately below for why).
  Leaving any of them unset simply omits that reference line; the scorecard
  and underlying table render identically either way.

This App does not exclude or flag tracks based on any data-quality
threshold, even though the three scorecard settings above let you draw a
reference value on the chart -- it always reports the quality metrics for
every track (see *Data quality summary* under *Artefacts* above) and
leaves the judgment of what's "enough" data to the App user, since that
depends on the taxon and research question. The reference lines are
strictly a visual aid to make that judgment easier to make by eye; setting
one has no effect on which tracks appear, what their metrics are, or any
other output.

### Changes in output data

The input data is returned completely unchanged -- no columns are added,
removed, or modified, and no locations are filtered out of the returned
object.

The US clip and sensor filter apply only to the App's own calculations;
the returned data keeps every location.

All of this App's results (e.g., overlap flags, distances, temporal
classifications, and quality metrics) are written only to the two
artefacts described above (`renewable_overlap_summary.csv` and
`renewable_overlap_report.pdf`) and not to the tracking data itself.

### Most common errors

- No infrastructure found: expected and not an error for tracks outside the
  U.S., or in U.S. regions without nearby wind/solar development.
- Bundled-layer load failures: the App reads the wind, solar and US-region
  layers from bundled auxiliary files (see *Auxiliary files* below). If one
  is missing (e.g. a fresh clone before the files are added), that layer
  fails gracefully (logged, its columns left `NA`) rather than failing the
  whole run.
- Tracks with no US locations are kept as a row with
  `region_flag = no_us_locations` and zero locations.

### Null or error handling

**Input data:**

- Locations with missing or empty coordinates are excluded from this App's
  own calculations before any spatial analysis runs (a single bad geometry
  can otherwise corrupt spatially-indexed distance queries for the whole
  dataset); this exclusion is internal only and does not affect the
  returned tracking data (see *Changes in output data*).
- Tracks with zero valid locations remaining after that exclusion are
  reported explicitly in the CSV with `n_locations = 0` and all overlap/
  quality columns `NA`, rather than causing an error.
- Tracks with fewer than 2 locations are still processed for point-based
  overlap, but will have `NA` median fix interval, since that metric
  requires at least two fixes to compute an interval between them.

**Settings:**

- **Setting `include_wind` / `include_solar`:** if neither is set, the App
  still runs and produces quality metrics with all overlap columns `NA`.
- **Setting `include_height_analysis`:** if on but no recognized height
  column is found on the input data, height columns are `NA` and this is
  logged, not silently ignored (see *Height analysis*).

**Other:**

- **PDF rendering failures:** caught and logged without failing the whole
  App run -- the CSV artefact is still produced even if the PDF report
  fails to render for some reason.

## Height analysis

On by default. When enabled, the App looks for a recognized Movebank
height field on the input data, checked in this priority order:

1. **`height_above_ground_level`** -- true height above ground. This is the
   only case where either of the two classifications below is computed;
   both operate only on points already found within a given
   infrastructure type's horizontal buffer (see *Important scope note*
   below):
   - **Wind**: an actual rotor-swept-zone pass/fail classification, using
     USWTDB's `t_hh` (hub height) and `t_rd` (rotor diameter) -- a point
     counts as in the rotor zone if its height falls within
     `hub_height +/- (rotor_diameter / 2)` of any nearby turbine.
   - **Solar**: GM-SEUS has no per-array height field to look up the way
     USWTDB's hub height/rotor diameter can be, so instead every
     buffer-zone fix's height is compared against a single assumed panel
     height (`solar_assumed_panel_height_m` setting, default `3` m -- see
     *Settings* above) as at/below vs. above it. This is **not** a hazard
     pass/fail classification the way the wind rotor zone is -- ground-
     mounted panels aren't a rotating strike hazard -- just a
     height-relative-to-array-top comparison.
2. **`height_above_mean_sea_level`** or **`height_above_ellipsoid`** --
   neither is height above ground, and the App does not apply a
   ground-elevation correction (that would require fetching a digital
   elevation model, a deliberate scope decision to avoid adding that
   dependency). For both wind and solar, these are reported as
   informational context only -- min/median/max recorded height near the
   infrastructure -- with no classification attempted.
3. **`height_raw`** is deliberately never used automatically -- per
   Movebank's own field definition its values can be non-numeric and
   study-specific (e.g. `"425, 2D fix"`), too unreliable to parse safely.

If none of the above are present, or the setting is off, all height columns
are `NA` and this is logged, not silently ignored.

New CSV columns:

- **Wind**: `wind_height_field_used`, `wind_height_is_agl`,
  `n_wind_points_in_rotor_zone` (only ever non-`NA` when `wind_height_is_agl`
  is `TRUE`), `wind_height_min_m`, `wind_height_median_m`,
  `wind_height_max_m`.
- **Solar**: `solar_height_field_used`, `solar_height_is_agl`,
  `solar_height_min_m`, `solar_height_median_m`, `solar_height_max_m` (all
  five populated the same way as their wind counterparts, regardless of
  AGL), plus `solar_assumed_panel_height_m`,
  `n_solar_points_at_or_below_panel_height`,
  `n_solar_points_above_panel_height`, and
  `solar_height_median_relative_to_panel_m` (median fix height minus the
  assumed panel height; positive = flying above the panels) -- these last
  four are only ever non-`NA` when `solar_height_is_agl` is `TRUE` **and**
  `solar_assumed_panel_height_m` resolved to a real value, the solar
  parallel to wind's AGL gating above.

This same per-point height data also drives three of the PDF report's
figures (see *Artefacts* above): the wind height-distribution histogram,
the solar height-vs-panel table, and the solar height-vs-distance scatter.
That per-point detail isn't written to the CSV -- only the per-track
summary columns listed above are.

## Scale and performance

Movement datasets can be large in three different ways, and this App
handles each differently:

- **Many locations per individual**: the infrastructure overlap test uses
  spatially-indexed predicates (`st_is_within_distance`, `st_nearest_feature`)
  rather than building a buffered union-of-points polygon or a dense
  pairwise distance matrix, so it scales to tracks with very large numbers
  of fixes without a proportional blowup in memory or compute. For
  extreme cases, `enable_thinning` optionally subsamples locations for the
  overlap test only -- quality metrics (location count, duration, fix
  interval) always reflect the full, untouched track.
- **Many individuals per study**: tracks are processed and summarized one
  at a time, so memory use doesn't scale with the number of concurrent
  individuals held in memory at once.
- **Wide-ranging / migratory extents**: all infrastructure layers are
  bundled, so nothing is fetched per query. Each track is clipped to the
  US region first, and the overlap test uses spatially-indexed predicates on
  only the facilities near that track. Tracks are processed one at a time
  with error handling, so one failing track does not stop the run.

## Data sources & licensing

- **USWTDB**: Hoen, B.D. et al., USGS/LBNL/American Clean Power Association.
  CC BY 3.0. Version 9.1, bundled as a cleaned GeoPackage (`-9999` sentinel
  values removed, geometries repaired), identical to the AMORE catalog
  workflow.
- **GM-SEUS**: Stid et al., Michigan State University. CC BY 4.0
  (attribution required; v2.1, [Zenodo record 21445384](https://zenodo.org/records/21445384),
  doi:10.5281/zenodo.21445384). The full release is distributed as one large
  (~3.7GB) zip; this App instead bundles just the array layer and fields it
  needs, permitted under the CC-BY 4.0 license with attribution. The bundled
  file is the same cleaned GeoPackage the AMORE catalog workflow uses
  (`prepare_gmseus()` in the catalog's `00b_prepare_infrastructure.R`); see
  *Auxiliary files* below for how it's shipped and loaded.
- **US analysis region**: US land (Natural Earth states) plus the US
  Exclusive Economic Zone (Flanders Marine Institute, 2023, Marine Regions
  Maritime Boundaries v12, https://doi.org/10.14284/632), simplified and
  buffered 5 km; 50 states only.

## Auxiliary files

This App ships four **fixed auxiliary files** (App-developer-provided
files, not something the App user uploads), each declared in
`appspec.json` under `providedAppFiles`. Rather than calling
`getAuxiliaryFilePath()` directly, `RFunction.R` resolves both through a small
wrapper, `resolve_app_file()`: the SDK's documented examples aren't fully
consistent about whether `getAuxiliaryFilePath()` returns a file path directly
or the containing folder, so the wrapper handles either case (if the
resolved path is a directory, it looks inside for the single non-hidden
file). This is safer than assuming one convention and keeps each file's
on-disk location an implementation detail of the MoveApps SDK either way:

- **`gmseus_arrays`**: the bundled GM-SEUS array layer (one file in
  `data/auxiliary/user-files/provided-app-files/gmseus_arrays/`).
- **`uswtdb_turbines`**: the cleaned USWTDB V9.1 GeoPackage (folder
  `uswtdb_turbines/`).
- **`us_region`**: the US analysis region GeoPackage (folder `us_region/`).
  All three are produced by the AMORE catalog scripts (`00b` and `00c`) and
  loaded in `RFunction.R`; to update one, replace the file in its folder.
- **`report_template`** (`settingId: "report_template"`): the
  `report_template.Rmd` used to render `renewable_overlap_report.pdf`.
  Lives in the repo at
  `data/auxiliary/user-files/provided-app-files/report_template/` (again,
  exactly one non-hidden file -- `report_template.Rmd`). Resolved in
  `RFunction.R` just before the `rmarkdown::render()` call via
  `resolve_app_file("report_template")`.

---

*Template based on [movestore/Template_R_Function_App](https://github.com/movestore/Template_R_Function_App).*
*Code annotated and partially produced by Claude's Sonnet 5 LLM*
