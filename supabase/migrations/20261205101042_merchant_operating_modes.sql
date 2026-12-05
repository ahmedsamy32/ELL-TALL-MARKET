BEGIN;

-- These columns are already present on the hosted project. Initialize local schemas too.
ALTER TABLE public.stores
  ADD COLUMN IF NOT EXISTS fulfillment_type text,
  ADD COLUMN IF NOT EXISTS is_accepting_orders boolean;
UPDATE public.stores SET fulfillment_type = 'fbs' WHERE fulfillment_type IS NULL;
UPDATE public.stores SET is_accepting_orders = true WHERE is_accepting_orders IS NULL;
ALTER TABLE public.stores
  ALTER COLUMN fulfillment_type SET DEFAULT 'fbs',
  ALTER COLUMN fulfillment_type SET NOT NULL,
  ALTER COLUMN is_accepting_orders SET DEFAULT true,
  ALTER COLUMN is_accepting_orders SET NOT NULL;
ALTER TABLE public.stores DROP CONSTRAINT IF EXISTS merchant_operating_modes_valid_type;
ALTER TABLE public.stores ADD CONSTRAINT merchant_operating_modes_valid_type
  CHECK (fulfillment_type IN ('fbs', 'restaurant'));

CREATE SCHEMA IF NOT EXISTS restaurant_ops;
REVOKE ALL ON SCHEMA restaurant_ops FROM PUBLIC;
GRANT USAGE ON SCHEMA restaurant_ops TO authenticated;

CREATE OR REPLACE FUNCTION restaurant_ops.guard_store_operating_mode()
RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path = ''
AS $$
BEGIN
  IF current_user = 'authenticated' AND public.is_admin() IS DISTINCT FROM true THEN
    IF NEW.fulfillment_type IS DISTINCT FROM OLD.fulfillment_type THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'تغيير نوع تشغيل المتجر من صلاحيات الإدارة.';
    END IF;
    IF NEW.is_accepting_orders IS DISTINCT FROM OLD.is_accepting_orders
      AND (OLD.fulfillment_type <> 'restaurant' OR OLD.merchant_id IS DISTINCT FROM auth.uid())
    THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'إيقاف استقبال الطلبات متاح لصاحب المطعم.';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS guard_store_operating_mode ON public.stores;
CREATE TRIGGER guard_store_operating_mode
  BEFORE UPDATE OF fulfillment_type, is_accepting_orders ON public.stores
  FOR EACH ROW EXECUTE FUNCTION restaurant_ops.guard_store_operating_mode();

CREATE OR REPLACE FUNCTION restaurant_ops.check_order_intake()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  store_mode text;
  accepting boolean;
BEGIN
  SELECT store.fulfillment_type, store.is_accepting_orders
  INTO store_mode, accepting
  FROM public.stores AS store
  WHERE store.id = NEW.store_id
  FOR SHARE;
  IF store_mode = 'restaurant' AND accepting IS DISTINCT FROM true THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'RESTAURANT_ORDERS_PAUSED';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS check_restaurant_order_intake ON public.orders;
CREATE TRIGGER check_restaurant_order_intake
  BEFORE INSERT ON public.orders
  FOR EACH ROW EXECUTE FUNCTION restaurant_ops.check_order_intake();

