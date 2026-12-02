-- ═══════════════════════════════════════════════════════════════════════════
-- CouponOS v2 — UPDATE 03: live updates
--
-- Run this ONCE on your existing database (SQL Editor → New query → paste →
-- Run → "Run without RLS" if asked). It does NOT change or delete any data.
-- It only re-creates the action functions so that each action sends a small
-- "something changed" signal to open screens (Supabase Realtime broadcast).
-- Safe to run again.
-- ═══════════════════════════════════════════════════════════════════════════

create or replace function app_notify(p_type text, p_site_id text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform realtime.send(
    jsonb_build_object('type', p_type, 'site_id', p_site_id),
    'change', 'couponos-live', false);
exception when others then
  null;
end $$;

create or replace function api_sell_coupon(
  p_site_id        text,
  p_profile_id     text,
  p_customer_name  text,
  p_customer_phone text,
  p_remarks        text,
  p_is_free        boolean default false,
  p_request_id     uuid    default null,
  p_allow_repeat   boolean default false
) returns json
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare
  u           users;
  v_site      sites;
  v_profile   coupon_profiles;
  v_coupon    coupons;
  v_recent    coupons;
  v_price     numeric;
  v_phone     text := trim(coalesce(p_customer_phone, ''));
  v_digits    text := regexp_replace(coalesce(p_customer_phone, ''), '\D', '', 'g');
  v_name      text := trim(coalesce(p_customer_name, ''));
  v_wallet    text;
  v_tx        text := app_new_id('tx-');
  v_now       timestamptz := now();
  v_free_note text;
  v_remaining int;
  v_threshold int;
  v_alert     text;
begin
  u := app_require(array['Staff', 'Super Staff', 'Manager']);

  if p_request_id is null then
    raise exception 'Missing sale request id. Please refresh the page and try again.';
  end if;

  -- 1) Same request arriving twice (double click, network retry, two tabs
  --    re-submitting) → wait for the first one, then return ITS result.
  perform pg_advisory_xact_lock(hashtextextended('sale-request:' || p_request_id::text, 0));
  select * into v_coupon from coupons where sale_request_id = p_request_id;
  if found then
    return json_build_object(
      'coupon_id', v_coupon.id, 'coupon_code', v_coupon.code, 'sale_price', v_coupon.sale_price,
      'transaction_id', v_coupon.sale_transaction_id, 'is_free', v_coupon.is_free,
      'sold_at', v_coupon.sold_at, 'duplicate_request', true, 'low_stock_alert', null);
  end if;

  -- 2) Checks
  select * into v_site from sites where id = p_site_id;
  if not found then raise exception 'Site not found.'; end if;
  if v_site.subscription_expiry is not null and v_site.subscription_expiry <= v_now then
    raise exception 'This site''s subscription has expired. Ask an Admin to renew it before selling coupons.';
  end if;
  if not exists (select 1 from user_sites where user_id = u.id and site_id = p_site_id) then
    raise exception 'You are not assigned to this site.';
  end if;
  if p_is_free and u.role <> 'Manager' then
    raise exception 'Only Managers can issue free coupons.';
  end if;
  if length(v_digits) < 7 then
    raise exception 'Customer phone number is required.';
  end if;
  select * into v_profile from coupon_profiles where id = p_profile_id;
  if not found then raise exception 'Coupon profile not found.'; end if;

  -- 3) One sale at a time per site+profile → exact stock numbers, exact
  --    low-stock alerts, and a race-free repeat-number check.
  perform pg_advisory_xact_lock(hashtextextended('sale-stock:' || p_site_id || ':' || p_profile_id, 0));

  if not p_allow_repeat then
    select * into v_recent from coupons
     where site_id = p_site_id and profile_id = p_profile_id and status = 'Sold'
       and sold_at > v_now - interval '3 minutes'
       and regexp_replace(coalesce(customer_phone, ''), '\D', '', 'g') = v_digits
     order by sold_at desc limit 1;
    if found then
      -- Machine-readable so the app can ask "sell another one?"
      raise exception 'REPEAT_SALE|%|%|%', v_recent.code,
        greatest(1, extract(epoch from (v_now - v_recent.sold_at))::int), coalesce(v_recent.sold_by_user_id, '');
    end if;
  end if;

  -- 4) Take the oldest available coupon
  select * into v_coupon from coupons
   where site_id = p_site_id and profile_id = p_profile_id and status = 'Available'
   order by created_at, id
   limit 1
   for update skip locked;
  if not found then
    raise exception 'No coupons available for this profile at this site.';
  end if;

  -- 5) Price = the price the seller sees on screen: site price → profile price
  select sale_price into v_price from site_prices where site_id = p_site_id and profile_id = p_profile_id;
  v_price := coalesce(v_price, v_profile.sale_price, v_coupon.sale_price, 0);
  if p_is_free then v_price := 0; end if;
  v_free_note := case when p_is_free then 'FREE COUPON (Manager-issued, 0 AED). ' else '' end;
  v_wallet := 'w-' || u.id || '-sales';

  -- 6) Write everything (one transaction — all or nothing)
  update coupons set
    status = 'Sold', sold_by_user_id = u.id, customer_name = v_name, customer_phone = v_phone,
    sold_at = v_now, sale_price = v_price, is_free = p_is_free,
    sale_request_id = p_request_id, sale_transaction_id = v_tx
  where id = v_coupon.id;

  insert into wallets (id, owner_id, owner_type, balance) values ('w-system', 'SYSTEM', 'SYSTEM', 0)
  on conflict (id) do nothing;
  insert into wallets (id, owner_id, owner_type, balance) values (v_wallet, u.id, 'USER_SALES', v_price)
  on conflict (id) do update set balance = wallets.balance + excluded.balance;
  update wallets set balance = balance - v_price where id = 'w-system';

  insert into transactions (id, from_wallet_id, to_wallet_id, amount, type, site_id, remarks, created_by_user_id, timestamp)
  values (v_tx, 'w-system', v_wallet, v_price, 'SALE', p_site_id,
          v_free_note || 'Coupon sold: ' || v_coupon.code, u.id, v_now);

  insert into coupon_history (coupon_id, action, details, user_id, timestamp)
  values (v_coupon.id, case when p_is_free then 'SOLD_FREE' else 'SOLD' end,
          v_free_note || 'Sold to ' || coalesce(nullif(v_name, ''), 'Walk-in') || ' (' || v_phone || ') for '
            || v_price || ' AED. ' || coalesce(p_remarks, ''),
          u.id, v_now);

  perform app_log(u.id, 'COUPON_SALE',
    v_free_note || 'Sold coupon ' || v_coupon.code || ' for ' || v_price || ' AED. Customer: '
      || coalesce(nullif(v_name, ''), 'None') || ' ' || v_phone);

  -- 7) Low-stock alert decided here, exactly once per crossing
  select count(*) into v_remaining from coupons
   where site_id = p_site_id and profile_id = p_profile_id and status in ('Available', 'Assigned');
  select coalesce(low_stock_threshold, 5) into v_threshold from settings order by id limit 1;
  v_threshold := coalesce(v_threshold, 5);
  v_alert := case when v_remaining = 0 then 'zero'
                  when v_remaining = v_threshold - 1 then 'low' end;

  perform app_notify('sale', p_site_id);

  return json_build_object(
    'coupon_id', v_coupon.id, 'coupon_code', v_coupon.code, 'sale_price', v_price,
    'transaction_id', v_tx, 'is_free', p_is_free, 'sold_at', v_now, 'duplicate_request', false,
    'remaining', v_remaining, 'threshold', v_threshold, 'low_stock_alert', v_alert,
    'site_name', v_site.name, 'profile_name', v_profile.name);
