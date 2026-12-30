import { createClient } from "npm:@supabase/supabase-js@2";

const url = Deno.env.get("SUPABASE_URL")!;
const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const db = createClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } });
const anonKey = Deno.env.get("SUPABASE_ANON_KEY")!;
const authEmail = (username: string) => `${username.toLowerCase()}@accounts.smsmphone.invalid`;
async function signInWithPassword(username: string, password: string) {
  const client = createClient(url, anonKey, { auth: { persistSession: false, autoRefreshToken: false } });
  const { data, error } = await client.auth.signInWithPassword({ email: authEmail(username), password });
  if (error || !data.session) return null;
  return { access_token: data.session.access_token, refresh_token: data.session.refresh_token };
}
async function createAuthAccount(input: { username: string; password: string; display_name: string; role: string; branch_id: string | null }) {
  const username = input.username.toLowerCase();
  const { data, error } = await db.auth.admin.createUser({
    email: authEmail(username), password: input.password, email_confirm: true,
    user_metadata: { username, display_name: input.display_name }
  });
  if (error || !data.user) throw error || new Error("تعذر إنشاء حساب المصادقة.");

  try {
    // Supabase Auth createUser writes user_metadata; assign trusted app_metadata
    // in a separate admin operation before creating the application's profile.
    const { error: metadataError } = await db.auth.admin.updateUserById(data.user.id, {
      app_metadata: {
        ...(data.user.app_metadata || {}),
        smsm_role: input.role,
        smsm_branch_id: input.branch_id
      }
    });
    if (metadataError) throw metadataError;

    const { data: profile, error: profileError } = await db.from("users").insert({
      id: data.user.id,
      username,
      display_name: input.display_name,
      password_hash: "supabase-auth",
      role: input.role,
      branch_id: input.branch_id,
      is_active: 1
    }).select("*").single();
    if (profileError || !profile) throw profileError || new Error("تعذر إنشاء ملف الحساب.");
    return profile;
  } catch (cause) {
    await db.auth.admin.deleteUser(data.user.id);
    throw cause;
  }
}
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "GET, POST, PATCH, DELETE, OPTIONS",
  "Content-Type": "application/json; charset=utf-8",
  "Cache-Control": "no-store"
};
const reply = (data: unknown, status = 200) => new Response(JSON.stringify(data), { status, headers: cors });
const uid = () => crypto.randomUUID();
const dbUtcText = (date: Date) => date.toISOString().replace("T", " ").replace("Z", "");
const validUser=(s:string)=>/^[a-zA-Z0-9_.-]{3,40}$/.test(s||"");
const pub=(u:any)=>({id:u.id,username:u.username,display_name:u.display_name,role:u.role,branch_id:u.branch_id,is_active:!!u.is_active});
const manager=(u:any)=>["owner","system_manager"].includes(u.role);
const canBranch=(u:any,b:string)=>manager(u)||u.branch_id===b;
async function sessionUser(req:Request) {
  const header=req.headers.get("authorization")||"";
  const token=header.replace(/^Bearer\s+/i,"").trim();
  if(!token) return null;
  const {data,error}=await db.auth.getUser(token);
  if(error||!data.user) return null;
  const {data:u,error:profileError}=await db.from("users").select("*").eq("id",data.user.id).eq("is_active",1).maybeSingle();
  if(profileError) throw profileError;
  return u||null;
}
Deno.serve(async req => {
  if(req.method==="OPTIONS") return new Response(null,{headers:cors});
  const pathname=new URL(req.url).pathname;
  const suffix=pathname.includes("/functions/v1/api")?pathname.split("/functions/v1/api")[1]:pathname;
  const path=suffix.replace(/^\/api(?=\/|$)/,"")||"/";
  try {
    if(path==="/health"&&req.method==="GET"){
      const {count,error}=await db.from("users").select("id",{count:"exact",head:true});
      if(error) throw error;
      return reply({ok:true,database:"connected",setup_required:count===0});
    }
    if(path==="/setup"&&req.method==="POST"){
      const x=await req.json();
      if(!String(x.display_name||"").trim()||!validUser(x.username)||typeof x.password!=="string"||x.password.length<10||x.password.length>200)
        return reply({error:"اكتب الاسم واسم مستخدم صحيح وكلمة مرور 10 أحرف على الأقل."},400);
      const {count,error:ce}=await db.from("users").select("id",{count:"exact",head:true});
      if(ce) throw ce;
      if((count||0)>0) return reply({error:"تم إعداد النظام بالفعل. سجّل الدخول."},409);
      const username=String(x.username).toLowerCase();
      const u=await createAuthAccount({username,password:x.password,display_name:String(x.display_name).trim(),role:"owner",branch_id:null});
      const session=await signInWithPassword(username,x.password);
      if(!session) { await db.auth.admin.deleteUser(u.id); return reply({error:"تم إنشاء الحساب لكن تعذر تسجيل الدخول تلقائيًا. استخدم تسجيل الدخول."},500); }
      return reply({ok:true,user:pub(u),session});
    }
    if(path==="/login"&&req.method==="POST"){
      const x=await req.json();
      const username=String(x.username||"").trim().toLowerCase();
      const {data:u,error}=await db.from("users").select("*").eq("username",username).maybeSingle();
      if(error) throw error;
      if(!u||!u.is_active) return reply({error:"اسم المستخدم أو كلمة المرور غير صحيحة."},401);
      const session=await signInWithPassword(username,String(x.password||""));
      if(!session) return reply({error:"اسم المستخدم أو كلمة المرور غير صحيحة."},401);
      if(u.role!=="owner") return reply({error:"النظام متوقف مؤقتًا لحين استكمال الاتفاق. تواصل مع الإدارة."},423);
      return reply({ok:true,user:pub(u),session});
    }
    if(path==="/refresh"&&req.method==="POST"){
      const x=await req.json();
      const refreshToken=String(x.refresh_token||"");
      if(refreshToken.length<20||refreshToken.length>4096)return reply({error:"انتهت الجلسة. سجّل الدخول مرة أخرى."},401);
      const client=createClient(url,anonKey,{auth:{persistSession:false,autoRefreshToken:false}});
      const {data,error}=await client.auth.refreshSession({refresh_token:refreshToken});
      if(error||!data.session)return reply({error:"انتهت الجلسة. سجّل الدخول مرة أخرى."},401);
      return reply({ok:true,session:{access_token:data.session.access_token,refresh_token:data.session.refresh_token}});
    }
    if(path==="/logout"&&req.method==="POST"){
      const token=(req.headers.get("Authorization")||"").replace(/^Bearer\\s+/i,"").trim();
      let x:any={};
      try { x=await req.json(); } catch { /* Missing or empty logout body: return a controlled 401 below. */ }
      const refreshToken=String(x?.refresh_token||"");
      if(!token||refreshToken.length<20||refreshToken.length>4096)
        return reply({error:"تعذر إنهاء الجلسة. سجّل الدخول مرة أخرى."},401);
      const client=createClient(url,anonKey,{auth:{persistSession:false,autoRefreshToken:false}});
      const {data,error:setError}=await client.auth.setSession({access_token:token,refresh_token:refreshToken});
      if(setError||!data.session) return reply({error:"الجلسة غير صالحة أو انتهت."},401);
      const {error:signOutError}=await client.auth.signOut({scope:"local"});
      if(signOutError) throw signOutError;
      return reply({ok:true});
    }
    const u=await sessionUser(req);
    if(!u) return reply({error:"يلزم تسجيل الدخول."},401);
    if(u.role!=="owner") return reply({error:"النظام متوقف مؤقتًا لحين استكمال الاتفاق. تواصل مع الإدارة."},423);
    if(path==="/me"&&req.method==="GET") return reply({user:pub(u)});
    if(path==="/branches"&&req.method==="GET"){
      let q=db.from("branches").select("id,name,code,is_active,created_at").order("name");
      if(!manager(u)) q=q.eq("id",u.branch_id);
      const {data,error}=await q; if(error) throw error; return reply({branches:data});
    }
    if(path==="/branches"&&req.method==="POST"){
      if(u.role!=="owner") return reply({error:"إنشاء الفروع من صلاحية المؤسس فقط."},403);
      const x=await req.json(),name=String(x.name||"").trim(),code=String(x.code||"").trim().toUpperCase();
      if(!name||name.length>100||!/^[A-Z0-9_-]{2,20}$/.test(code)) return reply({error:"اكتب اسم الفرع وكودًا من حرفين إلى 20 حرفًا."},400);
      const b={id:uid(),name,code,is_active:1}; const {error}=await db.from("branches").insert(b);
      if(error) return reply({error:"كود الفرع مستخدم بالفعل."},409); return reply({ok:true,branch:b},201);
    }
    if(path==="/users"&&req.method==="GET"){
      if(u.role!=="owner") return reply({error:"عرض الحسابات من صلاحية المؤسس فقط."},403);
      let q=db.from("users").select("id,username,display_name,role,branch_id,is_active,created_at").order("created_at",{ascending:false});
      
      const {data,error}=await q; if(error) throw error; return reply({users:data});
    }
    if(path==="/users"&&req.method==="POST"){
      if(u.role!=="owner") return reply({error:"إدارة الحسابات من صلاحية المؤسس فقط."},403);
      const x=await req.json(),role=x.role;
      const allowed=u.role==="owner"?["system_manager","employee"]:["employee"];
      if(!String(x.display_name||"").trim()||!validUser(x.username)||typeof x.password!=="string"||x.password.length<10||!allowed.includes(role))
        return reply({error:"راجع بيانات الحساب والدور وكلمة المرور (10 أحرف على الأقل)."},400);
      const branch_id=role==="employee"?String(x.branch_id||""):null;
      if(role==="employee"&&!branch_id)return reply({error:"يجب تحديد الفرع."},400);
      if(branch_id){const {data:b}=await db.from("branches").select("id").eq("id",branch_id).eq("is_active",1).maybeSingle();if(!b)return reply({error:"الفرع غير موجود أو غير نشط."},400);}
      let nu:any;
      try {
        nu=await createAuthAccount({username:String(x.username).toLowerCase(),password:x.password,display_name:String(x.display_name).trim(),role,branch_id});
      } catch(error) {
        console.error("auth user create failed",error);
        return reply({error:"تعذر إنشاء حساب Supabase Auth. تأكد أن اسم المستخدم غير مستخدم."},409);
      }
      return reply({ok:true,user:pub(nu)},201);
    }
    const um=path.match(/^\/users\/([\w-]+)$/);
    if(um&&req.method==="PATCH"){
      const {data:t}=await db.from("users").select("id,role,branch_id").eq("id",um[1]).maybeSingle();
      if(!t)return reply({error:"الحساب غير موجود."},404);
      const x=await req.json();
      if(u.role==="owner"){if(t.id===u.id&&x.is_active===false)return reply({error:"لا يمكنك إيقاف حسابك الحالي."},400);if(t.role==="owner"&&t.id!==u.id)return reply({error:"لا يمكن تعديل حساب مؤسس آخر من هنا."},403);}
      else return reply({error:"إدارة الحسابات من صلاحية المؤسس فقط."},403);
      const patch:any={};if(typeof x.is_active==="boolean")patch.is_active=x.is_active?1:0;
      if(u.role==="owner"&&x.role&&["system_manager","employee"].includes(x.role)){patch.role=x.role;patch.branch_id=x.role==="employee"?String(x.branch_id||t.branch_id||""):null;}
      if(Object.keys(patch).length){patch.updated_at=new Date().toISOString();const {error}=await db.from("users").update(patch).eq("id",t.id);if(error)throw error;}
      return reply({ok:true});
    }
    const productEditMatch=path.match(/^\/products\/([^/]+)$/);
    if(productEditMatch&&req.method==="PATCH"){
      if(!["owner","system_manager"].includes(u.role))return reply({error:"تعديل المنتجات والمخزون متاح لحسن فقط."},403);
      const x=await req.json(),b=String(x.branch_id||u.branch_id||""),name=String(x.name||"").trim(),price=Number(x.price),quantity=Number(x.quantity);
      if(!b||!canBranch(u,b))return reply({error:"حدد فرعًا مسموحًا."},403);
      if(!name||name.length>160||!Number.isSafeInteger(price)||price<0||!Number.isFinite(quantity)||quantity<0||quantity>1000000000)return reply({error:"راجع اسم المنتج والسعر والكمية."},400);
      const {data,error}=await db.rpc("smsm_update_product_and_stock",{p_user_id:u.id,p_product_id:productEditMatch[1],p_branch_id:b,p_name:name,p_price_minor:price*100,p_quantity_milli:Math.round(quantity*1000)});
      if(error)return reply({error:error.message||"تعذر تعديل المنتج والمخزون."},400);
      return reply(data);
    }
    if(path==="/products"&&req.method==="GET"){
      const b=new URL(req.url).searchParams.get("branch_id")||u.branch_id;
      if(!b||!canBranch(u,b))return reply({error:"حدد فرعًا مسموحًا."},403);
      const {data:p,error}=await db.from("products").select("id,sku,barcode,name,category,default_price_minor,is_active").eq("is_active",1).order("name");if(error)throw error;
      const {data:i,error:ie}=await db.from("inventory").select("product_id,quantity_milli,low_stock_threshold_milli").eq("branch_id",b);if(ie)throw ie;
      const qty=new Map((i||[]).map(z=>[z.product_id,z]));
      return reply({products:(p||[]).map(z=>({...z,quantity_milli:qty.get(z.id)?.quantity_milli||0,low_stock_threshold_milli:qty.get(z.id)?.low_stock_threshold_milli??2000})),branch_id:b});
    }
    if(path==="/products"&&req.method==="POST"){
      if(!["owner","system_manager"].includes(u.role))return reply({error:"إضافة المنتجات من صلاحية الإدارة."},403);
      const x=await req.json(),name=String(x.name||"").trim(),price=Number(x.price),quantity=Number(x.quantity),b=String(x.branch_id||u.branch_id||"");
      if(!b||!canBranch(u,b))return reply({error:"حدد فرعًا مسموحًا."},403);
      if(!name||name.length>160||!Number.isFinite(price)||!Number.isSafeInteger(Math.round(price*100))||price<0||!Number.isFinite(quantity)||quantity<0||quantity>10000000||!Number.isSafeInteger(Math.round(quantity*1000)))return reply({error:"اكتب اسم المنتج وسعرًا وكمية صحيحة."},400);
      const p={id:uid(),sku:null,barcode:null,name,category:x.category||null,default_price_minor:Math.round(price*100),is_active:1};
      const {data,error}=await db.rpc("smsm_create_product_with_stock",{p_id:p.id,p_name:name,p_price_minor:p.default_price_minor,p_branch_id:b,p_quantity_milli:Math.round(quantity*1000),p_user_id:u.id});
      if(error){console.error("create product with stock failed",error);return reply({error:"تعذر حفظ المنتج وإضافته للمخزون. "+(error.message||"")},409);}
      return reply({ok:true,product:p,inventory:data},201);
    }
    if(path==="/inventory-restock"&&req.method==="POST"){
      if(!["owner","system_manager"].includes(u.role))return reply({error:"زيادة كميات المخزون متاحة للإدارة فقط."},403);
      const x=await req.json(),b=String(x.branch_id||u.branch_id||""),productId=String(x.product_id||"").trim();
      const quantity=Number(x.quantity_milli),note=String(x.note||"").trim();
      if(!b||!canBranch(u,b))return reply({error:"غير مسموح بتعديل مخزون هذا الفرع."},403);
      if(!productId||!Number.isSafeInteger(quantity)||quantity<=0||quantity>10000000000000||note.length>180)
        return reply({error:"راجع المنتج والكمية والملاحظة."},400);
      const {data,error}=await db.rpc("smsm_restock_product",{p_user_id:u.id,p_branch_id:b,p_product_id:productId,p_quantity_milli:quantity,p_note:note||null});
      if(error){console.error("inventory restock failed",error);return reply({error:"تعذر إضافة الكمية للمخزون. راجع البيانات وحاول مرة أخرى."},409);}
      return reply({ok:true,inventory:data},201);
    }
    if(path==="/basic-drawer-movements"&&req.method==="POST"){
      const x=await req.json(),b=String(x.branch_id||u.branch_id||""),amount=Number(x.amount_minor);
      const type=String(x.movement_type||""),description=String(x.description||"").trim();
      if(!b||!canBranch(u,b))return reply({error:"غير مسموح بتسجيل حركة في هذا الفرع."},403);
      if(!["deposit","withdrawal"].includes(type)||!Number.isSafeInteger(amount)||amount<=0||amount>100000000000||!description||description.length>180)
        return reply({error:"راجع نوع الحركة والمبلغ واسم الشخص أو المعاملة."},400);
      const {data,error}=await db.rpc("smsm_record_drawer_movement",{p_user_id:u.id,p_branch_id:b,p_drawer_key:"basic",p_movement_type:type,p_amount_minor:amount,p_description:description});
      if(error)return reply({error:error.message||"تعذر تسجيل الحركة."},400);
      return reply(data,201);
    }
    if(path==="/maintenance-income"&&req.method==="POST"){
      const x=await req.json(),b=String(x.branch_id||u.branch_id||""),amount=Number(x.amount_minor),description=String(x.description||"").trim();
      if(!b||!canBranch(u,b))return reply({error:"غير مسموح بتسجيل صيانة في هذا الفرع."},403);
      if(!Number.isSafeInteger(amount)||amount<=0||amount>100000000000||!description||description.length>180)return reply({error:"راجع اسم عملية الصيانة والمبلغ."},400);
      const {data,error}=await db.rpc("smsm_record_drawer_movement",{p_user_id:u.id,p_branch_id:b,p_drawer_key:"maintenance",p_movement_type:"deposit",p_amount_minor:amount,p_description:description});
      if(error)return reply({error:error.message||"تعذر تسجيل إيراد الصيانة."},400);
      return reply(data,201);
    }
    if(path==="/hassan-drawer-withdrawals"&&req.method==="POST"){
      const x=await req.json(),b=String(x.branch_id||u.branch_id||""),amount=Number(x.amount_minor),drawer=String(x.drawer_key||""),description=String(x.description||"").trim();
      if(!["owner","system_manager"].includes(u.role))return reply({error:"سحب الأدراج من صلاحيات الإدارة فقط."},403);
      if(!b||!canBranch(u,b))return reply({error:"غير مسموح بالسحب من هذا الفرع."},403);
      if(!["basic","accessory","transaction_profit","maintenance"].includes(drawer)||!Number.isSafeInteger(amount)||amount<=0||amount>100000000000||!description||description.length>180)return reply({error:"راجع الدرج والمبلغ واسم الحركة."},400);
      const {data,error}=await db.rpc("smsm_record_drawer_movement",{p_user_id:u.id,p_branch_id:b,p_drawer_key:drawer,p_movement_type:"withdrawal",p_amount_minor:amount,p_description:description});
      if(error)return reply({error:error.message||"تعذر السحب من الدرج."},400);
      return reply(data,201);
    }
    if(path==="/independent-returns"&&req.method==="GET"){
      const b=new URL(req.url).searchParams.get("branch_id")||u.branch_id;
      if(!b||!canBranch(u,b))return reply({error:"غير مسموح بمراجعة مرتجعات هذا الفرع."},403);
      const {data,error}=await db.from("sale_returns").select("id,sale_id,invoice_number,total_minor,note,created_at,cancelled_at,sale_return_items(product_id,quantity_milli,unit_price_minor,product_name_snapshot,sale_item_id)").eq("branch_id",b).order("created_at",{ascending:false}).limit(30);
      if(error)throw error;return reply({returns:data||[],branch_id:b});
    }
    const linkedReturnEditMatch=path.match(/^\/sale-returns\/([^/]+)$/);
    if(linkedReturnEditMatch&&req.method==="PATCH"){
      const x=await req.json(),items=Array.isArray(x.items)?x.items.map((it:any)=>({sale_item_id:String(it.sale_item_id||""),quantity_milli:Number(it.quantity_milli)})):[];
      if(!items.length||items.some((it:any)=>!it.sale_item_id||!Number.isSafeInteger(it.quantity_milli)||it.quantity_milli<=0)||new Set(items.map((it:any)=>it.sale_item_id)).size!==items.length)return reply({error:"راجع أصناف المرتجع وكمياتها."},400);
      const {data:r,error:re}=await db.from("sale_returns").select("id,branch_id,sale_id").eq("id",linkedReturnEditMatch[1]).maybeSingle();
      if(re)throw re;if(!r||r.sale_id===null||!canBranch(u,r.branch_id))return reply({error:"هذه ليست فاتورة مرتجع مرتبطة أو غير مسموح."},404);
      const {data,error}=await db.rpc("smsm_update_linked_return",{p_user_id:u.id,p_return_id:r.id,p_items:items,p_note:String(x.note||"").slice(0,500)});
      if(error)return reply({error:error.message||"تعذر تعديل المرتجع المرتبط."},400);return reply(data);
    }
    const returnCancelMatch=path.match(/^\/sale-returns\/([^/]+)$/);
    if(returnCancelMatch&&req.method==="DELETE"){
      const {data:r,error:re}=await db.from("sale_returns").select("id,branch_id").eq("id",returnCancelMatch[1]).maybeSingle();
      if(re)throw re;if(!r||!canBranch(u,r.branch_id))return reply({error:"فاتورة المرتجع غير موجودة أو غير مسموح."},404);
      const {data,error}=await db.rpc("smsm_cancel_sale_return",{p_user_id:u.id,p_return_id:r.id});
      if(error)return reply({error:error.message||"تعذر إلغاء المرتجع."},400);return reply(data);
    }
    const independentReturnEditMatch=path.match(/^\/independent-returns\/([^/]+)$/);
    if(independentReturnEditMatch&&req.method==="PATCH"){
      const x=await req.json(),items=Array.isArray(x.items)?x.items.map((it:any)=>({product_id:String(it.product_id||""),quantity_milli:Number(it.quantity_milli),unit_price_minor:Number(it.unit_price_minor)})):[];
      if(!items.length||items.some((it:any)=>!it.product_id||!Number.isSafeInteger(it.quantity_milli)||it.quantity_milli<=0||!Number.isSafeInteger(it.unit_price_minor)||it.unit_price_minor<=0)||new Set(items.map((it:any)=>it.product_id)).size!==items.length)return reply({error:"راجع أصناف المرتجع والكميات والأسعار."},400);
      const {data:r,error:re}=await db.from("sale_returns").select("id,branch_id,sale_id").eq("id",independentReturnEditMatch[1]).maybeSingle();
      if(re)throw re;if(!r||r.sale_id!==null||!canBranch(u,r.branch_id))return reply({error:"هذه ليست فاتورة مرتجع مستقلة أو غير مسموح."},404);
      const {data,error}=await db.rpc("smsm_update_independent_return",{p_user_id:u.id,p_return_id:r.id,p_items:items,p_note:String(x.note||"").slice(0,500)});
      if(error)return reply({error:error.message||"تعذر تعديل المرتجع."},400);return reply(data);
    }
    if(path==="/independent-returns"&&req.method==="POST"){
      const x=await req.json(),b=String(x.branch_id||u.branch_id||"");
      if(!b||!canBranch(u,b))return reply({error:"غير مسموح بتسجيل مرتجع في هذا الفرع."},403);
      if(!Array.isArray(x.items)||!x.items.length||x.items.length>50)return reply({error:"أضف صنفًا واحدًا على الأقل للمرتجع."},400);
      const items=x.items.map((it:any)=>({product_id:String(it.product_id||""),quantity_milli:Number(it.quantity_milli),unit_price_minor:Number(it.unit_price_minor)}));
      if(items.some((it:any)=>!it.product_id||!Number.isSafeInteger(it.quantity_milli)||it.quantity_milli<=0||!Number.isSafeInteger(it.unit_price_minor)||it.unit_price_minor<=0))return reply({error:"راجع أصناف المرتجع والكميات والأسعار."},400);
      if(new Set(items.map((it:any)=>it.product_id)).size!==items.length)return reply({error:"لا تكرر المنتج نفسه في أكثر من سطر."},400);
      const {data,error}=await db.rpc("smsm_create_independent_return",{p_user_id:u.id,p_branch_id:b,p_items:items,p_note:String(x.note||"").slice(0,500)});
      if(error)return reply({error:error.message||"تعذر تسجيل المرتجع المستقل."},400);
      return reply(data,201);
    }
    if(path==="/sales"&&req.method==="POST"){
      const x=await req.json(),b=String(x.branch_id||u.branch_id||"");
      if(!b||!canBranch(u,b))return reply({error:"غير مسموح بالبيع في هذا الفرع."},403);
      if(!Array.isArray(x.items)||x.items.length===0||x.items.length>100)return reply({error:"أضف المنتجات إلى الفاتورة."},400);
      const items=[];
      for(const item of x.items){
        const product_id=String(item.product_id||""),quantity=Number(item.quantity),price=item.unit_price_minor===undefined?null:Number(item.unit_price_minor);
        if(!product_id||!Number.isFinite(quantity)||quantity<=0||quantity>100000||(price!==null&&(!Number.isSafeInteger(price)||price<0||price>100000000000)))return reply({error:"راجع المنتجات والكميات وأسعار البيع."},400);
        items.push({product_id,quantity_milli:Math.round(quantity*1000),...(price===null?{}:{unit_price_minor:price})});
      }
      const method=String(x.payment_method||"cash");
      if(method!=="cash")return reply({error:"البيع النقدي فقط متاح حاليًا."},400);
      const {data,error}=await db.rpc("smsm_create_sale_with_custom_prices",{p_user_id:u.id,p_branch_id:b,p_payment_method:method,p_customer_name:String(x.customer_name||""),p_note:String(x.note||""),p_items:items});
      if(error){console.error("create_sale",error);return reply({error:error.message||"تعذر إتمام البيع."},400);}
      return reply(data,201);
    }
    if(path==="/sales"&&req.method==="GET"){
      const b=new URL(req.url).searchParams.get("branch_id")||u.branch_id;
      if(!b||!canBranch(u,b))return reply({error:"غير مسموح."},403);
      const {data,error}=await db.from("sales").select("id,invoice_number,total_minor,paid_minor,payment_method,customer_name,created_at,status").eq("branch_id",b).order("created_at",{ascending:false}).limit(50);
      if(error)throw error;return reply({sales:data||[]});
    }
    const saleItemsMatch=path.match(/^\/sales\/([^/]+)\/items$/);
    if(saleItemsMatch&&req.method==="GET"){
      const {data:sale,error:se}=await db.from("sales").select("id,branch_id,invoice_number,status,total_minor,customer_name,note").eq("id",saleItemsMatch[1]).maybeSingle();
      if(se)throw se;if(!sale||!canBranch(u,sale.branch_id))return reply({error:"الفاتورة غير موجودة أو غير مسموح."},404);
      const {data:items,error}=await db.from("sale_items").select("id,product_id,product_name_snapshot,quantity_milli,unit_price_minor,line_total_minor").eq("sale_id",sale.id);
      if(error)throw error;
      const {data:returns,error:re}=await db.from("sale_return_items").select("sale_item_id,quantity_milli").in("return_id",(await db.from("sale_returns").select("id").eq("sale_id",sale.id).is("cancelled_at",null)).data?.map(x=>x.id)||[]);
      if(re)throw re;
      const returned=new Map<string,number>();for(const r of returns||[])returned.set(r.sale_item_id,(returned.get(r.sale_item_id)||0)+Number(r.quantity_milli));
      return reply({sale,items:(items||[]).map(x=>({...x,returned_quantity_milli:returned.get(x.id)||0,remaining_quantity_milli:Number(x.quantity_milli)-(returned.get(x.id)||0)}))});
    }
    const saleReturnMatch=path.match(/^\/sales\/([^/]+)\/returns$/);
    if(saleReturnMatch&&req.method==="POST"){
      const x=await req.json();
      const {data:sale,error:se}=await db.from("sales").select("id,branch_id").eq("id",saleReturnMatch[1]).maybeSingle();
      if(se)throw se;if(!sale||!canBranch(u,sale.branch_id))return reply({error:"الفاتورة غير موجودة أو غير مسموح."},404);
      if(!Array.isArray(x.items)||!x.items.length)return reply({error:"حدد صنفًا واحدًا على الأقل."},400);
      const items=x.items.map((it:any)=>({sale_item_id:String(it.sale_item_id||""),quantity_milli:Number(it.quantity_milli)}));
      if(items.some((it:any)=>!it.sale_item_id||!Number.isSafeInteger(it.quantity_milli)||it.quantity_milli<=0))return reply({error:"راجع الأصناف والكميات المرتجعة."},400);
      const {data,error}=await db.rpc("smsm_create_sale_return",{p_user_id:u.id,p_sale_id:sale.id,p_items:items,p_note:String(x.note||"")});
      if(error)return reply({error:error.message||"تعذر تسجيل المرتجع."},400);
      return reply(data,201);
    }
    const saleCancelMatch=path.match(/^\/sales\/([^/]+)$/);
    if(saleCancelMatch&&req.method==="DELETE"){
      const {data:sale,error:se}=await db.from("sales").select("id,branch_id").eq("id",saleCancelMatch[1]).maybeSingle();
      if(se)throw se;if(!sale||!canBranch(u,sale.branch_id))return reply({error:"الفاتورة غير موجودة أو غير مسموح."},404);
      const {data,error}=await db.rpc("smsm_cancel_sale_invoice",{p_user_id:u.id,p_sale_id:sale.id});
      if(error)return reply({error:error.message||"تعذر إلغاء الفاتورة."},400);return reply(data);
    }
    const saleEditMatch=path.match(/^\/sales\/([^/]+)$/);
    if(saleEditMatch&&req.method==="PATCH"){
      const x=await req.json();
      const {data:sale,error:se}=await db.from("sales").select("id,branch_id,customer_name,note").eq("id",saleEditMatch[1]).maybeSingle();
      if(se)throw se;if(!sale||!canBranch(u,sale.branch_id))return reply({error:"الفاتورة غير موجودة أو غير مسموح."},404);
      if(Array.isArray(x.items)){
        if(!x.items.length||x.items.length>50)return reply({error:"الفاتورة يجب أن تحتوي على صنف إلى 50 صنفًا."},400);
        const items=x.items.map((it:any)=>({product_id:String(it.product_id||""),quantity_milli:Number(it.quantity_milli),unit_price_minor:Number(it.unit_price_minor)}));
        if(items.some((it:any)=>!it.product_id||!Number.isSafeInteger(it.quantity_milli)||it.quantity_milli<=0||!Number.isSafeInteger(it.unit_price_minor)||it.unit_price_minor<0))return reply({error:"راجع الأصناف والكميات والأسعار."},400);
        if(new Set(items.map((it:any)=>it.product_id)).size!==items.length)return reply({error:"لا تكرر المنتج نفسه في أكثر من سطر."},400);
        const {data,error}=await db.rpc("smsm_update_sale_invoice",{p_user_id:u.id,p_sale_id:sale.id,p_customer_name:String(x.customer_name||"").slice(0,120),p_note:String(x.note||"").slice(0,500),p_items:items});
        if(error)return reply({error:error.message||"تعذر تعديل الفاتورة."},400);
        return reply(data);
      }
      const {error}=await db.from("sales").update({customer_name:String(x.customer_name||"").slice(0,120)||null,note:String(x.note||"").slice(0,500)||null}).eq("id",sale.id);
      if(error)throw error;
      await db.from("audit_log").insert({id:uid(),branch_id:sale.branch_id,actor_user_id:u.id,action:"update",entity_type:"sale",entity_id:sale.id,details_json:JSON.stringify({after:{customer_name:x.customer_name,note:x.note}})});
      return reply({ok:true});
    }
    if(path==="/financial-transactions"&&req.method==="POST"){
      const x=await req.json(),b=String(x.branch_id||u.branch_id||"");
      if(!b||!canBranch(u,b))return reply({error:"غير مسموح بتسجيل معاملة في هذا الفرع."},403);
      const type=String(x.transaction_type||""),amount=Number(x.amount_minor),commission=Number(x.commission_minor);
      if(!["withdrawal","deposit"].includes(type)||!Number.isSafeInteger(amount)||amount<=0||!Number.isSafeInteger(commission)||commission<0)
        return reply({error:"راجع قيمة المعاملة والعمولة."},400);
      const {data,error}=await db.rpc("smsm_record_financial_transaction",{
        p_user_id:u.id,p_branch_id:b,p_transaction_type:type,p_amount_minor:amount,
        p_commission_minor:commission,p_note:String(x.note||"")
      });
      if(error){console.error("financial transaction",error);return reply({error:error.message||"تعذر تسجيل المعاملة."},400);}
      return reply(data,201);
    }
    if(path==="/financial-transactions"&&req.method==="GET"){
      const b=new URL(req.url).searchParams.get("branch_id")||u.branch_id;
      if(!b||!canBranch(u,b))return reply({error:"غير مسموح."},403);
      const {data,error}=await db.from("financial_transactions")
        .select("id,transaction_type,amount_minor,commission_minor,note,created_at,created_by,cancelled_at")
        .eq("branch_id",b).order("created_at",{ascending:false}).limit(100);
      if(error)throw error;
      const rows=data||[];
      const creatorIds=[...new Set(rows.map(x=>x.created_by).filter(Boolean))];
      let creatorNames=new Map<string,string>();
      if(creatorIds.length){
        const {data:creators,error:creatorError}=await db.from("users").select("id,display_name").in("id",creatorIds);
        if(creatorError)throw creatorError;
        creatorNames=new Map((creators||[]).map(x=>[x.id,x.display_name||""]));
      }
      return reply({transactions:rows.map(x=>({...x,users:x.created_by?{display_name:creatorNames.get(x.created_by)||""}:null}))});
    }
    const financialCancelMatch=path.match(/^\/financial-transactions\/([^/]+)$/);
    if(financialCancelMatch&&req.method==="DELETE"){
      const {data:t,error:te}=await db.from("financial_transactions").select("id,branch_id").eq("id",financialCancelMatch[1]).maybeSingle();
      if(te)throw te;if(!t||!canBranch(u,t.branch_id))return reply({error:"المعاملة غير موجودة أو غير مسموح."},404);
      const {data,error}=await db.rpc("smsm_cancel_financial_transaction",{p_user_id:u.id,p_transaction_id:t.id});
      if(error)return reply({error:error.message||"تعذر إلغاء المعاملة."},400);return reply(data);
    }
    const financialEditMatch=path.match(/^\/financial-transactions\/([^/]+)$/);
    if(financialEditMatch&&req.method==="PATCH"){
      const x=await req.json(),amount=Number(x.amount_minor),commission=Number(x.commission_minor);
      const {data:tx,error:te}=await db.from("financial_transactions").select("id,branch_id,cancelled_at").eq("id",financialEditMatch[1]).maybeSingle();
      if(te)throw te;if(!tx||!canBranch(u,tx.branch_id))return reply({error:"المعاملة غير موجودة أو غير مسموح."},404);if(tx.cancelled_at)return reply({error:"لا يمكن تعديل معاملة ملغاة."},400);
      if(!["withdrawal","deposit"].includes(String(x.transaction_type||""))||!Number.isSafeInteger(amount)||amount<=0||!Number.isSafeInteger(commission)||commission<0)return reply({error:"راجع نوع المعاملة والمبلغ والعمولة."},400);
      const {data,error}=await db.rpc("smsm_update_financial_transaction",{p_user_id:u.id,p_transaction_id:tx.id,p_transaction_type:String(x.transaction_type),p_amount_minor:amount,p_commission_minor:commission,p_note:String(x.note||"")});
      if(error)return reply({error:error.message||"تعذر تعديل المعاملة."},400);
      return reply(data);
    }
    const cashMovementEditMatch=path.match(/^\/cash-movements\/([^/]+)$/);
    if(cashMovementEditMatch&&req.method==="PATCH"){
      const x=await req.json(),amount=Number(x.amount_minor),drawer=String(x.drawer_key||""),type=String(x.movement_type||""),description=String(x.description||"").trim();
      const {data:movement,error:mev}=await db.from("cash_movements").select("id,branch_id,movement_type,created_by,drawer_key,cancelled_at,reference_id").eq("id",cashMovementEditMatch[1]).maybeSingle();
      if(mev)throw mev;if(!movement||!canBranch(u,movement.branch_id))return reply({error:"الحركة غير موجودة أو غير مسموح."},404);if(movement.cancelled_at)return reply({error:"لا يمكن تعديل حركة ملغاة."},400);if(movement.reference_id)return reply({error:"هذه الحركة مرتبطة بفاتورة أو معاملة؛ عدّلها من سجلها الأصلي."},400);
      if(u.role==="employee"&&movement.movement_type==="withdrawal"&&movement.created_by){const {data:creator,error:ce}=await db.from("users").select("role").eq("id",movement.created_by).maybeSingle();if(ce)throw ce;if(creator&&["owner","system_manager"].includes(creator.role))return reply({error:"لا يمكن للموظف تعديل السحوبات الإدارية التي نفذها حسن."},403);}
      if(movement.drawer_key==="maintenance"&&movement.movement_type==="sale_income"){const {data,error}=await db.rpc("smsm_update_maintenance_movement",{p_user_id:u.id,p_movement_id:movement.id,p_amount_minor:amount,p_description:description});if(error)return reply({error:error.message||"تعذر تعديل عملية الصيانة."},400);return reply(data);}
      if(!["deposit","withdrawal"].includes(movement.movement_type))return reply({error:"تعديل حركات السحب والإيداع فقط متاح من هنا."},400);
      if(!["basic","accessory","transaction_profit","maintenance"].includes(drawer)||!["deposit","withdrawal"].includes(type)||!Number.isSafeInteger(amount)||amount<=0||amount>100000000000||description.length>180)return reply({error:"راجع الدرج ونوع الحركة والمبلغ والسبب."},400);
      const {data,error}=await db.rpc("smsm_update_drawer_movement",{p_user_id:u.id,p_movement_id:movement.id,p_drawer_key:drawer,p_movement_type:type,p_amount_minor:amount,p_description:description});
      if(error)return reply({error:error.message||"تعذر تعديل حركة الدرج."},400);
      return reply(data);
    }
    const cashMovementCancelMatch=path.match(/^\/cash-movements\/([^/]+)$/);
    if(cashMovementCancelMatch&&req.method==="DELETE"){
      const {data:m,error:me}=await db.from("cash_movements").select("id,branch_id,reference_id").eq("id",cashMovementCancelMatch[1]).maybeSingle();
      if(me)throw me;if(!m||!canBranch(u,m.branch_id))return reply({error:"الحركة غير موجودة أو غير مسموح."},404);if(m.reference_id)return reply({error:"هذه الحركة مرتبطة بفاتورة أو معاملة؛ ألغها من سجلها الأصلي."},400);
      const {data,error}=await db.rpc("smsm_cancel_drawer_movement",{p_user_id:u.id,p_movement_id:m.id});
      if(error)return reply({error:error.message||"تعذر إلغاء حركة الدرج."},400);return reply(data);
    }
    if(path==="/cash-movements"&&req.method==="GET"){
      const params=new URL(req.url).searchParams,b=params.get("branch_id")||u.branch_id;
      const from=params.get("from")||"",to=params.get("to")||"",type=params.get("movement_type")||"";
      if(!b||!canBranch(u,b))return reply({error:"غير مسموح بمراجعة حركات هذا الفرع."},403);
      if(type&&!["sale_income","deposit","withdrawal","expense","opening_balance","refund"].includes(type))return reply({error:"نوع الحركة غير صحيح."},400);
      const start=from?new Date(from):null,end=to?new Date(to):null;
      if((from&&!Number.isFinite(start.getTime()))||(to&&!Number.isFinite(end.getTime()))||(start&&end&&end<=start)||(start&&end&&end-start>366*24*60*60*1000))
        return reply({error:"فترة البحث غير صحيحة."},400);
      let query=db.from("cash_movements").select("id,movement_type,amount_minor,description,drawer_key,created_at,created_by,cancelled_at,reference_id").eq("branch_id",b).order("created_at",{ascending:false}).limit(300);
      if(start)query=query.gte("created_at",dbUtcText(start));
      if(end)query=query.lt("created_at",dbUtcText(end));
      if(type)query=query.eq("movement_type",type);
      const {data,error}=await query;if(error)throw error;
      const movements=data||[];
      const creatorIds=[...new Set(movements.map(x=>x.created_by).filter(Boolean))];
      let creatorNames:Record<string,string>={},creatorRoles:Record<string,string>={};
      if(creatorIds.length){
        const {data:creators,error:ce}=await db.from("users").select("id,display_name,role").in("id",creatorIds);
        if(ce)throw ce;
        creatorNames=Object.fromEntries((creators||[]).map(x=>[x.id,x.display_name]));
        creatorRoles=Object.fromEntries((creators||[]).map(x=>[x.id,x.role]));
      }
      return reply({movements:movements.map(x=>({...x,created_by_name:creatorNames[x.created_by]||null,created_by_role:creatorRoles[x.created_by]||null})),branch_id:b});
    }
    if(path==="/daily-report"&&req.method==="GET"){
      const params=new URL(req.url).searchParams,b=params.get("branch_id")||u.branch_id;
      const from=params.get("from")||"",to=params.get("to")||"";
      const start=new Date(from),end=new Date(to);
      if(!b||!canBranch(u,b))return reply({error:"غير مسموح بمراجعة هذا الفرع."},403);
      if(!from||!to||!Number.isFinite(start.getTime())||!Number.isFinite(end.getTime())||end<=start||end-start>25*60*60*1000)
        return reply({error:"فترة التقرير غير صحيحة."},400);
      const fromDb=dbUtcText(start),toDb=dbUtcText(end);
      const [{data:sales,error:se},{data:transactions,error:te},{data:returns,error:re}]=await Promise.all([
        db.from("sales").select("id,total_minor,paid_minor,payment_method").eq("branch_id",b).in("status",["completed","refunded"]).gte("created_at",fromDb).lt("created_at",toDb),
        db.from("financial_transactions").select("id,commission_minor").eq("branch_id",b).is("cancelled_at",null).gte("created_at",fromDb).lt("created_at",toDb),
        db.from("sale_returns").select("id,total_minor").eq("branch_id",b).is("cancelled_at",null).gte("created_at",fromDb).lt("created_at",toDb)
      ]);
      if(se||te||re)throw se||te||re;
      const grossSales=(sales||[]).reduce((sum,x)=>sum+Number(x.total_minor||0),0),returnsTotal=(returns||[]).reduce((sum,x)=>sum+Number(x.total_minor||0),0);
      return reply({
        branch_id:b,sales_count:(sales||[]).length,
        sales_minor:grossSales,returns_count:(returns||[]).length,returns_minor:returnsTotal,net_sales_minor:grossSales-returnsTotal,
        cash_collected_minor:(sales||[]).filter(x=>x.payment_method==="cash").reduce((sum,x)=>sum+Number(x.paid_minor||0),0),
        card_collected_minor:(sales||[]).filter(x=>x.payment_method==="card").reduce((sum,x)=>sum+Number(x.paid_minor||0),0),
        wallet_collected_minor:(sales||[]).filter(x=>x.payment_method==="wallet").reduce((sum,x)=>sum+Number(x.paid_minor||0),0),
        credit_sales_minor:(sales||[]).filter(x=>x.payment_method==="credit").reduce((sum,x)=>sum+Number(x.total_minor||0),0),
        transactions_count:(transactions||[]).length,
        commissions_minor:(transactions||[]).reduce((sum,x)=>sum+Number(x.commission_minor||0),0)
      });
    }
    if(path==="/branch-review"&&req.method==="GET"){
      const b=new URL(req.url).searchParams.get("branch_id")||u.branch_id;
      if(!b||!canBranch(u,b))return reply({error:"غير مسموح بمراجعة هذا الفرع."},403);
      const {data:branch,error:be}=await db.from("branches").select("id,name,code").eq("id",b).maybeSingle();
      if(be)throw be;if(!branch)return reply({error:"الفرع غير موجود."},404);
      const totals:any={
        basic:{key:"basic",name:"الدرج الأساسي",balance_minor:0,in_minor:0,out_minor:0},
        accessory:{key:"accessory",name:"درج الإكسسوارات",balance_minor:0,in_minor:0,out_minor:0},
        transaction_profit:{key:"transaction_profit",name:"أرباح المعاملات",balance_minor:0,in_minor:0,out_minor:0},
        maintenance:{key:"maintenance",name:"درج الصيانة",balance_minor:0,in_minor:0,out_minor:0}
      };
      let offset=0;
      while(true){
        const {data:rows,error}=await db.from("cash_movements")
          .select("id,movement_type,amount_minor,description,drawer_key,created_at,created_by")
          .eq("branch_id",b).order("created_at",{ascending:false}).range(offset,offset+999);
        if(error)throw error;
        for(const row of rows||[]){
          const drawer=totals[row.drawer_key]||totals.basic;
          const amount=Number(row.amount_minor||0);
          const incoming=["sale_income","deposit","opening_balance"].includes(row.movement_type);
          const outgoing=["withdrawal","expense","refund"].includes(row.movement_type);
          if(incoming){drawer.in_minor+=amount;drawer.balance_minor+=amount;}
          else if(outgoing){drawer.out_minor+=amount;drawer.balance_minor-=amount;}
        }
        if(!rows||rows.length<1000)break;
        offset+=1000;
      }
      const {data:recent,error:re}=await db.from("cash_movements")
        .select("id,movement_type,amount_minor,description,drawer_key,created_at,created_by")
        .eq("branch_id",b).order("created_at",{ascending:false}).limit(30);
      if(re)throw re;
      const recentRows=recent||[];
      const creatorIds=[...new Set(recentRows.map(x=>x.created_by).filter(Boolean))];
      let creatorNames:Record<string,string>={};
      if(creatorIds.length){
        const {data:creators,error:ce}=await db.from("users").select("id,display_name").in("id",creatorIds);
        if(ce)throw ce;
        creatorNames=Object.fromEntries((creators||[]).map(x=>[x.id,x.display_name]));
      }
      const {data:transactions,error:te}=await db.from("financial_transactions")
        .select("id,transaction_type,amount_minor,commission_minor,note,created_at")
        .eq("branch_id",b).order("created_at",{ascending:false}).limit(20);
      if(te)throw te;
      return reply({branch,drawers:Object.values(totals),recent_movements:recentRows.map(x=>({...x,created_by_name:creatorNames[x.created_by]||null})),financial_transactions:transactions||[]});
    }
    if(path==="/summary"&&req.method==="GET"){
      const b=new URL(req.url).searchParams.get("branch_id")||u.branch_id;
      if(!b||!canBranch(u,b))return reply({error:"غير مسموح."},403);
      const [{count:pc,error:pe},{count:sc,error:se},{data:s,error:saleErr}]=await Promise.all([
        db.from("products").select("id",{count:"exact",head:true}).eq("is_active",1),
        db.from("inventory").select("product_id",{count:"exact",head:true}).eq("branch_id",b).gt("quantity_milli",0),
        db.from("sales").select("total_minor").eq("branch_id",b).eq("status","completed").gte("created_at",new Date(new Date().setHours(0,0,0,0)).toISOString())
      ]);
      if(pe||se||saleErr)throw pe||se||saleErr;
      return reply({products:pc||0,stocked_products:sc||0,invoices_today:s?.length||0,sales_today_minor:(s||[]).reduce((a,z)=>a+Number(z.total_minor||0),0)});
    }
    return reply({error:"المسار غير موجود."},404);
  } catch(e) {
    console.error("SMSM API error",e);
    return reply({error:"حدث خطأ داخلي. حاول مرة أخرى."},500);
  }
});