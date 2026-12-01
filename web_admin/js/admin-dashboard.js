(() => {
  "use strict";

  const $ = id => document.getElementById(id);
  const integer = new Intl.NumberFormat("ar-EG");
  const amount = new Intl.NumberFormat("ar-EG", { maximumFractionDigits: 2 });
  const compact = new Intl.NumberFormat("ar-EG", { notation: "compact", maximumFractionDigits: 1 });
  const monthLabel = new Intl.DateTimeFormat("ar-EG", { month: "short", timeZone: "UTC" });
  const cairoCalendar = new Intl.DateTimeFormat("en-CA", {
    timeZone: "Africa/Cairo", year: "numeric", month: "2-digit", day: "2-digit"
  });
  const fullDate = new Intl.DateTimeFormat("ar-EG", {
    timeZone: "Africa/Cairo", dateStyle: "medium", timeStyle: "short"
  });
  const relativeTime = new Intl.RelativeTimeFormat("ar-EG", { numeric: "auto", style: "short" });
  const percentage = new Intl.NumberFormat("ar-EG", { style: "percent", maximumFractionDigits: 0 });
  const dayMs = 24 * 60 * 60 * 1000;
  const colors = ["#2077a8", "#39875d", "#8756b4", "#be7141", "#288286"];
  const roleLabels = new Map([
    ["client", "عميل"], ["merchant", "تاجر"], ["captain", "كابتن"], ["admin", "مسؤول"],
    ["delivery_company_admin", "مسؤول شركة توصيل"]
  ]);
  const chartRoles = ["client", "merchant", "captain", "admin"];
  const orderStates = new Map([
    ["pending", ["في الانتظار", "#be7141"]],
    ["confirmed", ["تم التأكيد", "#8756b4"]],
    ["processing", ["قيد المعالجة", "#236ea0"]],
    ["preparing", ["قيد التحضير", "#288286"]],
    ["ready", ["جاهز للاستلام", "#397688"]],
    ["assigned", ["تم تعيين كابتن", "#58708a"]],
    ["picked_up", ["تم الاستلام", "#58708a"]],
    ["in_transit", ["في الطريق", "#2077a8"]],
    ["out_for_delivery", ["خرج للتوصيل", "#2077a8"]],
    ["delivered", ["تم التوصيل", "#39875d"]],
    ["cancelled", ["ملغي", "#ad4046"]],
    ["rejected", ["مرفوض", "#ad4046"]]
  ]);

  const views = {
    dashboard: { outputs: ["dashboardStats", "dashboardOrderStatus", "dashboardUserRoles", "dashboardRecentOrders", "dashboardRecentUsers"] },
    analytics: { outputs: ["analyticsStats", "analyticsMonthlySales", "analyticsCategories", "analyticsRecentOrders"] }
  };
  let client;
  let sessionId;
  let activeTab;
  let selectedPeriod = "all";

  const money = number => `${amount.format(number)} ج.م`;
  const value = number => Number(number) || 0;
  const total = rows => rows.reduce((sum, row) => sum + value(row.total_amount), 0);
  const escape = text => String(text ?? "").replace(/[&<>"']/g, char => ({
    "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;"
  })[char]);
  const empty = (message = "لا توجد بيانات") => `<p class="dashboard-empty">${message}</p>`;

  function cairoParts(date) {
    const parts = Object.fromEntries(cairoCalendar.formatToParts(date).map(part => [part.type, part.value]));
    return [Number(parts.year), Number(parts.month), Number(parts.day)];
  }

  function cairoDateKey(date) {
    const [year, month, day] = cairoParts(date);
    return `${year}-${String(month).padStart(2, "0")}-${String(day).padStart(2, "0")}`;
  }

  function cairoBoundary(calendarDate) {
    const isoDay = calendarDate.toISOString().slice(0, 10);
    const utcMinute = calendarDate.getTime() / 60000;
    let low = utcMinute - 16 * 60;
    let high = utcMinute + 16 * 60;
    // Find the first minute on that Cairo date, including dates with a DST change at midnight.
    while (low < high) {
      const probe = Math.floor((low + high) / 2);
      if (cairoDateKey(new Date(probe * 60000)) < isoDay) low = probe + 1;
      else high = probe;
    }
    return new Date(low * 60000);
  }

  function periodBounds(period, now = new Date()) {
    const [year, month, day] = cairoParts(now);
    const boundary = (y, m, d) => cairoBoundary(new Date(Date.UTC(y, m, d)));
    switch (period) {
      case "today":
        return { start: boundary(year, month - 1, day), previous: boundary(year, month - 1, day - 1) };
      case "week":
        return { start: new Date(now - 7 * dayMs), previous: new Date(now - 14 * dayMs) };
      case "month":
        return { start: boundary(year, month - 1, 1), previous: boundary(year, month - 2, 1) };
      case "year":
        return { start: boundary(year, 0, 1), previous: boundary(year - 1, 0, 1) };
      default:
        return { start: null, previous: null };
    }
  }

  async function collect(table, columns, signal, filter = query => query) {
    const rows = [];
    const pageSize = 500;
    let after;
    do {
      let query = filter(client.from(table).select(columns)).order("id").limit(pageSize);
      if (after) query = query.gt("id", after);
      const page = await read(query, signal);
      rows.push(...page);
      if (page.length < pageSize) return rows;
      after = page[page.length - 1].id;
    } while (!signal.aborted);
    return rows;
  }

  async function read(query, signal) {
    const { data, error } = await query.abortSignal(signal);
    if (error) throw error;
    return data || [];
  }

  async function count(table, signal, filter = query => query) {
    const query = filter(client.from(table).select("id", { count: "exact", head: true }));
    const { count: result, error } = await query.abortSignal(signal);
    if (error) throw error;
    return result ?? 0;
  }

  function latest(table, columns, signal) {
    return read(client.from(table).select(columns)
      .order("created_at", { ascending: false }).order("id", { ascending: false }).limit(5), signal);
  }

  const orderColumns = "id, order_number, status, total_amount, created_at";

  async function fetchDashboard(period, signal) {
    const { start, previous } = periodBounds(period);
    const dateFilter = query => previous ? query.gte("created_at", previous.toISOString()) : query;
    const [orders, users, products, recentOrders, recentUsers] = await Promise.all([
      collect("orders", "id, status, total_amount, created_at", signal, dateFilter),
      collect("profiles", "id, role, created_at", signal, dateFilter),
      count("products", signal, query => query.eq("is_active", true).eq("in_stock", true)),
      latest("orders", orderColumns, signal),
      latest("profiles", "id, full_name, role, created_at", signal)
    ]);
    const splitPeriod = rows => start
      ? [rows.filter(row => new Date(row.created_at) >= start), rows.filter(row => new Date(row.created_at) < start)]
      : [rows, []];
    const [currentOrders, previousOrders] = splitPeriod(orders);
    const [currentUsers, previousUsers] = splitPeriod(users);
    const trend = (current, prior) => {
      if (!start) return null;
      if (prior === 0) return current > 0 ? 1 : 0;
      return (current - prior) / prior;
    };
    const sales = total(currentOrders);
    const stats = [
      ["المستخدمون", integer.format(currentUsers.length), "users", trend(currentUsers.length, previousUsers.length)],
      ["المنتجات", integer.format(products), "box-open"],
      ["الطلبات", integer.format(currentOrders.length), "cart-shopping", trend(currentOrders.length, previousOrders.length)],
      ["الإيرادات", money(sales), "arrow-trend-up", trend(sales, total(previousOrders))]
    ];
    const ordersByStatus = new Map();
    for (const order of currentOrders) {
      const status = order.status || "pending";
      ordersByStatus.set(status, (ordersByStatus.get(status) || 0) + 1);
    }
    const statusData = Array.from(ordersByStatus, ([name, count]) => {
      const [label, color] = orderStates.get(name) || [name, "#58708a"];
      return { label, count, color };
    }).sort((a, b) => b.count - a.count);
    const roles = new Map(chartRoles.map(role => [role, 0]));
    for (const user of currentUsers) {
      const role = roles.has(user.role) ? user.role : "client";
      roles.set(role, roles.get(role) + 1);
    }
    const roleData = Array.from(roles, ([role, count], i) => ({ label: roleLabels.get(role), count, color: colors[i] }));
    return { stats, statusData, roleData, recentOrders, recentUsers };
  }

  async function fetchAnalytics(signal) {
    const [delivered, orders, users, products, recentOrders] = await Promise.all([
      collect("orders", "id, total_amount, created_at", signal, query => query.eq("status", "delivered")),
      count("orders", signal),
      count("profiles", signal),
      collect("products", "id, category_id", signal, query => query.not("category_id", "is", null)),
      latest("orders", orderColumns, signal)
    ]);
    const revenue = total(delivered);
    const average = delivered.length ? revenue / delivered.length : 0;
    const [year, month] = cairoParts(new Date());
    const months = Array.from({ length: 12 }, (_, index) => {
      const date = new Date(Date.UTC(year, month - 12 + index, 1));
      return {
        key: date.toISOString().slice(0, 7),
        label: monthLabel.format(date),
        count: 0
      };
    });
    const monthMap = new Map(months.map(entry => [entry.key, entry]));
    for (const order of delivered) {
      if (!order.created_at) continue;
      const entry = monthMap.get(cairoDateKey(new Date(order.created_at)).slice(0, 7));
      if (entry) entry.count += value(order.total_amount);
    }
    const categories = new Map();
    for (const product of products) categories.set(product.category_id, (categories.get(product.category_id) || 0) + 1);
    const topCategories = Array.from(categories)
      .sort(([idA, countA], [idB, countB]) => countB - countA || idA.localeCompare(idB))
      .slice(0, 5);
    const names = topCategories.length
      ? await read(client.from("categories").select("id, name").in("id", topCategories.map(([id]) => id)), signal)
      : [];
    const namesById = new Map(names.map(category => [category.id, category.name]));
    const categoryData = topCategories.map(([id, count], i) => ({
      label: namesById.get(id) || "غير معروف", count, color: colors[i]
    }));
    const stats = [
      ["إجمالي المبيعات", money(revenue), "coins"],
      ["عدد الطلبات", integer.format(orders), "cart-shopping"],
      ["إجمالي المستخدمين", integer.format(users), "users"],
      ["متوسط الطلب", money(average), "arrow-trend-up"]
    ];
    return { stats, revenue, orders, users, average, months, categoryData, recentOrders };
  }

  function renderStats(id, stats) {
    $(id).innerHTML = stats.map(([label, value, icon, trend]) => {
      const badge = trend == null ? "" : `<span class="dashboard-trend${trend < 0 ? " is-negative" : ""}" title="مقارنة بالفترة السابقة">
        ${trend > 0 ? "+" : ""}${percentage.format(trend)}
      </span>`;
      return `<article class="card dashboard-stat">
        <div class="dashboard-stat-top">
          <span class="dashboard-stat-icon"><i class="fa-solid fa-${icon}" aria-hidden="true"></i></span>${badge}
        </div>
        <h2>${label}</h2><strong>${value}</strong>
      </article>`;
    }).join("");
  }

  function renderBars(id, entries) {
    const max = entries[0]?.count || 0;
    $(id).innerHTML = max ? `<ul class="dashboard-bars">${entries.map(entry => `<li>
      <div class="dashboard-bar-label"><span>${escape(entry.label)}</span><strong>${integer.format(entry.count)}</strong></div>
      <div class="dashboard-progress" aria-hidden="true">
        <span style="width:${entry.count / max * 100}%;background:${entry.color}"></span>
      </div>
    </li>`).join("")}</ul>` : empty("لا توجد طلبات في هذه الفترة");
  }

  function renderDonut(id, entries, message) {
    const total = entries.reduce((sum, entry) => sum + entry.count, 0);
    if (!total) {
      $(id).innerHTML = empty(message);
      return;
    }
    let from = 0;
    const segments = entries.filter(entry => entry.count > 0).map(entry => {
      const to = from + entry.count / total * 100;
      const segment = `${entry.color} ${from}% ${to}%`;
      from = to;
      return segment;
    });
    const legend = entries.map(entry => `<li>
      <span><i class="dashboard-dot" aria-hidden="true" style="background:${entry.color}"></i>${escape(entry.label)}</span>
      <strong>${integer.format(entry.count)} · ${percentage.format(entry.count / total)}</strong>
    </li>`).join("");
    $(id).innerHTML = `<div class="dashboard-donut-wrap">
      <div class="dashboard-donut" aria-hidden="true" style="background:conic-gradient(${segments.join(",")})">
        <strong>${integer.format(total)}</strong>
      </div>
      <ul class="dashboard-legend">${legend}</ul>
    </div>`;
  }

  function historyTime(timestamp) {
    if (!timestamp) return "—";
    const date = new Date(timestamp);
    if (!Number.isFinite(date.getTime())) return "—";
    const minutes = Math.max(0, Math.floor((Date.now() - date) / 60000));
    const elapsed = minutes < 60 ? relativeTime.format(-minutes, "minute")
      : minutes < 1440 ? relativeTime.format(-Math.floor(minutes / 60), "hour")
      : relativeTime.format(-Math.floor(minutes / 1440), "day");
    return `<time datetime="${date.toISOString()}" title="${escape(fullDate.format(date))}">${escape(elapsed)}</time>`;
  }

  function dashboardTable(headers, rows, message) {
    if (!rows.length) return empty(message);
    return `<div class="table-responsive"><table class="dashboard-table">
      <thead><tr>${headers.map(header => `<th scope="col">${header}</th>`).join("")}</tr></thead>
      <tbody>${rows.map(row => `<tr>${row.map(cell => `<td>${cell}</td>`).join("")}</tr>`).join("")}</tbody>
    </table></div>`;
  }

  function renderOrders(id, orders) {
    const rows = orders.map(order => {
      const [status, color] = orderStates.get(order.status) || [order.status || "في الانتظار", "#58708a"];
      const number = order.order_number ?? String(order.id).slice(0, 8).toUpperCase();
      return [
        `<bdi dir="ltr">#${escape(number)}</bdi>`,
        `<span style="color:${color}">${escape(status)}</span>`,
        money(value(order.total_amount)),
        historyTime(order.created_at)
      ];
    });
    $(id).innerHTML = dashboardTable(["الطلب", "الحالة", "المبلغ", "الوقت"], rows, "لا توجد طلبات حتى الآن");
  }

  function renderDashboard(data) {
    renderStats("dashboardStats", data.stats);
    renderBars("dashboardOrderStatus", data.statusData);
    renderDonut("dashboardUserRoles", data.roleData, "لا يوجد مستخدمون في هذه الفترة");
    renderOrders("dashboardRecentOrders", data.recentOrders);
    $("dashboardRecentUsers").innerHTML = dashboardTable(["الاسم", "الدور", "التسجيل"], data.recentUsers.map(user => [
      escape(user.full_name || "بدون اسم"),
      escape(roleLabels.get(user.role) || user.role || "—"),
      historyTime(user.created_at)
    ]), "لا يوجد مستخدمون حتى الآن");
  }

  function drawMonthlyChart() {
    const canvas = $("monthlySalesCanvas");
    const months = views.analytics.data?.months;
    if (!canvas?.clientWidth || !months) return;
    const ctx = canvas.getContext("2d");
    if (!ctx) return;
    const width = canvas.clientWidth;
    const height = canvas.clientHeight;
    const scale = window.devicePixelRatio || 1;
    canvas.width = Math.round(width * scale);
    canvas.height = Math.round(height * scale);
    ctx.scale(scale, scale);

    const left = 15;
    const right = width - 53;
    const top = 15;
    const bottom = height - 31;
    const lower = Math.min(0, ...months.map(month => month.count));
    const upper = Math.max(0, ...months.map(month => month.count));
    const size = upper - lower || 1;
    const x = index => right - (right - left) * index / (months.length - 1);
    const y = value => bottom - (value - lower) * (bottom - top) / size;

    ctx.font = "11px Cairo, sans-serif";
    ctx.fillStyle = "#506e84";
    ctx.textAlign = "right";
    ctx.strokeStyle = "#dce8ef";
    for (let index = 0; index <= 4; index++) {
      const tick = lower + size * index / 4;
      const at = y(tick);
      ctx.beginPath();
      ctx.moveTo(left, at);
      ctx.lineTo(right, at);
      ctx.stroke();
      ctx.fillText(compact.format(tick), width - 4, at + 3);
    }

    ctx.beginPath();
    for (const [index, month] of months.entries()) {
      if (index === 0) ctx.moveTo(x(index), y(month.count));
      else ctx.lineTo(x(index), y(month.count));
    }
    ctx.lineWidth = 2;
    ctx.strokeStyle = "#2077a8";
    ctx.stroke();
    ctx.lineTo(left, y(0));
    ctx.lineTo(right, y(0));
    ctx.closePath();
    const fill = ctx.createLinearGradient(0, top, 0, bottom);
    fill.addColorStop(0, "#4eaad855");
    fill.addColorStop(1, "#4eaad80a");
    ctx.fillStyle = fill;
    ctx.fill();

    ctx.textAlign = "center";
    for (const [index, month] of months.entries()) {
      ctx.beginPath();
      ctx.arc(x(index), y(month.count), 2.75, 0, 2 * Math.PI);
      ctx.fillStyle = "#2077a8";
      ctx.fill();
      if (index % (width < 430 ? 3 : 2) === 0 || index === months.length - 1) {
        ctx.fillStyle = "#506e84";
        ctx.fillText(month.label, x(index), bottom + 21);
      }
    }
  }

  function renderAnalytics(data) {
    renderStats("analyticsStats", data.stats);
    const values = dashboardTable(["الشهر", "المبيعات"], data.months.map(month => [
      escape(month.label), money(month.count)
    ]), "لا توجد بيانات");
    const chart = data.months.some(month => month.count !== 0)
      ? '<canvas id="monthlySalesCanvas" class="dashboard-chart" role="img" aria-label="رسم المبيعات الشهرية"></canvas>'
      : empty("لا توجد بيانات مبيعات خلال آخر 12 شهرًا");
    $("analyticsMonthlySales").innerHTML = `${chart}<details class="dashboard-chart-values">
      <summary>عرض قيم الأشهر</summary>${values}
    </details>`;
    renderDonut("analyticsCategories", data.categoryData, "لا توجد منتجات مصنفة حتى الآن");
    renderOrders("analyticsRecentOrders", data.recentOrders);
    drawMonthlyChart();
  }

  function exportAnalytics() {
    const data = views.analytics.data;
    if (!sessionId || !data) return;
    const rows = [
      ["التحليلات", cairoDateKey(new Date())],
      [],
      ["الإحصائيات العامة", "القيمة"],
      ["إجمالي المبيعات", data.revenue],
      ["عدد الطلبات", data.orders],
      ["إجمالي المستخدمين", data.users],
      ["متوسط الطلب", data.average],
      [],
      ["الشهر", "المبيعات"],
      ...data.months.map(month => [month.key, month.count]),
      [],
      ["الفئة", "عدد المنتجات"],
      ...data.categoryData.map(category => [category.label, category.count])
    ];
    const csv = rows.map(row => row.map(cell => {
      let text = String(cell);
      if (typeof cell === "string" && /^(?:\s*[=+\-@]|[\t\r\n])/.test(text)) text = "'" + text;
      return '"' + text.replaceAll('"', '""') + '"';
    }).join(",")).join("\r\n");
    const url = URL.createObjectURL(new Blob(["\ufeff", csv], { type: "text/csv;charset=utf-8" }));
    const link = document.createElement("a");
    link.href = url;
    link.download = `analytics-${cairoDateKey(new Date())}.csv`;
    document.body.append(link);
    link.click();
    link.remove();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
  }

  function clearView(name) {
    const view = views[name];
    view.request?.abort();
    view.request = null;
    view.data = null;
    $(name + "Content").hidden = true;
    $(name + "Status").textContent = "";
    for (const id of view.outputs) $(id).replaceChildren();
  }

  function refreshPeriodButtons() {
    for (const button of document.querySelectorAll("[data-dashboard-period]")) {
      button.setAttribute("aria-pressed", String(button.dataset.dashboardPeriod === selectedPeriod));
    }
  }

  async function load(name) {
    if (!sessionId) return;
    const view = views[name];
    view.request?.abort();
    const request = new AbortController();
    view.request = request;
    const status = $(name + "Status");
    const content = $(name + "Content");
    content.hidden = true;
    status.dataset.error = "false";
    status.textContent = "جارٍ تحميل البيانات…";
    if (name === "analytics") $("exportAnalytics").disabled = true;
    try {
      const data = name === "dashboard"
        ? await fetchDashboard(selectedPeriod, request.signal)
        : await fetchAnalytics(request.signal);
      if (view.request !== request) return;
      view.data = data;
      content.hidden = false;
      if (name === "dashboard") renderDashboard(data);
      else {
        renderAnalytics(data);
        $("exportAnalytics").disabled = false;
      }
      status.textContent = "";
    } catch (error) {
      if (view.request !== request) return;
      view.data = null;
      content.hidden = true;
      status.dataset.error = "true";
      status.textContent = "تعذّر تحميل البيانات. اضغط «تحديث البيانات» للمحاولة مجددًا.";
      console.error("Admin analytics request failed:", error);
    } finally {
      if (view.request === request) view.request = null;
    }
  }

  function setSession(id) {
    if ((id || null) === sessionId) return;
    sessionId = id || null;
    activeTab = null;
    selectedPeriod = "all";
    refreshPeriodButtons();
    for (const name of Object.keys(views)) clearView(name);
    $("exportAnalytics").disabled = true;
  }

  function show(tab) {
    if (!sessionId || tab === activeTab) return;
    activeTab = tab;
    if (tab === "dashboardTab") load("dashboard");
    if (tab === "analyticsTab") load("analytics");
  }

  let initialized = false;

  function init(connection) {
    client = connection;
    if (initialized) return;
    initialized = true;
    $("refreshDashboard").addEventListener("click", () => load("dashboard"));
    $("refreshAnalytics").addEventListener("click", () => load("analytics"));
    $("exportAnalytics").addEventListener("click", exportAnalytics);
    for (const button of document.querySelectorAll("[data-dashboard-period]")) {
      button.addEventListener("click", () => {
        if (selectedPeriod === button.dataset.dashboardPeriod) return;
        selectedPeriod = button.dataset.dashboardPeriod;
        refreshPeriodButtons();
        load("dashboard");
      });
    }
    if ("ResizeObserver" in window) {
      const chartResize = new ResizeObserver(drawMonthlyChart);
      chartResize.observe($("analyticsMonthlySales"));
    } else window.addEventListener("resize", drawMonthlyChart);
  }

  window.AdminDashboard = { init, setSession, show };
})();