end $$;

create or replace function api_collect_cash(
  p_from_user_id text,
  p_amount       numeric,
  p_site_id      text default null,
  p_remarks      text default null,
  p_request_id   uuid default null
) returns json
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare
  u          users;
  t          users;
  v_allowed  text[];
  v_dual     boolean;
  v_single   text;
  v_label    text;
  v_sales_w  text;
  v_coll_w   text;
  v_to_w     text;
  v_sales    numeric := 0;
  v_coll     numeric := 0;
  v_take     numeric;
  v_left     numeric;
  v_base     text := app_new_id('tx-');
  v_first_tx text;
  v_now      timestamptz := now();
  v_rem      text := nullif(trim(coalesce(p_remarks, '')), '');
  v_prev     cash_collections;
begin
  u := app_require();

  if p_request_id is not null then
    perform pg_advisory_xact_lock(hashtextextended('collect-request:' || p_request_id::text, 0));
    select * into v_prev from cash_collections where request_id = p_request_id;
    if found then
      return json_build_object('transaction_id', v_prev.transaction_id, 'duplicate_request', true);
    end if;
  end if;

  select * into t from users where id = p_from_user_id;
  if not found then raise exception 'User not found.'; end if;
  if t.id = u.id then raise exception 'You cannot collect cash from yourself.'; end if;

  p_amount := round(coalesce(p_amount, 0), 2);
  if p_amount <= 0 then raise exception 'Amount must be greater than 0.'; end if;

  case t.role
    when 'Staff'       then v_allowed := array['Super Staff','Manager','Owner','Accountant','Admin']; v_dual := false; v_single := 'sales';
    when 'Super Staff' then v_allowed := array['Super Staff','Manager','Owner','Accountant','Admin']; v_dual := true;
    when 'Manager'     then v_allowed := array['Manager','Owner','Accountant','Admin'];               v_dual := true;
    when 'Owner'       then v_allowed := array['Accountant','Admin'];                                 v_dual := false; v_single := 'collection';
    else raise exception 'Cash cannot be collected from a % account.', t.role;
  end case;
  if not (u.role = any (v_allowed)) then
    raise exception 'Your role (%) cannot collect cash from a %.', u.role, t.role;
  end if;

  -- Must share a site with the person (Admin excepted)
  if u.role <> 'Admin' and not exists (
       select 1 from user_sites a join user_sites b on a.site_id = b.site_id
        where a.user_id = u.id and b.user_id = t.id) then
    raise exception 'You can only collect from people at your own site(s).';
  end if;

  v_label   := t.role;
  v_sales_w := 'w-' || t.id || '-sales';
  v_coll_w  := 'w-' || t.id || '-collection';
  v_to_w    := 'w-' || u.id || '-collection';

  insert into wallets (id, owner_id, owner_type, balance) values (v_to_w, u.id, 'USER_COLLECTION', 0)
  on conflict (id) do nothing;

  if v_dual or v_single = 'sales' then
    select balance into v_sales from wallets where id = v_sales_w for update;
    v_sales := coalesce(v_sales, 0);
  end if;
  if v_dual or v_single = 'collection' then
    select balance into v_coll from wallets where id = v_coll_w for update;
    v_coll := coalesce(v_coll, 0);
  end if;

  if (v_sales + v_coll) < p_amount then
    if v_dual then
      raise exception 'Insufficient balance: % AED available (sales: %, collected: %).', v_sales + v_coll, v_sales, v_coll;
    else
      raise exception 'Insufficient balance: % AED available.', v_sales + v_coll;
    end if;
  end if;

  v_left := p_amount;

  if v_sales > 0 and v_left > 0 then
    v_take := least(v_sales, v_left);
    update wallets set balance = balance - v_take where id = v_sales_w;
    v_left := v_left - v_take;
    v_first_tx := case when v_dual then v_base || '-sales-debit' else v_base end;
    insert into transactions (id, from_wallet_id, to_wallet_id, amount, type, site_id, remarks, created_by_user_id, timestamp)
    values (v_first_tx, v_sales_w, v_to_w, v_take, 'CASH_COLLECTION', p_site_id,
            coalesce(v_rem, 'Collected from ' || v_label) || case when v_dual then ' [own sales]' else '' end,
            u.id, v_now);
  end if;

  if v_coll > 0 and v_left > 0 then
    v_take := least(v_coll, v_left);
    update wallets set balance = balance - v_take where id = v_coll_w;
    v_left := v_left - v_take;
    insert into transactions (id, from_wallet_id, to_wallet_id, amount, type, site_id, remarks, created_by_user_id, timestamp)
    values (case when v_dual then v_base || '-collection-debit' else v_base end, v_coll_w, v_to_w, v_take,
            'CASH_COLLECTION', p_site_id,
            coalesce(v_rem, 'Collected from ' || v_label) || case when v_dual then ' [collected cash]' else '' end,
            u.id, v_now);
    v_first_tx := coalesce(v_first_tx, case when v_dual then v_base || '-collection-debit' else v_base end);
  end if;

  update wallets set balance = balance + p_amount where id = v_to_w;

  insert into cash_collections (collected_from_user_id, collected_by_user_id, amount, site_id, remarks, timestamp, request_id, transaction_id)
  values (t.id, u.id, p_amount, p_site_id, coalesce(v_rem, ''), v_now, p_request_id, v_first_tx);

  perform app_log(u.id, 'CASH_COLLECTION',
    'Collected ' || p_amount || ' AED from ' || v_label || ' ' || t.name || ' (' || t.id || ')'
    || case when v_dual then ' (sales: ' || v_sales || ' + collected: ' || v_coll || ')' else '' end);

  perform app_notify('cash', p_site_id);
  return json_build_object('transaction_id', v_first_tx, 'duplicate_request', false);
