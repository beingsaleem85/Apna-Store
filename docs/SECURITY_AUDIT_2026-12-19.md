# Security Audit: Apna Store / Elegant Marketplace

**Date:** 2026-12-19
**Commit audited:** `dcb69d8` (master, clean tree)
**Stack:** Flutter (web + Android) client, Supabase (Postgres + RLS + RPC + Storage + Edge Functions), Vercel hosting.

> This file describes exploitable weaknesses. Keep it out of any public repository until the Critical and High items are fixed.

---

## 1. Summary

The backend has a solid baseline. RLS is on for every table, every `SECURITY DEFINER` function pins `search_path`, sensitive tables use column-level grants, audit and wallet ledgers are append-only, the signup trigger never trusts client metadata, and online payments are blocked on the server. No secrets were found in the repo or its git history.

The problems are in a few RPCs where the permission logic has gaps, and in checkout business rules that regressed in later migrations.

| Severity | Count | Items |
|---|---|---|
| Critical | 1 | C1 |
| High | 3 | H1, H2, H3 |
| Medium | 6 | M1 to M6 |
| Low | 9 | L1 to L9 |

**Fix first:** C1 (any seller can cancel any order), H1 (anonymous users can read seller wallet balances), H2 (voucher limits not enforced), H3 (superAdmin can make themselves Owner).

---

## 2. Scope and method

- **Database:** all 31 files in `supabase/migrations/`. I replayed them in order (including `DROP`/`CREATE OR REPLACE` and function overloads) to rebuild the **final** state: 101 function signatures, 87 RLS policies, and all `GRANT`/`REVOKE` statements. I then read every security-definer function that `anon` or `authenticated` can call. `supabase/full_database_setup.sql` contains the same vulnerable code.
- **Edge functions:** `supabase/functions/deactivate-user`, `reactivate-user`.
- **Client:** `lib/` auth provider, router guards, services; `web/index.html`; `vercel.json`; Android manifest and Gradle.
- **Secrets:** working tree plus full git history (26 commits).

**Limits:** This was a static review. Docker was not running, so nothing was executed against a database. I could not see production Supabase dashboard settings (Auth, SMTP, network restrictions) or the deployed schema. Confirm that production matches the migrations. I did not run a dependency CVE scan.

---

## 3. Findings

### C1. Critical: any seller can cancel any order on the platform

**Where:** `public.cancel_order(text, uuid, text)` in `supabase/migrations/20260811000000_phase_11_orders_returns_reviews_chat_notifications.sql:654-777`. This is still the live definition.

**Problem:** Authorization depends on the caller's role from `get_current_user_role()`:

```sql
IF v_actor_role = 'buyer' THEN  -- ownership checked
...
IF v_actor_role = 'seller' AND p_seller_store_id IS NOT NULL THEN  -- store ownership checked
```

- A **seller who passes `p_seller_store_id = NULL`** skips every check. The loop then cancels the fulfillments of **every store** in the order, restores stock, sets the order to `Cancelled`, and notifies the buyer.
- Any role other than `buyer` or `seller` is never checked at all. That includes legacy `admin` rows without a staff role, which `has_permission()` deliberately denies elsewhere.
- `get_current_user_role()` returns the most recently granted role. A buyer who later becomes a seller is therefore treated as a seller.

**Exploit:** An approved seller calls `rpc('cancel_order', {p_order_id: 'ORD-XXXXXXXX'})` for each order ID. Order IDs are `ORD-` plus 8 hex characters, and sellers see them for their own orders. This could wipe out a competitor's sales or the whole platform's.

**Fix:** Rewrite the function's authorization to deny by default:

```sql
IF v_customer_user_id = v_actor_id THEN
    -- buyer path: status must be Pending/Processing
ELSIF p_seller_store_id IS NOT NULL
      AND public.owns_seller_store(p_seller_store_id)
      AND EXISTS (SELECT 1 FROM public.order_items
                  WHERE order_id = p_order_id AND seller_store_id = p_seller_store_id) THEN
    -- seller path: only own store's fulfillment
ELSIF public.has_permission('orders', 'cancel') THEN
    -- staff path
ELSE
    RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
END IF;
```

