-- =====================================================================
-- 03_split_by_country.sql  |  STG -> per-country tables, latest record wins
-- Scales: set-based MERGE per country (no row loops), only the current
-- batch is touched, MERGE key = member_id, tables clustered by member_id.
-- Idempotent: re-running a batch yields the same state (version guard on feed_date).
-- =====================================================================
create or replace procedure core.sp_load_country_tables(p_batch varchar)
returns varchar
language sql
as
$$
declare
    c cursor for
        select distinct d.country_iso3, d.table_name
        from (select distinct country_iso3 from temp_latest) l
        join core.dim_country d on d.country_iso3 = l.country_iso3
        qualify row_number() over (partition by d.country_iso3 order by d.table_name) = 1;
    sql_txt   varchar;
    loaded    number default 0;
begin
    -- 1) One winner per member within the batch (latest feed, then last row in file),
    --    and skip anything older than what we already applied (out-of-order replays).
    create or replace temporary table temp_latest as
    select s.*
    from stg.member_stg s
    left join core.member_country_registry r on r.member_id = s.member_id
    where s.batch_id = :p_batch
      and s.dq_status = 'VALID'
      and (r.feed_date is null or s.feed_date >= r.feed_date)
    qualify row_number() over (partition by s.member_id
                               order by s.feed_date desc, s.source_row_number desc) = 1;

    -- 2) Member moved countries: remove from the OLD country table first.
    create or replace temporary table temp_moves as
    select l.member_id, r.table_name as old_table
    from temp_latest l
    join core.member_country_registry r on r.member_id = l.member_id
    where r.country_iso3 <> l.country_iso3;

    for rec in (select distinct old_table from temp_moves) do
        sql_txt := 'delete from core.' || rec.old_table ||
                   ' where member_id in (select member_id from temp_moves where old_table = ''' || rec.old_table || ''')';
        execute immediate :sql_txt;
    end for;

    -- 3) Upsert into each target country table (created on first sight of a country).
    for rec in c do
        sql_txt := 'create table if not exists core.' || rec.table_name || ' like core.member_template';
        execute immediate :sql_txt;

        sql_txt := '
        merge into core.' || rec.table_name || ' t
        using (select * from temp_latest where country_iso3 = ''' || rec.country_iso3 || ''') s
        on t.member_id = s.member_id
        when matched and s.feed_date >= t.feed_date then update set
            member_name=s.member_name, enrollment_date=s.enrollment_date,
            last_flight_date=s.last_flight_date, tier_code=s.tier_code,
            agent_name=s.agent_name, state=s.state, country_iso3=s.country_iso3,
            post_code=s.post_code, dob=s.dob, is_active=s.is_active, age=s.age,
            stale_member=s.stale_member, feed_date=s.feed_date, updated_at=current_timestamp()
        when not matched then insert
            (member_id,member_name,enrollment_date,last_flight_date,tier_code,agent_name,state,
             country_iso3,post_code,dob,is_active,age,stale_member,feed_date)
        values
            (s.member_id,s.member_name,s.enrollment_date,s.last_flight_date,s.tier_code,s.agent_name,s.state,
             s.country_iso3,s.post_code,s.dob,s.is_active,s.age,s.stale_member,s.feed_date)';
        execute immediate :sql_txt;
        loaded := loaded + 1;

        -- 4) Registry: single source of truth for "where does member X live now".
        merge into core.member_country_registry r
        using (select member_id, country_iso3, feed_date from temp_latest
               where country_iso3 = :rec.country_iso3) s
        on r.member_id = s.member_id
        when matched then update set country_iso3 = s.country_iso3,
             table_name = :rec.table_name, feed_date = s.feed_date, updated_at = current_timestamp()
        when not matched then insert (member_id,country_iso3,table_name,feed_date)
             values (s.member_id,s.country_iso3,:rec.table_name,s.feed_date);
    end for;

    -- 5) Refresh the all-countries view used for joins/analytics.
    let union_sql varchar := (
        select 'create or replace view core.v_member_all as ' ||
               listagg('select * from core.' || table_name, ' union all ') within group (order by table_name)
        from (select distinct table_name from core.member_country_registry));
    execute immediate :union_sql;

    return 'country tables loaded: ' || loaded;
end;
$$;

-- call core.sp_load_country_tables('B20240115');
