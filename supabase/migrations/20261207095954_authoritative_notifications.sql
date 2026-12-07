begin;

create schema if not exists notification_events;
revoke all on schema notification_events from public, anon, authenticated;

alter table public.notifications add column if not exists event_key text;
create unique index if not exists notifications_recipient_event_uidx
  on public.notifications (user_id, event_key) where event_key is not null;

-- Inbox deletion must not cause a previously sent event to be sent again.
create table if not exists notification_events.emitted_events (
  user_id uuid not null references public.profiles(id) on delete cascade,
  event_key text not null,
  created_at timestamptz not null default now(),
  primary key (user_id, event_key)
);

drop policy if exists "Users can view their notifications" on public.notifications;
drop policy if exists "Users can update their notifications" on public.notifications;
drop policy if exists "Users can delete their notifications" on public.notifications;
drop policy if exists "Authenticated users can create notifications" on public.notifications;
revoke insert, update on public.notifications from public, anon, authenticated;
grant insert on public.notifications to authenticated;
grant update (is_read) on public.notifications to authenticated;

create policy "Read received notifications" on public.notifications for select to authenticated
using (
  user_id = (select auth.uid())
  or (user_id is null and exists (
    select 1 from public.stores as store
    where store.id = notifications.store_id and store.merchant_id = (select auth.uid())
  ))
);

create policy "Mark received notifications read" on public.notifications for update to authenticated
using (
  user_id = (select auth.uid())
  or (user_id is null and exists (
    select 1 from public.stores as store
    where store.id = notifications.store_id and store.merchant_id = (select auth.uid())
  ))
);

create policy "Delete received notifications" on public.notifications for delete to authenticated
using (
  user_id = (select auth.uid())
  or (user_id is null and exists (
    select 1 from public.stores as store
    where store.id = notifications.store_id and store.merchant_id = (select auth.uid())
  ))
);

-- Keep existing manual administrative notices and personal reminders. System event keys
-- are reserved for the internal emitters.
create policy "Insert manual or personal notifications" on public.notifications for insert to authenticated
with check (
  event_key is null
  and (
    (select public.is_admin())
    or (user_id = (select auth.uid()) and store_id is null and target_role = (
      select profile.role from public.profiles as profile where profile.id = (select auth.uid())
    ))
  )
);

-- Merchant tokens belong to the merchant's signed-in profile, even when scoped to a store.
drop policy if exists "Users can manage their own tokens" on public.device_tokens;
create policy "Manage own notification device tokens" on public.device_tokens for all to authenticated
using (client_id = (select auth.uid()))
with check (
  client_id = (select auth.uid())
  and role = (select profile.role from public.profiles as profile
    where profile.id = (select auth.uid()) and profile.is_active is distinct from false)
  and (
    store_id is null or (
      role = 'merchant' and exists (
        select 1 from public.stores as store
        where store.id = device_tokens.store_id and store.merchant_id = (select auth.uid())
      )
    )
  )
);

create or replace function notification_events.emit(
  recipient uuid, recipient_role text, logical_key text, event_name text,
  category text, message_title text, message_body text, route text,
  details jsonb default '{}'::jsonb, related_store uuid default null
) returns void language plpgsql security definer set search_path = ''
as $$
begin
  if recipient is null or not exists (
    select 1 from public.profiles as profile
    where profile.id = recipient and profile.role = recipient_role
      and profile.is_active is distinct from false
  ) then
    return;
  end if;

  insert into notification_events.emitted_events (user_id, event_key)
  values (recipient, logical_key) on conflict do nothing;
  if not found then return; end if;

  insert into public.notifications (
    user_id, store_id, title, body, type, target_role, data, event_key
  ) values (
    recipient, related_store, message_title, message_body, category, recipient_role,
    coalesce(details, '{}'::jsonb) || jsonb_build_object(
      'event', event_name,
      'type', case event_name
        when 'order_status_changed' then 'order_status_change'
        when 'delivery_company_order_available' then 'available_order'
        when 'subscription_expiring' then 'expiry_warning'
        else event_name
      end,
      'target_role', recipient_role, 'user_id', recipient, 'action_url', route
    ),
    logical_key
  ) on conflict (user_id, event_key) where event_key is not null do nothing;
end;
$$;

create or replace function notification_events.emit_admin(
  logical_key text, event_name text, category text, message_title text,
  message_body text, route text, details jsonb default '{}'::jsonb
) returns void language sql security definer set search_path = ''
as $$
  select notification_events.emit(
    profile.id, 'admin', logical_key, event_name, category, message_title,
    message_body, route, details
  )
  from public.profiles as profile
  where profile.role = 'admin' and profile.is_active is distinct from false;
$$;

create or replace function notification_events.money(amount numeric)
returns text language sql immutable set search_path = ''
as $$
  select to_char(coalesce(amount, 0), 'FM999999999999999990.00') || ' ج.م';
$$;

create or replace function notification_events.order_details(customer_order public.orders)
returns jsonb language sql stable set search_path = ''
as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'order_id', customer_order.id,
    'order_group_id', customer_order.order_group_id,
    'order_number', nullif(btrim(customer_order.order_number), ''),
    'store_id', customer_order.store_id,
    'delivery_company_id', customer_order.delivery_company_id,
    'status', customer_order.status::text,
    'total_amount', customer_order.total_amount
  ));
$$;

create or replace function notification_events.order_label(customer_order public.orders)
returns text language sql immutable set search_path = ''
as $$
  select case when nullif(btrim(customer_order.order_number), '') is not null
    then 'الطلب رقم ' || btrim(customer_order.order_number) else 'الطلب' end;
$$;

create or replace function notification_events.on_order_created()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  origin_store public.stores;
  details jsonb := notification_events.order_details(NEW);
  label text := notification_events.order_label(NEW);
begin
  select * into origin_store from public.stores where id = NEW.store_id;
  details := details || jsonb_build_object('store_name', origin_store.name);

  perform notification_events.emit(
    NEW.client_id, 'client', 'order:receipt:' || coalesce(NEW.order_group_id, NEW.id)::text,
    'order_created', 'order', 'تم استلام طلبك',
    format('تم استلام %s. يمكنك متابعة حالة طلباتك من صفحة طلباتي.', label),
    '/order-history', details
  );
  perform notification_events.emit_admin(
    'order:new:' || NEW.id::text, 'order_created', 'order', 'طلب جديد',
    format('ورد %s من متجر «%s» بإجمالي %s.', label,
      coalesce(origin_store.name, 'المتجر'), notification_events.money(NEW.total_amount)),
    '/manage-orders', details
  );

  if origin_store.fulfillment_type = 'restaurant' then
    perform notification_events.emit(
      origin_store.merchant_id, 'merchant', 'order:new:' || NEW.id::text,
      'order_created', 'order', 'طلب جديد للمطعم',
      format('ورد %s لمطعم «%s» بإجمالي %s. راجع الطلب من طلبات المطبخ.', label,
        origin_store.name, notification_events.money(NEW.total_amount)),
      '/merchant/orders', details, origin_store.id
    );
  end if;

  return NEW;
end;
$$;

create or replace function notification_events.publish_order_status(
  customer_order public.orders, event_status text
) returns void language plpgsql security definer set search_path = ''
as $$
declare
  label text := notification_events.order_label(customer_order);
  details jsonb;
  delivery_admin uuid;
  owner_store record;
  order_stage text;
  message_title text;
  message_body text;
  reason text := nullif(btrim(customer_order.cancellation_reason), '');
