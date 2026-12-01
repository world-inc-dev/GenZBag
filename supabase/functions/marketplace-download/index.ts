import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.110.0";

const cors={
  "Access-Control-Allow-Origin":"https://world-inc-dev.github.io",
  "Access-Control-Allow-Headers":"authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods":"POST, OPTIONS",
};
const json=(body:unknown,status=200)=>new Response(JSON.stringify(body),{
  status,headers:{...cors,"Content-Type":"application/json","Cache-Control":"no-store"},
});
const UUID=/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

Deno.serve(async(req:Request)=>{
  if(req.method==="OPTIONS")return new Response("ok",{headers:cors});
  if(req.method!=="POST")return json({error:"Method not allowed."},405);
  try{
    const token=(req.headers.get("Authorization")||"").replace(/^Bearer\\s+/i,"");
    if(!token)return json({error:"Sign in to access your purchase."},401);
    const url=Deno.env.get("SUPABASE_URL"),anon=Deno.env.get("SUPABASE_ANON_KEY"),service=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    if(!url||!anon||!service)return json({error:"Digital delivery is not configured."},503);
    const callerClient=createClient(url,anon,{auth:{persistSession:false,autoRefreshToken:false}});
    const {data:auth,error:authError}=await callerClient.auth.getUser(token);
    const caller=auth?.user;
    if(authError||!caller)return json({error:"Your session is invalid. Sign in again."},401);
    const body=await req.json().catch(()=>({}));
    const itemId=String(body?.order_item_id||"");
    if(!UUID.test(itemId))return json({error:"A valid order item is required."},400);

    const admin=createClient(url,service,{auth:{persistSession:false,autoRefreshToken:false}});
    const digest=await crypto.subtle.digest("SHA-256",new TextEncoder().encode("marketplace-download:"+caller.id+":"+service));
    const rateKey=Array.from(new Uint8Array(digest)).map(b=>b.toString(16).padStart(2,"0")).join("");
    const {data:allowed,error:rateError}=await admin.rpc("consume_edge_rate_limit",{p_key_hash:rateKey,p_limit:20,p_window_seconds:900});
    if(rateError)return json({error:"Digital delivery is temporarily unavailable."},503);
    if(allowed!==true)return json({error:"Too many download requests. Wait and try again."},429);

    const {data:item,error:itemError}=await admin.from("marketplace_order_items")
      .select("id,order_id,listing_id,listing_type,fulfilment_status,seller_id")
      .eq("id",itemId).maybeSingle();
    if(itemError||!item)return json({error:"Purchased item was not found."},404);
    const {data:order,error:orderError}=await admin.from("marketplace_orders")
      .select("id,customer_id,payment_status").eq("id",item.order_id).maybeSingle();
    if(orderError||!order||order.customer_id!==caller.id)return json({error:"You are not authorised to access this purchase."},403);
    if(!["verified","partially_refunded"].includes(order.payment_status))return json({error:"A verified payment is required before downloading."},403);
    if(!["digital","learning"].includes(item.listing_type)||!["submitted","accepted"].includes(item.fulfilment_status))
      return json({error:"The seller has not made this digital item available, or the item is on hold."},409);
    if(!item.listing_id)return json({error:"The original listing is no longer available."},404);

    const {data:listing,error:listingError}=await admin.from("marketplace_listings")
      .select("id,seller_id,status,digital_file_path,title")
      .eq("id",item.listing_id).maybeSingle();
    if(listingError||!listing||listing.status!=="approved"||listing.seller_id!==item.seller_id||!listing.digital_file_path)
      return json({error:"The seller has not uploaded an approved digital file."},404);
    const expectedPrefix=caller.id; // customer identity is never part of the storage path; path must belong to seller.
    const {data:seller}=await admin.from("marketplace_sellers").select("status").eq("user_id",item.seller_id).maybeSingle();
    if(!seller||seller.status!=="approved")return json({error:"This seller's shop is not currently approved."},403);
    const path=String(listing.digital_file_path);
    if(!path.startsWith(item.seller_id+"/"+listing.id+"/")||path.includes("..")||path.startsWith("/"))
      return json({error:"The digital file path is invalid."},409);

    const {data:signed,error:signedError}=await admin.storage.from("marketplace-digital-files").createSignedUrl(path,60);
    if(signedError||!signed?.signedUrl)return json({error:"A secure download link could not be created."},503);
    return json({ok:true,url:signed.signedUrl,expires_in:60,title:listing.title});
  }catch(error){
    console.error("Marketplace digital download error:",error instanceof Error?error.message:error);
    return json({error:"Digital download could not be completed."},500);
  }
});