-- =====================================================================
-- 01_ddl.sql  |  SkyPoints member + redemption pipeline (Snowflake)
-- Layers: RAW (as-received, all strings) -> STG (typed, derived, DQ-tagged)
--         -> CORE (one table per country + registry + redemption fact)
-- =====================================================================
create schema if not exists raw;
create schema if not exists stg;
create schema if not exists core;
create schema if not exists dq;

-- ---------- RAW: member flat file (everything VARCHAR, nothing rejected) ----------
create table if not exists raw.member_feed_raw (
    record_type      varchar,           -- 'H' header / 'D' detail
    member_name      varchar,
    member_id        varchar,
    enrollment_date  varchar,
    last_flight_date varchar,
    tier_code        varchar,
    agent_name       varchar,
    state            varchar,
    country          varchar,
    post_code        varchar,           -- in spec, absent from sample feed -> nullable
    dob              varchar,
    is_active        varchar,
    field_count      number,            -- columns actually present on the line (layout check)
    _file_name       varchar,
    _file_row_number number,
    _feed_date       date,              -- parsed from file name
    _batch_id        varchar,
    _loaded_at       timestamp_ntz default current_timestamp()
);

-- ---------- RAW: redemption JSON feed (one object per member per day) ----------
create table if not exists raw.redemption_feed_raw (
    payload          variant,
    _file_name       varchar,
    _feed_date       date,
    _batch_id        varchar,
    _loaded_at       timestamp_ntz default current_timestamp()
);

-- ---------- Reference: country normalisation + target table names ----------
create table if not exists core.dim_country (
    source_code   varchar primary key,  -- what the feed sends: USA, IND, PHIL, AU, AUS...
    country_iso3  varchar not null,
    country_name  varchar not null,
    table_name    varchar not null      -- e.g. TABLE_INDIA
);
merge into core.dim_country d using (
    select * from values
      ('USA','USA','United States','TABLE_USA'),
      ('US' ,'USA','United States','TABLE_USA'),
      ('IND','IND','India','TABLE_INDIA'),
      ('IN' ,'IND','India','TABLE_INDIA'),
      ('PHIL','PHL','Philippines','TABLE_PHILIPPINES'),
      ('PHL','PHL','Philippines','TABLE_PHILIPPINES'),
      ('CAN','CAN','Canada','TABLE_CANADA'),
      ('AU' ,'AUS','Australia','TABLE_AUSTRALIA'),
      ('AUS','AUS','Australia','TABLE_AUSTRALIA')
    as t(source_code,country_iso3,country_name,table_name)) s
on d.source_code = s.source_code
when not matched then insert values (s.source_code,s.country_iso3,s.country_name,s.table_name);

-- ---------- STAGING: typed + derived + DQ outcome ----------
create table if not exists stg.member_stg (
    member_id          varchar(18)   not null,
    member_name        varchar(255),
    enrollment_date    date,
    last_flight_date   date,
    tier_code          varchar(5),
    agent_name         varchar(255),
    state              varchar(5),
    country_src        varchar(5),
    country_iso3       varchar(3),
    post_code          number(5,0),
    dob                date,
    is_active          varchar(1),
    -- derived
    age                number(3,0),
    days_since_flight  number,
    stale_member       boolean,
    -- lineage / DQ
    dq_status          varchar,        -- VALID | REJECT
    feed_date          date,
    source_file        varchar,
    source_row_number  number,
    batch_id           varchar,
    loaded_at          timestamp_ntz default current_timestamp()
)
cluster by (batch_id, member_id);

-- ---------- CORE: country template, registry, redemption fact ----------
create table if not exists core.member_template (
    member_id        varchar(18)   not null,
    member_name      varchar(255)  not null,
    enrollment_date  date          not null,
    last_flight_date date,
    tier_code        varchar(5),
    agent_name       varchar(255),
    state            varchar(5),
    country_iso3     varchar(3)    not null,
    post_code        number(5,0),
    dob              date,
    is_active        varchar(1),
    age              number(3,0),
    stale_member     boolean,
    feed_date        date          not null,   -- version marker for latest-wins
    updated_at       timestamp_ntz default current_timestamp(),
    constraint pk_member primary key (member_id)   -- informational in Snowflake; enforced by MERGE + DQ
);
-- Per-country tables (TABLE_INDIA, ...) are created `LIKE core.member_template` by the loader.

-- Which country currently owns each member (drives move-handling and joins).
create table if not exists core.member_country_registry (
    member_id     varchar(18) primary key,
    country_iso3  varchar(3)  not null,
    table_name    varchar     not null,
    feed_date     date        not null,
    updated_at    timestamp_ntz default current_timestamp()
);

create table if not exists core.fct_redemption (
    txn_id          varchar     not null,
    member_id       varchar(18) not null,
    txn_date        date,
    partner         varchar,
    miles_redeemed  number(12,0),
    status          varchar,           -- COMPLETED | PENDING | ...
    feed_date       date        not null,
    is_orphan       boolean,           -- member not found in registry at load time
    batch_id        varchar,
    updated_at      timestamp_ntz default current_timestamp(),
    constraint pk_redemption primary key (txn_id)
)
cluster by (txn_date);

-- ---------- DQ ----------
create table if not exists dq.dq_issue (
    batch_id    varchar,
    dataset     varchar,    -- MEMBER | REDEMPTION
    rule_code   varchar,
    severity    varchar,    -- ERROR (row rejected) | WARN (row loaded, flagged)
    member_id   varchar,
    txn_id      varchar,
    source_file varchar,
    source_row  number,
    detail      varchar,
    detected_at timestamp_ntz default current_timestamp()
);
