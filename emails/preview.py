"""Write an offline MIME example with fictional data. No transport or recipients."""
from pathlib import Path
from email.message import EmailMessage
from email import policy
from email.parser import BytesParser
import json, re, subprocess, sys

root=Path(__file__).resolve().parent
subprocess.run(['python3','compile.py'],cwd=root,check=True)
sample=json.loads(subprocess.check_output(['node','--input-type=module','-e',"""
import {renderEmail} from './render-email.js'
const order={receipt:'SAMPLE-ORDER',paid_at:'2026-12-16',total:11548,shipping_paid:633,sales_tax:1015}
console.log(JSON.stringify(renderEmail('order-confirmation',{order})))
"""],cwd=root))
msg=EmailMessage(policy=policy.SMTP)
msg['Subject']=sample['subject']
msg['From']='Violet <sample@example.invalid>'
msg['Date']='Wed, 16 Dec 2026 12:00:00 -0800'
msg.set_content(sample['text'])
prefix='https://tellviolet.com/email-assets/v2/'
body=sample['html']
paths=set(re.findall(re.escape(prefix)+r'([\w./-]+)',body))
for name in sorted(paths):
    body=body.replace(prefix+name,'cid:'+name+'@violet.invalid')
msg.add_alternative(body,subtype='html')
html=msg.get_payload()[-1]
for name in sorted(paths):
    data=(root/'designs/assets'/name).read_bytes()
    typ,sub={'png':('image','png'),'jpg':('image','jpeg'),'woff2':('font','woff2')}[name.split('.')[-1]]
    html.add_related(data,maintype=typ,subtype=sub,cid='<'+name+'@violet.invalid>',disposition='inline')
raw=msg.as_bytes()
parsed=BytesParser(policy=policy.default).parsebytes(raw)
assert parsed.get_body(('plain',)).get_content().strip().splitlines()==sample['text'].splitlines()
assert parsed.get_body(('html',)).get_content().strip().splitlines()==body.strip().splitlines()
assert set(re.findall(r'cid:([\w./@-]+)',body))=={part['Content-ID'][1:-1] for part in parsed.walk() if part['Content-ID']}
print(len(paths),'inline assets verified')
Path(sys.argv[1]).write_bytes(raw)
