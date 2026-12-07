(() => {
  "use strict";

  const $ = id => document.getElementById(id);
  const e = value => escapeHtml(value ?? "");
  const number = new Intl.NumberFormat("ar-EG", { maximumFractionDigits: 2 });
  const date = new Intl.DateTimeFormat("ar-EG", { dateStyle: "medium", timeStyle: "short", timeZone: "Africa/Cairo" });
  const amount = value => number.format(Number(value) || 0);
  const money = value => amount(value) + " ج.م";
  const when = value => value && Number.isFinite(Date.parse(value)) ? date.format(new Date(value)) : "—";
  const text = (form, key) => String(form.get(key) ?? "").trim();
  const optional = (form, key) => text(form, key) || null;
  const decimal = (form, key) => Number(text(form, key));
  const flag = (form, key) => text(form, key) === "true";
  const yesNo = [["true", "نعم"], ["false", "لا"]];
  const roles = {
    client: "عميل", merchant: "تاجر", captain: "كابتن", admin: "أدمن", delivery_company_admin: "مسؤول شركة توصيل"
  };
  const review = { pending: "قيد المراجعة", approved: "معتمد", rejected: "مرفوض" };
  const walletStatuses = { pending: "قيد المراجعة", approved: "مقبول", rejected: "مرفوض" };
  const wallets = {
    store: { owner: "store_id", entities: "stores", label: "name", topups: "store_wallet_topups", wallets: "store_wallets", bucket: "wallet_receipts" },
    company: { owner: "company_id", entities: "delivery_companies", label: "company_name", topups: "delivery_company_wallet_topups", wallets: "delivery_company_wallets", bucket: "delivery_wallet_receipts" }
  };
  const pageSize = 25;
  const views = {};
  let supabase;
  let session;
  let activeView;
  let dialogState;
  let saving = false;

  function safeUrl(url) {
    try {
      const parsed = new URL(url);
      return ["https:", "http:"].includes(parsed.protocol) ? parsed.href : "";
    } catch {
      return "";
    }
  }

  function thumb(url) {
    const href = safeUrl(url);
    return href ? `<img class="catalog-thumb" src="${e(href)}" alt="" loading="lazy">` : "";
  }

  async function result(query, signal) {
    const response = await (signal ? query.abortSignal(signal) : query);
    if (response.error) throw new Error(response.error.message);
    return response;
  }

  async function rows(query, signal) {
    return (await result(query, signal)).data || [];
  }

  async function collect(build, signal) {
    const data = [];
    const size = 500;
    let cursor;
    for (;;) {
      let query = build().order("id").limit(size);
      if (cursor != null) query = query.gt("id", cursor);
      const page = await rows(query, signal);
      data.push(...page);
      if (page.length < size) return data;
      cursor = page[page.length - 1].id;
    }
  }

  const lookup = (table, columns, signal) => collect(() => supabase.from(table).select(columns), signal);

  async function rpc(name, parameters) {
    const { data } = await result(supabase.rpc(name, parameters));
    if (data?.success !== true) {
      const messages = { already_processed: "سبق البت في طلب الشحن.", not_found: "السجل غير موجود.", forbidden: "هذا الإجراء متاح للأدمن فقط." };
      throw new Error(messages[data?.error] || data?.error || "لم يؤكد الخادم تنفيذ الإجراء.");
    }
    return data;
  }

  async function write(query, version) {
    if (version) query = query.eq("updated_at", version);
    const response = await result(query.select("id").maybeSingle());
    if (!response.data) throw new Error("السجل تغيّر أو لا تملك صلاحية تعديله. حدّث القائمة ثم أعد المحاولة.");
    return response.data;
  }

  function options(entries, selected = "") {
    return entries.map(([value, label]) => `<option value="${e(value)}"${String(value) === String(selected) ? " selected" : ""}>${e(label)}</option>`).join("");
  }

  function refill(select, title, entries) {
    const previous = select.value;
    select.innerHTML = options([["", title], ...entries], previous);
    if (![...select.options].some(option => option.value === previous)) select.value = "";
  }

  function field(label, name, value, type = "text", attributes = "") {
    return `<label class="form-group">${label}<input type="${type}" name="${name}" value="${e(value)}" ${attributes}></label>`;
  }

  function textarea(label, name, value, attributes = "") {
    return `<label class="form-group full-width">${label}<textarea rows="3" name="${name}" ${attributes}>${e(value)}</textarea></label>`;
  }

  function select(label, name, entries, value = "", attributes = "") {
    return `<label class="form-group">${label}<select name="${name}" ${attributes}>${options(entries, value)}</select></label>`;
  }

  const badge = (label, color) => `<span class="badge badge-${color}">${e(label)}</span>`;
  const button = (action, label, id = "", tone = "outline") =>
    `<button type="button" class="btn btn-${tone} btn-sm" data-catalog-action="${action}" data-catalog-record="${e(id)}">${label}</button>`;
  const actions = (...buttons) => `<div class="table-actions">${buttons.join("")}</div>`;
  const rowMarkup = cells => `<tr>${cells.map(cell => `<td>${cell}</td>`).join("")}</tr>`;

  function alertFor(view, message, error = false) {
    const status = view.node.querySelector("[data-catalog-status]");
    status.textContent = message;
    status.dataset.error = String(error);
  }

  function fillTable(view, data, cells) {
    const body = view.node.querySelector("[data-catalog-rows]");
    body.innerHTML = data.length
      ? data.map((row, index) => rowMarkup(cells(row, index))).join("")
      : `<tr><td class="empty-table-cell" colspan="${body.closest("table").querySelectorAll("thead th").length}">لا توجد بيانات مطابقة</td></tr>`;
  }

  const sortByName = (list, key = "name") => list.sort((a, b) => String(a[key] || "").localeCompare(String(b[key] || ""), "ar"));

  async function paged(query, view, signal) {
    const offset = view.page * pageSize;
    const { data, count } = await result(query.range(offset, offset + pageSize - 1), signal);
    return { list: data || [], count: count ?? 0 };
  }

  function search(query, term, columns) {
    if (!term) return query;
    const wildcard = "%" + term.slice(0, 100).replace(/[\\%_]/g, char => "\\" + char) + "%";
    const literal = '"' + wildcard.replace(/[\\"]/g, char => "\\" + char) + '"';
    return query.or(columns.map(key => key + ".ilike." + literal).join(","));
  }

  async function loadProducts(view, signal) {
    const filters = new FormData(view.form);
    const [stores, categories] = await Promise.all([
      lookup("stores", "id, name", signal), lookup("categories", "id, name", signal)
    ]);
    let query = supabase.from("products").select("id, name, store_id, category_id, price, stock_quantity, in_stock, is_active, image_url, sku, barcode, warehouse_code, is_featured, review_status, updated_at",
      { count: "exact" });
    if (filters.get("store")) query = query.eq("store_id", filters.get("store"));
    if (filters.get("category")) query = query.eq("category_id", filters.get("category"));
    const state = text(filters, "state");
    if (state === "featured") query = query.eq("is_featured", true);
    else if (state === "active" || state === "inactive") query = query.eq("is_active", state === "active");
    else if (state === "out") query = query.or("stock_quantity.lte.0,in_stock.eq.false");
    else if (state === "pending" || state === "rejected") query = query.eq("review_status", state);
    query = search(query, text(filters, "search"), ["name", "sku", "barcode"]);
    const data = await paged(query.order("created_at", { ascending: false }).order("id"), view, signal);
    return { ...data, stores: sortByName(stores), categories: sortByName(categories) };
  }

  function renderProducts(view, data) {
    refill(view.form.elements.store, "كل المتاجر", data.stores.map(store => [store.id, store.name]));
    refill(view.form.elements.category, "كل الأقسام", data.categories.map(category => [category.id, category.name]));
    const stores = new Map(data.stores.map(store => [store.id, store.name]));
    const categories = new Map(data.categories.map(category => [category.id, category.name]));
    fillTable(view, data.list, product => [
      `<input type="checkbox" data-catalog-select value="${e(product.id)}" aria-label="تحديد ${e(product.name)}"${view.selected.has(product.id) ? " checked" : ""}>`,
      thumb(product.image_url) + e(product.name) + (product.warehouse_code
        ? `<div class="meta-tags-container"><span class="meta-tag badge-sku">كود المخزن <bdi>${e(product.warehouse_code)}</bdi></span></div>`
        : ""),
      e(stores.get(product.store_id) || "—"), e(categories.get(product.category_id) || "—"),
      money(product.price), amount(product.stock_quantity),
      badge(product.is_active ? "ظاهر" : "مخفي", product.is_active ? "success" : "warning"),
      badge(review[product.review_status] || "—", product.review_status === "approved" ? "success" : "warning"),
      actions(button("feature", product.is_featured ? "إلغاء التمييز" : "تمييز", product.id)),
      actions(button("product-edit", "تعديل", product.id), button("review", "مراجعة", product.id), button("delete", "حذف", product.id, "danger"))
    ]);
    updateSelection(view);
  }

  async function loadCategories(view, signal) {
    const filters = new FormData(view.form);
    const term = text(filters, "search").toLowerCase();
    const normalizedTerm = normalizeSectionName(term);
    const storeId = text(filters, "section_store");
    const [all, stores, storeSections] = await Promise.all([
      lookup("categories", "id, name, description, image_url, icon, display_order, is_active", signal),
      lookup("stores", "id, name", signal),
      collect(() => {
        const query = supabase.from("store_sections").select("id, store_id, name, is_active, display_order, updated_at");
        return storeId ? query.eq("store_id", storeId) : query;
      }, signal)
    ]);
    all.sort((a, b) => Number(a.display_order) - Number(b.display_order) || a.name.localeCompare(b.name, "ar"));
    return {
      list: all.filter(category => !term || category.name.toLowerCase().includes(term)),
      stores: sortByName(stores),
      storeSections: storeSections.filter(section => !normalizedTerm || normalizeSectionName(section.name).includes(normalizedTerm))
    };
  }

  function renderCategories(view, data) {
    fillTable(view, data.list, category => [
      amount(category.display_order), thumb(category.image_url) + e(category.name),
      e(category.description || "—"), e(category.icon || "—"),
      badge(category.is_active ? "مفعّل" : "مخفي", category.is_active ? "success" : "warning"),
      actions(button("edit", "تعديل", category.id), button("delete", "حذف", category.id, "danger"))
    ]);
    const stores = new Map(data.stores.map(store => [store.id, store.name]));
    refill(view.form.elements.section_store, "كل المتاجر", [...stores]);
    const sections = data.storeSections.sort((a, b) =>
      (stores.get(a.store_id) || "").localeCompare(stores.get(b.store_id) || "", "ar")
      || a.display_order - b.display_order || a.name.localeCompare(b.name, "ar")
    );
    view.node.querySelector("[data-catalog-store-sections]").innerHTML = sections.length
      ? sections.map(section => rowMarkup([
          e(stores.get(section.store_id) || "—"),
          e(section.name),
          badge(section.is_active ? "مفعّل" : "مخفي", section.is_active ? "success" : "warning"),
          actions(button("store-section-edit", "تعديل", section.id), button("store-section-delete", "حذف", section.id, "danger"))
        ])).join("")
      : '<tr><td class="empty-table-cell" colspan="4">لا توجد أقسام فرعية مطابقة</td></tr>';
  }

  async function loadUsers(view, signal) {
    const filters = new FormData(view.form);
    let query = supabase.from("profiles").select("id, full_name, email, phone, avatar_url, role, is_active, created_at, updated_at", { count: "exact" });
    if (Object.hasOwn(roles, text(filters, "role"))) query = query.eq("role", text(filters, "role"));
    const state = text(filters, "state");
    if (state === "active" || state === "inactive") query = query.eq("is_active", state === "active");
    query = search(query, text(filters, "search"), ["full_name", "email", "phone"]);
    const data = await paged(query.order("created_at", { ascending: false }).order("id"), view, signal);
    const ids = data.list.filter(person => person.role === "merchant").map(person => person.id);
    const merchants = ids.length ? await rows(supabase.from("merchants").select("id, status, is_verified").in("id", ids), signal) : [];
    return { ...data, merchants: new Map(merchants.map(merchant => [merchant.id, merchant])) };
  }

  function renderUsers(view, data) {
    fillTable(view, data.list, person => {
      const merchant = data.merchants.get(person.id);
      const controls = [button("edit", "تعديل", person.id)];
      if (person.role === "merchant") controls.push(button("merchant", "اعتماد المتاجر", person.id));
      if (person.id !== session) controls.push(button("block", person.is_active === false ? "تفعيل" : "حظر", person.id),
        button("delete", "حذف", person.id, "danger"));
      return [thumb(person.avatar_url) + e(person.full_name || "بدون اسم"), `<bdi>${e(person.email || "—")}</bdi>`,
        `<bdi>${e(person.phone || "—")}</bdi>`, e(roles[person.role] || person.role),
        badge(person.is_active === false ? "محظور" : "نشط", person.is_active === false ? "danger" : "success"),
        person.role === "merchant" ? badge(merchant?.is_verified ? "معتمد" : "بانتظار الاعتماد", merchant?.is_verified ? "success" : "warning") : "—",
        actions(...controls)];
    });
  }

  async function loadWallet(view, signal) {
    const filters = new FormData(view.form);
    const scope = text(filters, "scope") === "company" ? "company" : "store";
    const config = wallets[scope];
    let query = supabase.from(config.topups)
      .select(`id, ${config.owner}, amount, receipt_path, instapay_reference, status, notes, created_at, reviewed_at, owner:${config.entities}(${config.label})`, { count: "exact" });
    const status = text(filters, "state");
    if (Object.hasOwn(walletStatuses, status)) query = query.eq("status", status);
    const data = await paged(query.order("created_at", { ascending: false }).order("id"), view, signal);
    const ids = [...new Set(data.list.map(row => row[config.owner]))];
    const balances = ids.length ? await rows(supabase.from(config.wallets).select(`${config.owner}, balance`).in(config.owner, ids), signal) : [];
    return { ...data, scope, config, balance: new Map(balances.map(wallet => [wallet[config.owner], wallet.balance])) };
  }

  function renderWallet(view, data) {
    fillTable(view, data.list, topup => {
      const controls = [];
      if (topup.receipt_path) controls.push(button("receipt", "معاينة الإيصال", topup.id));
      if (topup.status === "pending") controls.push(button("approve", "موافقة", topup.id, "success"), button("reject", "رفض", topup.id, "danger"));
      return [e(topup.owner?.[data.config.label] || "—"), money(topup.amount),
        money(data.balance.get(topup[data.config.owner]) ?? 0), e(topup.instapay_reference || "—"),
        when(topup.created_at), badge(walletStatuses[topup.status] || topup.status, topup.status === "approved" ? "success" : topup.status === "rejected" ? "danger" : "warning"),
        actions(...controls)];
    });
  }

  async function loadTiers(view, signal) {
    const list = await lookup("subscription_tiers",
      "id, name, monthly_price, duration_days, included_orders, overlimit_fee_per_order, max_overlimit_orders, features", signal);
    return { list };
  }

  function renderTiers(view, data) {
    fillTable(view, data.list, tier => [
      e(tier.name), money(tier.monthly_price), amount(tier.duration_days) + " يوم",
      tier.included_orders === -1 ? "غير محدود" : amount(tier.included_orders),
      money(tier.overlimit_fee_per_order), amount(tier.max_overlimit_orders),
      e(Array.isArray(tier.features) ? tier.features.join("، ") : "—"),
      actions(button("edit", "تعديل", tier.id), button("delete", "حذف", tier.id, "danger"))
    ]);
  }

  function open(title, content, context = {}) {
    dialogState = { ...context, session };
    $("catalogFinanceDialogTitle").textContent = title;
    $("catalogFinanceDialogBody").innerHTML = content;
    const dialog = $("catalogFinanceDialog");
    if (!dialog.open) dialog.showModal();
    return dialogState;
  }

  function dialogStatus(message, error = false) {
    const status = $("catalogFinanceDialogBody").querySelector("[data-catalog-dialog-status]");
    if (!status) return;
    status.textContent = message;
    status.dataset.error = String(error);
  }

  function form(action, fields, label = "حفظ") {
    return `<form data-catalog-submit="${action}">
      <div class="form-grid">${fields}</div>
      <p class="dashboard-status" data-catalog-dialog-status role="status"></p>
      <div class="table-actions delivery-dialog-actions">
        <button type="submit" class="btn btn-primary">${label}</button>
        <button type="button" class="btn btn-outline" data-close-catalog-dialog>إلغاء</button>
      </div>
    </form>`;
  }

  const loading = '<p class="dashboard-status" data-catalog-dialog-status role="status">جارٍ التحميل…</p>';
  const requiredMoney = 'required min="0" step="0.01"';
  const integerRange = 'required min="0" step="1"';

  function categoryEditor(view, category = {}) {
    open(category.id ? "تعديل قسم" : "إضافة قسم", form("category",
      field("اسم القسم", "name", category.name, "text", "required") +
      field("اسم الأيقونة", "icon", category.icon) +
      field("ترتيب الظهور", "display_order", category.display_order ?? 0, "number", integerRange) +
      select("ظاهر للمستخدمين", "is_active", yesNo, category.is_active !== false) +
      field("رابط الصورة", "image_url", category.image_url, "url") +
      field("رفع صورة أو أيقونة", "image", "", "file", 'accept="image/png,image/jpeg,image/webp,image/gif"') +
      textarea("الوصف", "description", category.description)), { view, record: category });
  }

  function storeSectionEditor(view, section = {}) {
    const stores = view.data?.stores || [];
    if (!stores.length && !section.id) {
      alertFor(view, "حمّل قائمة المتاجر أولًا لإضافة قسم فرعي.", true);
      return;
    }
    const entries = stores.map(store => [store.id, store.name]);
    open(section.id ? "تعديل قسم فرعي" : "إضافة قسم فرعي لمتجر", form("store-section",
      select("المتجر", "store_id", [["", "اختر المتجر"], ...entries], section.store_id, section.id ? "disabled" : "required") +
      field("اسم القسم الفرعي", "name", section.name, "text", "required")), { view, record: section });
  }

  function deleteStoreSectionDialog(view, section) {
    open("حذف «" + section.name + "»", form("delete-store-section",
      "<p>سيُحذف القسم الفرعي وتُزال علاقته بالمنتجات المرتبطة به.</p>", "تأكيد الحذف"),
      { view, record: section });
  }

  function userEditor(view, user = {}) {
    const roleEntries = Object.entries(roles);
    open(user.id ? "تعديل حساب" : "إضافة حساب", form("user",
      field("الاسم الكامل", "full_name", user.full_name, "text", "required") +
      field("البريد الإلكتروني", "email", user.email, "email", "required") +
      field("الهاتف", "phone", user.phone, "tel") +
      select("الدور", "role", roleEntries, user.role || "client", user.id === session ? "disabled" : "") +
      field(user.id ? "كلمة مرور جديدة (اختياري)" : "كلمة المرور", "password", "", "password",
        (user.id ? "" : "required ") + 'minlength="6" autocomplete="new-password"')), { view, record: user });
  }

  async function merchantEditor(view, user) {
    const context = open("اعتماد متاجر التاجر", loading, { view, record: user });
    try {
      const [stores, merchants] = await Promise.all([
        collect(() => supabase.from("stores").select("id, name, is_active").eq("merchant_id", user.id)),
        rows(supabase.from("merchants").select("id, status, is_verified").eq("id", user.id).limit(1))
      ]);
      if (context !== dialogState) return;
      if (!merchants.length) throw new Error("لا يوجد ملف تاجر مرتبط بهذا الحساب.");
      const listed = stores.length ? "<ul>" + stores.map(store =>
        `<li>${e(store.name)} · ${store.is_active ? "نشط" : "غير نشط"}</li>`).join("") + "</ul>" : "<p>لا توجد متاجر مرتبطة به حاليًا.</p>";
      open("اعتماد متاجر «" + (user.full_name || user.email) + "»",
        listed + form("merchant", select("اعتماد التاجر ومتاجره المرتبطة", "approved", yesNo, !!merchants[0].is_verified) +
          textarea("سبب تعليق الحساب (اختياري)", "reason", "", 'maxlength="500"')),
        { view, record: user });
    } catch (error) {
      if (context === dialogState) dialogStatus(error.message, true);
    }
  }

  async function receipt(view, topup) {
    const context = open("إيصال التحويل", loading, { view });
    try {
      const { data } = await result(supabase.storage.from(view.data.config.bucket).createSignedUrl(topup.receipt_path, 3600));
      if (context !== dialogState) return;
      const link = safeUrl(data?.signedUrl);
      if (!link) throw new Error("تعذّر فتح الإيصال.");
      const isPdf = /\.pdf$/i.test(topup.receipt_path);
      open("إيصال التحويل", (isPdf ? "" : `<img src="${e(link)}" class="catalog-receipt" alt="إيصال التحويل">`) +
        `<p><a class="btn btn-outline btn-sm" href="${e(link)}" target="_blank" rel="noopener noreferrer">فتح الإيصال في تبويب جديد</a></p>`, { view });
    } catch (error) {
      if (context === dialogState) dialogStatus(error.message, true);
    }
  }

  function topupEditor(view, topup, approve) {
    const label = approve ? "الموافقة على طلب الشحن" : "رفض طلب الشحن";
    const fields = field("مبلغ التحويل (ج.م)", "amount", topup.amount, "number", 'required min="0.01" step="0.01"') +
      field("مرجع إنستا باي", "reference", topup.instapay_reference) +
      (approve ? textarea("ملاحظات المراجعة", "notes", topup.notes, 'maxlength="500"')
        : textarea("سبب رفض الشحن", "notes", "", 'required maxlength="500"'));
    open(label, form("topup", fields, label), { view, record: topup, approve, scope: view.data.scope });
  }

  async function walletDetails(view, mode) {
    const scope = view.form.elements.scope.value;
    const config = wallets[scope];
    const context = open("المحافظ", loading, { view });
    try {
      const entities = sortByName(await lookup(config.entities, `id, ${config.label}`), config.label);
      if (context !== dialogState) return;
      if (mode === "adjust") {
        const choices = [["", "اختر صاحب المحفظة"], ...entities.map(entity => [entity.id, entity[config.label]])];
        open("تعديل رصيد المحفظة", form("adjust",
          select("صاحب المحفظة", "owner", choices, "", "required") +
          select("العملية", "credit", [["true", "إضافة رصيد"], ["false", "خصم رصيد"]], "true") +
          field("المبلغ (ج.م)", "amount", "", "number", 'required min="0.01" step="0.01"') +
          textarea("سبب التعديل", "notes", ""), "تنفيذ التعديل"),
          { view, scope, requestId: crypto.randomUUID() });
        return;
      }
      const balances = await lookup(config.wallets, `id, ${config.owner}, balance`);
      if (context !== dialogState) return;
      const balanceByOwner = new Map(balances.map(wallet => [wallet[config.owner], wallet.balance]));
      const body = entities.map(entity => rowMarkup([e(entity[config.label]), money(balanceByOwner.get(entity.id) ?? 0)])).join("");
      open("ملخص الأرصدة", `<div class="table-responsive"><table class="delivery-admin-table">
        <thead><tr><th>صاحب المحفظة</th><th>الرصيد</th></tr></thead><tbody>${body || '<tr><td colspan="2">لا توجد محافظ.</td></tr>'}</tbody></table></div>`, { view });
    } catch (error) {
      if (context === dialogState) dialogStatus(error.message, true);
    }
  }

  function tierEditor(view, tier = {}) {
    const features = Array.isArray(tier.features) ? tier.features.join("\n") : "";
    open(tier.id ? "تعديل باقة" : "إضافة باقة", form("tier",
      field("اسم الباقة", "name", tier.name, "text", 'required maxlength="50"') +
      field("سعر دورة الاشتراك (ج.م)", "monthly_price", tier.monthly_price ?? 0, "number", requiredMoney) +
      field("المدة بالأيام", "duration_days", tier.duration_days ?? 30, "number", 'required min="1" max="3650" step="1"') +
      field("الطلبات المشمولة (−1 لغير المحدودة)", "included_orders", tier.included_orders ?? 0, "number", 'required min="-1" step="1"') +
      field("رسوم الطلب الإضافي (ج.م)", "overlimit_fee_per_order", tier.overlimit_fee_per_order ?? 0, "number", requiredMoney) +
      field("الحد الأقصى للطلبات الإضافية", "max_overlimit_orders", tier.max_overlimit_orders ?? 0, "number", integerRange) +
      textarea("المميزات، ميزة في كل سطر", "features", features)), { view, record: tier });
  }

  const settingsMetadata = [
    ["admin_instapay_address", "عنوان إنستا باي", "string"],
    ["admin_instapay_phone", "الهاتف المرتبط بالدفع", "string"],
    ["merchant_topup_instructions", "تعليمات شحن المحفظة للتجار", "string"],
    ["merchant_free_trial_months", "أشهر الفترة المجانية", "number"]
  ];

  async function settingsEditor(view) {
    const context = open("إعدادات الدفع والاشتراك", loading, { view });
    try {
      const data = await rows(supabase.from("settings").select("setting_key, setting_value")
        .in("setting_key", settingsMetadata.map(item => item[0])));
      if (context !== dialogState) return;
      const byKey = new Map(data.map(item => [item.setting_key, item.setting_value]));
      open("إعدادات الدفع والاشتراك", form("settings", settingsMetadata.map(([key, label, type]) =>
        key === "merchant_topup_instructions" ? textarea(label, key, byKey.get(key))
          : field(label, key, byKey.get(key) ?? (type === "number" ? 2 : ""), type === "number" ? "number" : "text",
            type === "number" ? integerRange : "")).join("")), { view });
    } catch (error) {
      if (context === dialogState) dialogStatus(error.message, true);
    }
  }

  function reviewEditor(view, product) {
    open("مراجعة «" + product.name + "»", form("review",
      select("قرار المراجعة", "review_status", Object.entries(review), product.review_status, "required") +
      textarea("سبب الرفض (اختياري)", "reason", "", 'maxlength="500"')), { view, record: product });
  }

  async function editWarehouseProduct(record) {
    const caller = session;
    const [product] = await rows(supabase.from("products").select("*, categories(name), stores(name), store_sections(name)")
      .eq("id", record.id).limit(1));
    if (caller !== session) return;
    if (!product) throw new Error("المنتج غير موجود.");
    const index = productsList.findIndex(row => row.id === product.id);
    if (index === -1) productsList.push(product);
    else productsList[index] = product;
    openEditModal(product.id);
  }

  async function saveCategory(data, record) {
    const id = record.id || crypto.randomUUID();
    const name = text(data, "name");
    if (!name) throw new Error("أدخل اسم القسم.");
    let image = text(data, "image_url");
    if (image && !safeUrl(image)) throw new Error("استخدم رابط صورة يبدأ بـ http أو https.");
    const file = data.get("image");
    if (file?.size) {
      const ext = { "image/jpeg": "jpg", "image/png": "png", "image/webp": "webp", "image/gif": "gif" }[file.type];
      if (!ext) throw new Error("اختر صورة PNG أو JPEG أو WebP أو GIF.");
      const storage = supabase.storage.from("categories");
      const path = `categories/${id}/${crypto.randomUUID()}.${ext}`;
      await result(storage.upload(path, file, { contentType: file.type, upsert: false }));
      image = storage.getPublicUrl(path).data.publicUrl;
    }
    const payload = { name, description: optional(data, "description"), icon: optional(data, "icon"), image_url: image || null,
      display_order: decimal(data, "display_order"), is_active: flag(data, "is_active") };
    const query = record.id ? supabase.from("categories").update(payload).eq("id", id) : supabase.from("categories").insert({ id, ...payload });
    await write(query);
    await window.loadCategories();
  }

  async function saveStoreSection(data, record) {
    const storeId = record.store_id || text(data, "store_id");
    const name = text(data, "name").replace(/\s+/g, " ");
    const normalizedName = normalizeSectionName(name);
    if (!storeId || !normalizedName) throw new Error("اختر المتجر وأدخل اسم القسم الفرعي.");
    if (record.id) {
      if (name === record.name) return;
      const sections = await fetchStoreSections(storeId);
      if (sections.some(section => section.id !== record.id && normalizeSectionName(section.name) === normalizedName)) {
        throw new Error("يوجد قسم فرعي بهذا الاسم في المتجر المختار.");
      }
      await write(supabase.from("store_sections").update({ name, updated_at: new Date().toISOString() })
        .eq("id", record.id).eq("store_id", storeId).eq("name", record.name), record.updated_at);
    } else {
      await resolveStoreSectionId(storeId, name);
    }
    await refreshStoreSectionForms(storeId);
  }

  async function deleteStoreSection(record) {
    await write(supabase.from("store_sections").delete()
      .eq("id", record.id).eq("store_id", record.store_id).eq("name", record.name), record.updated_at);
    await refreshStoreSectionForms(record.store_id);
  }

  async function saveUser(data, record) {
    const name = text(data, "full_name");
    const role = record.id === session ? record.role : text(data, "role");
    const password = String(data.get("password") || "");
    if (!name || !Object.hasOwn(roles, role)) throw new Error("أدخل اسمًا ودورًا صحيحين.");
    if (record.id) {
      await rpc("admin_update_user", { p_user_id: record.id, new_full_name: name, new_email: text(data, "email"),
        new_phone: text(data, "phone"), new_role: role, new_password: password || null });
    } else {
      await rpc("admin_create_user", { user_email: text(data, "email"), user_password: password, user_full_name: name,
        user_phone: text(data, "phone"), user_role: role });
    }
  }

  async function saveTier(data, record) {
    const name = text(data, "name");
    if (!name) throw new Error("أدخل اسم الباقة.");
    const payload = {
      name, monthly_price: decimal(data, "monthly_price"), duration_days: decimal(data, "duration_days"),
      included_orders: decimal(data, "included_orders"), overlimit_fee_per_order: decimal(data, "overlimit_fee_per_order"),
      max_overlimit_orders: decimal(data, "max_overlimit_orders"),
      features: Array.from(new Set(text(data, "features").split(/\r?\n/).map(line => line.trim()).filter(Boolean)))
    };
    const query = record.id ? supabase.from("subscription_tiers").update(payload).eq("id", record.id)
      : supabase.from("subscription_tiers").insert(payload);
    await write(query);
  }

  async function saveSettings(data) {
    const values = settingsMetadata.map(([key, label, type]) => ({
      setting_key: key, setting_value: text(data, key), setting_type: type, description: label, is_public: true
    }));
    const response = await rows(supabase.from("settings").upsert(values, { onConflict: "setting_key" }).select("setting_key"));
    if (response.length !== values.length) throw new Error("تعذّر التحقق من حفظ الإعدادات.");
  }

  async function removeRecord(view, record) {
    if (view.key === "users") {
      if (record.id === session) throw new Error("لا يمكن حذف حسابك الحالي.");
      return rpc("admin_delete_user", { p_user_id: record.id });
    }
    if (view.key === "categories" || view.key === "tiers") {
      await rpc("admin_remove_catalog_record", { p_kind: view.key, p_id: String(record.id) });
      if (view.key === "categories") await window.loadCategories();
      return;
    }
    await write(supabase.from("products").delete().eq("id", record.id), record.updated_at);
    await loadInventory();
  }

  function deleteDialog(view, record) {
    let warning = "لا يمكن التراجع عن الحذف.";
    if (view.key === "categories") warning = "يمكن حذف القسم بعد نقل المنتجات والمتاجر المرتبطة به.";
    if (view.key === "tiers") warning = "يمكن حذف الباقة عندما لا تكون مرتبطة بأي تاجر.";
    const label = record.name || record.full_name || record.email || "";
    open("حذف «" + label + "»", form("delete", `<p>${e(warning)}</p>`, "تأكيد الحذف"), { view, record });
  }

  const submitters = {
    category: (data, state) => saveCategory(data, state.record),
    "store-section": (data, state) => saveStoreSection(data, state.record),
    "delete-store-section": (data, state) => deleteStoreSection(state.record),
    user: (data, state) => saveUser(data, state.record),
    tier: (data, state) => saveTier(data, state.record),
    settings: data => saveSettings(data),
    merchant: (data, state) => {
      const approved = flag(data, "approved");
      return rpc("admin_set_catalog_merchant", {
        p_merchant_id: state.record.id, p_approved: approved,
        p_reason: approved ? null : optional(data, "reason")
      });
    },
    topup: (data, state) => {
      const notes = optional(data, "notes");
      if (!state.approve && !notes) throw new Error("أدخل سبب رفض طلب الشحن.");
      return rpc("admin_review_catalog_topup", {
        p_scope: state.scope, p_topup_id: state.record.id, p_approve: state.approve,
        p_expected_amount: Number(state.record.amount), p_expected_reference: state.record.instapay_reference ?? null,
        p_amount: decimal(data, "amount"), p_reference: optional(data, "reference"), p_notes: notes
      });
    },
    adjust: (data, state) => rpc("admin_adjust_catalog_wallet", {
      p_request_id: state.requestId, p_scope: state.scope, p_owner_id: text(data, "owner"),
      p_amount: decimal(data, "amount"), p_credit: flag(data, "credit"), p_notes: optional(data, "notes") }),
    review: async (data, state) => {
      const decision = text(data, "review_status");
      if (!Object.hasOwn(review, decision)) throw new Error("اختر قرار مراجعة صالحًا.");
      await rpc("admin_review_catalog_product", {
        p_product_id: state.record.id, p_status: decision,
        p_reason: decision === "rejected" ? optional(data, "reason") : null,
        p_expected_updated_at: state.record.updated_at ?? null
      });
      await loadInventory();
    },
    delete: (data, state) => removeRecord(state.view, state.record)
  };

  async function submit(event) {
    const editor = event.target.closest("form[data-catalog-submit]");
    if (!editor) return;
    event.preventDefault();
    const state = dialogState;
    if (!state || !session || saving || !editor.reportValidity()) return;
    saving = true;
    const submitButton = editor.querySelector('[type="submit"]');
    submitButton.disabled = true;
    dialogStatus("جارٍ تنفيذ الإجراء…");
    try {
      await submitters[editor.dataset.catalogSubmit](new FormData(editor), state);
      if (state !== dialogState || state.session !== session) return;
      $("catalogFinanceDialog").close();
      if (await load(state.view)) alertFor(state.view, "تم تنفيذ الإجراء.");
    } catch (error) {
      if (state === dialogState) dialogStatus(error.message, true);
    } finally {
      saving = false;
      submitButton.disabled = false;
    }
  }

  function updateSelection(view) {
    const rows = view.data?.list || [];
    const selectAll = view.node.querySelector("[data-catalog-select-all]");
    selectAll.disabled = !rows.length;
    selectAll.checked = rows.length > 0 && rows.every(row => view.selected.has(row.id));
    selectAll.indeterminate = view.selected.size > 0 && !selectAll.checked;
    view.node.querySelector("[data-catalog-selected]").textContent = `المحدد: ${amount(view.selected.size)}`;
    for (const control of view.node.querySelectorAll('[data-catalog-action$="-selected"]')) {
      control.disabled = view.selected.size === 0;
    }
  }

  function selectProducts(view, target) {
    if (target.matches("[data-catalog-select-all]")) {
      view.selected = new Set(target.checked ? view.data.list.map(row => row.id) : []);
      for (const checkbox of view.node.querySelectorAll("[data-catalog-select]")) checkbox.checked = target.checked;
    } else if (target.matches("[data-catalog-select]")) {
      if (target.checked) view.selected.add(target.value);
      else view.selected.delete(target.value);
    } else return;
    updateSelection(view);
  }

  async function setProductVisibility(view, show) {
    const selection = [...view.selected];
    if (!selection.length) return false;
    if (show && view.data.list.some(product => view.selected.has(product.id) && product.review_status !== "approved")) {
      throw new Error("اعتمد المنتجات المحددة أولًا قبل إظهارها.");
    }
    const changed = await rows(supabase.from("products").update({ is_active: show }).in("id", selection).select("id"));
    if (changed.length !== selection.length) throw new Error(`تغيّر ${amount(changed.length)} من ${amount(selection.length)} منتج. حدّث القائمة للتحقق.`);
    await loadInventory();
    return true;
  }

  const editors = { categories: categoryEditor, users: userEditor, tiers: tierEditor };
  const fetchView = {
    products: [loadProducts, renderProducts], categories: [loadCategories, renderCategories],
    users: [loadUsers, renderUsers], wallet: [loadWallet, renderWallet], tiers: [loadTiers, renderTiers]
  };

  async function onAction(view, event) {
    const control = event.target.closest("[data-catalog-action]");
    if (!control || !session || view.writing || saving) return;
    const action = control.dataset.catalogAction;
    const record = view.data?.list.find(row => String(row.id) === control.dataset.catalogRecord);
    try {
      if (["refresh", "previous", "next"].includes(action)) {
        view.page = action === "refresh" ? 0 : Math.max(0, view.page + (action === "next" ? 1 : -1));
        view.selected.clear();
        await load(view);
      } else if (action === "new" && view.key === "products") {
        document.querySelector('[data-tab="addProductTab"]').click();
      } else if (view.key === "categories" && action.startsWith("store-section-")) {
        const section = view.data?.storeSections.find(row => row.id === control.dataset.catalogRecord);
        if (action === "store-section-new") storeSectionEditor(view);
        else if (action === "store-section-edit" && section) storeSectionEditor(view, section);
        else if (action === "store-section-delete" && section) deleteStoreSectionDialog(view, section);
      } else if (action === "new" || action === "edit" && record) {
        editors[view.key]?.(view, record);
      } else if (action === "product-edit" && record) {
        await editWarehouseProduct(record);
      } else if (action === "delete" && record) {
        deleteDialog(view, record);
      } else if (action === "review" && record) {
        reviewEditor(view, record);
      } else if (action === "merchant" && record) {
        await merchantEditor(view, record);
      } else if (action === "receipt" && record) {
        await receipt(view, record);
      } else if (["approve", "reject"].includes(action) && record) {
        topupEditor(view, record, action === "approve");
      } else if (["adjust", "balances"].includes(action)) {
        await walletDetails(view, action);
      } else if (action === "settings") {
        await settingsEditor(view);
      } else if (["show-selected", "hide-selected", "feature", "block"].includes(action)) {
        const actor = session;
        view.writing = true;
        control.disabled = true;
        try {
          if (action.endsWith("-selected")) {
            if (!await setProductVisibility(view, action === "show-selected")) return;
          } else if (action === "feature" && record) {
            if (!record.is_featured && record.review_status !== "approved") throw new Error("اعتمد المنتج قبل تمييزه.");
            await write(supabase.from("products").update({ is_featured: !record.is_featured }).eq("id", record.id), record.updated_at);
          } else if (action === "block" && record && record.id !== actor) {
            const activating = record.is_active === false;
            if (!confirm(`${activating ? "تفعيل" : "حظر"} حساب «${record.full_name || record.email}»؟`)) return;
            await rpc("admin_toggle_user_status", { p_user_id: record.id, p_active: activating });
          } else return;
          view.selected.clear();
          if (session === actor && await load(view)) alertFor(view, "تم تنفيذ الإجراء.");
        } finally {
          view.writing = false;
          control.disabled = false;
          if (view.key === "products") updateSelection(view);
        }
      }
    } catch (error) {
      alertFor(view, error.message, true);
    }
  }

  async function load(view) {
    if (!session || !view) return false;
    view.request?.abort();
    const request = new AbortController();
    view.request = request;
    view.node.setAttribute("aria-busy", "true");
    alertFor(view, "جارٍ تحميل البيانات…");
    try {
      const [read, render] = fetchView[view.key];
      const data = await read(view, request.signal);
      if (view.request !== request) return false;
      if (data.count != null && !data.list.length && view.page > 0) {
        view.page = Math.max(0, Math.ceil(data.count / pageSize) - 1);
        return await load(view);
      }
      view.data = data;
      if (view.key === "products") view.selected = new Set(data.list.filter(row => view.selected.has(row.id)).map(row => row.id));
      render(view, data);
      if (data.count != null) {
        const pages = Math.max(1, Math.ceil(data.count / pageSize));
        view.node.querySelector("[data-catalog-page]").textContent = `صفحة ${amount(view.page + 1)} من ${amount(pages)} · ${amount(data.count)} سجل`;
        view.node.querySelector('[data-catalog-action="previous"]').disabled = !view.page;
        view.node.querySelector('[data-catalog-action="next"]').disabled = view.page + 1 >= pages;
      }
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
    session = id || null;
    activeView = null;
    dialogState = null;
    const dialog = $("catalogFinanceDialog");
    if (dialog.open) dialog.close();
    $("catalogFinanceDialogBody").replaceChildren();
    for (const view of Object.values(views)) {
      view.request?.abort();
      view.request = null;
      view.data = null;
      view.page = 0;
      view.selected.clear();
      view.form?.reset();
      view.node.querySelector("[data-catalog-rows]").replaceChildren();
      if (view.key === "categories") {
        view.node.querySelector("[data-catalog-store-sections]").replaceChildren();
        refill(view.form.elements.section_store, "كل المتاجر", []);
      }
      if (view.key === "products") {
        refill(view.form.elements.store, "كل المتاجر", []);
        refill(view.form.elements.category, "كل الأقسام", []);
        updateSelection(view);
      }
      const page = view.node.querySelector("[data-catalog-page]");
      if (page) page.textContent = "";
      view.node.setAttribute("aria-busy", "false");
      alertFor(view, "");
    }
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
    for (const node of document.querySelectorAll("[data-catalog-view]")) {
      const view = views[node.id] = { node, key: node.dataset.catalogView, form: node.querySelector("form"), page: 0, selected: new Set() };
      node.addEventListener("click", event => onAction(view, event));
      view.form?.addEventListener("submit", event => {
        event.preventDefault();
        view.page = 0;
        view.selected.clear();
        load(view);
      });
      if (view.key === "products") node.addEventListener("change", event => selectProducts(view, event.target));
    }
    const dialog = $("catalogFinanceDialog");
    dialog.addEventListener("submit", submit);
    dialog.addEventListener("click", event => {
      if (!saving && event.target.closest("[data-close-catalog-dialog]")) dialog.close();
    });
    dialog.addEventListener("cancel", event => { if (saving) event.preventDefault(); });
    dialog.addEventListener("close", () => {
      // A queued close event from another session must not clear a dialog that has since opened.
      if (dialog.open) return;
      dialogState = null;
      $("catalogFinanceDialogBody").replaceChildren();
    });
  }

  function refreshProducts() {
    if (activeView?.key === "products") return load(activeView);
  }

  function setWalletScopeFromNotification(scope, event) {
    const view = views.catalogWalletTab;
    if (!session || !view || !Object.hasOwn(wallets, scope)) return;
    view.form.elements.scope.value = scope;
    if (event === "wallet_topup_submitted") view.form.elements.state.value = "pending";
    view.page = 0;
    if (activeView === view) load(view);
  }

  async function openReviewFromNotification(data) {
    const isMerchant = data.event === "merchant_registered";
    const id = isMerchant ? data.merchant_id : data.product_id;
    const view = isMerchant ? views.catalogUsersTab : views.catalogProductsTab;
    const actor = session;
    if (!actor || !view || activeView !== view || !id) return;
    try {
      const query = isMerchant
        ? supabase.from("profiles").select("id, full_name, email").eq("role", "merchant")
        : supabase.from("products").select("id, name, review_status, updated_at");
      const [record] = await rows(query.eq("id", id).limit(1));
      if (session !== actor || activeView !== view) return;
      if (!record) throw new Error("تعذّر العثور على السجل المرتبط بالإشعار.");
      if (isMerchant) await merchantEditor(view, record);
      else reviewEditor(view, record);
    } catch (error) {
      if (session === actor && activeView === view) alertFor(view, error.message, true);
    }
  }

  window.AdminCatalogFinance = {
    init, setSession, show, refreshProducts, setWalletScopeFromNotification, openReviewFromNotification
  };
})();
