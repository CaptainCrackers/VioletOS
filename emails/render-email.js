import templates from './compiled.js';
const escape = value => String(value ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
// Light text on the slate paper is wrapped so it stays light in the Gmail app's dark mode (see gmail_dark.py).
const gmail = s => '<span class="gs" style="display:block"><span class="gd" style="display:block">'+s+'</span></span>';
const money = cents => new Intl.NumberFormat('en-US',{style:'currency',currency:'USD'}).format(cents/100);
function url(value, hosts) {
  try {const u=new URL(value); return u.protocol==='https:' && !u.username && !u.password && (!hosts || hosts.includes(u.hostname)) ? u.href : ''; } catch {return '';}
}
const date = (value, fallback='—') => {
  if (!value) return fallback;
  if (typeof value==='string' && /^\d{4}-\d{2}-\d{2}$/.test(value)) value += 'T12:00:00Z';
  const d = new Date(typeof value==='number' ? value*1000 : value);
  return Number.isNaN(d.getTime()) ? fallback : d.toLocaleDateString('en-US',{timeZone:'America/Los_Angeles',month:'short',day:'numeric',year:'numeric'});
};
function decode(s) {return s.replace(/&(#\d+|#x[\da-f]+|\w+);/gi,(m,e)=>e[0]==='#'?String.fromCodePoint(e[1].toLowerCase()==='x'?parseInt(e.slice(2),16):Number(e.slice(1))):({'amp':'&','lt':'<','gt':'>','quot':'"','apos':"'",'nbsp':' ','middot':'·','rsquo':'’','lsquo':'‘','ldquo':'“','rdquo':'”','rarr':'→','ndash':'–','mdash':'—'}[e]??m));}
function plain(html) {
 // Hand-drawn words belong in the plain-text alternative, including inside links.
 html=html.replace(/<img data-lettering="true"[^>]*alt="([^"]+)"[^>]*>/g,'$1');
 return decode(html.replace(/<head[\s\S]*?<\/head>/i,'').replace(/<!--[\s\S]*?-->/g,'').replace(/<div style="display:none[\s\S]*?<\/div>/g,'').replace(/<a\b[^>]*href="([^"]+)"[^>]*>([\s\S]*?)<\/a>/g,(_,href,label)=>label.replace(/<[^>]+>/g,'')+' ('+href+')').replace(/<(?:br|\/p|\/tr|\/h[12])\b[^>]*>/g,'\n').replace(/<[^>]+>/g,' ').replace(/[ \t]+/g,' ').replace(/ *\n */g,'\n').replace(/\n{3,}/g,'\n\n')).trim();
}
export const emailKinds = Object.freeze(Object.keys(templates));
export function renderEmail(kind,data={}) {
 let html=templates[kind];
 if (typeof html !== 'string') throw new Error('Unknown email kind: '+kind);
 const marketing=!['order-confirmation','shipped','delivered'].includes(kind);
 const unsubscribeUrl=url(data.unsubscribeUrl,['tellviolet.com']);
 if (marketing && !unsubscribeUrl) throw new Error('A valid tellviolet.com unsubscribeUrl is required');
 const order=data.order || {}, tracker=data.tracker || {};
 const fields={unsubscribeUrl,paidDate:date(order.paid_at),receipt:order.receipt?'#'+String(order.receipt).toUpperCase():'',orderedDate:date(order.paid_at),shippedDate:date(data.shippedAt||tracker.shipped_at,'✓'),deliveredDate:date(data.deliveredAt||tracker.delivered_at,'✓'),estimatedDate:date(tracker.est_delivery_date||data.estimatedDelivery,'See tracking'),trackingNumber:tracker.tracking_code||data.trackingNumber||'',trackingUrl:url(tracker.public_url||data.trackingUrl,['track.easypost.com']),carrierLine:tracker.carrier?'Shipped with '+tracker.carrier:'Your phone is with the carrier.'};
 let breakdown='';
 if (kind==='order-confirmation') {
  if (!Number.isSafeInteger(order.total) || order.total<0) throw new Error('order.total must be non-negative integer cents');
  fields.total=money(order.total);
  if (Number.isSafeInteger(order.sales_tax) && order.sales_tax>=0 && Number.isSafeInteger(order.shipping_paid) && order.shipping_paid>=0 && order.sales_tax+order.shipping_paid<=order.total) {
   breakdown=[['Violet Phone',order.total-order.sales_tax-order.shipping_paid],['Shipping',order.shipping_paid],['Sales tax',order.sales_tax]].map(([name,cents])=>`<tr><td style="padding:7px 0">${gmail(name)}</td><td align="right" style="padding:7px 0;font-variant-numeric:tabular-nums">${gmail(money(cents))}</td></tr>`).join('');
  }
 }
 if (['shipped','delivered'].includes(kind) && !fields.trackingNumber) throw new Error('tracking number is required');
 let features='';
 if (kind.startsWith('whats-new')) {
  if (!data.version || !Array.isArray(data.features) || !data.features.length) throw new Error('Release version and features are required');
  fields.version=data.version; fields.releaseDate=date(data.releaseDate);fields.releaseTitle=data.releaseTitle||`What’s new in ${kind.endsWith('mac')?'Violet for Mac':'Violet OS'} ${data.version}`;fields.releaseSummary=data.releaseSummary||`${data.features.length} ${data.features.length===1?'change':'changes'} in this update.`;
  const prefix='What’s new in ';
  const splitTitle=String(fields.releaseTitle).startsWith(prefix);
  fields.releaseProduct=splitTitle ? fields.releaseTitle.slice(prefix.length) : fields.releaseTitle;
  html=html.replace(/\{\{#prefix\}\}([\s\S]*?)\{\{\/prefix\}\}/,(_,ink)=>splitTitle?ink:'');
  features=data.features.map(f=>{
   const mark=f.mark||f.icon;
   const icon=['browser','camera','messages','settings','store'].includes(mark)
    ? `<td width="50" valign="top" style="padding:2px 16px 0 0"><img src="https://tellviolet.com/email-assets/v2/marks/${mark}.png" width="50" height="50" alt="" style="display:block"></td>` : '';
   return `<tr><td class="px" style="padding:28px 48px 0"><table role="presentation" cellpadding="0" cellspacing="0" border="0" width="100%"><tr>${icon}<td valign="top"><h2 style="margin:0;font:400 22px/1.25 'Space Grotesk',Helvetica,Arial,sans-serif;color:#ffffff">${gmail(escape(f.title))}</h2><p style="margin:6px 0 0;font:400 16px/1.55 'Space Grotesk',Helvetica,Arial,sans-serif;color:#e4e8e6">${gmail(escape(f.description||f.body||f.line||''))}</p></td></tr></table></td></tr>`;
  }).join('');
 }
 html=html.replace(/\{\{(\w+)\}\}/g,(_,key)=>key==='breakdown'?breakdown:key==='features'?features:escape(fields[key]));
 // Missing public tracking URLs must never leave sample or empty clickable links.
 if (!fields.trackingUrl && ['shipped','delivered'].includes(kind)) {
  html=html.replace(/<!--[\s\S]*?-->/g,'').replace(/<a\b[^>]*href=""[^>]*>[\s\S]*?<\/a>/g,'');
 }
 html=html.replace('Shipped &middot; ✓','Shipped').replace('Delivered &middot; ✓','Delivered');
 let subject=decode(html.match(/<title>([\s\S]*?)<\/title>/)?.[1]||'Violet').replace(/[\r\n]+/g,' ').trim();
 if (kind==='order-confirmation') subject='Your Violet order is confirmed'+(order.receipt?' · Receipt':'');
 if (data.test) {subject='[Test] '+subject;html=html.replace(/(<body\b[^>]*>)/i,'$1<p style="margin:0;padding:16px;color:#ffffff;background-color:#333d3f;background-image:linear-gradient(#333d3f,#333d3f)">'+gmail('Test email · sample order data')+'</p>');}
 return {subject,html,text:plain(html)};
}
