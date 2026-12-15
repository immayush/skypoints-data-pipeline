# SkyPoints member pipeline (Snowflake + Python)

Flow: files -> `raw.*` (all strings, never rejects) -> `stg.member_stg` (typed, Age, Stale_Member, DQ) -> `core.TABLE_<COUNTRY>` (latest record wins) ; JSON -> `core.fct_redemption`.

| File | Deliverable |
|---|---|
| sql/01_ddl.sql | 1. Raw, staging, country template, registry, fact, DQ tables |
| sql/02_load_staging.sql | 2. Age + Stale_Member (>90 days) |
| sql/03_split_by_country.sql | 3. Per-country MERGE, latest-wins, handles country moves |
| sql/04_redemptions.sql | 4. JSON flatten (`LATERAL FLATTEN`) + join-back view |
| sql/05_validations.sql | 5. Mandatory / uniqueness / sample-data checks, batch gate |
| python/normalize.py + tests/ | Normalises the AUS/USA/IND extracts; `pytest tests` |
| sql/run_all_demo.sql | One-file demo: resets data, loads 2 batches, validates, splits, loads JSON |
| sql/checks.sql | Queries used to verify results (screenshots below) |

## Design decisions
- **Billions of rows**: bulk `COPY INTO`/Snowpipe, set-based MERGE (no row loops), batch-scoped, clustering on `member_id`, one winner per member via `QUALIFY ROW_NUMBER()`.
- **Latest wins / moves**: winner = max(feed_date, row number). `member_country_registry` records the current country; if it changes the row is deleted from the old country table, then merged into the new one. Older/out-of-order feeds are ignored (`feed_date` guard) so replays are idempotent.
- **Age** is exact (birthday-aware), measured at feed date, not `current_date`, so reruns are reproducible.
- **Stale**: `days_since_flight > 90` (exactly 90 = not stale). Never-flown (NULL) -> NULL flag; business to confirm.
- **Redemptions**: keyed on `txn_id`; newer feed overwrites (PENDING -> COMPLETED). Joined to members by `member_id` via `v_member_all`; LEFT JOIN keeps orphans visible.

## Issues found in the sample data / assumptions to confirm
1. Spec marks **Member Name** as key column; names aren't unique. I use **Member_Id** as key.
2. Header has 10 columns, spec table has 11 (**Post Code** missing in feed). Post Code kept nullable.
3. Staging sample: Agent_Name blank for rows 2-5 and the column header says `County`, suggesting column shift/typo.
4. **DOB** `03051985` became `3051985` (lost leading zero) and the format is ambiguous (DDMMYYYY vs MMDDYYYY). Assumed DDMMYYYY, repaired with `lpad`.
5. Member IDs `22345`, `2256` are shorter than peers (6 digits) -> WARN.
6. Country codes are inconsistent (`AU` vs ISO `AUS`, `PHIL`, 5-char field) -> `dim_country` mapping, unmapped = reject.
7. Provided country extracts (AUS/USA/IND): **IDs 1,2,3 repeat in every country file** (need country prefix), AUS has `2021-13-13` and NULL DOB, USA dates are unpadded `MDDYYYY` (`1052022` is genuinely ambiguous -> flagged), IND uses `DD-MM-YYYY` and has an extra Individual/Corporate column, USA has no DOB.

## How to run
**Quick demo (Snowflake):** run `sql/01_ddl.sql` once, then paste `sql/run_all_demo.sql` and Run All. It resets the data, loads two sample batches (the second moves a member from USA to CAN), validates, splits by country and loads the JSON. Then run the queries in `sql/checks.sql`.

**Per batch (production order):**
1. Load the file into `raw.member_feed_raw`.
2. `set batch = '<id>'`, then run `02_load_staging.sql`.
3. Run `05_validations.sql` (marks bad rows REJECT before they reach country tables).
4. `call core.sp_load_country_tables('<id>')`.
5. Load JSON into `raw.redemption_feed_raw`, set the batch, run `04_redemptions.sql`.

**Python:** `pip install -r requirements.txt`, `python -m pytest tests` (8 tests), `python run_normalize.py` to normalise the AUS/USA/IND files in `data/`.

## Run evidence

**Data quality report** (short IDs and repaired DOBs caught)
![DQ report](screenshots/1_data_quality_report.png)

**Member moved USA to CAN: removed from USA**
![USA table](screenshots/2_table_usa_elena_removed.png)

**Canada table: Nora and Elena (latest record wins)**
![Canada table](screenshots/3_table_canada_nora_and_elena.png)

**Registry: current country per member**
![Registry](screenshots/4_member_country_registry.png)

**JSON redemptions flattened**
![Redemptions](screenshots/5_redemptions_flattened.png)

**Redemptions joined to member profile**
![Joined view](screenshots/6_redemptions_joined_to_member.png)

## Not done / future work
- The normalised AUS/USA/IND extracts are produced by Python (`normalized_members.csv`) but not yet loaded into Snowflake.
- Production ingestion would use Snowpipe auto-ingest, with Streams and Tasks to schedule the daily batch.
- Late-arriving (older) feeds are handled by a `feed_date` guard in the split procedure, but I did not capture a test run for it.
- The SQL was verified on a small sample, not at billions of rows. The scale design (set-based MERGE, batch scoping, clustering) is described above but not benchmarked.
