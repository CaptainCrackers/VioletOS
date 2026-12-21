const alphabet=require('./glyphs.json')
// Additional characters for the first-week lessons and their actions.
Object.assign(alphabet,{
 'J':'M4 -8Q13 -9 20 -8M16 -8Q17 3 15 11Q14 19 6 17Q1 16 1 11',
 '?':'M2 -3C3 -12 21 -11 17 -2C16 2 9 3 9 9M9 16L9 17',
 '→':'M1 6Q13 5 25 5M17 -3L26 5L17 14'
})
const width=c=>({'→':28,I:18,m:27,w:26,M:29,l:9,i:9,t:16,f:16,' ':11,'’':7,'!':10,'.':6,',':8})[c]||(/[A-Z]/.test(c)?25:20)
const length=s=>[...s].reduce((n,c)=>n+width(c),0)
const wrap=(w,h,body)=>`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${w} ${h}" width="${w}" height="${h}" fill="none" stroke="#fffdf4" stroke-linecap="round" stroke-linejoin="round">${body}</svg>`
function writing(text,x,y,size,weight=2.25,angle=0,bold='',variation=1){
 const k=size/26
 let at=-length(text)/2
 return `<g transform="translate(${x} ${y}) rotate(${angle}) scale(${k})">`+[...text].map((c,i)=>{
  const start=at;at+=width(c);if(c===' ')return ''
  if(!alphabet[c])throw Error('no '+c)
  const th=bold&&i>=text.indexOf(bold)&&i<text.indexOf(bold)+bold.length
  const amp=1+.09*variation*Math.cos(i*4.71)
  return `<path transform="translate(${start},${17*(1-amp)}) skewX(-8) scale(1 ${amp})" stroke-width="${th?weight*1.53:weight}" d="${alphabet[c]}"/>`
 }).join('')+'</g>'
}
const arrow=`<path stroke-width="2.2" d="M13 1Q14 10 12 20M5 13L12 21L21 12M2 21L3 27Q14 25 24 26L24 20"/>`
const box=(w,h)=>`<g transform="rotate(-1 ${w/2} ${h/2})"><path stroke-width="2" d="M18 6Q${w*.38} 4 ${w-17} 5Q${w-8} 4 ${w-9} 14L${w-8} ${h-16}Q${w-7} ${h-9} ${w-16} ${h-10}L17 ${h-8}Q5 ${h-7} 6 ${h-16}L5 15Q4 6 18 6Z"/><path fill="#fffdf4" d="M${w-10} 8Q${w-4} 9 ${w-5} 16L${w-4} ${h-11}Q${w-4} ${h-5} ${w-12} ${h-5}L19 ${h-4}Q10 ${h-3} 9 ${h-8}L${w-10} ${h-10}Z"/></g>`
const title=wrap(462,138,writing('Try Violet while',231,31,38,1.97,-1,'Violet')+writing('your phone ships.',231,88,38,1.97,-.65,'phone')+'<path d="M151 129Q214 123 295 125L266 128" stroke-width="2.2"/>')
const cta=wrap(344,66,box(344,66)+writing('Download Violet for Mac',153,29,17.3,2.5,-1)+`<g transform="translate(297 19) scale(.88)">${arrow}</g>`)
const mission=wrap(248,55,writing('Your first mission',123,25,19.8,2.1,-.9,'first'))
const receipt=wrap(118,48,writing('Receipt',60,21,21,2.3,-1))
module.exports={wrap,title,mission,cta,receipt,writing,box,length}
