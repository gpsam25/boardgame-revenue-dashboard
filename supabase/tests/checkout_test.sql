-- 在一般 Postgres 上模擬 Supabase 的 auth 與角色，測試計費與付款流程
-- 用法：bash supabase/tests/run_sql_tests.sh
\set ON_ERROR_STOP on
set client_min_messages = notice;

create or replace function pg_temp.eq(got anyelement, want anyelement, what text) returns void language plpgsql as $$
begin
  if got is distinct from want then raise exception 'FAIL %: got %, want %', what, got, want; end if;
  raise notice 'ok - %', what;
end $$;

-- 測試用固定價格：平日 60/hr 上限 240、假日 80/hr 上限 320、最低 60 分、每 30 分一級、寬限 10 分
update pricing_plans set weekday_hourly=60, weekend_hourly=80, weekday_cap=240, weekend_cap=320,
  min_minutes=60, unit_minutes=30, grace_minutes=10 where store='布萊梅';

insert into bills (id, token, store, party_size, rate_type, started_at)
values ('00000000-0000-0000-0000-000000000001', repeat('a',64), '布萊梅', 4, 'weekday', '2026-12-05 14:00+08');

select pg_temp.eq((quote_bill(b, '2026-12-05 14:20+08')->>'amount')::int, 240, '未滿 1 小時以 1 小時計 (4人×60)') from bills b where token=repeat('a',64);
select pg_temp.eq((quote_bill(b, '2026-12-05 15:10+08')->>'amount')::int, 240, '70 分在寬限內') from bills b where token=repeat('a',64);
select pg_temp.eq((quote_bill(b, '2026-12-05 15:11+08')->>'billable_minutes')::int, 90, '71 分 → 90 分') from bills b where token=repeat('a',64);
select pg_temp.eq((quote_bill(b, '2026-12-05 15:11+08')->>'amount')::int, 360, '90 分 = 每人 90，4 人 360') from bills b where token=repeat('a',64);
select pg_temp.eq((quote_bill(b, '2026-12-05 15:40+08')->>'billable_minutes')::int, 90, '100 分 → 90 分（寬限）') from bills b where token=repeat('a',64);
select pg_temp.eq((quote_bill(b, '2026-12-05 15:41+08')->>'billable_minutes')::int, 120, '101 分 → 120 分') from bills b where token=repeat('a',64);
select pg_temp.eq((quote_bill(b, '2026-12-05 22:00+08')->>'per_person')::int, 240, '8 小時觸及每人上限') from bills b where token=repeat('a',64);
select pg_temp.eq((quote_bill(b, '2026-12-05 22:00+08')->>'capped')::bool, true, 'capped 標記') from bills b where token=repeat('a',64);
select pg_temp.eq((quote_bill(b, '2026-12-05 13:00+08')->>'minutes')::int, 0, '時間早於開單不會變負數') from bills b where token=repeat('a',64);
update bills set rate_type='weekend' where token=repeat('a',64);
select pg_temp.eq((quote_bill(b, '2026-12-05 16:00+08')->>'amount')::int, 640, '假日 2 小時 4 人 = 640') from bills b where token=repeat('a',64);
update bills set rate_type='weekday' where token=repeat('a',64);

-- 客人端（anon）
set role anon;
select pg_temp.eq((get_bill(repeat('a',64))->>'status'), 'open', 'anon 可用代碼查帳單');
select pg_temp.eq(get_bill('nope'), null::jsonb, '錯誤代碼回傳 null');
select pg_temp.eq((select count(*) from bills), 0::bigint, 'anon 直接讀 bills 被 RLS 擋下');
select pg_temp.eq((select count(*) from payment_attempts), 0::bigint, 'anon 讀不到付款紀錄');
do $$ begin
  perform begin_payment(repeat('a',64), 'ecpay'); raise exception 'FAIL anon 不該能呼叫 begin_payment';
