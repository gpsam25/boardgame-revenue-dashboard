-- 客人自助 QR 結帳：員工開單 → 客人掃碼 → 綠界付款 → 自動結清
-- 金額一律由資料庫計算（quote_bill），前端與 Edge Function 都不自行算錢。

-- ─────────────────────────────────────────────────────────────
-- 員工名單：只有列在這裡的帳號能開單／看帳單
-- ─────────────────────────────────────────────────────────────
create table if not exists public.staff (
  user_id    uuid primary key,
  name       text not null,
  created_at timestamptz not null default now()
);

create or replace function public.is_staff()
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (select 1 from public.staff where user_id = auth.uid());
$$;

-- ─────────────────────────────────────────────────────────────
-- 時段費規則（每店一列）
--   每人費用 = 計費分鐘 / 60 × 每小時單價，再套用每人上限
--   計費分鐘：未滿 min_minutes 以 min_minutes 計；
--             之後每 unit_minutes 一級，超過級距 grace_minutes 內不加價
-- ─────────────────────────────────────────────────────────────
create table if not exists public.pricing_plans (
  store          text primary key,
  weekday_hourly integer not null check (weekday_hourly >= 0),
  weekend_hourly integer not null check (weekend_hourly >= 0),
  weekday_cap    integer check (weekday_cap is null or weekday_cap >= 0),
  weekend_cap    integer check (weekend_cap is null or weekend_cap >= 0),
  min_minutes    integer not null default 60 check (min_minutes >= 0),
  unit_minutes   integer not null default 30 check (unit_minutes > 0),
  grace_minutes  integer not null default 10 check (grace_minutes >= 0),
  updated_at     timestamptz not null default now()
);

-- ⚠️ 預設價格僅為範例，上線前請改成店內實際價格
insert into public.pricing_plans (store, weekday_hourly, weekend_hourly, weekday_cap, weekend_cap)
values ('布萊梅', 60, 80, 240, 320),
       ('貝克街', 60, 80, 240, 320)
on conflict (store) do nothing;

-- ─────────────────────────────────────────────────────────────
-- 帳單
-- ─────────────────────────────────────────────────────────────
create table if not exists public.bills (
  id             uuid primary key default gen_random_uuid(),
  -- QR 碼裡的祕密代碼：知道代碼的人才看得到這張帳單
  token          text not null unique default replace(gen_random_uuid()::text, '-', ''),
  store          text not null references public.pricing_plans(store),
  label          text,                       -- 桌號／備註
  party_size     integer not null check (party_size between 1 and 50),
  rate_type      text not null default 'weekday' check (rate_type in ('weekday', 'weekend')),
  started_at     timestamptz not null default now(),
  status         text not null default 'open' check (status in ('open', 'paid', 'cancelled')),
  -- 結帳後才有值
  ended_at       timestamptz,
  amount         integer,
  paid_at        timestamptz,
  payment_method text,                       -- 例：ecpay:Credit_CreditCard、現金
  payment_ref    text,                       -- 綠界 MerchantTradeNo
  created_by     uuid default auth.uid(),
  settled_by     uuid,
  created_at     timestamptz not null default now()
);
create index if not exists bills_status_idx on public.bills (status, started_at desc);

-- 每一次「前往付款」都是一筆付款嘗試（對應一個綠界訂單編號）
create table if not exists public.payment_attempts (
  merchant_trade_no text primary key,
  bill_id           uuid not null references public.bills(id) on delete cascade,
  provider          text not null,
  amount            integer not null check (amount > 0),
  ended_at          timestamptz not null,    -- 這次報價的計時終點
  quote             jsonb not null,
  status            text not null default 'pending'
                      check (status in ('pending', 'paid', 'failed', 'amount_mismatch')),
  provider_trade_no text,
  payment_type      text,
  raw               jsonb,                   -- 金流通知原文（已驗章）
  created_at        timestamptz not null default now(),
  paid_at           timestamptz
);
create index if not exists payment_attempts_bill_idx on public.payment_attempts (bill_id, created_at desc);

-- ─────────────────────────────────────────────────────────────
-- 報價：唯一的算錢邏輯
-- ─────────────────────────────────────────────────────────────
create or replace function public.quote_bill(p_bill public.bills, p_at timestamptz default now())
returns jsonb
language plpgsql stable
set search_path = public
as $$
declare
  plan       public.pricing_plans;
  mins       integer;
  billable   integer;
  hourly     integer;
  cap        integer;
  per_person integer;
  capped     boolean := false;
