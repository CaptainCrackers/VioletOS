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
