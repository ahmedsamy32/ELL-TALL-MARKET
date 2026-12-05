BEGIN;

CREATE SCHEMA IF NOT EXISTS merchant_fbs;
REVOKE ALL ON SCHEMA merchant_fbs FROM PUBLIC;
GRANT USAGE ON SCHEMA merchant_fbs TO authenticated;

CREATE OR REPLACE FUNCTION merchant_fbs.is_supplier()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT NOT COALESCE((SELECT public.is_admin()), false)
    AND (
      EXISTS (
        SELECT 1 FROM public.profiles AS profile
        WHERE profile.id = (SELECT auth.uid()) AND profile.role = 'merchant'
      )
      OR EXISTS (
        SELECT 1 FROM public.stores AS store
        WHERE store.merchant_id = (SELECT auth.uid())
      )
    );
$$;

REVOKE ALL ON FUNCTION merchant_fbs.is_supplier() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION merchant_fbs.is_supplier() TO authenticated;

-- Permissive policies combine with OR. Remove the legacy unrestricted writes.
DROP POLICY IF EXISTS "Allow insert on products" ON public.products;
DROP POLICY IF EXISTS "Allow update on products" ON public.products;
DROP POLICY IF EXISTS "Admins can manage all products" ON public.products;
CREATE POLICY "Admins can manage all products" ON public.products
  FOR ALL TO authenticated
  USING ((SELECT public.is_admin()))
  WITH CHECK ((SELECT public.is_admin()));

DROP POLICY IF EXISTS products_select_policy ON public.products;
CREATE POLICY products_select_policy ON public.products
  FOR SELECT TO anon, authenticated
  USING (
    (is_active IS TRUE AND review_status = 'approved')
    OR store_id IN (
      SELECT store.id FROM public.stores AS store
      WHERE store.merchant_id = (SELECT auth.uid())
    )
  );

DROP POLICY IF EXISTS fbs_supplier_product_scope ON public.products;
CREATE POLICY fbs_supplier_product_scope ON public.products
  AS RESTRICTIVE FOR SELECT TO authenticated
  USING (
    NOT (SELECT merchant_fbs.is_supplier())
    OR store_id IN (
      SELECT store.id FROM public.stores AS store
      WHERE store.merchant_id = (SELECT auth.uid())
    )
  );

-- Run before the warehouse-code allocation trigger so supplier input cannot set a code.
DROP TRIGGER IF EXISTS guard_catalog_product_moderation ON public.products;
CREATE OR REPLACE FUNCTION catalog_admin.guard_product_moderation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
BEGIN
  IF current_user NOT IN ('anon', 'authenticated') OR public.is_admin() IS TRUE THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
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

DROP TRIGGER IF EXISTS a_fbs_merchant_product_guard ON public.products;
CREATE TRIGGER a_fbs_merchant_product_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.products
  FOR EACH ROW EXECUTE FUNCTION catalog_admin.guard_product_moderation();

DROP POLICY IF EXISTS fbs_supplier_orders_scope ON public.orders;
CREATE POLICY fbs_supplier_orders_scope ON public.orders
  AS RESTRICTIVE FOR SELECT TO authenticated
  USING (
    NOT (SELECT merchant_fbs.is_supplier())
    OR store_id IN (
      SELECT store.id FROM public.stores AS store
      WHERE store.merchant_id = (SELECT auth.uid())
    )
  );

DROP POLICY IF EXISTS fbs_supplier_order_updates ON public.orders;
CREATE POLICY fbs_supplier_order_updates ON public.orders
  AS RESTRICTIVE FOR UPDATE TO authenticated
  USING (NOT (SELECT merchant_fbs.is_supplier()))
  WITH CHECK (NOT (SELECT merchant_fbs.is_supplier()));

-- order_items has no store_id column. The parent order supplies the store
-- for manual lines. Product lines must also come from that same store.
DROP POLICY IF EXISTS fbs_supplier_order_item_scope ON public.order_items;
CREATE POLICY fbs_supplier_order_item_scope ON public.order_items
  AS RESTRICTIVE FOR SELECT TO authenticated
  USING (
    NOT (SELECT merchant_fbs.is_supplier())
    OR EXISTS (
      SELECT 1
      FROM public.orders AS customer_order
      JOIN public.stores AS store ON store.id = customer_order.store_id
      WHERE customer_order.id = order_items.order_id
        AND store.merchant_id = (SELECT auth.uid())
        AND (
          order_items.product_id IS NULL
          OR EXISTS (
            SELECT 1 FROM public.products AS product
            WHERE product.id = order_items.product_id AND product.store_id = store.id
          )
        )
    )
  );

