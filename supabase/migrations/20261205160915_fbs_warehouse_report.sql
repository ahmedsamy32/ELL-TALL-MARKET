BEGIN;

-- Associate supply snapshots with the product's FBS store, including items
-- whose parent order contains lines from more than one store.
CREATE OR REPLACE FUNCTION restaurant_ops.record_order_lines()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.merchant_order_item_supply_costs (order_item_id, store_id, unit_cost)
  SELECT item.id, product.store_id, product.cost_price
  FROM inserted_lines AS item
  JOIN public.products AS product ON product.id = item.product_id
  JOIN public.stores AS store ON store.id = product.store_id AND store.fulfillment_type = 'fbs'
  WHERE product.cost_price >= 0
  ON CONFLICT (order_item_id) DO NOTHING;

  -- Kitchen screens react only after the order's items have been inserted.
  UPDATE public.orders AS customer_order
  SET updated_at = now()
  FROM public.stores AS store
  WHERE store.id = customer_order.store_id AND store.fulfillment_type = 'restaurant'
    AND customer_order.id IN (SELECT order_id FROM inserted_lines);
  RETURN NULL;
END;
$$;

ALTER TABLE public.fbs_pos_sale_items
  ADD COLUMN IF NOT EXISTS unit_cost numeric(10, 2) CHECK (unit_cost >= 0);

-- Existing receipts predate the supply snapshot and retain a NULL unit_cost.
-- Updates to receipt status preserve the original cost and seller snapshot.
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
    quantity, unit_price, total_price, invoice_number, status, created_at, unit_cost
  )
  SELECT NEW.id, item.line_number, item.store_id, item.product_id, item.product_name, item.image_url,
         item.quantity, item.unit_price, item.total_price, NEW.invoice_number, NEW.status, NEW.created_at,
         CASE WHEN product.cost_price >= 0 THEN product.cost_price END
  FROM warehouse_pos.project_fbs_sale_items(NEW.items) AS item
  JOIN public.products AS product ON product.id = item.product_id;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.merchant_fbs_warehouse_report(p_store_id uuid, p_period text)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = ''
AS $$
DECLARE
  cairo_now timestamp := now() AT TIME ZONE 'Africa/Cairo';
  cairo_period_start timestamp;
  period_start timestamptz;
  period_end timestamptz;
  report jsonb;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.stores AS store
    WHERE store.id = p_store_id
      AND store.merchant_id = (SELECT auth.uid())
      AND store.fulfillment_type = 'fbs'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'هذه التقارير لصاحب متجر المخزن فقط.';
  END IF;

  CASE p_period
    WHEN 'day' THEN
      cairo_period_start := date_trunc('day', cairo_now);
      period_end := (cairo_period_start + interval '1 day') AT TIME ZONE 'Africa/Cairo';
    WHEN 'week' THEN
      cairo_period_start := date_trunc('week', cairo_now);
      period_end := (cairo_period_start + interval '1 week') AT TIME ZONE 'Africa/Cairo';
    WHEN 'month' THEN
      cairo_period_start := date_trunc('month', cairo_now);
      period_end := (cairo_period_start + interval '1 month') AT TIME ZONE 'Africa/Cairo';
    WHEN 'all' THEN NULL;
    ELSE RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'الفترة المحددة للتقرير غير صالحة.';
  END CASE;
  period_start := cairo_period_start AT TIME ZONE 'Africa/Cairo';

  WITH warehouse_products AS (
    SELECT product.id, product.name,
           coalesce(nullif(btrim(product.image_url), ''), product.image_urls[1]) AS image_url,
           product.price, CASE WHEN product.cost_price >= 0 THEN product.cost_price END AS unit_cost,
           greatest(coalesce(product.stock_quantity, 0), 0) AS stock_quantity,
           product.is_active
    FROM public.products AS product
    WHERE product.store_id = p_store_id
  ), sales_lines AS (
    SELECT product.id AS product_id, customer_order.id AS transaction_id, 'app' AS source,
           item.quantity::bigint AS quantity, item.product_price * item.quantity AS revenue,
           coalesce(supply.unit_cost, product.unit_cost) AS unit_cost
    FROM warehouse_products AS product
    JOIN public.order_items AS item ON item.product_id = product.id
    JOIN public.orders AS customer_order ON customer_order.id = item.order_id
    LEFT JOIN public.merchant_order_item_supply_costs AS supply
      ON supply.order_item_id = item.id AND supply.store_id = p_store_id
    WHERE coalesce(lower(customer_order.status::text), '') NOT IN ('cancelled', 'canceled', 'rejected')
      AND (period_start IS NULL OR (
        coalesce(customer_order.created_at, item.created_at) >= period_start
        AND coalesce(customer_order.created_at, item.created_at) < period_end
      ))

    UNION ALL

    SELECT product.id, sale.sale_id, 'pos', sale.quantity, sale.unit_price * sale.quantity,
           coalesce(sale.unit_cost, product.unit_cost)
    FROM public.fbs_pos_sale_items AS sale
    JOIN warehouse_products AS product ON product.id = sale.product_id
    WHERE sale.store_id = p_store_id AND sale.status = 'completed'
      AND (period_start IS NULL OR (sale.created_at >= period_start AND sale.created_at < period_end))
  ), sales_summary AS (
    SELECT coalesce(sum(revenue), 0) AS sales_revenue,
           coalesce(sum(unit_cost * quantity), 0) AS supply_dues,
           coalesce(sum(quantity), 0) AS sold_units,
           count(DISTINCT (source, transaction_id)) AS transaction_count,
           coalesce(sum(quantity) FILTER (WHERE unit_cost IS NULL), 0) AS unpriced_sold_units
    FROM sales_lines
  ), inventory_summary AS (
    SELECT coalesce(sum(stock_quantity), 0) AS warehouse_units,
           count(*) FILTER (WHERE is_active IS TRUE) AS active_sku_count,
           count(*) FILTER (WHERE stock_quantity > 5) AS available_sku_count,
           count(*) FILTER (WHERE stock_quantity BETWEEN 1 AND 5) AS low_stock_sku_count,
           count(*) FILTER (WHERE stock_quantity = 0) AS out_of_stock_sku_count,
           coalesce(sum(stock_quantity * unit_cost), 0) AS inventory_supply_value,
           coalesce(sum(stock_quantity * price), 0) AS inventory_retail_value,
           coalesce(sum(stock_quantity) FILTER (WHERE unit_cost IS NULL), 0) AS unpriced_warehouse_units
    FROM warehouse_products
  ), top_products AS (
    SELECT product.id AS product_id, product.name, product.image_url,
           sum(line.quantity) AS sold_units, sum(line.revenue) AS revenue
    FROM sales_lines AS line
    JOIN warehouse_products AS product ON product.id = line.product_id
    GROUP BY product.id, product.name, product.image_url
    ORDER BY sold_units DESC, revenue DESC, product_id
    LIMIT 10
  )
  SELECT to_jsonb(sales_summary) || to_jsonb(inventory_summary) || jsonb_build_object(
    'top_products', coalesce((
      SELECT jsonb_agg(to_jsonb(top_product)
               ORDER BY top_product.sold_units DESC, top_product.revenue DESC, top_product.product_id)
      FROM top_products AS top_product
    ), '[]'::jsonb)
  )
  INTO report
  FROM sales_summary CROSS JOIN inventory_summary;

  RETURN report;
END;
$$;

REVOKE ALL ON FUNCTION public.merchant_fbs_warehouse_report(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.merchant_fbs_warehouse_report(uuid, text) TO authenticated;

COMMIT;
