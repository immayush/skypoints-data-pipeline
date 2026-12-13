-- =====================================================================
-- 05_validations.sql  |  Data quality rules (run after 02, before 03)
-- ERROR  -> row rejected (stg.dq_status='REJECT', never reaches country tables)
-- WARN   -> row loaded but logged for follow-up
-- =====================================================================
insert into dq.dq_issue (batch_id,dataset,rule_code,severity,member_id,source_file,source_row,detail)

-- ---- Mandatory fields (spec: Member Name, Member ID, Enrollment Date) ----
select r._batch_id,'MEMBER','MANDATORY_NAME','ERROR',r.member_id,r._file_name,r._file_row_number,'Member_Name is empty'
  from raw.member_feed_raw r where r.record_type='D' and r._batch_id=$batch and nullif(trim(r.member_name),'') is null
union all
select r._batch_id,'MEMBER','MANDATORY_ID','ERROR',r.member_id,r._file_name,r._file_row_number,'Member_Id is empty'
  from raw.member_feed_raw r where r.record_type='D' and r._batch_id=$batch and nullif(trim(r.member_id),'') is null
union all
select r._batch_id,'MEMBER','MANDATORY_ENROLL_DT','ERROR',r.member_id,r._file_name,r._file_row_number,'Enrollment_Date empty or not YYYYMMDD: '||coalesce(r.enrollment_date,'NULL')
  from raw.member_feed_raw r where r.record_type='D' and r._batch_id=$batch
   and try_to_date(trim(r.enrollment_date),'YYYYMMDD') is null
union all
-- ---- Key uniqueness. NOTE: spec marks Member NAME as key; names are not unique, Member_Id is the real key ----
select s.batch_id,'MEMBER','DUP_MEMBER_ID','WARN',s.member_id,s.source_file,s.source_row_number,
       'member_id appears '||count(*) over (partition by s.member_id)||'x in batch; latest row wins'
  from stg.member_stg s where s.batch_id=$batch
  qualify count(*) over (partition by s.member_id) > 1
union all
-- ---- Layout: header says 10 columns, spec says 11 (Post Code); agent name shifts columns when blank ----
select r._batch_id,'MEMBER','FIELD_COUNT','ERROR',r.member_id,r._file_name,r._file_row_number,
       'Expected 10 or 11 fields, got '||r.field_count
  from raw.member_feed_raw r where r.record_type='D' and r._batch_id=$batch and r.field_count not in (10,11)
union all
-- ---- Member_Id shape: numeric, <=18; 22345 / 2256 are shorter than peers (zero-padding lost?) ----
select r._batch_id,'MEMBER','ID_NOT_NUMERIC','ERROR',r.member_id,r._file_name,r._file_row_number,'Member_Id not digits'
  from raw.member_feed_raw r where r.record_type='D' and r._batch_id=$batch
   and r.member_id is not null and not regexp_like(trim(r.member_id),'^[0-9]{1,18}$')
union all
select r._batch_id,'MEMBER','ID_SHORT','WARN',r.member_id,r._file_name,r._file_row_number,'Member_Id length '||length(trim(r.member_id))||' < 6 (peers are 6 digits)'
  from raw.member_feed_raw r where r.record_type='D' and r._batch_id=$batch and length(trim(r.member_id)) < 6
union all
-- ---- Dates ----
select r._batch_id,'MEMBER','DOB_LEADING_ZERO','WARN',r.member_id,r._file_name,r._file_row_number,'DOB '||r.dob||' had 7 digits; zero-padded'
  from raw.member_feed_raw r where r.record_type='D' and r._batch_id=$batch and length(trim(r.dob))=7
union all
select s.batch_id,'MEMBER','DOB_INVALID_OR_IMPLAUSIBLE','WARN',s.member_id,s.source_file,s.source_row_number,'DOB null/unparseable or age outside 0-120: '||coalesce(s.age::varchar,'NULL')
  from stg.member_stg s where s.batch_id=$batch and (s.dob is null or s.age not between 0 and 120)
union all
select s.batch_id,'MEMBER','FLIGHT_BEFORE_ENROLL','WARN',s.member_id,s.source_file,s.source_row_number,'Last flight precedes enrollment'
  from stg.member_stg s where s.batch_id=$batch and s.last_flight_date < s.enrollment_date