end $$;

create or replace function api_wallet_adjustment(p_wallet_id text, p_amount numeric, p_remarks text)
returns json language plpgsql security definer set search_path = public, pg_temp as $$
declare u users := app_require(array['Admin']); v_bal numeric; v_tx text := app_new_id('tx-');
begin
  p_amount := round(coalesce(p_amount, 0), 2);
  if p_amount = 0 then raise exception 'Amount cannot be 0.'; end if;
  if p_wallet_id = 'w-system' then raise exception 'The system wallet cannot be adjusted.'; end if;

  select balance into v_bal from wallets where id = p_wallet_id for update;
  if not found then raise exception 'Wallet not found.'; end if;
  if coalesce(v_bal, 0) + p_amount < 0 then
    raise exception 'This would make the wallet negative (balance: % AED).', coalesce(v_bal, 0);
  end if;

  insert into wallets (id, owner_id, owner_type, balance) values ('w-system', 'SYSTEM', 'SYSTEM', 0)
  on conflict (id) do nothing;
  update wallets set balance = balance + p_amount where id = p_wallet_id;
  update wallets set balance = balance - p_amount where id = 'w-system';

  insert into transactions (id, from_wallet_id, to_wallet_id, amount, type, remarks, created_by_user_id)
  values (v_tx,
          case when p_amount >= 0 then 'w-system' else p_wallet_id end,
          case when p_amount >= 0 then p_wallet_id else 'w-system' end,
          abs(p_amount), 'ADJUSTMENT',
          coalesce(nullif(trim(p_remarks), ''), 'Adjustment of ' || p_amount || ' AED'), u.id);

  perform app_log(u.id, 'WALLET_ADJUSTMENT', 'Adjusted wallet ' || p_wallet_id || ' by ' || p_amount || ' AED');
  perform app_notify('cash', null);
  return json_build_object('transaction_id', v_tx);
