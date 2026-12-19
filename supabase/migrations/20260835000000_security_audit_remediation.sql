-- ============================================================================
-- APNA STORE MIGRATION: 20260835000000_security_audit_remediation.sql
-- Purpose: Fixes every database finding in docs/SECURITY_AUDIT_2026-12-19.md
--
--   C1  cancel_order: deny-by-default authorization (buyer / store owner / staff)
--   H1  get_seller_wallet_summary fails closed for anonymous callers
--       + systemic: no function in public is executable by PUBLIC/anon unless allow-listed
--   H2  vouchers: usage_limit, per_user_limit, times_used and redemptions enforced at checkout
--       (one shared evaluator used by validate_voucher, quote_order and create_atomic_order)
--   H3  assign_user_role / assign_role_permission cannot create privileged roles or self-escalate
--   M2  products.price and products.regular_price can no longer drift apart
--   M3  content edits to an approved product send it back to PendingReview
--   M4  checkout: rate limit, open-COD-order cap, suspended stores, inactive variants,
--       quantity bounds, self-purchase block, longer order numbers (L6)
--   M5  KYC rows inserted by sellers are always Pending and attributed to the caller
--   L1  profiles: role is not user-writable, email always mirrors auth.users
--   L5  legacy role='admin' no longer bypasses the staff permission model
--   L7  variant stock restored on seller cancellation; return requests locked + 30 day window
--   L8  only store owners can upload to the public product/store media buckets
--   L9  superseded duplicate RLS policies removed
-- ============================================================================


-- ============================================================================
-- 0. SHARED HELPERS
-- ============================================================================

-- Single source of truth for the shipping fee (quote and order must agree).
CREATE OR REPLACE FUNCTION public.internal_shipping_fee(p_subtotal NUMERIC)
RETURNS NUMERIC(12,2)
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
    SELECT CASE WHEN COALESCE(p_subtotal, 0) >= 5000.00 THEN 0.00 ELSE 150.00 END::NUMERIC(12,2);
$$;

-- Redemptions must be able to reference platform_vouchers (the table admins create vouchers in).
ALTER TABLE public.voucher_redemptions ALTER COLUMN voucher_id DROP NOT NULL;
ALTER TABLE public.voucher_redemptions
    ADD COLUMN IF NOT EXISTS platform_voucher_id UUID REFERENCES public.platform_vouchers(id) ON DELETE CASCADE;
CREATE INDEX IF NOT EXISTS idx_voucher_redemptions_user_platform_voucher
    ON public.voucher_redemptions(user_id, platform_voucher_id);

