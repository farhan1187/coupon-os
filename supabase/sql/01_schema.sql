-- ═══════════════════════════════════════════════════════════════════════════
-- CouponOS — COMPLETE DATABASE  (v2)
--
-- STEP 1 of 2.  Run this whole file ONCE in a NEW Supabase project:
--   Dashboard → SQL Editor → New query → paste everything → Run
--
-- Then import your CSV files (see MIGRATION.md for the order), then run
-- 02_after_import.sql.
--
-- What is different from the old database:
--   • Login is checked inside the database. Passwords are stored as bcrypt
--     hashes (plain-text passwords from your CSV are hashed automatically).
--   • The browser can no longer write to any table directly. Every change
--     goes through a function that checks WHO is logged in and their ROLE.
--   • Selling is idempotent: a double-click / retry / slow network can never
--     sell two coupons for one sale. A second sale of the same package to the
--     same phone number within 3 minutes needs an explicit confirmation.
--   • Cash collections are idempotent too (no double collection on double-click).
--   • Dashboards and reports are computed in the database in ONE request
--     instead of downloading every sold coupon 1000 rows at a time.
--   • Proper indexes on every column the app filters or sorts by.
-- ═══════════════════════════════════════════════════════════════════════════

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;
create extension if not exists pg_trgm  with schema extensions;

-- Dubai time for now() / date maths inside the database
alter database postgres set timezone to 'Asia/Dubai';

-- ═══════════════════════════════════════════════════════════════════════════
-- 1. TABLES  (same table + column names as before, so your CSV exports import
--    straight in; new columns all have defaults)
-- ═══════════════════════════════════════════════════════════════════════════

create table if not exists sites (
  id                  text primary key default ('site-' || replace(gen_random_uuid()::text, '-', '')),
  name                text not null,
  location            text not null default '',
  status              text default 'Active',
  sms_enabled         boolean default true,
  subscription_expiry timestamptz            -- NULL = never expires
);

create table if not exists coupon_profiles (
  id            text primary key default ('cp-' || replace(gen_random_uuid()::text, '-', '')),
  name          text not null,
  validity_days integer not null,
  price         numeric not null default 0,
  sale_price    numeric not null default 0,
  cost_price    numeric not null default 0,
  description   text,
  status        text default 'Active'
);

create table if not exists users (
  id              text primary key default ('u-' || replace(gen_random_uuid()::text, '-', '')),
  username        text unique not null,
  password        text not null,             -- bcrypt hash (auto-hashed by trigger)
  role            text not null,
  name            text not null,
  two_fa_enabled  boolean default false,
  is_active       boolean not null default true,
  failed_attempts integer not null default 0,
  locked_until    timestamptz,
  created_at      timestamptz not null default now()
);

create table if not exists sessions (
  token_hash  text primary key,              -- sha256 of the token, never the token itself
  user_id     text not null references users(id) on delete cascade,
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null,
  last_seen   timestamptz not null default now()
);

create table if not exists user_sites (
  id      serial primary key,
  user_id text references users(id) on delete cascade,
  site_id text references sites(id) on delete cascade,
  unique (user_id, site_id)
);

create table if not exists site_prices (
  id         serial primary key,
  site_id    text references sites(id) on delete cascade,
  profile_id text references coupon_profiles(id) on delete cascade,
  sale_price numeric not null,
  cost_price numeric not null,
  unique (site_id, profile_id)
);

create table if not exists coupons (
  id                  text primary key default ('c-' || replace(gen_random_uuid()::text, '-', '')),
  code                text unique not null,
  profile_id          text references coupon_profiles(id),
  site_id             text references sites(id),
  cost                numeric not null default 0,
  sale_price          numeric not null default 0,
  status              text default 'Available',
  sold_by_user_id     text references users(id),
  customer_name       text,
  customer_phone      text,
  sold_at             timestamptz,
  created_at          timestamptz default now(),
  is_free             boolean default false,
  sale_request_id     uuid unique,            -- idempotency key of the sale that sold it
  sale_transaction_id text
);