exception when insufficient_privilege then raise notice 'ok - anon 無法呼叫 begin_payment'; end $$;
do $$ begin
  perform record_payment('x', true, 1, null, null, '{}'); raise exception 'FAIL anon 不該能呼叫 record_payment';
exception when insufficient_privilege then raise notice 'ok - anon 無法呼叫 record_payment'; end $$;
reset role;

-- 金流流程（service_role）
create temp table att (n int, r jsonb);
grant all on att to service_role;
set role service_role;
insert into att select 1, begin_payment(repeat('a',64), 'ecpay');
insert into att select 2, begin_payment(repeat('a',64), 'ecpay');   -- 客人開了兩次付款頁
select pg_temp.eq(length(r->>'merchant_trade_no'), 20, '訂單編號 20 碼') from att where n=1;
select pg_temp.eq((r->>'merchant_trade_no') ~ '^[A-Z0-9]+$', true, '訂單編號為英數') from att where n=1;
select pg_temp.eq(record_payment((select r->>'merchant_trade_no' from att where n=1), true, 1, 'T1', 'Credit_CreditCard', '{}'),
                  'amount_mismatch', '金額不符不入帳');
select pg_temp.eq(record_payment((select r->>'merchant_trade_no' from att where n=2), false, (select (r->>'amount')::int from att where n=2), 'T2', 'Credit_CreditCard', '{}'),
                  'failed', '付款失敗不入帳');
select pg_temp.eq(record_payment('BGNOTEXIST', true, 100, null, null, '{}'), 'not_found', '不存在的訂單');
insert into att select 3, begin_payment(repeat('a',64), 'ecpay');
select pg_temp.eq(record_payment((select r->>'merchant_trade_no' from att where n=3), true, (select (r->>'amount')::int from att where n=3), 'T3', 'Credit_CreditCard', '{"a":1}'),
                  'paid', '付款成功');
select pg_temp.eq(record_payment((select r->>'merchant_trade_no' from att where n=3), true, (select (r->>'amount')::int from att where n=3), 'T3', 'Credit_CreditCard', '{"a":1}'),
                  'already_paid', '綠界重送通知為冪等');
reset role;
select pg_temp.eq(status, 'paid', '帳單狀態 paid') from bills where token=repeat('a',64);
select pg_temp.eq(amount, (select (r->>'amount')::int from att where n=3), '帳單金額＝付款金額') from bills where token=repeat('a',64);
select pg_temp.eq(payment_method, 'ecpay:Credit_CreditCard', '付款方式') from bills where token=repeat('a',64);
set role service_role;
do $$ begin
  perform begin_payment(repeat('a',64), 'ecpay'); raise exception 'FAIL 已付款帳單不該再建立付款';
exception when raise_exception then
  if sqlerrm <> 'BILL_NOT_OPEN' then raise; end if; raise notice 'ok - 已付款帳單無法再付款'; end $$;
reset role;

-- 重複付款：兩筆嘗試都成功 → 第二筆標為 duplicate 供退款
insert into bills (token, store, party_size, started_at) values (repeat('b',64), '貝克街', 2, now() - interval '30 minutes');
truncate att;
set role service_role;
insert into att select 1, begin_payment(repeat('b',64), 'ecpay');
insert into att select 2, begin_payment(repeat('b',64), 'ecpay');
select pg_temp.eq(record_payment((select r->>'merchant_trade_no' from att where n=1), true, (select (r->>'amount')::int from att where n=1), 'X1', 'Credit_CreditCard', '{}'), 'paid', '第一筆入帳');
select pg_temp.eq(record_payment((select r->>'merchant_trade_no' from att where n=2), true, (select (r->>'amount')::int from att where n=2), 'X2', 'Credit_CreditCard', '{}'), 'duplicate', '第二筆標為重複付款');
reset role;

