import { createClient } from "npm:@supabase/supabase-js@2";

const allowedOrigins = new Set([
  "https://express27-bing.github.io",
  "https://splendorous-pasca-9b52f6.netlify.app",
]);

function headers(req: Request) {
  const origin = req.headers.get("Origin") ?? "";
  const h: Record<string,string> = {
    "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Content-Type": "application/json",
    "Vary": "Origin",
  };
  if (allowedOrigins.has(origin)) h["Access-Control-Allow-Origin"] = origin;
  return h;
}
function reply(req: Request, body: Record<string,unknown>, status=200) {
  return new Response(JSON.stringify(body), {status, headers:headers(req)});
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok",{headers:headers(req)});
  if (req.method !== "POST") return reply(req,{ok:false,message:"Method not allowed."},405);

  const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i,"");
  if (!token || token === (req.headers.get("Authorization") ?? "")) {
    return reply(req,{ok:false,message:"Sign in with your verified email before submitting your shop application."},401);
  }

  const url = Deno.env.get("SUPABASE_URL");
  const publicKey = Deno.env.get("SUPABASE_ANON_KEY") ?? Deno.env.get("SUPABASE_PUBLISHABLE_KEY");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? Deno.env.get("SUPABASE_SECRET_KEY");
  if (!url || !publicKey || !serviceKey) return reply(req,{ok:false,message:"Registration service is not configured."},500);

  const auth = createClient(url,publicKey,{auth:{persistSession:false,autoRefreshToken:false}});
  const admin = createClient(url,serviceKey,{auth:{persistSession:false,autoRefreshToken:false}});
  const {data:authData,error:authError} = await auth.auth.getUser(token);
  const user = authData.user;
  if (authError || !user || !user.email_confirmed_at || !user.email) {
    return reply(req,{ok:false,message:"Please verify your email address and sign in again before applying."},403);
  }

  let body: Record<string,unknown>;
  try { body = await req.json(); } catch { return reply(req,{ok:false,message:"Invalid request."},400); }

  if (body.action === "get_application") {
    const {data:application,error} = await admin.from("shop_registration_requests")
      .select("id,business_name,owner_full_name,phone,physical_address,business_type,email,status,created_at")
      .eq("auth_user_id",user.id).maybeSingle();
    if (error) {
      console.error("Applicant request lookup failed:",error.message);
      return reply(req,{ok:false,message:"Could not load your existing application. Please try again."},500);
    }
    return reply(req,{ok:true,application:application ?? null});
  }

  const businessName = typeof body.business_name === "string" ? body.business_name.trim() : "";
  const ownerName = typeof body.owner_full_name === "string" ? body.owner_full_name.trim() : "";
  const phone = typeof body.phone === "string" ? body.phone.trim() : "";
  const physicalAddress = typeof body.physical_address === "string" ? body.physical_address.trim() : "";
  const businessType = typeof body.business_type === "string" ? body.business_type.trim() : "";

  if (businessName.length < 2 || businessName.length > 120) return reply(req,{ok:false,message:"Business name must be 2–120 characters."},400);
  if (ownerName.length < 2 || ownerName.length > 160) return reply(req,{ok:false,message:"Owner name must be 2–160 characters."},400);
  if (phone.length < 5 || phone.length > 40) return reply(req,{ok:false,message:"Enter a valid phone number."},400);
  if (physicalAddress.length < 5 || physicalAddress.length > 300) return reply(req,{ok:false,message:"Physical business address must be 5–300 characters."},400);
  const allowedBusinessTypes = ["Grocery / Supermarket","Pharmacy","Clothing","Hardware","Restaurant","Other"];
  if (!allowedBusinessTypes.includes(businessType)) return reply(req,{ok:false,message:"Choose a valid business type."},400);

  const email = user.email.trim().toLowerCase();

  const {data:existing,error:readError} = await admin.from("shop_registration_requests")
    .select("id,status").eq("auth_user_id",user.id).maybeSingle();
  if (readError) {
    console.error("Registration request lookup failed:",readError.message);
    return reply(req,{ok:false,message:"Could not check your existing application. Please try again."},500);
  }
  if (existing && existing.status !== "pending") {
    return reply(req,{ok:false,message:"Your application has already been reviewed. Contact Ndaba POS support if you need help."},409);
  }

  const values = {
    auth_user_id:user.id,
    business_name:businessName,
    owner_full_name:ownerName,
    phone,
    physical_address:physicalAddress,
    business_type:businessType,
    email,
    status:"pending",
    updated_at:new Date().toISOString(),
  };
  const write = existing
    ? await admin.from("shop_registration_requests").update(values).eq("id",existing.id).select("id,status,created_at").single()
    : await admin.from("shop_registration_requests").insert(values).select("id,status,created_at").single();

  if (write.error || !write.data) {
    console.error("Registration request save failed:",write.error?.message);
    return reply(req,{ok:false,message:"Your application could not be submitted. Please try again."},500);
  }
  return reply(req,{ok:true,application:write.data,message:"Your shop application has been submitted for Super Admin review."},201);
});