create table if not exists coupon_history (
  id        serial primary key,
  coupon_id text references coupons(id) on delete cascade,
  action    text not null,
  details   text,
  user_id   text,
  timestamp timestamptz default now()
);

create table if not exists wallets (
  id         text primary key,
  owner_id   text not null,
  owner_type text not null,
  site_id    text,
  balance    numeric default 0
);

create table if not exists transactions (
  id                     text primary key default ('tx-' || replace(gen_random_uuid()::text, '-', '')),
  from_wallet_id         text references wallets(id),
  to_wallet_id           text references wallets(id),
  amount                 numeric not null,
  type                   text not null,
  site_id                text,
  related_transaction_id text,
  remarks                text,
  created_by_user_id     text references users(id),
  timestamp              timestamptz default now()
);

create table if not exists audit_logs (
  id        text primary key default ('log-' || replace(gen_random_uuid()::text, '-', '')),
  user_id   text,
  action    text not null,
  details   text,
  timestamp timestamptz default now()
);

create table if not exists cash_collections (
  id                     text primary key default ('cc-' || replace(gen_random_uuid()::text, '-', '')),
  collected_from_user_id text references users(id),
  collected_by_user_id   text references users(id),
  amount                 numeric not null,
  site_id                text,
  remarks                text,
  timestamp              timestamptz default now(),
  request_id             uuid unique,         -- idempotency key (double-click safe)
  transaction_id         text
);

create table if not exists settings (
  id                            serial primary key,
  low_stock_threshold           integer default 5,
  telegram_webhook_url          text default '',
  whatsapp_notification_enabled boolean default false,
  two_factor_enabled            boolean default false,
  sms_provider                  text default 'twilio',
  twilio_account_sid            text default '',
  twilio_auth_token             text default '',
  twilio_from_number            text default '',
  msegat_user_name              text default '',
  msegat_api_key                text default '',
  msegat_sender_name            text default ''
);

-- ═══════════════════════════════════════════════════════════════════════════
-- 2. INDEXES  (these are what make the dashboard / POS / logs fast)
-- ═══════════════════════════════════════════════════════════════════════════

-- POS: "next available coupon for this site+profile", and stock counts
create index if not exists coupons_stock_idx       on coupons (site_id, profile_id, status, created_at, id);
-- Sales log / dashboard / analytics (sold coupons by site + date)
create index if not exists coupons_sold_site_idx   on coupons (site_id, sold_at desc) where status = 'Sold';
create index if not exists coupons_sold_at_idx     on coupons (sold_at desc nulls last, id desc);
create index if not exists coupons_seller_idx      on coupons (sold_by_user_id, sold_at desc);
create index if not exists coupons_profile_idx     on coupons (profile_id);
-- Fast "contains" search on code / customer name / phone
create index if not exists coupons_code_trgm       on coupons using gin (code extensions.gin_trgm_ops);
create index if not exists coupons_cust_name_trgm  on coupons using gin (customer_name extensions.gin_trgm_ops);
create index if not exists coupons_cust_phone_trgm on coupons using gin (customer_phone extensions.gin_trgm_ops);

create index if not exists coupon_history_coupon_idx on coupon_history (coupon_id, timestamp);
create index if not exists transactions_ts_idx       on transactions (timestamp desc);
create index if not exists transactions_from_idx     on transactions (from_wallet_id);
create index if not exists transactions_to_idx       on transactions (to_wallet_id);
create index if not exists transactions_related_idx  on transactions (related_transaction_id);
create index if not exists audit_logs_ts_idx         on audit_logs (timestamp desc);
create index if not exists cash_collections_ts_idx   on cash_collections (timestamp desc);
create index if not exists user_sites_site_idx       on user_sites (site_id);
create index if not exists site_prices_profile_idx   on site_prices (profile_id);
create index if not exists wallets_owner_idx         on wallets (owner_id);
create index if not exists sessions_user_idx         on sessions (user_id);
create index if not exists sessions_expiry_idx       on sessions (expires_at);