Also add `REVOKE ALL ON FUNCTION public.cancel_order(TEXT, UUID, TEXT) FROM PUBLIC, anon;`, check the deactivated-account gate, and restore **variant** stock (the function already does this, but `seller_update_fulfillment_status` does not; see L7).

---

### H1. High: unauthenticated users can read any seller's wallet balances

**Where:** `public.get_seller_wallet_summary(uuid)` in `20260834000000_ledger_math_cron_and_shipping_hardening.sql:63`.

```sql
IF auth.uid() IS NOT NULL AND NOT (has_permission(...)) THEN
    -- ownership check
ELSE
    v_target_store_id := p_seller_store_id;   -- anonymous callers land here
END IF;
```

The function is `SECURITY DEFINER` and is **never revoked from `PUBLIC`/`anon`**. Postgres grants `EXECUTE` to `PUBLIC` by default. When `auth.uid()` is NULL, the caller falls into the "trusted" branch.

**Exploit:** With only the public anon/publishable key:

```
POST /rest/v1/rpc/get_seller_wallet_summary {"p_seller_store_id":"<uuid>"}
```

This returns available, held, pending and paid-out balances. Approved store IDs are readable by `anon` through the `seller_stores` SELECT policy, so every seller's finances can be scraped.

**Fix:** Make an unauthenticated caller fail closed (`IF auth.uid() IS NULL THEN RAISE ...`). Then run `REVOKE ALL ON FUNCTION public.get_seller_wallet_summary(UUID) FROM PUBLIC, anon;`. If `pg_cron` needs to call it, run that job as `postgres`/`service_role`.

**Systemic fix:** Many definer functions rely on Postgres's default `PUBLIC` execute grant (the "rev: -" rows in the appendix). Add one migration that revokes execute from `PUBLIC, anon` on every function in `public` and then grants back explicitly:

```sql
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC, anon;
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.quote_order(JSONB,TEXT,TEXT), public.get_flash_sale_products(INT),
      public.is_approved_active_seller_store(UUID) TO anon;   -- only intended public RPCs
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO authenticated;   -- then tighten per function
```

---

### H2. High: voucher usage limits are not enforced at checkout

**Where:** the final `create_atomic_order(jsonb,jsonb,text,text,text,text)` in `20260833000000_shipping_governance_escrow_audit_and_normalization.sql:543` ("Apply Voucher if provided").

`20260817000000_task3_real_vouchers_and_redemptions.sql` correctly enforced `usage_limit`, `per_user_limit`, incremented `times_used` and wrote `voucher_redemptions`. The later rewrite **removed all of that**. It now checks only `is_active`, the date window and `min_order_amount`.

**Impact:** Any buyer can apply the same voucher on unlimited orders. A "first order only" or "limit 100" code becomes unlimited, and `times_used`/redemption reporting stays at 0.

**Fix:** Restore the task3 logic inside the order transaction: lock the voucher row `FOR UPDATE`, check `times_used < usage_limit`, check the per-user count from `voucher_redemptions`, increment `times_used`, and insert the redemption. Reject an invalid code instead of silently ignoring it. Add a regression test in `supabase/tests/`.

Note that `quote_order` uses its own hard-coded discounts (500, 200, 10%), so the checkout preview can differ from the amount actually charged. Make both call one shared voucher function.

---

### H3. High: superAdmin can escalate to Owner through `assign_user_role`

**Where:** `public.assign_user_role(uuid, app_role)` in `20260806000000_phase_6_rbac_admin_audit.sql:185`.

The function checks only `has_permission('roles','assign')`. superAdmin holds that permission (`'superAdmin','*','*'`). It then inserts **any** `app_role`, including `owner` and `super_admin`, for **any** user, **including the caller**.

