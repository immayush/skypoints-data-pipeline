-- =====================================================================
-- 04_redemptions.sql  |  JSON -> flattened fact, and join back to members
-- Input line shape: {"member_id":..,"feed_date":..,"redemptions":[{txn_id,txn_date,partner,miles_redeemed,status}]}
-- =====================================================================
-- Landing: COPY INTO raw.redemption_feed_raw(payload,...) from @stage (file_format => (type=json strip_outer_array=false));

merge into core.fct_redemption t
using (
    with flat as (
        select
            f.value:txn_id::varchar                              as txn_id,
            r.payload:member_id::varchar                         as member_id,
            try_to_date(f.value:txn_date::varchar,'YYYYMMDD')    as txn_date,
            f.value:partner::varchar                             as partner,
            try_to_number(f.value:miles_redeemed::varchar)       as miles_redeemed,
            upper(f.value:status::varchar)                       as status,
            try_to_date(r.payload:feed_date::varchar,'YYYYMMDD') as feed_date,
            r._batch_id                                          as batch_id,
            r._loaded_at                                         as loaded_at
        from raw.redemption_feed_raw r,
             lateral flatten(input => r.payload:redemptions) f
        where r._batch_id = $batch
    )
    select x.txn_id, x.member_id, x.txn_date, x.partner, x.miles_redeemed, x.status,
           x.feed_date, (g.member_id is null) as is_orphan, x.batch_id
    from flat x
    left join core.member_country_registry g on g.member_id = x.member_id
    -- only rows passing the redemption DQ rules (see 05_validations.sql)
    where x.txn_id is not null
      and x.miles_redeemed > 0
      and x.status in ('COMPLETED','PENDING','CANCELLED','REVERSED')
    -- same txn can reappear (PENDING -> COMPLETED): newest feed wins
    qualify row_number() over (partition by x.txn_id order by x.feed_date desc, x.loaded_at desc) = 1
) s
on t.txn_id = s.txn_id
when matched and s.feed_date >= t.feed_date then update set
    member_id=s.member_id, txn_date=s.txn_date, partner=s.partner, miles_redeemed=s.miles_redeemed,
    status=s.status, feed_date=s.feed_date, is_orphan=s.is_orphan, batch_id=s.batch_id, updated_at=current_timestamp()
when not matched then insert (txn_id,member_id,txn_date,partner,miles_redeemed,status,feed_date,is_orphan,batch_id)
    values (s.txn_id,s.member_id,s.txn_date,s.partner,s.miles_redeemed,s.status,s.feed_date,s.is_orphan,s.batch_id);

-- ---------------------------------------------------------------------
-- JOIN BACK TO MEMBER PROFILE
-- member_id is the join key. Because members are split by country, resolve the
-- owner through the registry (cheap, 1 row per member) or the union view.
-- ---------------------------------------------------------------------
create or replace view core.v_redemption_with_member as
select  x.txn_id, x.txn_date, x.partner, x.miles_redeemed, x.status,
        m.member_id, m.member_name, m.tier_code, m.country_iso3, m.state, m.stale_member
from core.fct_redemption x
left join core.v_member_all m on m.member_id = x.member_id;   -- LEFT: keep orphan txns visible

-- Example: completed miles per country / tier
-- select country_iso3, tier_code, sum(miles_redeemed)
-- from core.v_redemption_with_member where status='COMPLETED' group by 1,2;
--
-- Scale notes: fct_redemption clustered on txn_date; for a single-country query join
-- directly to core.TABLE_<country> after filtering via the registry (partition pruning).
-- A member who moves country keeps their history: facts reference member_id, not country.
