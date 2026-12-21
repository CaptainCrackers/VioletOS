"""Write an offline MIME example with fictional data. No transport or recipients."""
from pathlib import Path
from email.message import EmailMessage
from email import policy
from email.parser import BytesParser
import json, re, subprocess, sys

root=Path(__file__).resolve().parent
subprocess.run(['python3','compile.py'],cwd=root,check=True)
kind=sys.argv[2] if len(sys.argv)>2 else 'order-confirmation'
sample=json.loads(subprocess.check_output(['node','--input-type=module','-e',"""
import {renderEmail} from './render-email.js'
const kind=process.argv[1]
const order={receipt:'SAMPLE-ORDER',paid_at:'2026-12-16',total:11548,shipping_paid:633,sales_tax:1015}
const tracker={tracking_code:'SAMPLE-TRACKING',public_url:'https://track.easypost.com/sample',carrier:'USPS',
 shipped_at:'2026-12-18',est_delivery_date:'2026-12-22',delivered_at:'2026-12-22'}
const mac=kind==='whats-new-mac'
const release=mac?{
 version:'1.3.9',releaseDate:'2026-12-13',releaseTitle:'What’s new in Violet for Mac 1.3.9.',
 releaseSummary:'One change in this update.',
 features:[{title:'Voice on any Mac',icon:'messages',body:'Voice and chat with ChatGPT no longer need anything else installed.'}]
}:{
 version:'9',releaseDate:'2026-12-10',releaseTitle:'What’s new in Violet OS 9.',
 releaseSummary:'Four changes in this update, one only on the Moto G Play 2024. To update, open Settings › Updates on your phone.',
 features:[
 {icon:'settings',title:'A new look',body:'Home, Settings and your apps now share one plain white design.'},
 {icon:'store',title:'Updates on Home',body:'Home shows Update available when one is ready. Tap it to install. On the Moto G Play 2024.'},
 {icon:'browser',title:'Live browser',body:'Ladybird opens sites live through your paired Mac automatically.'},
 {icon:'camera',title:'Privacy',body:'Settings › Privacy lists what each app may use. Switch any of it off.'}]
}
const email=renderEmail(kind,{order,tracker,unsubscribeUrl:'https://tellviolet.com/unsubscribe/sample',...release})
console.log(JSON.stringify(email))
""",kind],cwd=root))
msg=EmailMessage(policy=policy.SMTP)
msg['Subject']=sample['subject']
msg['From']='Violet <sample@example.invalid>'
msg['Date']='Wed, 16 Dec 2026 12:00:00 -0800'
msg.set_content(sample['text'])
prefix='https://tellviolet.com/email-assets/v2/'
body=sample['html']
paths=set(re.findall(re.escape(prefix)+r'([\w./-]+)',body))
for name in sorted(paths):
    body=body.replace(prefix+name,'cid:'+name.replace('/','-')+'@violet.invalid')
msg.add_alternative(body,subtype='html')
html=msg.get_payload()[-1]
for name in sorted(paths):
    data=(root/'designs/assets'/name).read_bytes()
    typ,sub={'png':('image','png'),'jpg':('image','jpeg'),'woff2':('font','woff2')}[name.split('.')[-1]]
    html.add_related(data,maintype=typ,subtype=sub,cid='<'+name.replace('/','-')+'@violet.invalid>',disposition='inline')
raw=msg.as_bytes()
parsed=BytesParser(policy=policy.default).parsebytes(raw)
assert parsed.get_body(('plain',)).get_content().strip().splitlines()==sample['text'].splitlines()
assert parsed.get_body(('html',)).get_content().strip().splitlines()==body.strip().splitlines()
assert set(re.findall(r'cid:([\w./@-]+)',body))=={part['Content-ID'][1:-1] for part in parsed.walk() if part['Content-ID']}
print(len(paths),'inline assets verified')
Path(sys.argv[1]).write_bytes(raw)