begin
  -- Different writers use aliases for the same physical delivery stage.
  order_stage := case event_status
    when 'on_the_way' then 'in_transit'
    when 'out_for_delivery' then 'in_transit'
    when 'delivering' then 'in_transit'
    when 'shipped' then 'in_transit'
    when 'completed' then 'delivered'
    when 'rejected' then 'cancelled'
    else event_status
  end;
  details := notification_events.order_details(customer_order) ||
    jsonb_build_object('status', event_status, 'new_status', event_status);

  case order_stage
    when 'confirmed' then
      message_title := 'تم تأكيد طلبك';
      message_body := format('تم تأكيد %s.', label);
    when 'preparing' then
      message_title := 'جاري تحضير طلبك';
      message_body := format('بدأ تحضير %s.', label);
    when 'ready' then
      message_title := 'طلبك جاهز للاستلام';
      message_body := format('%s جاهز وينتظر الاستلام.', label);
    when 'assigned' then
      message_title := 'تم تعيين كابتن لطلبك';
      message_body := format('تم تعيين كابتن لتوصيل %s.', label);
    when 'picked_up' then
      message_title := 'الكابتن استلم طلبك';
      message_body := format('استلم الكابتن %s من المتجر.', label);
    when 'in_transit' then
      message_title := 'طلبك في الطريق';
      message_body := format('%s في طريقه إليك الآن.', label);
    when 'delivered' then
      message_title := 'تم توصيل طلبك';
      message_body := format('تم تسليم %s بنجاح.', label);
    when 'cancelled' then
      message_title := case when event_status = 'rejected' or reason = 'رفض المطعم الطلب'
        then 'تم رفض طلبك' else 'تم إلغاء طلبك' end;
      message_body := format('لن يستكمل %s.%s', label,
        case when reason is null then '' else ' السبب: ' || reason || '.' end);
    else
      return;
  end case;

  perform notification_events.emit(
    customer_order.client_id, 'client',
    'order:status:' || customer_order.id::text || ':' || order_stage,
    case when order_stage = 'cancelled' then 'order_cancelled' else 'order_status_changed' end,
    'order', message_title, message_body, '/order-tracking', details
  );

  if order_stage = 'cancelled' then
    perform notification_events.emit_admin(
      'order:cancelled:' || customer_order.id::text, 'order_cancelled', 'order', 'إلغاء أو رفض طلب',
      message_body, '/manage-orders', details
    );
    for owner_store in
      select distinct store.id, store.merchant_id
      from public.stores as store
      where store.id = customer_order.store_id or exists (
        select 1 from public.order_items as item
        join public.products as product on product.id = item.product_id
        where item.order_id = customer_order.id and product.store_id = store.id
      )
    loop
      perform notification_events.emit(
        owner_store.merchant_id, 'merchant',
        'order:cancelled:' || customer_order.id::text || ':' || owner_store.id::text,
        'order_cancelled', 'order', 'إلغاء أو رفض طلب', message_body, '/merchant/orders',
        details || jsonb_build_object('store_id', owner_store.id), owner_store.id
      );
    end loop;

    select company.admin_id into delivery_admin from public.delivery_companies as company
    where company.id = customer_order.delivery_company_id;
    perform notification_events.emit(
      delivery_admin, 'delivery_company_admin',
      'order:cancelled:' || customer_order.id::text, 'order_cancelled', 'order', 'إلغاء أو رفض طلب',
      message_body, '/delivery-company-dashboard', details
    );
  end if;
end;
$$;

create or replace function notification_events.on_order_updated()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  details jsonb := notification_events.order_details(NEW);
  label text := notification_events.order_label(NEW);
  origin_store public.stores;
  company record;
begin
  select * into origin_store from public.stores where id = NEW.store_id;
  if NEW.status is distinct from OLD.status then
    perform notification_events.publish_order_status(NEW, NEW.status::text);
  end if;

  if NEW.captain_id is distinct from OLD.captain_id and NEW.captain_id is not null then
    perform notification_events.publish_order_status(NEW, 'assigned');
    perform notification_events.emit(
      NEW.captain_id, 'captain', 'order:captain_assignment:' || NEW.id::text,
      'order_assigned', 'order', 'تم إسناد طلب إليك',
      case when NEW.status::text = 'ready'
        then format('تم إسناد %s إليك وهو جاهز للاستلام من «%s».', label, coalesce(origin_store.name, 'المتجر'))
        else format('تم إسناد %s إليك من «%s».', label, coalesce(origin_store.name, 'المتجر')) end,
      '/captain-orders', details
    );
  end if;

  if NEW.status::text = 'ready' and NEW.status is distinct from OLD.status
    and origin_store.fulfillment_type = 'restaurant' then
    if NEW.captain_id is not null and NEW.captain_id is not distinct from OLD.captain_id then
      perform notification_events.emit(
        NEW.captain_id, 'captain', 'order:captain_ready:' || NEW.id::text,
        'order_ready', 'order', 'طلب جاهز للاستلام',
        format('%s جاهز للاستلام من مطعم «%s».', label, origin_store.name),
        '/captain-orders', details
      );
    elsif NEW.captain_id is null and NEW.delivery_company_id is not null
      and NEW.delivery_company_id is not distinct from OLD.delivery_company_id then
      select company_row.admin_id, company_row.company_name into company
      from public.delivery_companies as company_row where company_row.id = NEW.delivery_company_id;
      perform notification_events.emit(
        company.admin_id, 'delivery_company_admin', 'order:company_ready:' || NEW.id::text,
        'delivery_company_order_available', 'order', 'طلب جاهز للاستلام',
        format('%s جاهز للاستلام من مطعم «%s». يمكنك الآن تعيين كابتن.', label, origin_store.name),
        '/delivery-company-dashboard', details
      );
    end if;
  end if;

  if NEW.delivery_company_id is distinct from OLD.delivery_company_id
    and NEW.delivery_company_id is not null then
    select company_row.admin_id, company_row.company_name into company
    from public.delivery_companies as company_row where company_row.id = NEW.delivery_company_id;
    perform notification_events.emit(
      company.admin_id, 'delivery_company_admin',
      'order:company_assignment:' || NEW.id::text || ':' || NEW.delivery_company_id::text,
      'delivery_company_order_assigned', 'order', 'تم إسناد طلب لشركتك',
      format('تم إسناد %s إلى شركة «%s».%s', label, company.company_name,
        case when NEW.status::text = 'ready' then ' الطلب جاهز للاستلام.' else '' end),
      '/delivery-company-dashboard', details
    );
  end if;
  return NEW;
end;
$$;

drop trigger if exists notification_event_order_created on public.orders;
create trigger notification_event_order_created after insert on public.orders
for each row execute function notification_events.on_order_created();

drop trigger if exists notification_event_order_updated on public.orders;
create trigger notification_event_order_updated
after update of status, captain_id, delivery_company_id on public.orders
for each row
when ((OLD.status, OLD.captain_id, OLD.delivery_company_id) is distinct from
      (NEW.status, NEW.captain_id, NEW.delivery_company_id))
execute function notification_events.on_order_updated();

-- Legacy delivery RPCs update the deliveries table as well as (or before) orders.
-- Matching lifecycle keys prevent either writer from emitting a second copy.
create or replace function notification_events.on_delivery_updated()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  customer_order public.orders;
  delivery_stage text := NEW.status::text;
begin
  if delivery_stage not in ('assigned', 'picked_up', 'in_transit', 'out_for_delivery', 'delivered', 'cancelled') then
    return NEW;
  end if;
  select * into customer_order from public.orders where id = NEW.order_id;
  if found then
    perform notification_events.publish_order_status(customer_order, delivery_stage);
  end if;
  return NEW;
end;
$$;

drop trigger if exists notification_event_delivery_updated on public.deliveries;
create trigger notification_event_delivery_updated after update of status on public.deliveries
for each row when (OLD.status is distinct from NEW.status)
execute function notification_events.on_delivery_updated();

create or replace function notification_events.on_fbs_order_items()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  sold record;
begin
  for sold in
    select customer_order.id as order_id, customer_order.order_number,
      item.product_id, coalesce(nullif(max(item.product_name), ''), max(product.name)) as product_name,
      store.id as store_id, store.merchant_id, sum(item.quantity) as quantity
    from inserted_order_items as item
    join public.orders as customer_order on customer_order.id = item.order_id
    join public.products as product on product.id = item.product_id
    join public.stores as store on store.id = product.store_id
    where store.fulfillment_type = 'fbs' and customer_order.status::text not in ('cancelled', 'rejected')
    group by customer_order.id, customer_order.order_number, item.product_id, store.id, store.merchant_id
  loop
    perform notification_events.emit(
      sold.merchant_id, 'merchant',
      'warehouse:app_sale:' || sold.order_id::text || ':' || sold.product_id::text,
      'fbs_product_sold', 'order', 'طلب شراء لصنف من المستودع',
      format('ورد طلب شراء لعدد %s من «%s»%s.', sold.quantity, sold.product_name,
        case when nullif(sold.order_number, '') is not null then ' في الطلب رقم ' || sold.order_number else '' end),
      '/merchant/orders',
      jsonb_build_object('channel', 'app', 'order_id', sold.order_id,
        'order_number', sold.order_number, 'store_id', sold.store_id,
        'product_id', sold.product_id, 'product_name', sold.product_name, 'quantity', sold.quantity),
      sold.store_id
    );
  end loop;
  return null;
end;
$$;

-- The app inserts all lines for each child order in one HTTP transaction. The
-- cart RPC uses the same table, so both paths send one notice per product.
drop trigger if exists notification_event_fbs_order_items on public.order_items;
create trigger notification_event_fbs_order_items after insert on public.order_items
referencing new table as inserted_order_items
for each statement execute function notification_events.on_fbs_order_items();