-- Shared voucher evaluator. p_lock = TRUE locks the voucher row (checkout only).
CREATE OR REPLACE FUNCTION public.internal_evaluate_platform_voucher(
    p_code TEXT,
    p_subtotal NUMERIC,
    p_user_id UUID,
    p_lock BOOLEAN DEFAULT FALSE
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_voucher RECORD;
    v_clean_code TEXT;
    v_user_usage INT := 0;
    v_discount NUMERIC(12,2) := 0.00;
    v_is_percent BOOLEAN;
BEGIN
    IF p_code IS NULL OR TRIM(p_code) = '' THEN
        RETURN jsonb_build_object('valid', FALSE, 'error', 'Voucher code is required.');
    END IF;
    v_clean_code := UPPER(TRIM(p_code));

    IF p_lock THEN
        SELECT * INTO v_voucher FROM public.platform_vouchers WHERE UPPER(code) = v_clean_code FOR UPDATE;
    ELSE
        SELECT * INTO v_voucher FROM public.platform_vouchers WHERE UPPER(code) = v_clean_code;
    END IF;

    IF v_voucher.id IS NULL THEN
        RETURN jsonb_build_object('valid', FALSE, 'error', 'Invalid voucher code.');
    END IF;
    IF NOT v_voucher.is_active THEN
        RETURN jsonb_build_object('valid', FALSE, 'error', 'This voucher is currently inactive.');
    END IF;
    IF v_voucher.start_date IS NOT NULL AND NOW() < v_voucher.start_date THEN
        RETURN jsonb_build_object('valid', FALSE, 'error', 'This voucher campaign has not started yet.');
    END IF;
    IF v_voucher.end_date IS NOT NULL AND NOW() > v_voucher.end_date THEN
        RETURN jsonb_build_object('valid', FALSE, 'error', 'This voucher has expired.');
    END IF;
    IF v_voucher.usage_limit IS NOT NULL AND v_voucher.times_used >= v_voucher.usage_limit THEN
        RETURN jsonb_build_object('valid', FALSE, 'error', 'This voucher has reached its maximum usage limit.');
    END IF;
    IF COALESCE(p_subtotal, 0) < v_voucher.min_order_amount THEN
        RETURN jsonb_build_object('valid', FALSE,
            'error', 'Minimum order subtotal of Rs. ' || v_voucher.min_order_amount || ' required for this voucher.');
    END IF;

    IF p_user_id IS NOT NULL THEN
        SELECT COUNT(*) INTO v_user_usage
        FROM public.voucher_redemptions
        WHERE platform_voucher_id = v_voucher.id AND user_id = p_user_id;
        IF v_user_usage >= v_voucher.per_user_limit THEN
            RETURN jsonb_build_object('valid', FALSE,
                'error', 'You have already redeemed this voucher the maximum number of times.');
        END IF;
    END IF;

    v_is_percent := LOWER(COALESCE(v_voucher.discount_type, 'percentage')) IN ('percentage', 'percent');
    IF v_is_percent THEN
        v_discount := ROUND(p_subtotal * v_voucher.discount_value / 100.0, 2);
        IF v_voucher.max_discount IS NOT NULL THEN
            v_discount := LEAST(v_discount, v_voucher.max_discount);
        END IF;
    ELSE
        v_discount := v_voucher.discount_value;
    END IF;
    v_discount := GREATEST(LEAST(v_discount, p_subtotal), 0.00);

    RETURN jsonb_build_object(
        'valid', TRUE,
        'voucher_id', v_voucher.id,
        'code', v_voucher.code,
        'type', CASE WHEN v_is_percent THEN 'percent' ELSE 'fixed' END,
        'value', v_voucher.discount_value,
        'discount_amount', v_discount,
        'min_order_amount', v_voucher.min_order_amount
    );
END;
$$;


-- ============================================================================
-- H2. validate_voucher now reads the same table and rules as checkout
-- ============================================================================
CREATE OR REPLACE FUNCTION public.validate_voucher(
    p_code TEXT,
    p_cart_subtotal NUMERIC
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Authentication required.' USING ERRCODE = '42501';
    END IF;
    RETURN public.internal_evaluate_platform_voucher(p_code, p_cart_subtotal, auth.uid(), FALSE);
END;
$$;


-- ============================================================================
-- H2 + M2. quote_order uses the real voucher rules, the canonical price and the
-- same shipping fee as create_atomic_order
-- ============================================================================
CREATE OR REPLACE FUNCTION public.quote_order(
    p_items JSONB,
    p_coupon_code TEXT DEFAULT NULL,
    p_city TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_item JSONB;
    v_product_id UUID;
    v_requested_qty INT;
    v_product RECORD;
    v_effective_price NUMERIC(12,2);
    v_line_total NUMERIC(12,2);
    v_subtotal NUMERIC(12,2) := 0.00;
    v_discount NUMERIC(12,2) := 0.00;
    v_shipping_fee NUMERIC(12,2);
    v_item_count INT := 0;
    v_quoted_items JSONB := '[]'::jsonb;
    v_voucher JSONB;
    v_voucher_error TEXT;
BEGIN
    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
        RETURN jsonb_build_object('success', FALSE, 'error', 'Cart is empty');
    END IF;
    IF jsonb_array_length(p_items) > 50 THEN
        RETURN jsonb_build_object('success', FALSE, 'error', 'Too many items in cart');
    END IF;

    FOR v_item IN SELECT * FROM jsonb_array_elements(p_items)
    LOOP
        v_product_id := (v_item->>'product_id')::UUID;
        v_requested_qty := COALESCE((v_item->>'quantity')::INT, 1);
        IF v_requested_qty < 1 OR v_requested_qty > 100 THEN
            RETURN jsonb_build_object('success', FALSE, 'error', 'Quantity must be between 1 and 100');
        END IF;

        SELECT id, name, price, regular_price, sale_price, stock_quantity, is_active,
               approval_status, image_url, seller_store_id
        INTO v_product
        FROM public.products
        WHERE id = v_product_id;

        IF v_product.id IS NULL THEN
            RETURN jsonb_build_object('success', FALSE, 'error', 'Product ' || COALESCE(v_product_id::TEXT, '?') || ' not found');
        END IF;
        IF NOT v_product.is_active OR LOWER(v_product.approval_status) <> 'approved'
           OR NOT public.is_approved_active_seller_store(v_product.seller_store_id) THEN
            RETURN jsonb_build_object('success', FALSE, 'error', 'Product "' || v_product.name || '" is currently unavailable');
        END IF;
        IF v_product.stock_quantity < v_requested_qty THEN
            RETURN jsonb_build_object('success', FALSE,
                'error', 'Insufficient stock for product "' || v_product.name || '". Available: ' || v_product.stock_quantity::TEXT);
        END IF;

        v_effective_price := COALESCE(v_product.sale_price, v_product.regular_price, v_product.price);
        v_line_total := v_effective_price * v_requested_qty;
        v_subtotal := v_subtotal + v_line_total;
        v_item_count := v_item_count + v_requested_qty;

        v_quoted_items := v_quoted_items || jsonb_build_object(
            'product_id', v_product.id,
            'name', v_product.name,
            'unit_price', v_effective_price,
            'quantity', v_requested_qty,
            'line_total', v_line_total,
            'image_url', v_product.image_url
        );
    END LOOP;

    v_shipping_fee := public.internal_shipping_fee(v_subtotal);

    IF p_coupon_code IS NOT NULL AND TRIM(p_coupon_code) <> '' THEN
        v_voucher := public.internal_evaluate_platform_voucher(p_coupon_code, v_subtotal, auth.uid(), FALSE);
        IF (v_voucher->>'valid')::BOOLEAN THEN
            v_discount := (v_voucher->>'discount_amount')::NUMERIC;
        ELSE
            v_voucher_error := v_voucher->>'error';
        END IF;
    END IF;

    RETURN jsonb_build_object(
        'success', TRUE,
        'subtotal', v_subtotal,
        'discount', v_discount,
        'voucher_error', v_voucher_error,
        'shipping_fee', v_shipping_fee,
        'grand_total', GREATEST(v_subtotal - v_discount + v_shipping_fee, 0.00),
        'item_count', v_item_count,
        'items', v_quoted_items
    );
END;
$$;


-- ============================================================================
-- H2 + M2 + M4 + L6. create_atomic_order (6-argument canonical version)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.create_atomic_order(
    p_items JSONB,
    p_shipping_address JSONB,
    p_payment_method TEXT,
    p_idempotency_key TEXT,
    p_notes TEXT DEFAULT NULL,
    p_voucher_code TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_buyer_id UUID;
    v_is_deactivated BOOLEAN;
    v_order_id TEXT;
    v_order_number TEXT;
    v_total_amount NUMERIC(12,2) := 0;
    v_shipping_fee NUMERIC(12,2);
    v_voucher_discount NUMERIC(12,2) := 0.00;
    v_voucher JSONB;
    v_voucher_id UUID;
    v_grand_total NUMERIC(12,2) := 0;
    v_item RECORD;
    v_elem JSONB;
    v_product RECORD;
    v_unit_price NUMERIC(12,2);
    v_line_total NUMERIC(12,2);
    v_commission_rate NUMERIC(5,2);
    v_commission_amount NUMERIC(12,2);
    v_seller_earning NUMERIC(12,2);
    v_existing_order RECORD;
    v_buyer_phone TEXT;
    v_is_blacklisted BOOLEAN;
    v_fingerprint TEXT;
    v_aggregated_items JSONB;
    v_variant RECORD;
    v_variant_sku TEXT;
    v_open_orders INT;
BEGIN
    v_buyer_id := auth.uid();
    IF v_buyer_id IS NULL THEN
        RAISE EXCEPTION 'Authentication required to create order.';
    END IF;

    SELECT is_deactivated, phone INTO v_is_deactivated, v_buyer_phone FROM public.profiles WHERE id = v_buyer_id;
    IF v_is_deactivated = TRUE THEN
        RAISE EXCEPTION 'Account is deactivated. Please contact support.' USING ERRCODE = '42501';
    END IF;

    -- Fraud blacklist (buyer profile phone and shipping phone)
    SELECT EXISTS (
        SELECT 1 FROM public.fraud_blacklisted_identifiers
        WHERE identifier_type = 'Phone Number'
          AND normalized_value IN (public.normalize_phone_pk(v_buyer_phone),
                                   public.normalize_phone_pk(p_shipping_address->>'phone'))
    ) INTO v_is_blacklisted;
    IF v_is_blacklisted THEN
        RAISE EXCEPTION 'Transaction rejected: Blacklisted contact details or identifier detected.' USING ERRCODE = '42501';
    END IF;

    -- Payment guard: Cash on Delivery only
    IF p_payment_method IS NULL OR p_payment_method NOT IN ('Cash on Delivery', 'COD') THEN
        RAISE EXCEPTION 'Online payments are not available yet. Please select Cash on Delivery.';
    END IF;

    IF p_idempotency_key IS NULL OR TRIM(p_idempotency_key) = '' THEN
        RAISE EXCEPTION 'Idempotency key is required.' USING ERRCODE = '22023';
    END IF;

    -- Input validation (M4): array shape, item count, quantity bounds
    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'Cart cannot be empty.';
    END IF;
    IF jsonb_array_length(p_items) > 50 THEN
        RAISE EXCEPTION 'Too many items in one order (max 50).' USING ERRCODE = '22023';
    END IF;
    FOR v_elem IN SELECT * FROM jsonb_array_elements(p_items)
    LOOP
        IF (v_elem->>'product_id') IS NULL
           OR (v_elem->>'quantity') IS NULL
           OR (v_elem->>'quantity') !~ '^[0-9]{1,4}$'
           OR (v_elem->>'quantity')::INT < 1 THEN
            RAISE EXCEPTION 'Each item needs a product_id and a quantity of at least 1.' USING ERRCODE = '22023';
        END IF;
    END LOOP;

    SELECT jsonb_agg(jsonb_build_object('product_id', product_id, 'variant_id', variant_id, 'quantity', total_qty))
    INTO v_aggregated_items
    FROM (
        SELECT (elem->>'product_id')::UUID AS product_id,
               NULLIF(elem->>'variant_id', '')::UUID AS variant_id,
               SUM((elem->>'quantity')::INT) AS total_qty
        FROM jsonb_array_elements(p_items) AS elem
        GROUP BY 1, 2
        ORDER BY 1, 2
    ) sub;

    IF EXISTS (SELECT 1 FROM jsonb_to_recordset(v_aggregated_items) AS x(quantity INT) WHERE x.quantity > 100) THEN
        RAISE EXCEPTION 'Quantity per product cannot exceed 100.' USING ERRCODE = '22023';
    END IF;

    v_fingerprint := md5(COALESCE(v_aggregated_items::text, '') || '|' || COALESCE(p_shipping_address::text, '{}')
                         || '|' || p_payment_method || '|' || UPPER(TRIM(COALESCE(p_voucher_code, ''))));

    -- Idempotent replay (checked before rate limits so client retries are not penalised)
    SELECT id, order_number, status, grand_total, request_fingerprint
    INTO v_existing_order
    FROM public.buyer_orders
    WHERE customer_user_id = v_buyer_id AND idempotency_key = p_idempotency_key;

    IF v_existing_order.id IS NOT NULL THEN
        IF v_existing_order.request_fingerprint IS NOT NULL AND v_existing_order.request_fingerprint <> v_fingerprint THEN
            RAISE EXCEPTION 'Idempotency conflict: Key % was already used with a different request payload.', p_idempotency_key USING ERRCODE = 'P0001';
        END IF;
        RETURN jsonb_build_object(
            'success', TRUE, 'idempotent_reused', TRUE,
            'order_id', v_existing_order.id, 'order_number', v_existing_order.order_number,
            'status', v_existing_order.status, 'grand_total', v_existing_order.grand_total
        );
    END IF;

    -- Abuse limits (M4): order rate and open COD orders per buyer
    PERFORM public.enforce_rate_limit('create_order', 5, 600);
    SELECT COUNT(*) INTO v_open_orders
    FROM public.buyer_orders
    WHERE customer_user_id = v_buyer_id AND status IN ('Pending', 'Processing');
    IF v_open_orders >= 10 THEN
        RAISE EXCEPTION 'You have too many open orders. Please wait for existing orders to be delivered.' USING ERRCODE = 'P0001';
    END IF;

    -- Longer, unguessable order numbers (L6)
    v_order_number := 'ORD-' || UPPER(SUBSTRING(REPLACE(gen_random_uuid()::text, '-', ''), 1, 16));

    -- Validate items, lock rows, reserve stock, compute subtotal
    FOR v_item IN SELECT * FROM jsonb_to_recordset(v_aggregated_items) AS x(product_id UUID, variant_id UUID, quantity INT)
    LOOP
        SELECT p.id, p.name, p.sku, p.price, p.regular_price, p.sale_price, p.stock_quantity,
               p.seller_store_id, p.is_active, p.approval_status, ss.owner_id AS store_owner_id
        INTO v_product
        FROM public.products p
        JOIN public.seller_stores ss ON ss.id = p.seller_store_id
        WHERE p.id = v_item.product_id
        FOR UPDATE OF p;

        IF v_product.id IS NULL OR NOT v_product.is_active OR LOWER(v_product.approval_status) <> 'approved'
           OR NOT public.is_approved_active_seller_store(v_product.seller_store_id) THEN
            RAISE EXCEPTION 'Product % is unavailable or unapproved.', v_item.product_id;
        END IF;
        IF v_product.store_owner_id = v_buyer_id THEN
            RAISE EXCEPTION 'You cannot order products from your own store.' USING ERRCODE = '42501';
        END IF;

        IF v_item.variant_id IS NOT NULL THEN
            SELECT id, sku, stock_quantity, is_active,
                   COALESCE(price_override, v_product.sale_price, v_product.regular_price, v_product.price) AS unit_price
            INTO v_variant
            FROM public.product_variants
            WHERE id = v_item.variant_id AND product_id = v_item.product_id
            FOR UPDATE;

            IF v_variant.id IS NULL OR NOT COALESCE(v_variant.is_active, FALSE) THEN
                RAISE EXCEPTION 'Invalid or inactive variant % for product %.', v_item.variant_id, v_item.product_id;
            END IF;
            IF v_variant.stock_quantity < v_item.quantity THEN
                RAISE EXCEPTION 'Insufficient stock for product variant %.', v_variant.sku;
            END IF;

            UPDATE public.product_variants
            SET stock_quantity = stock_quantity - v_item.quantity, updated_at = NOW()
            WHERE id = v_item.variant_id;
            v_unit_price := v_variant.unit_price;
        ELSE
            IF v_product.stock_quantity < v_item.quantity THEN
                RAISE EXCEPTION 'Insufficient stock for product %.', v_product.name;
            END IF;
            UPDATE public.products
            SET stock_quantity = stock_quantity - v_item.quantity, updated_at = NOW()
            WHERE id = v_product.id;
            v_unit_price := COALESCE(v_product.sale_price, v_product.regular_price, v_product.price);
        END IF;

        v_total_amount := v_total_amount + (v_unit_price * v_item.quantity);
    END LOOP;

    -- Voucher (H2): validated with the row locked; an invalid code is rejected, not ignored
    IF p_voucher_code IS NOT NULL AND TRIM(p_voucher_code) <> '' THEN
        v_voucher := public.internal_evaluate_platform_voucher(p_voucher_code, v_total_amount, v_buyer_id, TRUE);
        IF NOT (v_voucher->>'valid')::BOOLEAN THEN
            RAISE EXCEPTION 'Voucher rejected: %', v_voucher->>'error' USING ERRCODE = 'P0001';
        END IF;
        v_voucher_id := (v_voucher->>'voucher_id')::UUID;
        v_voucher_discount := (v_voucher->>'discount_amount')::NUMERIC;
    END IF;

    v_shipping_fee := public.internal_shipping_fee(v_total_amount);
    v_grand_total := GREATEST(v_total_amount - v_voucher_discount + v_shipping_fee, 0.00);

    INSERT INTO public.buyer_orders (
        id, customer_user_id, order_number, status, payment_status, payment_method,
        total_amount, subtotal, shipping_fee, voucher_discount, grand_total, amount,
        shipping_address, customer_notes, idempotency_key, request_fingerprint
    ) VALUES (
        v_order_number, v_buyer_id, v_order_number, 'Pending', 'Pending', 'Cash on Delivery',
        v_total_amount, v_total_amount, v_shipping_fee, v_voucher_discount, v_grand_total, v_grand_total,
        p_shipping_address, LEFT(p_notes, 1000), p_idempotency_key, v_fingerprint
    ) RETURNING id INTO v_order_id;

    IF v_voucher_id IS NOT NULL THEN
        UPDATE public.platform_vouchers
        SET times_used = times_used + 1, updated_at = NOW()
        WHERE id = v_voucher_id;

        INSERT INTO public.voucher_redemptions (platform_voucher_id, user_id, order_id, discount_applied)
        VALUES (v_voucher_id, v_buyer_id, v_order_id, v_voucher_discount);
    END IF;

    -- Order items (prices re-read from the rows locked above)
    FOR v_item IN SELECT * FROM jsonb_to_recordset(v_aggregated_items) AS x(product_id UUID, variant_id UUID, quantity INT)
    LOOP
        SELECT id, name, sku, price, regular_price, sale_price, seller_store_id INTO v_product
        FROM public.products WHERE id = v_item.product_id;

        IF v_item.variant_id IS NOT NULL THEN
            SELECT sku, COALESCE(price_override, v_product.sale_price, v_product.regular_price, v_product.price)
            INTO v_variant_sku, v_unit_price
            FROM public.product_variants WHERE id = v_item.variant_id;
        ELSE
            v_variant_sku := v_product.sku;
            v_unit_price := COALESCE(v_product.sale_price, v_product.regular_price, v_product.price);
        END IF;

        v_line_total := v_unit_price * v_item.quantity;

        SELECT COALESCE(commission_rate, 10.00) INTO v_commission_rate
        FROM public.seller_stores WHERE id = v_product.seller_store_id;
        v_commission_rate := COALESCE(v_commission_rate, 10.00);
        v_commission_amount := (v_line_total * v_commission_rate / 100.0);
        v_seller_earning := v_line_total - v_commission_amount;

        INSERT INTO public.order_items (
            order_id, product_id, variant_id, seller_store_id, product_name, sku,
            unit_price, quantity, total_price, commission_rate, commission_amount, seller_payable
        ) VALUES (
            v_order_id, v_product.id, v_item.variant_id, v_product.seller_store_id, v_product.name,
            COALESCE(v_variant_sku, v_product.sku, 'SKU-DEFAULT'),
            v_unit_price, v_item.quantity, v_line_total, v_commission_rate, v_commission_amount, v_seller_earning
        );
    END LOOP;

    INSERT INTO public.order_tracking_events (order_id, status, description, location)
    VALUES (v_order_id, 'Order Placed',
            'Your order has been placed and will be paid on delivery via Cash on Delivery.',
            'Apna Store Processing Hub');

    RETURN jsonb_build_object(
        'success', TRUE,
        'idempotent_reused', FALSE,
        'order_id', v_order_id,
        'order_number', v_order_number,
        'status', 'Pending',
        'subtotal', v_total_amount,
        'shipping_fee', v_shipping_fee,
        'discount_amount', v_voucher_discount,
        'grand_total', v_grand_total
    );
END;
$$;


-- ============================================================================
-- C1. cancel_order: deny by default
-- ============================================================================
CREATE OR REPLACE FUNCTION public.cancel_order(
    p_order_id TEXT,
    p_seller_store_id UUID DEFAULT NULL,
    p_reason TEXT DEFAULT 'Cancelled by user'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor_id UUID;
    v_actor_role public.app_role;
    v_is_deactivated BOOLEAN;
    v_customer_user_id UUID;
    v_order_status TEXT;
    v_is_staff BOOLEAN;
    v_is_top_admin BOOLEAN;
    v_path TEXT;
    v_reason TEXT;
    v_item RECORD;
    v_ful RECORD;
BEGIN
    v_actor_id := auth.uid();
    IF v_actor_id IS NULL THEN
        RAISE EXCEPTION 'Access denied: Unauthenticated request.';
    END IF;

    SELECT is_deactivated INTO v_is_deactivated FROM public.profiles WHERE id = v_actor_id;
    IF v_is_deactivated = TRUE THEN
        RAISE EXCEPTION 'Account is deactivated. Please contact support.';
    END IF;

    v_reason := LEFT(COALESCE(NULLIF(TRIM(p_reason), ''), 'Cancelled'), 500);
    v_actor_role := public.get_current_user_role();
    v_is_staff := public.has_permission('orders', 'cancel');
    v_is_top_admin := public.is_admin();

    SELECT customer_user_id, status INTO v_customer_user_id, v_order_status
    FROM public.buyer_orders WHERE id = p_order_id FOR UPDATE;

    IF v_order_status IS NULL THEN
        RAISE EXCEPTION 'Order % does not exist.', p_order_id;
    END IF;
    IF v_order_status = 'Cancelled' THEN
        RETURN jsonb_build_object('success', TRUE, 'already_cancelled', TRUE, 'order_id', p_order_id);
    END IF;

    -- Exactly one authorization path must match, otherwise deny.
    IF v_customer_user_id = v_actor_id THEN
        v_path := 'buyer';
        IF v_order_status IN ('Shipped', 'Delivered') THEN
            RAISE EXCEPTION 'Cannot cancel order %: Order is already %.', p_order_id, v_order_status;
        END IF;
    ELSIF p_seller_store_id IS NOT NULL
          AND public.owns_seller_store(p_seller_store_id)
          AND EXISTS (SELECT 1 FROM public.order_items
                      WHERE order_id = p_order_id AND seller_store_id = p_seller_store_id) THEN
        v_path := 'seller';
    ELSIF v_is_staff THEN
        v_path := 'staff';
    ELSE
        RAISE EXCEPTION 'Access denied: You are not allowed to cancel order %.', p_order_id;
    END IF;

    FOR v_ful IN SELECT id, seller_store_id, fulfillment_status, stock_restored FROM public.store_fulfillments
                 WHERE order_id = p_order_id
                   AND (p_seller_store_id IS NULL OR seller_store_id = p_seller_store_id)
                   AND fulfillment_status <> 'Cancelled'
                 FOR UPDATE
    LOOP
        IF v_ful.fulfillment_status IN ('Shipped', 'Delivered') AND NOT v_is_top_admin THEN
            RAISE EXCEPTION 'Cannot cancel store fulfillment %: Already %.', v_ful.id, v_ful.fulfillment_status;
        END IF;

        UPDATE public.store_fulfillments
        SET fulfillment_status = 'Cancelled', stock_restored = TRUE, updated_at = NOW()
        WHERE id = v_ful.id;

        -- Restore stock once per fulfillment (never twice)
        IF NOT COALESCE(v_ful.stock_restored, FALSE) THEN
            FOR v_item IN SELECT oi.product_id, oi.variant_id, oi.quantity
                          FROM public.order_items oi
                          WHERE oi.order_id = p_order_id AND oi.seller_store_id = v_ful.seller_store_id
            LOOP
                IF v_item.variant_id IS NOT NULL THEN
                    UPDATE public.product_variants
                    SET stock_quantity = stock_quantity + v_item.quantity, updated_at = NOW()
                    WHERE id = v_item.variant_id;
                ELSE
                    UPDATE public.products
                    SET stock_quantity = stock_quantity + v_item.quantity, updated_at = NOW()
                    WHERE id = v_item.product_id;
                END IF;
            END LOOP;
        END IF;
    END LOOP;

    IF NOT EXISTS (SELECT 1 FROM public.store_fulfillments WHERE order_id = p_order_id AND fulfillment_status <> 'Cancelled') THEN
        UPDATE public.buyer_orders SET status = 'Cancelled', updated_at = NOW() WHERE id = p_order_id;
        UPDATE public.payments SET status = 'Cancelled', updated_at = NOW()
        WHERE order_id = p_order_id AND status = 'Pending';
    END IF;

    INSERT INTO public.order_status_history (
        order_id, seller_store_id, status, old_status, notes, created_by, actor_user_id, actor_role
    ) VALUES (
        p_order_id, p_seller_store_id, 'Cancelled', v_order_status, v_reason || ' [' || v_path || ']',
        v_actor_id, v_actor_id, v_actor_role
    );

    PERFORM public.internal_record_audit_log(
        'buyer_orders', p_order_id, 'ORDER_CANCELLED',
        jsonb_build_object('path', v_path, 'seller_store_id', p_seller_store_id, 'reason', v_reason)
    );

    PERFORM public.internal_create_notification(
        v_customer_user_id,
        'ORDER_CANCELLED',
        'Order Cancelled',
        'Order ' || p_order_id || ' has been cancelled (' || v_reason || ').',
        'ORDER',
        p_order_id,
        'NOTIF-CANCEL-' || p_order_id || '-' || COALESCE(p_seller_store_id::text, 'ALL')
    );

    RETURN jsonb_build_object('success', TRUE, 'already_cancelled', FALSE, 'order_id', p_order_id);
END;
$$;


-- ============================================================================
-- H1. get_seller_wallet_summary fails closed for API callers without a user
-- (internal callers such as pg_cron have no request JWT and are unaffected)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.get_seller_wallet_summary(p_seller_store_id UUID DEFAULT NULL)
RETURNS TABLE (
    seller_store_id UUID,
    available_balance NUMERIC(12,2),
    held_balance NUMERIC(12,2),
    pending_balance NUMERIC(12,2),
    paid_out_total NUMERIC(12,2)
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_target_store_id UUID;
    v_available NUMERIC(12,2) := 0.00;
    v_held NUMERIC(12,2) := 0.00;
    v_pending NUMERIC(12,2) := 0.00;
    v_paid_out NUMERIC(12,2) := 0.00;
BEGIN
    IF auth.uid() IS NULL THEN
        -- Requests through the Data API always carry a role claim; only trusted
        -- server-side jobs (no JWT, or service_role) may run without a user.
        IF COALESCE(auth.role(), '') NOT IN ('', 'service_role') THEN
            RAISE EXCEPTION 'Authentication required.' USING ERRCODE = '42501';
        END IF;
        IF p_seller_store_id IS NULL THEN
            RETURN;
        END IF;
        v_target_store_id := p_seller_store_id;
    ELSIF p_seller_store_id IS NOT NULL THEN
        IF public.has_permission('finance', 'view') OR public.has_permission('payouts', 'view')
           OR public.has_permission('returns', 'review') OR public.has_permission('disputes', 'view') THEN
            v_target_store_id := p_seller_store_id;
        ELSE
            SELECT id INTO v_target_store_id FROM public.seller_stores
            WHERE id = p_seller_store_id AND owner_id = auth.uid();
            IF v_target_store_id IS NULL THEN
                RAISE EXCEPTION 'Access denied: You do not own store %.', p_seller_store_id USING ERRCODE = 'P0001';
            END IF;
        END IF;
    ELSE
        SELECT id INTO v_target_store_id FROM public.seller_stores WHERE owner_id = auth.uid() LIMIT 1;
        IF v_target_store_id IS NULL THEN
            RETURN;
        END IF;
    END IF;

    SELECT COALESCE(SUM(
        CASE
            WHEN wt.transaction_type IN ('CREDIT', 'RELEASE') THEN wt.amount
            WHEN wt.transaction_type = 'DEBIT' THEN -wt.amount
            WHEN wt.transaction_type = 'HOLD' AND wt.source_type = 'PAYOUT_RESERVATION' THEN -wt.amount
            WHEN wt.transaction_type = 'ADJUSTMENT' THEN wt.amount
            ELSE 0.00
        END
    ), 0.00) INTO v_available
    FROM public.wallet_transactions wt
    WHERE wt.seller_store_id = v_target_store_id;

    SELECT COALESCE(SUM(
        CASE
            WHEN wt.transaction_type = 'HOLD' THEN wt.amount
            WHEN wt.transaction_type IN ('RELEASE', 'HOLD_VOID') THEN -wt.amount
            ELSE 0.00
        END
    ), 0.00) INTO v_held
    FROM public.wallet_transactions wt
    WHERE wt.seller_store_id = v_target_store_id;

    SELECT COALESCE(SUM(pr.amount), 0.00) INTO v_paid_out
    FROM public.payout_requests pr
    WHERE pr.seller_store_id = v_target_store_id AND pr.status = 'Paid';

    SELECT COALESCE(SUM(oi.seller_payable), 0.00) INTO v_pending
    FROM public.order_items oi
    JOIN public.buyer_orders bo ON bo.id = oi.order_id
    WHERE oi.seller_store_id = v_target_store_id
      AND bo.status IN ('Pending', 'Processing');

    RETURN QUERY SELECT v_target_store_id, v_available, v_held, v_pending, v_paid_out;
END;
$$;


-- ============================================================================
-- H3. Role assignment cannot create privileged roles or self-escalate
-- ============================================================================
CREATE OR REPLACE FUNCTION public.assign_user_role(target_user_id UUID, new_role public.app_role)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Access denied: Unauthenticated request.';
    END IF;
    IF NOT public.has_permission('roles', 'assign') THEN
        RAISE EXCEPTION 'Access denied: Insufficient privileges for role assignment.';
    END IF;
    IF target_user_id = auth.uid() THEN
        RAISE EXCEPTION 'Self-assignment of roles is prohibited.';
    END IF;
    IF new_role::TEXT IN ('owner', 'super_admin', 'admin') THEN
        RAISE EXCEPTION 'Privileged roles must be assigned through admin_assign_staff_role.';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM auth.users WHERE id = target_user_id) THEN
        RAISE EXCEPTION 'Target user not found.';
    END IF;

    INSERT INTO public.user_roles (user_id, role, granted_by)
    VALUES (target_user_id, new_role, auth.uid())
    ON CONFLICT (user_id, role) DO UPDATE SET granted_at = NOW(), granted_by = auth.uid();

    PERFORM public.internal_record_audit_log(
        'user_roles', target_user_id::text, 'ASSIGN_USER_ROLE',
        jsonb_build_object('assigned_role', new_role::text)
    );
    RETURN TRUE;
END;
$$;

-- Only the Owner may change the legacy role -> permission matrix, and never grant
-- privileged roles a wildcard.
CREATE OR REPLACE FUNCTION public.assign_role_permission(
    target_role public.app_role,
    target_module TEXT,
    target_action TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Access denied: Unauthenticated request.';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM public.user_roles
        WHERE user_id = auth.uid()
          AND (role = 'owner'::public.app_role OR staff_role = 'owner'::public.admin_staff_role)
    ) THEN
        RAISE EXCEPTION 'Access denied: Owner privileges required for permission management.';
    END IF;
    IF target_module = '*' OR target_action = '*' THEN
        RAISE EXCEPTION 'Wildcard permissions cannot be granted through this function.';
    END IF;

    INSERT INTO public.role_permissions (role, module, action)
    VALUES (target_role, target_module, target_action)
    ON CONFLICT (role, module, action) DO NOTHING;

    PERFORM public.internal_record_audit_log(
        'role_permissions', target_role::text, 'ASSIGN_ROLE_PERMISSION',
        jsonb_build_object('module', target_module, 'action', target_action)
    );
    RETURN TRUE;
END;
$$;


-- ============================================================================
-- M2. One canonical price: price and regular_price are always kept equal
-- ============================================================================
CREATE OR REPLACE FUNCTION public.sync_product_price_and_sku()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        NEW.price := COALESCE(NEW.price, NEW.regular_price);
        NEW.regular_price := NEW.price;
    ELSE
        IF NEW.price IS DISTINCT FROM OLD.price THEN
            NEW.regular_price := NEW.price;
        ELSIF NEW.regular_price IS DISTINCT FROM OLD.regular_price THEN
            NEW.price := NEW.regular_price;
        ELSIF NEW.regular_price IS DISTINCT FROM NEW.price THEN
            NEW.regular_price := NEW.price;
        END IF;
    END IF;

    IF NEW.sku IS NULL OR NEW.sku = '' THEN
        NEW.sku := 'SKU-' || substr(COALESCE(NEW.id::text, gen_random_uuid()::text), 1, 8);
    END IF;

    IF NEW.approval_status IS NOT NULL THEN
        IF lower(NEW.approval_status) = 'approved' THEN
            NEW.approval_status := 'Approved';
        ELSIF lower(NEW.approval_status) IN ('pending', 'pendingreview', 'pending_review') THEN
            NEW.approval_status := 'PendingReview';
        ELSIF lower(NEW.approval_status) = 'draft' THEN
            NEW.approval_status := 'Draft';
        ELSIF lower(NEW.approval_status) = 'rejected' THEN
            NEW.approval_status := 'Rejected';
        ELSIF lower(NEW.approval_status) = 'archived' THEN
            NEW.approval_status := 'Archived';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

-- Backfill: the seller-editable, displayed column (price) is the truth.
UPDATE public.products
SET regular_price = price
WHERE price IS NOT NULL AND regular_price IS DISTINCT FROM price;

UPDATE public.products
SET price = regular_price
WHERE price IS NULL AND regular_price IS NOT NULL;

ALTER TABLE public.products DROP CONSTRAINT IF EXISTS products_sale_price_le_price;
ALTER TABLE public.products
    ADD CONSTRAINT products_sale_price_le_price
    CHECK (sale_price IS NULL OR price IS NULL OR sale_price <= price) NOT VALID;


-- ============================================================================
-- M3. Content edits to an approved product require re-review
-- (price changes are allowed without review; M2 keeps the charged price honest)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.products_require_rereview_on_content_change()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    IF auth.uid() IS NULL THEN
        RETURN NEW;  -- migrations, cron, service role
    END IF;
    IF public.has_permission('products', 'approve') OR public.has_permission('products', 'moderate') THEN
        RETURN NEW;
    END IF;
    IF lower(COALESCE(OLD.approval_status, '')) = 'approved'
       AND (NEW.name IS DISTINCT FROM OLD.name
            OR NEW.description IS DISTINCT FROM OLD.description
            OR NEW.image_url IS DISTINCT FROM OLD.image_url
            OR NEW.category IS DISTINCT FROM OLD.category
            OR NEW.category_id IS DISTINCT FROM OLD.category_id) THEN
        NEW.approval_status := 'PendingReview';
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_products_require_rereview ON public.products;
CREATE TRIGGER trg_products_require_rereview
    BEFORE UPDATE OF name, description, image_url, category, category_id ON public.products
    FOR EACH ROW EXECUTE FUNCTION public.products_require_rereview_on_content_change();


-- ============================================================================
-- M5. KYC rows created by sellers are always Pending and attributed to the caller
-- ============================================================================
CREATE OR REPLACE FUNCTION public.enforce_kyc_document_insert_defaults()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    IF auth.uid() IS NOT NULL AND NOT public.has_permission('kyc', 'verify') THEN
        NEW.status := 'Pending';
        NEW.submitted_by := auth.uid();
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_enforce_kyc_document_insert_defaults ON public.seller_kyc_documents;
CREATE TRIGGER trg_enforce_kyc_document_insert_defaults
    BEFORE INSERT ON public.seller_kyc_documents
    FOR EACH ROW EXECUTE FUNCTION public.enforce_kyc_document_insert_defaults();


-- ============================================================================
-- L1. profiles: role is server-owned, email mirrors auth.users
-- ============================================================================
REVOKE UPDATE (role) ON public.profiles FROM authenticated, anon, PUBLIC;

CREATE OR REPLACE FUNCTION public.protect_profile_identity_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    IF auth.uid() IS NOT NULL AND NOT public.has_permission('customers', 'edit') THEN
        IF TG_OP = 'UPDATE' THEN
            NEW.role := OLD.role;
        END IF;
        NEW.email := COALESCE((SELECT u.email FROM auth.users u WHERE u.id = NEW.id), NEW.email);
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_protect_profile_identity_fields ON public.profiles;
CREATE TRIGGER trg_protect_profile_identity_fields
    BEFORE INSERT OR UPDATE ON public.profiles
    FOR EACH ROW EXECUTE FUNCTION public.protect_profile_identity_fields();


-- ============================================================================
-- L5. Tracking events: staff access through has_permission, not legacy role='admin'
-- ============================================================================
CREATE OR REPLACE FUNCTION public.get_order_tracking_events(p_order_id TEXT)
RETURNS TABLE (
    id UUID,
    order_id TEXT,
    status TEXT,
    description TEXT,
    location TEXT,
    created_at TIMESTAMPTZ
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
    SELECT ote.id, ote.order_id, COALESCE(ote.status, ote.event_type) AS status,
           ote.description, ote.location, ote.created_at
    FROM public.order_tracking_events ote
    JOIN public.buyer_orders bo ON bo.id = ote.order_id
    WHERE ote.order_id = p_order_id
      AND auth.uid() IS NOT NULL
      AND (
          bo.customer_user_id = auth.uid()
          OR EXISTS (
              SELECT 1 FROM public.order_items oi
              JOIN public.seller_stores ss ON ss.id = oi.seller_store_id
              WHERE oi.order_id = p_order_id AND ss.owner_id = auth.uid()
          )
          OR public.has_permission('orders', 'view')
      )
    ORDER BY ote.created_at ASC;
$$;


-- ============================================================================
-- L5 + L7. seller_update_fulfillment_status: permission model + variant stock
-- ============================================================================
CREATE OR REPLACE FUNCTION public.seller_update_fulfillment_status(
    p_order_id TEXT,
    p_new_status TEXT,
    p_seller_store_id UUID DEFAULT NULL,
    p_courier_name TEXT DEFAULT NULL,
    p_tracking_number TEXT DEFAULT NULL,
    p_notes TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_current_user_id UUID;
    v_is_deactivated BOOLEAN;
    v_order RECORD;
    v_target_store_id UUID;
    v_store_count INT;
    v_old_status TEXT;
    v_stock_restored BOOLEAN;
    v_item RECORD;
BEGIN
    v_current_user_id := auth.uid();
    IF v_current_user_id IS NULL THEN
        RAISE EXCEPTION 'Authentication required.' USING ERRCODE = '42501';
    END IF;

    SELECT is_deactivated INTO v_is_deactivated FROM public.profiles WHERE id = v_current_user_id;
    IF v_is_deactivated = TRUE THEN
        RAISE EXCEPTION 'Account is deactivated. Please contact support.' USING ERRCODE = '42501';
    END IF;

    IF p_new_status = 'Delivered' THEN
        IF public.has_permission('orders', 'release') OR public.has_permission('shipping', 'update') THEN
            IF p_seller_store_id IS NOT NULL THEN
                RETURN public.admin_mark_order_delivered(p_order_id, p_seller_store_id);
            END IF;
            RAISE EXCEPTION 'p_seller_store_id is required to mark a fulfillment Delivered.' USING ERRCODE = '22023';
        ELSE
            RAISE EXCEPTION 'Access denied: Sellers cannot mark orders as Delivered. Delivery must be verified by admin or courier.' USING ERRCODE = '42501';
        END IF;
    END IF;

    IF p_new_status NOT IN ('Processing', 'Shipped', 'Cancelled') THEN
        RAISE EXCEPTION 'Invalid seller status transition: %. Allowed values are Processing, Shipped, or Cancelled.', p_new_status USING ERRCODE = '22023';
    END IF;

    SELECT id, order_number, status, payment_status, payment_method, customer_user_id
    INTO v_order
    FROM public.buyer_orders
    WHERE id = p_order_id
    FOR UPDATE;

    IF v_order.id IS NULL THEN
        RAISE EXCEPTION 'Order not found.' USING ERRCODE = 'P0002';
    END IF;

    IF p_seller_store_id IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1 FROM public.order_items oi
            JOIN public.seller_stores ss ON ss.id = oi.seller_store_id
            WHERE oi.order_id = p_order_id
              AND oi.seller_store_id = p_seller_store_id
              AND ss.owner_id = v_current_user_id
        ) THEN
            RAISE EXCEPTION 'Access denied: You do not own store %.', p_seller_store_id USING ERRCODE = 'P0001';
        END IF;
        v_target_store_id := p_seller_store_id;
    ELSE
        SELECT COUNT(DISTINCT oi.seller_store_id) INTO v_store_count
        FROM public.order_items oi
        JOIN public.seller_stores ss ON ss.id = oi.seller_store_id
        WHERE oi.order_id = p_order_id AND ss.owner_id = v_current_user_id;

        IF v_store_count = 0 THEN
            RAISE EXCEPTION 'Unauthorized to update fulfillment status for this store. User does not own a registered seller store.' USING ERRCODE = '42501';
        ELSIF v_store_count > 1 THEN
            RAISE EXCEPTION 'Multiple stores found for this order. Please specify p_seller_store_id.' USING ERRCODE = '22023';
        END IF;

        SELECT DISTINCT oi.seller_store_id INTO v_target_store_id
        FROM public.order_items oi
        JOIN public.seller_stores ss ON ss.id = oi.seller_store_id
        WHERE oi.order_id = p_order_id AND ss.owner_id = v_current_user_id;
    END IF;

    IF NOT public.is_approved_active_seller_store(v_target_store_id) THEN
        RAISE EXCEPTION 'Seller store is not approved or is suspended.' USING ERRCODE = '42501';
    END IF;

    SELECT fulfillment_status, stock_restored INTO v_old_status, v_stock_restored
    FROM public.store_fulfillments
    WHERE order_id = p_order_id AND seller_store_id = v_target_store_id
    FOR UPDATE;

    IF v_old_status IS NULL THEN
        INSERT INTO public.store_fulfillments (
            order_id, seller_store_id, fulfillment_status, courier_name, tracking_number, notes
        ) VALUES (
            p_order_id, v_target_store_id, 'Pending', p_courier_name, p_tracking_number, p_notes
        );
        v_old_status := 'Pending';
        v_stock_restored := FALSE;
    END IF;

    IF v_old_status = 'Pending' AND p_new_status NOT IN ('Processing', 'Shipped', 'Cancelled') THEN
        RAISE EXCEPTION 'Pending fulfillment can only transition to Processing or Cancelled.' USING ERRCODE = '22023';
    ELSIF v_old_status = 'Processing' AND p_new_status NOT IN ('Shipped', 'Cancelled') THEN
        RAISE EXCEPTION 'Processing fulfillment can only transition to Shipped or Cancelled.' USING ERRCODE = '22023';
    ELSIF v_old_status = 'Shipped' AND p_new_status = 'Cancelled' THEN
        RAISE EXCEPTION 'Cannot cancel an order that has already shipped.' USING ERRCODE = '22023';
    ELSIF v_old_status IN ('Delivered', 'Cancelled') THEN
        RAISE EXCEPTION 'Finalized fulfillments cannot change status.' USING ERRCODE = '22023';
    END IF;

    UPDATE public.store_fulfillments
    SET fulfillment_status = p_new_status,
        courier_name = COALESCE(p_courier_name, courier_name),
        tracking_number = COALESCE(p_tracking_number, tracking_number),
        notes = COALESCE(p_notes, notes),
        shipped_at = CASE WHEN p_new_status = 'Shipped' THEN NOW() ELSE shipped_at END,
        updated_at = NOW()
    WHERE order_id = p_order_id AND seller_store_id = v_target_store_id;

    IF p_new_status = 'Cancelled' AND COALESCE(v_stock_restored, FALSE) = FALSE THEN
        FOR v_item IN (
            SELECT product_id, variant_id, quantity
            FROM public.order_items
            WHERE order_id = p_order_id AND seller_store_id = v_target_store_id
        ) LOOP
            IF v_item.variant_id IS NOT NULL THEN
                UPDATE public.product_variants
                SET stock_quantity = stock_quantity + v_item.quantity, updated_at = NOW()
                WHERE id = v_item.variant_id;
            ELSE
                UPDATE public.products
                SET stock_quantity = stock_quantity + v_item.quantity, updated_at = NOW()
                WHERE id = v_item.product_id;
            END IF;
        END LOOP;

        UPDATE public.store_fulfillments
        SET stock_restored = TRUE, updated_at = NOW()
        WHERE order_id = p_order_id AND seller_store_id = v_target_store_id;
    END IF;

    IF p_new_status = 'Shipped' AND v_order.status NOT IN ('Delivered', 'Cancelled') THEN
        UPDATE public.buyer_orders SET status = 'Shipped', updated_at = NOW() WHERE id = p_order_id;
    ELSIF p_new_status = 'Processing' AND v_order.status = 'Pending' THEN
        UPDATE public.buyer_orders SET status = 'Processing', updated_at = NOW() WHERE id = p_order_id;
    ELSIF p_new_status = 'Cancelled'
          AND NOT EXISTS (SELECT 1 FROM public.store_fulfillments
                          WHERE order_id = p_order_id AND fulfillment_status <> 'Cancelled') THEN
        UPDATE public.buyer_orders SET status = 'Cancelled', updated_at = NOW() WHERE id = p_order_id;
    END IF;

    INSERT INTO public.order_tracking_events (
        order_id, seller_store_id, event_type, description, location
    ) VALUES (
        p_order_id, v_target_store_id, p_new_status,
        'Fulfillment updated to ' || p_new_status || COALESCE(' (' || LEFT(p_notes, 500) || ')', ''),
        COALESCE(p_courier_name, 'Courier Facility')
    );

    PERFORM public.internal_create_notification(
        v_order.customer_user_id,
        'ORDER_FULFILLMENT',
        'Order ' || COALESCE(v_order.order_number, p_order_id) || ' Status Update',
        'Your order items from store have updated to ' || p_new_status,
        jsonb_build_object('order_id', p_order_id, 'seller_store_id', v_target_store_id, 'status', p_new_status)
    );

    RETURN jsonb_build_object(
        'success', TRUE,
        'order_id', p_order_id,
        'seller_store_id', v_target_store_id,
        'fulfillment_status', p_new_status,
        'store_fulfillment_status', p_new_status
    );
END;
$$;


-- ============================================================================
-- L7. Return requests: row lock (no concurrent over-return) + 30 day window
-- ============================================================================
CREATE OR REPLACE FUNCTION public.submit_return_request(
    p_order_id TEXT,
    p_order_item_id UUID,
    p_quantity INT,
    p_reason TEXT,
    p_description TEXT DEFAULT NULL,
    p_evidence_urls TEXT[] DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_buyer_id UUID;
    v_is_deactivated BOOLEAN;
    v_item RECORD;
    v_delivered_at TIMESTAMPTZ;
    v_already_returned INT := 0;
    v_claim_id UUID;
    v_url TEXT;
BEGIN
    v_buyer_id := auth.uid();
    IF v_buyer_id IS NULL THEN
        RAISE EXCEPTION 'Authentication required.' USING ERRCODE = '42501';
    END IF;

    SELECT is_deactivated INTO v_is_deactivated FROM public.profiles WHERE id = v_buyer_id;
    IF v_is_deactivated = TRUE THEN
        RAISE EXCEPTION 'Account is deactivated. Please contact support.' USING ERRCODE = '42501';
    END IF;

    -- Lock the order item so concurrent requests are serialised.
    SELECT oi.id, oi.order_id, oi.seller_store_id, oi.quantity, oi.unit_price,
           bo.customer_user_id, bo.status, bo.updated_at AS order_updated_at
    INTO v_item
    FROM public.order_items oi
    JOIN public.buyer_orders bo ON bo.id = oi.order_id
    WHERE oi.id = p_order_item_id AND oi.order_id = p_order_id
    FOR UPDATE OF oi;

    IF v_item.id IS NULL OR v_item.customer_user_id <> v_buyer_id THEN
        RAISE EXCEPTION 'Order item not found or does not belong to caller.' USING ERRCODE = '42501';
    END IF;
    IF v_item.status <> 'Delivered' THEN
        RAISE EXCEPTION 'Returns can only be requested for Delivered orders.' USING ERRCODE = '22023';
    END IF;

    SELECT sf.delivered_at INTO v_delivered_at
    FROM public.store_fulfillments sf
    WHERE sf.order_id = p_order_id AND sf.seller_store_id = v_item.seller_store_id;
    v_delivered_at := COALESCE(v_delivered_at, v_item.order_updated_at);
    IF v_delivered_at < NOW() - INTERVAL '30 days' THEN
        RAISE EXCEPTION 'The 30 day return window for this order has closed.' USING ERRCODE = '22023';
    END IF;

    IF p_quantity IS NULL OR p_quantity <= 0 OR p_quantity > v_item.quantity THEN
        RAISE EXCEPTION 'Invalid return quantity.' USING ERRCODE = '22023';
    END IF;
    IF p_reason IS NULL OR TRIM(p_reason) = '' THEN
        RAISE EXCEPTION 'A return reason is required.' USING ERRCODE = '22023';
    END IF;
    IF p_evidence_urls IS NOT NULL THEN
        IF array_length(p_evidence_urls, 1) > 10 THEN
            RAISE EXCEPTION 'At most 10 evidence files are allowed.' USING ERRCODE = '22023';
        END IF;
        -- Evidence must be objects the buyer uploaded to their own return-evidence folder.
        FOREACH v_url IN ARRAY p_evidence_urls LOOP
            IF v_url IS NULL
               OR v_url NOT LIKE v_buyer_id::text || '/%'
               OR v_url LIKE '%..%'
               OR length(v_url) > 500 THEN
                RAISE EXCEPTION 'Evidence must be files uploaded to your own return-evidence folder.' USING ERRCODE = '22023';
            END IF;
        END LOOP;
    END IF;

    SELECT COALESCE(SUM(quantity), 0) INTO v_already_returned
    FROM public.return_requests
    WHERE order_item_id = p_order_item_id AND status NOT IN ('Rejected');

    IF (p_quantity + v_already_returned) > v_item.quantity THEN
        RAISE EXCEPTION 'Return quantity exceeds eligible purchased quantity. Eligible: %, Requested: %',
            (v_item.quantity - v_already_returned), p_quantity USING ERRCODE = 'P0001';
    END IF;

    INSERT INTO public.return_requests (
        order_id, order_item_id, seller_store_id, customer_user_id,
        quantity, reason, description, evidence_urls, status
    ) VALUES (
        p_order_id, p_order_item_id, v_item.seller_store_id, v_buyer_id,
        p_quantity, LEFT(p_reason, 200), LEFT(p_description, 2000), p_evidence_urls, 'Requested'
    ) RETURNING id INTO v_claim_id;

    RETURN jsonb_build_object('success', TRUE, 'claim_id', v_claim_id);
END;
$$;


-- ============================================================================
-- L8. Public media buckets: uploads only by users who own a seller store
-- ============================================================================
DROP POLICY IF EXISTS "Sellers upload product images to own folder" ON storage.objects;
CREATE POLICY "Sellers upload product images to own folder" ON storage.objects
    FOR INSERT TO authenticated
    WITH CHECK (
        bucket_id = 'product-images'
        AND (storage.foldername(name))[1] = auth.uid()::text
        AND EXISTS (SELECT 1 FROM public.seller_stores ss WHERE ss.owner_id = auth.uid())
    );

DROP POLICY IF EXISTS "Sellers can upload own store media" ON storage.objects;
CREATE POLICY "Sellers can upload own store media" ON storage.objects
    FOR INSERT TO authenticated
    WITH CHECK (
        bucket_id = 'seller-store-media'
        AND (storage.foldername(name))[1] = auth.uid()::text
        AND EXISTS (SELECT 1 FROM public.seller_stores ss WHERE ss.owner_id = auth.uid())
    );


-- ============================================================================
-- L9. Remove superseded duplicate policies (policies are OR-ed, so old
-- permissive ones silently widened access next to the newer strict ones)
-- ============================================================================
DROP POLICY IF EXISTS "Admins manage categories" ON public.categories;
DROP POLICY IF EXISTS "Admins can manage categories" ON public.categories;
DROP POLICY IF EXISTS "Public view active categories" ON public.categories;
DROP POLICY IF EXISTS "Anyone can view active categories" ON public.categories;

DROP POLICY IF EXISTS "Sellers view own wallet account; Admins view all" ON public.wallet_accounts;
DROP POLICY IF EXISTS "Users and admins can view relevant user roles" ON public.user_roles;
DROP POLICY IF EXISTS "Roles mutate policy" ON public.user_roles;
DROP POLICY IF EXISTS "Sellers can view own payout requests" ON public.seller_payout_requests;
DROP POLICY IF EXISTS "Sellers view own KYC" ON public.seller_kyc_documents;

-- Seller-created payout requests must go through seller_request_payout (balance checked).
DROP POLICY IF EXISTS "Sellers can create payout requests for own store" ON public.seller_payout_requests;
REVOKE INSERT ON public.seller_payout_requests FROM authenticated, anon, PUBLIC;


-- ============================================================================
-- H1 (systemic). Functions are not executable by PUBLIC/anon unless allow-listed
-- ============================================================================
DO $$
DECLARE
    r RECORD;
BEGIN
    FOR r IN
        SELECT p.oid::regprocedure AS sig
        FROM pg_proc p
        WHERE p.pronamespace = 'public'::regnamespace
          AND p.prokind = 'f'
          AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')
    LOOP
        EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon', r.sig);
        EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated, service_role', r.sig);
    END LOOP;

    -- Internal helpers and jobs: never callable from the client.
    FOR r IN
        SELECT p.oid::regprocedure AS sig
        FROM pg_proc p
        WHERE p.pronamespace = 'public'::regnamespace
          AND p.prokind = 'f'
          AND (p.proname LIKE 'internal\_%' OR p.proname = 'release_mature_held_seller_earnings')
    LOOP
        EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM authenticated', r.sig);
    END LOOP;
END $$;

-- New functions created later in public are not exposed to PUBLIC/anon by default.
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
        EXECUTE 'ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE EXECUTE ON FUNCTIONS FROM anon';
    END IF;
END $$;

-- Anonymous allow-list:
--   * helpers referenced by RLS policies that apply to anon (products, product_variants,
--     categories, brands, cms_banners, seller_stores, storage.objects)
--   * public storefront RPCs
GRANT EXECUTE ON FUNCTION public.is_approved_active_seller_store(UUID) TO anon;
GRANT EXECUTE ON FUNCTION public.owns_seller_store(UUID) TO anon;
GRANT EXECUTE ON FUNCTION public.has_permission(TEXT, TEXT) TO anon;
GRANT EXECUTE ON FUNCTION public.is_admin() TO anon;
GRANT EXECUTE ON FUNCTION public.get_current_user_role() TO anon;
GRANT EXECUTE ON FUNCTION public.quote_order(JSONB, TEXT, TEXT) TO anon;
GRANT EXECUTE ON FUNCTION public.get_flash_sale_products(INT) TO anon;
-- internal_shipping_fee and internal_evaluate_platform_voucher stay server-only
-- (both are only called from SECURITY DEFINER functions).