CREATE OR REPLACE FUNCTION catalog_admin.guard_product_moderation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  store_mode text;
BEGIN
  IF current_user NOT IN ('anon', 'authenticated') OR public.is_admin() IS TRUE THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  SELECT store.fulfillment_type INTO store_mode
  FROM public.stores AS store
  WHERE store.id = CASE WHEN TG_OP = 'DELETE' THEN OLD.store_id ELSE NEW.store_id END
    AND store.merchant_id = (SELECT auth.uid());

  IF store_mode = 'restaurant' THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;

    IF TG_OP = 'INSERT' THEN
      NEW.stock_quantity := 0;
      NEW.warehouse_code := NULL;
      NEW.review_status := 'approved';
      NEW.is_featured := false;
    ELSE
      IF (NEW.store_id, NEW.stock_quantity, NEW.warehouse_code, NEW.barcode, NEW.review_status, NEW.is_featured)
        IS DISTINCT FROM (OLD.store_id, OLD.stock_quantity, OLD.warehouse_code, OLD.barcode, OLD.review_status, OLD.is_featured)
      THEN
        RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'لا يمكن تغيير المخزون أو الكود أو بيانات الاعتماد.';
      END IF;
    END IF;

    -- Restaurant availability is boolean. Reject quantities introduced through option data.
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
  END IF;

  IF TG_OP = 'DELETE' THEN
    IF COALESCE(OLD.stock_quantity, 0) > 0 OR EXISTS (
      SELECT 1
      FROM jsonb_array_elements(COALESCE(NULLIF(OLD.variants, 'null'::jsonb), '[]'::jsonb)) AS variant(value)
      WHERE CASE
        WHEN jsonb_typeof(variant.value->'stock_quantity') = 'number'
        THEN (variant.value->>'stock_quantity')::numeric > 0
        ELSE false
      END
    ) THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'لا يمكن حذف منتج له مخزون في المستودع.';
    END IF;
    RETURN OLD;
  END IF;

  IF TG_OP = 'INSERT' THEN
    NEW.warehouse_code := NULL;
    NEW.stock_quantity := 0;
    NEW.in_stock := false;
    NEW.is_active := false;
    NEW.review_status := 'pending';
    NEW.is_featured := false;
    IF EXISTS (
      SELECT 1
      FROM jsonb_array_elements(COALESCE(NULLIF(NEW.variants, 'null'::jsonb), '[]'::jsonb)) AS variant(value)
      WHERE COALESCE(variant.value->>'stock_quantity', '0') <> '0'
    ) THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'مخزون خيارات المنتج من صلاحيات المستودع.';
    END IF;
    RETURN NEW;
  END IF;

  IF (NEW.store_id, NEW.warehouse_code, NEW.barcode, NEW.stock_quantity, NEW.in_stock)
    IS DISTINCT FROM (OLD.store_id, OLD.warehouse_code, OLD.barcode, OLD.stock_quantity, OLD.in_stock)
  THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'تعديل مخزون المستودع وأكواد المنتج من صلاحيات الإدارة.';
  END IF;

  IF (NEW.review_status, NEW.is_featured) IS DISTINCT FROM (OLD.review_status, OLD.is_featured)
    OR (NEW.is_active IS TRUE AND OLD.is_active IS DISTINCT FROM TRUE AND OLD.review_status <> 'approved')
  THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'اعتماد المنتج من صلاحيات الإدارة.';
  END IF;

  IF NEW.variants IS DISTINCT FROM OLD.variants AND EXISTS (
    WITH previous_stock AS (
      SELECT variant.value->>'id' AS id, variant.value->'stock_quantity' AS quantity
      FROM jsonb_array_elements(COALESCE(NULLIF(OLD.variants, 'null'::jsonb), '[]'::jsonb)) AS variant(value)
      WHERE COALESCE(variant.value->>'stock_quantity', '0') <> '0'
    ), next_stock AS (
      SELECT variant.value->>'id' AS id, variant.value->'stock_quantity' AS quantity
      FROM jsonb_array_elements(COALESCE(NULLIF(NEW.variants, 'null'::jsonb), '[]'::jsonb)) AS variant(value)
      WHERE COALESCE(variant.value->>'stock_quantity', '0') <> '0'
    )
    (SELECT id, quantity FROM previous_stock EXCEPT ALL SELECT id, quantity FROM next_stock)
    UNION ALL
    (SELECT id, quantity FROM next_stock EXCEPT ALL SELECT id, quantity FROM previous_stock)
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'مخزون خيارات المنتج من صلاحيات المستودع.';
  END IF;

  RETURN NEW;
END;
$$;

-- Keep the existing SELECT and line-item restrictions. Widen order updates
-- for the owning restaurant only. Column and transition checks are in the trigger.
DROP POLICY IF EXISTS fbs_supplier_order_updates ON public.orders;
CREATE POLICY fbs_supplier_order_updates ON public.orders
  AS RESTRICTIVE FOR UPDATE TO authenticated
  USING (
    NOT (SELECT merchant_fbs.is_supplier())
    OR store_id IN (
      SELECT store.id FROM public.stores AS store
      WHERE store.merchant_id = (SELECT auth.uid())
        AND store.fulfillment_type = 'restaurant'
    )
  )
  WITH CHECK (
    NOT (SELECT merchant_fbs.is_supplier())
    OR store_id IN (
      SELECT store.id FROM public.stores AS store
      WHERE store.merchant_id = (SELECT auth.uid())
        AND store.fulfillment_type = 'restaurant'
    )
  );

CREATE OR REPLACE FUNCTION restaurant_ops.guard_kitchen_transition()
RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path = ''
AS $$
BEGIN
  IF current_user <> 'authenticated' OR NOT merchant_fbs.is_supplier() THEN
    RETURN NEW;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.stores AS store
    WHERE store.id = OLD.store_id
      AND store.merchant_id = (SELECT auth.uid())
      AND store.fulfillment_type = 'restaurant'
  ) OR (to_jsonb(NEW) - 'status') IS DISTINCT FROM (to_jsonb(OLD) - 'status')
  THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'المطبخ يغيّر حالة التجهيز فقط لطلبات مطعمه.';
  END IF;

  IF NOT COALESCE(
    (OLD.status = 'pending' AND NEW.status = 'confirmed')
    OR (OLD.status = 'confirmed' AND NEW.status = 'preparing')
    OR (OLD.status = 'preparing' AND NEW.status = 'ready'),
    false
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'انتقال حالة المطبخ غير مسموح.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.order_items AS item
    WHERE item.order_id = OLD.id AND (
      item.product_id IS NULL OR EXISTS (
        SELECT 1 FROM public.products AS product
        WHERE product.id = item.product_id AND product.store_id = OLD.store_id
      )
    )
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'انتظر وصول أصناف الطلب قبل تغيير حالته.';
  END IF;

  IF NEW.status = 'confirmed' THEN
    NEW.accepted_at := COALESCE(OLD.accepted_at, now());
  ELSIF NEW.status = 'ready' THEN
    NEW.prepared_at := COALESCE(OLD.prepared_at, now());
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS a_guard_restaurant_kitchen_transition ON public.orders;
CREATE TRIGGER a_guard_restaurant_kitchen_transition
  BEFORE UPDATE ON public.orders
  FOR EACH ROW EXECUTE FUNCTION restaurant_ops.guard_kitchen_transition();

-- Preserve the actual per-line supply amount at the moment of sale. Orders
-- predating capture keep an unknown supply cost instead of today's price.
CREATE TABLE IF NOT EXISTS public.merchant_order_item_supply_costs (
  order_item_id uuid PRIMARY KEY REFERENCES public.order_items(id) ON DELETE CASCADE,
  store_id uuid NOT NULL REFERENCES public.stores(id) ON DELETE CASCADE,
  unit_cost numeric(10,2) NOT NULL CHECK (unit_cost >= 0)
);
CREATE INDEX IF NOT EXISTS merchant_order_item_supply_costs_store_idx
  ON public.merchant_order_item_supply_costs(store_id);
ALTER TABLE public.merchant_order_item_supply_costs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.merchant_order_item_supply_costs FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.merchant_order_item_supply_costs TO authenticated;

DROP POLICY IF EXISTS merchant_order_item_supply_cost_scope ON public.merchant_order_item_supply_costs;
CREATE POLICY merchant_order_item_supply_cost_scope ON public.merchant_order_item_supply_costs
  FOR SELECT TO authenticated
  USING (
    (SELECT public.is_admin())
    OR store_id IN (
      SELECT store.id FROM public.stores AS store
      WHERE store.merchant_id = (SELECT auth.uid()) AND store.fulfillment_type = 'fbs'
    )
  );

CREATE OR REPLACE FUNCTION restaurant_ops.record_order_lines()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.merchant_order_item_supply_costs (order_item_id, store_id, unit_cost)
  SELECT item.id, customer_order.store_id, product.cost_price
  FROM inserted_lines AS item
  JOIN public.orders AS customer_order ON customer_order.id = item.order_id
  JOIN public.stores AS store ON store.id = customer_order.store_id AND store.fulfillment_type = 'fbs'
  JOIN public.products AS product ON product.id = item.product_id AND product.store_id = customer_order.store_id
  WHERE product.cost_price >= 0
  ON CONFLICT (order_item_id) DO NOTHING;

  -- Checkout inserts the parent before its items. This scoped order change
  -- refreshes the kitchen after the complete item statement commits.
  UPDATE public.orders AS customer_order
  SET updated_at = now()
  FROM public.stores AS store
  WHERE store.id = customer_order.store_id AND store.fulfillment_type = 'restaurant'
    AND customer_order.id IN (SELECT order_id FROM inserted_lines);
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS record_merchant_order_lines ON public.order_items;
CREATE TRIGGER record_merchant_order_lines
  AFTER INSERT ON public.order_items
  REFERENCING NEW TABLE AS inserted_lines
  FOR EACH STATEMENT EXECUTE FUNCTION restaurant_ops.record_order_lines();

REVOKE ALL ON FUNCTION restaurant_ops.guard_store_operating_mode(), restaurant_ops.check_order_intake(),
  restaurant_ops.guard_kitchen_transition(), restaurant_ops.record_order_lines()
FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.merchant_restaurant_summary(p_store_id uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = ''
AS $$
DECLARE
  cairo_day date := (now() AT TIME ZONE 'Africa/Cairo')::date;
  start_of_day timestamptz;
  end_of_day timestamptz;
  result jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.stores AS store
    WHERE store.id = p_store_id AND store.merchant_id = (SELECT auth.uid())
      AND store.fulfillment_type = 'restaurant'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'هذه المؤشرات لصاحب المطعم فقط.';
  END IF;

  start_of_day := cairo_day::timestamp AT TIME ZONE 'Africa/Cairo';
  end_of_day := (cairo_day + 1)::timestamp AT TIME ZONE 'Africa/Cairo';

  SELECT jsonb_build_object(
    'today_orders', (
      SELECT count(*) FROM public.orders AS customer_order
      WHERE customer_order.store_id = p_store_id
        AND customer_order.created_at >= start_of_day AND customer_order.created_at < end_of_day
    ),
    'today_sales', (
      SELECT coalesce(sum(item.total_price), 0)
      FROM public.orders AS customer_order
      JOIN public.order_items AS item ON item.order_id = customer_order.id
      LEFT JOIN public.products AS product ON product.id = item.product_id AND product.store_id = p_store_id
      WHERE customer_order.store_id = p_store_id AND customer_order.status = 'delivered'
        AND coalesce(customer_order.delivered_at, customer_order.created_at) >= start_of_day
        AND coalesce(customer_order.delivered_at, customer_order.created_at) < end_of_day
        AND (item.product_id IS NULL OR product.id IS NOT NULL)
    ),
    'net_payout', public.merchant_fbs_summary(p_store_id)->'net_payout',
    'available_menu_items', (
      SELECT count(*) FROM public.products AS product
      WHERE product.store_id = p_store_id AND product.is_active IS TRUE
        AND product.in_stock IS TRUE AND product.review_status = 'approved'
    )
  ) INTO result;

  RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.merchant_restaurant_summary(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.merchant_restaurant_summary(uuid) TO authenticated;

DO $$
DECLARE
  table_name text;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_publication WHERE pubname = 'supabase_realtime' AND NOT puballtables) THEN
    FOREACH table_name IN ARRAY ARRAY['orders', 'stores'] LOOP
      IF NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_publication_tables AS publication
        WHERE publication.pubname = 'supabase_realtime'
          AND publication.schemaname = 'public' AND publication.tablename = table_name
      ) THEN
        EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', table_name);
      END IF;
    END LOOP;
  END IF;
END;
$$;

-- The warehouse inventory migration exists on some installations only.
DO $migration$
BEGIN
  IF to_regprocedure('admin_order_stock.on_status_change()') IS NOT NULL THEN
    EXECUTE $definition$
CREATE OR REPLACE FUNCTION admin_order_stock.on_status_change()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  actor uuid := auth.uid();
  direction text;
BEGIN
  IF OLD.status = 'pending' AND NEW.status IN ('confirmed', 'preparing') THEN
    IF EXISTS (
      SELECT 1 FROM public.stores AS store
      WHERE store.id = OLD.store_id AND store.fulfillment_type = 'restaurant'
    ) THEN
      RETURN NEW;
    END IF;
    direction := 'deduct';
  ELSIF NEW.status = 'cancelled' AND EXISTS (
    SELECT 1 FROM admin_order_stock.deductions AS d
    WHERE d.order_id = OLD.id AND d.restored_at IS NULL
  ) THEN
    direction := 'restore';
  ELSE
    RETURN NEW;
  END IF;

  IF NEW.store_id IS DISTINCT FROM OLD.store_id THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'لا يمكن نقل الطلب بين المتاجر أثناء تعديل المخزون.';
  END IF;
  IF coalesce(auth.jwt()->>'role' = 'service_role', false)
    OR (actor IS NOT NULL AND (
      public.is_admin()
      OR EXISTS (SELECT 1 FROM public.stores AS s WHERE s.id = OLD.store_id AND s.merchant_id = actor)
      OR actor = OLD.captain_id
      OR EXISTS (
        SELECT 1 FROM public.delivery_companies AS c WHERE c.id = OLD.delivery_company_id AND c.admin_id = actor
      )
      OR (direction = 'restore' AND actor = OLD.client_id AND OLD.status IN ('pending', 'confirmed'))
    ))
  THEN
    PERFORM admin_order_stock.adjust(NEW.id, direction);
    RETURN NEW;
  END IF;

  RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'لا تملك صلاحية تعديل مخزون هذا الطلب.';
END;
$$;

$definition$;
  END IF;
END;
$migration$;

COMMIT;
