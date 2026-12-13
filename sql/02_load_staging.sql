-- =====================================================================
-- 02_load_staging.sql  |  RAW -> STG with Age and Stale_Member
-- Set :batch before running (e.g. 'B20240115').
-- Assumptions (documented in README): DOB is DDMMYYYY and may have lost
-- its leading zero (3051985 -> 03051985); stale = flight > 90 days before
-- the FEED date (deterministic on replay), NULL flight date -> NULL flag.
-- =====================================================================
set batch = 'B20240115';

-- COPY from stage (leading '|' means field $1 is empty; header rows filtered out)
-- copy into raw.member_feed_raw (...)
-- from (select $2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,
--              metadata$file_row_number, metadata$filename ...
--       from @skypoints_stage/members/ (file_format => ff_pipe))
-- where $2 = 'D';   -- Snowpipe auto-ingest in production

insert into stg.member_stg
with parsed as (
    select
        trim(member_id)                                   as member_id,
        nullif(trim(member_name),'')                      as member_name,
        try_to_date(trim(enrollment_date),'YYYYMMDD')     as enrollment_date,
        try_to_date(trim(last_flight_date),'YYYYMMDD')    as last_flight_date,
        upper(nullif(trim(tier_code),''))                 as tier_code,
        nullif(trim(agent_name),'')                       as agent_name,
        upper(nullif(trim(state),''))                     as state,
        upper(nullif(trim(country),''))                   as country_src,
        try_to_number(post_code)                          as post_code,
        try_to_date(lpad(trim(dob),8,'0'),'DDMMYYYY')     as dob,   -- repairs dropped zero
        upper(nullif(trim(is_active),''))                 as is_active,
        _feed_date, _file_name, _file_row_number, _batch_id
    from raw.member_feed_raw
    where record_type = 'D' and _batch_id = $batch
)
select
    p.member_id, p.member_name, p.enrollment_date, p.last_flight_date,
    p.tier_code, p.agent_name, p.state, p.country_src, c.country_iso3,
    p.post_code, p.dob, p.is_active,
    -- exact age in whole years (DATEDIFF('year') alone over-counts before the birthday)
    iff(p.dob is null, null,
        datediff('year', p.dob, p._feed_date)
        - iff(dateadd('year', datediff('year', p.dob, p._feed_date), p.dob) > p._feed_date, 1, 0)) as age,
    datediff('day', p.last_flight_date, p._feed_date)                    as days_since_flight,
    datediff('day', p.last_flight_date, p._feed_date) > 90               as stale_member,
    'VALID'                                                               as dq_status,   -- set by 05_validations.sql
    p._feed_date, p._file_name, p._file_row_number, p._batch_id, current_timestamp()
from parsed p
left join core.dim_country c on c.source_code = p.country_src;
