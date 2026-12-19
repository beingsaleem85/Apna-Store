-- ============================================================================
-- APNA STORE MIGRATION: 20260836000000_rls_policy_consolidation.sql
-- Purpose: Finishes audit finding L9 (docs/SECURITY_AUDIT_2026-12-19.md)
--
--   buyer_orders      two overlapping SELECT policies (one still on the legacy
--                     is_admin() check, open to the PUBLIC role) -> one policy
--   order_items       staff access via has_permission('orders','view') instead
--                     of the legacy is_admin() check, matching buyer_orders
--   commission_rules  was readable by anyone, including anonymous visitors;
--                     writes used a hard-coded role list that let legacy
--                     'admin' in -> commission.view / commission.edit only
--   role_permissions  was readable by every signed-in user -> own role only,
--                     or staff with roles.view
-- ============================================================================

-- Drop every existing read/catch-all policy on these tables, whatever its
-- (possibly truncated) name, so exactly the policies below remain.
DO $$
DECLARE
    r RECORD;
BEGIN
    FOR r IN
        SELECT tablename, policyname
        FROM pg_policies
        WHERE schemaname = 'public'
          AND (
                (tablename IN ('buyer_orders', 'order_items', 'role_permissions') AND cmd = 'SELECT')
             OR (tablename = 'commission_rules' AND cmd IN ('SELECT', 'ALL'))
          )
    LOOP
        EXECUTE format('DROP POLICY %I ON public.%I', r.policyname, r.tablename);
    END LOOP;
END;
$$;

-- ---------------------------------------------------------------------------
-- buyer_orders: the buyer, a seller with items in the order (needed for the
-- shipping address on the seller's fulfillment screen), or order staff.
-- ---------------------------------------------------------------------------
CREATE POLICY "buyer_orders_select" ON public.buyer_orders
    FOR SELECT TO authenticated
    USING (
        customer_user_id = auth.uid()
        OR public.seller_owns_order_item(id)
        OR public.has_permission('orders', 'view')
    );

-- ---------------------------------------------------------------------------
-- order_items: the buyer, the seller of that item, or order staff.
-- ---------------------------------------------------------------------------
CREATE POLICY "order_items_select" ON public.order_items
    FOR SELECT TO authenticated
    USING (
        EXISTS (
            SELECT 1 FROM public.buyer_orders bo
            WHERE bo.id = order_items.order_id
              AND bo.customer_user_id = auth.uid()
        )
        OR public.owns_seller_store(seller_store_id)
        OR public.has_permission('orders', 'view')
    );

-- ---------------------------------------------------------------------------
-- commission_rules: finance staff only. Changes normally go through the
-- admin_update_commission_rule RPC; the write policy covers direct edits.
-- ---------------------------------------------------------------------------
REVOKE ALL ON public.commission_rules FROM anon;

CREATE POLICY "commission_rules_select" ON public.commission_rules
    FOR SELECT TO authenticated
    USING (public.has_permission('commission', 'view'));

CREATE POLICY "commission_rules_write" ON public.commission_rules
    FOR ALL TO authenticated
    USING (public.has_permission('commission', 'edit'))
    WITH CHECK (public.has_permission('commission', 'edit'));

-- ---------------------------------------------------------------------------
-- role_permissions: a user sees the rows for their own roles; staff with
-- roles.view see the whole matrix. has_permission() is SECURITY DEFINER and
-- does not depend on this policy.
-- ---------------------------------------------------------------------------
REVOKE ALL ON public.role_permissions FROM anon;

CREATE POLICY "role_permissions_select" ON public.role_permissions
    FOR SELECT TO authenticated
    USING (
        role IN (SELECT ur.role FROM public.user_roles ur WHERE ur.user_id = auth.uid())
        OR public.has_permission('roles', 'view')
    );
