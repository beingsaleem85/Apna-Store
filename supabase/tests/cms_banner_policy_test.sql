-- ============================================================================
-- SQL Test: cms_banners readable by anonymous visitors, writable only with cms.edit
-- ============================================================================

BEGIN;
SELECT plan(5);

INSERT INTO auth.users (id, email) VALUES
    ('00000000-0000-0000-0000-000000ba0001', 'banner_mkt@test.com'),
    ('00000000-0000-0000-0000-000000ba0002', 'banner_seller@test.com')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.user_roles (user_id, role, staff_role, granted_at) VALUES
    ('00000000-0000-0000-0000-000000ba0001', 'admin'::public.app_role, 'marketingManager'::public.admin_staff_role, NOW() + INTERVAL '1 minute')
ON CONFLICT (user_id, role) DO UPDATE SET staff_role = EXCLUDED.staff_role;

INSERT INTO public.cms_banners (id, title, is_active, display_order) VALUES
    ('00000000-0000-0000-0000-000000bb0001', 'Active test banner', TRUE, 1),
    ('00000000-0000-0000-0000-000000bb0002', 'Hidden test banner', FALSE, 2);

SET LOCAL ROLE anon;
SELECT lives_ok($$ SELECT * FROM public.cms_banners $$, 'anon can query cms_banners');
SELECT is((SELECT COUNT(*)::INT FROM public.cms_banners WHERE id IN ('00000000-0000-0000-0000-000000bb0001', '00000000-0000-0000-0000-000000bb0002')),
    1, 'anon sees only the active banner');
RESET ROLE;

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" = '{"sub": "00000000-0000-0000-0000-000000ba0002", "role": "authenticated"}';
UPDATE public.cms_banners SET title = 'hacked' WHERE id = '00000000-0000-0000-0000-000000bb0001';
RESET ROLE;
SELECT is((SELECT title FROM public.cms_banners WHERE id = '00000000-0000-0000-0000-000000bb0001'),
    'Active test banner', 'a regular user cannot edit banners');

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" = '{"sub": "00000000-0000-0000-0000-000000ba0001", "role": "authenticated"}';
SELECT is((SELECT COUNT(*)::INT FROM public.cms_banners WHERE id = '00000000-0000-0000-0000-000000bb0002'),
    1, 'marketing manager (cms.view) sees inactive banners');
UPDATE public.cms_banners SET title = 'Edited by marketing' WHERE id = '00000000-0000-0000-0000-000000bb0001';
RESET ROLE;
SELECT is((SELECT title FROM public.cms_banners WHERE id = '00000000-0000-0000-0000-000000bb0001'),
    'Edited by marketing', 'marketing manager (cms.edit) can edit banners');

SELECT * FROM finish();
ROLLBACK;
