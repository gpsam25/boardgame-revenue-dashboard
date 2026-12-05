-- 小費：客人付款時可加「請店員喝咖啡」
--   bills.amount 仍只代表時段費（營收），小費另存 bills.tip
--   payment_attempts.amount 為實際刷卡總額（時段費＋小費）

alter table public.bills            add column if not exists tip integer not null default 0 check (tip >= 0);
alter table public.payment_attempts add column if not exists tip integer not null default 0 check (tip >= 0);

-- 單筆小費上限，避免手滑多打一個 0
create or replace function public.max_tip() returns integer language sql immutable as $$ select 2000 $$;

-- bills_live 用 b.* 展開欄位，新增欄位後需重建
drop view if exists public.bills_live;
create view public.bills_live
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
revoke all on public.bills_live from anon;
grant select on public.bills_live to authenticated;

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
    'tip',            b.tip,
    'max_tip',        public.max_tip(),
    'paid_at',        b.paid_at,
    'payment_method', b.payment_method,
    'quote',          case when b.status = 'open' then public.quote_bill(b, now()) end
  );
end;
$$;

drop function if exists public.begin_payment(text, text);
create or replace function public.begin_payment(p_token text, p_provider text, p_tip integer default 0)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  b      public.bills;
  q      jsonb;
  fee    integer;
  trade  text;
begin
  if p_tip is null or p_tip < 0 or p_tip > public.max_tip() then
    raise exception 'BAD_TIP';
  end if;

  select * into b from public.bills where token = p_token for update;
  if not found then
    raise exception 'BILL_NOT_FOUND';
  end if;
  if b.status <> 'open' then
    raise exception 'BILL_NOT_OPEN';
  end if;

  q   := public.quote_bill(b, now());
  fee := (q->>'amount')::integer;
  if fee <= 0 then
    raise exception 'ZERO_AMOUNT';
  end if;

  trade := 'BG' || to_char(now() at time zone 'Asia/Taipei', 'YYMMDDHH24MISS')
                || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 6));

  insert into public.payment_attempts (merchant_trade_no, bill_id, provider, amount, tip, ended_at, quote)
  values (trade, b.id, p_provider, fee + p_tip, p_tip, (q->>'at')::timestamptz, q);

  return jsonb_build_object(
    'merchant_trade_no', trade,
    'amount',            fee + p_tip,
    'fee',               fee,
    'tip',               p_tip,
    'store',             b.store,
    'label',             b.label,
    'party_size',        b.party_size,
    'quote',             q
  );
end;
$$;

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

  select * into b from public.bills where id = a_bill for update;
  select * into a from public.payment_attempts where merchant_trade_no = p_trade_no for update;

  if a.status = 'paid' then
    return 'already_paid';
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
         amount = a.amount - a.tip,
         tip = a.tip,
         paid_at = now(),
         payment_method = a.provider || ':' || coalesce(p_payment_type, ''),
         payment_ref = p_trade_no
   where id = b.id;
  return 'paid';
end;
$$;

revoke all on function public.begin_payment(text, text, integer)                        from public, anon, authenticated;
revoke all on function public.record_payment(text, boolean, integer, text, text, jsonb) from public, anon, authenticated;
grant execute on function public.begin_payment(text, text, integer)                        to service_role;
grant execute on function public.record_payment(text, boolean, integer, text, text, jsonb) to service_role;