-- ═══════════════════════════════════════════════════════════════════════════
-- 3. PASSWORD HASHING  — any plain-text password written to users.password
--    (CSV import, old data, admin creating a user) is bcrypt-hashed.
-- ═══════════════════════════════════════════════════════════════════════════

create or replace function hash_user_password() returns trigger
language plpgsql set search_path = public, extensions, pg_temp as $$
begin
  if new.password is not null and new.password !~ '^\$2[aby]\$\d\d\$' then
    new.password := extensions.crypt(new.password, extensions.gen_salt('bf', 10));
  end if;
  return new;
end $$;

drop trigger if exists users_hash_password on users;
create trigger users_hash_password before insert or update of password on users
  for each row execute function hash_user_password();

-- ═══════════════════════════════════════════════════════════════════════════
-- 4. SESSION HELPERS
--    The app sends its session token in the "x-session-token" HTTP header.
--    These functions turn that header into "who is calling".
-- ═══════════════════════════════════════════════════════════════════════════

create or replace function app_token() returns text
language plpgsql stable as $$
declare v text;
begin
  v := nullif(current_setting('request.headers', true), '')::json ->> 'x-session-token';
  if v is null or length(v) < 32 or length(v) > 128 then return null; end if;
  return v;
exception when others then
  return null;
end $$;

create or replace function app_token_hash(p_token text) returns text
language sql immutable set search_path = public, extensions, pg_temp as $$
  select encode(extensions.digest(p_token, 'sha256'), 'hex')
$$;

-- id of the logged-in user, or NULL
create or replace function app_uid() returns text
language sql stable security definer set search_path = public, extensions, pg_temp as $$
  select s.user_id
  from sessions s join users u on u.id = s.user_id
  where s.token_hash = app_token_hash(app_token())
    and s.expires_at > now()
    and u.is_active
$$;

create or replace function app_role() returns text
language sql stable security definer set search_path = public, pg_temp as $$
  select role from users where id = app_uid()
$$;

create or replace function app_is_admin() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(app_role() = 'Admin', false)
$$;

create or replace function app_my_site_ids() returns text[]
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(array_agg(site_id), '{}') from user_sites where user_id = app_uid()
$$;

-- Returns the caller (raises if not logged in / wrong role)
create or replace function app_require(p_roles text[] default null) returns users
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare u users;
begin
  select * into u from users where id = app_uid();
  if not found then
    raise exception 'SESSION_EXPIRED: Your session has expired. Please log in again.' using errcode = '28000';
  end if;
  if p_roles is not null and not (u.role = any (p_roles)) then
    raise exception 'You do not have permission to do this.' using errcode = '42501';
  end if;
  return u;
end $$;

-- Which sites may this user see?  Admin: the requested ones (NULL = all).
-- Everyone else: requested ∩ assigned (NULL = all assigned).
create or replace function app_scope_sites(u users, p_site_ids text[]) returns text[]
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare mine text[];
begin
  if u.role = 'Admin' then
    if p_site_ids is null or cardinality(p_site_ids) = 0 then return null; end if;
    return p_site_ids;
  end if;
  select coalesce(array_agg(site_id), '{}') into mine from user_sites where user_id = u.id;
  if p_site_ids is null or cardinality(p_site_ids) = 0 then return mine; end if;
  return array(select unnest(p_site_ids) intersect select unnest(mine));
end $$;

create or replace function app_log(p_user_id text, p_action text, p_details text) returns void
language sql security definer set search_path = public, pg_temp as $$
  insert into audit_logs (user_id, action, details) values (p_user_id, p_action, p_details);
$$;

