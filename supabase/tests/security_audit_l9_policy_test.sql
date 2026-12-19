-- ============================================================================
-- SQL Test: L9 policy consolidation (docs/SECURITY_AUDIT_2026-12-19.md)
-- ============================================================================

BEGIN;
SELECT plan(14);

-- ---------------------------------------------------------------------------
-- Fixtures (as postgres)
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, email) VALUES
    ('00000000-0000-0000-0000-0000000f0001', 'l9_seller_a@test.com'),
    ('00000000-0000-0000-0000-0000000f0002', 'l9_seller_b@test.com'),
    ('00000000-0000-0000-0000-0000000f0003', 'l9_buyer@test.com'),
    ('00000000-0000-0000-0000-0000000f0004', 'l9_finance@test.com'),
    ('00000000-0000-0000-0000-0000000f0005', 'l9_ordermgr@test.com')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.user_roles (user_id, role, granted_at) VALUES
    ('00000000-0000-0000-0000-0000000f0001', 'seller'::public.app_role, NOW() + INTERVAL '1 minute'),
    ('00000000-0000-0000-0000-0000000f0002', 'seller'::public.app_role, NOW() + INTERVAL '1 minute')
ON CONFLICT (user_id, role) DO NOTHING;

INSERT INTO public.user_roles (user_id, role, staff_role, granted_at) VALUES
    ('00000000-0000-0000-0000-0000000f0004', 'admin'::public.app_role, 'financeAdmin'::public.admin_staff_role, NOW() + INTERVAL '1 minute'),
    ('00000000-0000-0000-0000-0000000f0005', 'admin'::public.app_role, 'orderManager'::public.admin_staff_role, NOW() + INTERVAL '1 minute')
ON CONFLICT (user_id, role) DO UPDATE SET staff_role = EXCLUDED.staff_role;

INSERT INTO public.seller_stores (id, owner_id, name, shop_slug, is_approved, is_suspended) VALUES
    ('00000000-0000-0000-0000-0000000f1001', '00000000-0000-0000-0000-0000000f0001', 'L9 Store A', 'l9-store-a', TRUE, FALSE),
    ('00000000-0000-0000-0000-0000000f1002', '00000000-0000-0000-0000-0000000f0002', 'L9 Store B', 'l9-store-b', TRUE, FALSE)
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.products (id, seller_store_id, name, price, stock_quantity, is_active, approval_status) VALUES
    ('00000000-0000-0000-0000-0000000f2001', '00000000-0000-0000-0000-0000000f1001', 'L9 Product A', 500.00, 10, TRUE, 'Approved')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.buyer_orders (id, customer_user_id, customer_name, customer_email, order_number, amount, total_amount, grand_total, status, payment_status, payment_method) VALUES
    ('ORD-L9-0001', '00000000-0000-0000-0000-0000000f0003', 'Buyer', 'l9_buyer@test.com', 'ORD-L9-0001', 500.00, 500.00, 500.00, 'Pending', 'Pending', 'Cash on Delivery')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.order_items (id, order_id, product_id, seller_store_id, product_name, unit_price, quantity, total_price) VALUES
    ('00000000-0000-0000-0000-0000000f3001', 'ORD-L9-0001', '00000000-0000-0000-0000-0000000f2001', '00000000-0000-0000-0000-0000000f1001', 'L9 Product A', 500.00, 1, 500.00)
ON CONFLICT (id) DO NOTHING;

-- ---------------------------------------------------------------------------
-- Structure
-- ---------------------------------------------------------------------------
SELECT is(
    (SELECT COUNT(*)::INT FROM pg_policies WHERE schemaname = 'public' AND tablename = 'buyer_orders' AND cmd = 'SELECT'),
    1,
    'L9: buyer_orders has exactly one SELECT policy'
);

SELECT is(
    (SELECT COUNT(*)::INT FROM (
        SELECT tablename, cmd FROM pg_policies WHERE schemaname = 'public' AND cmd = 'SELECT'
        GROUP BY 1, 2 HAVING COUNT(*) > 1) d),
    0,
    'L9: no table in public has more than one SELECT policy'
);

-- ---------------------------------------------------------------------------
-- Anonymous visitors
-- ---------------------------------------------------------------------------
SET LOCAL ROLE anon;

SELECT throws_ok(
    $$ SELECT * FROM public.commission_rules $$,
    '42501', NULL,
    'L9: anon cannot read commission_rules'
);

SELECT throws_ok(
    $$ SELECT * FROM public.role_permissions $$,
    '42501', NULL,
    'L9: anon cannot read role_permissions'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Buyer
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" = '{"sub": "00000000-0000-0000-0000-0000000f0003", "role": "authenticated"}';

SELECT is((SELECT COUNT(*)::INT FROM public.buyer_orders WHERE id = 'ORD-L9-0001'), 1,
    'L9: buyer sees own order');
SELECT is((SELECT COUNT(*)::INT FROM public.commission_rules), 0,
    'L9: buyer cannot read commission rules');

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Seller A (has an item in the order) and seller B (does not)
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" = '{"sub": "00000000-0000-0000-0000-0000000f0001", "role": "authenticated"}';

SELECT is((SELECT COUNT(*)::INT FROM public.buyer_orders WHERE id = 'ORD-L9-0001'), 1,
    'L9: seller with an item in the order still sees it (shipping address)');
SELECT is(
    (SELECT COUNT(*)::INT FROM public.role_permissions
     WHERE role NOT IN ('seller'::public.app_role, 'buyer'::public.app_role)),
    0,
    'L9: seller sees only role_permissions rows for roles they hold (seller + default buyer)'
);
SELECT cmp_ok((SELECT COUNT(*)::INT FROM public.role_permissions), '>', 0,
    'L9: seller can still read own role permissions');

RESET ROLE;
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" = '{"sub": "00000000-0000-0000-0000-0000000f0002", "role": "authenticated"}';

SELECT is((SELECT COUNT(*)::INT FROM public.buyer_orders WHERE id = 'ORD-L9-0001'), 0,
    'L9: unrelated seller cannot see the order');
SELECT is((SELECT COUNT(*)::INT FROM public.order_items WHERE order_id = 'ORD-L9-0001'), 0,
    'L9: unrelated seller cannot see the order items');

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Staff
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" = '{"sub": "00000000-0000-0000-0000-0000000f0004", "role": "authenticated"}';

SELECT cmp_ok((SELECT COUNT(*)::INT FROM public.commission_rules), '>', 0,
    'L9: finance admin (commission.view) can read commission rules');

RESET ROLE;
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" = '{"sub": "00000000-0000-0000-0000-0000000f0005", "role": "authenticated"}';

SELECT is((SELECT COUNT(*)::INT FROM public.order_items WHERE order_id = 'ORD-L9-0001'), 1,
    'L9: order manager (orders.view) can see order items');
SELECT is((SELECT COUNT(*)::INT FROM public.commission_rules), 0,
    'L9: order manager cannot read commission rules');

RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
