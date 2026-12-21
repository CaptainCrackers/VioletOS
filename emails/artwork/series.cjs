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
 const parcel = '<path d="M-19 -11L0 -19L19 -12L19 11L1 20L-19 12Z M-19 -11L0 -3L19 -12M0 -3L1 20M-10 -15L10 -7L10 1L6 1L5 5L5 -5L-14 -13"/>'
 const van = '<path d="M-20 11H-24L-23 -14Q-8 -15 5 -14L5 11H-10M5 -9H16L24 1L24 10L20 11M5 11H10M11 -8V1L23 1M-13 -4L-10 -1L-4 -8"/><circle cx="-15" cy="11" r="4.7"/><circle cx="15" cy="11" r="4.7"/>'
 const house = '<path d="M-23 0L0 -20L23 0M-18 -4L-17 18Q0 17 18 18L18 -4M9 -13L9 -19L15 -19L15 -8"/>' +
   (delivered ? '<path d="M-9 2L-2 9L10 -4" stroke-width="4.5"/>' : '<path d="M-5 17L-5 3L5 3L5 17"/>')
 const current = '<path stroke="none" fill="#fffdf4" d="M2 -36C23 -36 36 -20 36 0C36 21 20 36 0 36C-21 36 -37 20 -36 -1C-35 -22 -19 -37 2 -36Z"/>' +
   '<path stroke-width="2.8" d="M-34 -31L-41 -37M-21 -40L-24 -49M-43 -19L-51 -22M32 -32L40 -40M42 -18L51 -20"/>'
 const step = (x,icon,active,done) => {
   const art = active ? current+`<g stroke="#273234" stroke-width="3.1">${icon}</g>`
     : `<g opacity="${done ? .73 : .5}" stroke-width="2.9" transform="scale(.88)">${icon}</g>`
   return `<g transform="translate(${x} 54)">${art}</g>`
 }
 const first = delivered ? 'M112 55Q165 52 219 54' : 'M112 55Q158 52 203 54'
 const last = delivered ? 'M285 54Q329 56 371 54' : 'M301 54Q345 56 389 54'
 return wrap(504,98,
   `<path d="${first}" stroke-width="2.2" opacity=".68"/><path d="${last}" stroke-width="2.2" opacity="${delivered ? .68 : .45}" stroke-dasharray="${delivered ? 'none' : '5 8'}"/>`+
   step(84,parcel,false,true)+step(252,van,!delivered,true)+step(420,house,delivered,false))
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
