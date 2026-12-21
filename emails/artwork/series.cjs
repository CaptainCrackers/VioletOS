const {wrap,writing,box,length} = require('./ink.cjs')

// Each line sets a phrase and the word to emphasize. The last gets a pen flourish.
const headlines = {
 shipped: [['Your phone is','phone'],['on its way.','way']],
 delivered: [['Your phone','phone'],['is here.','here']],
 signup: [['Hi, it’s Violet.','Violet']],
 'day-1': [['Choose how',''],['Violet thinks.','thinks']],
 'day-2': [['Need an idea?','idea'],['Take a mission.','mission']],
 'day-3': [['Just ask for','ask'],['an app.','app']],
 'day-4': [['Hold the power','power'],['button. Talk.','Talk']],
 'day-5': [['Turn on',''],['Violet Shield.','Shield']],
 'day-6': [['Share what','Share'],['you built.','built']],
 'day-7': [['Don’t trust us.',''],['Check.','Check']],
}
function heading(lines) {
 const size=Math.min(42,428*26/Math.max(...lines.map(([text])=>length(text))))
 const y=35+(lines.length-1)*70
 const [line,word]=lines.at(-1)
 const x=230+(length(line.slice(0,line.indexOf(word)))-length(line)/2)*size/26
 const w=length(word)*size/26
 const strokes=lines.map(([text,bold],i)=>writing(text,230,35+i*70,size,1.94,i?-.6:-1,bold)).join('')
 const baseline=word.endsWith('y')?52:43
 const flourish=`<path transform="translate(${x} ${y+baseline})" d="M-3 1 Q${w*.5} -4 ${w+3} -2 L${w*.79} 1" stroke-width="2.3"/>`
 return wrap(460,y+baseline+9,strokes+flourish)
}
function subhead(lines,bold,size=26) {
 const w=Math.ceil(Math.max(...lines.map(length))*size/26+22)
 return wrap(w,lines.length*44+18,lines.map((t,i)=>writing(t,w/2,25+44*i,size,2.08,-.8,t.includes(bold)?bold:'')).join(''))
}
function button(text,w,h=66){
 const size=Math.min(19,(w-52)*26/length(text))
 return wrap(w,h,box(w,h)+writing(text,w/2,h/2-4,size,2.45,-1))
}
// The three centers align to the thirds of the live label table below the illustration.
function route(delivered) {
 // Simple, evenly weighted symbols. Freehand strokes belong only to the selection.
 const parcel='<path d="M0-21 19-11V11L0 21-19 11V-11Z M-19-11 0-1 19-11 M0-1V21 M-9.5-16 9.5-6V1"/>'
 const truck='<path d="M-20 10H-23V-14H5V10H-10M5-7H15L23 2V10H20M5 10H10M12-7V2H23"/><circle cx="-15" cy="10" r="5"/><circle cx="15" cy="10" r="5"/>'
 const home='<path d="M-18-4 0-20 18-4V16Q18 18 16 18H-16Q-18 18-18 16Z"/>' +
   (delivered ? '<path d="M-8 1  -2 7  9-4" stroke-width="4"/>' : '<path d="M-5 18V3H5V18"/>')
 const ink=`<g transform="rotate(-10)" stroke="#fffdf4">
   <path fill="#fffdf4" stroke-width="2" d="M-2-35C16-37 35-25 36-5Q38 9 32 19C25 33 8 36-5 35C-24 33-38 21-37 1Q-37-15-27-24C-20-32-10-34-2-35Z"/>
   <path stroke-width="2.6" d="M32-22C20-41-10-48-31-27C-48-12-44 15-28 29C-14 43 11 42 30 27C48 12 43-15 23-30"/>
   <path stroke-width="2" d="M-36 24C-52-1-31-35-7-39C18-44 37-29 39-7C45 14 23 38 3 41Q-16 44-31 28"/>
 </g>`
 const step=(x,icon,active,done)=>`<g transform="translate(${x} 50)">
   ${active ? ink : ''}
   <g stroke="${active?'#263234':'#fffdf4'}" opacity="${active?1:done?.78:.52}" stroke-width="3.2" transform="scale(${active?1:.86})">${icon}</g>
 </g>`
 const left=delivered?'M115 50H220':'M115 50H198'
 const right=delivered?'M284 50H366':'M306 50H389'
 return wrap(504,100,
   `<path d="${left}" stroke-width="2" opacity=".63"/><path d="${right}" stroke-width="2" opacity="${delivered?.63:.45}" stroke-dasharray="${delivered?'none':'5 8'}"/>`+
   step(84,parcel,false,true)+step(252,truck,!delivered,true)+step(420,home,delivered,false))
}
exports.route=route
exports.build=async function build(root,sharp){
 const images={
  'route-shipped':route(false),'route-delivered':route(true),
  'while':subhead(['While you wait'],'wait'),
  'steps':subhead(['Three steps to','your first app'],'first'),
  'two':subhead(['Two things to try now'],'try'),
  'check':subhead(['What it checks'],'checks'),
  'try':subhead(['Try this'],'Try'),
  'news':subhead(['What’s new in'],'new',36),
  'track':button('Track your package',286),
  'details':button('See delivery details →',320),
  'get':button('Download Violet for Mac →',354),
  'apps':button('See apps people built →',334),
  'free':button('Try Violet for Mac, free →',360),
  'gpt':button('Ask ChatGPT',190,60),
  'claude':button('Ask Claude',190,60),
 }
 for(const [kind,lines] of Object.entries(headlines))images[kind]=heading(lines)
 for(const [name,svg] of Object.entries(images)){
  await sharp(Buffer.from(svg),{density:216}).png({palette:true,colours:128}).toFile(root+'ink-'+name+'.png')
 }
}
