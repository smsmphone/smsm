const COOKIE = "smsm_session";
const encoder = new TextEncoder();
const decoder = new TextDecoder();

function json(data, status = 200, headers = {}) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store", ...headers }
  });
}
function b64(bytes) {
  let s = "";
  for (const b of new Uint8Array(bytes)) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}
function unb64(s) {
  s = s.replace(/-/g, "+").replace(/_/g, "/");
  while (s.length % 4) s += "=";
  const raw = atob(s);
  return Uint8Array.from(raw, c => c.charCodeAt(0));
}
function cookieValue(request, name) {
  const header = request.headers.get("Cookie") || "";
  const part = header.split(";").map(x => x.trim()).find(x => x.startsWith(name + "="));
  return part ? decodeURIComponent(part.slice(name.length + 1)) : "";
}
function setCookie(value, maxAge = 604800) {
  return `${COOKIE}=${encodeURIComponent(value)}; Path=/; HttpOnly; Secure; SameSite=Strict; Max-Age=${maxAge}`;
}
function clearCookie() {
  return `${COOKIE}=; Path=/; HttpOnly; Secure; SameSite=Strict; Max-Age=0`;
}
async function passwordHash(password, saltText) {
  const salt = saltText ? unb64(saltText) : crypto.getRandomValues(new Uint8Array(16));
  const key = await crypto.subtle.importKey("raw", encoder.encode(password), "PBKDF2", false, ["deriveBits"]);
  const bits = await crypto.subtle.deriveBits({ name: "PBKDF2", salt, iterations: 120000, hash: "SHA-256" }, key, 256);
  return "pbkdf2$120000$" + b64(salt) + "$" + b64(bits);
}
async function verifyPassword(password, stored) {
  const parts = String(stored || "").split("$");
  if (parts.length !== 4 || parts[0] !== "pbkdf2") return false;
  const candidate = await passwordHash(password, parts[2]);
  const a = encoder.encode(candidate), b = encoder.encode(stored);
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
  return diff === 0;
}
async function signSession(user) {
  const payload = b64(encoder.encode(JSON.stringify({ sub: user.id, exp: Date.now() + 604800000 })));
  const key = await crypto.subtle.importKey("raw", encoder.encode(user.password_hash), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const signature = await crypto.subtle.sign("HMAC", key, encoder.encode(payload));
  return payload + "." + b64(signature);
}
async function currentUser(request, env) {
  const token = cookieValue(request, COOKIE);
  if (!token || !token.includes(".")) return null;
  try {
    const [payloadPart, signaturePart] = token.split(".");
    const payload = JSON.parse(decoder.decode(unb64(payloadPart)));
    if (!payload.sub || payload.exp < Date.now()) return null;
    const user = await env.DB.prepare("SELECT id, username, display_name, password_hash, role, branch_id, is_active FROM users WHERE id = ?").bind(payload.sub).first();
    if (!user || !user.is_active) return null;
    const key = await crypto.subtle.importKey("raw", encoder.encode(user.password_hash), { name: "HMAC", hash: "SHA-256" }, false, ["verify"]);
    const valid = await crypto.subtle.verify("HMAC", key, unb64(signaturePart), encoder.encode(payloadPart));
    return valid ? user : null;
  } catch { return null; }
}
function publicUser(user) {
  return { id: user.id, username: user.username, display_name: user.display_name, role: user.role, branch_id: user.branch_id, is_active: !!user.is_active };
}
function isManager(user) { return user.role === "owner" || user.role === "business_manager"; }
function canSeeBranch(user, branchId) { return isManager(user) || user.branch_id === branchId; }
async function body(request) {
  try { return await request.json(); } catch { return {}; }
}
function id() { return crypto.randomUUID(); }
function validPassword(p) { return typeof p === "string" && p.length >= 10 && p.length <= 200; }

async function api(request, env) {
  const url = new URL(request.url), path = url.pathname, method = request.method;
  if (path === "/api/health" && method === "GET") {
    try {
      await env.DB.prepare("SELECT 1").first();
      const row = await env.DB.prepare("SELECT COUNT(*) AS count FROM users").first();
      return json({ ok: true, database: "connected", setup_required: Number(row.count) === 0 });
    } catch { return json({ ok: false, database: "unavailable" }, 503); }
  }

  if (path === "/api/setup" && method === "POST") {
    const input = await body(request);
    if (!input.display_name || !/^[a-zA-Z0-9_.-]{3,40}$/.test(input.username || "") || !validPassword(input.password))
      return json({ error: "اكتب الاسم واسم مستخدم صحيح وكلمة مرور 10 أحرف على الأقل." }, 400);
    const count = await env.DB.prepare("SELECT COUNT(*) AS count FROM users").first();
    if (Number(count.count) !== 0) return json({ error: "تم إعداد النظام بالفعل. سجّل الدخول." }, 409);
    const user = { id: id(), username: input.username, display_name: input.display_name, password_hash: await passwordHash(input.password), role: "owner", branch_id: null, is_active: 1 };
    try {
      await env.DB.prepare("INSERT INTO users (id, username, display_name, password_hash, role, branch_id) VALUES (?, ?, ?, ?, 'owner', NULL)")
        .bind(user.id, user.username, user.display_name, user.password_hash).run();
    } catch { return json({ error: "تعذر إنشاء حساب المؤسس. ربما تم إعداد حساب بالفعل." }, 409); }
    const token = await signSession(user);
    return json({ ok: true, user: publicUser(user) }, 200, { "Set-Cookie": setCookie(token) });
  }

  if (path === "/api/login" && method === "POST") {
    const input = await body(request);
    const user = await env.DB.prepare("SELECT id, username, display_name, password_hash, role, branch_id, is_active FROM users WHERE username = ?").bind(String(input.username || "")).first();
    if (!user || !user.is_active || !(await verifyPassword(String(input.password || ""), user.password_hash)))
      return json({ error: "اسم المستخدم أو كلمة المرور غير صحيحة." }, 401);
    return json({ ok: true, user: publicUser(user) }, 200, { "Set-Cookie": setCookie(await signSession(user)) });
  }
  if (path === "/api/logout" && method === "POST") return json({ ok: true }, 200, { "Set-Cookie": clearCookie() });

  const user = await currentUser(request, env);
  if (!user) return json({ error: "يلزم تسجيل الدخول." }, 401);
  if (path === "/api/me" && method === "GET") return json({ user: publicUser(user) });

  if (path === "/api/branches" && method === "GET") {
    const result = isManager(user)
      ? await env.DB.prepare("SELECT id, name, code, is_active, created_at FROM branches ORDER BY name").all()
      : await env.DB.prepare("SELECT id, name, code, is_active, created_at FROM branches WHERE id = ?").bind(user.branch_id).all();
    return json({ branches: result.results });
  }
  if (path === "/api/branches" && method === "POST") {
    if (user.role !== "owner") return json({ error: "إنشاء الفروع من صلاحية المؤسس فقط." }, 403);
    const input = await body(request);
    const name = String(input.name || "").trim(), code = String(input.code || "").trim().toUpperCase();
    if (!name || name.length > 100 || !/^[A-Z0-9_-]{2,20}$/.test(code)) return json({ error: "اكتب اسم الفرع وكودًا من حرفين إلى 20 حرفًا." }, 400);
    const branchId = id();
    try {
      await env.DB.prepare("INSERT INTO branches (id, name, code) VALUES (?, ?, ?)").bind(branchId, name, code).run();
      return json({ ok: true, branch: { id: branchId, name, code, is_active: 1 } }, 201);
    } catch { return json({ error: "كود الفرع مستخدم بالفعل." }, 409); }
  }

  if (path === "/api/users" && method === "GET") {
    let result;
    if (user.role === "owner" || user.role === "business_manager") {
      result = await env.DB.prepare("SELECT id, username, display_name, role, branch_id, is_active, created_at FROM users ORDER BY created_at DESC").all();
    } else if (user.role === "branch_manager") {
      result = await env.DB.prepare("SELECT id, username, display_name, role, branch_id, is_active, created_at FROM users WHERE branch_id = ? AND role = 'employee' ORDER BY created_at DESC").bind(user.branch_id).all();
    } else return json({ error: "غير مسموح بعرض الحسابات." }, 403);
    return json({ users: result.results });
  }
  if (path === "/api/users" && method === "POST") {
    if (user.role !== "owner") return json({ error: "إنشاء الحسابات الجديدة يحتاج موافقة المؤسس." }, 403);
    const input = await body(request);
    const role = input.role;
    if (!input.display_name || !/^[a-zA-Z0-9_.-]{3,40}$/.test(input.username || "") || !validPassword(input.password) ||
      !["business_manager", "branch_manager", "employee"].includes(role))
      return json({ error: "راجع بيانات الحساب والدور وكلمة المرور (10 أحرف على الأقل)." }, 400);
    const branchId = role === "branch_manager" || role === "employee" ? String(input.branch_id || "") : null;
    if (branchId) {
      const branch = await env.DB.prepare("SELECT id FROM branches WHERE id = ? AND is_active = 1").bind(branchId).first();
      if (!branch) return json({ error: "الفرع غير موجود أو غير نشط." }, 400);
    }
    try {
      const newId = id(), hash = await passwordHash(input.password);
      await env.DB.prepare("INSERT INTO users (id, username, display_name, password_hash, role, branch_id) VALUES (?, ?, ?, ?, ?, ?)")
        .bind(newId, input.username, input.display_name, hash, role, branchId).run();
      return json({ ok: true, user: { id: newId, username: input.username, display_name: input.display_name, role, branch_id: branchId, is_active: true } }, 201);
    } catch { return json({ error: "اسم المستخدم مستخدم بالفعل أو البيانات غير صالحة." }, 409); }
  }
  const userMatch = path.match(/^\/api\/users\/([\w-]+)$/);
  if (userMatch && method === "PATCH") {
    const target = await env.DB.prepare("SELECT id, role, branch_id FROM users WHERE id = ?").bind(userMatch[1]).first();
    if (!target) return json({ error: "الحساب غير موجود." }, 404);
    const input = await body(request);
    if (user.role === "owner") {
      if (target.id === user.id && input.is_active === false) return json({ error: "لا يمكنك إيقاف حسابك الحالي." }, 400);
      if (target.role === "owner" && target.id !== user.id) return json({ error: "لا يمكن تعديل حساب مؤسس آخر من هنا." }, 403);
    } else if (user.role === "business_manager") {
      if (!["employee", "branch_manager"].includes(target.role)) return json({ error: "غير مسموح بتعديل هذا الحساب." }, 403);
    } else if (user.role === "branch_manager") {
      if (target.branch_id !== user.branch_id || target.role !== "employee") return json({ error: "يمكنك إدارة موظفي فرعك فقط." }, 403);
    } else return json({ error: "غير مسموح." }, 403);
    if (typeof input.is_active === "boolean") await env.DB.prepare("UPDATE users SET is_active = ?, updated_at = datetime('now') WHERE id = ?").bind(input.is_active ? 1 : 0, target.id).run();
    if (user.role === "owner" && input.role && ["business_manager", "branch_manager", "employee"].includes(input.role)) {
      const branchId = ["branch_manager", "employee"].includes(input.role) ? String(input.branch_id || target.branch_id || "") : null;
      if (branchId && !await env.DB.prepare("SELECT id FROM branches WHERE id = ?").bind(branchId).first()) return json({ error: "الفرع غير موجود." }, 400);
      await env.DB.prepare("UPDATE users SET role = ?, branch_id = ?, updated_at = datetime('now') WHERE id = ?").bind(input.role, branchId, target.id).run();
    }
    return json({ ok: true });
  }

  if (path === "/api/products" && method === "GET") {
    const branchId = url.searchParams.get("branch_id") || user.branch_id;
    if (!branchId || !canSeeBranch(user, branchId)) return json({ error: "حدد فرعًا مسموحًا." }, 403);
    const result = await env.DB.prepare(`SELECT p.id, p.sku, p.barcode, p.name, p.category, p.default_price_minor, COALESCE(i.quantity_milli,0) AS quantity_milli
      FROM products p LEFT JOIN inventory i ON i.product_id = p.id AND i.branch_id = ? WHERE p.is_active = 1 ORDER BY p.name`).bind(branchId).all();
    return json({ products: result.results, branch_id: branchId });
  }
  if (path === "/api/products" && method === "POST") {
    if (!["owner", "business_manager"].includes(user.role)) return json({ error: "إضافة المنتجات من صلاحية الإدارة." }, 403);
    const input = await body(request), name = String(input.name || "").trim();
    const price = Number(input.price);
    if (!name || name.length > 160 || !Number.isSafeInteger(price) || price < 0) return json({ error: "اكتب اسم المنتج وسعرًا صحيحًا بالجنيه." }, 400);
    const productId = id();
    try {
      await env.DB.prepare("INSERT INTO products (id, sku, barcode, name, category, default_price_minor) VALUES (?, ?, ?, ?, ?, ?)")
        .bind(productId, input.sku || null, input.barcode || null, name, input.category || null, price * 100).run();
      return json({ ok: true, product: { id: productId, name, default_price_minor: price * 100 } }, 201);
    } catch { return json({ error: "كود المنتج أو الباركود مستخدم بالفعل." }, 409); }
  }
  if (path === "/api/inventory/opening" && method === "POST") {
    const input = await body(request), branchId = String(input.branch_id || user.branch_id || ""), productId = String(input.product_id || "");
    if (!branchId || !canSeeBranch(user, branchId) || !["owner", "business_manager", "branch_manager"].includes(user.role))
      return json({ error: "غير مسموح بتعديل مخزون هذا الفرع." }, 403);
    const quantity = Number(input.quantity);
    if (!productId || !Number.isFinite(quantity) || quantity < 0 || quantity > 10000000) return json({ error: "الكمية غير صحيحة." }, 400);
    const product = await env.DB.prepare("SELECT id FROM products WHERE id = ? AND is_active = 1").bind(productId).first();
    if (!product) return json({ error: "المنتج غير موجود." }, 404);
    const milli = Math.round(quantity * 1000);
    await env.DB.prepare("INSERT INTO inventory (branch_id, product_id, quantity_milli) VALUES (?, ?, ?) ON CONFLICT(branch_id, product_id) DO UPDATE SET quantity_milli = excluded.quantity_milli, updated_at = datetime('now')").bind(branchId, productId, milli).run();
    await env.DB.prepare("INSERT INTO stock_movements (id, branch_id, product_id, movement_type, quantity_milli, note, created_by) VALUES (?, ?, ?, 'opening', ?, 'رصيد افتتاحي', ?)").bind(id(), branchId, productId, milli, user.id).run();
    return json({ ok: true });
  }

  if (path === "/api/summary" && method === "GET") {
    const branchId = url.searchParams.get("branch_id") || user.branch_id;
    if (!branchId || !canSeeBranch(user, branchId)) return json({ error: "غير مسموح." }, 403);
    const [products, stock, sales] = await Promise.all([
      env.DB.prepare("SELECT COUNT(*) AS count FROM products WHERE is_active = 1").first(),
      env.DB.prepare("SELECT COUNT(*) AS count FROM inventory WHERE branch_id = ? AND quantity_milli > 0").bind(branchId).first(),
      env.DB.prepare("SELECT COUNT(*) AS count, COALESCE(SUM(total_minor),0) AS total FROM sales WHERE branch_id = ? AND date(created_at) = date('now','localtime') AND status = 'completed'").bind(branchId).first()
    ]);
    return json({ products: Number(products.count), stocked_products: Number(stock.count), invoices_today: Number(sales.count), sales_today_minor: Number(sales.total) });
  }
  return json({ error: "المسار غير موجود." }, 404);
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname.startsWith("/api/")) {
      try { return await api(request, env); }
      catch (error) { return json({ error: "حدث خطأ داخلي. حاول مرة أخرى." }, 500); }
    }
    return env.ASSETS.fetch(request);
  }
};