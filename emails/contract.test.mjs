import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync,existsSync} from 'node:fs';
import {emailKinds,renderEmail} from './render-email.js';

const fixtures = {
  order:{receipt:'ZX77',paid_at:'2026-12-16',total:11548,shipping_paid:633,sales_tax:1015},
  tracker:{tracking_code:'REAL123',public_url:'https://track.easypost.com/real',carrier:'USPS',
    shipped_at:'2026-12-18',est_delivery_date:'2026-12-22',delivered_at:'2026-12-22'},
  unsubscribeUrl:'https://tellviolet.com/unsubscribe/test-token',version:'2.0.0',
  releaseDate:'2026-12-16',features:[{title:'New feature',description:'Real release description',icon:'camera'}]
};
const original=JSON.parse(readFileSync(new URL('approved-copy.json',import.meta.url)));
test('the original set of 13 email kinds remains available',()=>{
  assert.deepEqual(emailKinds,Object.keys(original));
});
for (const kind of emailKinds) test(kind+' preserves copy, text alternative, preview and links',()=>{
  const {html,subject,text}=renderEmail(kind,fixtures);
  const links=Array.from(html.matchAll(/href="([^"]*)"/g),m=>m[1]);
  for (const [,label] of html.matchAll(/<img data-lettering="true"[^>]*alt="([^"]+)"[^>]*>/g)) assert.ok(text.includes(label));
  const alternatives=Array.from(html.replace(/<img data-lettering="true"[^>]*>/g,'').matchAll(/alt="([^"]+)"/g),m=>m[1]);
  const preview=html.match(/<div style="display:none[^>]*>(.*?)<\/div>/s)?.[1];
  assert.deepEqual({subject,text,links,alternatives,...(preview===undefined?{}:{preview})},original[kind]);
  assert.ok(Buffer.byteLength(html)<100000);
  for(const m of html.matchAll(/https:\/\/tellviolet\.com\/email-assets\/v2\/([\w./-]+)/g))
    assert.ok(existsSync(new URL('designs/assets/'+m[1],import.meta.url)),m[1]);
});

test('shipment artwork follows the event and its link needs a valid tracking URL',()=>{
  for(const kind of ['shipped','delivered']){
    const mail=renderEmail(kind,fixtures);
    assert.ok(mail.html.includes('ink-route-'+kind+'.png'));
    const missing=renderEmail(kind,{...fixtures,tracker:{tracking_code:'T'.repeat(42)}});
    assert.match(missing.html,/class="tracking-field"[^>]*ink-tracking-frame\.png/);
    assert.match(missing.html,/<span class="tracking"[^>]*user-select:all[^>]*>T{42}<\/span>/);
    assert.doesNotMatch(mail.html,/<script|onclick=|navigator\.clipboard/i);
    assert.doesNotMatch(missing.html,/ink-track\.png|ink-details\.png|href=""/);
    assert.match(missing.text,/Download/);
  }
});
test('dynamic releases keep custom titles intact and escape feature text',()=>{
  for(const kind of ['whats-new-mac','whats-new-os']){
    const mail=renderEmail(kind,fixtures);
    assert.ok(mail.html.includes('ink-news.png'));
    const releaseTitle='A quieter Mac & a faster phone';
    const custom=renderEmail(kind,{...fixtures,releaseTitle,features:[
      {title:'Audio',description:'A & B',icon:'messages'},
      {title:'Second',body:'<em>Plain text</em>'}
    ]});
    assert.equal(custom.subject,releaseTitle);
    assert.ok(custom.text.includes(releaseTitle));
    assert.match(custom.html,/A quieter Mac &amp; a faster phone/);
    assert.match(custom.html,/&lt;em&gt;Plain text/);
    assert.doesNotMatch(custom.html,/ink-news\.png|whats-new-os-9|\{\{/);
  }
});

test('shipping and welcome preview the Mac app, delivery shows the phone',()=>{
  for(const kind of ['shipped','signup','delivered']){
    const {html}=renderEmail(kind,fixtures);
    assert.equal(html.includes('/ink-mac.png'),kind!=='delivered');
    assert.doesNotMatch(html,/violet-phone-in-hand\.png/);
    assert.equal(html.includes('/phone-order-build.png'),kind==='delivered');
    if(kind==='delivered') assert.match(html,/What do you want to build\?/);
  }
});
test('each tracking email identifies exactly one current step in live text',()=>{
  for(const kind of ['shipped','delivered']){
    const {html}=renderEmail(kind,fixtures);
    const steps=[...html.matchAll(/<td class="current" aria-current="step"[^>]*>(.*?)<\/td>/gs)];
    assert.equal(steps.length,1);
    assert.ok(steps[0][1].includes(kind==='shipped'?'Shipped<br>':'Delivered<br>'));
  }
});
