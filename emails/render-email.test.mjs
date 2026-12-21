import {test} from 'node:test';
import assert from 'node:assert/strict';
import {emailKinds,renderEmail} from './render-email.js';
const fixture={order:{receipt:'ZX77',paid_at:1797617000,total:11548,shipping_paid:633,sales_tax:1015},tracker:{tracking_code:'REAL123',public_url:'https://track.easypost.com/real',carrier:'USPS'},unsubscribeUrl:'https://tellviolet.com/unsubscribe/test-token',version:'2.0.0',features:[{title:'New feature',description:'Real release description'}]};
for (const kind of emailKinds) test(kind+' uses production URLs and real data',()=>{
 const email=renderEmail(kind,fixture);
 assert.doesNotMatch(email.html,/violet-ring\.png|apple-touch-icon/);
 assert.match(email.html,/<img src="[^"]+violet-phone-wordmark\.png"[^>]+alt="Violet Phone"/);
 assert.doesNotMatch(email.html,/violet-phone-wordmark\.png[^>]*margin-left/);
 assert.ok(email.subject && email.html && email.text);
 assert.doesNotMatch(email.html,/example\.invalid|SAMPLE-TRACKING|SAMPLE-ORDER|1\.3\.9|src="assets/);
 for (const match of email.html.matchAll(/(?:src|background)="([^"]+)"/g)) assert.ok(match[1].startsWith('https://tellviolet.com/'),match[1]);
 assert.doesNotMatch(email.html,/email-https|\{\{/);
 assert.doesNotMatch(email.text,/<table|<style|<html/);
 if (!['shipped','delivered','order-confirmation'].includes(kind)) assert.ok(email.text.includes(fixture.unsubscribeUrl));
});
test('legacy receipt omits unavailable breakdown',()=>{
 const e=renderEmail('order-confirmation',{order:{total:5000}});
 assert.match(e.html,/\$50\.00/);assert.doesNotMatch(e.html,/\$99|Sales tax|Shipping<|#34|undefined|Invalid Date/);
});
test('receipt uses exact charged breakdown',()=>{
 const e=renderEmail('order-confirmation',fixture);assert.match(e.html,/\$99\.00/);assert.match(e.html,/\$115\.48/);assert.match(e.html,/#ZX77/);
});
test('requires valid cents, real unsubscribe and release data',()=>{
 assert.throws(()=>renderEmail('order-confirmation',{order:{total:NaN}}));
 assert.throws(()=>renderEmail('signup',{}));
 assert.throws(()=>renderEmail('signup',{unsubscribeUrl:'javascript:alert(1)'}));
 assert.throws(()=>renderEmail('whats-new-os',{unsubscribeUrl:fixture.unsubscribeUrl}));
});
test('escapes receipt and tracker input',()=>{
 const e=renderEmail('shipped',{...fixture,tracker:{tracking_code:'<img src=x onerror=boom>',public_url:'javascript:boom'}});
 assert.doesNotMatch(e.html,/javascript:|<img src=x|href=""/);assert.match(e.html,/&lt;img/);
});
test('test subject and visible notice',()=>{const e=renderEmail('order-confirmation',{...fixture,test:true});assert.match(e.subject,/^\[Test\] /);assert.match(e.text,/Test email · sample order data/);});
test('release escapes copy and changes version',()=>{const e=renderEmail('whats-new-os',{...fixture,features:[{title:'<script>',description:'a & b'}]});assert.match(e.html,/&lt;script&gt;/);assert.match(e.html,/2\.0\.0/);assert.doesNotMatch(e.html,/Privacy lists/);});
test('plain text contains receipt total and marketing opt-out beyond Outlook buttons',()=>{
 assert.match(renderEmail('order-confirmation',fixture).text,/Total paid[\s\S]*115\.48/);
 for(let n=1;n<=7;n++) assert.match(renderEmail('day-'+n,fixture).text,/Stop first-week emails \(https:/);
});
test('release dates and optional icons are dynamic without old OS screenshot',()=>{
 const e=renderEmail('whats-new-os',{...fixture,releaseDate:'2027-02-01T20:00:00Z',features:[{title:'Fresh',description:'Updated',icon:'camera'}]});
 assert.match(e.html,/Feb 1, 2027/);assert.match(e.html,/marks\/camera.png/);assert.doesNotMatch(e.html,/10 December|whats-new-os-9/);
});
test('absent shipment dates do not invent calendar date',()=>{
 const e=renderEmail('shipped',fixture);assert.doesNotMatch(e.html,/Shipped, 2026|Shipped &middot; Shipped/);
});

test('first mission has two steps and a direct Mac link',()=>{
 const email=renderEmail('order-confirmation',fixture);
 for(const body of [email.text,email.html]){
  assert.match(body,/https:\/\/tellviolet\.com\/download\//);
  assert.doesNotMatch(body,/Open Apps or Games|spaceship pink|Browse more missions/i);
  assert.doesNotMatch(body,/podcast app|Paste this into your coding agent/i);
 }
 assert.ok(email.html.includes('1. <a href="https://tellviolet.com/download/" style="color:#ffffff;text-decoration:underline">Download Violet for Mac</a><br>2. Build or mod a game or app.'));
 assert.ok(email.text.replace(/\s+/g,' ').includes('Your first mission 1. Download Violet for Mac (https://tellviolet.com/download/) 2. Build or mod a game or app.'));
});