-- Live updates: a tiny "something changed" signal to every open screen
-- (Supabase Realtime broadcast). It carries only the kind of change and the
-- site id — never codes, names, phones or amounts. The app then re-loads the
-- changed data through the secured functions. A failure here can never block
-- a sale (errors are swallowed).
create or replace function app_notify(p_type text, p_site_id text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform realtime.send(
    jsonb_build_object('type', p_type, 'site_id', p_site_id),
    'change', 'couponos-live', false);
exception when others then
  null;
end $$;

create or replace function app_new_id(p_prefix text) returns text
language sql volatile as $$
  select p_prefix || replace(gen_random_uuid()::text, '-', '')
$$;

-- ═══════════════════════════════════════════════════════════════════════════
-- 5. LOGIN / LOGOUT
-- ═══════════════════════════════════════════════════════════════════════════

create or replace function api_login(p_username text, p_password text) returns json
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare
  u users;
  v_token text;
  v_fails int;
begin
  select * into u from users where lower(username) = lower(trim(p_username));
  if not found or not u.is_active then
    perform extensions.crypt('timing-equaliser', extensions.gen_salt('bf', 10));
    return json_build_object('ok', false, 'error', 'Invalid username or password');
  end if;

  if u.locked_until is not null and u.locked_until > now() then
    return json_build_object('ok', false, 'error',
      'Too many wrong passwords. Try again in ' || ceil(extract(epoch from (u.locked_until - now())) / 60)::int || ' minute(s).');
  end if;

  if u.password <> extensions.crypt(coalesce(p_password, ''), u.password) then
    v_fails := u.failed_attempts + 1;
    update users set failed_attempts = v_fails,
                     locked_until = case when v_fails >= 8 then now() + interval '5 minutes' else null end
     where id = u.id;
    return json_build_object('ok', false, 'error', 'Invalid username or password');
  end if;

  update users set failed_attempts = 0, locked_until = null where id = u.id;
  delete from sessions where expires_at < now();

  v_token := encode(extensions.gen_random_bytes(32), 'hex');
  insert into sessions (token_hash, user_id, expires_at)
  values (app_token_hash(v_token), u.id, now() + interval '30 days');

  perform app_log(u.id, 'LOGIN', 'Logged in as ' || u.role);

  return json_build_object(
    'ok', true,
    'token', v_token,
    'user', json_build_object('id', u.id, 'username', u.username, 'role', u.role,
                              'name', u.name, 'two_fa_enabled', u.two_fa_enabled));
end $$;

create or replace function api_logout() returns void
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_uid text := app_uid();
begin
  if v_uid is not null then
    perform app_log(v_uid, 'LOGOUT', 'Logged out');
  end if;
  delete from sessions where token_hash = app_token_hash(app_token());
end $$;

-- Current user (NULL if the session is missing/expired). Slides expiry forward.
create or replace function api_me() returns json
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare u users; v_hash text := app_token_hash(app_token());
begin
  select * into u from users where id = app_uid();
  if not found then return null; end if;
  update sessions set last_seen = now(), expires_at = greatest(expires_at, now() + interval '30 days')
   where token_hash = v_hash and last_seen < now() - interval '1 hour';
  return json_build_object('id', u.id, 'username', u.username, 'role', u.role,
                           'name', u.name, 'two_fa_enabled', u.two_fa_enabled);
end $$;

-- ═══════════════════════════════════════════════════════════════════════════
-- 6. READ FUNCTIONS
-- ═══════════════════════════════════════════════════════════════════════════

-- Everything the app shell needs, in ONE request (no coupons — those are paged).
create or replace function api_bootstrap() returns json
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare u users := app_require();
begin
  return json_build_object(
    'sites',            (select coalesce(json_agg(t order by t.name), '[]'::json) from sites t),
    'coupon_profiles',  (select coalesce(json_agg(t order by t.name), '[]'::json) from coupon_profiles t),
    'users',            (select coalesce(json_agg(json_build_object(
                            'id', id, 'username', username, 'role', role, 'name', name,
                            'two_fa_enabled', two_fa_enabled, 'is_active', is_active) order by name), '[]'::json)
                         from users),
    'user_sites',       (select coalesce(json_agg(t), '[]'::json) from user_sites t),
    'site_prices',      (select coalesce(json_agg(t), '[]'::json) from site_prices t),
    'wallets',          (select coalesce(json_agg(t), '[]'::json) from wallets t),
    'transactions',     (select coalesce(json_agg(t), '[]'::json) from
                          (select * from transactions order by timestamp desc limit 500) t),
    'audit_logs',       (select coalesce(json_agg(t), '[]'::json) from
                          (select * from audit_logs order by timestamp desc limit 200) t),
    'settings',         (select row_to_json(t) from (select * from settings order by id limit 1) t),
    'cash_collections', (select coalesce(json_agg(t), '[]'::json) from
                          (select * from cash_collections order by timestamp desc limit 500) t)
  );
end $$;

create or replace function api_wallets() returns json
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  perform app_require();
  return (select coalesce(json_agg(t), '[]'::json) from wallets t);
end $$;

create or replace function api_recent(p_what text) returns json
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  perform app_require();
  if p_what = 'transactions' then
    return (select coalesce(json_agg(t), '[]'::json) from (select * from transactions order by timestamp desc limit 500) t);
  elsif p_what = 'cash_collections' then
    return (select coalesce(json_agg(t), '[]'::json) from (select * from cash_collections order by timestamp desc limit 500) t);
  elsif p_what = 'audit_logs' then
    return (select coalesce(json_agg(t), '[]'::json) from (select * from audit_logs order by timestamp desc limit 200) t);
  end if;
  raise exception 'Unknown list %', p_what;
end $$;

-- Stock counts per site + profile + status (all statuses)
create or replace function api_stock_counts()
returns table (site_id text, profile_id text, status text, count bigint)
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  perform app_require();
  return query
    select c.site_id, c.profile_id, c.status, count(*)::bigint
    from coupons c
    group by c.site_id, c.profile_id, c.status;
end $$;

-- Sold coupons for dashboards / analytics — ONE request, compact rows:
-- [code, sale_price, cost, sold_at, profile_id, site_id, sold_by_user_id, is_free]
create or replace function api_sales_rows(
  p_site_ids text[] default null, p_from timestamptz default null, p_to timestamptz default null,
  p_seller_id text default null, p_profile_id text default null
) returns json
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare u users := app_require(); v_sites text[];
begin
  v_sites := app_scope_sites(u, p_site_ids);
  return (
    select coalesce(json_agg(json_build_array(c.code, c.sale_price, c.cost, c.sold_at, c.profile_id,
                                              c.site_id, c.sold_by_user_id, c.is_free)
                             order by c.sold_at desc), '[]'::json)
    from coupons c
    where c.status = 'Sold'
      and (v_sites is null or c.site_id = any (v_sites))
      and (p_from is null or c.sold_at >= p_from)
      and (p_to is null or c.sold_at <= p_to)
      and (p_seller_id is null or c.sold_by_user_id = p_seller_id)
      and (p_profile_id is null or c.profile_id = p_profile_id)
  );
end $$;

-- Dashboard: sales grouped per Dubai day + site + profile + seller.
-- Rows: [day 'YYYY-MM-DD', site_id, profile_id, seller_id, is_free, count, revenue, cost]
-- A year of sales becomes a few thousand small rows instead of every coupon.
create or replace function api_sales_daily(p_site_ids text[] default null, p_from timestamptz default null)
returns json
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare u users := app_require(); v_sites text[];
begin
  v_sites := app_scope_sites(u, p_site_ids);
  return (
    select coalesce(json_agg(json_build_array(d.day, d.site_id, d.profile_id, d.seller, d.is_free, d.n, d.revenue, d.cost)), '[]'::json)
    from (
      select to_char(c.sold_at at time zone 'Asia/Dubai', 'YYYY-MM-DD') as day,
             c.site_id, c.profile_id, c.sold_by_user_id as seller, coalesce(c.is_free, false) as is_free,
             count(*) as n, sum(c.sale_price) as revenue, sum(c.cost) as cost
      from coupons c
      where c.status = 'Sold'
        and (v_sites is null or c.site_id = any (v_sites))
        and (p_from is null or c.sold_at >= p_from)
      group by 1, 2, 3, 4, 5
    ) d
  );
end $$;

-- Totals for the Sales Log (same filters as the list, incl. search)
create or replace function api_sales_summary(
  p_site_ids text[] default null, p_profile_id text default null, p_seller_id text default null,
  p_status text default null, p_from timestamptz default null, p_to timestamptz default null,
  p_search text default null
) returns json
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare u users := app_require(); v_sites text[]; v_q text;
begin
  v_sites := app_scope_sites(u, p_site_ids);
  v_q := nullif(trim(coalesce(p_search, '')), '');
  return (
    select json_build_object('total_revenue', coalesce(sum(sale_price), 0),
                             'total_cost',    coalesce(sum(cost), 0),
                             'total_sales',   count(*))
    from coupons c
    where (v_sites is null or c.site_id = any (v_sites))
      and (p_profile_id is null or c.profile_id = p_profile_id)
      and (p_seller_id is null or c.sold_by_user_id = p_seller_id)
      and (p_status is null or c.status = p_status)
      and (p_from is null or c.sold_at >= p_from)
      and (p_to is null or c.sold_at <= p_to)
      and (u.role = 'Admin' or c.status = 'Sold')
      and (v_q is null or c.code ilike '%' || v_q || '%' or c.customer_name ilike '%' || v_q || '%'
                       or c.customer_phone ilike '%' || v_q || '%')
  );
end $$;

-- ═══════════════════════════════════════════════════════════════════════════
-- 7. SELL A COUPON  (atomic + idempotent + repeat-number guard)
-- ═══════════════════════════════════════════════════════════════════════════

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

-- ═══════════════════════════════════════════════════════════════════════════
-- 8. CASH COLLECTION  (rules decided in the database, not by the browser)
--
--   From Staff        → by Super Staff / Manager / Owner / Accountant / Admin   (sales wallet)
--   From Super Staff  → by Super Staff / Manager / Owner / Accountant / Admin   (sales, then collection)
--   From Manager      → by Manager / Owner / Accountant / Admin                 (sales, then collection)
--   From Owner        → by Accountant / Admin                                   (collection wallet)
--   Everyone except Admin must share a site with the person they collect from.
-- ═══════════════════════════════════════════════════════════════════════════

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

-- ═══════════════════════════════════════════════════════════════════════════
-- 9. WALLET ADJUSTMENT + REVERSAL
-- ═══════════════════════════════════════════════════════════════════════════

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

-- ═══════════════════════════════════════════════════════════════════════════
-- 10. COUPON STOCK (Admin)
-- ═══════════════════════════════════════════════════════════════════════════

-- p_rows: [{"code": "...", "profile": "<name or id>", "cost": 10, "sale_price": 15}, ...]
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

-- ═══════════════════════════════════════════════════════════════════════════
-- 11. SITES / PROFILES / PRICES (Admin)
-- ═══════════════════════════════════════════════════════════════════════════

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

-- ═══════════════════════════════════════════════════════════════════════════
-- 12. USERS (Admin)
-- ═══════════════════════════════════════════════════════════════════════════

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

-- Deletes the user. If they have sales / cash history, the account is
-- DISABLED instead (history must keep pointing at a real user).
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

create or replace function api_reset_user_password(p_user_id text, p_new_password text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare u users := app_require(array['Admin']); v_name text;
begin
  if length(coalesce(p_new_password, '')) < 4 then raise exception 'Password must be at least 4 characters.'; end if;
  update users set password = p_new_password, failed_attempts = 0, locked_until = null
   where id = p_user_id returning username into v_name;
  if not found then raise exception 'User not found.'; end if;
  delete from sessions where user_id = p_user_id;   -- log them out everywhere
  perform app_log(u.id, 'PASSWORD_RESET', 'Reset password for ' || v_name);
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

-- ═══════════════════════════════════════════════════════════════════════════
-- 13. SETTINGS + RESET (Admin)
-- ═══════════════════════════════════════════════════════════════════════════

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

-- Wipes ALL business data. Keeps the Admin who runs it (and u-sysadmin).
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

-- ═══════════════════════════════════════════════════════════════════════════
-- 14. SECURITY: Row Level Security + grants
--     The browser (anon key) can only SELECT, and only what the logged-in
--     user may see. All writes go through the api_* functions above.
-- ═══════════════════════════════════════════════════════════════════════════

do $$
declare t text;
begin
  foreach t in array array['sites','coupon_profiles','users','sessions','user_sites','site_prices','coupons',
                           'coupon_history','wallets','transactions','audit_logs','cash_collections','settings']
  loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on table %I from anon, authenticated, public', t);
  end loop;
end $$;

-- users + sessions: no direct access at all (passwords / tokens)
-- everything else: logged-in users may read
do $$
declare t text;
begin
  foreach t in array array['sites','coupon_profiles','user_sites','site_prices','coupon_history',
                           'wallets','transactions','audit_logs','cash_collections','settings']
  loop
    execute format('grant select on table %I to anon, authenticated', t);
    execute format('drop policy if exists %I on %I', t || '_read', t);
    execute format('create policy %I on %I for select to anon, authenticated using ((select app_uid()) is not null)',
                   t || '_read', t);
  end loop;
end $$;

-- coupons: Admin sees everything. Others only see SOLD coupons of their own
-- sites (or that they sold) — unsold codes are never exposed to the browser.
grant select on table coupons to anon, authenticated;
drop policy if exists coupons_read on coupons;
create policy coupons_read on coupons for select to anon, authenticated using (
  (select app_is_admin())
  or (status = 'Sold' and (
        sold_by_user_id = (select app_uid())
        or site_id = any ((select app_my_site_ids())::text[])))
);

-- Sequences are used only inside functions
revoke all on all sequences in schema public from anon, authenticated;

-- Functions: helpers are private, api_* are callable from the app
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function
  app_token(), app_token_hash(text), app_uid(), app_role(), app_is_admin(), app_my_site_ids()
  to anon, authenticated;
grant execute on function
  api_login(text, text), api_logout(), api_me(),
  api_bootstrap(), api_wallets(), api_recent(text), api_stock_counts(),
  api_sales_rows(text[], timestamptz, timestamptz, text, text),
  api_sales_daily(text[], timestamptz),
  api_sales_summary(text[], text, text, text, timestamptz, timestamptz, text),
  api_sell_coupon(text, text, text, text, text, boolean, uuid, boolean),
  api_collect_cash(text, numeric, text, text, uuid),
  api_wallet_adjustment(text, numeric, text),
  api_reverse_transaction(text, text),
  api_import_coupons(text, jsonb),
  api_delete_coupons(text[]),
  api_add_site(text, text), api_delete_site(text), api_update_site_sms(text, boolean),
  api_update_site_subscription(text, timestamptz),
  api_add_profile(text, integer, numeric, numeric, numeric, text), api_delete_profile(text),
  api_set_site_price(text, text, numeric, numeric), api_unassign_profile(text, text),
  api_add_user(text, text, text, text, text[]), api_delete_user(text),
  api_reset_user_password(text, text),
  api_link_user_site(text, text), api_unlink_user_site(text, text),
  api_update_settings(jsonb), api_reset_database()
  to anon, authenticated;

-- app_notify stays private; only the server-side Edge Function may call it
do $$ begin
  grant execute on function app_notify(text, text) to service_role;
exception when undefined_object then null;  -- role exists only on Supabase
end $$;

-- Stop new tables/functions from being auto-exposed to the anon key
alter default privileges in schema public revoke all on tables    from anon, authenticated;
alter default privileges in schema public revoke all on functions from anon, authenticated;
alter default privileges in schema public revoke all on sequences from anon, authenticated;

-- Give reports a bit more time than Supabase's 3-second anon default
alter role anon set statement_timeout = '15s';

-- Tell the API to pick up the new functions immediately
notify pgrst, 'reload schema';
notify pgrst, 'reload config';
