from pathlib import Path
import re,json
root=Path(__file__).resolve().parent/'designs'
def slot(html, name, replacement):
 start, end = '<!--violet:'+name+'-->', '<!--/violet:'+name+'-->'
 if html.count(start)!=1 or html.count(end)!=1 or html.index(start)>html.index(end):
  raise ValueError(f'{kind}: missing or duplicated {name} markers')
 return html.split(start)[0]+replacement+html.split(end)[1]

out={}
for path in sorted(root.glob('[0-9][0-9]-*.html')):
 kind=path.stem[3:]
 if kind in out: raise ValueError(f'Duplicate design: {kind}')
 h=path.read_text()
 h=re.sub(r'<!--\s+.*?-->', '', h, flags=re.S)
 h=h.replace('https://tellviolet.com/violet-site/mac/west-dusk.jpg','https://tellviolet.com/email-assets/v2/mac-west-dusk.jpg').replace('https://tellviolet.com/violet-site/assets/space-grotesk-latin-wght-normal-BhU9QXUp.woff2','https://tellviolet.com/email-assets/v2/space-grotesk.woff2')
 h=re.sub(r'(?<![-/])assets/', 'https://tellviolet.com/email-assets/v2/', h)
 h=h.replace('https://example.invalid/unsubscribe','{{unsubscribeUrl}}')
 if kind=='order-confirmation':
  for a,b in {'#SAMPLE-ORDER':'{{receipt}}','December 16, 2026':'{{paidDate}}','Dec 16, 2026':'{{paidDate}}','$99.00':'{{subtotal}}','$6.33':'{{shipping}}','$10.15':'{{tax}}','$115.48':'{{total}}'}.items():h=h.replace(a,b)
  h=slot(h,'breakdown','{{breakdown}}')
 if kind in ['shipped','delivered']:
  h=h.replace('Receipt #SAMPLE-ORDER','{{receipt}}')
  for a,b in {'Dec 22, 2026':'{{deliveredDate}}','Dec 16':'{{orderedDate}}','Dec 18, 2026':'{{shippedDate}}','Dec 18':'{{shippedDate}}','Est. Dec 21&ndash;23':'{{estimatedDate}}','Dec 22':'{{deliveredDate}}','SAMPLE-TRACKING':'{{trackingNumber}}','Shipped with USPS':'{{carrierLine}}','https://example.invalid/tracking':'{{trackingUrl}}'}.items():h=h.replace(a,b)
 if kind.startswith('whats-new'):
  h=re.sub(r'(<title>).*?(</title>)',r'\1{{releaseTitle}}\2',h,flags=re.S)
  # The prefix is used only when the supplied heading starts with these exact words.
  prefix=h.split('<!--violet:prefix-->')[1].split('<!--/violet:prefix-->')[0]
  h=slot(h,'prefix','{{#prefix}}'+prefix+'{{/prefix}}')
  h=slot(h,'product','{{releaseProduct}}')
  h=slot(h,'summary','<span class="gs" style="display:block"><span class="gd" style="display:block">{{releaseSummary}}</span></span>')
  h=slot(h,'features','{{features}}')
  h=h.replace('13 December','{{releaseDate}}').replace('10 December','{{releaseDate}}').replace('1.3.9','{{version}}')
 if kind=='whats-new-os':
  h=slot(h,'sample','')
 if kind.startswith('day-'):
  h=h.replace('padding:14px 24px','padding:14px 16px')
 if kind=='shipped':
  h=h.replace('USPS tracking {{trackingNumber}}. Estimated arrival Dec 21&ndash;23.', 'Tracking number {{trackingNumber}}.').replace('>Delivered<br>', '>Delivery<br>')
 if kind.startswith('whats-new'):
  h=re.sub(r'(<div style="display:none;max-height:[^>]+>).*?(?=&#8199;)', r'\1{{releaseSummary}}', h)
 if '<!--violet:' in h or 'SAMPLE-' in h or 'example.invalid' in h:
  raise ValueError(f'{kind}: uncompiled placeholder')
 out[kind]=h
Path(__file__).with_name('compiled.js').write_text('export default '+json.dumps(out,ensure_ascii=False)+';\n')