end $$;

create or replace function api_reverse_transaction(p_transaction_id text, p_reason text)
returns json language plpgsql security definer set search_path = public, pg_temp as $$
declare
  u    users := app_require(array['Admin', 'Accountant']);
  o    transactions;
  v_to numeric;
  v_tx text := app_new_id('tx-');
begin
  select * into o from transactions where id = p_transaction_id for update;
  if not found then raise exception 'Transaction not found.'; end if;
  if o.type = 'REVERSAL' then raise exception 'Cannot reverse a reversal.'; end if;
  if exists (select 1 from transactions where type = 'REVERSAL' and related_transaction_id = o.id) then
    raise exception 'This transaction was already reversed.';
  end if;

  if o.to_wallet_id is not null and o.to_wallet_id <> 'w-system' then
    select balance into v_to from wallets where id = o.to_wallet_id for update;
    if coalesce(v_to, 0) < o.amount then
      raise exception 'Recipient wallet has insufficient funds (% AED) to reverse % AED.', coalesce(v_to, 0), o.amount;
    end if;
  end if;
  if o.from_wallet_id is not null then
    perform 1 from wallets where id = o.from_wallet_id for update;
  end if;

  if o.to_wallet_id is not null then
    update wallets set balance = balance - o.amount where id = o.to_wallet_id;
  end if;
  if o.from_wallet_id is not null then
    update wallets set balance = balance + o.amount where id = o.from_wallet_id;
  end if;

  insert into transactions (id, from_wallet_id, to_wallet_id, amount, type, site_id, related_transaction_id, remarks, created_by_user_id)
  values (v_tx, o.to_wallet_id, o.from_wallet_id, o.amount, 'REVERSAL', o.site_id, o.id,
          'REVERSAL of ' || o.id || '. Reason: ' || coalesce(nullif(trim(p_reason), ''), 'Correction'), u.id);

  perform app_log(u.id, 'TRANSACTION_REVERSAL', 'Reversed ' || o.id || '. Reason: ' || coalesce(p_reason, ''));
  perform app_notify('cash', o.site_id);
  return json_build_object('transaction_id', v_tx);
end $$;

create or replace function api_import_coupons(p_site_id text, p_rows jsonb)
returns json language plpgsql security definer set search_path = public, pg_temp as $$
declare
  u        users := app_require(array['Admin']);
  v_site   sites;
  v_count  int;
  v_errors json;
