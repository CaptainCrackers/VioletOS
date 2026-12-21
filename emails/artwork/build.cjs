const sharp=require('sharp'),ink=require('./ink.cjs')
const root=__dirname+'/../designs/assets/'
async function print(){
for(let [key,svg] of Object.entries({welcome:ink.title,download:ink.cta,mission:ink.mission,receipt:ink.receipt})){
 await sharp(Buffer.from(svg),{density:216}).png({palette:true,colours:128}).toFile(root+'ink-'+key+'.png')
}
const paths=require('./frame.json')
const frame=ink.wrap(900,605,paths.map((d,i)=>`<path d="${d}" opacity="${i?.68:1}" stroke-width="${i?1.5:2.4}"/>`).join(''))
for (const name of ['mac-west-dusk','mac-what-should-we-make','mac-building-camera','mac-pair-phone','mac-your-apps']) {
const pic=await sharp(root+name+'.jpg').resize(1760,1170,{fit:'fill'}).png().toBuffer()
const mask=Buffer.from('<svg width="1760" height="1170"><rect width="1760" height="1170" rx="34" fill="#fff"/></svg>')
const cut=await sharp(pic).composite([{input:mask,blend:'dest-in'}]).png().toBuffer()
const framed=await sharp({create:{width:1800,height:1210,channels:4,background:'#00000000'}}).composite([{input:cut,top:20,left:20},{input:Buffer.from(frame),density:144}]).png().toBuffer()
await sharp(framed).resize(1200).png({palette:true,colours:256,dither:.35}).toFile(root+(name==='mac-west-dusk'?'ink-mac':'ink-'+name)+'.png')
}
await require('./series.cjs').build(root,sharp)
await sharp(root+'paper-portrait.jpg').resize(840).linear([.36,.36,.36],[33,39,40]).jpeg({quality:85}).toFile(root+'ink-paper.jpg')
}
print()