create or replace function notification_events.on_fbs_pos_sale()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  sold record;
begin
  if NEW.status is distinct from 'completed' or jsonb_typeof(NEW.items) is distinct from 'array' then
    return NEW;
  end if;

  for sold in
    select store.id as store_id, store.merchant_id, product.id as product_id,
      coalesce(nullif(max(item->>'name'), ''), max(product.name)) as product_name,
      sum(case when item->>'quantity' ~ '^[0-9]{1,10}$'
        then (item->>'quantity')::numeric else 0 end) as quantity
    from jsonb_array_elements(NEW.items) as sale_item(item)
    join public.products as product on product.id = case
      when item->>'product_id' ~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
      then (item->>'product_id')::uuid end
    join public.stores as store on store.id = product.store_id
    where store.fulfillment_type = 'fbs'
    group by store.id, store.merchant_id, product.id
  loop
    if sold.quantity > 0 then
      perform notification_events.emit(
        sold.merchant_id, 'merchant',
        'warehouse:pos_sale:' || NEW.id::text || ':' || sold.product_id::text,
        'fbs_product_sold', 'order', 'بيع صنف من المستودع عبر الكاشير',
        format('تم بيع عدد %s من «%s» في فاتورة رقم %s.', sold.quantity, sold.product_name, NEW.invoice_number),
        '/merchant/orders',
        jsonb_build_object('channel', 'pos', 'sale_id', NEW.id,
          'invoice_number', NEW.invoice_number, 'store_id', sold.store_id,
          'product_id', sold.product_id, 'product_name', sold.product_name,
          'quantity', sold.quantity), sold.store_id
      );
    end if;
  end loop;
  return NEW;
end;
$$;

drop trigger if exists notification_event_fbs_pos_sale on public.pos_sales;
create trigger notification_event_fbs_pos_sale after insert or update of status on public.pos_sales
for each row execute function notification_events.on_fbs_pos_sale();

create or replace function notification_events.on_wallet_topup()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  recipient uuid;
  recipient_role text;
  route text;
  scope text;
  scope_id uuid;
  entity_name text;
  current_balance numeric;
  details jsonb;
  description text;
begin
  if TG_OP = 'UPDATE' and NEW.status is not distinct from OLD.status then
    return NEW;
  end if;

  if TG_TABLE_NAME = 'store_wallet_topups' then
    scope := 'store';
    scope_id := NEW.store_id;
    recipient_role := 'merchant';
    route := '/merchant/wallet';
    select store.merchant_id, store.name, wallet.balance
      into recipient, entity_name, current_balance
    from public.stores as store
    left join public.store_wallets as wallet on wallet.store_id = store.id
    where store.id = scope_id;
  else
    scope := 'company';
    scope_id := NEW.company_id;
    recipient_role := 'delivery_company_admin';
    route := '/delivery-company-dashboard';
    select company.admin_id, company.company_name, wallet.balance
      into recipient, entity_name, current_balance
    from public.delivery_companies as company
    left join public.delivery_company_wallets as wallet on wallet.company_id = company.id
    where company.id = scope_id;
  end if;

  details := jsonb_strip_nulls(jsonb_build_object(
    'wallet_scope', scope, 'topup_id', NEW.id, 'amount', NEW.amount,
    'status', NEW.status,
    'store_id', case when scope = 'store' then scope_id end,
    'delivery_company_id', case when scope = 'company' then scope_id end
  ));

  if TG_OP = 'INSERT' and NEW.status = 'pending' then
    perform notification_events.emit_admin(
      'wallet:topup:' || scope || ':' || NEW.id::text || ':pending',
      'wallet_topup_submitted', 'system', 'طلب شحن محفظة جديد',
      format('أرسل «%s» طلب شحن عبر إنستاباي بمبلغ %s.',
        coalesce(entity_name, 'صاحب المحفظة'), notification_events.money(NEW.amount)),
      '/store-wallet-topups', details
    );
  elsif TG_OP = 'UPDATE' and OLD.status = 'pending' and NEW.status in ('approved', 'rejected') then
    if NEW.status = 'approved' then
      description := format('تم شحن المحفظة بمبلغ %s. الرصيد الحالي %s.',
        notification_events.money(NEW.amount), notification_events.money(current_balance));
      details := details || jsonb_build_object('balance', current_balance);
    else
      description := format('تم رفض طلب شحن المحفظة بمبلغ %s. %s',
        notification_events.money(NEW.amount),
        coalesce('السبب: ' || nullif(btrim(NEW.notes), ''), 'راجع تفاصيل الطلب أو تواصل مع الدعم.'));
      details := details || jsonb_build_object('reason', nullif(btrim(NEW.notes), ''));
    end if;

    perform notification_events.emit(
      recipient, recipient_role, 'wallet:topup:' || scope || ':' || NEW.id::text || ':' || NEW.status,
      case when NEW.status = 'approved' then 'wallet_topup_approved' else 'wallet_topup_rejected' end,
      'system', case when NEW.status = 'approved' then 'تم شحن المحفظة' else 'تم رفض طلب شحن المحفظة' end,
      description, route, details, case when scope = 'store' then scope_id end
    );
  end if;

  return NEW;
end;
$$;

drop trigger if exists notification_event_store_wallet_topup on public.store_wallet_topups;
create trigger notification_event_store_wallet_topup
after insert or update of status on public.store_wallet_topups
for each row execute function notification_events.on_wallet_topup();

drop trigger if exists notification_event_company_wallet_topup on public.delivery_company_wallet_topups;
create trigger notification_event_company_wallet_topup
after insert or update of status on public.delivery_company_wallet_topups
for each row execute function notification_events.on_wallet_topup();

create or replace function public.notify_store_wallet_auto_closed(
  p_store_id uuid, p_balance numeric, p_source text default null
) returns void language plpgsql security definer set search_path = ''
as $$
declare
  closed_store public.stores;
  details jsonb;
  logical_key text;
begin
  select * into closed_store from public.stores where id = p_store_id;
  if not found or closed_store.is_open is distinct from false then return; end if;

  details := jsonb_build_object('store_id', p_store_id, 'store_name', closed_store.name,
    'balance', p_balance, 'source', p_source);
  logical_key := 'wallet:auto_close:' || p_store_id::text || ':' ||
    extract(epoch from coalesce(closed_store.updated_at, now()))::text;

  perform notification_events.emit(
    closed_store.merchant_id, 'merchant', logical_key, 'store_wallet_auto_closed', 'system',
    'أُغلق متجرك مؤقتًا بسبب رصيد المحفظة',
    format('أُغلق متجر «%s» عند رصيد %s. اشحن محفظتك فوق حد الإغلاق لإعادة التفعيل.',
      closed_store.name, notification_events.money(p_balance)),
    '/merchant/wallet', details, p_store_id
  );
  perform notification_events.emit_admin(
    logical_key, 'store_wallet_auto_closed', 'system', 'إغلاق متجر بسبب رصيد المحفظة',
    format('أُغلق متجر «%s» عند رصيد %s.', closed_store.name, notification_events.money(p_balance)),
    '/store-wallet-topups', details
  );
end;
$$;
revoke execute on function public.notify_store_wallet_auto_closed(uuid, numeric, text)
  from public, anon, authenticated;

create or replace function notification_events.on_wallet_threshold()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  if NEW.balance <= -10 then
    update public.stores set is_open = false, updated_at = now()
    where id = NEW.store_id and is_open is true;
    if found then
      perform public.notify_store_wallet_auto_closed(NEW.store_id, NEW.balance, 'balance_threshold');
    end if;
  end if;
  return NEW;
end;
$$;

drop trigger if exists notification_event_wallet_threshold on public.store_wallets;
create trigger notification_event_wallet_threshold
after insert or update of balance on public.store_wallets
for each row execute function notification_events.on_wallet_threshold();

create or replace function notification_events.prevent_open_below_wallet_threshold()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  if NEW.is_open is true and OLD.is_open is distinct from true and exists (
    select 1 from public.store_wallets as wallet
    where wallet.store_id = NEW.id and wallet.balance <= -10
  ) then
    NEW.is_open := false;
  end if;
  return NEW;
end;
$$;

drop trigger if exists notification_event_prevent_open_below_wallet_threshold on public.stores;
create trigger notification_event_prevent_open_below_wallet_threshold
before update of is_open on public.stores
for each row execute function notification_events.prevent_open_below_wallet_threshold();