begin
  if p_site_id is null then raise exception 'Choose a site for the coupons.'; end if;
  select * into v_site from sites where id = p_site_id;
  if not found then raise exception 'Site not found.'; end if;
  if v_site.subscription_expiry is not null and v_site.subscription_expiry <= now() then
    raise exception 'This site''s subscription has expired. Renew it before importing more stock.';
  end if;
  if jsonb_typeof(p_rows) <> 'array' then raise exception 'Rows must be a list.'; end if;
  if jsonb_array_length(p_rows) > 5000 then raise exception 'Import at most 5000 codes at a time.'; end if;

  create temp table _imp on commit drop as
  select r.ord::int as ord,
         trim(r.v ->> 'code')    as code,
         trim(r.v ->> 'profile') as profile_key,
         nullif(trim(r.v ->> 'cost'), '')       as cost_txt,
         nullif(trim(r.v ->> 'sale_price'), '') as sale_txt,
         null::text    as profile_id,
         null::numeric as cost,
         null::numeric as sale_price,
         null::text    as error,
         null::text    as new_id
  from jsonb_array_elements(p_rows) with ordinality as r(v, ord);

  update _imp set error = 'Missing code or profile' where coalesce(code, '') = '' or coalesce(profile_key, '') = '';

  update _imp i set profile_id = p.id
    from coupon_profiles p
   where i.error is null and (lower(p.id) = lower(i.profile_key) or lower(p.name) = lower(i.profile_key));
  update _imp set error = 'Profile "' || profile_key || '" not found' where error is null and profile_id is null;

  update _imp set error = 'Invalid cost/sale price'
   where error is null and ((cost_txt is not null and cost_txt !~ '^\d+(\.\d+)?$')
                         or (sale_txt is not null and sale_txt !~ '^\d+(\.\d+)?$'));

  -- duplicates inside the pasted list
  update _imp i set error = 'Duplicate code "' || i.code || '" in this import'
   where i.error is null and exists (select 1 from _imp j where j.code = i.code and j.ord < i.ord and j.error is null);
  -- duplicates already in the database
  update _imp i set error = 'Duplicate code "' || i.code || '"'
   where i.error is null and exists (select 1 from coupons c where c.code = i.code);

  update _imp i set
    cost       = coalesce(i.cost_txt::numeric, sp.cost_price, p.cost_price, 0),
    sale_price = coalesce(i.sale_txt::numeric, sp.sale_price, p.sale_price, 0),
    new_id     = app_new_id('c-')
  from coupon_profiles p
  left join site_prices sp on sp.profile_id = p.id and sp.site_id = p_site_id
  where i.error is null and p.id = i.profile_id;

  with ins as (
    insert into coupons (id, code, profile_id, site_id, cost, sale_price, status)
    select new_id, code, profile_id, p_site_id, cost, sale_price, 'Available'
    from _imp where error is null order by ord
    on conflict (code) do nothing
    returning id
  )
  insert into coupon_history (coupon_id, action, details, user_id)
  select id, 'CREATED', 'Imported. Site: ' || v_site.name, u.username from ins;
  get diagnostics v_count = row_count;

  select coalesce(json_agg('Row ' || ord || ': ' || error order by ord), '[]'::json) into v_errors
  from _imp where error is not null;

  perform app_log(u.id, 'CSV_IMPORT', 'Imported ' || v_count || ' coupons into ' || v_site.name
                  || '. Errors: ' || json_array_length(v_errors));
  if v_count > 0 then perform app_notify('stock', p_site_id); end if;
  return json_build_object('success', true, 'count', v_count, 'errors', v_errors);
end $$;

create or replace function api_delete_coupons(p_ids text[])
returns json language plpgsql security definer set search_path = public, pg_temp as $$
declare u users := app_require(array['Admin']); v_deleted int; v_sold int;
begin
  select count(*) into v_sold from coupons where id = any (p_ids) and status = 'Sold';
  delete from coupons where id = any (p_ids) and status is distinct from 'Sold';
  get diagnostics v_deleted = row_count;
  perform app_log(u.id, 'BULK_COUPON_DELETION', 'Deleted ' || v_deleted || ' coupons'
                  || case when v_sold > 0 then ' (' || v_sold || ' sold coupons kept)' else '' end);
  if v_deleted > 0 then perform app_notify('stock', null); end if;
  return json_build_object('count', v_deleted, 'skipped_sold', v_sold);
