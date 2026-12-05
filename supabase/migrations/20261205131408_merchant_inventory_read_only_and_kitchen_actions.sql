BEGIN;

ALTER TABLE public.products ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS products_insert_policy ON public.products;
DROP POLICY IF EXISTS products_update_policy ON public.products;
DROP POLICY IF EXISTS products_delete_policy ON public.products;

CREATE POLICY restaurant_product_management ON public.products
  FOR ALL TO authenticated
  USING (
    store_id IN (
      SELECT store.id FROM public.stores AS store
      WHERE store.merchant_id = (SELECT auth.uid())
        AND store.fulfillment_type = 'restaurant'
    )
  )
  WITH CHECK (
    store_id IN (
      SELECT store.id FROM public.stores AS store
      WHERE store.merchant_id = (SELECT auth.uid())
        AND store.fulfillment_type = 'restaurant'
    )
  );

-- Restrictive policies also apply if an independent permissive policy grants a write.
CREATE POLICY restaurant_or_admin_product_insert ON public.products
  AS RESTRICTIVE FOR INSERT TO authenticated
  WITH CHECK (
    (SELECT public.is_admin()) OR store_id IN (
      SELECT store.id FROM public.stores AS store
      WHERE store.merchant_id = (SELECT auth.uid())
        AND store.fulfillment_type = 'restaurant'
    )
  );

CREATE POLICY restaurant_or_admin_product_update ON public.products
  AS RESTRICTIVE FOR UPDATE TO authenticated
  USING (
    (SELECT public.is_admin()) OR store_id IN (
      SELECT store.id FROM public.stores AS store
      WHERE store.merchant_id = (SELECT auth.uid())
        AND store.fulfillment_type = 'restaurant'
    )
  )
  WITH CHECK (
    (SELECT public.is_admin()) OR store_id IN (
      SELECT store.id FROM public.stores AS store
      WHERE store.merchant_id = (SELECT auth.uid())
        AND store.fulfillment_type = 'restaurant'
    )
  );

CREATE POLICY restaurant_or_admin_product_delete ON public.products
  AS RESTRICTIVE FOR DELETE TO authenticated
  USING (
    (SELECT public.is_admin()) OR store_id IN (
      SELECT store.id FROM public.stores AS store
      WHERE store.merchant_id = (SELECT auth.uid())
        AND store.fulfillment_type = 'restaurant'
    )
  );

DROP POLICY IF EXISTS fbs_supplier_product_scope ON public.products;
CREATE POLICY fbs_supplier_product_scope ON public.products
  AS RESTRICTIVE FOR SELECT TO authenticated
  USING (
    NOT (SELECT merchant_fbs.is_supplier()) OR store_id IN (
      SELECT store.id FROM public.stores AS store
      WHERE store.merchant_id = (SELECT auth.uid())
    )
  );

CREATE OR REPLACE FUNCTION catalog_admin.guard_product_moderation()
RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path = ''
AS $$
DECLARE
  target_store_id uuid;