This bypasses every guard in `admin_assign_staff_role` (no self-assignment, Owner role prohibited, only Owner can create superAdmin) and in `admin_revoke_staff_role`. A user with `role = 'owner'` satisfies `is_admin()` and is shielded by `deactivate_user_account` ("Deactivation of the Owner role is prohibited"), so the escalation cannot be undone from the app.

**Fix:** Drop `assign_user_role` and `assign_role_permission`, which also lets super_admin edit `role_permissions`, or restrict them:
- reject `new_role IN ('owner','super_admin','admin')` (staff roles go through `admin_assign_staff_role` only);
- reject `target_user_id = auth.uid()`;
- `REVOKE ALL ... FROM PUBLIC, anon`.

---

### M1. Medium: client route guards trust user-editable metadata

**Where:** `lib/core/routes/app_router.dart:80`

```dart
final role = session.user.appMetadata['role'] ?? session.user.userMetadata?['role'];
```

`userMetadata` is writable by the user (`supabase.auth.updateUser(UserAttributes(data: {'role': 'owner'}))`). Setting it opens every admin and seller screen. The comment says "trusted server-controlled", which is not true.

`lib/core/services/supabase_service.dart:30-36` also reads `profiles.role`, and users can write that column: `GRANT UPDATE (full_name, email, phone, role) ON public.profiles TO authenticated` at `20260831000000_...:468`.

**Impact:** The server still enforces access through RLS and RPCs, so this exposes admin UI rather than data. However, it leaks internal tooling, invites probing, and any future endpoint that forgets a server check becomes directly reachable.

**Fix:** Route on `AppAuthProvider.currentRole`, which is loaded from `user_roles`, or on a custom JWT claim set by a Supabase Auth hook in `app_metadata`. Never use `userMetadata`. Remove `role` from the `profiles` UPDATE grant and drop the legacy `profiles.role` column or stop reading it. Note that `_fetchRoleFromDatabase` uses `.maybeSingle()` on a table that can hold several rows per user (buyer plus seller), which throws and falls back to `buyer`. Select all roles and pick the highest.

---

### M2. Medium: the displayed price can differ from the charged price

`products` has both `price` and `regular_price`. Sellers can update `price` (`20260808000000_phase_8_catalog_and_inventory.sql:122`). The sync trigger `sync_product_price_and_sku` only copies one into the other when the target is NULL, so after the first save the two drift apart.

- Listings and `quote_order` use `price`.
- `create_atomic_order` charges `COALESCE(sale_price, regular_price)`.

**Impact:** A seller can advertise a low `price` and charge the old, higher `regular_price`, or the other way round. Buyers are charged an amount they were not shown. This is a consumer-protection and chargeback risk.

**Fix:** Keep one canonical column. Either drop `regular_price` or make the trigger always set `NEW.regular_price := NEW.price` on UPDATE. Use the same expression in the quote and the order. Add `CHECK (sale_price IS NULL OR sale_price <= price)`.

---

### M3. Medium: edits after approval skip moderation

Sellers may update `name, description, price, sale_price, category_id, image_url, category` on approved products, and nothing resets `approval_status`. An approved listing can be swapped for prohibited, counterfeit or misleading content without review.

**Fix:** Add a `BEFORE UPDATE` trigger: when any content column changes and the caller is not staff, set `approval_status = 'PendingReview'`. You could allow small price changes within a tolerance.

---

### M4. Medium: checkout abuse (stock lock-up, suspended stores, inactive variants)

Issues in `create_atomic_order`:

1. **No rate limit or open-order cap.** Stock is decremented as soon as a COD order is placed. A throwaway account can place many COD orders to reserve a competitor's entire inventory at no cost. `enforce_rate_limit` exists but is only used by chat.
2. **Store status is not checked.** Products from a store that was later **suspended** stay purchasable, because the function is `SECURITY DEFINER` and bypasses the RLS that hides them. Add `public.is_approved_active_seller_store(v_product.seller_store_id)`.
3. **Variant `is_active` is not checked**, even though the error message says it is.
4. Quantities rely only on the `order_items.quantity > 0` CHECK. Validate them explicitly (1 to a sane maximum) before touching stock.
5. Sellers can order their own products, which enables fake verified-purchase reviews.

**Fix:** Call `PERFORM public.enforce_rate_limit('create_order', 5, 600)`, cap a user's unfulfilled COD orders, add the store and variant checks, and block `seller_store.owner_id = auth.uid()`.

---

### M5. Medium: sellers can self-approve KYC records

`GRANT INSERT (..., status, ...) ON public.seller_kyc_documents TO authenticated` at `20260805000000_authoritative_schema_and_rls.sql:584`. The RLS policy only checks store ownership, so a seller can insert a row with `status = 'Approved'`. Store approval itself is protected (`is_approved` is not grantable), but any admin screen or report that trusts KYC `status` would be misled.

**Fix:** Remove `status`, and `submitted_by` and `id`, from the INSERT grant. Enforce `submitted_by = auth.uid()` in `WITH CHECK`.

---

### M6. Medium: authentication hardening (check the production dashboard)

`supabase/config.toml` (local) shows `minimum_password_length = 6`, `password_requirements = ""`, `enable_confirmations = false`, `secure_password_change = false`. If production uses the same settings:

- set the minimum length to at least 8, enable **leaked-password protection** and character requirements;
- enable email confirmation, because unconfirmed emails let attackers register under someone else's address;
- enable `secure_password_change` (reauthentication);
- set the production `site_url` / redirect allow-list to the real domain only;
- configure custom SMTP plus CAPTCHA (hCaptcha/Turnstile) on signup and password reset.

---

### Low

| ID | Issue | Where | Fix |
|---|---|---|---|
| L1 | Users can freely change `profiles.email` and `phone`. Email can diverge from the auth email (spoofing in admin/seller views), and the phone used for the fraud-blacklist check is self-reported. | `20260831...:468` | Drop `email` from the grant (sync it from `auth.users`). Verify phone by OTP before trusting it. |
| L2 | CSP allows `'unsafe-inline' 'unsafe-eval'` and `https://unpkg.com`. `connect-src https: wss:` permits any host. | `vercel.json` | Remove unpkg if unused. Limit `connect-src` to `https://<ref>.supabase.co wss://<ref>.supabase.co`. Add `Strict-Transport-Security`. |
| L3 | Edge functions use `Access-Control-Allow-Origin: *`, return raw `err.message`, and import unpinned `esm.sh/@supabase/supabase-js@2` and `std@0.168.0`. | `supabase/functions/*/index.ts` | Restrict the origin to your domain, return generic errors, pin exact versions. Also check that `action` only accepts the known values. |
| L4 | Android `allowBackup` is unset (defaults to true), so stored Supabase refresh tokens end up in device backups. | `AndroidManifest.xml` | `android:allowBackup="false"` (or `dataExtractionRules`). Use `flutter_secure_storage` as the auth storage. |
| L5 | `get_order_tracking_events` and `seller_update_fulfillment_status` grant access to legacy `role = 'admin'` directly, unlike `has_permission()`, which denies legacy admin. | `20260814...:116`, `20260832...` | Use `has_permission('orders','view')` / `('orders','release')` consistently. |
| L6 | `is_order_refundable` can be called anonymously and reveals whether an order exists and its status. Order IDs are only 32 bits (`ORD-` + 8 hex). | `20260833...` | Revoke from anon. Use longer, random order IDs. |
| L7 | `seller_update_fulfillment_status` restores only `products.stock_quantity` on cancel, never variant stock. `submit_return_request` has no row lock (concurrent requests can over-return) and no return window. | `20260832...` | Restore `product_variants` too. Lock the `order_items` row `FOR UPDATE`. Enforce N days after delivery. |
| L8 | Any authenticated user, not just sellers, can upload into their own folder of the **public** `product-images` / `seller-store-media` buckets, which allows free hosting of arbitrary images. | `20260807...`, `20260808...` | Add `public.owns_seller_store(...)` or a seller-role check to the INSERT policies. |
| L9 | Duplicate and overlapping policies on `categories`, `buyer_orders`, `wallet_accounts`, `user_roles`, `seller_payout_requests`. Old permissive policies stay active alongside newer strict ones (policies are OR-ed). `commission_rules` and `role_permissions` are readable by everyone. | see appendix | Drop superseded policies explicitly so each table has one SELECT policy per audience. |