-- 員工端
insert into auth.users (id) values ('11111111-1111-1111-1111-111111111111'), ('22222222-2222-2222-2222-222222222222');
insert into staff (user_id, name) values ('11111111-1111-1111-1111-111111111111', '店員A');
insert into bills (id, token, store, party_size, started_at) values ('00000000-0000-0000-0000-000000000003', repeat('c',64), '布萊梅', 3, now() - interval '2 hours');

set role authenticated;
select set_config('test.uid', '22222222-2222-2222-2222-222222222222', false);
select pg_temp.eq((select count(*) from bills_live), 0::bigint, '非員工登入看不到帳單');
do $$ begin
  perform settle_bill_manual('00000000-0000-0000-0000-000000000003', '現金'); raise exception 'FAIL 非員工不該能結帳';
exception when raise_exception then
  if sqlerrm <> 'NOT_STAFF' then raise; end if; raise notice 'ok - 非員工無法結帳'; end $$;
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', false);
select pg_temp.eq((select count(*) from bills_live), 3::bigint, '員工看得到所有帳單');
select pg_temp.eq((live_quote->>'amount')::int, 360, '員工端即時報價 (3人×2小時×60)') from bills_live where token=repeat('c',64);
insert into bills (store, party_size, label) values ('貝克街', 5, 'B2');
select pg_temp.eq(created_by, '11111111-1111-1111-1111-111111111111'::uuid, '員工可開單並記錄開單人') from bills where label='B2';
select pg_temp.eq(token ~ '^[0-9a-f]{32}$', true, '自動產生 32 碼代碼') from bills where label='B2';
select settle_bill_manual('00000000-0000-0000-0000-000000000003', '現金', 300);
reset role;
select pg_temp.eq(amount, 300, '現金結帳可改金額') from bills where id='00000000-0000-0000-0000-000000000003';
select pg_temp.eq(settled_by, '11111111-1111-1111-1111-111111111111'::uuid, '記錄結帳人') from bills where id='00000000-0000-0000-0000-000000000003';

-- 小費
insert into bills (token, store, party_size, rate_type, started_at) values (repeat('f',32), '布萊梅', 2, 'weekday', now() - interval '50 minutes');
truncate att;
set role service_role;
do $$ begin
  perform begin_payment(repeat('f',32), 'ecpay', -1); raise exception 'FAIL 負小費應被拒';
exception when raise_exception then if sqlerrm <> 'BAD_TIP' then raise; end if; raise notice 'ok - 負數小費被拒'; end $$;
do $$ begin
  perform begin_payment(repeat('f',32), 'ecpay', 2001); raise exception 'FAIL 超過上限應被拒';
exception when raise_exception then if sqlerrm <> 'BAD_TIP' then raise; end if; raise notice 'ok - 超過上限的小費被拒'; end $$;
insert into att select 1, begin_payment(repeat('f',32), 'ecpay', 100);
select pg_temp.eq((r->>'fee')::int, 120, '時段費 2人×60') from att where n=1;
select pg_temp.eq((r->>'amount')::int, 220, '刷卡總額含小費') from att where n=1;
select pg_temp.eq(record_payment((select r->>'merchant_trade_no' from att where n=1), true, 120, 'Y0', 'Credit_CreditCard', '{}'),
                  'amount_mismatch', '只付時段費（少了小費）視為金額不符');
insert into att select 2, begin_payment(repeat('f',32), 'ecpay', 100);
select pg_temp.eq(record_payment((select r->>'merchant_trade_no' from att where n=2), true, 220, 'Y1', 'Credit_CreditCard', '{}'), 'paid', '含小費付款成功');
reset role;
select pg_temp.eq(amount, 120, '營收只記時段費') from bills where token=repeat('f',32);
select pg_temp.eq(tip, 100, '小費另外記錄') from bills where token=repeat('f',32);
set role anon;
select pg_temp.eq((get_bill(repeat('f',32))->>'tip')::int, 100, '客人頁可看到小費');
reset role;
\echo ALL SQL TESTS PASSED