BEGIN
  IF current_user NOT IN ('anon', 'authenticated') OR public.is_admin() IS TRUE THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  target_store_id := CASE WHEN TG_OP = 'INSERT' THEN NEW.store_id ELSE OLD.store_id END;
  IF NOT EXISTS (
    SELECT 1 FROM public.stores AS store
    WHERE store.id = target_store_id
      AND store.merchant_id = (SELECT auth.uid())
      AND store.fulfillment_type = 'restaurant'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'مخزون FBS متاح للتاجر للعرض فقط.';
  END IF;

  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;

  IF TG_OP = 'INSERT' THEN
    NEW.stock_quantity := 0;
    NEW.warehouse_code := NULL;
    NEW.review_status := 'approved';
    NEW.is_featured := false;
  ELSIF (NEW.store_id, NEW.stock_quantity, NEW.warehouse_code, NEW.barcode, NEW.review_status, NEW.is_featured)
    IS DISTINCT FROM (OLD.store_id, OLD.stock_quantity, OLD.warehouse_code, OLD.barcode, OLD.review_status, OLD.is_featured)
  THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'لا يمكن تغيير المخزون أو الكود أو بيانات الاعتماد.';
  END IF;

  IF EXISTS (
    WITH new_stock AS (
      SELECT variant.value->>'id' AS id, variant.value->'stock_quantity' AS quantity
      FROM jsonb_array_elements(COALESCE(NULLIF(NEW.variants, 'null'::jsonb), '[]'::jsonb)) AS variant(value)
      WHERE COALESCE(variant.value->>'stock_quantity', '0') <> '0'
    ), old_stock AS (
      SELECT variant.value->>'id' AS id, variant.value->'stock_quantity' AS quantity
      FROM jsonb_array_elements(
        CASE WHEN TG_OP = 'INSERT' THEN '[]'::jsonb
             ELSE COALESCE(NULLIF(OLD.variants, 'null'::jsonb), '[]'::jsonb) END
      ) AS variant(value)
      WHERE COALESCE(variant.value->>'stock_quantity', '0') <> '0'
    )
    SELECT id, quantity FROM new_stock EXCEPT ALL SELECT id, quantity FROM old_stock
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'توفر أصناف المطعم لا يعتمد على كمية مخزون.';
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION restaurant_ops.assert_kitchen_transition(
  previous_order public.orders,
  next_status public.order_status_enum
)
RETURNS void
LANGUAGE plpgsql SECURITY INVOKER SET search_path = ''
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.stores AS store
    WHERE store.id = previous_order.store_id
      AND store.merchant_id = (SELECT auth.uid())
      AND store.fulfillment_type = 'restaurant'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'المطبخ يغيّر حالة التجهيز فقط لطلبات مطعمه.';
  END IF;

  IF NOT COALESCE(
    (previous_order.status = 'pending' AND next_status IN ('confirmed', 'preparing', 'cancelled'))
    OR (previous_order.status = 'confirmed' AND next_status = 'preparing')
    OR (previous_order.status = 'preparing' AND next_status = 'ready'),
    false
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'انتقال حالة المطبخ غير مسموح.';
  END IF;

  IF next_status = 'cancelled' AND previous_order.captain_id IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'لا يمكن رفض طلب تم إسناده لكابتن.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.order_items AS item
    WHERE item.order_id = previous_order.id AND (
      item.product_id IS NULL OR EXISTS (
        SELECT 1 FROM public.products AS product
        WHERE product.id = item.product_id AND product.store_id = previous_order.store_id
      )
    )
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'انتظر وصول أصناف الطلب قبل تغيير حالته.';
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION restaurant_ops.assert_kitchen_transition(public.orders, public.order_status_enum)
FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION restaurant_ops.assert_kitchen_transition(public.orders, public.order_status_enum)
TO authenticated;

CREATE OR REPLACE FUNCTION restaurant_ops.guard_kitchen_transition()
RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path = ''
AS $$
BEGIN
  IF current_user <> 'authenticated' OR NOT merchant_fbs.is_supplier() THEN
    RETURN NEW;
  END IF;

  IF (to_jsonb(NEW) - 'status') IS DISTINCT FROM (to_jsonb(OLD) - 'status') THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'المطبخ يغيّر حالة التجهيز فقط لطلبات مطعمه.';
  END IF;

  PERFORM restaurant_ops.assert_kitchen_transition(OLD, NEW.status);

  IF NEW.status IN ('confirmed', 'preparing') THEN
    NEW.accepted_at := COALESCE(OLD.accepted_at, now());
  ELSIF NEW.status = 'ready' THEN
    NEW.prepared_at := COALESCE(OLD.prepared_at, now());
  ELSIF NEW.status = 'cancelled' THEN
    NEW.cancelled_at := now();
    NEW.cancellation_reason := 'رفض المطعم الطلب';
  END IF;
  RETURN NEW;
END;
$$;

-- This existing RPC runs with its owner's privileges. Apply the same store
-- and transition checks here as for direct authenticated order updates.
CREATE OR REPLACE FUNCTION public.update_order_status(
  p_order_id uuid,
  p_new_status text,
  p_changed_by uuid DEFAULT NULL,
  p_notes text DEFAULT NULL,
  p_cancellation_reason text DEFAULT NULL
)
RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  actor_id uuid := (SELECT auth.uid());
  previous_order public.orders;
  next_status public.order_status_enum;
  actor_is_admin boolean;
  kitchen_actor boolean;
BEGIN
  IF actor_id IS NULL OR (p_changed_by IS NOT NULL AND p_changed_by <> actor_id) THEN
    RETURN json_build_object('success', false, 'error', 'ليس لديك صلاحية لتعديل هذا الطلب');
  END IF;

  IF p_order_id IS NULL OR p_new_status IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'معرف الطلب والحالة الجديدة مطلوبان');
  END IF;

  BEGIN
    next_status := p_new_status::public.order_status_enum;
  EXCEPTION WHEN invalid_text_representation THEN
    RETURN json_build_object('success', false, 'error', 'حالة الطلب غير صالحة');
  END;

  actor_is_admin := COALESCE(public.is_admin(), false);
  kitchen_actor := NOT actor_is_admin AND merchant_fbs.is_supplier();

  SELECT customer_order.* INTO previous_order
  FROM public.orders AS customer_order
  WHERE customer_order.id = p_order_id
    AND (
      actor_is_admin
      OR (kitchen_actor AND EXISTS (
        SELECT 1 FROM public.stores AS store
        WHERE store.id = customer_order.store_id
          AND store.merchant_id = actor_id
          AND store.fulfillment_type = 'restaurant'
      ))
      OR (NOT kitchen_actor AND (
        (customer_order.client_id = actor_id AND next_status = 'cancelled'
          AND customer_order.status IN ('pending', 'confirmed'))
        OR customer_order.captain_id = actor_id
      ))
    )
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'ليس لديك صلاحية لتعديل هذا الطلب');
  END IF;

  IF kitchen_actor THEN
    BEGIN
      PERFORM restaurant_ops.assert_kitchen_transition(previous_order, next_status);
    EXCEPTION WHEN insufficient_privilege OR check_violation THEN
      RETURN json_build_object('success', false, 'error', SQLERRM);
    END;
  END IF;

  UPDATE public.orders
  SET status = next_status,
      cancellation_reason = CASE
        WHEN kitchen_actor AND next_status = 'cancelled' THEN 'رفض المطعم الطلب'
        WHEN NOT kitchen_actor THEN COALESCE(p_cancellation_reason, cancellation_reason)
        ELSE cancellation_reason
      END,
      cancelled_at = CASE WHEN next_status = 'cancelled' THEN COALESCE(cancelled_at, now()) ELSE cancelled_at END,
      accepted_at = CASE WHEN next_status IN ('confirmed', 'preparing') THEN COALESCE(accepted_at, now()) ELSE accepted_at END,
      prepared_at = CASE WHEN next_status = 'ready' THEN COALESCE(prepared_at, now()) ELSE prepared_at END,
      picked_up_at = CASE WHEN next_status = 'picked_up' THEN COALESCE(picked_up_at, now()) ELSE picked_up_at END,
      delivered_at = CASE WHEN next_status = 'delivered' THEN COALESCE(delivered_at, now()) ELSE delivered_at END,
      updated_at = now()
  WHERE id = previous_order.id;

  INSERT INTO public.order_status_logs (order_id, old_status, new_status, changed_by, notes)
  VALUES (previous_order.id, previous_order.status::text, p_new_status, actor_id, p_notes);

  RETURN json_build_object(
    'success', true,
    'order_id', previous_order.id,
    'old_status', previous_order.status,
    'new_status', next_status
  );
END;
$$;

REVOKE ALL ON FUNCTION public.update_order_status(uuid, text, uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_order_status(uuid, text, uuid, text, text) TO authenticated;

COMMIT;
