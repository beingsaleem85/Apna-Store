-- ============================================================================
-- APNA STORE MIGRATION: 20260837000000_cms_banner_policy_fix.sql
-- Purpose: cms_banners policies checked user_roles directly with a hard-coded
-- role list (legacy 'admin' included, same issue as audit L5). anon has no
-- SELECT on user_roles, so every anonymous read of cms_banners failed with
-- "permission denied for table user_roles". Use has_permission() instead:
-- it is SECURITY DEFINER, callable by anon, and returns FALSE without a user.
-- ============================================================================

DO $$
DECLARE
    r RECORD;
BEGIN
    FOR r IN
        SELECT policyname FROM pg_policies
        WHERE schemaname = 'public' AND tablename = 'cms_banners'
    LOOP
        EXECUTE format('DROP POLICY %I ON public.cms_banners', r.policyname);
    END LOOP;
END;
$$;

CREATE POLICY "cms_banners_select" ON public.cms_banners
    FOR SELECT TO anon, authenticated
    USING (is_active = TRUE OR public.has_permission('cms', 'view'));

CREATE POLICY "cms_banners_write" ON public.cms_banners
    FOR ALL TO authenticated
    USING (public.has_permission('cms', 'edit'))
    WITH CHECK (public.has_permission('cms', 'edit'));

-- Anonymous visitors only ever need to read banners.
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.cms_banners FROM anon;