DROP POLICY IF EXISTS fbs_supplier_order_item_inserts ON public.order_items;
CREATE POLICY fbs_supplier_order_item_inserts ON public.order_items
  AS RESTRICTIVE FOR INSERT TO authenticated
  WITH CHECK (NOT (SELECT merchant_fbs.is_supplier()));

DROP POLICY IF EXISTS fbs_supplier_order_item_updates ON public.order_items;
CREATE POLICY fbs_supplier_order_item_updates ON public.order_items
  AS RESTRICTIVE FOR UPDATE TO authenticated
  USING (NOT (SELECT merchant_fbs.is_supplier()))
  WITH CHECK (NOT (SELECT merchant_fbs.is_supplier()));

DROP POLICY IF EXISTS fbs_supplier_order_item_deletes ON public.order_items;
CREATE POLICY fbs_supplier_order_item_deletes ON public.order_items
  AS RESTRICTIVE FOR DELETE TO authenticated
  USING (NOT (SELECT merchant_fbs.is_supplier()));

DROP POLICY IF EXISTS fbs_supplier_wallet_transaction_scope ON public.store_wallet_transactions;
CREATE POLICY fbs_supplier_wallet_transaction_scope ON public.store_wallet_transactions
  AS RESTRICTIVE FOR SELECT TO authenticated
  USING (
    NOT (SELECT merchant_fbs.is_supplier())
    OR store_id IN (
      SELECT store.id FROM public.stores AS store
      WHERE store.merchant_id = (SELECT auth.uid())
    )
  );

CREATE INDEX IF NOT EXISTS fbs_order_items_order_id_idx ON public.order_items (order_id);
CREATE INDEX IF NOT EXISTS fbs_orders_store_created_idx ON public.orders (store_id, created_at DESC, id DESC);

CREATE OR REPLACE FUNCTION public.merchant_fbs_summary(p_store_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  summary jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.stores AS store
    WHERE store.id = p_store_id AND store.merchant_id = (SELECT auth.uid())
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'هذا المتجر غير مرتبط بحساب التاجر الحالي.';
  END IF;

  WITH delivered_store_orders AS (
    SELECT customer_order.id, COALESCE(customer_order.discount_amount, 0) AS discount_amount
    FROM public.orders AS customer_order
    WHERE customer_order.store_id = p_store_id AND customer_order.status = 'delivered'
  ), own_order_sales AS (
    SELECT store_order.id, SUM(item.total_price) AS subtotal, store_order.discount_amount
    FROM delivered_store_orders AS store_order
    JOIN public.order_items AS item ON item.order_id = store_order.id
    LEFT JOIN public.products AS product
      ON product.id = item.product_id AND product.store_id = p_store_id
    WHERE item.product_id IS NULL OR product.id IS NOT NULL
    GROUP BY store_order.id, store_order.discount_amount
  ), sales AS (
    SELECT
      COALESCE(SUM(subtotal), 0) AS gross,
      COALESCE(SUM(LEAST(subtotal, GREATEST(0, discount_amount))), 0) AS discounts
    FROM own_order_sales
  ), commissions AS (
    SELECT COALESCE(SUM(ledger.amount), 0) AS total
    FROM public.store_wallet_transactions AS ledger
    JOIN own_order_sales AS sale ON sale.id = ledger.order_id
    WHERE ledger.store_id = p_store_id AND ledger.type = 'commission'
  ), inventory AS (
    SELECT
      COUNT(*) FILTER (WHERE COALESCE(stock_quantity, 0) > 0) AS stocked_items,
      COUNT(*) FILTER (WHERE COALESCE(stock_quantity, 0) <= 5) AS low_stock_items
    FROM public.products
    WHERE store_id = p_store_id AND is_active IS TRUE AND review_status = 'approved'
  )
  SELECT jsonb_build_object(
    'total_product_sales', sales.gross,
    'net_payout', sales.gross - sales.discounts - commissions.total,
    'warehouse_items', inventory.stocked_items,
    'low_stock_items', inventory.low_stock_items
  )
  INTO summary
  FROM sales CROSS JOIN commissions CROSS JOIN inventory;

  RETURN summary;
END;
$$;

REVOKE ALL ON FUNCTION public.merchant_fbs_summary(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.merchant_fbs_summary(uuid) TO authenticated;

COMMIT;