create or replace function public.on_subscription_history_inserted()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  perform notification_events.emit(
    NEW.merchant_id, 'merchant', 'subscription:history:' || NEW.id::text,
    'subscription_activated', 'system',
    case when NEW.tier_id is null then 'تم تفعيل الفترة التجريبية' else 'تم تفعيل أو تجديد الاشتراك' end,
    format('تم تفعيل «%s» حتى %s.%s', NEW.tier_name,
      to_char(NEW.end_date at time zone 'Africa/Cairo', 'YYYY-MM-DD'),
      case when NEW.price_paid > 0 then ' المبلغ المدفوع ' || notification_events.money(NEW.price_paid) || '.' else '' end),
    '/merchant/wallet',
    jsonb_build_object('subscription_history_id', NEW.id, 'tier_name', NEW.tier_name,
      'end_date', NEW.end_date, 'amount', NEW.price_paid)
  );
  return NEW;
end;
$$;

drop trigger if exists trg_on_subscription_history_inserted on public.subscription_history;
create trigger trg_on_subscription_history_inserted
after insert on public.subscription_history
for each row execute function public.on_subscription_history_inserted();

create or replace function public.check_expiring_subscriptions()
returns void language plpgsql security definer set search_path = ''
as $$
declare
  subscription record;
begin
  for subscription in
    select merchant.id, merchant.package_expiry_date, coalesce(tier.name, 'الفترة التجريبية') as tier_name
    from public.merchants as merchant
    left join public.subscription_tiers as tier on tier.id = merchant.current_tier_id
    where merchant.status = 'active' and (tier.id is not null or merchant.trial_used is true)
      and merchant.package_expiry_date > now()
      and merchant.package_expiry_date <= now() + interval '3 days'
      and (merchant.last_expiry_warning_sent_at is null
        or merchant.last_expiry_warning_sent_at < merchant.package_expiry_date - interval '3 days')
    for update of merchant skip locked
  loop
    perform notification_events.emit(
      subscription.id, 'merchant',
      'subscription:expiry:' || extract(epoch from subscription.package_expiry_date)::text,
      'subscription_expiring', 'system', 'اقترب انتهاء اشتراك متجرك',
      format('ينتهي اشتراك «%s» يوم %s. راجع التجديد لتستمر في استقبال الطلبات.',
        subscription.tier_name,
        to_char(subscription.package_expiry_date at time zone 'Africa/Cairo', 'YYYY-MM-DD')),
      '/merchant/wallet',
      jsonb_build_object('expiry_date', subscription.package_expiry_date, 'tier_name', subscription.tier_name)
    );
    update public.merchants set last_expiry_warning_sent_at = now() where id = subscription.id;
  end loop;
end;
$$;
revoke execute on function public.check_expiring_subscriptions() from public, anon, authenticated;

create or replace function notification_events.on_subscription_order_limit()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  subscription_key text := coalesce(extract(epoch from NEW.package_expiry_date)::text, 'undated');
begin
  -- This observes committed consumption. A failed order rolls back both the
  -- commercial write and its notifications.
  if NEW.current_tier_id is distinct from OLD.current_tier_id
    or NEW.package_expiry_date is distinct from OLD.package_expiry_date then return NEW; end if;

  if OLD.remaining_orders > 0 and NEW.remaining_orders = 0 then
    perform notification_events.emit(
      NEW.id, 'merchant', 'subscription:included_limit:' || subscription_key,
      'subscription_order_limit', 'system', 'اكتمل عدد الطلبات المشمولة في الباقة',
      'استهلك متجرك كل الطلبات المشمولة في الباقة الحالية. راجع حدود الطلبات الإضافية من المحفظة.',
      '/merchant/wallet', jsonb_build_object('remaining_orders', NEW.remaining_orders)
    );
  end if;

  if coalesce(OLD.overlimit_orders_count, 0) = 0 and NEW.overlimit_orders_count > 0 then
    perform notification_events.emit(
      NEW.id, 'merchant', 'subscription:first_extra:' || subscription_key,
      'subscription_order_limit', 'system', 'بدأ احتساب الطلبات الإضافية',
      'تجاوز متجرك عدد الطلبات المشمولة في الباقة. راجع رسوم وحدود طلباتك الإضافية من المحفظة.',
      '/merchant/wallet', jsonb_build_object('overlimit_orders_count', NEW.overlimit_orders_count)
    );
  end if;
  return NEW;
end;
$$;

drop trigger if exists notification_event_subscription_order_limit on public.merchants;
create trigger notification_event_subscription_order_limit
after update of remaining_orders, overlimit_orders_count on public.merchants
for each row execute function notification_events.on_subscription_order_limit();

create or replace function notification_events.on_merchant_review()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  context jsonb := nullif(current_setting('notification_events.merchant_review', true), '')::jsonb;
  reason text;
  merchant_name text := coalesce(nullif(btrim(NEW.name), ''), nullif(btrim(NEW.store_name), ''), 'التاجر');
  details jsonb := jsonb_build_object('merchant_id', NEW.id);
begin
  if context->>'id' = NEW.id::text then reason := nullif(context->>'reason', ''); end if;
  if TG_OP = 'INSERT' and NEW.is_verified is distinct from true then
    perform notification_events.emit_admin(
      'merchant:registered:' || NEW.id::text, 'merchant_registered', 'system',
      'تاجر جديد للمراجعة', format('سُجّل حساب «%s» وهو بانتظار المراجعة.', merchant_name),
      '/manage-users', details
    );
  elsif TG_OP = 'UPDATE' and (NEW.is_verified is distinct from OLD.is_verified
    or (context->>'id' = NEW.id::text and NEW.status is distinct from OLD.status)) then
    perform notification_events.emit(
      NEW.id, 'merchant',
      'merchant:review:' || NEW.id::text || ':' || coalesce(NEW.is_verified, false)::text || ':' ||
        extract(epoch from coalesce(NEW.updated_at, now()))::text,
      case when NEW.is_verified then 'merchant_approved' else 'merchant_rejected' end,
      'system',
      case when NEW.is_verified then 'تم اعتماد حساب التاجر' else 'حساب التاجر غير معتمد' end,
      case when NEW.is_verified then format('تم اعتماد حساب «%s». يمكنك إدارة متجرك الآن.', merchant_name)
        else format('حساب «%s» غير معتمد.%s', merchant_name,
          coalesce(' السبب: ' || reason, ' راجع بيانات الحساب أو تواصل مع الدعم.')) end,
      '/merchant/dashboard', details || jsonb_strip_nulls(jsonb_build_object('reason', reason))
    );
  end if;
  return NEW;
end;
$$;

drop trigger if exists notification_event_merchant_review on public.merchants;
create trigger notification_event_merchant_review
after insert or update of is_verified, status on public.merchants
for each row execute function notification_events.on_merchant_review();

-- The current two-argument endpoint remains valid for existing callers. The
-- new signature accepts a review reason without ambiguous default arguments.
create or replace function public.admin_set_catalog_merchant(
  p_merchant_id uuid, p_approved boolean, p_reason text
) returns json language plpgsql security definer set search_path = ''
as $$
declare
  response json;
  previous_context text := current_setting('notification_events.merchant_review', true);
begin
  if not catalog_admin.allowed() then
    raise exception using errcode = '42501', message = 'هذه المراجعة متاحة للمسؤول المخوّل فقط.';
  end if;
  if char_length(btrim(coalesce(p_reason, ''))) > 500 then
    raise exception using errcode = '22023', message = 'سبب المراجعة لا يمكن أن يتجاوز 500 حرف.';
  end if;
  perform set_config('notification_events.merchant_review',
    jsonb_build_object('id', p_merchant_id, 'reason', nullif(btrim(p_reason), ''))::text, true);
  response := catalog_admin.set_merchant(p_merchant_id, p_approved);
  perform set_config('notification_events.merchant_review', coalesce(previous_context, ''), true);
  return response;
end;
$$;
revoke all on function public.admin_set_catalog_merchant(uuid, boolean, text) from public, anon;
grant execute on function public.admin_set_catalog_merchant(uuid, boolean, text) to authenticated;

create or replace function notification_events.on_product_event()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  owner_store public.stores;
  context jsonb := nullif(current_setting('notification_events.product_review', true), '')::jsonb;
  reason text;
  details jsonb;
  timestamp_key text := extract(epoch from coalesce(NEW.updated_at, now()))::text;
  remaining integer := coalesce(NEW.stock_quantity, 0);