---

## 4. What is already done well

- RLS is enabled on all 48 tables. No table is left open.
- All 76 `SECURITY DEFINER` functions set `search_path`, which blocks search-path hijacking.
- Column-level grants on `seller_stores`, `products`, `product_variants`, `profiles`: sellers cannot set `is_approved`, `approval_status`, `commission_rate`, `balance` or stock directly.
- `handle_new_user` always assigns `buyer` and ignores signup metadata.
- `audit_logs`, `admin_audit_logs` and `wallet_transactions` are append-only (revoked DML plus tamper triggers). `internal_*` helpers are revoked from all client roles.
- Online payments are blocked on the server (COD only) until signed webhooks exist.
- Storage: the KYC and return-evidence buckets are private, with per-user folder policies. All buckets have size and MIME limits.
- Staff-role governance (`admin_assign_staff_role` / `admin_revoke_staff_role`) blocks self-assignment and Owner changes. H3 is the gap next to it.
- No secrets in the repo or git history. `deploy-vercel.ps1` contains only the publishable key, which is meant to be public. `.env*`, keystores and `key.properties` are git-ignored.
- Security headers on Vercel: `X-Frame-Options DENY`, `nosniff`, `Referrer-Policy`, `Permissions-Policy`, CSP.

---

## 5. Recommended order of work

1. **Now:** one migration fixing C1, H1 (plus the systemic `REVOKE EXECUTE ... FROM PUBLIC, anon`), H2, H3, each with a test in `supabase/tests/`.
2. **This sprint:** M1 (router), M2 (single price column), M4 (rate limit and checks), M5, plus the production Auth settings in M6.
3. **Next:** M3 moderation trigger, the Low items, and clean-up of duplicate policies.
4. **Ongoing:** run `supabase db lint` and the Supabase Security Advisor after each migration. Add a CI check that fails if any `SECURITY DEFINER` function in `public` is executable by `anon` without being on an allow-list.

---

## 6. Fix status (2026-12-19)

Fixes are in the working tree, not yet committed or deployed. Database changes are in `supabase/migrations/20260835000000_security_audit_remediation.sql` and `20260836000000_rls_policy_consolidation.sql`, both also appended to `supabase/full_database_setup.sql`.

**Verification.** All 33 migrations applied cleanly to a fresh local database. All 423 pgTAP tests pass (21 files), including 28 new ones in `supabase/tests/security_audit_remediation_test.sql` and `security_audit_l9_policy_test.sql`. An anonymous REST smoke test showed the storefront still loads and the wallet and cancel RPCs are refused. The web build boots under the new CSP with no violations. `flutter test` result: 355 pass (including 4 new tests for secure session storage), 2 fail. Both failures were already there before these fixes: they still expect the old "Apna Store" branding.

