-- ============================================================================
-- SQL Test: Security audit remediation (docs/SECURITY_AUDIT_2026-12-19.md)
-- Covers C1, H1, H2, H3, M2, M3, M5, L1
-- ============================================================================

BEGIN;
SELECT plan(14);

-- ---------------------------------------------------------------------------
-- Fixtures (as postgres)
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, email) VALUES
    ('00000000-0000-0000-0000-0000000a0001', 'audit_seller_a@test.com'),
    ('00000000-0000-0000-0000-0000000a0002', 'audit_seller_b@test.com'),
    ('00000000-0000-0000-0000-0000000a0003', 'audit_buyer@test.com'),
    ('00000000-0000-0000-0000-0000000a0004', 'audit_superadmin@test.com')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.user_roles (user_id, role, granted_at) VALUES
    ('00000000-0000-0000-0000-0000000a0001', 'seller'::public.app_role, NOW() + INTERVAL '1 minute'),
    ('00000000-0000-0000-0000-0000000a0002', 'seller'::public.app_role, NOW() + INTERVAL '1 minute')
ON CONFLICT (user_id, role) DO NOTHING;

INSERT INTO public.user_roles (user_id, role, staff_role, granted_at) VALUES
    ('00000000-0000-0000-0000-0000000a0004', 'admin'::public.app_role, 'superAdmin'::public.admin_staff_role, NOW() + INTERVAL '1 minute')
ON CONFLICT (user_id, role) DO UPDATE SET staff_role = EXCLUDED.staff_role;

INSERT INTO public.seller_stores (id, owner_id, name, shop_slug, is_approved, is_suspended) VALUES
    ('00000000-0000-0000-0000-0000000b0001', '00000000-0000-0000-0000-0000000a0001', 'Audit Store A', 'audit-store-a', TRUE, FALSE),
    ('00000000-0000-0000-0000-0000000b0002', '00000000-0000-0000-0000-0000000a0002', 'Audit Store B', 'audit-store-b', TRUE, FALSE)
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.products (id, seller_store_id, name, price, stock_quantity, is_active, approval_status) VALUES
    ('00000000-0000-0000-0000-0000000c0002', '00000000-0000-0000-0000-0000000b0002', 'Audit Product B', 1000.00, 10, TRUE, 'Approved')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.buyer_orders (id, customer_user_id, customer_name, customer_email, order_number, amount, total_amount, grand_total, status, payment_status, payment_method) VALUES
    ('ORD-AUDIT-0001', '00000000-0000-0000-0000-0000000a0003', 'Buyer', 'audit_buyer@test.com', 'ORD-AUDIT-0001', 1000.00, 1000.00, 1000.00, 'Pending', 'Pending', 'Cash on Delivery')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.order_items (id, order_id, product_id, seller_store_id, product_name, unit_price, quantity, total_price) VALUES
    ('00000000-0000-0000-0000-0000000d0001', 'ORD-AUDIT-0001', '00000000-0000-0000-0000-0000000c0002', '00000000-0000-0000-0000-0000000b0002', 'Audit Product B', 1000.00, 1, 1000.00)
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.platform_vouchers (id, code, discount_type, discount_value, min_order_amount, usage_limit, times_used, per_user_limit, is_active) VALUES
    ('00000000-0000-0000-0000-0000000e0001', 'AUDITONCE', 'fixed', 100.00, 0.00, NULL, 0, 1, TRUE),
    ('00000000-0000-0000-0000-0000000e0002', 'AUDITFULL', 'fixed', 100.00, 0.00, 5, 5, 10, TRUE)
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.voucher_redemptions (platform_voucher_id, user_id, order_id, discount_applied) VALUES
    ('00000000-0000-0000-0000-0000000e0001', '00000000-0000-0000-0000-0000000a0003', 'ORD-AUDIT-0001', 100.00);

-- ---------------------------------------------------------------------------
-- H2. Voucher limits
-- ---------------------------------------------------------------------------
SELECT is(
    (public.internal_evaluate_platform_voucher('AUDITONCE', 2000, '00000000-0000-0000-0000-0000000a0003', FALSE)->>'valid')::BOOLEAN,
    FALSE,
    'H2: per_user_limit blocks a second redemption by the same buyer'
);
SELECT is(
    (public.internal_evaluate_platform_voucher('AUDITFULL', 2000, '00000000-0000-0000-0000-0000000a0001', FALSE)->>'valid')::BOOLEAN,
    FALSE,
    'H2: usage_limit blocks redemption once times_used reaches the limit'
);
SELECT is(
    (public.internal_evaluate_platform_voucher('AUDITONCE', 2000, '00000000-0000-0000-0000-0000000a0001', FALSE)->>'discount_amount')::NUMERIC,
    100.00::NUMERIC,
    'H2: a fresh buyer still gets the voucher discount'
);