begin
  select * into owner_store from public.stores where id = NEW.store_id;
  if not found then return NEW; end if;
  details := jsonb_build_object('product_id', NEW.id, 'product_name', NEW.name,
    'store_id', owner_store.id, 'store_name', owner_store.name);

  if TG_OP = 'INSERT' then
    if NEW.review_status = 'pending' or (select auth.uid()) = owner_store.merchant_id then
      perform notification_events.emit_admin(
        'product:submitted:' || NEW.id::text, 'product_submitted', 'system', 'صنف جديد في الكتالوج',
        format('أضاف متجر «%s» الصنف «%s». راجع الصنف من الكتالوج.', owner_store.name, NEW.name),
        '/manage-products', details
      );
    end if;
    return NEW;
  end if;

  if NEW.review_status is distinct from OLD.review_status then
    if NEW.review_status = 'pending' then
      perform notification_events.emit_admin(
        'product:review_requested:' || NEW.id::text || ':' || timestamp_key,
        'product_updated', 'system', 'صنف بانتظار المراجعة',
        format('أُعيد إرسال «%s» من «%s» للمراجعة.', NEW.name, owner_store.name),
        '/manage-products', details
      );
    elsif NEW.review_status in ('approved', 'rejected') then
      if context->>'id' = NEW.id::text then reason := nullif(context->>'reason', ''); end if;
      perform notification_events.emit(
        owner_store.merchant_id, 'merchant',
        'product:review:' || NEW.id::text || ':' || NEW.review_status || ':' || timestamp_key,
        case when NEW.review_status = 'approved' then 'product_approved' else 'product_rejected' end,
        'system', case when NEW.review_status = 'approved' then 'تم اعتماد الصنف' else 'تم رفض الصنف' end,
        case when NEW.review_status = 'approved' then format('تم اعتماد الصنف «%s».', NEW.name)
          else format('تم رفض الصنف «%s».%s', NEW.name,
            coalesce(' السبب: ' || reason, ' راجع بيانات الصنف أو تواصل مع الدعم.')) end,
        '/merchant/products', details || jsonb_strip_nulls(jsonb_build_object('reason', reason)),
        owner_store.id
      );
    end if;
  elsif (select auth.uid()) = owner_store.merchant_id and (
    OLD.name, OLD.description, OLD.price, OLD.compare_price, OLD.image_url,
    OLD.category_id, OLD.variant_groups, OLD.variants, OLD.addons
  ) is distinct from (
    NEW.name, NEW.description, NEW.price, NEW.compare_price, NEW.image_url,
    NEW.category_id, NEW.variant_groups, NEW.variants, NEW.addons
  ) then
    perform notification_events.emit_admin(
      'product:updated:' || NEW.id::text || ':' || timestamp_key,
      'product_updated', 'system', 'تم تعديل صنف في الكتالوج',
      format('عدّل متجر «%s» بيانات الصنف «%s».', owner_store.name, NEW.name),
      '/manage-products', details
    );
  end if;

  if owner_store.fulfillment_type = 'fbs' and (
    (remaining = 0 and OLD.stock_quantity > 0)
    or (remaining between 1 and 5 and OLD.stock_quantity > 5)
  ) then
    perform notification_events.emit(
      owner_store.merchant_id, 'merchant',
      'warehouse:stock:' || NEW.id::text || ':' || remaining::text || ':' || timestamp_key,
      case when remaining = 0 then 'warehouse_stock_out' else 'warehouse_stock_low' end,
      'system', case when remaining = 0 then 'نفد مخزون الصنف' else 'مخزون الصنف منخفض' end,
      case when remaining = 0 then format('نفد مخزون «%s» من المستودع. يرجى إعادة التوريد.', NEW.name)
        else format('يتبقى %s من «%s» في المستودع. يرجى ترتيب إعادة التوريد.', remaining, NEW.name) end,
      '/merchant/products', details || jsonb_build_object('stock_quantity', remaining),
      owner_store.id
    );
  end if;

  return NEW;
end;
$$;

drop trigger if exists notification_event_product on public.products;
create trigger notification_event_product
after insert or update of review_status, stock_quantity, name, description, price,
  compare_price, image_url, category_id, variant_groups, variants, addons on public.products
for each row execute function notification_events.on_product_event();

create or replace function public.admin_review_catalog_product(
  p_product_id uuid, p_status text, p_reason text default null,
  p_expected_updated_at timestamptz default null
) returns json language plpgsql security definer set search_path = ''
as $$
declare
  reviewed_product public.products;
  previous_context text := current_setting('notification_events.product_review', true);
begin
  if not catalog_admin.allowed() then
    raise exception using errcode = '42501', message = 'هذه المراجعة متاحة للمسؤول المخوّل فقط.';
  end if;
  if p_status is null or p_status not in ('pending', 'approved', 'rejected')
    or char_length(btrim(coalesce(p_reason, ''))) > 500 then
    raise exception using errcode = '22023', message = 'راجع حالة الصنف وسبب المراجعة.';
  end if;
  select * into reviewed_product from public.products where id = p_product_id for update;
  if not found then
    raise exception using errcode = '22023', message = 'الصنف غير موجود.';
  end if;
  if p_expected_updated_at is not null
    and p_expected_updated_at is distinct from reviewed_product.updated_at then
    raise exception using errcode = '40001', message = 'تغيّرت بيانات الصنف. حدّث القائمة قبل المراجعة.';
  end if;
  if reviewed_product.review_status is not distinct from p_status
    and reviewed_product.is_active is not distinct from (p_status = 'approved') then
    return json_build_object('success', true);
  end if;

  perform set_config('notification_events.product_review',
    jsonb_build_object('id', p_product_id, 'reason', nullif(btrim(p_reason), ''))::text, true);
  update public.products
  set review_status = p_status,
    is_active = p_status = 'approved',
    is_featured = case when p_status = 'approved' then is_featured else false end,
    updated_at = now()
  where id = p_product_id;
  perform set_config('notification_events.product_review', coalesce(previous_context, ''), true);
  return json_build_object('success', true);
end;
$$;
revoke all on function public.admin_review_catalog_product(uuid, text, text, timestamptz) from public, anon;
grant execute on function public.admin_review_catalog_product(uuid, text, text, timestamptz) to authenticated;

create or replace function public.report_delivery_notification_issue(p_order_id uuid, p_description text)
returns boolean language plpgsql security definer set search_path = ''
as $$
declare
  actor uuid := (select auth.uid());
  customer_order public.orders;
  description text := nullif(btrim(p_description), '');
begin
  if actor is null or not exists (
    select 1 from public.profiles as profile
    where profile.id = actor and profile.role = 'captain' and profile.is_active is distinct from false
  ) then
    raise exception using errcode = '42501', message = 'لا يمكنك إرسال بلاغ عن هذا الطلب.';
  end if;
  if description is null or char_length(description) > 1000 then
    raise exception using errcode = '22023', message = 'اكتب وصفًا صالحًا لمشكلة التوصيل.';
  end if;
  select * into customer_order from public.orders where id = p_order_id and captain_id = actor;
  if not found then
    raise exception using errcode = '42501', message = 'الطلب غير مسند إليك.';
  end if;

  perform notification_events.emit_admin(
    'delivery:issue:' || customer_order.id::text || ':' || md5(description),
    'delivery_issue_reported', 'system', 'بلاغ عن مشكلة توصيل',
    format('%s: %s', notification_events.order_label(customer_order), description),
    '/manage-orders', notification_events.order_details(customer_order)
  );
  return true;
end;
$$;
revoke all on function public.report_delivery_notification_issue(uuid, text) from public, anon;
grant execute on function public.report_delivery_notification_issue(uuid, text) to authenticated;

create or replace function notification_events.on_paid_captain_earning()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  customer_order public.orders;
begin
  if NEW.payment_status is distinct from 'paid'
    or (TG_OP = 'UPDATE' and OLD.payment_status = 'paid') then return NEW; end if;

  select * into customer_order from public.orders where id = NEW.order_id;
  perform notification_events.emit(
    NEW.captain_id, 'captain', 'captain:settlement:' || NEW.id::text, 'captain_settlement_paid',
    'system', 'تمت تسوية مستحقات التوصيل',
    format('تم سداد مستحقاتك عن %s بمبلغ %s.', notification_events.order_label(customer_order),
      notification_events.money(coalesce(NEW.net_amount, NEW.amount))),
    '/captain/wallet', notification_events.order_details(customer_order) ||
      jsonb_build_object('captain_earning_id', NEW.id, 'amount', coalesce(NEW.net_amount, NEW.amount))
  );
  return NEW;
end;
$$;

drop trigger if exists notification_event_paid_captain_earning on public.captain_earnings;
create trigger notification_event_paid_captain_earning
after insert or update of payment_status on public.captain_earnings
for each row execute function notification_events.on_paid_captain_earning();