| ID | Status | What changed |
|---|---|---|
| C1 | Fixed | `cancel_order` denies by default. Three paths are allowed: the buyer (not Shipped or Delivered), the owner of a store with items in the order, or staff with `orders.cancel`. Only top admins can cancel Shipped or Delivered fulfillments. Stock is restored once. Each cancellation is audit-logged. |
| H1 | Fixed | The wallet summary fails closed for callers with no identity. A systemic change revokes EXECUTE from PUBLIC and anon on every function in `public`, except a short allow-list. Default privileges were changed so new functions are not exposed. `internal_*` helpers are not callable by clients. |
| H2 | Fixed | One shared voucher evaluator, used by validate, quote and checkout. It enforces active state, dates, `usage_limit`, `per_user_limit` and minimum order. At checkout it locks the voucher row, increments `times_used` and records a redemption. Invalid codes are rejected instead of being silently ignored. |
| H3 | Fixed | `assign_user_role` refuses self-assignment and the owner, super_admin and admin roles. `assign_role_permission` is owner-only and refuses wildcards. |
| M1 | Fixed | Route guards and login read the role from `user_roles` (highest role wins), then from `app_metadata`. They no longer read it from `user_metadata` or `profiles.role`. |
| M2 | Fixed | `price` and `regular_price` are always kept equal. Quote and checkout use the same price expression and the same shipping helper. `sale_price <= price` is enforced on new writes. |
| M3 | Fixed | When a seller edits the name, description, image or category of an approved product, it goes back to `PendingReview`. |
| M4 | Fixed | Checkout now has a rate limit (5 per 10 min), a cap of 10 open orders, and quantity limits of 1–100 with at most 50 lines. It blocks suspended or unapproved stores, inactive variants and buying from your own store. |
| M5 | Fixed | KYC rows inserted by sellers are always `Pending` and attributed to the caller. |
| M6 | Partly fixed (local only) | `config.toml`: minimum length 8, lowercase, uppercase and a digit required, email confirmation on, secure password change on. The sign-up and change-password forms enforce the same rule. **Still to do in the production dashboard:** the same settings, plus leaked-password protection, CAPTCHA, custom SMTP and the `site_url` / redirect allow-list. |
| L1 | Partly fixed | `profiles.role` is no longer writable by users. `email` always mirrors `auth.users`. Phone is still self-reported, and OTP verification is not built. |
| L2 | Fixed | The CSP no longer allows `unsafe-inline` / `unsafe-eval` scripts or unpkg. `connect-src` allows HTTPS only, because Flutter web loads images with `fetch`, and allows WebSockets only to the project's Supabase host. Added HSTS, `frame-ancestors 'none'`, `form-action 'self'` and COOP. |
| L3 | Fixed | Edge functions use a CORS allow-list (`ALLOWED_ORIGINS` secret), return generic errors, pin `supabase-js@2.45.4`, and validate `user_id` (UUID), `action` and the reason length. |
| L4 | Fixed | `allowBackup="false"` and `fullBackupContent="false"`. On Android and iOS the Supabase session is now stored in the encrypted OS keystore via `flutter_secure_storage` (`lib/core/services/secure_session_storage.dart`). A session left in SharedPreferences by an older app version is moved over and deleted on first launch, so users stay signed in. Web keeps the default browser storage, because the browser has no OS keystore. |
| L5 | Fixed | `get_order_tracking_events` and `seller_update_fulfillment_status` use `has_permission()` only. |
| L6 | Fixed | Anon cannot execute `is_order_refundable` (systemic revoke). New order numbers have 16 hex characters. |
| L7 | Fixed | Variant stock is restored on cancellation. Return requests lock the item row, enforce a 30-day window from delivery, and accept evidence only from the buyer's own storage folder. The client was also sending the wrong parameter name (`p_evidence_paths` instead of `p_evidence_urls`); that is fixed. |
| L8 | Fixed | Uploads to `product-images` and `seller-store-media` require owning a store. |
| L9 | Fixed | Superseded policies were dropped on `categories`, `wallet_accounts`, `user_roles`, `seller_payout_requests` and KYC. `buyer_orders` now has one read policy: the buyer, a seller with items in the order, or staff with `orders.view` (no more legacy `is_admin()`). `order_items` uses the same staff rule. `commission_rules` is no longer public: reading needs `commission.view` and writing needs `commission.edit`. `role_permissions` shows users only their own roles' rows, and the full matrix only to staff with `roles.view`. No table in `public` has more than one read policy. |