end $$;

create or replace function api_add_site(p_name text, p_location text) returns json
language plpgsql security definer set search_path = public, pg_temp as $$
declare u users := app_require(array['Admin']); v_id text;
begin
  if coalesce(trim(p_name), '') = '' then raise exception 'Site name is required.'; end if;
  v_id := 'site-' || regexp_replace(lower(trim(p_name)), '\s+', '-', 'g') || '-' || (extract(epoch from now()) * 1000)::bigint;
  insert into sites (id, name, location, status) values (v_id, trim(p_name), coalesce(trim(p_location), ''), 'Active');
  perform app_log(u.id, 'SITE_CREATION', 'Created site ' || trim(p_name));
  perform app_notify('setup', null);
  return json_build_object('id', v_id);
end $$;

create or replace function api_delete_site(p_site_id text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare u users := app_require(array['Admin']); v_name text;
begin
  select name into v_name from sites where id = p_site_id;
  if not found then raise exception 'Site not found.'; end if;
  if exists (select 1 from coupons where site_id = p_site_id) then
    raise exception 'This site still has coupons. Delete its unsold coupons first (sold coupons are kept for records).';
  end if;
  delete from sites where id = p_site_id;
  perform app_log(u.id, 'SITE_DELETION', 'Deleted site: ' || v_name);
  perform app_notify('setup', null);
end $$;

create or replace function api_update_site_sms(p_site_id text, p_enabled boolean) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare u users := app_require(array['Admin']);
begin
  update sites set sms_enabled = p_enabled where id = p_site_id;
  if not found then raise exception 'Site not found.'; end if;
  perform app_log(u.id, 'SITE_SMS_TOGGLE', 'SMS ' || case when p_enabled then 'enabled' else 'disabled' end || ' for site ' || p_site_id);
  perform app_notify('setup', null);
end $$;

create or replace function api_update_site_subscription(p_site_id text, p_expiry timestamptz) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare u users := app_require(array['Admin']); v_name text;
begin
  update sites set subscription_expiry = p_expiry where id = p_site_id returning name into v_name;
  if not found then raise exception 'Site not found.'; end if;
  perform app_log(u.id, 'SITE_SUBSCRIPTION_UPDATE',
    case when p_expiry is null then 'Cleared subscription expiry for ' || v_name || ' (lifetime access)'
         else 'Set subscription for ' || v_name || ' to renew/expire on ' || to_char(p_expiry, 'DD Mon YYYY HH24:MI') end);
  perform app_notify('setup', null);
end $$;

create or replace function api_add_profile(
  p_name text, p_validity_days integer, p_price numeric, p_sale_price numeric, p_cost_price numeric, p_description text
) returns json language plpgsql security definer set search_path = public, pg_temp as $$
declare u users := app_require(array['Admin']); v_id text;
begin
  if coalesce(trim(p_name), '') = '' then raise exception 'Profile name is required.'; end if;
  if exists (select 1 from coupon_profiles where lower(name) = lower(trim(p_name))) then
    raise exception 'A profile with this name already exists.';
  end if;
  v_id := 'cp-' || regexp_replace(lower(trim(p_name)), '\s+', '-', 'g') || '-' || (extract(epoch from now()) * 1000)::bigint;
  insert into coupon_profiles (id, name, validity_days, price, sale_price, cost_price, description, status)
  values (v_id, trim(p_name), coalesce(p_validity_days, 0), coalesce(p_price, 0), coalesce(p_sale_price, 0),
          coalesce(p_cost_price, 0), p_description, 'Active');
  perform app_log(u.id, 'PROFILE_CREATION', 'Created profile ' || trim(p_name));
  perform app_notify('setup', null);
  return json_build_object('id', v_id);
end $$;

create or replace function api_delete_profile(p_profile_id text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare u users := app_require(array['Admin']); v_name text;
begin
  select name into v_name from coupon_profiles where id = p_profile_id;
  if not found then raise exception 'Profile not found.'; end if;
  if exists (select 1 from coupons where profile_id = p_profile_id) then
    raise exception 'Coupons still use this profile. Delete its unsold coupons first.';
  end if;
  delete from coupon_profiles where id = p_profile_id;
  perform app_log(u.id, 'PROFILE_DELETION', 'Deleted profile: ' || v_name);
  perform app_notify('setup', null);
end $$;

create or replace function api_set_site_price(p_site_id text, p_profile_id text, p_sale_price numeric, p_cost_price numeric)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare u users := app_require(array['Admin']); p coupon_profiles;
begin
  select * into p from coupon_profiles where id = p_profile_id;
  if not found then raise exception 'Profile not found.'; end if;
  if coalesce(p_sale_price, p.sale_price) < 0 or coalesce(p_cost_price, p.cost_price) < 0 then
    raise exception 'Prices cannot be negative.';
  end if;
  insert into site_prices (site_id, profile_id, sale_price, cost_price)
  values (p_site_id, p_profile_id, coalesce(p_sale_price, p.sale_price, 0), coalesce(p_cost_price, p.cost_price, 0))
  on conflict (site_id, profile_id) do update
    set sale_price = excluded.sale_price, cost_price = excluded.cost_price;
  perform app_log(u.id, case when p_sale_price is null then 'PROFILE_ASSIGNED' else 'UPDATE_SITE_PRICE' end,
    case when p_sale_price is null then 'Assigned profile ' || p.name || ' to site ' || p_site_id
         else 'Updated price for profile ' || p.name || ' at site ' || p_site_id || ' to ' || p_sale_price || ' AED' end);
  perform app_notify('setup', null);
end $$;

create or replace function api_unassign_profile(p_site_id text, p_profile_id text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare u users := app_require(array['Admin']);
begin
  delete from site_prices where site_id = p_site_id and profile_id = p_profile_id;
  perform app_log(u.id, 'PROFILE_UNASSIGNED', 'Unassigned profile ' || p_profile_id || ' from site ' || p_site_id);
  perform app_notify('setup', null);
end $$;

create or replace function api_add_user(
  p_username text, p_password text, p_role text, p_name text, p_site_ids text[] default '{}'
) returns json language plpgsql security definer set search_path = public, pg_temp as $$
declare u users := app_require(array['Admin']); v_id text; v_uname text := trim(coalesce(p_username, ''));
begin
  if v_uname = '' or coalesce(trim(p_name), '') = '' then raise exception 'Username and name are required.'; end if;
  if length(coalesce(p_password, '')) < 4 then raise exception 'Password must be at least 4 characters.'; end if;
  if p_role not in ('Admin','Owner','Super Owner','Manager','Super Staff','Staff','Accountant') then
    raise exception 'Unknown role %', p_role;
  end if;
  if exists (select 1 from users where lower(username) = lower(v_uname)) then
    raise exception 'Username "%" is already taken.', v_uname;
  end if;

  v_id := 'u-' || regexp_replace(lower(v_uname), '\s+', '-', 'g') || '-' || (extract(epoch from now()) * 1000)::bigint;
  insert into users (id, username, password, role, name) values (v_id, v_uname, p_password, p_role, trim(p_name));

  if p_role in ('Staff', 'Super Staff', 'Manager') then
    insert into wallets (id, owner_id, owner_type, balance) values ('w-' || v_id || '-sales', v_id, 'USER_SALES', 0);
  end if;
  if p_role <> 'Staff' then
    insert into wallets (id, owner_id, owner_type, balance) values ('w-' || v_id || '-collection', v_id, 'USER_COLLECTION', 0);
  end if;

  insert into user_sites (user_id, site_id)
  select v_id, s from unnest(coalesce(p_site_ids, '{}')) s where exists (select 1 from sites where id = s)
  on conflict do nothing;

  perform app_log(u.id, 'USER_CREATION', 'Created user ' || v_uname || ' (' || p_role || ')');
  perform app_notify('setup', null);
  return json_build_object('id', v_id);
end $$;

create or replace function api_delete_user(p_user_id text) returns json
language plpgsql security definer set search_path = public, pg_temp as $$
declare u users := app_require(array['Admin']); t users; v_bal numeric; v_has_history boolean;
begin
  select * into t from users where id = p_user_id;
  if not found then raise exception 'User not found.'; end if;
  if t.id = u.id then raise exception 'You cannot delete your own account.'; end if;
  if t.id = 'u-sysadmin' then raise exception 'Cannot delete the system administrator.'; end if;

  select coalesce(sum(balance), 0) into v_bal from wallets where owner_id = t.id;
  if v_bal <> 0 then
    raise exception '% still holds % AED. Collect or adjust their wallet to 0 first.', t.name, v_bal;
  end if;

  v_has_history := exists (select 1 from coupons where sold_by_user_id = t.id)
                or exists (select 1 from transactions where created_by_user_id = t.id)
                or exists (select 1 from cash_collections where collected_from_user_id = t.id or collected_by_user_id = t.id);

  delete from sessions where user_id = t.id;
  if v_has_history then
    update users set is_active = false where id = t.id;
    delete from user_sites where user_id = t.id;
    perform app_log(u.id, 'USER_DELETION', 'Disabled user (has history): ' || t.username);
    perform app_notify('setup', null);
    return json_build_object('deleted', false, 'disabled', true);
  end if;

  delete from wallets where owner_id = t.id
    and not exists (select 1 from transactions x where x.from_wallet_id = wallets.id or x.to_wallet_id = wallets.id);
  delete from users where id = t.id;
  perform app_log(u.id, 'USER_DELETION', 'Deleted user: ' || t.username);
  perform app_notify('setup', null);
  return json_build_object('deleted', true, 'disabled', false);
end $$;

create or replace function api_link_user_site(p_user_id text, p_site_id text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare u users := app_require(array['Admin']);
begin
  insert into user_sites (user_id, site_id) values (p_user_id, p_site_id);
  perform app_log(u.id, 'USER_LINK', 'Linked user ' || p_user_id || ' to site ' || p_site_id);
  perform app_notify('setup', null);
exception when unique_violation then
  raise exception 'User already linked to this site.';
end $$;

create or replace function api_unlink_user_site(p_user_id text, p_site_id text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare u users := app_require(array['Admin']);
begin
  delete from user_sites where user_id = p_user_id and site_id = p_site_id;
  perform app_log(u.id, 'USER_UNLINK', 'Unlinked user ' || p_user_id || ' from site ' || p_site_id);
  perform app_notify('setup', null);
end $$;

create or replace function api_update_settings(p jsonb) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare u users := app_require(array['Admin']);
begin
  insert into settings (id) values (1) on conflict (id) do nothing;
  update settings set
    low_stock_threshold           = greatest(1, coalesce((p ->> 'lowStockThreshold')::int, low_stock_threshold)),
    telegram_webhook_url          = coalesce(p ->> 'telegramWebhookUrl', telegram_webhook_url),
    whatsapp_notification_enabled = coalesce((p ->> 'whatsappNotificationEnabled')::boolean, whatsapp_notification_enabled),
    two_factor_enabled            = coalesce((p ->> 'twoFactorEnabled')::boolean, two_factor_enabled),
    sms_provider                  = coalesce(nullif(p ->> 'smsProvider', ''), sms_provider, 'twilio'),
    twilio_account_sid            = coalesce(p ->> 'twilioAccountSid', twilio_account_sid),
    twilio_auth_token             = coalesce(p ->> 'twilioAuthToken', twilio_auth_token),
    twilio_from_number            = coalesce(p ->> 'twilioFromNumber', twilio_from_number),
    msegat_user_name              = coalesce(p ->> 'msegatUserName', msegat_user_name),
    msegat_api_key                = coalesce(p ->> 'msegatApiKey', msegat_api_key),
    msegat_sender_name            = coalesce(p ->> 'msegatSenderName', msegat_sender_name)
  where id = (select min(id) from settings);
  perform app_log(u.id, 'SETTINGS_CHANGE', 'Updated system configuration');
  perform app_notify('setup', null);
end $$;

create or replace function api_reset_database() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare u users := app_require(array['Admin']);
begin
  delete from transactions;
  delete from coupon_history;
  delete from cash_collections;
  delete from audit_logs;
  delete from coupons;
  delete from wallets;
  delete from user_sites;
  delete from site_prices;
  delete from sessions where user_id not in (u.id, 'u-sysadmin');
  delete from users where id not in (u.id, 'u-sysadmin');
  delete from sites;
  delete from coupon_profiles;
  update settings set low_stock_threshold = 5, telegram_webhook_url = '',
                      whatsapp_notification_enabled = false, two_factor_enabled = false;
  insert into wallets (id, owner_id, owner_type, balance) values
    ('w-system', 'SYSTEM', 'SYSTEM', 0),
    ('w-' || u.id, u.id, 'USER', 0)
  on conflict (id) do nothing;
  perform app_log(u.id, 'DATABASE_RESET', 'Database reset');
  perform app_notify('setup', null);
end $$;

-- app_notify is private: the browser cannot send fake signals
revoke execute on function app_notify(text, text) from public, anon, authenticated;
do $$ begin
  grant execute on function app_notify(text, text) to service_role;
exception when undefined_object then null;
end $$;

notify pgrst, 'reload schema';
