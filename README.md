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
7. Your CSVs: **IDs 1,2,3 repeat in every country file** (need country prefix), AUS has `2021-13-13` and NULL DOB, USA dates are unpadded `MDDYYYY` (`1052022` is genuinely ambiguous -> flagged), IND uses `DD-MM-YYYY` and has an extra Individual/Corporate column, USA has no DOB.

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
