(() => {
  "use strict";

  const $ = id => document.getElementById(id);
  const html = value => escapeHtml(value ?? "");
  const n = new Intl.NumberFormat("ar-EG", { maximumFractionDigits: 2 });
  const displayDate = new Intl.DateTimeFormat("ar-EG", { dateStyle: "medium", timeStyle: "short", timeZone: "Africa/Cairo" });
  const cairo = new Intl.DateTimeFormat("en-CA", {
    timeZone: "Africa/Cairo", year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", hourCycle: "h23"
  });
  const yesNo = [["true", "نعم"], ["false", "لا"]];
  const targets = { promotion: "عرض ترويجي / رابط", category: "قسم", store: "متجر", product: "منتج" };
  const tables = { category: "categories", store: "stores", product: "products" };
  const couponTypes = {
    percentage: "نسبة مئوية", fixed_amount: "مبلغ ثابت", free_delivery: "توصيل مجاني",
    product_specific: "منتجات محددة", tiered_quantity: "شرائح كميات", flash_sale: "ساعات سعيدة"
  };
  const platforms = {
    android: "Android", ios: "iOS", web: "الويب", windows: "Windows", macos: "macOS",
    linux: "Linux", fuchsia: "Fuchsia", all: "كل المنصات"
  };
  const records = { banners: "banners", coupons: "coupons", updates: "app_updates" };
  const views = {};
  let supabase;
  let session;
  let modalState;
  let saving = false;
  let active;

  const str = (form, name) => String(form.get(name) ?? "").trim();
  const optional = (form, name) => str(form, name) || null;
  const numeric = (form, name) => Number(str(form, name));
  const nullableNumber = (form, name) => str(form, name) === "" ? null : numeric(form, name);
  const flag = (form, name) => str(form, name) === "true";
  const when = value => value && Number.isFinite(Date.parse(value)) ? displayDate.format(new Date(value)) : "—";
  const badge = (text, color) => `<span class="badge badge-${color}">${html(text)}</span>`;
  const button = (action, title, id = "", style = "outline") =>
    `<button type="button" class="btn btn-${style} btn-sm" data-marketing-action="${action}" data-record="${html(id)}">${title}</button>`;
  const tools = (...buttons) => `<div class="table-actions">${buttons.join("")}</div>`;

  async function read(query, signal) {
    const result = await (signal ? query.abortSignal(signal) : query);
    if (result.error) throw new Error(result.error.message);
    return result.data;
  }

  async function collect(build, signal) {
    let after = null;
    const all = [];
    for (;;) {
      let query = build().order("id").limit(500);
      if (after !== null) query = query.gt("id", after);
      const page = await read(query, signal) || [];
      all.push(...page);
      if (page.length < 500) return all;
      after = page.at(-1).id;
    }
  }

  async function write(query, version) {
    if (version) query = query.eq("updated_at", version);
    const result = await read(query.select("id"));
    if (!result?.length) throw new Error("تعذّر الحفظ. السجل تغيّر أو لا توجد صلاحية لتعديله.");
    return result;
  }

  function cairoInput(value) {
    if (!value || !Number.isFinite(Date.parse(value))) return "";
    const p = Object.fromEntries(cairo.formatToParts(new Date(value)).map(part => [part.type, part.value]));
    return `${p.year}-${p.month}-${p.day}T${p.hour}:${p.minute}`;
  }

  function cairoTimestamp(input, existing) {
    if (!input) return null;
    if (input === cairoInput(existing)) return existing;
    const local = Date.parse(input + "Z");
    let guess = local;
    for (let i = 0; i < 3; i++) {
      const shift = local - Date.parse(cairoInput(new Date(guess).toISOString()) + "Z");
      if (!shift) return new Date(guess).toISOString();
      guess += shift;
    }
    throw new Error("وقت غير صالح بتوقيت القاهرة. اختر ساعة أخرى.");
  }

  function url(value) {
    if (!value) return null;
    try {
      const parsed = new URL(value);
      if (!["https:", "http:"].includes(parsed.protocol) || parsed.username || parsed.password) throw new Error();
      return parsed.href;
    } catch {
      throw new Error("أدخل رابطًا صالحًا يبدأ بـ http أو https.");
    }
  }

  function optionList(values, selected) {
    return values.map(([key, title]) =>
      `<option value="${html(key)}"${String(key) === String(selected) ? " selected" : ""}>${html(title)}</option>`).join("");
  }

  function field(label, name, value, type = "text", attributes = "") {
    return `<label class="form-group">${label}<input type="${type}" name="${name}" value="${html(value)}" ${attributes}></label>`;
  }

  function select(label, name, values, selected, attributes = "") {
    return `<label class="form-group">${label}<select name="${name}" ${attributes}>${optionList(values, selected)}</select></label>`;
  }

  function textarea(label, name, value, lines = 3) {
    return `<label class="form-group full-width">${label}<textarea rows="${lines}" name="${name}">${html(value)}</textarea></label>`;
  }

  function status(view, message, error = false) {
    const el = view.node.querySelector("[data-marketing-status]");
    el.textContent = message;
    el.dataset.error = String(error);
  }

  function popup(view, title, inner, record = {}) {
    const dialog = $("marketingDialog");
    modalState = { view, record, session };
    $("marketingDialogTitle").textContent = title;
    $("marketingDialogBody").innerHTML = inner;
    if (!dialog.open) dialog.showModal();
    return modalState;
  }

  function modalStatus(message, error = false) {
    const el = $("marketingDialogBody").querySelector("[data-marketing-error]");
    if (el) {
      el.textContent = message;
      el.dataset.error = String(error);
    }
  }

  function editor(action, fields, label = "حفظ") {
    return `<form data-marketing-form="${action}">
      <div class="form-grid">${fields}</div>
      <p class="dashboard-status" data-marketing-error role="status"></p>
      <div class="table-actions delivery-dialog-actions">
        <button class="btn btn-primary" type="submit">${label}</button>
        <button class="btn btn-outline" type="button" data-marketing-close>إلغاء</button>
      </div>
    </form>`;
  }

  function table(view, data, renderRow) {
    view.node.querySelector("[data-marketing-rows]").innerHTML = data.length
      ? data.map(row => `<tr>${renderRow(row).map(cell => `<td>${cell}</td>`).join("")}</tr>`).join("")
      : `<tr><td colspan="${view.node.querySelectorAll("th").length}" class="empty-table-cell">لا توجد سجلات مطابقة</td></tr>`;
  }

  function activeStatus(row) {
    if (!row.is_active) return badge("متوقف", "warning");
    if (row.start_date && Date.parse(row.start_date) > Date.now()
        || row.valid_from && Date.parse(row.valid_from) > Date.now()) return badge("مجدول", "secondary");
    if (row.end_date && Date.parse(row.end_date) <= Date.now()
        || row.valid_until && Date.parse(row.valid_until) <= Date.now()) return badge("منتهي", "danger");
    return badge("مفعّل", "success");
  }

  function rowActions(record) {
    return tools(button("edit", "تعديل", record.id), button("toggle", record.is_active ? "إيقاف" : "تفعيل", record.id),
      button("delete", "حذف", record.id, "danger"));
  }

  async function loadRecords(view, signal) {
    const filters = new FormData(view.filters);
    const state = str(filters, "active");
    const platform = str(filters, "platform");
    const queryText = str(filters, "query").toLowerCase();
    const data = await collect(() => {
      let query = supabase.from(records[view.key]).select(view.key === "coupons" ? "*, store:stores(name)" : "*");
      if (state) query = query.eq("is_active", state === "true");
      if (platform) query = query.eq("platform", platform);
      return query;
    }, signal);
    return data.filter(row => !queryText || [row.title, row.name, row.code].some(value => value?.toLowerCase().includes(queryText)))
      .sort((a, b) => view.key === "banners" ? (a.display_order - b.display_order || Date.parse(b.created_at) - Date.parse(a.created_at))
        : Date.parse(b.created_at) - Date.parse(a.created_at));
  }

  function renderBanners(view) {
    table(view, view.data, banner => {
      let picture = "";
      try { if (url(banner.image_url)) picture = `<img class="catalog-thumb" loading="lazy" src="${html(banner.image_url)}" alt="">`; } catch { /* Ignore legacy invalid URLs. */ }
      const target = banner.target_type ? (targets[banner.target_type] || banner.target_type) : "بلا وجهة";
      return [n.format(banner.display_order), picture + html(banner.title), html(target),
        `${when(banner.start_date)} – ${when(banner.end_date)}`, activeStatus(banner), rowActions(banner)];
    });
  }

  function renderCoupons(view) {
    table(view, view.data, coupon => {
      const discount = coupon.coupon_type === "fixed_amount" ? n.format(coupon.discount_value) + " ج.م"
        : ["percentage", "flash_sale", "product_specific"].includes(coupon.coupon_type) ? n.format(coupon.discount_value) + "٪" : "";
      return [`<bdi>${html(coupon.code)}</bdi>`, html(coupon.name || couponTypes[coupon.coupon_type]) + (discount ? " · " + discount : ""),
        html(coupon.store?.name || "كل المتاجر"), n.format(coupon.minimum_order_amount || 0) + " ج.م",
        n.format(coupon.used_count || 0) + " / " + (coupon.usage_limit == null ? "بلا حد" : n.format(coupon.usage_limit)),
        when(coupon.valid_until), activeStatus(coupon), rowActions(coupon)];
    });
  }

  function renderUpdates(view) {
    table(view, view.data, update => [
      html(platforms[update.platform] || update.platform), `<bdi>${html(update.latest_version)}</bdi>`,
      `<bdi>${html(update.min_supported_version || "—")}</bdi>`, html(update.title || update.message || "—"),
      badge(update.force_update ? "إجباري" : "اختياري", update.force_update ? "danger" : "secondary"),
      activeStatus(update), rowActions(update)
    ]);
  }

  const required = "required";
  const nonnegative = 'min="0" step="0.01"';
  const int = 'min="0" step="1"';
  const loadingDialog = '<p class="dashboard-status" data-marketing-error role="status">جارٍ التحميل…</p>';

  function bannerEditor(view, record = {}) {
    const type = record.target_type || (record.action_url ? "promotion" : "");
    const context = popup(view, record.id ? "تعديل بانر" : "إضافة بانر", editor("banner",
      field("العنوان", "title", record.title, "text", required) +
      textarea("الوصف", "description", record.description) +
      field("رابط الصورة", "image_url", record.image_url, "url") +
      field("رفع صورة", "image", "", "file", 'accept="image/jpeg,image/png,image/webp,image/gif"') +
      select("نوع الوجهة", "target_type", [["", "بلا وجهة"], ...Object.entries(targets)], type) +
      select("القسم أو المتجر أو المنتج المستهدف", "target_id", [["", "اختر الوجهة"]], "", "disabled") +
      field("رابط عند الضغط", "action_url", record.action_url, "url", 'placeholder="https://…"') +
      field("الترتيب", "display_order", record.display_order ?? 0, "number", required + " " + int) +
      field("بداية العرض بتوقيت القاهرة", "start_date", cairoInput(record.start_date || new Date()), "datetime-local", required) +
      field("نهاية العرض بتوقيت القاهرة", "end_date", cairoInput(record.end_date), "datetime-local") +
      select("مفعّل", "is_active", yesNo, record.is_active !== false)), record);
    updateBannerTargets($("marketingDialogBody").querySelector("form"), context);
  }

  async function updateBannerTargets(form, context) {
    const type = form.elements.target_type.value;
    const selected = form.elements.target_id;
    const tableName = tables[type];
    form.elements.action_url.disabled = type !== "promotion";
    selected.disabled = true;
    selected.required = false;
    selected.replaceChildren(new Option(tableName ? "جارٍ تحميل الوجهات…" : "بلا وجهة محددة", ""));
    if (!tableName) {
      modalStatus("");
      return;
    }
    try {
      const options = await collect(() => supabase.from(tableName).select("id, name"));
      if (context !== modalState || type !== form.elements.target_type.value) return;
      const last = context.record.target_type === type ? context.record.target_id : "";
      if (last && !options.some(row => row.id === last)) options.push({ id: last, name: "الوجهة الحالية" });
      options.sort((a, b) => a.name.localeCompare(b.name, "ar"));
      selected.replaceChildren(new Option("اختر الوجهة", ""), ...options.map(row => new Option(row.name, row.id)));
      selected.value = last || "";
      selected.required = true;
      selected.disabled = false;
      modalStatus("");
    } catch (error) {
      if (context === modalState && type === form.elements.target_type.value) {
        selected.replaceChildren(new Option("تعذّر تحميل الوجهات", ""));
        modalStatus(error.message, true);
      }
    }
  }

  async function couponEditor(view, record = {}) {
    const context = popup(view, "الكوبون", loadingDialog, record);
    try {
      const stores = await collect(() => supabase.from("stores").select("id, name, merchant_id"));
      if (context !== modalState) return;
      const storeOptions = stores.sort((a, b) => a.name.localeCompare(b.name, "ar")).map(store => [store.id, store.name]);
      if (record.store_id && !stores.some(store => store.id === record.store_id)) {
        storeOptions.push([record.store_id, record.store?.name || "المتجر الحالي"]);
      }
      const productIds = arrayValue(record.product_ids);
      const quantityTiers = arrayValue(record.quantity_tiers);
      const state = popup(view, record.id ? "تعديل كوبون" : "إضافة كوبون", editor("coupon",
        field("اسم العرض", "name", record.name, "text", required) +
        field("كود الكوبون", "code", record.code, "text", required) +
        select("نوع الخصم", "coupon_type", Object.entries(couponTypes), record.coupon_type || "percentage") +
        field("قيمة الخصم", "discount_value", record.discount_value ?? 0, "number", required + " " + nonnegative) +
        select("المتجر", "store_id", [["", "اختر المتجر"], ...storeOptions], record.store_id || "", required) +
        field("الحد الأدنى للطلب (ج.م)", "minimum_order_amount", record.minimum_order_amount ?? 0, "number", required + " " + nonnegative) +
        field("أقصى قيمة للخصم (ج.م)", "maximum_discount_amount", record.maximum_discount_amount, "number", nonnegative) +
        field("إجمالي مرات الاستخدام (فارغ لبلا حد)", "usage_limit", record.usage_limit, "number", 'min="1" step="1"') +
        field("الاستخدام لكل مستخدم", "usage_limit_per_user", record.usage_limit_per_user ?? 1, "number", 'required min="1" step="1"') +
        field("تاريخ البدء بتوقيت القاهرة", "valid_from", cairoInput(record.valid_from || new Date()), "datetime-local", required) +
        field("تاريخ الانتهاء بتوقيت القاهرة", "valid_until", cairoInput(record.valid_until), "datetime-local") +
        select("مفعّل", "is_active", yesNo, record.is_active !== false) +
        field("ساعة بدء العرض (٠ إلى ٢٣)", "active_hours_start", record.active_hours_start, "number", 'min="0" max="23" step="1"') +
        field("ساعة انتهاء العرض (٠ إلى ٢٣)", "active_hours_end", record.active_hours_end, "number", 'min="0" max="23" step="1"') +
        textarea("معرّفات المنتجات، معرّف في كل سطر", "product_ids", productIds.join("\n")) +
        textarea("شرائح الكميات بصيغة JSON، حقلا min_quantity و discount_percent في كل شريحة", "quantity_tiers", quantityTiers.length ? JSON.stringify(quantityTiers, null, 2) : "") +
        textarea("الوصف", "description", record.description)), record);
      state.stores = stores;
    } catch (error) {
      if (context === modalState) modalStatus(error.message, true);
    }
  }

  function arrayValue(value) {
    if (typeof value === "string" && value) {
      try { value = JSON.parse(value); } catch { return []; }
    }
    return Array.isArray(value) ? value : [];
  }

  function updateEditor(view, record = {}) {
    const all = Object.entries(platforms);
    if (!record.id) all.push(["android-ios", "Android و iOS"]);
    popup(view, record.id ? "تعديل إصدار" : "إضافة إصدار", editor("update",
      select("المنصة", "platform", all, record.platform || "android") +
      field("أحدث إصدار", "latest_version", record.latest_version, "text", 'required placeholder="2.1.0"') +
      field("الحد الأدنى للإصدار", "min_supported_version", record.min_supported_version, "text", 'placeholder="2.0.0"') +
      field("رابط المتجر أو التحديث", "update_url", record.update_url, "url", required) +
      field("رابط تحديث iOS", "ios_update_url", "", "url", "disabled") +
      field("عنوان الرسالة", "title", record.title) +
      select("تحديث إجباري", "force_update", yesNo, record.force_update === true) +
      select("مفعّل", "is_active", yesNo, record.is_active !== false) +
      textarea("رسالة التحديث", "message", record.message)), record);
    updateUpdateFields($("marketingDialogBody").querySelector("form"));
  }

  function updateUpdateFields(form) {
    const both = form.elements.platform.value === "android-ios";
    const input = form.elements.ios_update_url;
    input.closest("label").hidden = !both;
    input.disabled = !both;
    input.required = both;
  }

  async function persist(table, payload, record) {
    const query = record.id ? supabase.from(table).update(payload).eq("id", record.id) : supabase.from(table).insert(payload);
    return write(query, record.updated_at);
  }

  async function saveBanner(data, record, owner) {
    const title = str(data, "title");
    const type = optional(data, "target_type");
    const target = optional(data, "target_id");
    if (!title || type && !Object.hasOwn(targets, type)) throw new Error("أدخل عنوانًا ونوع وجهة صحيحين.");
    if (tables[type] && !target) throw new Error("اختر الوجهة قبل الحفظ.");
    const start = cairoTimestamp(str(data, "start_date"), record.start_date);
    const end = cairoTimestamp(str(data, "end_date"), record.end_date);
    if (end && Date.parse(end) <= Date.parse(start)) throw new Error("نهاية العرض يجب أن تكون بعد بدايته.");
    const link = type === "promotion" ? url(optional(data, "action_url")) : null;
    let image = url(optional(data, "image_url"));
    const file = data.get("image");
    if (file?.size) {
      const ext = { "image/jpeg": "jpg", "image/png": "png", "image/webp": "webp", "image/gif": "gif" }[file.type];
      if (!ext) throw new Error("اختر صورة JPEG أو PNG أو WebP أو GIF.");
      const directory = `banners/${crypto.randomUUID()}.${ext}`;
      const storage = supabase.storage.from("banners");
      await read(storage.upload(directory, file, { upsert: false, contentType: file.type }));
      image = storage.getPublicUrl(directory).data.publicUrl;
    }
    if (owner !== session) return;
    if (!image) throw new Error("أضف صورة أو رابط صورة للبانر.");
    const payload = { title, description: optional(data, "description"), image_url: image, target_type: type,
      target_id: tables[type] ? target : null, action_url: link, display_order: numeric(data, "display_order"),
      is_active: flag(data, "is_active"), start_date: start, end_date: end };
    if (record.id) {
      await write(supabase.from("banners").update(payload).eq("id", record.id)
        .eq("title", record.title).eq("image_url", record.image_url).eq("display_order", record.display_order)
        .eq("is_active", record.is_active));
    } else await persist("banners", payload, record);
  }

  function parseTiers(raw) {
    if (!raw) return [];
    const tiers = JSON.parse(raw);
    if (!Array.isArray(tiers) || tiers.some(tier => !Number.isInteger(tier?.min_quantity) || tier.min_quantity < 1 ||
      !Number.isFinite(tier.discount_percent) || tier.discount_percent <= 0 || tier.discount_percent > 100)
        || new Set(tiers.map(tier => tier.min_quantity)).size !== tiers.length) {
      throw new Error("أدخل شرائح صحيحة بكميات فريدة ونسب خصم من أكثر من صفر إلى ١٠٠٪.");
    }
    return tiers.sort((a, b) => a.min_quantity - b.min_quantity);
  }

  async function saveCoupon(data, record, stores) {
    const type = str(data, "coupon_type");
    const discount = numeric(data, "discount_value");
    const percent = ["percentage", "flash_sale", "product_specific"].includes(type);
    const free = ["free_delivery", "tiered_quantity"].includes(type);
    if (!Object.hasOwn(couponTypes, type) || !free && discount <= 0 || percent && discount > 100) {
      throw new Error("أدخل قيمة خصم صالحة لهذا النوع.");
    }
    const start = cairoTimestamp(str(data, "valid_from"), record.valid_from);
    const end = cairoTimestamp(str(data, "valid_until"), record.valid_until);
    if (end && Date.parse(end) <= Date.parse(start)) throw new Error("تاريخ الانتهاء يجب أن يكون بعد البدء.");
    const usage = nullableNumber(data, "usage_limit");
    if (usage != null && usage < (record.used_count || 0)) throw new Error("الحد الإجمالي أقل من عدد مرات الاستخدام الحالية.");
    const productIds = [...new Set(str(data, "product_ids").split(/[\s,،]+/).filter(Boolean))];
    if (productIds.some(id => !/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(id))) {
      throw new Error("تحقق من معرّفات المنتجات.");
    }
    if (type === "product_specific" && !productIds.length) throw new Error("أدخل معرّف منتج واحدًا على الأقل.");
    const tiers = type === "tiered_quantity" ? parseTiers(str(data, "quantity_tiers")) : [];
    if (type === "tiered_quantity" && !tiers.length) throw new Error("أدخل شريحة كمية واحدة على الأقل.");
    const hourFrom = nullableNumber(data, "active_hours_start");
    const hourTo = nullableNumber(data, "active_hours_end");
    if ((hourFrom == null) !== (hourTo == null) || (type === "flash_sale" && (hourFrom == null || hourFrom === hourTo))) {
      throw new Error("أدخل ساعتَي بداية ونهاية مختلفتين لعرض الساعات السعيدة.");
    }
    const storeId = optional(data, "store_id");
    const selected = stores.find(store => store.id === storeId);
    const merchantId = selected?.merchant_id ?? (storeId === record.store_id ? record.merchant_id : null);
    if (!storeId || !merchantId) throw new Error("اختر متجرًا مرتبطًا بحساب تاجر.");
    const code = str(data, "code").toUpperCase();
    const name = str(data, "name");
    if (!code || !name) throw new Error("أدخل اسم العرض وكود الكوبون.");
    const payload = {
      code, name, description: optional(data, "description"),
      coupon_type: type, discount_value: free ? 0 : discount,
      minimum_order_amount: numeric(data, "minimum_order_amount"), maximum_discount_amount: nullableNumber(data, "maximum_discount_amount"),
      usage_limit: usage, usage_limit_per_user: numeric(data, "usage_limit_per_user"), valid_from: start, valid_until: end,
      is_active: flag(data, "is_active"), store_id: storeId, merchant_id: merchantId,
      product_ids: productIds, quantity_tiers: tiers,
      active_hours_start: hourFrom, active_hours_end: hourTo, updated_at: new Date().toISOString()
    };
    if (!record.id) payload.created_by = session;
    await persist("coupons", payload, record);
  }

  function compareVersions(a, b) {
    const parse = value => value.split(/[+\-]/)[0].split(".").map(Number);
    const left = parse(a);
    const right = parse(b);
    for (let i = 0; i < Math.max(left.length, right.length); i++) {
      const delta = (left[i] || 0) - (right[i] || 0);
      if (delta) return delta;
    }
    return 0;
  }

  async function saveUpdate(data, record) {
    const platform = str(data, "platform");
    const latest = str(data, "latest_version");
    const minimum = optional(data, "min_supported_version");
    const format = /^\d+(?:\.\d+){0,3}(?:[+\-][0-9A-Za-z.-]+)?$/;
    if (!format.test(latest) || minimum && (!format.test(minimum) || compareVersions(minimum, latest) > 0)) {
      throw new Error("أدخل إصدارًا صالحًا وحدًا أدنى لا يتجاوز أحدث إصدار.");
    }
    const payload = {
      latest_version: latest, min_supported_version: minimum, update_url: url(str(data, "update_url")),
      title: optional(data, "title"), message: optional(data, "message"), force_update: flag(data, "force_update"),
      is_active: flag(data, "is_active"), updated_at: new Date().toISOString()
    };
    if (platform === "android-ios" && !record.id) {
      await write(supabase.from("app_updates").insert([
        { ...payload, platform: "android" },
        { ...payload, platform: "ios", update_url: url(str(data, "ios_update_url")) }
      ]));
    } else {
      if (!Object.hasOwn(platforms, platform)) throw new Error("اختر المنصة.");
      await persist("app_updates", { ...payload, platform }, record);
    }
  }

  const blockTypes = {
    banners: "البانرات الإعلانية", today_deals: "عروض اليوم", featured_stores: "متاجر قريبة منك",
    categories: "الأقسام", new_products: "أحدث المنتجات", featured_products: "متاح للطلب",
    heading: "عنوان", text: "نص", spacer: "مسافة"
  };
  const builtInBlocks = Object.keys(blockTypes).slice(0, 6);
  const defaultBlocks = () => builtInBlocks.map(type => ({ type, enabled: true }));
  const preferences = {
    app_maintenance_mode: ["وضع الصيانة", "boolean", false],
    notification_promotions_enabled: ["إرسال إشعارات الكوبونات والعروض للعملاء المشتركين", "boolean", false],
    app_minimum_order_amount: ["الحد الأدنى لأصناف طلب كل متجر (ج.م)", "number", 0],
    shop_order_commission_percent: ["عمولة المنصة من طلبات المتاجر الجديدة (%)", "number", 5],
    app_payment_cash_enabled: ["السماح بالدفع النقدي", "boolean", true],
    app_payment_card_enabled: ["السماح بالدفع بالبطاقة", "boolean", true],
    app_payment_wallet_enabled: ["السماح بالدفع بالمحفظة", "boolean", true],
    admin_instapay_address: ["عنوان إنستاباي لاستقبال شحن المحافظ", "string", ""],
    admin_instapay_phone: ["هاتف إنستاباي لاستقبال شحن المحافظ", "string", ""]
  };
  const globalGroups = {
    "بيانات التواصل": [
      ["بريد الدعم", "support_email", "email", ""],
      ["هاتف الدعم", "support_phone", "tel", ""],
      ["موقع الدعم", "support_website", "url", ""]
    ],
    "التوصيل": [
      ["رسوم التوصيل الأساسية (ج.م)", "app_delivery_base_fee", "number"],
      ["الرسوم لكل كيلومتر (ج.م)", "app_delivery_fee_per_km", "number"],
      ["أقصى مسافة للتوصيل (كم)", "app_delivery_max_distance", "number"],
      ["الوقت التقديري للتوصيل (دقيقة)", "app_delivery_estimated_time", "number"],
      ["رسوم الكيلومتر للمتاجر المتعددة (ج.م)", "multi_store_delivery_fee_per_km", "number"],
      ["مسافة بدء رسوم المتاجر المتعددة (كم)", "multi_store_delivery_min_distance", "number"],
      ["تطبيق رسوم المتاجر المتعددة", "multi_store_delivery_fee_enabled", "boolean"]
    ]
  };
  const renderers = { banners: renderBanners, coupons: renderCoupons, updates: renderUpdates };
  const editors = { banners: bannerEditor, coupons: couponEditor, updates: updateEditor };

  function layoutValue(row) {
    if (!row) return defaultBlocks();
    const config = JSON.parse(row.setting_value);
    if (config.version !== 1 || !Array.isArray(config.blocks) || config.blocks.length > 40
        || config.blocks.some(block => !block || !Object.hasOwn(blockTypes, block.type))) {
      throw new Error("إعداد الواجهة المنشور لا يطابق صيغة الصفحة الرئيسية الحالية.");
    }
    return config.blocks;
  }

  function renderLayout(view) {
    const list = view.blocks.map((block, index) => `<li class="marketing-block">
      <div><strong>${html(blockTypes[block.type])}</strong>
        ${block.title || block.text ? `<p>${html(block.title || block.text)}</p>` : ""}
        ${block.type === "spacer" ? `<p>${n.format(block.spacing ?? 16)} px</p>` : ""}
        ${block.enabled === false ? badge("مخفي", "secondary") : ""}
      </div>
      ${tools(
        `<button type="button" class="btn btn-outline btn-sm" data-marketing-action="block-up" data-record="${index}" aria-label="تحريك لأعلى"${index ? "" : " disabled"}>↑</button>`,
        `<button type="button" class="btn btn-outline btn-sm" data-marketing-action="block-down" data-record="${index}" aria-label="تحريك لأسفل"${index < view.blocks.length - 1 ? "" : " disabled"}>↓</button>`,
        button("block-edit", "خصائص", index), button("block-remove", "إزالة", index, "danger"))}</li>`).join("");
    view.content.innerHTML = `<ol class="marketing-blocks" aria-label="ترتيب البلوكات">${list}</ol>
      ${list ? "" : '<p class="dashboard-status">لا توجد بلوكات. أضف بلوكًا لعرضه في التطبيق.</p>'}
      <details><summary>معاينة إعداد JSON</summary>
        <pre class="marketing-json" dir="ltr">${html(JSON.stringify({ version: 1, blocks: view.blocks }, null, 2))}</pre>
      </details>`;
  }

  function layoutChanged(view) {
    view.dirty = true;
    renderLayout(view);
    status(view, "تعديلات بانتظار النشر.");
  }

  function blockEditor(view, index = -1) {
    const block = view.blocks[index] || {};
    const unused = Object.entries(blockTypes).filter(([type]) => type === block.type || !builtInBlocks.includes(type)
      || !view.blocks.some(existing => existing.type === type));
    const context = popup(view, index < 0 ? "إضافة بلوك" : "خصائص البلوك", editor("block",
      select("نوع البلوك", "type", unused, block.type || unused[0][0]) +
      select("ظاهر في التطبيق", "enabled", yesNo, block.enabled !== false) +
      field("العنوان", "title", block.title, "text", 'maxlength="120"') +
      field("ارتفاع المسافة (px)", "spacing", block.spacing ?? 16, "number", 'min="0" max="160" step="1"') +
      textarea("النص", "text", block.text), "تطبيق"), block);
    context.index = index;
    updateBlockFields($("marketingDialogBody").querySelector("form"));
  }

  function updateBlockFields(form) {
    const type = form.elements.type.value;
    for (const [name, enabled, needed] of [
      ["title", type !== "spacer", type === "heading"], ["text", type === "text", type === "text"],
      ["spacing", type === "spacer", type === "spacer"]
    ]) {
      const input = form.elements[name];
      input.closest("label").hidden = !enabled;
      input.disabled = !enabled;
      input.required = needed;
    }
    form.elements.text.maxLength = 2000;
  }

  function saveBlock(data, { view, index }) {
    const type = str(data, "type");
    const block = { type, enabled: flag(data, "enabled") };
    if (str(data, "title")) block.title = str(data, "title");
    if (type === "text") block.text = str(data, "text");
    if (type === "spacer") block.spacing = numeric(data, "spacing");
    if ((type === "heading" && !block.title) || (type === "text" && !block.text)) {
      throw new Error("أدخل محتوى البلوك.");
    }
    if (index < 0) view.blocks.push(block);
    else view.blocks[index] = block;
    layoutChanged(view);
  }

  function group(title, fields) {
    return `<fieldset class="marketing-settings-group"><legend>${title}</legend><div class="form-grid">${fields}</div></fieldset>`;
  }

  function renderSettings(view) {
    const pref = (key) => {
      const [label, type, fallback] = preferences[key];
      const value = view.preferences[key]?.setting_value ?? fallback;
      if (type === "boolean") return select(label, key, yesNo, value);
      return field(label, key, value, type === "number" ? "number" : "text",
        type === "number" ? `required ${nonnegative}${key === "shop_order_commission_percent" ? ' max="100"' : ""}` : "");
    };
    const sections = Object.entries(globalGroups).map(([title, fields]) => group(title, fields.map(([label, name, type]) => {
      const value = view.global?.[name];
      if (type === "boolean") return select(label, name, yesNo, value === true);
      const range = name === "app_delivery_estimated_time" ? int : nonnegative;
      return field(label, name, value, type, type === "number" ? required + " " + range : required);
    }).join("")));
    sections.push(group("الطلبات والعمولة", ["app_maintenance_mode", "app_minimum_order_amount", "shop_order_commission_percent"].map(pref).join("")));
    sections.push(group("الدفع وشحن المحافظ", ["app_payment_cash_enabled", "app_payment_card_enabled", "app_payment_wallet_enabled",
      "admin_instapay_address", "admin_instapay_phone"].map(pref).join("")));
    sections.push(group("الإشعارات التسويقية", pref("notification_promotions_enabled")));
    view.content.innerHTML = `<form id="marketingSettingsForm">${sections.join("")}</form>`;
  }

  async function loadView(view, discard = false) {
    if (!session || view.saving) return;
    if (view.dirty && !discard) return;
    view.controller?.abort();
    const controller = new AbortController();
    view.controller = controller;
    const { signal } = controller;
    status(view, "جارٍ التحميل…");
    try {
      if (view.key === "layout") {
        const row = await read(supabase.from("settings").select("setting_value, updated_at").eq("setting_key", "home_ui_config").maybeSingle(), signal);
        if (signal.aborted) return;
        view.blocks = layoutValue(row);
        view.layoutSettings = row;
        renderLayout(view);
      } else if (view.key === "settings") {
        const [global, rows] = await Promise.all([
          read(supabase.from("app_settings").select("*").order("id").limit(1).maybeSingle(), signal),
          read(supabase.from("settings").select("setting_key, setting_value, updated_at").in("setting_key", Object.keys(preferences)), signal)
        ]);
        if (signal.aborted) return;
        if (!global) throw new Error("سجل إعدادات التطبيق غير متاح في قاعدة البيانات.");
        view.global = global;
        view.preferences = Object.fromEntries(rows.map(row => [row.setting_key, row]));
        renderSettings(view);
      } else {
        const data = await loadRecords(view, signal);
        if (signal.aborted) return;
        view.data = data;
        renderers[view.key](view);
      }
      view.dirty = false;
      status(view, "");
      return true;
    } catch (error) {
      if (!signal.aborted) status(view, error.message, true);
    } finally {
      if (view.controller === controller) view.controller = null;
    }
  }

  async function publish(view) {
    if (view.saving || view.controller) return;
    const form = $("marketingSettingsForm");
    if (view.key === "layout" ? !view.blocks : !form?.reportValidity()) return;
    const data = view.key === "settings" ? new FormData(form) : null;
    const owner = session;
    view.saving = true;
    const controls = [...view.node.querySelectorAll("button, input, select")].filter(input => !input.disabled);
    controls.forEach(input => { input.disabled = true; });
    status(view, "جارٍ الحفظ…");
    try {
      if (view.key === "layout") {
        const setting = { setting_key: "home_ui_config", setting_type: "json", setting_value: JSON.stringify({ version: 1, blocks: view.blocks }),
          description: "إعداد الصفحة الرئيسية في تطبيق سوق التل", is_public: true, updated_at: new Date().toISOString() };
        let query = supabase.from("settings");
        if (view.layoutSettings) {
          query = query.update(setting).eq("setting_key", setting.setting_key);
          const version = view.layoutSettings.updated_at;
          query = version == null ? query.is("updated_at", null) : query.eq("updated_at", version);
        } else query = query.insert(setting);
        const rows = await read(query.select("setting_key"));
        if (!rows?.length) throw new Error("تم تعديل الواجهة في جلسة أخرى. حدّث الصفحة وأعد تطبيق تعديلاتك.");
      } else {
        const global = Object.fromEntries(Object.values(globalGroups).flat().map(([, key, type]) => [
          key, type === "boolean" ? flag(data, key) : type === "number" ? numeric(data, key) : optional(data, key)
        ]));
        global.support_website = url(global.support_website);
        const keys = Object.fromEntries(Object.keys(preferences).map(key => [key, str(data, key)]));
        await read(supabase.rpc("admin_publish_market_settings", {
          p_global: global, p_preferences: keys, p_expected_at: view.global.updated_at
        }));
      }
      if (owner === session) {
        view.saving = false;
        const loaded = await loadView(view, true);
        if (owner === session && loaded) status(view, view.key === "layout" ? "تم نشر الواجهة." : "تم حفظ الإعدادات.");
      }
    } catch (error) {
      if (owner === session) status(view, error.message, true);
    } finally {
      view.saving = false;
      controls.forEach(input => { input.disabled = false; });
    }
  }

  function confirmRecord(view, record, action) {
    const target = record.title || record.name || record.latest_version || record.code;
    const title = action === "delete" ? "حذف السجل" : (record.is_active ? "إيقاف السجل" : "تفعيل السجل");
    popup(view, title, editor(action, `<p class="full-width">${title} «${html(target)}»؟</p>`, title), record);
  }

  async function onModalSubmit(event) {
    event.preventDefault();
    const form = event.target;
    const state = modalState;
    if (!session || !state || state.session !== session || saving) return;
    const action = form.dataset.marketingForm;
    const data = new FormData(form);
    const { view, record } = state;
    saving = true;
    const submit = form.querySelector('button[type="submit"]');
    submit.disabled = true;
    modalStatus("جارٍ الحفظ…");
    try {
      if (action === "banner") await saveBanner(data, record, state.session);
      if (action === "coupon") await saveCoupon(data, record, state.stores);
      if (action === "update") await saveUpdate(data, record);
      if (action === "block") saveBlock(data, state);
      if (action === "delete" || action === "toggle") {
        const table = supabase.from(records[view.key]);
        const changes = { is_active: !record.is_active };
        if (record.updated_at) changes.updated_at = new Date().toISOString();
        const query = action === "delete" ? table.delete() : table.update(changes);
        await write(query.eq("id", record.id).eq("is_active", record.is_active), record.updated_at);
      }
      if (state !== modalState) return;
      $("marketingDialog").close();
      if (action !== "block") await loadView(view, true);
    } catch (error) {
      if (state === modalState) modalStatus(error.message, true);
    } finally {
      saving = false;
      submit.disabled = false;
    }
  }

  function onViewClick(event, view) {
    const el = event.target.closest("[data-marketing-action]");
    if (!el || !session || view.saving) return;
    const action = el.dataset.marketingAction;
    if (action === "refresh") {
      if (!view.dirty || window.confirm("تجاهل التعديلات غير المحفوظة وإعادة التحميل؟")) loadView(view, true);
      return;
    }
    if (action === "save") {
      publish(view);
      return;
    }
    if (view.key === "layout" && view.blocks && !view.controller) {
      const i = Number(el.dataset.record);
      if (action === "block-add") {
        if (view.blocks.length >= 40) status(view, "الحد الأقصى ٤٠ بلوكًا.", true);
        else blockEditor(view);
      } else if (view.blocks[i] && action === "block-edit") blockEditor(view, i);
      else if (view.blocks[i] && action === "block-remove") {
        view.blocks.splice(i, 1);
        layoutChanged(view);
      } else {
        const to = action === "block-up" ? i - 1 : i + 1;
        if (view.blocks[i] && view.blocks[to]) {
          [view.blocks[i], view.blocks[to]] = [view.blocks[to], view.blocks[i]];
          layoutChanged(view);
          view.content.querySelector(`[data-marketing-action="${action}"][data-record="${to}"]:enabled, [data-marketing-action="block-edit"][data-record="${to}"]`)?.focus();
        }
      }
      return;
    }
    const record = view.data?.find(row => row.id === el.dataset.record);
    if (action === "add") editors[view.key](view);
    if (action === "edit" && record) editors[view.key](view, record);
    if (action === "delete" || action === "toggle") {
      if (record) confirmRecord(view, record, action);
    }
  }

  let initialized = false;

  window.AdminMarketingSettings = {
    init(client) {
      supabase = client;
      if (initialized) return;
      initialized = true;
      for (const node of document.querySelectorAll("[data-marketing-view]")) {
        const key = node.dataset.marketingView;
        const view = { node, key, content: node.querySelector("[data-marketing-content]"), filters: node.querySelector(".delivery-filters") };
        views[node.id] = view;
        node.addEventListener("click", event => onViewClick(event, view));
        view.filters?.addEventListener("submit", event => { event.preventDefault(); loadView(view, true); });
        if (key === "settings") {
          node.addEventListener("input", event => {
            if (!event.target.closest("#marketingSettingsForm")) return;
            view.dirty = true;
            status(view, "تعديلات بانتظار الحفظ.");
          });
          node.addEventListener("submit", event => { event.preventDefault(); publish(view); });
        }
      }
      const dialog = $("marketingDialog");
      dialog.addEventListener("click", event => {
        if (event.target.closest("[data-marketing-close]") && !saving) dialog.close();
      });
      dialog.addEventListener("cancel", event => { if (saving) event.preventDefault(); });
      dialog.addEventListener("close", () => { if (!dialog.open) modalState = null; });
      dialog.addEventListener("submit", onModalSubmit);
      dialog.addEventListener("change", event => {
        const form = event.target.form;
        if (form?.dataset.marketingForm === "banner" && event.target.name === "target_type") updateBannerTargets(form, modalState);
        if (form?.dataset.marketingForm === "block" && event.target.name === "type") updateBlockFields(form);
        if (form?.dataset.marketingForm === "update" && event.target.name === "platform") updateUpdateFields(form);
      });
    },
    setSession(userId) {
      if (session === userId) return;
      session = userId;
      active = null;
      modalState = null;
      $("marketingDialog")?.close();
      for (const view of Object.values(views)) {
        view.controller?.abort();
        view.blocks = view.data = view.global = view.preferences = view.layoutSettings = null;
        view.dirty = false;
        view.filters?.reset();
        view.node.querySelector("[data-marketing-rows]")?.replaceChildren();
        view.content?.replaceChildren();
        status(view, "");
      }
    },
    show(tabId) {
      const target = views[tabId];
      if (active === target) return;
      active?.controller?.abort();
      active = target;
      if (target) loadView(target);
    }
  };
})();