union all
select s.batch_id,'MEMBER','DATE_IN_FUTURE','ERROR',s.member_id,s.source_file,s.source_row_number,'Enrollment/flight date after feed date'
  from stg.member_stg s where s.batch_id=$batch and (s.enrollment_date > s.feed_date or s.last_flight_date > s.feed_date)
union all
-- ---- Domains ----
select s.batch_id,'MEMBER','TIER_DOMAIN','WARN',s.member_id,s.source_file,s.source_row_number,'Unknown tier: '||coalesce(s.tier_code,'NULL')
  from stg.member_stg s where s.batch_id=$batch and (s.tier_code is null or s.tier_code not in ('GLD','SLV','PLT'))
union all
select s.batch_id,'MEMBER','ACTIVE_DOMAIN','WARN',s.member_id,s.source_file,s.source_row_number,'Is_Active not A/I: '||coalesce(s.is_active,'NULL')
  from stg.member_stg s where s.batch_id=$batch and coalesce(s.is_active,'?') not in ('A','I')
union all
-- ---- Country must map to a target table (AU vs AUS vs PHIL vs PHL inconsistency) ----
select s.batch_id,'MEMBER','COUNTRY_UNMAPPED','ERROR',s.member_id,s.source_file,s.source_row_number,'Country not in dim_country: '||coalesce(s.country_src,'NULL')
  from stg.member_stg s where s.batch_id=$batch and s.country_iso3 is null
union all
-- ---- Length overflow vs spec ----
select r._batch_id,'MEMBER','LENGTH_OVERFLOW','ERROR',r.member_id,r._file_name,r._file_row_number,'Field exceeds spec length'
  from raw.member_feed_raw r where r.record_type='D' and r._batch_id=$batch
   and (length(r.member_name)>255 or length(r.tier_code)>5 or length(r.state)>5 or length(r.country)>5 or length(r.is_active)>1)
union all
-- ---- Redemption feed ----
select r._batch_id,'REDEMPTION','TXN_ID_MISSING','ERROR',r.payload:member_id::varchar,r._file_name,null,'txn_id missing'
  from raw.redemption_feed_raw r, lateral flatten(input=>r.payload:redemptions) f
  where r._batch_id=$batch and f.value:txn_id is null
union all
select r._batch_id,'REDEMPTION','MILES_INVALID','ERROR',r.payload:member_id::varchar,r._file_name,null,'txn '||f.value:txn_id::varchar||': miles_redeemed not positive integer'
  from raw.redemption_feed_raw r, lateral flatten(input=>r.payload:redemptions) f
  where r._batch_id=$batch and coalesce(try_to_number(f.value:miles_redeemed::varchar),0) <= 0
union all
select r._batch_id,'REDEMPTION','STATUS_DOMAIN','ERROR',r.payload:member_id::varchar,r._file_name,null,'txn '||f.value:txn_id::varchar||': bad status '||coalesce(f.value:status::varchar,'NULL')
  from raw.redemption_feed_raw r, lateral flatten(input=>r.payload:redemptions) f
  where r._batch_id=$batch and upper(f.value:status::varchar) not in ('COMPLETED','PENDING','CANCELLED','REVERSED')
union all
select r._batch_id,'REDEMPTION','TXN_AFTER_FEED','WARN',r.payload:member_id::varchar,r._file_name,null,'txn '||f.value:txn_id::varchar||': txn_date after feed_date'
  from raw.redemption_feed_raw r, lateral flatten(input=>r.payload:redemptions) f
  where r._batch_id=$batch and try_to_date(f.value:txn_date::varchar,'YYYYMMDD') > try_to_date(r.payload:feed_date::varchar,'YYYYMMDD');

-- Reject rows that have an ERROR issue so step 03 only sees clean data
update stg.member_stg
   set dq_status = 'REJECT'
 where batch_id = $batch
   and exists (select 1 from dq.dq_issue i
               where i.batch_id = stg.member_stg.batch_id and i.dataset = 'MEMBER' and i.severity = 'ERROR'
                 and i.source_file = stg.member_stg.source_file
                 and i.source_row = stg.member_stg.source_row_number);

-- Batch gate: stop the pipeline if too much is rejected (tune threshold)
select iff(count_if(dq_status='REJECT')/nullif(count(*),0) > 0.02,
           'FAIL: >2% rejected, investigate before promoting','PASS') as batch_gate
from stg.member_stg where batch_id=$batch;
