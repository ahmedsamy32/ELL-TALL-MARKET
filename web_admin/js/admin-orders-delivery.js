(() => {
  "use strict";

  const $ = id => document.getElementById(id);
  const number = new Intl.NumberFormat("ar-EG", { maximumFractionDigits: 2 });
  const date = new Intl.DateTimeFormat("ar-EG", {
    dateStyle: "medium", timeStyle: "short", timeZone: "Africa/Cairo"
  });
  const states = {
    pending: "في الانتظار", confirmed: "تم التأكيد", preparing: "قيد التحضير",
    ready: "جاهز", picked_up: "تم الاستلام", in_transit: "في الطريق",
    delivered: "تم التوصيل", cancelled: "ملغي"
  };
  const otherOrderStates = {
    accepted: "تم القبول", assigned: "تم الإسناد", ready_for_pickup: "جاهز للاستلام",
    in_delivery: "جارٍ التوصيل", out_for_delivery: "خرج للتوصيل", on_the_way: "في الطريق",
    completed: "مكتمل", rejected: "مرفوض", refunded: "تم رد المبلغ"
  };
  const notificationTabs = new Map([
    ["order_created", "adminOrdersTab"], ["order_cancelled", "adminOrdersTab"],
    ["wallet_topup_submitted", "catalogWalletTab"], ["store_wallet_auto_closed", "catalogWalletTab"],
    ["merchant_registered", "catalogUsersTab"],
    ["product_submitted", "catalogProductsTab"], ["product_updated", "catalogProductsTab"]
  ]);
  const paymentMethod = { cash: "نقدي", card: "بطاقة", wallet: "محفظة" };
  const paymentStatus = { pending: "قيد الدفع", paid: "مدفوع", failed: "فشل الدفع" };
  const pageSize = 25;
  const views = {};
  let supabase;
  let session;
  let activeView;
  let dialogRequest;
  let dialogBusy = false;
  let pendingRemoval;
  let pendingCompanySettlement;
  let orderChannel;
  let channelRemoval = Promise.resolve();
  let liveOrdersSession;
  let pendingCountRequest;
  let orderRefreshTimer;
  let toastTimer;
  let visibleNotification;
  const notificationQueue = [];
  const seenNotificationIds = new Set();
  let orderAudio;
  let invoiceRequest;

  const html = value => escapeHtml(value ?? "");
  const numeric = value => Number(value) || 0;
  const format = value => number.format(numeric(value));
  const money = value => `${format(value)} ج.م`;
  const when = value => value && Number.isFinite(Date.parse(value)) ? date.format(new Date(value)) : "—";
  const orderNumber = order => order.order_number || order.id.slice(0, 8).toUpperCase();
  const orderStatusLabel = status => {
    if (Object.hasOwn(states, status)) return states[status];
    return Object.hasOwn(otherOrderStates, status) ? otherOrderStates[status] : "حالة غير محددة";
  };
  const isRecordId = value => /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i.test(value ?? "");
  const name = captain => captain.profiles?.full_name || captain.contact_phone || captain.id.slice(0, 8);
  const text = (object, field) => String(object.get(field) || "").trim();
  const optional = (object, field) => text(object, field) || null;
  const decimal = (object, field) => Number(text(object, field));
  const labelsForOrders = "id, order_number, client_id, client_phone, store_id, status, total_amount, delivery_fee, delivery_address, captain_id, delivery_company_id, created_at, updated_at, store:stores!store_id(name), client:profiles!client_id(full_name, phone)";
  const invoiceOrderColumns = labelsForOrders + ", tax_amount, discount_amount, payment_method, delivery_notes, merchant:merchants!merchant_id(name, store_name)";
  const invoiceMarketUrl = "https://eltal-market.com/market/";
  const invoiceActionLabel = '<i class="fa-solid fa-print" aria-hidden="true"></i> طباعة الفاتورة';
  const companyColumns = "id, company_name, company_name_en, admin_id, owner_name, owner_email, owner_phone, owner_image_path, governorate, city, address, latitude, longitude, commission_rate, is_active, updated_at";
  const zoneColumns = "id, governorate, city, area, fee, minimum_order_amount, estimated_minutes, is_active, updated_at";
  const captainColumns = "id, contact_phone, status, is_active, is_online, is_available, is_verified, verification_status, rating, rating_count, delivery_company_id, profiles(full_name)";

  function cairoBoundary(day, days = 0) {
    const naive = new Date(day + "T00:00:00Z");
    naive.setUTCDate(naive.getUTCDate() + days);
    const key = naive.toISOString().slice(0, 10);
    let low = naive.getTime() / 60000 - 16 * 60;
    let high = low + 32 * 60;
    while (low < high) {
      const middle = Math.floor((low + high) / 2);
      if (cairoDateKey(new Date(middle * 60000)) < key) low = middle + 1;
      else high = middle;
    }
    return new Date(low * 60000).toISOString();
  }

  function dateFilters(form) {
    const from = text(form, "from");
    const to = text(form, "to");
    if (from && to && from > to) throw new Error("تاريخ البداية يجب أن يسبق تاريخ النهاية.");
    return { start: from ? cairoBoundary(from) : null, end: to ? cairoBoundary(to, 1) : null };
  }

  function dateRange(query, field, { start, end }) {
    if (start) query = query.gte(field, start);
    if (end) query = query.lt(field, end);
    return query;
  }

  async function response(query, signal) {
    const result = await (signal ? query.abortSignal(signal) : query);
    if (result.error) throw new Error(result.error.message);
    return result;
  }

  async function rows(query, signal) {
    return (await response(query, signal)).data || [];
  }

  function setPendingOrdersBadge(count) {
    const badge = $("pendingOrdersBadge");
    if (!badge) return;
    badge.hidden = !count;
    badge.textContent = count ? format(count) : "";
    if (count) badge.setAttribute("aria-label", `${format(count)} طلب قيد الانتظار`);
    else badge.removeAttribute("aria-label");
  }

  async function refreshPendingOrders() {
    if (!session) return;
    pendingCountRequest?.abort();
    const request = new AbortController();
    pendingCountRequest = request;
    try {
      const { count } = await response(supabase.from("orders").select("id", { count: "exact", head: true })
        .eq("status", "pending"), request.signal);
      if (pendingCountRequest === request) setPendingOrdersBadge(count);
    } catch (error) {
      if (!request.signal.aborted) console.warn("تعذّر إحصاء الطلبات قيد الانتظار", error);
    } finally {
      if (pendingCountRequest === request) pendingCountRequest = null;
    }
  }

  function activateOrderAudio() {
    const Audio = window.AudioContext || window.webkitAudioContext;
    if (!Audio) return;
    try {
      orderAudio ||= new Audio();
      if (orderAudio.state === "suspended") orderAudio.resume().catch(() => {});
    } catch (_) {
      // The visual notification remains available when audio is blocked.
    }
  }

  function playOrderSound() {
    if (orderAudio?.state !== "running") return;
    const start = orderAudio.currentTime;
    for (const [index, pitch] of [554, 740].entries()) {
      const time = start + index * 0.09;
      const tone = orderAudio.createOscillator();
      const gain = orderAudio.createGain();
      tone.frequency.value = pitch;
      gain.gain.setValueAtTime(0.0001, time);
      gain.gain.exponentialRampToValueAtTime(0.07, time + 0.02);
      gain.gain.exponentialRampToValueAtTime(0.0001, time + 0.14);
      tone.connect(gain);
      gain.connect(orderAudio.destination);
      tone.onended = () => { tone.disconnect(); gain.disconnect(); };
      tone.start(time);
      tone.stop(time + 0.15);
    }
  }

  function hideOrderToast() {
    clearTimeout(toastTimer);
    visibleNotification = null;
    const toast = $("adminOrderToast");
    if (toast) {
      toast.hidden = true;
      toast.replaceChildren();
    }
  }

  function queueAdminNotification(notification, liveSession) {
    if (liveOrdersSession !== liveSession || notification?.user_id !== session ||
        !notification.id || seenNotificationIds.has(notification.id)) return;
    seenNotificationIds.add(notification.id);
    notificationQueue.push(notification);
    showNextAdminNotification(liveSession);
  }

  function showNextAdminNotification(liveSession) {
    if (liveOrdersSession !== liveSession || visibleNotification || !notificationQueue.length) return;
    const toast = $("adminOrderToast");
    if (!toast) return;
    const notification = notificationQueue.shift();
    visibleNotification = notification;
    const event = notification.data?.event;
    const orderId = notification.data?.order_id;
    const hasInvoice = event === "order_created" && isRecordId(orderId);
    const canOpen = notificationTabs.has(event);
    const label = event === "order_created" || event === "order_cancelled" ? "عرض الطلب" : "عرض التفاصيل";
    toast.innerHTML = `<p class="admin-order-toast-message"><strong>${html(notification.title || "إشعار جديد")}</strong>
      <span>${html(notification.body)}</span>${hasInvoice ? '<span data-order-toast-customer hidden></span>' : ""}</p>
      <div class="admin-order-toast-actions">${canOpen ? `<button type="button" class="btn btn-primary btn-sm" data-order-toast-open>${label}</button>` : ""}
        ${hasInvoice ? '<button type="button" class="btn btn-outline btn-sm" data-order-toast-invoice><i class="fa-solid fa-print" aria-hidden="true"></i> عرض وطباعة الفاتورة</button>' : ""}
        <button type="button" class="btn btn-outline btn-sm" data-order-toast-close aria-label="إغلاق الإشعار">×</button></div>`;
    toast.hidden = false;
    const announcement = $("adminNotificationAnnouncement");
    if (announcement) announcement.textContent = [notification.title, notification.body].filter(Boolean).join(". ");
    playOrderSound();
    toastTimer = setTimeout(() => closeAdminNotification(liveSession), 15000);
    if (hasInvoice) loadToastCustomerName(orderId, notification, liveSession);
  }

  async function loadToastCustomerName(orderId, notification, liveSession) {
    try {
      const [record] = await rows(supabase.from("orders").select("client_phone, client:profiles!client_id(full_name, phone)")
        .eq("id", orderId).limit(1));
      if (liveOrdersSession !== liveSession || visibleNotification !== notification) return;
      const customerName = record?.client?.full_name || record?.client_phone || record?.client?.phone;
      const customer = $("adminOrderToast")?.querySelector("[data-order-toast-customer]");
      if (customer && customerName) {
        customer.textContent = `العميل: ${customerName}`;
        customer.hidden = false;
      }
    } catch (error) {
      if (liveOrdersSession === liveSession) console.warn("تعذّر جلب اسم عميل الطلب", error);
    }
  }

  function closeAdminNotification(liveSession) {
    hideOrderToast();
    showNextAdminNotification(liveSession);
  }

  function openAdminNotification(notification) {
    const data = notification.data || {};
    const tabId = notificationTabs.get(data.event);
    if (!tabId) return;
    const tab = document.querySelector(`.nav-tab[data-tab="${tabId}"]`);
    if (!tab) return;
    if (tabId === "catalogWalletTab") {
      window.AdminCatalogFinance?.setWalletScopeFromNotification?.(data.wallet_scope, data.event);
    }
    selectAdminTab(tab);
    if (tabId === "adminOrdersTab" && isRecordId(data.order_id)) {
      openOrder({ id: data.order_id, order_number: data.order_number }, "details");
    } else if (tabId === "catalogUsersTab" || tabId === "catalogProductsTab") {
      window.AdminCatalogFinance?.openReviewFromNotification?.(data);
    }
    markAdminNotificationRead(notification);
  }

  function markAdminNotificationRead(notification) {
    if (notification.is_read || notification.user_id !== session) return;
    response(supabase.from("notifications").update({ is_read: true })
      .eq("id", notification.id).eq("user_id", session))
      .then(() => { notification.is_read = true; })
      .catch(error => console.warn("تعذّر تحديث حالة قراءة الإشعار", error));
  }

  function scheduleOrdersRefresh() {
    clearTimeout(orderRefreshTimer);
    orderRefreshTimer = setTimeout(() => {
      refreshPendingOrders();
      const view = views.adminOrdersTab;
      if (view && activeView === view) load(view);
    }, 120);
  }

  function stopLiveOrders() {
    liveOrdersSession = null;
    clearTimeout(orderRefreshTimer);
    pendingCountRequest?.abort();
    pendingCountRequest = null;
    hideOrderToast();
    notificationQueue.length = 0;
    seenNotificationIds.clear();
    const announcement = $("adminNotificationAnnouncement");
    if (announcement) announcement.textContent = "";
    setPendingOrdersBadge(0);
    if (orderChannel) {
      const channel = orderChannel;
      orderChannel = null;
      channelRemoval = Promise.resolve(supabase.removeChannel(channel)).catch(error => {
        console.warn("تعذّر إغلاق متابعة الطلبات", error);
      });
    }
  }

  async function startLiveOrders() {
    const liveSession = Symbol();
    liveOrdersSession = liveSession;
    refreshPendingOrders();
    await channelRemoval;
    if (liveOrdersSession !== liveSession) return;
    const changes = { schema: "public", table: "orders" };
    orderChannel = supabase.channel("live-admin-events")
      .on("postgres_changes", { ...changes, event: "*" }, () => {
        if (liveOrdersSession === liveSession) scheduleOrdersRefresh();
      })
      .on("postgres_changes", {
        event: "INSERT", schema: "public", table: "notifications", filter: `user_id=eq.${session}`
      }, ({ new: notification }) => {
        queueAdminNotification(notification, liveSession);
      })
      .subscribe((status, error) => {
        if (liveOrdersSession !== liveSession) return;
        if (status === "SUBSCRIBED") refreshPendingOrders();
        else if (status === "CHANNEL_ERROR" || status === "TIMED_OUT") {
          console.warn("تعذّر استقبال الإشعارات اللحظية", error);
        }
      });
  }

  async function collect(build, signal) {
    const all = [];
    const limit = 500;
    let cursor;
    for (;;) {
      let query = build().order("id").limit(limit);
      if (cursor) query = query.gt("id", cursor);
      const page = await rows(query, signal);
      all.push(...page);
      if (page.length < limit) return all;
      cursor = page[page.length - 1].id;
    }
  }

  function alertFor(view, message, error = false) {
    const status = view.node.querySelector("[data-delivery-status]");
    status.dataset.error = String(error);
    status.textContent = message;
  }

  function fillTable(view, data, cells) {
    view.node.querySelector("[data-delivery-rows]").innerHTML = data.length
      ? data.map(record => `<tr>${cells(record).map(cell => `<td>${cell}</td>`).join("")}</tr>`).join("")
      : `<tr><td class="empty-table-cell" colspan="${view.node.querySelectorAll("th").length}">لا توجد بيانات مطابقة</td></tr>`;
  }

  function badges(text, style = "secondary") {
    return `<span class="badge badge-${style}">${html(text)}</span>`;
  }

  function actions(...controls) {
    return `<div class="table-actions">${controls.map(([action, label, id, tone = "outline"]) =>
      `<button type="button" class="btn btn-${tone} btn-sm" data-delivery-action="${action}" data-record="${html(id)}">${label}</button>`
    ).join("")}</div>`;
  }

  function stats(id, entries) {
    $(id).innerHTML = entries.map(([label, value]) => `<article class="card dashboard-stat">
      <h2>${label}</h2><strong>${value}</strong>
    </article>`).join("");
  }

  function orderSearchPattern(value) {
    return "%" + value.replace(/[\\%_]/g, char => "\\" + char) + "%";
  }

  function postgrestLiteral(value) {
    return '"' + value.replace(/[\\"]/g, char => "\\" + char) + '"';
  }

  async function loadOrders(view, signal) {
    const filters = new FormData(view.form);
    const bounds = dateFilters(filters);
    const status = text(filters, "status");
    const term = text(filters, "search").slice(0, 100);
    const columns = term ? labelsForOrders + ", search_client:profiles!client_id(), search_phone:profiles!client_id()" : labelsForOrders;
    let query = dateRange(supabase.from("orders").select(columns, { count: "exact" }), "created_at", bounds);
    if (term) {
      const pattern = orderSearchPattern(term);
      const quoted = postgrestLiteral(pattern);
      const searchClauses = ["order_number.ilike." + quoted, "client_phone.ilike." + quoted,
        "search_client.not.is.null", "search_phone.not.is.null"];
      if (/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(term)) searchClauses.push("id.eq." + term);
      query = query.ilike("search_client.full_name", pattern).ilike("search_phone.phone", pattern).or(searchClauses.join(","));
    }
    if (Object.hasOwn(states, status)) query = query.eq("status", status);
    const offset = view.page * pageSize;
    const result = await response(query.order("created_at", { ascending: false }).order("id", { ascending: false })
      .range(offset, offset + pageSize - 1), signal);
    const counts = await Promise.all(["", "pending", "delivered", "cancelled"].map(key => {
      let counter = supabase.from("orders").select("id", { count: "exact", head: true });
      if (key) counter = counter.eq("status", key);
      return response(counter, signal);
    }));
    return { list: result.data || [], count: result.count || 0, counts };
  }

  function renderOrders(view, result) {
    stats("adminOrderStats", ["كل الطلبات", "في الانتظار", "مسلّمة", "ملغاة"].map((label, i) => [label, format(result.counts[i].count)]));
    fillTable(view, result.list, order => [
      `<bdi>#${html(orderNumber(order))}</bdi>`, when(order.created_at),
      html(order.client?.full_name || order.client_phone || order.client?.phone || "—"),
      html(order.store?.name || "—"), badges(orderStatusLabel(order.status), order.status === "delivered" ? "success" : order.status === "cancelled" || order.status === "rejected" ? "danger" : "warning"),
      money(order.total_amount), order.captain_id ? "كابتن" : order.delivery_company_id ? "شركة توصيل" : "غير مسند",
      actions(["details", "التفاصيل", order.id], ["order-edit", "إدارة", order.id],
        ["order-print", invoiceActionLabel, order.id], ["delete", "حذف", order.id, "danger"])
    ]);
    const pages = Math.max(1, Math.ceil(result.count / pageSize));
    $("adminOrderPage").textContent = `صفحة ${format(view.page + 1)} من ${format(pages)} · ${format(result.count)} طلب`;
    view.node.querySelector('[data-delivery-action="previous"]').disabled = view.page === 0;
    view.node.querySelector('[data-delivery-action="next"]').disabled = view.page + 1 >= pages;
  }

  async function loadCompanies(view, signal) {
    const list = await collect(() => supabase.from("delivery_companies").select(companyColumns), signal);
    return { list: list.sort((a, b) => a.company_name.localeCompare(b.company_name, "ar")) };
  }

  function renderCompanies(view, { list }) {
    fillTable(view, list, company => [
      html(company.company_name),
      html([company.governorate, company.city].filter(Boolean).join(" / ") || "—"),
      html(company.owner_name || company.owner_email || "—"),
      `<bdi>${html(company.owner_phone || "—")}</bdi>`, format(company.commission_rate) + "٪",
      badges(company.is_active ? "مفعّلة" : "معطّلة", company.is_active ? "success" : "warning"),
      actions(["edit", "تعديل", company.id], ["settlement", "تسجيل تسوية مدفوعة", company.id],
        ["toggle", company.is_active ? "تعطيل" : "تفعيل", company.id], ["delete", "حذف", company.id, "danger"])
    ]);
  }

  async function loadZones(view, signal) {
    const list = await collect(() => supabase.from("delivery_zone_pricing").select(zoneColumns), signal);
    return { list: list.sort((a, b) => {
      for (const col of ["governorate", "city", "area"]) {
        const order = (a[col] || "").localeCompare(b[col] || "", "ar");
        if (order) return order;
      }
      return 0;
    }) };
  }

  function renderZones(view, { list }) {
    fillTable(view, list, zone => [
      html(zone.governorate), html(zone.city || "كل المدن"), html(zone.area || "الافتراضي"),
      money(zone.fee), money(zone.minimum_order_amount), zone.estimated_minutes == null ? "—" : format(zone.estimated_minutes) + " د",
      badges(zone.is_active ? "مفعّلة" : "معطّلة", zone.is_active ? "success" : "warning"),
      actions(["edit", "تعديل", zone.id], ["delete", "حذف", zone.id, "danger"])
    ]);
  }

  function activityDate(query, field, { start, end }) {
    if (!start && !end) return query;
    const primary = [];
    const fallback = [field + ".is.null"];
    for (const [operator, boundary] of [["gte", start], ["lt", end]]) {
      if (!boundary) continue;
      primary.push(`${field}.${operator}.${boundary}`);
      fallback.push(`created_at.${operator}.${boundary}`);
    }
    return query.or(`and(${primary.join(",")}),and(${fallback.join(",")})`);
  }

  async function loadCaptains(view, signal) {
    const filters = new FormData(view.form);
    const bounds = dateFilters(filters);
    const captainId = text(filters, "captain");
    const [captains, delivered, cancelled, earnings] = await Promise.all([
      collect(() => supabase.from("captains").select(captainColumns), signal),
      ...[["delivered", "delivered_at"], ["cancelled", "cancelled_at"]].map(([status, field]) =>
        collect(() => {
          let query = supabase.from("orders").select("id, captain_id, delivery_fee, picked_up_at, delivered_at")
            .eq("status", status).not("captain_id", "is", null);
          if (captainId) query = query.eq("captain_id", captainId);
          return activityDate(query, field, bounds);
        }, signal)),
      collect(() => {
        let query = supabase.from("captain_earnings").select("id, captain_id, net_amount, payment_status");
        if (captainId) query = query.eq("captain_id", captainId);
        return dateRange(query, "created_at", bounds);
      }, signal)
    ]);
    const sortedCaptains = captains.sort((a, b) => name(a).localeCompare(name(b), "ar"));
    const report = sortedCaptains.filter(captain => !captainId || captain.id === captainId).map(captain => ({
      captain, delivered: 0, cancelled: 0, rate: 0, minutes: 0, timed: 0,
      speed: null, fees: 0, earned: 0, pending: 0, rating: numeric(captain.rating)
    }));
    const byId = new Map(report.map(item => [item.captain.id, item]));
    for (const order of delivered) {
      const stat = byId.get(order.captain_id);
      if (!stat) continue;
      stat.delivered++;
      stat.fees += numeric(order.delivery_fee);
      const minutes = (Date.parse(order.delivered_at) - Date.parse(order.picked_up_at)) / 60000;
      if (Number.isFinite(minutes) && minutes >= 0) {
        stat.minutes += Math.floor(minutes);
        stat.timed++;
      }
    }
    for (const order of cancelled) {
      const stat = byId.get(order.captain_id);
      if (stat) stat.cancelled++;
    }
    for (const entry of earnings) {
      const stat = byId.get(entry.captain_id);
      if (!stat || !["paid", "pending"].includes(entry.payment_status)) continue;
      stat.earned += numeric(entry.net_amount);
      if (entry.payment_status === "pending") stat.pending += numeric(entry.net_amount);
    }
    for (const item of report) {
      item.rate = item.delivered + item.cancelled ? 100 * item.delivered / (item.delivered + item.cancelled) : 0;
      item.speed = item.timed ? item.minutes / item.timed : null;
    }
    const key = text(filters, "sort");
    report.sort(key === "speed" ? (a, b) => (a.speed ?? Infinity) - (b.speed ?? Infinity)
      : (a, b) => numeric(b[key]) - numeric(a[key]));
    const totalFor = key => report.reduce((total, item) => total + item[key], 0);
    const ratingCount = report.reduce((total, item) => total + numeric(item.captain.rating_count), 0);
    const weightedRating = report.reduce((total, item) => total + item.rating * numeric(item.captain.rating_count), 0);
    const staff = report.map(item => item.captain);
    const summary = [
      ["إجمالي الكباتن", format(staff.length)],
      ["نشطون", format(staff.filter(captain => captain.is_active).length)],
      ["متصلون ومتاحون", format(staff.filter(captain => captain.is_online && captain.is_available).length)],
      ["مشغولون", format(staff.filter(captain => captain.status === "busy").length)],
      ["معتمدون", format(staff.filter(captain => captain.verification_status === "approved").length)],
      ["قيد المراجعة", format(staff.filter(captain => captain.verification_status === "pending").length)],
      ["طلبات مسلّمة", format(totalFor("delivered"))], ["طلبات ملغاة", format(totalFor("cancelled"))],
      ["إجمالي رسوم التوصيل", money(totalFor("fees"))], ["صافي المستحقات", money(totalFor("earned"))],
      ["مستحقات غير مدفوعة", money(totalFor("pending"))],
      ["متوسط التقييم", ratingCount ? format(weightedRating / ratingCount) : "—"]
    ];
    return { list: report, captains: sortedCaptains, captainId, summary, from: text(filters, "from"), to: text(filters, "to") };
  }

  function captainStatus(captain) {
    if (!captain.is_active) return "معطّل";
    if (captain.status === "busy") return "مشغول";
    return captain.is_online ? "متصل" : "غير متصل";
  }

  function captainCells(item, formatted = true) {
    const display = formatted ? format : value => value;
    const currency = formatted ? money : value => value;
    return [
      name(item.captain), captainStatus(item.captain), display(item.delivered), display(item.cancelled),
      formatted ? format(item.rate) + "٪" : Number(item.rate.toFixed(2)),
      item.speed == null ? "—" : display(Number(item.speed.toFixed(2))),
      display(item.rating), currency(item.fees), currency(item.earned), currency(item.pending)
    ];
  }

  function renderCaptains(view, data) {
    const select = view.form.elements.captain;
    select.replaceChildren(new Option("كل الكباتن", ""), ...data.captains.map(captain => new Option(name(captain), captain.id)));
    select.value = data.captainId;
    stats("adminCaptainStats", data.summary);
    fillTable(view, data.list, item => captainCells(item).map(html));
  }

  function reportHeader(data) {
    const captain = data.captains.find(person => person.id === data.captainId);
    return ["تقارير الكباتن", captain ? name(captain) : "كل الكباتن", data.from || "من بداية السجل", data.to || "حتى اليوم"];
  }

  function exportCaptains(view) {
    const data = view.data;
    if (!data || view.request) return;
    const headers = Array.from(view.node.querySelectorAll("th"), th => th.textContent);
    const content = [reportHeader(data), [], ...data.summary, [], headers, ...data.list.map(item => captainCells(item, false))];
    const csv = content.map(row => row.map(value => {
      let cell = String(value);
      if (typeof value === "string" && /^(?:\s*[=+@-]|[\t\r\n])/.test(cell)) cell = "'" + cell;
      return '"' + cell.replaceAll('"', '""') + '"';
    }).join(",")).join("\r\n");
    const url = URL.createObjectURL(new Blob(["\ufeff", csv], { type: "text/csv;charset=utf-8" }));
    const link = document.createElement("a");
    link.href = url;
    link.download = `captain-reports-${cairoDateKey()}.csv`;
    document.body.append(link);
    link.click();
    link.remove();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
  }

  function printCaptains(view) {
    if (!view.data || view.request) return;
    const printArea = $("adminDeliveryPrint");
    const headings = reportHeader(view.data);
    printArea.innerHTML = `<h1>${html(headings[0])}</h1><p>${headings.slice(1).map(html).join(" · ")}</p>
      <dl>${view.data.summary.map(([label, total]) => `<div><dt>${html(label)}</dt><dd>${html(total)}</dd></div>`).join("")}</dl>`;
    printArea.append(view.node.querySelector("table").cloneNode(true));
    document.body.classList.add("captain-report-printing");
    try {
      window.print();
    } finally {
      document.body.classList.remove("captain-report-printing");
    }
  }

  function openDialog(title, content) {
    const dialog = $("adminDeliveryDialog");
    $("adminDeliveryDialogTitle").textContent = title;
    $("adminDeliveryDialogBody").innerHTML = content;
    if (!dialog.open) dialog.showModal();
  }

  function dialogMessage(message, error = false) {
    const status = $("adminDeliveryDialog").querySelector("[data-dialog-status]");
    if (!status) return;
    status.dataset.error = String(error);
    status.textContent = message;
  }

  function options(entries, selected = "") {
    return entries.map(([value, label]) =>
      `<option value="${html(value)}"${String(value) === String(selected) ? " selected" : ""}>${html(label)}</option>`
    ).join("");
  }

  function field(label, key, value, type = "text", attributes = "") {
    return `<label class="form-group">${label}<input type="${type}" name="${key}" value="${html(value)}" ${attributes}></label>`;
  }

  function select(label, key, entries, selected, attributes = "") {
    return `<label class="form-group">${label}<select name="${key}" ${attributes}>${options(entries, selected)}</select></label>`;
  }

  function editor(action, fields, label = "حفظ") {
    return `<form data-dialog-action="${action}">
      <div class="form-grid">${fields}</div>
      <p class="dashboard-status" data-dialog-status role="status"></p>
      <div class="table-actions delivery-dialog-actions">
        <button class="btn btn-primary" type="submit">${label}</button>
        <button class="btn btn-outline" type="button" data-close-delivery-dialog>إلغاء</button>
      </div>
    </form>`;
  }

  function detailList(entries) {
    return `<dl class="delivery-details">${entries.map(([label, value]) =>
      `<div><dt>${label}</dt><dd>${html(value ?? "—")}</dd></div>`).join("")}</dl>`;
  }

  function readableOptions(selected) {
    if (!selected || typeof selected !== "object") return "";
    const values = Object.entries(selected).filter(([key]) => key !== "addons")
      .map(([key, value]) => `${key}: ${typeof value === "object" ? JSON.stringify(value) : value}`);
    if (Array.isArray(selected.addons)) {
      const addons = selected.addons.map(addon => addon?.name || (typeof addon === "string" ? addon : "")).filter(Boolean);
      if (addons.length) values.push("إضافات: " + addons.join("، "));
    }
    return values.join(" · ");
  }

  function addressKey(value) {
    return String(value ?? "").normalize("NFKD").toLowerCase()
      .replace(/[\p{M}ـ]/gu, "").replace(/ى/g, "ي").replace(/ة/g, "ه")
      .replace(/[^\p{L}\p{N}]+/gu, " ").trim();
  }

  async function invoiceDeliveryZone(address) {
    const normalized = addressKey(address);
    if (!normalized) return "—";
    try {
      const zones = await collect(() => supabase.from("delivery_zone_pricing")
        .select("id, governorate, city, area").eq("is_active", true));
      let bestScore = 0;
      const matches = new Set();
      for (const zone of zones) {
        const matched = [zone.governorate, zone.city, zone.area].map(part => {
          const key = addressKey(part);
          return key && ` ${normalized} `.includes(` ${key} `) ? part : "";
        });
        const score = matched.reduce((total, part, index) => total + (part ? 2 ** index : 0), 0);
        if (!score || score < bestScore) continue;
        if (score > bestScore) matches.clear();
        bestScore = score;
        matches.add([...new Set(matched.filter(Boolean))].join(" / "));
      }
      return matches.size === 1 ? matches.values().next().value : "—";
    } catch (error) {
      console.warn("تعذّر تحديد منطقة التوصيل للفاتورة", error);
      return "—";
    }
  }

  function invoiceDetails(entries) {
    return `<dl class="thermal-inv-detail-list">${entries.map(([label, value, type]) => {
      const content = html(value || "—");
      const detail = type === "phone" ? `<bdi dir="ltr">${content}</bdi>` : content;
      return `<div><dt>${label}</dt><dd>${detail}</dd></div>`;
    }).join("")}</dl>`;
  }

  const invoiceTypeSeparator = /(?:\s*[·|–—-]\s*)?النوع\s*[:：]\s*/u;

  const invoiceOptionSeparator = /[·|\r\n]/u;

  function invoiceVariantLabel(value) {
    if (typeof value === "string") {
      const [, labeledType] = value.split(invoiceTypeSeparator, 2);
      return labeledType === undefined ? value.trim() : labeledType.split(invoiceOptionSeparator, 1)[0].trim();
    }
    if (Array.isArray(value)) {
      return [...new Set(value.map(invoiceVariantLabel).filter(Boolean))].join(" · ");
    }
    if (!value || typeof value !== "object") return "";

    for (const key of ["النوع", "variant_name", "selected_variant", "value", "label", "type", "name", "options", "selected_options"]) {
      const label = invoiceVariantLabel(value[key]);
      if (label) return label;
    }

    return [...new Set(Object.entries(value)
      .filter(([key]) => !/^(addons|id|variant_id|sku|price|price_modifier|stock_quantity|source)$/i.test(key))
      .map(([, option]) => invoiceVariantLabel(option)).filter(Boolean))].join(" · ");
  }

  function invoiceMarkup(order, items, zone, qrSvg) {
    const storeName = order.store?.name || order.merchant?.store_name || order.merchant?.name;
    const notes = order.delivery_notes?.trim();
    const itemRows = items.map(item => {
      const [productName, typeInName] = String(item.product_name ?? "").split(invoiceTypeSeparator, 2);
      const variant = invoiceVariantLabel(item.variant_name) || invoiceVariantLabel(item.selected_variant)
        || invoiceVariantLabel(item.options) || invoiceVariantLabel(item.selected_options)
        || typeInName?.split(invoiceOptionSeparator, 1)[0].trim();

      return `<tr>
        <th scope="row"><strong>${html(productName.trim() || "—")}</strong></th>
        <td>${html(variant || "—")}</td>
        <td>${format(item.quantity)}</td>
        <td>${money(item.product_price)}</td>
        <td>${money(item.total_price)}</td>
      </tr>`;
    }).join("");
    const discount = Math.abs(numeric(order.discount_amount));
    const subtotal = Math.max(0, numeric(order.total_amount) - numeric(order.delivery_fee) - numeric(order.tax_amount) + discount);

    return `<article class="thermal-invoice" lang="ar" dir="rtl">
      <header class="thermal-inv-header">
        <img src="logo.png" alt="" width="48" height="48">
        <h1>سوق التل</h1>
        <p lang="en" dir="ltr">Souq El Tal</p>
        <div class="thermal-inv-number">
          <h2>فاتورة رقم</h2>
          <bdi dir="ltr">#${html(orderNumber(order))}</bdi>
          <p>${html(when(order.created_at))}</p>
        </div>
      </header>

      <section class="thermal-inv-details">
        <h2>بيانات العميل والتوصيل</h2>
        ${invoiceDetails([
          ["اسم العميل", order.client?.full_name],
          ["رقم الهاتف", order.client_phone || order.client?.phone, "phone"],
          ["المنطقة / المحافظة", zone],
          ["العنوان التفصيلي", order.delivery_address],
          ...(notes ? [["ملاحظات العميل", notes]] : [])
        ])}
      </section>
      <section class="thermal-inv-details">
        <h2>تفاصيل الطلب</h2>
        ${invoiceDetails([
          ["المتجر", storeName],
          ["طريقة الدفع", paymentMethod[order.payment_method] || order.payment_method]
        ])}
      </section>

      <table class="thermal-inv-table">
        <colgroup><col><col><col><col><col></colgroup>
        <thead><tr>
          <th scope="col">الصنف</th><th scope="col">النوع</th><th scope="col">الكمية</th>
          <th scope="col">السعر</th><th scope="col">الإجمالي</th>
        </tr></thead>
        <tbody>${itemRows || '<tr><td colspan="5">لا توجد أصناف مسجلة.</td></tr>'}</tbody>
      </table>

      <section class="thermal-inv-totals">
        <h2>ملخص الحساب</h2>
        <table aria-label="ملخص الحساب">
          <tbody>
            <tr><th scope="row">قيمة المنتجات</th><td>${money(subtotal)}</td></tr>
            <tr><th scope="row">رسوم التوصيل</th><td>${money(order.delivery_fee)}</td></tr>
            <tr><th scope="row">الخصم</th><td><bdi dir="ltr">- ${discount ? money(discount) : "0 ج.م"}</bdi></td></tr>
            <tr><th scope="row">الضريبة</th><td>${money(order.tax_amount)}</td></tr>
          </tbody>
          <tfoot><tr><th scope="row">الإجمالي النهائي</th><td>${money(order.total_amount)}</td></tr></tfoot>
        </table>
      </section>

      <p class="thermal-inv-printed-at">تاريخ الطباعة <bdi>${html(when(new Date().toISOString()))}</bdi></p>
      <section class="thermal-inv-qr">
        <div class="thermal-inv-qr-symbol" role="img" aria-label="رمز QR لصفحة سوق التل">${qrSvg}</div>
        <h2>رمز التحقق السريع</h2>
        <p>شكراً لتسوقكم مع سوق التل</p>
      </section>
    </article>`;
  }

  async function printAppOrderInvoice(orderId) {
    if (!orderId || !session || invoiceRequest) return;
    const request = Symbol();
    invoiceRequest = request;
    const printArea = $("adminDeliveryPrint");
    const paperSize = $("orderInvoicePaperSize")?.value === "58mm" ? "58mm" : "80mm";
    try {
      const [[record], items] = await Promise.all([
        rows(supabase.from("orders").select(invoiceOrderColumns).eq("id", orderId).limit(1)),
        collect(() => supabase.from("order_items").select("*").eq("order_id", orderId))
      ]);
      if (invoiceRequest !== request) return;
      if (!record) throw new Error("الطلب غير موجود.");
      const zone = await invoiceDeliveryZone(record.delivery_address);
      if (invoiceRequest !== request) return;
      const qr = createAdminQrSvg(invoiceMarketUrl);
      if (!qr) throw new Error("تعذّر توليد رمز QR للفاتورة.");
      printArea.innerHTML = invoiceMarkup(record, items, zone, qr);
      const logo = printArea.querySelector(".thermal-inv-header img");
      if (logo?.decode) await logo.decode().catch(() => {});
      if (invoiceRequest !== request) return;
      printArea.dataset.paperSize = paperSize;
      document.body.classList.add("order-invoice-printing");
      window.print();
    } catch (error) {
      if (invoiceRequest === request) alert(`تعذّر طباعة الفاتورة. ${error.message}`);
    } finally {
      if (invoiceRequest === request) {
        document.body.classList.remove("order-invoice-printing");
        delete printArea.dataset.paperSize;
        printArea.replaceChildren();
        invoiceRequest = null;
      }
    }
  }

  async function openOrder(order, mode) {
    const request = Symbol();
    dialogRequest = request;
    openDialog(order.order_number ? "طلب #" + order.order_number : "تفاصيل الطلب", '<p class="dashboard-status" data-dialog-status role="status">جارٍ التحميل…</p>');
    try {
      const [record] = await rows(supabase.from("orders")
        .select(labelsForOrders + ", tax_amount, discount_amount, delivery_notes, payment_method, payment_status, cancellation_reason")
        .eq("id", order.id).limit(1));
      if (!record) throw new Error("الطلب غير موجود.");
      if (dialogRequest !== request || !session) return;

      if (mode === "order-edit") {
        const [captains, companies] = await Promise.all([
          collect(() => supabase.from("captains").select(captainColumns).eq("is_active", true).eq("is_available", true).eq("is_online", true)),
          collect(() => supabase.from("delivery_companies").select("id, company_name, city, admin_id, is_active"))
        ]);
        if (dialogRequest !== request || !session) return;
        const id = `<input type="hidden" name="id" value="${html(record.id)}"><input type="hidden" name="version" value="${html(record.updated_at)}">`;
        const canAssign = !record.captain_id && ["pending", "ready"].includes(record.status);
        const activeCompanies = new Set(companies.filter(company => company.is_active).map(company => company.id));
        const eligible = captains.filter(captain => captain.status !== "busy" &&
          (captain.is_verified || captain.verification_status === "approved") &&
          (!captain.delivery_company_id || activeCompanies.has(captain.delivery_company_id)) &&
          (!record.delivery_company_id || captain.delivery_company_id === record.delivery_company_id));
        const companyChoices = companies.filter(company => company.is_active && company.admin_id)
          .map(company => [company.id, company.company_name + " · " + company.city]);
        const assignment = select("نوع الإسناد", "assignee_kind", [["captain", "كابتن"], ["company", "شركة توصيل"]], "captain") +
          select("الكابتن", "captain_id", [["", "اختر كابتنًا"], ...eligible.map(captain => [captain.id, name(captain)])], "") +
          select("شركة التوصيل", "company_id", [["", "اختر شركة تعمل في نطاق الطلب"], ...companyChoices], "", "disabled");
        openDialog("إدارة الطلب #" + orderNumber(record),
          '<h3 class="delivery-subheading">تغيير الحالة</h3>' +
          editor("status", id + select("الحالة", "status", Object.entries(states), record.status, "required"), "حفظ الحالة") +
          (canAssign ? '<h3 class="delivery-subheading">إسناد للتوصيل</h3>' +
            editor("assign", id + assignment, "إسناد الطلب")
            : '<p class="dashboard-caption">يُتاح الإسناد للطلبات الجاهزة أو قيد الانتظار عند عدم تعيين كابتن.</p>'));
        return;
      }

      const [items, captains, companies] = await Promise.all([
        collect(() => supabase.from("order_items").select("id, product_name, product_price, quantity, total_price, selected_options, special_instructions").eq("order_id", record.id)),
        record.captain_id ? rows(supabase.from("captains").select(captainColumns).eq("id", record.captain_id)) : [],
        record.delivery_company_id ? rows(supabase.from("delivery_companies").select("company_name").eq("id", record.delivery_company_id)) : []
      ]);
      if (dialogRequest !== request || !session) return;
      const itemRows = items.map(item => `<tr><td><strong>${html(item.product_name)}</strong>
        <div>${html(readableOptions(item.selected_options))}</div><small>${html(item.special_instructions)}</small></td>
        <td>${format(item.quantity)}</td><td>${money(item.product_price)}</td><td>${money(item.total_price)}</td></tr>`).join("");
      const subtotal = Math.max(0, numeric(record.total_amount) - numeric(record.delivery_fee) - numeric(record.tax_amount) + numeric(record.discount_amount));
      openDialog("تفاصيل الطلب #" + orderNumber(record),
        detailList([
          ["الحالة", orderStatusLabel(record.status)], ["تاريخ الطلب", when(record.created_at)],
          ["العميل", record.client?.full_name], ["الهاتف", record.client_phone || record.client?.phone],
          ["المتجر", record.store?.name], ["عنوان العميل", record.delivery_address],
          ["ملاحظات التوصيل", record.delivery_notes], ["طريقة الدفع", paymentMethod[record.payment_method]],
          ["حالة الدفع", paymentStatus[record.payment_status]], ["الكابتن", captains[0] ? name(captains[0]) : null],
          ["شركة التوصيل", companies[0]?.company_name], ["سبب الإلغاء", record.cancellation_reason]
        ]) + `<h3 class="delivery-subheading">أصناف الفاتورة</h3><div class="table-responsive">
          <table class="delivery-admin-table"><thead><tr><th>الصنف</th><th>الكمية</th><th>سعر الوحدة</th><th>الإجمالي</th></tr></thead>
          <tbody>${itemRows || '<tr><td colspan="4">لا توجد أصناف مسجلة.</td></tr>'}</tbody></table></div>` +
        detailList([["قيمة المنتجات", money(subtotal)], ["الخصم", money(record.discount_amount)],
          ["رسوم التوصيل", money(record.delivery_fee)], ["الضريبة", money(record.tax_amount)], ["الإجمالي", money(record.total_amount)]]) +
        `<div class="table-actions delivery-dialog-actions"><button type="button" class="btn btn-primary btn-sm"
          data-print-app-order="${html(record.id)}">${invoiceActionLabel}</button></div>`);
    } catch (error) {
      if (dialogRequest === request) dialogMessage(error.message, true);
    }
  }

  async function openCompany(company = {}) {
    const request = Symbol();
    dialogRequest = request;
    openDialog("شركة توصيل", '<p class="dashboard-status" data-dialog-status role="status">جارٍ تحميل حسابات المسؤولين…</p>');
    try {
      const admins = await collect(() => supabase.from("profiles").select("id, full_name, email")
        .eq("role", "delivery_company_admin"));
      if (dialogRequest !== request || !session) return;
      const choices = [["", "بدون مسؤول"], ...admins.map(person => [person.id, person.full_name || person.email || person.id])];
      if (company.admin_id && !admins.some(person => person.id === company.admin_id)) choices.push([company.admin_id, "المسؤول الحالي"]);
      const id = `<input type="hidden" name="id" value="${html(company.id)}"><input type="hidden" name="version" value="${html(company.updated_at)}">`;
      openDialog(company.id ? "تعديل شركة توصيل" : "إضافة شركة توصيل", editor("company", id +
        field("الاسم بالعربية", "company_name", company.company_name, "text", "required") +
        field("الاسم بالإنجليزية", "company_name_en", company.company_name_en) +
        field("المحافظة", "governorate", company.governorate) +
        field("المدينة", "city", company.city, "text", "required") +
        field("العنوان", "address", company.address) +
        field("اسم المسؤول", "owner_name", company.owner_name) +
        field("بريد المسؤول", "owner_email", company.owner_email, "email") +
        field("هاتف المسؤول", "owner_phone", company.owner_phone, "tel") +
        field("مسار صورة المسؤول", "owner_image_path", company.owner_image_path) +
        field("خط العرض", "latitude", company.latitude, "number", 'min="-90" max="90" step="any"') +
        field("خط الطول", "longitude", company.longitude, "number", 'min="-180" max="180" step="any"') +
        field("العمولة (%)", "commission_rate", company.commission_rate ?? 0, "number", 'required min="0" max="100" step="0.01"') +
        select("حساب مسؤول الشركة", "admin_id", choices, company.admin_id || "") +
        select("الحالة", "is_active", [["true", "مفعّلة"], ["false", "معطّلة"]], company.is_active !== false)));
    } catch (error) {
      if (dialogRequest === request) dialogMessage(error.message, true);
    }
  }

  function openCompanySettlement(company) {
    dialogRequest = Symbol();
    pendingCompanySettlement = { companyId: company.id, requestId: crypto.randomUUID() };
    openDialog("تسجيل تسوية مدفوعة · " + company.company_name, editor("company-settlement",
      `<p class="full-width">يُسجّل هذا الإجراء تحويلًا سبق دفعه للشركة، ويُخطر مسؤولها بالمبلغ المسدّد.</p>` +
      field("المبلغ المدفوع (ج.م)", "amount", "", "number", 'required min="0.01" max="999999999999.99" step="0.01" inputmode="decimal"') +
      field("مرجع التحويل", "reference", "", "text", 'required maxlength="120" autocomplete="off"') +
      `<label class="full-width"><input type="checkbox" name="paid_confirmed" value="yes" required>
        أؤكد أن المبلغ دُفع بالفعل للشركة وأن المرجع يخص هذا التحويل.</label>`, "تأكيد تسجيل التسوية"));
  }

  function openZone(zone = {}) {
    dialogRequest = Symbol();
    const id = `<input type="hidden" name="id" value="${html(zone.id)}"><input type="hidden" name="version" value="${html(zone.updated_at)}">`;
    openDialog(zone.id ? "تعديل منطقة توصيل" : "إضافة منطقة توصيل", editor("zone", id +
      field("المحافظة", "governorate", zone.governorate, "text", "required") +
      field("المدينة (اختياري)", "city", zone.city) +
      field("الحي أو المنطقة (اختياري)", "area", zone.area) +
      field("رسوم الشحن (ج.م)", "fee", zone.fee, "number", 'required min="0" step="0.01"') +
      field("الحد الأدنى للطلب (ج.م)", "minimum_order_amount", zone.minimum_order_amount ?? 0, "number", 'required min="0" step="0.01"') +
      field("المدة المتوقعة بالدقائق", "estimated_minutes", zone.estimated_minutes, "number", 'min="1" step="1"') +
      select("الحالة", "is_active", [["true", "مفعّلة"], ["false", "معطّلة"]], zone.is_active !== false)));
  }

  async function matchingWrite(query, version) {
    if (version) query = query.eq("updated_at", version);
    const result = await response(query.select("id").maybeSingle());
    if (!result.data) throw new Error("تعذّر حفظ العملية. السجل تغيّر أو حسابك لا يملك الصلاحية.");
  }

  async function persist(table, payload, data) {
    const id = text(data, "id");
    if (id) await matchingWrite(supabase.from(table).update(payload).eq("id", id), text(data, "version"));
    else await matchingWrite(supabase.from(table).insert(payload));
  }

  async function saveCompany(data) {
    const payload = {
      company_name: text(data, "company_name"), company_name_en: optional(data, "company_name_en"),
      governorate: optional(data, "governorate"), city: text(data, "city"), address: optional(data, "address"),
      owner_name: optional(data, "owner_name"), owner_email: optional(data, "owner_email"),
      owner_phone: optional(data, "owner_phone"), owner_image_path: optional(data, "owner_image_path"),
      latitude: text(data, "latitude") ? decimal(data, "latitude") : null,
      longitude: text(data, "longitude") ? decimal(data, "longitude") : null,
      commission_rate: decimal(data, "commission_rate"), admin_id: optional(data, "admin_id"),
      is_active: text(data, "is_active") === "true"
    };
    if (!payload.company_name || !payload.city) throw new Error("أدخل اسم الشركة والمدينة.");
    await persist("delivery_companies", payload, data);
  }

  async function saveZone(data) {
    const payload = {
      governorate: text(data, "governorate"), city: optional(data, "city"), area: optional(data, "area"),
      fee: decimal(data, "fee"), minimum_order_amount: decimal(data, "minimum_order_amount"),
      estimated_minutes: text(data, "estimated_minutes") ? decimal(data, "estimated_minutes") : null,
      is_active: text(data, "is_active") === "true", updated_at: new Date().toISOString()
    };
    if (!payload.governorate) throw new Error("أدخل المحافظة.");
    if (payload.area && !payload.city) throw new Error("اختر المدينة قبل إدخال منطقة أو حي.");
    await persist("delivery_zone_pricing", payload, data);
  }

  async function saveOrder(action, data) {
    const params = { p_order_id: text(data, "id"), p_expected_updated_at: optional(data, "version") };
    if (action === "status") params.p_status = text(data, "status");
    else {
      const kind = text(data, "assignee_kind");
      const id = text(data, kind + "_id");
      if (!id) throw new Error(kind === "company" ? "اختر شركة التوصيل." : "اختر الكابتن.");
      if (kind === "company") params.p_company_id = id;
      else params.p_captain_id = id;
    }
    await response(supabase.rpc("admin_manage_delivery_order", params));
    if (action === "status" && typeof loadInventory === "function") {
      loadInventory().catch(error => console.warn("تعذّر تحديث المخزون بعد تغيير حالة الطلب", error));
    }
  }

  async function saveCompanySettlement(data) {
    const amountText = text(data, "amount");
    const amount = Number(amountText);
    const reference = text(data, "reference");
    if (!pendingCompanySettlement || text(data, "paid_confirmed") !== "yes") {
      throw new Error("أكّد أن التسوية دُفعت بالفعل قبل تسجيلها.");
    }
    if (!/^\d+(?:\.\d{1,2})?$/.test(amountText) || amount <= 0 || amount >= 1e12) {
      throw new Error("أدخل مبلغًا بالجنيه المصري ضمن النطاق المسموح وبخانتين عشريتين على الأكثر.");
    }
    if (!reference || reference.length > 120) throw new Error("أدخل مرجع التحويل كما يظهر في إيصال الدفع.");
    const { companyId, requestId } = pendingCompanySettlement;
    const { data: settlement } = await response(supabase.rpc("admin_record_delivery_company_settlement", {
      p_company_id: companyId, p_amount: amount, p_request_id: requestId, p_reference: reference
    }));
    if (settlement?.success === false) throw new Error(settlement.error || "تعذّر تسجيل التسوية.");
  }

  async function handleEditor(event) {
    const form = event.target.closest("form[data-dialog-action]");
    if (!form) return;
    event.preventDefault();
    if (!session || dialogBusy || !form.reportValidity()) return;
    const activeSession = session;
    const remoteView = activeView;
    const action = form.dataset.dialogAction;
    const data = new FormData(form);
    const submit = form.querySelector('[type="submit"]');
    dialogBusy = true;
    submit.disabled = true;
    dialogMessage("جارٍ الحفظ…");
    try {
      if (action === "company") await saveCompany(data);
      else if (action === "company-settlement") await saveCompanySettlement(data);
      else if (action === "zone") await saveZone(data);
      else if (action === "delete") {
        const { table, record } = pendingRemoval;
        await matchingWrite(supabase.from(table).delete().eq("id", record.id), record.updated_at);
      } else await saveOrder(action, data);
      if (activeSession !== session) return;
      if (remoteView?.key === "orders") refreshPendingOrders();
      $("adminDeliveryDialog").close();
      if (await load(remoteView)) {
        const message = action === "delete" ? "تم الحذف."
          : action === "company-settlement" ? "تم تسجيل التسوية المدفوعة." : "تم الحفظ.";
        alertFor(remoteView, message);
      }
    } catch (error) {
      if (activeSession === session) dialogMessage(error.message, true);
    } finally {
      dialogBusy = false;
      submit.disabled = false;
    }
  }

  async function handleViewAction(view, event) {
    const button = event.target.closest("[data-delivery-action]");
    if (!button || !session || dialogBusy) return;
    const { deliveryAction: action, record: id } = button.dataset;
    const record = view.data?.list.find(item => item.id === id);
    const companyView = view.key === "companies";
    if (action === "refresh") {
      view.page = 0;
      await load(view);
    } else if (action === "previous" || action === "next") {
      view.page += action === "next" ? 1 : -1;
      await load(view);
    } else if (action === "export") exportCaptains(view);
    else if (action === "print") printCaptains(view);
    else if (action === "order-print") await printAppOrderInvoice(id);
    else if (action === "details" || action === "order-edit") {
      if (record) await openOrder(record, action);
    } else if (action === "settlement" && companyView && record) {
      openCompanySettlement(record);
    } else if (action === "new" || action === "edit") {
      if (action === "edit" && !record) return;
      if (companyView) await openCompany(record);
      else openZone(record);
    } else if (action === "delete" && record) {
      const ordersView = view.key === "orders";
      pendingRemoval = { table: ordersView ? "orders" : companyView ? "delivery_companies" : "delivery_zone_pricing", record };
      const label = ordersView ? "#" + orderNumber(record)
        : record.company_name || [record.governorate, record.city, record.area].filter(Boolean).join(" / ");
      const title = ordersView ? "حذف طلب" : companyView ? "حذف شركة" : "حذف منطقة";
      openDialog(title, editor("delete", `<p>حذف «${html(label)}»؟</p>`, "تأكيد الحذف"));
    } else if (action === "toggle" && record && !view.writing) {
      const activeSession = session;
      view.writing = true;
      button.disabled = true;
      try {
        await matchingWrite(supabase.from("delivery_companies").update({ is_active: !record.is_active })
          .eq("id", record.id), record.updated_at);
        if (activeSession === session && await load(view)) alertFor(view, record.is_active ? "تم تعطيل الشركة." : "تم تفعيل الشركة.");
      } catch (error) {
        if (activeSession === session) alertFor(view, error.message, true);
      } finally {
        view.writing = false;
        button.disabled = false;
      }
    }
  }

  const viewHandlers = {
    orders: [loadOrders, renderOrders], companies: [loadCompanies, renderCompanies],
    captains: [loadCaptains, renderCaptains], zones: [loadZones, renderZones]
  };

  async function load(view) {
    if (!view || !session) return false;
    view.request?.abort();
    const request = new AbortController();
    view.request = request;
    alertFor(view, "جارٍ تحميل البيانات…");
    view.node.setAttribute("aria-busy", "true");
    try {
      const [fetchData, render] = viewHandlers[view.key];
      const data = await fetchData(view, request.signal);
      if (view.request !== request || !session) return false;
      if (view.key === "orders" && view.page > 0 && !data.list.length) {
        view.page = Math.max(0, Math.ceil(data.count / pageSize) - 1);
        return await load(view);
      }
      view.data = data;
      render(view, data);
      alertFor(view, "");
      return true;
    } catch (error) {
      if (view.request === request) alertFor(view, error.message, true);
      return false;
    } finally {
      if (view.request === request) {
        view.request = null;
        view.node.setAttribute("aria-busy", "false");
      }
    }
  }

  function setSession(id) {
    if (session === (id || null)) return;
    stopLiveOrders();
    session = id || null;
    activeView = null;
    dialogRequest = null;
    pendingCompanySettlement = null;
    invoiceRequest = null;
    document.body.classList.remove("order-invoice-printing");
    const dialog = $("adminDeliveryDialog");
    if (dialog.open) dialog.close();
    $("adminDeliveryDialogBody").replaceChildren();
    const printArea = $("adminDeliveryPrint");
    delete printArea.dataset.paperSize;
    printArea.replaceChildren();
    for (const view of Object.values(views)) {
      view.request?.abort();
      view.request = null;
      view.data = null;
      view.page = 0;
      view.form?.reset();
      if (view.key === "captains") view.form.elements.captain.replaceChildren(new Option("كل الكباتن", ""));
      view.node.querySelector("[data-delivery-rows]").replaceChildren();
      view.node.querySelector(".dashboard-stats")?.replaceChildren();
      alertFor(view, "");
    }
    if (session) startLiveOrders().catch(error => console.warn("تعذّر متابعة الطلبات الجديدة", error));
  }

  function show(tab) {
    const view = views[tab];
    if (!session || activeView === view) return;
    activeView = view;
    if (view) load(view);
  }

  let initialized = false;

  function init(connection) {
    supabase = connection;
    if (initialized) return;
    initialized = true;
    for (const node of document.querySelectorAll("[data-delivery-view]")) {
      const view = views[node.id] = { node, key: node.dataset.deliveryView, form: node.querySelector("form"), page: 0 };
      node.addEventListener("click", event => handleViewAction(view, event));
      view.form?.addEventListener("submit", event => {
        event.preventDefault();
        view.page = 0;
        load(view);
      });
      if (view.key === "orders") {
        view.form.elements.status.insertAdjacentHTML("beforeend", options(Object.entries(states)));
      }
    }
    const dialog = $("adminDeliveryDialog");
    dialog.addEventListener("click", event => {
      if (event.target.closest("[data-close-delivery-dialog]") && !dialogBusy) dialog.close();
      const printButton = event.target.closest("[data-print-app-order]");
      if (printButton) printAppOrderInvoice(printButton.dataset.printAppOrder);
    });
    dialog.addEventListener("submit", handleEditor);
    dialog.addEventListener("change", event => {
      if (event.target.name !== "assignee_kind") return;
      const { captain_id, company_id } = event.target.form.elements;
      captain_id.disabled = event.target.value !== "captain";
      company_id.disabled = event.target.value !== "company";
    });
    dialog.addEventListener("cancel", event => { if (dialogBusy) event.preventDefault(); });
    dialog.addEventListener("close", () => {
      dialogRequest = null;
      pendingRemoval = null;
      pendingCompanySettlement = null;
      $("adminDeliveryDialogBody").replaceChildren();
    });
    $("adminOrderToast")?.addEventListener("click", event => {
      if (!visibleNotification) return;
      if (event.target.closest("[data-order-toast-open]")) openAdminNotification(visibleNotification);
      else if (event.target.closest("[data-order-toast-invoice]")) {
        const orderId = visibleNotification.data?.order_id;
        if (isRecordId(orderId)) {
          markAdminNotificationRead(visibleNotification);
          printAppOrderInvoice(orderId);
        }
      } else if (event.target.closest("[data-order-toast-close]")) closeAdminNotification(liveOrdersSession);
    });
    document.addEventListener("pointerdown", activateOrderAudio);
    document.addEventListener("keydown", activateOrderAudio);
  }

  window.AdminOrdersDelivery = { init, setSession, show, printAppOrderInvoice };
})();
