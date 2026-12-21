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
 const parcel='<path d="M-17 -10L-2 -17L17 -11L17 10L1 18L-17 11Z M-17 -10L0 -3L17 -11M0 -3L1 18M-10 -14L9 -7L9 0"/>'
 const van='<path d="M-18 10L-24 10L-23 -13Q-12 -14 6 -13L6 10L-9 10M6 -8L15 -8L24 2L24 10L20 10M6 10L11 10M12 -7L12 2L23 2M-32 -6L-27 -6M-36 1L-26 1M-31 7L-27 7"/><circle cx="-14" cy="11" r="4.6"/><circle cx="15.5" cy="11" r="4.6"/>'
 const house='<path d="M-21 0L-1 -18L21 0M-16 -4L-16 16L16 16L16 -4M8 -11L8 -17L14 -17L14 -6"/>'+ (delivered?'<path d="M-8 3L-2 9L9 -3" stroke-width="3"/>':'<path d="M-5 16L-5 3L4 3L5 16"/>')
 const glint='<path d="M-30 -12L-37 -16M-23 -20L-27 -27M-13 -23L-14 -30M22 -18L27 -24M29 -11L37 -15" stroke-width="2.3"/>'
 const move=(x,art,active,done)=>`<g transform="translate(${x} 35)" stroke-width="2.3" opacity="${active?1:done?.85:.48}">${art}${active?glint:''}</g>`
 return wrap(504,64,'<path d="M113 34Q158 30 204 34" stroke-width="2" opacity=".7"/>'+
  `<path d="M293 34Q343 37 382 34" stroke-width="2" opacity="${delivered?.7:.48}" stroke-dasharray="${delivered?'none':'5 7'}"/>`+
  move(84,parcel,false,true)+move(252,van,!delivered,true)+move(420,house,delivered,false))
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
