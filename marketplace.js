(()=>{'use strict';
const SUPABASE_URL='https://pihesnxftmrzmsoikvfz.supabase.co';
const SUPABASE_KEY='sb_publishable_r14npkqDg7b8nthhvljX3A_HugjXL1S';
const sb=window.supabase?.createClient(SUPABASE_URL,SUPABASE_KEY,{auth:{persistSession:true,autoRefreshToken:true,detectSessionInUrl:true,flowType:'pkce'}});
const $=id=>document.getElementById(id);
const esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const money=(v,c)=>new Intl.NumberFormat('en-UG',{maximumFractionDigits:0}).format(Number(v||0))+' '+(c||'UGX');
let user=null,categories=[],allListings=[],seller=null,activeCategory='all';
function msg(id,value,error=false){const el=$(id);if(el){el.textContent=value||'';el.style.color=error?'#a12e36':'#315b45';}}
function categoryMarkup(){const host=$('marketCategories');if(!host)return;host.innerHTML='<button type="button" class="market-chip '+(activeCategory==='all'?'active':'')+'" data-market-cat="all">All</button>'+categories.map(c=>'<button type="button" class="market-chip '+(activeCategory===c.id?'active':'')+'" data-market-cat="'+esc(c.id)+'">'+esc(c.name)+'</button>').join('');$('marketCategoryCount').textContent=categories.length+' categories';}
function renderListings(){
 const host=$('marketListings');if(!host)return;
 const q=($('marketSearch')?.value||'').trim().toLowerCase();
 const rows=allListings.filter(x=>(activeCategory==='all'||x.category_id===activeCategory)&&(!q||[x.title,x.description,x.store_name,x.listing_type].join(' ').toLowerCase().includes(q)));
 $('marketListingCount').textContent=rows.length+' listings';
 if(!rows.length){host.innerHTML='<div class="market-empty market-panel" style="grid-column:1/-1">No approved listings match your search yet. Sellers can apply to open a shop and submit products for review.</div>';return;}
 host.innerHTML=rows.map(x=>'<article class="market-card">'+(x.cover_image_url?'<img loading="lazy" src="'+esc(x.cover_image_url)+'" alt="'+esc(x.title)+'">':'<div style="height:150px;border-radius:12px;background:linear-gradient(135deg,#e7e6ff,#ffe2ef,#fff4c9,#d9f7e2);display:grid;place-items:center;font-size:35px">🛍️</div>')+'<span class="market-tag">'+esc(x.listing_type)+'</span><h3>'+esc(x.title)+'</h3><p>'+esc(x.description.slice(0,115))+(x.description.length>115?'…':'')+'</p><strong class="market-price">'+money(x.price_amount,x.currency)+'</strong><p>Seller: '+esc(x.store_name||'GenZBag seller')+'</p><button class="market-button" type="button" data-market-buy="${esc(x.id)}">Buy now</button></article>').join('');
}
async function loadMine(){
 const host=$('marketMyListings');if(!host)return;
 if(!user){host.textContent='Sign in to view your listings.';return;}
 const {data,error}=await sb.from('marketplace_listings').select('id,title,listing_type,price_amount,currency,status,created_at').eq('seller_id',user.id).order('created_at',{ascending:false}).limit(50);
 if(error){host.textContent='Your listings could not be loaded: '+error.message;return;}
 if(!data?.length){host.innerHTML='<div class="market-empty">You have not submitted any listings yet.</div>';return;}
 host.innerHTML='<div class="market-table-wrap"><table class="market-table"><thead><tr><th>Listing</th><th>Type</th><th>Price</th><th>Status</th></tr></thead><tbody>'+data.map(x=>'<tr><td>'+esc(x.title)+'</td><td>'+esc(x.listing_type)+'</td><td>'+money(x.price_amount,x.currency)+'</td><td>'+esc(x.status.replace(/_/g,' '))+'</td></tr>').join('')+'</tbody></table></div>';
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

$('marketListings')?.addEventListener('click',async e=>{
 const button=e.target.closest('[data-market-buy]');if(!button)return;
 if(!user){alert('Please sign in to place an order.');return;}
 const phone=prompt('Enter the mobile-money number to receive the payment prompt (for example 07XXXXXXXX or +2567XXXXXXXX):');
 if(phone===null)return;
 if(!/^(?:\\+?256|0)?[0-9]{9,12}$/.test(phone.trim())){alert('Enter a valid mobile-money number.');return;}
 button.disabled=true;const oldText=button.textContent;button.textContent='Starting secure checkout…';
 try{
  const {data,error}=await sb.functions.invoke('marketplace-checkout',{body:{
   listing_id:button.dataset.marketBuy,quantity:1,payer_phone:phone.trim(),
   idempotency_key:crypto.randomUUID()
  }});
  if(error)throw error;
  if(!data?.ok)throw new Error(data?.error||'Checkout could not be started.');
  alert((data.message||'Check your phone for the payment prompt.')+
   '\\nOrder: '+(data.order_number||'pending')+
   '\\nAmount: '+money(data.amount,data.currency)+
   '\\nReference: '+data.reference+
   '\\n\\nYour order is confirmed only after payment verification.');
  button.textContent=data.status==='verified'?'Paid':'Payment pending';
 }catch(error){
  alert('Checkout could not be completed: '+(error.message||'Please try again.'));
  button.disabled=false;button.textContent=oldText;
 }
});

$('marketSearch')?.addEventListener('input',renderListings);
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
});
$('marketListingForm')?.addEventListener('submit',async e=>{
 e.preventDefault();const button=$('marketListingSubmit');button.disabled=true;
 try{
  const {data:auth}=await sb.auth.getUser();if(!auth.user)throw Error('Please sign in first.');
  const category=categories.find(x=>x.id===$('marketListingCategory').value);if(!category)throw Error('Choose a valid category.');
  const image=$('marketListingImage').value.trim();if(image&&new URL(image).protocol!=='https:')throw Error('Cover image must use HTTPS.');
  const type=category.listing_type;
  const delivery=type==='physical'?'shipping':(['digital','learning'].includes(type)?'download':'service_delivery');
  const stock=type==='physical'?Number($('marketListingStock').value||0):null;
  if(type==='physical'&&(!Number.isInteger(stock)||stock<0))throw Error('Enter a valid stock quantity.');
  const {error}=await sb.from('marketplace_listings').insert({seller_id:auth.user.id,category_id:category.id,listing_type:type,title:$('marketListingTitle').value.trim(),description:$('marketListingDescription').value.trim(),price_amount:Number($('marketListingPrice').value),currency:$('marketListingCurrency').value,stock_quantity:stock,delivery_type:delivery,cover_image_url:image||null,status:'pending_review'});
  if(error)throw error;
  msg('marketListingFeedback','Listing submitted for admin review. It will appear publicly only after approval.');
  $('marketListingForm').reset();$('marketListingStock').value='1';await loadMine();
 }catch(error){msg('marketListingFeedback',error.message||'Could not submit listing.',true);}
 finally{button.disabled=false;}
});
document.querySelector('[data-marketplace-nav]')?.addEventListener('click',()=>{loadMarketplacePage().catch(error=>msg('marketSellerStatus',error.message||'Marketplace could not load.',true));});
window.addEventListener('genzbag-marketplace-refresh',()=>loadMarketplacePage());
})();