BEGIN;

GRANT SELECT ON TABLE public.orders, public.order_items TO authenticated;

-- Check the item's store rather than the parent order's store. Keep this
-- boolean lookup in the private schema so order_items policies may still
-- consult orders without recursively applying the order_items policies.
CREATE OR REPLACE FUNCTION merchant_fbs.owns_order_via_product(p_order_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.order_items AS item
    JOIN public.products AS product ON product.id = item.product_id
    JOIN public.stores AS store ON store.id = product.store_id
    WHERE item.order_id = p_order_id
      AND store.merchant_id = (SELECT auth.uid())
      AND store.fulfillment_type = 'fbs'
  );
$$;

REVOKE ALL ON FUNCTION merchant_fbs.owns_order_via_product(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION merchant_fbs.owns_order_via_product(uuid) TO authenticated;

CREATE POLICY fbs_suppliers_read_orders_with_own_products ON public.orders
  FOR SELECT TO authenticated
  USING (merchant_fbs.owns_order_via_product(id));

DROP POLICY IF EXISTS fbs_supplier_orders_scope ON public.orders;
CREATE POLICY fbs_supplier_orders_scope ON public.orders
  AS RESTRICTIVE FOR SELECT TO authenticated
  USING (
    NOT (SELECT merchant_fbs.is_supplier())
    OR store_id IN (
      SELECT store.id FROM public.stores AS store
      WHERE store.merchant_id = (SELECT auth.uid())
        AND store.fulfillment_type = 'restaurant'
    )
    OR merchant_fbs.owns_order_via_product(id)
  );

CREATE OR REPLACE FUNCTION merchant_fbs.owned_product_ids()
RETURNS SETOF uuid
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT product.id
  FROM public.products AS product
  JOIN public.stores AS store ON store.id = product.store_id
  WHERE store.merchant_id = (SELECT auth.uid())
    AND store.fulfillment_type = 'fbs';
$$;

REVOKE ALL ON FUNCTION merchant_fbs.owned_product_ids() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION merchant_fbs.owned_product_ids() TO authenticated;

CREATE POLICY fbs_suppliers_read_own_product_lines ON public.order_items
  FOR SELECT TO authenticated
  USING (product_id IN (SELECT merchant_fbs.owned_product_ids()));

DROP POLICY IF EXISTS fbs_supplier_order_item_scope ON public.order_items;
CREATE POLICY fbs_supplier_order_item_scope ON public.order_items
  AS RESTRICTIVE FOR SELECT TO authenticated
  USING (
    NOT (SELECT merchant_fbs.is_supplier())
    OR product_id IN (SELECT merchant_fbs.owned_product_ids())
    OR EXISTS (
      SELECT 1
      FROM public.orders AS customer_order
      JOIN public.stores AS store ON store.id = customer_order.store_id
      WHERE customer_order.id = order_items.order_id
        AND store.merchant_id = (SELECT auth.uid())
        AND store.fulfillment_type = 'restaurant'
        AND (
          order_items.product_id IS NULL
          OR EXISTS (
            SELECT 1 FROM public.products AS product
            WHERE product.id = order_items.product_id AND product.store_id = store.id
          )
        )
    )
  );

CREATE INDEX IF NOT EXISTS fbs_order_items_product_order_idx
  ON public.order_items (product_id, order_id);

-- The cashier receipt stores every merchant's lines together in a JSON array.
-- Preserve the admin policy on pos_sales and publish only projected item fields.
CREATE TABLE public.fbs_pos_sale_items (
  sale_id uuid NOT NULL,
  line_number bigint NOT NULL,
  id text GENERATED ALWAYS AS (sale_id::text || ':' || line_number::text) STORED,
  store_id uuid NOT NULL,
  product_id uuid NOT NULL,
  product_name text NOT NULL,
  image_url text,
  quantity bigint NOT NULL CHECK (quantity > 0),
  unit_price numeric NOT NULL CHECK (unit_price >= 0),
  total_price numeric NOT NULL CHECK (total_price >= 0),
  invoice_number text NOT NULL,
  status text NOT NULL,
  created_at timestamptz NOT NULL,
  PRIMARY KEY (sale_id, line_number)
);

CREATE INDEX fbs_pos_sale_items_store_date_idx
  ON public.fbs_pos_sale_items (store_id, created_at DESC, id DESC);

ALTER TABLE public.fbs_pos_sale_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.fbs_pos_sale_items FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.fbs_pos_sale_items TO authenticated;

CREATE POLICY fbs_suppliers_read_own_pos_lines ON public.fbs_pos_sale_items
  FOR SELECT TO authenticated
  USING (
    store_id IN (
      SELECT store.id FROM public.stores AS store
      WHERE store.merchant_id = (SELECT auth.uid())
        AND store.fulfillment_type = 'fbs'
    )
    AND EXISTS (
      SELECT 1 FROM public.products AS product
      WHERE product.id = fbs_pos_sale_items.product_id
        AND product.store_id = fbs_pos_sale_items.store_id
    )
  );

CREATE SCHEMA IF NOT EXISTS warehouse_pos;
REVOKE ALL ON SCHEMA warehouse_pos FROM PUBLIC;

CREATE OR REPLACE FUNCTION warehouse_pos.project_fbs_sale_items(p_items jsonb)
RETURNS TABLE (
  line_number bigint,
  store_id uuid,
  product_id uuid,
  product_name text,
  image_url text,
  quantity bigint,
  unit_price numeric,
  total_price numeric
)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT line.position, product.store_id, product.id,
         coalesce(nullif(line.item->>'name', ''), product.name), product.image_url,
         amount.quantity, amount.unit_price,
         coalesce(amount.total_price, round(amount.quantity * amount.unit_price, 2))
  FROM jsonb_array_elements(
    CASE WHEN jsonb_typeof(p_items) = 'array' THEN p_items ELSE '[]'::jsonb END
  ) WITH ORDINALITY AS line(item, position)
  JOIN public.products AS product ON product.id = CASE
    WHEN line.item->>'product_id' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    THEN (line.item->>'product_id')::uuid
  END
  JOIN public.stores AS store ON store.id = product.store_id AND store.fulfillment_type = 'fbs'
  CROSS JOIN LATERAL (
    SELECT CASE WHEN line.item->>'quantity' ~ '^[1-9][0-9]{0,9}$'
             THEN (line.item->>'quantity')::bigint END AS quantity,
           CASE WHEN line.item->>'price' ~ '^[0-9]+([.][0-9]+)?$'
             THEN (line.item->>'price')::numeric END AS unit_price,
           CASE WHEN line.item->>'line_total' ~ '^[0-9]+([.][0-9]+)?$'
             THEN (line.item->>'line_total')::numeric END AS total_price
  ) AS amount
  WHERE amount.quantity IS NOT NULL AND amount.unit_price IS NOT NULL;
$$;

REVOKE ALL ON FUNCTION warehouse_pos.project_fbs_sale_items(jsonb) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION warehouse_pos.sync_fbs_pos_sale_items()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.items IS NOT DISTINCT FROM OLD.items THEN
    UPDATE public.fbs_pos_sale_items
    SET invoice_number = NEW.invoice_number,
        status = NEW.status,
        created_at = NEW.created_at
    WHERE sale_id = NEW.id;
    RETURN NEW;
  END IF;

  DELETE FROM public.fbs_pos_sale_items WHERE sale_id = NEW.id;
  INSERT INTO public.fbs_pos_sale_items (
    sale_id, line_number, store_id, product_id, product_name, image_url,
    quantity, unit_price, total_price, invoice_number, status, created_at
  )
  SELECT NEW.id, item.line_number, item.store_id, item.product_id, item.product_name, item.image_url,
         item.quantity, item.unit_price, item.total_price, NEW.invoice_number, NEW.status, NEW.created_at
  FROM warehouse_pos.project_fbs_sale_items(NEW.items) AS item;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION warehouse_pos.sync_fbs_pos_sale_items() FROM PUBLIC, anon, authenticated;

DO $$
BEGIN
  IF to_regclass('public.pos_sales') IS NOT NULL THEN
    ALTER TABLE public.fbs_pos_sale_items
      ADD CONSTRAINT fbs_pos_sale_items_sale_fkey FOREIGN KEY (sale_id)
      REFERENCES public.pos_sales (id) ON DELETE CASCADE;

    CREATE TRIGGER sync_fbs_pos_sale_items
      AFTER INSERT OR UPDATE OF items, invoice_number, status, created_at ON public.pos_sales
      FOR EACH ROW EXECUTE FUNCTION warehouse_pos.sync_fbs_pos_sale_items();

    INSERT INTO public.fbs_pos_sale_items (
      sale_id, line_number, store_id, product_id, product_name, image_url,
      quantity, unit_price, total_price, invoice_number, status, created_at
    )
    SELECT sale.id, item.line_number, item.store_id, item.product_id, item.product_name, item.image_url,
           item.quantity, item.unit_price, item.total_price, sale.invoice_number, sale.status, sale.created_at
    FROM public.pos_sales AS sale
    CROSS JOIN LATERAL warehouse_pos.project_fbs_sale_items(sale.items) AS item;
  END IF;
END;
$$;

COMMIT;
