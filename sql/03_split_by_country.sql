-- =====================================================================
-- 03_split_by_country.sql  |  STG -> per-country tables, latest record wins
-- Run AFTER 02 (staging) and 05 (validations) so rejected rows are excluded.
-- Set-based MERGE per country (no row-by-row loops); only the given batch is touched.
-- Idempotent: re-running a batch gives the same result (feed_date guard).
-- =====================================================================
create or replace procedure core.sp_load_country_tables(p_batch varchar)
returns varchar
language sql
as
$$
declare
    sql_txt   varchar;
    v_table   varchar;
    v_iso     varchar;
    loaded    number default 0;
    n_tables  number default 0;
begin
    -- 1) One winner per member inside the batch (latest feed, then last row in file);
    --    skip anything older than what we already applied (out-of-order replay).
    create or replace temporary table temp_latest as
    select s.*
    from stg.member_stg s
    left join core.member_country_registry r on r.member_id = s.member_id
    where s.batch_id = :p_batch
      and s.dq_status = 'VALID'
      and (r.feed_date is null or s.feed_date >= r.feed_date)
    qualify row_number() over (partition by s.member_id
                               order by s.feed_date desc, s.source_row_number desc) = 1;

    -- 2) Member moved country: delete from the OLD country table first.
    create or replace temporary table temp_moves as
    select l.member_id, r.table_name as old_table
    from temp_latest l
    join core.member_country_registry r on r.member_id = l.member_id
    where r.country_iso3 <> l.country_iso3;

    let c_old cursor for select distinct old_table from temp_moves;
    for rec in c_old do
        v_table := rec.old_table;
        sql_txt := 'delete from core.' || v_table ||
                   ' where member_id in (select member_id from temp_moves where old_table = ''' || v_table || ''')';
        execute immediate :sql_txt;
    end for;

    -- 3) Upsert into each target country table (created on first sight of a country).
    let c_new cursor for
        select distinct d.country_iso3, d.table_name
        from temp_latest l join core.dim_country d on d.country_iso3 = l.country_iso3;

    for rec in c_new do
        v_iso   := rec.country_iso3;
        v_table := rec.table_name;

        sql_txt := 'create table if not exists core.' || v_table || ' like core.member_template';
        execute immediate :sql_txt;

        sql_txt := 'merge into core.' || v_table || ' t
        using (select * from temp_latest where country_iso3 = ''' || v_iso || ''') s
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

        -- 4) Registry = single source of truth for "which country owns member X now".
        merge into core.member_country_registry r
        using (select member_id, country_iso3, feed_date from temp_latest where country_iso3 = :v_iso) s
        on r.member_id = s.member_id
        when matched then update set country_iso3 = s.country_iso3, table_name = :v_table,
             feed_date = s.feed_date, updated_at = current_timestamp()
        when not matched then insert (member_id,country_iso3,table_name,feed_date)
             values (s.member_id,s.country_iso3,:v_table,s.feed_date);

        loaded := loaded + 1;
    end for;

    -- 5) Rebuild the all-countries view used for joins.
    select count(distinct table_name) into :n_tables from core.member_country_registry;
    if (n_tables > 0) then
        sql_txt := (select 'create or replace view core.v_member_all as ' ||
                           listagg('select * from core.' || table_name, ' union all ')
                           from (select distinct table_name from core.member_country_registry));
        execute immediate :sql_txt;
    end if;

    return 'country tables loaded: ' || loaded;
end;
$$;

-- Usage:  call core.sp_load_country_tables('B20240115');
