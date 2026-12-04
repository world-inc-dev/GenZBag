(()=>{'use strict';
const SUPABASE_URL='https://pihesnxftmrzmsoikvfz.supabase.co';
const SUPABASE_KEY='sb_publishable_r14npkqDg7b8nthhvljX3A_HugjXL1S';
const sb=window.__genzbagClient||(window.__genzbagClient=window.supabase?.createClient(SUPABASE_URL,SUPABASE_KEY,{auth:{persistSession:true,autoRefreshToken:true,detectSessionInUrl:true,flowType:'pkce'}})||null);
const $=id=>document.getElementById(id);
const esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const money=(v,c)=>new Intl.NumberFormat('en-UG',{maximumFractionDigits:0}).format(Number(v||0))+' '+(c||'UGX');
let user=null,categories=[],allListings=[],seller=null,activeCategory='all',activeListingType='all';
function readCheckoutState(key){
 try{
  const state=JSON.parse(sessionStorage.getItem(key)||'null');
  return state&&typeof state.idempotencyKey==='string'&&typeof state.orderId==='string'?state:null;
 }catch(error){
  console.warn('Marketplace checkout state could not be restored:',error);
  return null;
 }
}
function saveCheckoutState(form){
 try{
  sessionStorage.setItem(form.dataset.marketStorageKey,JSON.stringify({
   idempotencyKey:form.dataset.marketIdempotencyKey,
   orderId:form.dataset.marketOrderId
  }));
 }catch(error){
  console.warn('Marketplace checkout state could not be saved:',error);
 }
}
function clearCheckoutState(form){
 try{sessionStorage.removeItem(form.dataset.marketStorageKey);}
 catch(error){console.warn('Marketplace checkout state could not be cleared:',error);}
}
function msg(id,value,error=false){const el=$(id);if(el){el.textContent=value||'';el.style.color=error?'#a12e36':'#315b45';}}
function categoryMarkup(){const host=$('marketCategories');if(!host)return;host.innerHTML='<button type="button" class="market-chip '+(activeCategory==='all'?'active':'')+'" data-market-cat="all">All</button>'+categories.map(c=>'<button type="button" class="market-chip '+(activeCategory===c.id?'active':'')+'" data-market-cat="'+esc(c.id)+'">'+esc(c.name)+'</button>').join('');$('marketCategoryCount').textContent=categories.length+' categories';}
function renderListings(){
 const host=$('marketListings');if(!host)return;
 const q=($('marketSearch')?.value||'').trim().toLowerCase();
 let rows=allListings.filter(x=>(activeCategory==='all'||x.category_id===activeCategory)&&(activeListingType==='all'||(activeListingType==='physical'&&x.listing_type==='physical')||(activeListingType==='digital'&&['digital','learning'].includes(x.listing_type))||(activeListingType==='service'&&x.listing_type==='service'))&&(!q||[x.title,x.description,x.store_name,x.listing_type].join(' ').toLowerCase().includes(q)));
 const sort=$('marketSort')?.value||'newest';
 if(sort==='price-low')rows.sort((a,b)=>Number(a.price_amount)-Number(b.price_amount));
 else if(sort==='price-high')rows.sort((a,b)=>Number(b.price_amount)-Number(a.price_amount));
 else rows.sort((a,b)=>new Date(b.created_at)-new Date(a.created_at));
 $('marketListingCount').textContent=rows.length+' listings';
 if(!rows.length){host.innerHTML='<div class="market-empty market-panel" style="grid-column:1/-1">No approved listings match your search yet. Sellers can apply to open a shop and submit products for review.</div>';return;}
 host.innerHTML=rows.map(x=>'<article class="market-card">'+(x.cover_image_url?'<img loading="lazy" src="'+esc(x.cover_image_url)+'" alt="'+esc(x.title)+'">':'<div style="height:150px;border-radius:12px;background:linear-gradient(135deg,#e7e6ff,#ffe2ef,#fff4c9,#d9f7e2);display:grid;place-items:center;font-size:35px">🛍️</div>')+'<span class="market-tag">'+esc(x.listing_type)+'</span><h3>'+esc(x.title)+'</h3><p>'+esc(x.description.slice(0,115))+(x.description.length>115?'…':'')+'</p><strong class="market-price">'+money(x.price_amount,x.currency)+'</strong><p>Seller: '+esc(x.store_name||'GenZBag seller')+'</p><button class="market-button" type="button" data-market-buy="'+esc(x.id)+'" data-market-type="'+esc(x.listing_type)+'">Buy now</button></article>').join('');
}
async function loadMine(){
 const host=$('marketMyListings');if(!host)return;
 if(!user){host.textContent='Sign in to view your Marketplace orders and shop.';return;}
 const [listingsQ,ordersQ,salesQ,ledgerQ,payoutsQ]=await Promise.all([
  sb.from('marketplace_listings').select('id,title,listing_type,price_amount,currency,status,created_at').eq('seller_id',user.id).order('created_at',{ascending:false}).limit(50),
  sb.from('marketplace_orders').select('id,order_number,currency,total_amount,status,payment_status,created_at').eq('customer_id',user.id).order('created_at',{ascending:false}).limit(50),
  sb.from('marketplace_order_items').select('id,order_id,title_snapshot,listing_type,quantity,unit_price,seller_net,fulfilment_status,created_at').eq('seller_id',user.id).order('created_at',{ascending:false}).limit(100),
  sb.from('marketplace_seller_ledger').select('entry_type,direction,amount,currency,created_at,note').eq('seller_id',user.id).order('created_at',{ascending:false}).limit(200),
  sb.from('marketplace_withdrawals').select('id,amount,currency,payout_method,status,provider_reference,created_at,paid_at').eq('seller_id',user.id).order('created_at',{ascending:false}).limit(50)
 ]);
 for(const q of [listingsQ,ordersQ,salesQ,ledgerQ,payoutsQ])if(q.error){host.textContent='Marketplace account details could not be loaded: '+q.error.message;return;}
 const listings=listingsQ.data||[],orders=ordersQ.data||[],sales=salesQ.data||[],ledger=ledgerQ.data||[],payouts=payoutsQ.data||[];
 const refundsQ=orders.length?await sb.from('marketplace_refunds').select('id,order_id,order_item_id,amount,currency,refund_method,external_reference,status,created_at').in('order_id',orders.map(x=>x.id)).order('created_at',{ascending:false}):{data:[],error:null};
 if(refundsQ.error){host.textContent='Refund history could not be loaded: '+refundsQ.error.message;return;}
 const customerRefunds=refundsQ.data||[];
 const orderItemsQ=orders.length?await sb.from('marketplace_order_items').select('id,order_id,listing_id,title_snapshot,listing_type,quantity,fulfilment_status,seller_id').in('order_id',orders.map(x=>x.id)):{data:[],error:null};
 if(orderItemsQ.error){host.textContent='Order items could not be loaded: '+orderItemsQ.error.message;return;}
 const customerItems=orderItemsQ.data||[];
 const [customerDisputesQ,sellerDisputesQ]=await Promise.all([
  orders.length?sb.from('marketplace_disputes').select('id,order_id,order_item_id,opened_by,seller_id,reason,description,status,seller_response,resolution_note,created_at').in('order_id',orders.map(x=>x.id)).order('created_at',{ascending:false}):Promise.resolve({data:[],error:null}),
  sb.from('marketplace_disputes').select('id,order_id,order_item_id,opened_by,seller_id,reason,description,status,seller_response,resolution_note,created_at').eq('seller_id',user.id).order('created_at',{ascending:false}).limit(50)
 ]);
 if(customerDisputesQ.error||sellerDisputesQ.error){host.textContent='Marketplace disputes could not be loaded: '+(customerDisputesQ.error?.message||sellerDisputesQ.error?.message);return;}
 const disputes=[...new Map([...(customerDisputesQ.data||[]),...(sellerDisputesQ.data||[])].map(x=>[x.id,x])).values()];
 const netByCurrency={};
 ledger.forEach(x=>{const c=x.currency||'UGX';netByCurrency[c]=(netByCurrency[c]||0)+(x.direction==='credit'?Number(x.amount):-Number(x.amount));});
 const section=(title,body)=>'<section class="market-panel" style="margin:16px 0;padding:16px"><h3 style="margin:0 0 12px">'+title+'</h3>'+body+'</section>';
 const table=(headers,rows)=>rows.length?'<div class="market-table-wrap"><table class="market-table"><thead><tr>'+headers.map(x=>'<th>'+x+'</th>').join('')+'</tr></thead><tbody>'+rows.join('')+'</tbody></table></div>':'<div class="market-empty">No records yet.</div>';
 const refundsByOrder={};customerRefunds.forEach(x=>{(refundsByOrder[x.order_id] ||= []).push(x);});
 const orderRows=orders.map(x=>{
  const orderRefunds=refundsByOrder[x.id]||[];
  const refundTotal=orderRefunds.reduce((sum,r)=>sum+Number(r.amount||0),0);
  const refundLabel=refundTotal?money(refundTotal,x.currency)+' recorded':'—';
  return '<tr><td>'+esc(x.order_number)+'</td><td>'+money(x.total_amount,x.currency)+'</td><td>'+esc(x.payment_status.replace(/_/g,' '))+'</td><td>'+esc(x.status.replace(/_/g,' '))+'</td><td>'+esc(refundLabel)+'</td><td>'+new Date(x.created_at).toLocaleDateString()+'</td></tr>';
 });
 const customerItemRows=customerItems.map(x=>'<tr><td>'+esc(x.title_snapshot)+'</td><td>'+x.quantity+'</td><td>'+esc(x.fulfilment_status.replace(/_/g,' '))+'</td><td>'+(['delivered','submitted'].includes(x.fulfilment_status)?'<button type="button" class="market-button" data-market-confirm="'+esc(x.id)+'">Confirm received</button>':'—')+'</td><td>'+(['digital','learning'].includes(x.listing_type)&&['submitted','accepted'].includes(x.fulfilment_status)?'<button type="button" class="market-button" data-market-download="'+esc(x.id)+'">Secure download</button>':'—')+'</td><td>'+(!['accepted','disputed','cancelled','refunded'].includes(x.fulfilment_status)?'<button type="button" class="market-button" data-market-dispute-open="'+esc(x.id)+'">Report an issue</button>':'—')+'</td></tr>');
 const saleRows=sales.map(x=>{
  let action='—';
  if(x.fulfilment_status==='not_started')action='<button type="button" class="market-button" data-market-fulfil="'+esc(x.id)+'" data-next-status="processing">Start processing</button>';
  else if(x.fulfilment_status==='processing')action=x.listing_type==='physical'?'<button type="button" class="market-button" data-market-fulfil="'+esc(x.id)+'" data-next-status="dispatched">Mark dispatched</button>':'<button type="button" class="market-button" data-market-fulfil="'+esc(x.id)+'" data-next-status="submitted">Submit to customer</button>';
  else if(x.fulfilment_status==='dispatched')action='<button type="button" class="market-button" data-market-fulfil="'+esc(x.id)+'" data-next-status="delivered">Mark delivered</button>';
  const shippingAction=x.listing_type==='physical'?'<button type="button" class="market-button" data-market-shipping="'+esc(x.id)+'">View delivery details</button>':'';
  const disputeAction=!['accepted','disputed','cancelled','refunded'].includes(x.fulfilment_status)?'<button type="button" class="market-button" data-market-dispute-open="'+esc(x.id)+'">Report an issue</button>':'—';
  return '<tr><td>'+esc(x.title_snapshot)+'</td><td>'+esc(x.order_id.slice(0,8).toUpperCase())+'</td><td>'+x.quantity+'</td><td>'+money(x.seller_net,'UGX')+'</td><td>'+esc(x.fulfilment_status.replace(/_/g,' '))+'</td><td>'+action+' '+shippingAction+' '+disputeAction+'</td></tr>';
 });
 const disputeRows=disputes.map(x=>{
  const responseAction=x.seller_id===user.id&&['open','under_review'].includes(x.status)?'<button type="button" class="market-button" data-market-dispute-response="'+esc(x.id)+'">Respond</button>':'—';
  return '<tr><td>'+esc(x.order_item_id.slice(0,8).toUpperCase())+'</td><td>'+esc(x.reason.replace(/_/g,' '))+'</td><td>'+esc(x.description)+'</td><td>'+esc(x.seller_response||'—')+'</td><td>'+esc(x.status.replace(/_/g,' '))+'</td><td>'+responseAction+'</td></tr>';
 });
 const listingRows=listings.map(x=>'<tr><td>'+esc(x.title)+'</td><td>'+esc(x.listing_type)+'</td><td>'+money(x.price_amount,x.currency)+'</td><td>'+esc(x.status.replace(/_/g,' '))+'</td></tr>');
 const ledgerRows=ledger.slice(0,30).map(x=>'<tr><td>'+esc(x.entry_type.replace(/_/g,' '))+'</td><td>'+esc(x.direction)+'</td><td>'+money(x.amount,x.currency)+'</td><td>'+new Date(x.created_at).toLocaleDateString()+'</td></tr>');
 const payoutRows=payouts.map(x=>'<tr><td>'+money(x.amount,x.currency)+'</td><td>'+esc(x.payout_method.replace(/_/g,' '))+'</td><td>'+esc(x.status.replace(/_/g,' '))+'</td><td>'+esc(x.provider_reference||'—')+'</td></tr>');
 const balances=Object.entries(netByCurrency).map(([c,v])=>'<strong>'+money(v,c)+'</strong>').join(' · ')||'0 UGX';
 const refundRows=customerRefunds.map(x=>'<tr><td>'+esc(x.order_item_id.slice(0,8).toUpperCase())+'</td><td>'+money(x.amount,x.currency)+'</td><td>'+esc(x.refund_method.replace(/_/g,' '))+'</td><td>'+esc(x.status.replace(/_/g,' '))+'</td><td>'+esc(x.external_reference)+'</td><td>'+new Date(x.created_at).toLocaleDateString()+'</td></tr>');
 host.innerHTML=section('My Orders',table(['Order','Total','Payment','Order status','Refunds','Date'],orderRows))+section('Refund tracking',table(['Order item','Amount','Method','Record status','Transfer reference','Date'],refundRows))+section('Confirm received items',table(['Item','Qty','Fulfilment','Confirm','Digital file','Issue'],customerItemRows))+section('Dispute history',table(['Item','Reason','Description','Seller response','Status','Action'],disputeRows))+
 section('My Sales & Fulfilment',table(['Item','Order','Qty','Seller net','Fulfilment','Action'],saleRows))+
 section('Seller Earnings', '<p style="font-size:22px;font-weight:850;margin-bottom:8px">'+balances+'</p><p style="font-size:12px;color:#64748b;margin-bottom:12px">Only completed and released Marketplace earnings can be requested. Payouts are reviewed and sent manually by the admin.</p>'+table(['Entry','Direction','Amount','Date'],ledgerRows)+(seller?.status==='approved'?'<form id="marketPayoutRequestForm" style="display:grid;gap:10px;margin-top:14px;padding:14px;border:1px solid #e2e8f0;border-radius:12px"><h4>Request a manual payout</h4><label>Amount<input id="marketPayoutAmount" type="number" min="1" step="1" required style="display:block;width:100%;padding:10px;border:1px solid #cbd5e1;border-radius:8px"></label><label>Currency<select id="marketPayoutCurrency" style="display:block;width:100%;padding:10px;border:1px solid #cbd5e1;border-radius:8px">'+[...new Set(['UGX',...ledger.map(x=>x.currency)])].map(c=>'<option value="'+esc(c)+'">'+esc(c)+'</option>').join('')+'</select></label><label>Mobile-money number<input id="marketPayoutPhone" type="tel" autocomplete="tel" placeholder="07XXXXXXXX or +2567XXXXXXXX" required style="display:block;width:100%;padding:10px;border:1px solid #cbd5e1;border-radius:8px"></label><button class="market-button" type="submit">Submit payout request</button><p style="font-size:11px;color:#64748b">Submitting reserves the amount. It does not send money automatically.</p></form>':'<p style="font-size:12px;color:#64748b;margin-top:10px">Seller approval is required before requesting payouts.</p>'))+
 section('Payout History',table(['Amount','Method','Status','Payment reference'],payoutRows))+
 section('My Listings',table(['Listing','Type','Price','Status'],listingRows));
}
async function refreshSeller(){
 const status=$('marketSellerStatus'),form=$('marketSellerForm'),panel=$('marketCreateListingPanel');
 if(!user){status.textContent='Sign in to apply for a seller shop.';form.hidden=true;panel.hidden=true;return;}
 const {data,error}=await sb.from('marketplace_sellers').select('user_id,store_name,status,review_note,country_code').eq('user_id',user.id).maybeSingle();
 if(error){status.textContent='Seller status could not be loaded: '+error.message;return;}
 seller=data;
 if(!seller){status.textContent='You do not have a seller shop yet. Submit an application below.';form.hidden=false;panel.hidden=true;return;}
 form.hidden=true;
 if(seller.status==='approved'){status.textContent='Your shop “'+seller.store_name+'” is approved. You can submit listings below.';panel.hidden=false;}
 else{panel.hidden=true;status.textContent='Your seller application is '+seller.status.replace(/_/g,' ')+'. '+(seller.review_note||'You will be able to submit listings after approval.');}
}
function populateListingCategories(){
 const select=$('marketListingCategory');
 if(!select)return;
 select.innerHTML=categories.map(c=>'<option value="'+esc(c.id)+'" data-type="'+esc(c.listing_type)+'">'+esc(c.name)+'</option>').join('');
 select.dispatchEvent(new Event('change'));
}
async function loadMarketplacePage(){
 if(!sb){msg('marketSellerStatus','Marketplace service is unavailable. Please refresh.',true);return;}
 const [{data:cats,error:catError},{data:listings,error:listError},auth]=await Promise.all([
  sb.from('marketplace_categories').select('id,slug,name,description,listing_type').eq('is_active',true).order('sort_order'),
  sb.from('marketplace_listings').select('id,seller_id,category_id,listing_type,title,description,price_amount,currency,cover_image_url,created_at').eq('status','approved').order('created_at',{ascending:false}).limit(60),
  sb.auth.getUser()
 ]);
 if(catError){$('marketCategories').textContent='Categories could not load: '+catError.message;return;}
 categories=cats||[];
 user=auth.data?.user||null;
 if(listError){$('marketListings').textContent='Listings could not load: '+listError.message;return;}
 const sellerIds=[...new Set((listings||[]).map(x=>x.seller_id))];
 let sellerNames={};
 if(sellerIds.length){const {data:sellers}=await sb.from('marketplace_sellers').select('user_id,store_name').in('user_id',sellerIds);(sellers||[]).forEach(x=>sellerNames[x.user_id]=x.store_name);}
 allListings=(listings||[]).map(x=>({...x,store_name:sellerNames[x.seller_id]||'GenZBag seller'}));
 categoryMarkup();populateListingCategories();renderListings();await refreshSeller();await loadMine();
}
$('marketCategories')?.addEventListener('click',e=>{const b=e.target.closest('[data-market-cat]');if(!b)return;activeCategory=b.dataset.marketCat;categoryMarkup();renderListings();});
document.querySelectorAll('[data-market-mode]').forEach(b=>b.addEventListener('click',()=>{activeListingType=b.dataset.marketMode;document.querySelectorAll('[data-market-mode]').forEach(x=>{const active=x===b;x.classList.toggle('active',active);x.setAttribute('aria-pressed',String(active));});renderListings();}));
$('marketSort')?.addEventListener('change',renderListings);

$('marketListings')?.addEventListener('click',e=>{
 const button=e.target.closest('[data-market-buy]');if(!button)return;
 if(!user){alert('Please sign in to start checkout.');return;}
 const card=button.closest('.market-card');
 const existing=card.querySelector('[data-market-checkout-form]');
 if(existing){existing.remove();button.textContent='Buy now';return;}
 const isPhysical=button.dataset.marketType==='physical';
 const storageKey='genzbag.market-checkout.'+button.dataset.marketBuy;
 const pendingCheckout=readCheckoutState(storageKey);
 const form=document.createElement('form');
 form.className='market-panel market-checkout-inline';
 form.setAttribute('data-market-checkout-form',button.dataset.marketBuy);
 form.dataset.marketStorageKey=storageKey;
 form.dataset.marketIdempotencyKey=pendingCheckout?.idempotencyKey||crypto.randomUUID();
 form.dataset.marketOrderId=pendingCheckout?.orderId||'';
 form.style.cssText='display:grid;gap:10px;margin-top:12px;padding:14px;border:1px solid #dce5de;border-radius:14px;background:rgba(255,255,255,.94)';
 const shippingFields=isPhysical?'<fieldset style="display:grid;gap:9px;border:1px solid #dce5de;border-radius:10px;padding:10px"><legend style="font-size:12px;font-weight:800">Delivery details</legend><label style="display:grid;gap:5px;font-size:12px">Recipient name<input name="recipient_name" required maxlength="100" style="padding:10px;border:1px solid #cbd5e1;border-radius:9px;color:#171717"></label><label style="display:grid;gap:5px;font-size:12px">Full delivery address<textarea name="address" required minlength="10" maxlength="500" rows="2" style="padding:10px;border:1px solid #cbd5e1;border-radius:9px;color:#171717"></textarea></label><label style="display:grid;gap:5px;font-size:12px">District / city<input name="district" required minlength="2" maxlength="100" style="padding:10px;border:1px solid #cbd5e1;border-radius:9px;color:#171717"></label><label style="display:grid;gap:5px;font-size:12px">Delivery contact number<input name="contact_phone" type="tel" required placeholder="07XXXXXXXX or +2567XXXXXXXX" style="padding:10px;border:1px solid #cbd5e1;border-radius:9px;color:#171717"></label></fieldset>':'';
 form.innerHTML='<strong>Secure checkout</strong><label style="display:grid;gap:5px;font-size:12px">Mobile-money number<input name="payer_phone" type="tel" autocomplete="tel" required placeholder="07XXXXXXXX or +2567XXXXXXXX" style="padding:11px;border:1px solid #cbd5e1;border-radius:9px;color:#171717"></label><label style="display:grid;gap:5px;font-size:12px">Quantity<input name="quantity" type="number" min="1" max="20" step="1" value="1" required style="padding:11px;border:1px solid #cbd5e1;border-radius:9px;color:#171717"></label>'+shippingFields+'<button class="market-button" type="submit">Continue</button><div class="market-muted" data-market-checkout-status role="status">Payment is confirmed only after provider verification. Do not retry an unconfirmed request.</div><button class="market-button" type="button" data-market-check hidden>Check payment status</button>';
 if(pendingCheckout?.orderId){
  form.querySelector('[data-market-check]').hidden=false;
  form.querySelector('[data-market-checkout-status]').textContent='An order is already pending. Check its payment status before starting another payment.';
 }
 card.appendChild(form);button.textContent='Close checkout';
});
$('marketListings')?.addEventListener('submit',async e=>{
 const form=e.target.closest('[data-market-checkout-form]');if(!form)return;
 e.preventDefault();
 const button=form.querySelector('button[type="submit"]'),status=form.querySelector('[data-market-checkout-status]'),checkButton=form.querySelector('[data-market-check]');
 const phone=form.elements.payer_phone.value.trim(),quantity=Number(form.elements.quantity.value);
 if(!/^(?:\+?256|0)?[0-9]{9,12}$/.test(phone)){status.textContent='Enter a valid mobile-money number.';return;}
 if(!Number.isInteger(quantity)||quantity<1||quantity>20){status.textContent='Quantity must be between 1 and 20.';return;}
 const shipping={};
 if(form.elements.recipient_name){
  shipping.recipient_name=form.elements.recipient_name.value.trim();
  shipping.address=form.elements.address.value.trim();
  shipping.district=form.elements.district.value.trim();
  shipping.contact_phone=form.elements.contact_phone.value.trim();
  if(shipping.recipient_name.length<2||shipping.address.length<10||shipping.district.length<2||!/^(?:\\+?256|0)?[0-9]{9,12}$/.test(shipping.contact_phone)){
   status.textContent='Complete the recipient, full address, district/city and valid delivery phone.';return;
  }
 }
 button.disabled=true;button.textContent='Starting secure checkout…';status.textContent='Creating your order securely…';
 saveCheckoutState(form);
 try{
  const {data,error}=await sb.functions.invoke('marketplace-checkout',{body:{
   action:'collect',listing_id:form.dataset.marketCheckoutForm,quantity,payer_phone:phone,shipping_details:shipping,
   idempotency_key:form.dataset.marketIdempotencyKey||crypto.randomUUID()
  }});
  if(error)throw error;
  if(!data?.ok)throw new Error(data?.error||'Checkout could not be started.');
  if(data.order_id){form.dataset.marketOrderId=data.order_id;saveCheckoutState(form);}
  status.textContent=(data.message||'Check your phone for the payment prompt.')+' Order '+(data.order_number||'pending')+' · '+money(data.amount,data.currency)+' · Reference '+data.reference+'.';
  if(data.status==='verified'){
   button.disabled=true;button.textContent='Payment verified';
   if(checkButton)checkButton.hidden=true;
   clearCheckoutState(form);
   await loadMine();
  }else if(data.status==='failed'){
   button.disabled=false;button.textContent='Try again';
   form.dataset.marketIdempotencyKey=crypto.randomUUID();form.dataset.marketOrderId='';
   clearCheckoutState(form);
   if(checkButton)checkButton.hidden=true;
   await loadMine();
  }else{
   button.disabled=true;button.textContent='Payment pending';
   if(checkButton&&form.dataset.marketOrderId)checkButton.hidden=false;
  }
 }catch(error){
  status.textContent=error.message||'Checkout could not be completed. Please try again.';
  button.disabled=false;button.textContent='Try again';
 }
});

$('marketListings')?.addEventListener('click',async e=>{
 const checkButton=e.target.closest('[data-market-check]');if(!checkButton)return;
 const form=checkButton.closest('[data-market-checkout-form]');
 const status=form?.querySelector('[data-market-checkout-status]');
 if(!form||!status||!form.dataset.marketOrderId)return;
 const lastCheck=Number(form.dataset.marketCheckAt||0);
 if(Date.now()-lastCheck<5000)return;
 form.dataset.marketCheckAt=String(Date.now());
 checkButton.disabled=true;checkButton.textContent='Checking…';
 try{
  const {data,error}=await sb.functions.invoke('marketplace-checkout',{body:{action:'check',order_id:form.dataset.marketOrderId}});
  if(error)throw error;
  if(!data?.ok)throw new Error(data?.error||'Payment status could not be checked.');
  if(data.status==='verified'){
   status.textContent='Payment verified for order '+(data.order_number||'')+'. Your order is now being processed.';
   checkButton.hidden=true;
   clearCheckoutState(form);
   const submitButton=form.querySelector('button[type="submit"]');
   submitButton.disabled=true;submitButton.textContent='Payment verified';
   await loadMine();
  }else if(data.status==='failed'){
   status.textContent='The provider reports this request failed. You can safely try again.';
   form.dataset.marketIdempotencyKey=crypto.randomUUID();form.dataset.marketOrderId='';
   clearCheckoutState(form);
   checkButton.hidden=true;
   const submitButton=form.querySelector('button[type="submit"]');
   submitButton.disabled=false;submitButton.textContent='Try again';
   await loadMine();
  }else if(['disputed','refunded'].includes(data.status)){
   status.textContent='This payment needs support review. Do not submit another payment.';
   checkButton.hidden=true;
  }else{
   status.textContent=data.message||'Payment is not confirmed yet. Check again shortly.';
   checkButton.disabled=false;checkButton.textContent='Check payment status';
  }
 }catch(error){
  status.textContent=error.message||'Payment status could not be checked. Try again shortly.';
  checkButton.disabled=false;checkButton.textContent='Check payment status';
 }
});

$('marketMyListings')?.addEventListener('click',async e=>{
 const fulfil=e.target.closest('[data-market-fulfil]'),confirmButton=e.target.closest('[data-market-confirm]'),disputeOpen=e.target.closest('[data-market-dispute-open]'),disputeResponse=e.target.closest('[data-market-dispute-response]'),downloadButton=e.target.closest('[data-market-download]'),shippingButton=e.target.closest('[data-market-shipping]');
 if(!fulfil&&!confirmButton&&!disputeOpen&&!disputeResponse&&!downloadButton&&!shippingButton)return;
 const button=fulfil||confirmButton||disputeOpen||disputeResponse||downloadButton||shippingButton;button.disabled=true;
 try{
  if(shippingButton){
   const {data,error}=await sb.functions.invoke('marketplace-fulfilment',{body:{action:'get_shipping_details',order_item_id:shippingButton.dataset.marketShipping}});
   if(error)throw error;if(!data?.ok)throw Error(data?.error||'Delivery details could not be loaded.');
   const d=data.shipping_details||{};
   alert('Delivery details\\nRecipient: '+(d.recipient_name||'—')+'\\nAddress: '+(d.address||'—')+'\\nDistrict / city: '+(d.district||'—')+'\\nContact: '+(d.contact_phone||'—'));
  }else if(downloadButton){
   const {data,error}=await sb.functions.invoke('marketplace-download',{body:{order_item_id:downloadButton.dataset.marketDownload}});
   if(error)throw error;if(!data?.ok||!data?.url)throw Error(data?.error||'Secure download could not be created.');
   window.location.assign(data.url);
  }else if(disputeOpen){
   const reason=(prompt('Reason: not_received, not_as_described, damaged, wrong_item, digital_access, service_issue, or other','other')||'other').trim();
   const description=(prompt('Describe the issue (10–2000 characters):')||'').trim();
   const {data,error}=await sb.functions.invoke('marketplace-fulfilment',{body:{action:'open_dispute',order_item_id:disputeOpen.dataset.marketDisputeOpen,reason,description}});
   if(error)throw error;if(data?.error)throw Error(data.error);
   alert(data?.message||'Dispute opened.');
  }else if(disputeResponse){
   const response=(prompt('Your response to the customer (10–2000 characters):')||'').trim();
   const {data,error}=await sb.functions.invoke('marketplace-fulfilment',{body:{action:'seller_respond_dispute',dispute_id:disputeResponse.dataset.marketDisputeResponse,response}});
   if(error)throw error;if(data?.error)throw Error(data.error);
   alert(data?.message||'Response submitted.');
  }else if(fulfil){
   const note=prompt('Optional update for the customer (do not enter private information):')||'';
   const {data,error}=await sb.functions.invoke('marketplace-fulfilment',{body:{action:'update_fulfilment',order_item_id:fulfil.dataset.marketFulfil,next_status:fulfil.dataset.nextStatus,seller_note:note}});
   if(error)throw error;if(data?.error)throw Error(data.error);
   alert('Order item updated.');
  }else{
   if(!window.confirm('Confirm that you received this item and it is complete?'))return;
   const {data,error}=await sb.functions.invoke('marketplace-fulfilment',{body:{action:'confirm_completion',order_item_id:confirmButton.dataset.marketConfirm}});
   if(error)throw error;if(data?.error)throw Error(data.error);
   alert('Completion confirmed. The seller earnings have been released to the Marketplace ledger.');
  }
  await loadMine();
 }catch(error){alert('Marketplace update failed: '+(error.message||'Please try again.'));}
 finally{button.disabled=false;}
});
$('marketMyListings')?.addEventListener('submit',async e=>{
 if(e.target.id!=='marketPayoutRequestForm')return;
 e.preventDefault();
 const button=e.target.querySelector('button[type="submit"]');button.disabled=true;
 try{
  const amount=Number($('marketPayoutAmount').value),currency=$('marketPayoutCurrency').value,phone=$('marketPayoutPhone').value.trim();
  if(!Number.isSafeInteger(amount)||amount<=0)throw Error('Enter a valid whole-number amount.');
  if(!/^(?:\+?256|0)?[0-9]{9,12}$/.test(phone))throw Error('Enter a valid mobile-money number.');
  const {data,error}=await sb.functions.invoke('marketplace-fulfilment',{body:{action:'request_withdrawal',amount,currency,payout_method:'mobile_money',payout_details:{phone_number:phone}}});
  if(error)throw error;if(data?.error)throw Error(data.error);
  const request=data?.result||{};
  alert('Payout request submitted. Status: '+(request?.withdrawal_status||'pending')+'. The amount has been reserved for admin review.');
  await loadMine();
 }catch(error){alert('Payout request failed: '+(error.message||'Please try again.'));}
 finally{button.disabled=false;}
});
$('marketSearch')?.addEventListener('input',renderListings);
$('marketRefreshOrders')?.addEventListener('click',()=>loadMine());
$('marketSellerForm')?.addEventListener('submit',async e=>{
 e.preventDefault();const button=$('marketSellerSubmit');button.disabled=true;
 try{
  const {data:auth}=await sb.auth.getUser();if(!auth.user)throw Error('Please sign in first.');
  const {error}=await sb.from('marketplace_sellers').insert({user_id:auth.user.id,store_name:$('marketStoreName').value.trim(),store_description:$('marketStoreDescription').value.trim(),country_code:$('marketStoreCountry').value.trim().toUpperCase(),status:'pending_review'});
  if(error)throw error;
  msg('marketSellerStatus','Seller application submitted. It will appear in the admin review queue.');
  await refreshSeller();
 }catch(error){msg('marketSellerStatus',error.message||'Could not submit seller application.',true);}
 finally{button.disabled=false;}
});
$('marketListingCategory')?.addEventListener('change',()=>{
 const option=$('marketListingCategory').selectedOptions[0],type=option?.dataset.type||'physical';
 $('marketStockField').hidden=type!=='physical';
 if($('marketDigitalFileField'))$('marketDigitalFileField').hidden=!['digital','learning'].includes(type);
});
$('marketListingForm')?.addEventListener('submit',async e=>{
 e.preventDefault();const button=$('marketListingSubmit');button.disabled=true;
 try{
  const {data:auth}=await sb.auth.getUser();if(!auth.user)throw Error('Please sign in first.');
  const category=categories.find(x=>x.id===$('marketListingCategory').value);if(!category)throw Error('Choose a valid category.');
  const image=$('marketListingImage').value.trim();if(image&&new URL(image).protocol!=='https:')throw Error('Cover image must use HTTPS.');
  const type=category.listing_type,isDigital=['digital','learning'].includes(type);
  const file=$('marketDigitalFile')?.files?.[0]||null;
  if(isDigital&&!file)throw Error('Upload the digital file customers will receive after purchase.');
  if(file){
   const allowed=['application/pdf','application/epub+zip','application/zip','application/vnd.openxmlformats-officedocument.wordprocessingml.document','application/msword','application/vnd.openxmlformats-officedocument.presentationml.presentation','application/vnd.ms-powerpoint','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet','image/png','image/jpeg'];
   if(file.size>25*1024*1024)throw Error('Digital files must be 25 MB or smaller.');
   if(!allowed.includes(file.type))throw Error('This file type is not supported. Use PDF, EPUB, ZIP, Office documents or an image.');
  }
  const delivery=type==='physical'?'shipping':(isDigital?'download':'service_delivery');
  const stock=type==='physical'?Number($('marketListingStock').value||0):null;
  if(type==='physical'&&(!Number.isInteger(stock)||stock<0))throw Error('Enter a valid stock quantity.');
  const listingPayload={seller_id:auth.user.id,category_id:category.id,listing_type:type,title:$('marketListingTitle').value.trim(),description:$('marketListingDescription').value.trim(),price_amount:Number($('marketListingPrice').value),currency:$('marketListingCurrency').value,stock_quantity:stock,delivery_type:delivery,cover_image_url:image||null,status:isDigital?'draft':'pending_review'};
  const {data:created,error:createError}=await sb.from('marketplace_listings').insert(listingPayload).select('id').single();
  if(createError)throw createError;
  if(isDigital){
   const safeName=file.name.normalize('NFKD').replace(/[^a-zA-Z0-9._-]+/g,'_').slice(-120)||'digital-file';
   const path=auth.user.id+'/'+created.id+'/'+safeName;
   const {error:uploadError}=await sb.storage.from('marketplace-digital-files').upload(path,file,{contentType:file.type,upsert:false});
   if(uploadError)throw uploadError;
   const {error:updateError}=await sb.from('marketplace_listings').update({digital_file_path:path,status:'pending_review',updated_at:new Date().toISOString()}).eq('id',created.id).eq('status','draft');
   if(updateError){await sb.storage.from('marketplace-digital-files').remove([path]);throw updateError;}
  }
  msg('marketListingFeedback','Listing and required digital file submitted for admin review. The file is private and can only be downloaded after verified purchase and seller submission.');
  $('marketListingForm').reset();$('marketListingStock').value='1';if($('marketDigitalFileField'))$('marketDigitalFileField').hidden=true;await loadMine();
 }catch(error){msg('marketListingFeedback',error.message||'Could not submit listing.',true);}
 finally{button.disabled=false;}
});
document.querySelector('[data-marketplace-nav]')?.addEventListener('click',()=>{loadMarketplacePage().catch(error=>msg('marketSellerStatus',error.message||'Marketplace could not load.',true));});
window.addEventListener('genzbag-marketplace-refresh',()=>loadMarketplacePage());
})();