begin
  select * into plan from public.pricing_plans where store = p_bill.store;
  if not found then
    raise exception 'NO_PRICING_PLAN: %', p_bill.store;
  end if;

  mins := greatest(0, floor(extract(epoch from (p_at - p_bill.started_at)) / 60))::integer;

  if mins <= plan.min_minutes then
    billable := plan.min_minutes;
  else
    billable := plan.min_minutes
      + ceil(greatest(0, mins - plan.min_minutes - plan.grace_minutes)::numeric / plan.unit_minutes)::integer
        * plan.unit_minutes;
  end if;

  if p_bill.rate_type = 'weekend' then
    hourly := plan.weekend_hourly; cap := plan.weekend_cap;
  else
    hourly := plan.weekday_hourly; cap := plan.weekday_cap;
  end if;

  per_person := round(billable * hourly / 60.0)::integer;
  if cap is not null and per_person > cap then
    per_person := cap;
    capped := true;
  end if;

  return jsonb_build_object(
    'at',               p_at,
    'minutes',          mins,
    'billable_minutes', billable,
    'hourly',           hourly,
    'cap',              cap,
    'capped',           capped,
    'per_person',       per_person,
    'party_size',       p_bill.party_size,
    'amount',           per_person * p_bill.party_size
  );
end;
$$;

-- 員工端用：每張帳單附上即時報價、是否有人正在付款
create or replace view public.bills_live
with (security_invoker = true)
as
select b.*,
       case when b.status = 'open' then public.quote_bill(b, now()) end as live_quote,
       exists (
         select 1 from public.payment_attempts a
         where a.bill_id = b.id and a.status = 'pending'
           and a.created_at > now() - interval '15 minutes'
       ) as paying
from public.bills b;

-- ─────────────────────────────────────────────────────────────
-- 客人端：用 QR 代碼查帳單（不需登入）
-- ─────────────────────────────────────────────────────────────
create or replace function public.get_bill(p_token text)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
declare
  b public.bills;
begin
  select * into b from public.bills where token = p_token;
  if not found then
    return null;
  end if;
  return jsonb_build_object(
    'store',          b.store,
    'label',          b.label,
    'party_size',     b.party_size,
    'rate_type',      b.rate_type,
    'started_at',     b.started_at,
    'status',         b.status,
    'ended_at',       b.ended_at,
    'amount',         b.amount,
    'paid_at',        b.paid_at,
    'payment_method', b.payment_method,
    'quote',          case when b.status = 'open' then public.quote_bill(b, now()) end
  );
end;
$$;

-- ─────────────────────────────────────────────────────────────
-- Edge Function 用（service_role）：建立付款嘗試、寫入付款結果
-- ─────────────────────────────────────────────────────────────
create or replace function public.begin_payment(p_token text, p_provider text)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  b      public.bills;
  q      jsonb;
  amt    integer;
  trade  text;
begin
  select * into b from public.bills where token = p_token for update;
  if not found then
    raise exception 'BILL_NOT_FOUND';
  end if;
  if b.status <> 'open' then
    raise exception 'BILL_NOT_OPEN';
  end if;

  q   := public.quote_bill(b, now());
  amt := (q->>'amount')::integer;
  if amt <= 0 then
    raise exception 'ZERO_AMOUNT';
  end if;

  -- 綠界 MerchantTradeNo：英數字、最多 20 碼、不可重複
  trade := 'BG' || to_char(now() at time zone 'Asia/Taipei', 'YYMMDDHH24MISS')
                || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 6));

  insert into public.payment_attempts (merchant_trade_no, bill_id, provider, amount, ended_at, quote)
  values (trade, b.id, p_provider, amt, (q->>'at')::timestamptz, q);

  return jsonb_build_object(
    'merchant_trade_no', trade,
    'amount',            amt,
    'store',             b.store,
    'label',             b.label,
    'party_size',        b.party_size,
    'quote',             q
  );
end;
$$;

-- 回傳：paid | already_paid | duplicate | failed | amount_mismatch | not_found
--   duplicate：帳單已由別筆付款結清，這筆也付成功了 → 員工需退款
create or replace function public.record_payment(
  p_trade_no          text,
  p_success           boolean,
  p_amount            integer,
  p_provider_trade_no text,
  p_payment_type      text,
  p_payload           jsonb
)
returns text
language plpgsql volatile security definer
set search_path = public
as $$
declare
  a_bill uuid;
  a      public.payment_attempts;
  b      public.bills;