-- ---------------------------------------------------------------------------
-- H1. Function exposure
-- ---------------------------------------------------------------------------
SELECT is(
    has_function_privilege('anon', 'public.get_seller_wallet_summary(uuid)', 'EXECUTE'),
    FALSE,
    'H1: anon cannot execute get_seller_wallet_summary'
);
SELECT is(
    (SELECT COUNT(*)::INT
     FROM pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace
       AND p.prosecdef
       AND has_function_privilege('anon', p.oid, 'EXECUTE')
       AND p.proname NOT IN ('is_approved_active_seller_store', 'owns_seller_store', 'has_permission',
                             'is_admin', 'get_current_user_role', 'quote_order', 'get_flash_sale_products')),
    0,
    'H1: no SECURITY DEFINER function outside the allow-list is executable by anon'
);
SELECT is(
    has_function_privilege('authenticated', 'public.internal_evaluate_platform_voucher(text,numeric,uuid,boolean)', 'EXECUTE'),
    FALSE,
    'H1: internal helpers are not callable by authenticated users'
);

-- ---------------------------------------------------------------------------
-- M2. price / regular_price stay equal
-- ---------------------------------------------------------------------------
UPDATE public.products SET price = 750.00 WHERE id = '00000000-0000-0000-0000-0000000c0002';
SELECT is(
    (SELECT regular_price FROM public.products WHERE id = '00000000-0000-0000-0000-0000000c0002'),
    750.00::NUMERIC,
    'M2: updating price also updates the charged regular_price'
);

-- ---------------------------------------------------------------------------
-- C1. Seller A cannot cancel an order that only contains Store B items
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" = '{"sub": "00000000-0000-0000-0000-0000000a0001", "role": "authenticated"}';

SELECT throws_like(
    $$ SELECT public.cancel_order('ORD-AUDIT-0001', NULL, 'sabotage'); $$,
    '%Access denied%',
    'C1: a seller passing no store id cannot cancel another store''s order'
);
SELECT throws_like(
    $$ SELECT public.cancel_order('ORD-AUDIT-0001', '00000000-0000-0000-0000-0000000b0001'::uuid, 'sabotage'); $$,
    '%Access denied%',
    'C1: a seller cannot cancel using their own store id on an order without their items'
);

-- M3. Seller B edits an approved product name -> back to review
SET LOCAL "request.jwt.claims" = '{"sub": "00000000-0000-0000-0000-0000000a0002", "role": "authenticated"}';
UPDATE public.products SET name = 'Audit Product B (swapped)' WHERE id = '00000000-0000-0000-0000-0000000c0002';
RESET ROLE;
SELECT is(
    (SELECT approval_status FROM public.products WHERE id = '00000000-0000-0000-0000-0000000c0002'),
    'PendingReview',
    'M3: content edit by the seller resets approval to PendingReview'
);

-- M5. Seller A inserts a KYC row claiming Approved -> stored as Pending
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" = '{"sub": "00000000-0000-0000-0000-0000000a0001", "role": "authenticated"}';
INSERT INTO public.seller_kyc_documents (seller_store_id, document_type, document_url, status)
VALUES ('00000000-0000-0000-0000-0000000b0001', 'CNIC', '00000000-0000-0000-0000-0000000a0001/cnic.jpg', 'Approved');
RESET ROLE;
SELECT is(
    (SELECT status FROM public.seller_kyc_documents WHERE seller_store_id = '00000000-0000-0000-0000-0000000b0001' ORDER BY 1 LIMIT 1),
    'Pending',
    'M5: sellers cannot self-approve KYC documents'
);

-- L1. Users cannot change their own profiles.role
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" = '{"sub": "00000000-0000-0000-0000-0000000a0003", "role": "authenticated"}';
SELECT throws_ok(
    $$ UPDATE public.profiles SET role = 'admin' WHERE id = '00000000-0000-0000-0000-0000000a0003'; $$,
    '42501',
    NULL,
    'L1: profiles.role is not user-writable'
);

-- H3. superAdmin cannot make themselves (or anyone) Owner through assign_user_role
SET LOCAL "request.jwt.claims" = '{"sub": "00000000-0000-0000-0000-0000000a0004", "role": "authenticated"}';
SELECT throws_like(
    $$ SELECT public.assign_user_role('00000000-0000-0000-0000-0000000a0004'::uuid, 'owner'::public.app_role); $$,
    '%prohibited%',
    'H3: self-assignment through assign_user_role is blocked'
);
SELECT throws_like(
    $$ SELECT public.assign_user_role('00000000-0000-0000-0000-0000000a0003'::uuid, 'owner'::public.app_role); $$,
    '%admin_assign_staff_role%',
    'H3: privileged roles cannot be granted through assign_user_role'
);
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
