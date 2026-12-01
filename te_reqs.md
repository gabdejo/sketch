# Tracking error — finishing the inputs (office runbook)

The ex-ante tracking error module (`src/pipelines/analytics/tracking_error/`,
CLI `scripts/run_tracking_error.py`) reads four inputs. All four are built,
none is fully deployed. This is the runbook that finishes them.

| Input | Built | Still missing |
|---|---|---|
| Adjusted prices | `fact_adjustment_factors` (schema 48), `vw_prices_adjusted` (schema 49), dividends pipeline | Schema 47–49 never applied at the office; view and loader SQL never executed; stored Bloomberg history is a mix of adjusted vintages |
| Price ingestion | SBS vector `PX_LAST` for every held `codigo_sbs`; Bloomberg `PX_LAST` via the held-universe rule | Bloomberg onboarding is manual, history depth unverified |
| FX | SBS `tipo_cambio` in `fact_prices` as `PX_BID`/`PX_ASK` (PEN per unit), entities `SBS_FX_{ccy}_{contraparte}_{fuente}` | No mid; several `fuente` per pair; row date is the run date, not the file's `FECHA`; history depth unknown |
| Benchmark | `fact_positions_model` / `vw_positions_model_current`: daily drifted weights per constituent | No scheduler job materialises it; no link from an FMS fund to its benchmark |

Do the sections in order. Each step ends with a check; do not move on until
it passes.

---

## A1. Adjusted prices

1. **Apply schema 47–49** on the i7: `python scripts/bootstrap_db.py`
   (idempotent DDL).
   Check: `SELECT COUNT(*) FROM vw_prices_adjusted WHERE series_id = <any PX_LAST series>;` returns rows.

2. **Run the untested SQL once against a scratch database.** Set
   `PAP_TEST_DBNAME`, then `pytest tests/prices/bloomberg/test_dividends_db.py`.
   The dividends loader and the view have never been executed anywhere.

3. **First dividends pull on the Bloomberg workstation**, two names first:

   ```
   python scripts/run_bloomberg_dividends.py --ticker "AAPL US Equity" --ticker "<one local name>"
   python scripts/run_bloomberg_dividends.py
   ```

   Checks:
   - `SELECT action_type, COUNT(*) FROM fact_adjustment_factors GROUP BY 1;`
   - `SELECT parsekyable, COUNT(*) FROM stg_prices_bloomberg_dividends WHERE operator_type = 3 GROUP BY 1;`
     returns nothing ("add"-type factors are dropped by the transform; if any
     exist, those names are not fully adjusted).

4. **Re-pull Bloomberg price history raw.** This is the step that makes the
   adjusted returns correct: history loaded before the raw flags existed is
   already adjusted, so the factors would count dividends twice.

   The loader is `ON CONFLICT DO NOTHING`, so a re-pull does not overwrite.
   Delete first:

   ```sql
   DELETE FROM fact_prices
   WHERE series_id IN (SELECT series_id FROM series_registry
                       WHERE source = 'bloomberg' AND field = 'PX_LAST');
   ```

   Then run the **incremental** job, not `--backfill`:

   ```
   python scripts/run_prices.py --source bloomberg
   ```

   Why this works: `bloomberg/run.py::_classify` decides the start date from
   `fact_prices`, not from `series_registry.last_loaded_date`. An active
   series with no rows is treated as new and pulled from its
   `default_start_date`. No registry reset is needed. `--backfill` would only
   pick up `backfill-pending` series and skip the active ones.

   The run date defaults to yesterday and the job exits on a non-NYSE day;
   pass `--date <last NYSE day>` if needed.

   Check: `SELECT MIN(date), MAX(date), COUNT(*) FROM fact_prices p JOIN series_registry sr USING (series_id) WHERE sr.source = 'bloomberg';`

5. **Reconcile**:
   `python scripts/diagnose_bloomberg_dividends.py "AAPL US Equity" "<ETF>" "<local stock>"`.
   Raw price × factors must reproduce Bloomberg's adjusted `PX_LAST` within
   tolerance.

6. **Rematerialise** every benchmark holding a stock or ETF, from its first
   version (A4). Steps 4 and 6 ship together; either alone is wrong (see
   `docs/PENDING_PIPELINES.md` §4).

## A2. Price coverage of the held universe