-- Record an already-paid company settlement without modifying any wallet or
-- implying that this application transfers money.
create table if not exists notification_events.delivery_company_settlements (
  request_id uuid primary key,
  company_id uuid not null references public.delivery_companies(id) on delete restrict,
  amount numeric(14,2) not null check (amount > 0),
  payment_reference text not null,
  recorded_by uuid not null references public.profiles(id) on delete restrict,
  recorded_at timestamptz not null default now(),
  unique (company_id, payment_reference)
);

create or replace function public.admin_record_delivery_company_settlement(
  p_company_id uuid, p_amount numeric, p_request_id uuid, p_reference text
) returns json language plpgsql security definer set search_path = ''
as $$
declare
  actor uuid := (select auth.uid());
  company public.delivery_companies;
  settlement notification_events.delivery_company_settlements;
  confirmed_reference text := nullif(btrim(p_reference), '');
begin
  if actor is null or (select public.is_admin()) is distinct from true then
    raise exception using errcode = '42501', message = 'تسجيل التسوية متاح للمسؤول فقط.';
  end if;
  if p_request_id is null or p_amount is null or p_amount::text in ('NaN','Infinity','-Infinity')
    or p_amount <= 0 or p_amount >= 1000000000000 or p_amount <> round(p_amount, 2)
    or confirmed_reference is null or char_length(confirmed_reference) > 120 then
    raise exception using errcode = '22023', message = 'راجع مبلغ التسوية ومرجع الدفع.';
  end if;

  select * into company from public.delivery_companies where id = p_company_id;
  if not found then
    raise exception using errcode = '22023', message = 'شركة التوصيل غير موجودة.';
  end if;
  insert into notification_events.delivery_company_settlements (
    request_id, company_id, amount, payment_reference, recorded_by
  ) values (p_request_id, company.id, p_amount, confirmed_reference, actor)
  on conflict do nothing returning * into settlement;

  if not found then
    select existing.* into settlement
    from notification_events.delivery_company_settlements as existing
    where existing.request_id = p_request_id
       or (existing.company_id = company.id and existing.payment_reference = confirmed_reference)
    order by (existing.request_id = p_request_id) desc limit 1;
    if not found or (settlement.company_id, settlement.amount, settlement.payment_reference)
      is distinct from (company.id, p_amount, confirmed_reference) then
      raise exception using errcode = '22023', message = 'مرجع الدفع أو معرّف العملية مرتبط بتسوية مختلفة.';
    end if;
    return json_build_object('success', true, 'id', settlement.request_id);
  end if;

  perform notification_events.emit(
    company.admin_id, 'delivery_company_admin', 'company:settlement:' || settlement.request_id::text,
    'delivery_company_settlement_paid', 'system', 'تمت تسوية مستحقات شركة التوصيل',
    format('تم تسجيل سداد %s لشركة «%s».', notification_events.money(p_amount), company.company_name),
    '/delivery-company-dashboard',
    jsonb_build_object('settlement_id', settlement.request_id, 'delivery_company_id', company.id, 'amount', p_amount)
  );
  return json_build_object('success', true, 'id', settlement.request_id);
end;
$$;
revoke all on function public.admin_record_delivery_company_settlement(uuid, numeric, uuid, text)
  from public, anon;
grant execute on function public.admin_record_delivery_company_settlement(uuid, numeric, uuid, text)
  to authenticated;

alter table public.client_notification_preferences
  add column if not exists promotion_opted_in_at timestamptz;

create table if not exists notification_events.promotion_schedule (
  kind text not null check (kind in ('coupon', 'banner')),
  promotion_id uuid not null,
  available_at timestamptz not null,
  dispatched_at timestamptz,
  primary key (kind, promotion_id)
);
create index if not exists notification_promotion_schedule_due_idx
  on notification_events.promotion_schedule (available_at) where dispatched_at is null;

create or replace function notification_events.promotions_enabled()
returns boolean language sql stable set search_path = ''
as $$
  select exists (
    select 1 from public.settings
    where setting_key = 'notification_promotions_enabled'
      and lower(btrim(setting_value)) = 'true'
  );
$$;

create or replace function notification_events.dispatch_promotions()
returns void language plpgsql security definer set search_path = ''
as $$
declare
  scheduled notification_events.promotion_schedule;
  promotion record;
  message_title text;
  message_body text;
  details jsonb;