**Production rollout (2026-12-20):**

- A backup of the production schema and data was taken first, outside the repo: `D:\AntiGravity\apna_store_backups\2026-12-19_pre_security_migration\`.
- Migrations `20260835000000`, `20260836000000` and `20260837000000` were applied to production (`ycpcddegzsdjdnrnoxpk`) without errors.
- `20260837000000_cms_banner_policy_fix.sql` was added during rollout. The `cms_banners` policies checked `user_roles` directly, and anonymous visitors cannot read that table, so banners failed for every logged-out visitor. The policies now use `has_permission()`.
- Live API check: the storefront reads (categories, stores, brands, banners, flash sale, quote) work for logged-out visitors. The wallet and cancel RPCs, `commission_rules`, `role_permissions` and `buyer_orders` are refused.
- Edge functions `deactivate-user` and `reactivate-user` were deployed; production had none before. The production site is in their default CORS allow-list, so the `ALLOWED_ORIGINS` secret is optional. Other origins are refused, and so are calls without a logged-in user.
- Still manual in the Supabase dashboard: the password rules, email confirmation, leaked-password protection, CAPTCHA, SMTP, and the site URL / redirect allow-list.

**Email confirmation and CAPTCHA support in the app (2026-12-20):**

- Sign-up handles "Confirm email": with no session it shows a check-your-email message, and a seller's store is created at their first sign-in. It stays off until SMTP (which needs your own domain) is set up.
- Every sign-in, sign-up and password-reset form shows a Cloudflare Turnstile check when the app is built with `TURNSTILE_SITE_KEY`, and sends the token to Supabase. Without the key the forms work as before.
- Roll out CAPTCHA in this order, or nobody can sign in:
  1. Create a Turnstile widget in Cloudflare (Managed mode) with hostnames `apna-store-sigma.vercel.app` and `localhost`.
  2. Set the **site key** (public) as the Vercel env var `TURNSTILE_SITE_KEY` (Production and Preview), redeploy, and check that the widget appears.
  3. Only then enable CAPTCHA in Supabase: Authentication → Attack Protection → Turnstile, with the **secret key**.
  4. Android/iOS builds also need `--dart-define=TURNSTILE_SITE_KEY=...`; builds without it can't sign in once CAPTCHA is on.
- To turn CAPTCHA off: disable it in Supabase first, then remove the Vercel env var.

**Behaviour changes to expect after deploying:**

- Orders of Rs. 5000 or more now get free shipping at checkout, matching what the quote already showed.
- Existing products whose `sale_price` is above `price` can't be saved until that is corrected.
- Users need a store before they can upload product or store images.
- On a web page refresh, the router may briefly treat a staff user as a buyer until their role loads.
- Edge functions only answer browsers from origins listed in `ALLOWED_ORIGINS`. Set it before deploying: `supabase secrets set ALLOWED_ORIGINS="https://<your-domain>"`.

---

## Appendix: final function privileges (from replaying the migrations)

"rev" shows explicit `REVOKE ... FROM` (`-` = none, so `PUBLIC`/`anon` keep default EXECUTE). Functions marked † have the issues above.

```
cancel_order †                     rev: -               checks role only for buyer / seller+store
get_seller_wallet_summary †        rev: -               anon falls into trusted branch
assign_user_role †                 rev: public,anon     roles.assign only; any role, self allowed
create_atomic_order †              rev: public,anon     voucher limits missing
is_order_refundable                rev: -   +anon       status oracle
quote_order                        rev: -   +anon       intended public
get_flash_sale_products            rev: -   +anon       intended public
admin_* (most)                     rev: -               protected by has_permission() (anon → false)
internal_* / release_mature_*      rev: public,anon,authenticated  OK
```