begin
  select bill_id into a_bill from public.payment_attempts where merchant_trade_no = p_trade_no;
  if not found then
    return 'not_found';
  end if;

  -- 鎖定順序與 begin_payment 一致：先帳單、後付款嘗試
  select * into b from public.bills where id = a_bill for update;
  select * into a from public.payment_attempts where merchant_trade_no = p_trade_no for update;

  if a.status = 'paid' then
    return 'already_paid';               -- 綠界重送通知
  end if;

  if not p_success then
    update public.payment_attempts
       set status = 'failed', raw = p_payload, payment_type = p_payment_type
     where merchant_trade_no = p_trade_no;
    return 'failed';
  end if;

  if p_amount is distinct from a.amount then
    update public.payment_attempts
       set status = 'amount_mismatch', raw = p_payload, provider_trade_no = p_provider_trade_no
     where merchant_trade_no = p_trade_no;
    return 'amount_mismatch';
  end if;

  update public.payment_attempts
     set status = 'paid', paid_at = now(), raw = p_payload,
         provider_trade_no = p_provider_trade_no, payment_type = p_payment_type
   where merchant_trade_no = p_trade_no;

  if b.status = 'paid' then
    return 'duplicate';
  end if;

  update public.bills
     set status = 'paid',
         ended_at = a.ended_at,
         amount = a.amount,
         paid_at = now(),
         payment_method = a.provider || ':' || coalesce(p_payment_type, ''),
         payment_ref = p_trade_no
   where id = b.id;
  return 'paid';
end;
$$;

-- ─────────────────────────────────────────────────────────────
-- 員工端：現金等其他方式結帳（可選擇改金額，例如折扣）
-- ─────────────────────────────────────────────────────────────
create or replace function public.settle_bill_manual(p_bill_id uuid, p_method text, p_amount integer default null)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  b public.bills;
  q jsonb;
begin
  if not public.is_staff() then
    raise exception 'NOT_STAFF';
  end if;
  select * into b from public.bills where id = p_bill_id for update;
  if not found then
    raise exception 'BILL_NOT_FOUND';
  end if;
  if b.status <> 'open' then
    raise exception 'BILL_NOT_OPEN';
  end if;
  if p_amount is not null and p_amount < 0 then
    raise exception 'BAD_AMOUNT';
  end if;

  q := public.quote_bill(b, now());
  update public.bills
     set status = 'paid',
         ended_at = now(),
         amount = coalesce(p_amount, (q->>'amount')::integer),
         paid_at = now(),
         payment_method = p_method,
         settled_by = auth.uid()
   where id = b.id;
  return q;
end;
$$;

-- ─────────────────────────────────────────────────────────────
-- 權限
-- ─────────────────────────────────────────────────────────────
alter table public.staff            enable row level security;
alter table public.pricing_plans    enable row level security;
alter table public.bills            enable row level security;
alter table public.payment_attempts enable row level security;

drop policy if exists staff_self_read on public.staff;
create policy staff_self_read on public.staff for select to authenticated using (user_id = auth.uid());

drop policy if exists pricing_read on public.pricing_plans;
create policy pricing_read on public.pricing_plans for select to anon, authenticated using (true);
drop policy if exists pricing_staff_write on public.pricing_plans;
create policy pricing_staff_write on public.pricing_plans for update to authenticated
  using (public.is_staff()) with check (public.is_staff());

drop policy if exists bills_staff_all on public.bills;
create policy bills_staff_all on public.bills for all to authenticated
  using (public.is_staff()) with check (public.is_staff());

drop policy if exists attempts_staff_read on public.payment_attempts;
create policy attempts_staff_read on public.payment_attempts for select to authenticated
  using (public.is_staff());

revoke all on function public.begin_payment(text, text)                                from public, anon, authenticated;
revoke all on function public.record_payment(text, boolean, integer, text, text, jsonb) from public, anon, authenticated;
revoke all on function public.settle_bill_manual(uuid, text, integer)                  from public, anon;
revoke all on function public.get_bill(text)                                           from public;
grant execute on function public.begin_payment(text, text)                                to service_role;
grant execute on function public.record_payment(text, boolean, integer, text, text, jsonb) to service_role;
grant execute on function public.settle_bill_manual(uuid, text, integer)                  to authenticated;
grant execute on function public.get_bill(text)                                           to anon, authenticated;

revoke all on public.bills_live from anon;
grant select on public.bills_live to authenticated;

-- 員工端即時更新
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    begin
      alter publication supabase_realtime add table public.bills, public.payment_attempts;
    exception when duplicate_object then null;
    end;
  end if;
end $$;