begin
  if not notification_events.promotions_enabled() then return; end if;
  for scheduled in
    select pending.* from notification_events.promotion_schedule as pending
    where pending.dispatched_at is null and pending.available_at <= now()
    order by pending.available_at, pending.promotion_id limit 25
    for update skip locked
  loop
    if scheduled.kind = 'coupon' then
      select coupon.id, coupon.code, coupon.name, coupon.store_id into promotion
      from public.coupons as coupon where coupon.id = scheduled.promotion_id and coupon.is_active is true
        and (coupon.valid_from is null or coupon.valid_from <= now())
        and (coupon.valid_until is null or coupon.valid_until > now())
        and (coupon.usage_limit is null or coalesce(coupon.used_count, 0) < coupon.usage_limit);
      if found then
        message_title := 'كوبون خصم جديد';
        message_body := format('استخدم الكود «%s» للاستفادة من %s.', promotion.code,
          coalesce(nullif(btrim(promotion.name), ''), 'العرض المتاح'));
        details := jsonb_strip_nulls(jsonb_build_object('promotion_kind', 'coupon',
          'coupon_id', promotion.id, 'coupon_code', promotion.code, 'store_id', promotion.store_id));
      else
        message_title := null;
      end if;
    else
      select banner.id, banner.title, banner.description into promotion
      from public.banners as banner where banner.id = scheduled.promotion_id
        and banner.target_type::text = 'promotion' and banner.is_active is true
        and (banner.start_date is null or banner.start_date <= now())
        and (banner.end_date is null or banner.end_date > now());
      if found then
        message_title := 'عرض جديد في سُوق التَّلّ';
        message_body := format('%s. %s', promotion.title,
          coalesce(nullif(btrim(promotion.description), ''), 'افتح التطبيق لمعرفة التفاصيل.'));
        details := jsonb_build_object('promotion_kind', 'banner', 'banner_id', promotion.id);
      else
        message_title := null;
      end if;
    end if;

    if message_title is not null then
      perform notification_events.emit(
        preference.client_id, 'client',
        'promotion:' || scheduled.kind || ':' || scheduled.promotion_id::text,
        'promotion_published', 'promotion', message_title, message_body, '/home', details
      )
      from public.client_notification_preferences as preference
      where preference.promotion_opted_in_at <= now()
        and coalesce(to_jsonb(preference)->>'enabled',
          to_jsonb(preference)#>>'{preferences,enabled}', 'true') = 'true'
        and coalesce(to_jsonb(preference)#>>'{types,promotion}',
          to_jsonb(preference)#>>'{preferences,types,promotion}', 'false') = 'true';
    end if;

    update notification_events.promotion_schedule set dispatched_at = now()
    where kind = scheduled.kind and promotion_id = scheduled.promotion_id;
  end loop;
end;
$$;

create or replace function notification_events.queue_promotion()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  queued_kind text;
  queued_start timestamptz;
  eligible boolean;
begin
  if TG_TABLE_NAME = 'coupons' then
    queued_kind := 'coupon';
    eligible := NEW.is_active is true;
    queued_start := coalesce(NEW.valid_from, now());
    if TG_OP = 'UPDATE' and (OLD.is_active, OLD.valid_from, OLD.valid_until)
      is not distinct from (NEW.is_active, NEW.valid_from, NEW.valid_until) then return NEW; end if;
  else
    queued_kind := 'banner';
    eligible := NEW.is_active is true and NEW.target_type::text = 'promotion';
    queued_start := coalesce(NEW.start_date, now());
    if TG_OP = 'UPDATE' and (OLD.is_active, OLD.target_type, OLD.start_date, OLD.end_date)
      is not distinct from (NEW.is_active, NEW.target_type, NEW.start_date, NEW.end_date) then return NEW; end if;
  end if;

  if eligible is distinct from true or not notification_events.promotions_enabled() then
    delete from notification_events.promotion_schedule as pending
    where pending.kind = queued_kind and pending.promotion_id = NEW.id and pending.dispatched_at is null;
    return NEW;
  end if;

  insert into notification_events.promotion_schedule as pending (kind, promotion_id, available_at)
  values (queued_kind, NEW.id, queued_start)
  on conflict on constraint promotion_schedule_pkey
  do update set available_at = excluded.available_at where pending.dispatched_at is null;
  return NEW;
end;
$$;

drop trigger if exists notification_event_coupon_publish on public.coupons;
create trigger notification_event_coupon_publish
after insert or update of is_active, valid_from, valid_until on public.coupons
for each row execute function notification_events.queue_promotion();

drop trigger if exists notification_event_banner_publish on public.banners;
create trigger notification_event_banner_publish
after insert or update of is_active, target_type, start_date, end_date on public.banners
for each row execute function notification_events.queue_promotion();

do $$
begin
  if to_regprocedure('cron.schedule(text,text,text)') is not null then
    perform cron.schedule(
      'check-expiring-subscriptions-job', '5 0 * * *',
      'select public.check_expiring_subscriptions()'
    );
    perform cron.schedule(
      'dispatch-notification-promotions', '*/5 * * * *',
      'select notification_events.dispatch_promotions()'
    );
  end if;
end;
$$;

revoke execute on all functions in schema notification_events from public, anon, authenticated;

-- Supabase Realtime can only forward published tables. Preserve an existing membership.
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime' and not puballtables)
      and not exists (select 1 from pg_publication_tables
        where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'notifications') then
    alter publication supabase_realtime add table public.notifications;
  end if;
end;
$$;

CREATE OR REPLACE FUNCTION public.admin_publish_market_settings(
  p_global jsonb,
  p_preferences jsonb,
  p_expected_at timestamptz
)
RETURNS void
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_current public.app_settings%ROWTYPE;
  v_next public.app_settings%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR NOT coalesce(public.is_admin(), false) THEN
    RAISE EXCEPTION 'هذه العملية متاحة للإدارة فقط' USING errcode = '42501';
  END IF;

  SELECT * INTO STRICT v_current
  FROM public.app_settings
  ORDER BY id
  LIMIT 1
  FOR UPDATE;
  IF v_current.updated_at IS DISTINCT FROM p_expected_at THEN
    RAISE EXCEPTION 'تم تعديل الإعدادات في جلسة أخرى. حدّث الصفحة ثم أعد المحاولة';
  END IF;

  v_next := jsonb_populate_record(v_current, p_global);
  IF v_next.app_delivery_base_fee < 0 OR v_next.app_delivery_fee_per_km < 0
     OR v_next.app_delivery_max_distance < 0 OR v_next.app_delivery_estimated_time < 0
     OR v_next.multi_store_delivery_fee_per_km < 0 OR v_next.multi_store_delivery_min_distance < 0
     OR v_next.support_email !~ '^[^[:space:]@]+@[^[:space:]@]+$'
     OR nullif(btrim(v_next.support_phone), '') IS NULL
     OR v_next.support_website !~ '^https?://[^[:space:]]+$'
     OR NOT coalesce(p_preferences ->> 'app_minimum_order_amount' ~ '^[0-9]{1,9}([.][0-9]{1,2})?$', false)
     OR NOT coalesce(p_preferences ->> 'shop_order_commission_percent' ~ '^[0-9]{1,3}([.][0-9]{1,2})?$', false) THEN
    RAISE EXCEPTION 'تحقق من بيانات التواصل وقيم التوصيل والطلبات';
  END IF;
  IF (p_preferences ->> 'shop_order_commission_percent')::numeric > 100 THEN
    RAISE EXCEPTION 'نسبة العمولة يجب أن تكون بين صفر و١٠٠٪';
  END IF;
  IF NOT coalesce(p_preferences ->> 'app_maintenance_mode' IN ('true', 'false'), false)
     OR NOT coalesce(p_preferences ->> 'app_payment_cash_enabled' IN ('true', 'false'), false)
     OR NOT coalesce(p_preferences ->> 'app_payment_card_enabled' IN ('true', 'false'), false)
     OR NOT coalesce(p_preferences ->> 'app_payment_wallet_enabled' IN ('true', 'false'), false) THEN
    RAISE EXCEPTION 'تحقق من إعدادات الصيانة وطرق الدفع';
  END IF;
  IF p_preferences ? 'notification_promotions_enabled'
     AND NOT coalesce(p_preferences ->> 'notification_promotions_enabled' IN ('true', 'false'), false) THEN
    RAISE EXCEPTION 'تحقق من إعداد الإشعارات التسويقية';
  END IF;

  UPDATE public.app_settings SET
    app_delivery_base_fee = v_next.app_delivery_base_fee,
    app_delivery_fee_per_km = v_next.app_delivery_fee_per_km,
    app_delivery_max_distance = v_next.app_delivery_max_distance,
    app_delivery_estimated_time = v_next.app_delivery_estimated_time,
    multi_store_delivery_fee_per_km = v_next.multi_store_delivery_fee_per_km,
    multi_store_delivery_min_distance = v_next.multi_store_delivery_min_distance,
    multi_store_delivery_fee_enabled = v_next.multi_store_delivery_fee_enabled,
    support_email = v_next.support_email,
    support_phone = v_next.support_phone,
    support_website = v_next.support_website
  WHERE id = v_current.id;

  INSERT INTO public.settings (setting_key, setting_value, setting_type, description, is_public)
  VALUES
    ('app_maintenance_mode', p_preferences ->> 'app_maintenance_mode', 'boolean', 'وضع صيانة تطبيق العملاء', true),
    ('app_minimum_order_amount', p_preferences ->> 'app_minimum_order_amount', 'number', 'الحد الأدنى لقيمة أصناف طلب كل متجر', true),
    ('shop_order_commission_percent', p_preferences ->> 'shop_order_commission_percent', 'number', 'نسبة عمولة طلبات المتاجر الجديدة', false),
    ('app_payment_cash_enabled', p_preferences ->> 'app_payment_cash_enabled', 'boolean', 'السماح بالدفع النقدي', true),
    ('app_payment_card_enabled', p_preferences ->> 'app_payment_card_enabled', 'boolean', 'السماح بالدفع بالبطاقة', true),
    ('app_payment_wallet_enabled', p_preferences ->> 'app_payment_wallet_enabled', 'boolean', 'السماح بالدفع بالمحفظة', true),
    ('admin_instapay_address', coalesce(p_preferences ->> 'admin_instapay_address', ''), 'string', 'عنوان إنستاباي لشحن المحافظ', true),
    ('admin_instapay_phone', coalesce(p_preferences ->> 'admin_instapay_phone', ''), 'string', 'رقم إنستاباي لشحن المحافظ', true)
  ON CONFLICT (setting_key) DO UPDATE
    SET setting_value = excluded.setting_value, updated_at = clock_timestamp();

  IF p_preferences ? 'notification_promotions_enabled' THEN
    INSERT INTO public.settings (setting_key, setting_value, setting_type, description, is_public)
    VALUES ('notification_promotions_enabled', p_preferences ->> 'notification_promotions_enabled',
      'boolean', 'إرسال إشعارات الكوبونات والعروض للعملاء المشتركين', false)
    ON CONFLICT (setting_key) DO UPDATE
      SET setting_value = excluded.setting_value, updated_at = clock_timestamp();
  END IF;
END;
$$;

-- Restrict optional mobile engagement telemetry to its owner or an administrator.
DO $$
BEGIN
  IF to_regclass('public.notification_analytics') IS NOT NULL THEN
    ALTER TABLE public.notification_analytics ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.notification_analytics ALTER COLUMN user_id SET DEFAULT auth.uid();
    DROP POLICY IF EXISTS "Authenticated can insert analytics" ON public.notification_analytics;
    DROP POLICY IF EXISTS "Authenticated can view analytics" ON public.notification_analytics;
    DROP POLICY IF EXISTS "Read own notification analytics" ON public.notification_analytics;
    DROP POLICY IF EXISTS "Record own notification analytics" ON public.notification_analytics;
    REVOKE SELECT, INSERT ON public.notification_analytics FROM PUBLIC, anon;
    GRANT SELECT, INSERT ON public.notification_analytics TO authenticated;

    CREATE POLICY "Read own notification analytics" ON public.notification_analytics
      FOR SELECT TO authenticated
      USING (user_id = (SELECT auth.uid()) OR (SELECT public.is_admin()));

    CREATE POLICY "Record own notification analytics" ON public.notification_analytics
      FOR INSERT TO authenticated
      WITH CHECK (
        (SELECT public.is_admin())
        OR (
          user_id = (SELECT auth.uid())
          AND EXISTS (
            SELECT 1 FROM public.notifications AS n
             WHERE n.id = notification_analytics.notification_id
          )
        )
      );
  END IF;
END;
$$;

-- Store a single delivery job for each notification and a receipt for each device.
CREATE SCHEMA IF NOT EXISTS notification_private;
REVOKE ALL ON SCHEMA notification_private FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS notification_private.push_jobs (
  notification_id uuid PRIMARY KEY REFERENCES public.notifications(id) ON DELETE CASCADE,
  attempts integer NOT NULL DEFAULT 0,
  state text NOT NULL DEFAULT 'pending'
    CHECK (state IN ('pending', 'delivering', 'complete', 'failed')),
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  lease_until timestamptz,
  last_dispatched_at timestamptz,
  finished_at timestamptz
);

CREATE INDEX IF NOT EXISTS push_jobs_due_idx
  ON notification_private.push_jobs (next_attempt_at)
  WHERE state IN ('pending', 'delivering');

CREATE TABLE IF NOT EXISTS notification_private.push_receipts (
  notification_id uuid NOT NULL REFERENCES notification_private.push_jobs(notification_id)
    ON DELETE CASCADE,
  token_hash text NOT NULL CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  result text NOT NULL CHECK (result IN ('sent', 'invalid', 'permanent_failure')),
  recorded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (notification_id, token_hash)
);

CREATE OR REPLACE FUNCTION notification_private.queue_notification_push()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  INSERT INTO notification_private.push_jobs (notification_id)
    VALUES (NEW.id)
    ON CONFLICT (notification_id) DO NOTHING;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION notification_private.queue_notification_push()
  FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS a_queue_notification_push ON public.notifications;
CREATE TRIGGER a_queue_notification_push
AFTER INSERT ON public.notifications
FOR EACH ROW EXECUTE FUNCTION notification_private.queue_notification_push();

-- The Edge worker accepts the identifier from the existing Database Webhook.
-- The text and recipient returned here always come from the database.
CREATE OR REPLACE FUNCTION public.claim_notification_push(p_notification_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_attempt integer;
  v_payload jsonb;
BEGIN
  -- A verified webhook can arrive for a notification inserted just before
  -- the outbox migration. Create its job on demand in that case.
  INSERT INTO notification_private.push_jobs (notification_id)
    SELECT n.id FROM public.notifications AS n WHERE n.id = p_notification_id
    ON CONFLICT (notification_id) DO NOTHING;

  UPDATE notification_private.push_jobs AS j
     SET state = 'delivering',
         attempts = j.attempts + 1,
         lease_until = now() + interval '5 minutes'
   WHERE j.notification_id = p_notification_id
     AND j.attempts < 5
     AND j.next_attempt_at <= now()
     AND (j.state = 'pending' OR (j.state = 'delivering' AND j.lease_until <= now()))
  RETURNING j.attempts INTO v_attempt;
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  SELECT jsonb_build_object(
    'attempt', v_attempt,
    'user_id', n.user_id,
    'store_id', n.store_id,
    'target_role', n.target_role,
    'title', n.title,
    'body', n.body,
    'type', n.type,
    'data', n.data,
    'finished_tokens', COALESCE((
      SELECT jsonb_agg(r.token_hash)
      FROM notification_private.push_receipts AS r
      WHERE r.notification_id = n.id
    ), '[]'::jsonb)
  )
  INTO v_payload
  FROM public.notifications AS n
  WHERE n.id = p_notification_id;
  RETURN v_payload;
END;
$$;

CREATE OR REPLACE FUNCTION public.record_notification_push_result(
  p_notification_id uuid,
  p_attempt integer,
  p_token_hash text,
  p_result text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_token_hash IS NULL OR p_token_hash !~ '^[0-9a-f]{64}$' OR
     p_result IS NULL OR p_result NOT IN ('sent', 'invalid', 'permanent_failure') THEN
    RAISE EXCEPTION 'Invalid push receipt' USING ERRCODE = '22023';
  END IF;

  INSERT INTO notification_private.push_receipts (notification_id, token_hash, result)
    SELECT j.notification_id, p_token_hash, p_result
    FROM notification_private.push_jobs AS j
    WHERE j.notification_id = p_notification_id
      AND j.state = 'delivering'
      AND j.attempts = p_attempt
      AND j.lease_until > now()
    ON CONFLICT (notification_id, token_hash) DO NOTHING;
END;
$$;

CREATE OR REPLACE FUNCTION public.finish_notification_push(
  p_notification_id uuid,
  p_attempt integer,
  p_retry boolean
)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $$
  UPDATE notification_private.push_jobs AS j
     SET state = CASE WHEN p_retry IS NOT TRUE THEN 'complete'
                      WHEN j.attempts >= 5 THEN 'failed'
                      ELSE 'pending' END,
         next_attempt_at = CASE WHEN p_retry IS TRUE AND j.attempts < 5
                            THEN now() + interval '30 seconds' * power(2, j.attempts - 1)
                            ELSE j.next_attempt_at END,
         finished_at = CASE WHEN p_retry IS NOT TRUE OR j.attempts >= 5 THEN now() END,
         lease_until = NULL
   WHERE j.notification_id = p_notification_id
     AND j.attempts = p_attempt
     AND j.state = 'delivering'
     AND j.lease_until > now();
$$;

REVOKE ALL ON FUNCTION public.claim_notification_push(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.record_notification_push_result(uuid, integer, text, text)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.finish_notification_push(uuid, integer, boolean)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_notification_push(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.record_notification_push_result(uuid, integer, text, text)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.finish_notification_push(uuid, integer, boolean)
  TO service_role;

CREATE OR REPLACE FUNCTION notification_private.dispatch_notification_push_retries()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_webhook_args text[];
  v_url text;
  v_headers jsonb;
  v_id uuid;
  v_count integer := 0;
BEGIN
  -- Reuse the installed Database Webhook endpoint and authorization. The
  -- token stays in its existing server configuration and is never returned.
  SELECT string_to_array(encode(t.tgargs, 'escape'), chr(92) || '000')
    INTO v_webhook_args
    FROM pg_catalog.pg_trigger AS t
   WHERE t.tgrelid = 'public.notifications'::regclass
     AND t.tgname = 'send_push_on_notification'
     AND t.tgenabled <> 'D';

  IF v_webhook_args[1] IS NOT NULL THEN
    v_url := v_webhook_args[1];
    v_headers := v_webhook_args[3]::jsonb;
  ELSIF to_regclass('vault.decrypted_secrets') IS NOT NULL THEN
    -- Fresh projects can configure the same endpoint without a dashboard webhook.
    SELECT max(decrypted_secret) FILTER (WHERE name = 'push_notification_url'),
           jsonb_build_object(
             'Authorization',
             'Bearer ' || max(decrypted_secret) FILTER (
               WHERE name = 'push_notification_service_role_key'
             )
           )
      INTO v_url, v_headers
      FROM vault.decrypted_secrets
     WHERE name IN ('push_notification_url', 'push_notification_service_role_key');
  END IF;

  IF v_url IS NULL
     OR v_url !~ '^https://[^/]+/functions/v1/push-notification/?$'
     OR NOT EXISTS (
       SELECT 1 FROM jsonb_each_text(v_headers) AS header(key, value)
        WHERE lower(header.key) = 'authorization' AND header.value IS NOT NULL
     )
     OR to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)') IS NULL THEN
    RETURN 0;
  END IF;
  v_headers := v_headers || jsonb_build_object('Content-Type', 'application/json');

  UPDATE notification_private.push_jobs
     SET state = 'failed', finished_at = now(), lease_until = NULL
   WHERE state = 'delivering' AND lease_until <= now() AND attempts >= 5;

  FOR v_id IN
    WITH due AS (
      SELECT j.notification_id
        FROM notification_private.push_jobs AS j
       WHERE j.attempts < 5
         AND j.next_attempt_at <= now()
         AND (j.state = 'pending' OR (j.state = 'delivering' AND j.lease_until <= now()))
         AND (j.last_dispatched_at IS NULL OR j.last_dispatched_at <= now() - interval '1 minute')
         AND (j.attempts > 0 OR j.next_attempt_at <= now() - interval '30 seconds')
       ORDER BY j.next_attempt_at, j.notification_id
       LIMIT 80
       FOR UPDATE SKIP LOCKED
    )
    UPDATE notification_private.push_jobs AS j
       SET last_dispatched_at = now()
      FROM due
     WHERE j.notification_id = due.notification_id
    RETURNING j.notification_id
  LOOP
    PERFORM net.http_post(
      url := v_url,
      body := jsonb_build_object('notification_id', v_id),
      headers := v_headers,
      timeout_milliseconds := 150000
    );
    v_count := v_count + 1;
  END LOOP;
  RETURN v_count;
END;
$$;
REVOKE ALL ON FUNCTION notification_private.dispatch_notification_push_retries()
  FROM PUBLIC, anon, authenticated;

DO $$
BEGIN
  IF to_regprocedure('cron.schedule(text,text,text)') IS NOT NULL THEN
    PERFORM cron.schedule(
      'dispatch-notification-push-retries',
      '* * * * *',
      $job$SELECT notification_private.dispatch_notification_push_retries();$job$
    );
  END IF;
END;
$$;

notify pgrst, 'reload schema';

commit;
