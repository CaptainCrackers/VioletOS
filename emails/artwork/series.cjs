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
 // Draw each edge as a pen stroke. The paper shows through the current step.
 const parcel='<path d="M-19-10 Q-10-16 0-21 Q10-17 19-11 Q20-2 18 11 L0 21 Q-10 16-19 10 Q-20 2-19-11 M-18-10 Q-9-4 0-1 L18-10 M0-1 Q-1 11 0 21 M-10-15 Q-3-11 9-6 L9 1"/>'
 const truck='<path d="M-20 9 L-24 9 Q-23-4-24-15 Q-11-16 4-14 L5 9 Q-1 10-10 9 M5-8 Q11-9 15-8 L23 1 L24 9 L20 9 M5 9L10 9 M12-7 L12 1 Q18 2 22 1 M-14 4 C-21 3-22 14-15 14 C-8 15-8 4-15 4 M15 4 C9 3 8 14 15 14 C22 15 22 4 15 4"/>'
 const home='<path d="M-22-1 Q-11-13 0-21 Q9-13 22-2 M-17-6 Q-18 6-17 17 Q1 18 17 16 Q18 9 17-6"/>' +
   (delivered ? '<path d="M-8 1Q-5 6-2 8Q3 2 9-5" stroke-width="4.2"/>' : '<path d="M-5 17L-5 3Q0 2 5 3L6 16"/>')
 const ink=`<g transform="rotate(-10)" stroke-width="3.3">
   <path d="M22-31C5-44-20-39-33-21Q-44-6-39 10C-34 31-13 43 6 40C30 37 44 16 41-5C40-24 23-42 0-41Q-15-41-27-31"/>
   <path stroke-width="1.9" d="M-24-33C-46-19-51 12-31 31Q-15 45 7 43C24 41 38 27 42 14"/>
 </g>`
 const step=(x,icon,active,done)=>`<g transform="translate(${x} 50)">
   ${active ? ink : ''}
   <g opacity="${active?1:done?.8:.55}" stroke-width="${active?3.55:3.1}" transform="scale(${active?1:.88}) rotate(-3)">${icon}</g>
 </g>`
 const left=delivered?'M115 50 Q162 48 219 50':'M115 50 Q151 51 196 49'
 const right=delivered?'M285 50 Q332 51 364 49':'M307 50 Q334 49 388 50'
 return wrap(504,100,
   `<path d="${left}" stroke-width="2" opacity=".63"/><path d="${right}" stroke-width="2" opacity="${delivered?.63:.45}" stroke-dasharray="${delivered?'none':'5 8'}"/>`+
   step(84,parcel,false,true)+step(252,truck,!delivered,true)+step(420,home,delivered,false))
}
function trackingFrame() {
 return wrap(384,94,`<path opacity=".84" stroke-width="1.85" d="M17 6 Q99 3 181 5 T367 4 Q379 3 379 14 L380 76 Q381 87 370 87 Q273 90 178 88 Q113 87 16 90 Q4 90 5 77 Q6 48 4 17 Q3 6 17 6Z"/>
 <path opacity=".63" stroke-width="1.25" d="M3 36 Q1 6 11 5 Q50 2 99 4 M277 91 Q340 91 372 89 Q384 88 381 56"/>`)
}
exports.route=route
exports.build=async function build(root,sharp){
 const images={
  'tracking-frame':trackingFrame(),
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
