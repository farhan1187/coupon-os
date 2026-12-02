# CouponOS v2 — Move to the new database

Do the steps in this order. It takes about 20–30 minutes.

## 1. Export your old data (old Supabase project)

Table Editor → open each table → **Export → Export as CSV**. Export all 12 tables:

`sites`, `coupon_profiles`, `users`, `user_sites`, `site_prices`, `wallets`, `coupons`,
`coupon_history`, `transactions`, `audit_logs`, `cash_collections`, `settings`

> Tip: stop sales for these minutes (tell staff), so no sale happens between export and switch-over.

## 2. Create the new database (new Supabase project)

SQL Editor → New query → paste **all** of `supabase/sql/01_schema.sql` → **Run**.

## 3. Import the CSV files — in THIS order

Table Editor → open the table → **Insert → Import data from CSV**:

1. `sites`
2. `coupon_profiles`
3. `users`  ← old plain-text passwords are hashed automatically
4. `user_sites`
5. `site_prices`
6. `wallets`
7. `coupons`
8. `coupon_history`
9. `transactions`
10. `audit_logs`
11. `cash_collections`
12. `settings`

The order matters (a coupon points to a site, profile and user, so those must exist first).

If `coupon_profiles` fails on `validity_days`, your old column held text like "30 Days" —
change those cells to plain numbers (30) in the CSV and import again.

## 4. Finish

SQL Editor → paste **all** of `supabase/sql/02_after_import.sql` → **Run**.

It shows a small report at the end. Check:
- `passwords still plain text` = **0**
- `same code sold twice` = **0**
- `user wallets below zero` — if not 0, look at those wallets (old data problem, fix with a wallet adjustment)

If the database was empty (no import), it creates the first Admin:
**sysadmin / ChangeMe!2026** — log in and change it (Users → Reset PW).

## 5. Connect the app

Copy `.env.example` to `.env` and fill in the NEW project's values
(Project Settings → API → Project URL and the publishable / anon key):

```
VITE_SUPABASE_URL=https://xxxx.supabase.co
VITE_SUPABASE_KEY=sb_publishable_xxxx
```

Then `npm install` and `npm run build`, and deploy as before.
(If you host on Vercel/Netlify, add the same two values in the host's Environment Variables.)

Everybody must log in once again. Passwords are the same as before.

## 6. Coupon API (Edge Function `insert-coupon`), only if you use it

The default key `couponosMain` was removed (it was written in the code, so anyone could use it).
Set your own and redeploy:

```
supabase secrets set INSERT_COUPON_API_KEY=<long random text>
supabase functions deploy insert-coupon
```

---

## What changed (short)

| Problem | Fix |
|---|---|
| Double-click / slow network sold 2 coupons | Every sale has a request id. The database returns the first result for a repeat — tested with 10 clicks at the same moment → 1 coupon. |
| Same phone got 2 coupons by mistake | A 2nd sale of the same package to the same number within 3 minutes asks "Sell another one?" first. |
| Dashboard slow | Dashboard loads 2 small summaries instead of every sold coupon (1000 at a time). App start = 1 request instead of 11. Indexes added. |
| Anyone with the app link could read every password and change any money | Login is checked in the database, passwords are bcrypt-hashed, the browser cannot write to tables. Every action checks the user's role. Unsold coupon codes are only visible to Admin. |
| Sale price could differ from the price on the screen | The sale always uses the site price shown on the POS. |
| Cash collection double-click | Collected once only. Collection rules are checked in the database. |
| Telegram low-stock message sent by every open browser | Sent once, by the device that made the sale. |
| Coupon import downloaded every code to check duplicates | Checked in the database. Import buttons were not waiting, so the form never closed. |
| "API pull" inserted 2 random fake codes into real stock | Disabled. |
| "Reset PW" button did nothing | Now sets a new password and logs the user out everywhere. |
| Deleting a user with sales failed | User with history is disabled instead (history stays correct). Users holding cash cannot be deleted. |
| Two reversals of one transaction possible | Only one, enforced by the database. |
| Dashboard "sold" count always 0, manager month stats used only last 1000 coupons, fake "↑ 24%" | Fixed. |

---

## Update 03 — live updates (run once, after the steps above)

SQL Editor → paste all of `supabase/sql/03_live_updates.sql` → **Run** ("Run without RLS" if asked).
It does not change or delete data. It makes every action send a small "something changed"
signal (type of change + site id only), so open screens refresh the changed numbers within ~1 second.

Check in Supabase → **Project Settings → Realtime**: the setting that allows **only private
channels** must stay **off** (default), otherwise the signals are not delivered.

If live updates ever stop, nothing breaks: the app still loads fresh data on every page
open, site change and when a tab comes back to the front.
