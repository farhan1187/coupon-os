-- ═══════════════════════════════════════════════════════════════════════════
-- CouponOS v2 — STEP 2 of 2.  Run AFTER importing your CSV files.
-- (Also run it on a brand-new empty database — it creates the defaults.)
-- Safe to run more than once.
-- ═══════════════════════════════════════════════════════════════════════════

-- 1. Default rows (only if missing) ------------------------------------------
insert into settings (id, low_stock_threshold) values (1, 5) on conflict (id) do nothing;

insert into wallets (id, owner_id, owner_type, balance) values ('w-system', 'SYSTEM', 'SYSTEM', 0)
on conflict (id) do nothing;

-- A first Admin, only when the database has none.
-- Username: sysadmin   Password: ChangeMe!2026   ← change it after first login
insert into users (id, username, password, role, name)
select 'u-sysadmin', 'sysadmin', 'ChangeMe!2026', 'Admin', 'System Administrator'
where not exists (select 1 from users where role = 'Admin');

insert into wallets (id, owner_id, owner_type, balance)
select 'w-' || id, id, 'USER', 0 from users where id = 'u-sysadmin'
on conflict (id) do nothing;

-- 2. Hash any password that is still plain text ------------------------------
update users set password = password where password !~ '^\$2[aby]\$\d\d\$';

-- 3. Make sure every user has the wallets their role needs -------------------
insert into wallets (id, owner_id, owner_type, balance)
select 'w-' || id || '-sales', id, 'USER_SALES', 0 from users
where role in ('Staff', 'Super Staff', 'Manager')
on conflict (id) do nothing;

insert into wallets (id, owner_id, owner_type, balance)
select 'w-' || id || '-collection', id, 'USER_COLLECTION', 0 from users
where role <> 'Staff'
on conflict (id) do nothing;

-- 4. Move ID counters past the imported rows ---------------------------------
select setval(pg_get_serial_sequence('user_sites', 'id'),     greatest((select coalesce(max(id), 0) from user_sites), 1));
select setval(pg_get_serial_sequence('site_prices', 'id'),    greatest((select coalesce(max(id), 0) from site_prices), 1));
select setval(pg_get_serial_sequence('coupon_history', 'id'), greatest((select coalesce(max(id), 0) from coupon_history), 1));
select setval(pg_get_serial_sequence('settings', 'id'),       greatest((select coalesce(max(id), 0) from settings), 1));

-- 5. Data rules for all NEW rows (old rows are not re-checked, so this never fails)
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'coupons_status_chk') then
    alter table coupons add constraint coupons_status_chk
      check (status in ('Available', 'Assigned', 'Sold', 'Expired')) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'coupons_price_chk') then
    alter table coupons add constraint coupons_price_chk check (sale_price >= 0 and cost >= 0) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'users_role_chk') then
    alter table users add constraint users_role_chk
      check (role in ('Admin','Owner','Super Owner','Manager','Super Staff','Staff','Accountant')) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'transactions_amount_chk') then
    alter table transactions add constraint transactions_amount_chk check (amount >= 0) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'cash_collections_amount_chk') then
    alter table cash_collections add constraint cash_collections_amount_chk check (amount > 0) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'coupons_sold_has_seller_chk') then
    alter table coupons add constraint coupons_sold_has_seller_chk
      check (status <> 'Sold' or sold_at is not null) not valid;
  end if;
end $$;

-- One reversal per transaction, enforced by the database
create unique index if not exists transactions_one_reversal_uq
  on transactions (related_transaction_id) where type = 'REVERSAL';

-- Usernames unique ignoring upper/lower case (skipped if old data has clashes)
do $$
begin
  if exists (select lower(username) from users group by lower(username) having count(*) > 1) then
    raise notice 'Skipped case-insensitive username index: some usernames differ only by upper/lower case. Rename them, then re-run this file.';
  else
    create unique index if not exists users_username_lower_uq on users (lower(username));
  end if;
end $$;

-- 6. Refresh planner statistics so the new indexes are used right away -------
analyze;

-- 7. Health report ------------------------------------------------------------
select 'sites' as item, count(*)::text as value from sites
union all select 'coupon_profiles', count(*)::text from coupon_profiles
union all select 'users', count(*)::text from users
union all select 'coupons (all)', count(*)::text from coupons
union all select 'coupons available', count(*)::text from coupons where status = 'Available'
union all select 'coupons sold', count(*)::text from coupons where status = 'Sold'
union all select 'wallets', count(*)::text from wallets
union all select 'transactions', count(*)::text from transactions
union all select 'cash_collections', count(*)::text from cash_collections
union all select 'passwords still plain text (should be 0)', count(*)::text from users where password !~ '^\$2[aby]\$\d\d\$'
union all select 'user wallets below zero (check these)', count(*)::text from wallets where id <> 'w-system' and balance < 0
union all select 'same code sold twice (should be 0)', count(*)::text from (select code from coupons group by code having count(*) > 1) d
union all select 'Admin accounts', string_agg(username, ', ') from users where role = 'Admin';