1. List, then register, the Bloomberg series the held-universe rule wants:

   ```
   python scripts/onboard_bloomberg_series.py --dry-run
   python scripts/onboard_bloomberg_series.py
   ```

   Defaults: held within 1095 days, history starts 30 days before the first
   held date. The tracking error window is 3 years, so a name bought six
   months ago gets six months of history and falls into the short-history
   backfill. To give new series more history, pass `--buffer-days 800`.

   `--buffer-days` only applies to series registered in that run
   (`INSERT ... ON CONFLICT DO NOTHING`). For series that already exist,
   move the start by hand before the A1 step 4 re-pull:

   ```sql
   UPDATE series_registry SET default_start_date = default_start_date - 770
   WHERE source = 'bloomberg' AND field = 'PX_LAST';
   ```

2. Pull the new series: `python scripts/run_prices.py --source bloomberg --backfill`.

3. **Coverage check**: run `scripts/diagnose_te_coverage.sql` in DBeaver for
   the fund and date. It lists each held security with weight, the series
   the module will use, first price date and observation count. Names under
   252 observations are the ones the beta-scaled backfill will touch.

4. Names on the `/isin/` stand-in or in `no_bloomberg_coverage` (BCRP CDs,
   local funds) stay on the SBS vector. Expected, not a defect.

## A3. FX

No new ingestion is needed. Four checks decide how the existing data is read.

1. **Depth and sources**:

   ```sql
   SELECT e.procode, sr.field, MIN(p.date), MAX(p.date), COUNT(*)
   FROM fact_prices p
   JOIN series_registry sr USING (series_id)
   JOIN dim_entity e ON e.entity_id = sr.entity_id
   WHERE e.procode LIKE 'SBS_FX_%'
   GROUP BY 1, 2 ORDER BY 1, 2;
   ```

2. **Source per currency.** The module picks, per currency, the
   `SBS_FX_{ccy}_...` entity with the most bid+ask days in the window,
   preferring a PEN counterparty, and logs the choice. To force one, set
   `FX_FUENTE = {"USD": "SBS_FX_USD_PEN_<fuente>"}` in
   `src/pipelines/analytics/tracking_error/data.py`.

3. **Date convention.** `tipo_cambio/extract.py` stamps the run date and
   drops the file's `FECHA`. Compare the USD mid against the FMS spot:

   ```sql
   SELECT f.date, AVG(f.tipo_cambio_spot) AS fms_spot
   FROM fact_positions_forwards f
   WHERE f.codigo_iso_moneda_nocional = 'USD'
   GROUP BY 1 ORDER BY 1 DESC LIMIT 20;
   ```

   If the SBS mid for date D matches the FMS spot of D−1, set
   `FX_SHIFT_DAYS = -1` in `tracking_error/run.py`.

4. **Currency codes.** The module joins currencies by code:
   `fact_positions_*.codigo_iso_moneda`, `moneda_compra` / `moneda_venta` on
   forwards, and the `{ccy}` segment of the SBS FX procode must spell the
   same currency the same way (`USD`, `EUR`, ...). A mismatch shows up in the
   CLI output as `no FX series for: ...`.

5. **Backfill if short.** The SBS site serves this file from 2012-09-24. If
   history is under 3 years, acquire the missing range with the SBS scraper,
   then `python scripts/run_prices.py --source sbs --file-type tipo_cambio --date <d>`
   per day.

Optional later: a Bloomberg `USDPEN Curncy` series through
`scripts/onboard_series.py` as a second source.

## A4. Benchmark

1. Define if needed: `python scripts/run_benchmark.py --define config/benchmarks/<file>.json`.
2. Materialise through the as-of date: `python scripts/run_benchmark.py --procode <BENCH>`
   (after A1 step 4; no `--from-date`, so it rebuilds from the first version).
3. Check:

   ```sql
   SELECT date, SUM(weight) FROM vw_positions_model_current
   WHERE portfolio_id = <bench portfolio_id>
   GROUP BY 1 ORDER BY 1 DESC LIMIT 5;
   ```

   Sums to 1 and reaches the as-of date.
4. The fund → benchmark link is manual for now: the CLI takes both procodes.

---

## Then

```
python scripts/run_tracking_error.py --portfolio <FONDO> --benchmark <BENCH> --date <d>
```

Sanity checks on the first numbers:

- **Currency**: for a few held USD names, the PEN daily return built from
  price × FX should match the change in `fact_positions_securities.precio_pen`.
- **Weights**: the CLI prints the portfolio and benchmark weight sums; both
  should be close to 1.
- **Realised cross-check**: compare with the realised tracking error of
  `valor_cuota` returns against the benchmark's `PX_LAST/model` level over the
  same window. Same order of magnitude expected.
- `--currency USD` should barely move the number.
