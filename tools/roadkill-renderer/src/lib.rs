use std::str::FromStr;

use std::{collections::HashMap,ffi::{CStr,CString},os::raw::c_char,sync::{Mutex,OnceLock,Arc}};
use tiny_skia::*;
use serde_json::{Value as V,json};
#[derive(Clone)]struct State{tr:Transform,fill:V,stroke:V,width:f32,alpha:f32,mask:Option<Arc<Mask>>}
impl Default for State{fn default()->Self{Self{tr:Transform::identity(),fill:json!("#000000"),stroke:json!("#000000"),width:1.,alpha:1.,mask:None}}}
struct Surface{pix:Pixmap,state:State,stack:Vec<State>}
struct Renderer{surfaces:HashMap<u64,Surface>,paths:HashMap<String,Arc<Path>>,handles:HashMap<u64,Arc<Path>>,images:u64,translations:u64,batch_ms:f64}
static R:OnceLock<Mutex<Renderer>>=OnceLock::new();
fn nums(a:&[V],i:usize)->f32{a.get(i).and_then(V::as_f64).unwrap_or(0.) as f32}
fn path(s:&str)->Option<Path>{let mut b=PathBuilder::new();for seg in svgtypes::SimplifyingPathParser::from(s).flatten(){use svgtypes::SimplePathSegment::*;match seg{MoveTo{x,y}=>b.move_to(x as _,y as _),LineTo{x,y}=>b.line_to(x as _,y as _),CurveTo{x1,y1,x2,y2,x,y}=>b.cubic_to(x1 as _,y1 as _,x2 as _,y2 as _,x as _,y as _),Quadratic{x1,y1,x,y}=>b.quad_to(x1 as _,y1 as _,x as _,y as _),ClosePath=>b.close()}}b.finish()}
fn color(v:&V,alpha:f32)->Color{let text=v.as_str().unwrap_or("#000000");let c=svgtypes::Color::from_str(text).unwrap_or(svgtypes::Color::black());Color::from_rgba8(c.red,c.green,c.blue,((c.alpha as f32)*alpha.clamp(0.,1.)) as u8)}
fn paint(v:&V,alpha:f32)->Paint<'static>{let mut p=Paint::default();p.anti_alias=true;if let Some(o)=v.as_object(){if let Some(stops)=o.get("stops").and_then(V::as_array){let a=o["args"].as_array().cloned().unwrap_or_default();let stops=stops.iter().filter_map(|v|Some(GradientStop::new(v[0].as_f64()? as f32,color(&v[1],alpha)))).collect();if let Some(shader)=LinearGradient::new(Point::from_xy(nums(&a,0),nums(&a,1)),Point::from_xy(nums(&a,2),nums(&a,3)),stops,SpreadMode::Pad,Transform::identity()){p.shader=shader;return p}}}p.set_color(color(v,alpha));p}
fn flatten(s:&str)->Vec<(f64,f64)>{let mut points=Vec::new();let mut last=(0.,0.);let mut start=last;for seg in svgtypes::SimplifyingPathParser::from(s).flatten(){use svgtypes::SimplePathSegment::*;match seg{MoveTo{x,y}=>{last=(x,y);start=last;points.push(last)},LineTo{x,y}=>{last=(x,y);points.push(last)},CurveTo{x1,y1,x2,y2,x,y}=>{let (a,b)=last;for i in 1..=40{let t=i as f64/40.;let u=1.-t;points.push((u*u*u*a+3.*u*u*t*x1+3.*u*t*t*x2+t*t*t*x,u*u*u*b+3.*u*u*t*y1+3.*u*t*t*y2+t*t*t*y))}last=(x,y)},Quadratic{x1,y1,x,y}=>{let(a,b)=last;for i in 1..=30{let t=i as f64/30.;let u=1.-t;points.push((u*u*a+2.*u*t*x1+t*t*x,u*u*b+2.*u*t*y1+t*t*y))}last=(x,y)},ClosePath=>{points.push(start);last=start}}}points}
fn command(v:V)->V{
if v["op"]=="batch" {let batch_start=std::time::Instant::now();
 let mut r=R.get_or_init(||Mutex::new(Renderer{surfaces:HashMap::new(),paths:HashMap::new(),handles:HashMap::new(),images:0,translations:0,batch_ms:0.})).lock().unwrap();
 if let Some(commands)=v["commands"].as_array(){for op in commands{apply(op,&mut r);}}
r.batch_ms+=batch_start.elapsed().as_secs_f64()*1000.;
 return V::Null
}

let op=v["op"].as_str().unwrap_or("");
if op=="storageGet"||op=="storageSet" {
 let filename="/data/roadkill-storage.json";
 let mut data:V=std::fs::read_to_string(filename).ok().and_then(|s|serde_json::from_str(&s).ok()).unwrap_or(json!({}));
 let key=v["key"].as_str().unwrap_or("");
 if op=="storageGet"{return data[key].clone()}
 data[key]=v["value"].clone();let _=std::fs::write(filename,data.to_string());return V::Null;
}let empty=vec![];let a=v["args"].as_array().unwrap_or(&empty);
if op=="measure"{let pts=flatten(v["path"].as_str().unwrap_or(""));let target=v["at"].as_f64();let mut len=0.;let mut pos=pts.first().copied().unwrap_or((0.,0.));for pair in pts.windows(2){let(a,b)=(pair[0],pair[1]);let d=((b.0-a.0).powi(2)+(b.1-a.1).powi(2)).sqrt();if let Some(t)=target{if t>=len&&t<=len+d&&d>0.{let f=(t-len)/d;pos=(a.0+(b.0-a.0)*f,a.1+(b.1-a.1)*f)}}len+=d;}return json!({"length":len,"x":pos.0,"y":pos.1})}
let mut r=R.get_or_init(||Mutex::new(Renderer{surfaces:HashMap::new(),paths:HashMap::new(),handles:HashMap::new(),images:0,translations:0,batch_ms:0.})).lock().unwrap();
return apply(&v,&mut r);
}
fn apply(v:&V,r:&mut Renderer)->V{
let op=v["op"].as_str().unwrap_or("");
let empty=vec![];let a=v["args"].as_array().unwrap_or(&empty);

if op=="resetPaths"{r.handles.clear();return V::Null}
if op=="pathDef"{if let Some(p)=path(v["path"].as_str().unwrap_or("")){r.handles.insert(v["pid"].as_u64().unwrap_or(0),Arc::new(p));}return V::Null}
let id=v["id"].as_u64().unwrap_or(0);if !r.surfaces.contains_key(&id){let w=v["w"].as_u64().unwrap_or(720).clamp(1,2048);let h=v["h"].as_u64().unwrap_or(1600).clamp(1,2048);r.surfaces.insert(id,Surface{pix:Pixmap::new(w as _,h as _).unwrap(),state:State::default(),stack:vec![]});}
if op=="image"{
r.images+=1;
let src=v["src"].as_u64().unwrap_or(0);
if src!=id {
 let mut dst=r.surfaces.remove(&id).unwrap();
 if let Some(source)=r.surfaces.get(&src){
 let p=&source.pix;
 let mut tr=dst.state.tr.pre_translate(nums(&a,0),nums(&a,1));
 if a.len()>=4{tr=tr.pre_scale(nums(&a,2)/p.width() as f32,nums(&a,3)/p.height() as f32)}
 if tr.sx==1.&&tr.sy==1.&&tr.kx==0.&&tr.ky==0.{r.translations+=1;}
 dst.pix.draw_pixmap(0,0,p.as_ref(),&PixmapPaint{opacity:dst.state.alpha,..Default::default()},tr,dst.state.mask.as_deref());
 }r.surfaces.insert(id,dst);
}else{
 let s=r.surfaces.get_mut(&id).unwrap();let p=s.pix.clone();
 let tr=s.state.tr.pre_translate(nums(&a,0),nums(&a,1));
 s.pix.draw_pixmap(0,0,p.as_ref(),&PixmapPaint{opacity:s.state.alpha,..Default::default()},tr,s.state.mask.as_deref());
}return V::Null}
let parsed=if matches!(op,"fill"|"stroke"|"clip"){
 if let Some(pid)=v["pid"].as_u64(){r.handles.get(&pid).cloned()}else{
 let text=v["path"].as_str().unwrap_or("");
 if !r.paths.contains_key(text){if let Some(p)=path(text){r.paths.insert(text.to_owned(),Arc::new(p));}}
 r.paths.get(text).cloned()
 }
}else{None};

let s=r.surfaces.get_mut(&id).unwrap();
match op{
"set"=>{match v["key"].as_str().unwrap_or(""){"fillStyle"=>s.state.fill=v["value"].clone(),"strokeStyle"=>s.state.stroke=v["value"].clone(),"lineWidth"=>s.state.width=v["value"].as_f64().unwrap_or(1.) as f32,"globalAlpha"=>s.state.alpha=v["value"].as_f64().unwrap_or(1.) as f32,_=>{}}},
"save"=>s.stack.push(s.state.clone()),"restore"=>if let Some(st)=s.stack.pop(){s.state=st},
"translate"=>s.state.tr=s.state.tr.pre_translate(nums(&a,0),nums(&a,1)),
"scale"=>s.state.tr=s.state.tr.pre_scale(nums(&a,0),nums(&a,1)),
"rotate"=>s.state.tr=s.state.tr.pre_rotate(nums(&a,0).to_degrees()),
"transform"|"setTransform"=>{let t=Transform::from_row(nums(&a,0),nums(&a,1),nums(&a,2),nums(&a,3),nums(&a,4),nums(&a,5));s.state.tr=if op=="transform"{s.state.tr.pre_concat(t)}else{t}},
"fillRect"|"clearRect"=>{if let Some(rect)=Rect::from_xywh(nums(&a,0),nums(&a,1),nums(&a,2),nums(&a,3)){let mut p=paint(&s.state.fill,s.state.alpha);if op=="clearRect"{p.blend_mode=BlendMode::Clear;}s.pix.fill_rect(rect,&p,s.state.tr,s.state.mask.as_deref());}},
"fill"|"stroke"|"clip"=>{if let Some(p)=parsed{if op=="stroke"{let st=Stroke{width:s.state.width,line_cap:LineCap::Round,line_join:LineJoin::Round,..Default::default()};s.pix.stroke_path(&p,&paint(&s.state.stroke,s.state.alpha),&st,s.state.tr,s.state.mask.as_deref());}else if op=="clip"{let mut mask=Mask::new(s.pix.width(),s.pix.height()).unwrap();mask.fill_path(&p,FillRule::Winding,true,s.state.tr);s.state.mask=Some(Arc::new(mask));}else{s.pix.fill_path(&p,&paint(&s.state.fill,s.state.alpha),FillRule::Winding,s.state.tr,s.state.mask.as_deref());}}},
_=>{}
};V::Null}
#[no_mangle]pub extern "C" fn render_json(p:*const c_char)->*mut c_char{let s=unsafe{CStr::from_ptr(p)}.to_string_lossy();let response=serde_json::from_str(&s).map(command).unwrap_or(V::Null);CString::new(response.to_string()).unwrap().into_raw()}
#[no_mangle]pub extern "C" fn render_free(p:*mut c_char){if !p.is_null(){unsafe{drop(CString::from_raw(p));}}}

extern "C"{fn engine_frames()->i32;fn engine_run()->i32;fn engine_tick(events:*const c_char,time:f64)->i32;}

fn main(){
use std::{fs::OpenOptions,io::{Read,Write},os::fd::AsRawFd,time::{Instant,Duration}};
let mut screen=match OpenOptions::new().read(true).write(true).open("/dev/violet/screen"){Ok(s)=>s,Err(e)=>{eprintln!("screen: {e}");return}};
let mut info=[0u32;6];
if unsafe{libc::ioctl(screen.as_raw_fd(),0x5601,info.as_mut_ptr())}!=0{eprintln!("screen info failed");return}
let map=unsafe{libc::mmap(std::ptr::null_mut(),info[5] as usize,3,1,screen.as_raw_fd(),0)};
if map==libc::MAP_FAILED{return}
let(mut w,mut h)=(720usize,1600usize);
if info[0]>0&&info[1]>0{w=info[0] as usize;h=info[1] as usize;}
let(tx,rx)=std::sync::mpsc::channel();
std::thread::spawn(move||{if let Ok(mut f)=std::fs::File::open("/dev/violet/events"){loop{let mut b=[0u8;24];if f.read_exact(&mut b).is_err(){break}if tx.send(b).is_err(){break}}}});
if unsafe{engine_run()}!=0{return}
let start=Instant::now();let mut paused=false;
let mut window=Instant::now();let mut render_times=Vec::<f64>::new();let mut present_times=Vec::<f64>::new();let mut event_count=0usize;let mut before_draws=unsafe{engine_frames()};

loop{
 let frame=Instant::now();let mut events=vec![];
 for b in rx.try_iter(){let kind=u16::from_le_bytes([b[8],b[9]]);let val=i32::from_le_bytes(b[20..24].try_into().unwrap());if kind==7&&val==3{return}if kind==7&&(val==1||val==2){paused=val==2}
 events.push(json!({"kind":kind,"x":i32::from_le_bytes(b[12..16].try_into().unwrap()),"y":i32::from_le_bytes(b[16..20].try_into().unwrap()),"value":val}));}
 if !paused{
 event_count+=events.len();
 let draw_start=Instant::now();
 let e=CString::new(serde_json::to_string(&events).unwrap()).unwrap();
 if unsafe{engine_tick(e.as_ptr(),start.elapsed().as_secs_f64()*1000.)}!=0{break}
 render_times.push(draw_start.elapsed().as_secs_f64()*1000.);
 let present_start=Instant::now();
 let r=R.get().unwrap().lock().unwrap();
 if let Some(s)=r.surfaces.get(&1){let p=s.pix.data();let dst=unsafe{std::slice::from_raw_parts_mut(map as *mut u8,w*h*4)};if s.pix.width() as usize==w&&s.pix.height() as usize==h{for(src,dst)in p.chunks_exact(4).zip(dst.chunks_exact_mut(4)){dst.copy_from_slice(&[src[2],src[1],src[0],src[3]]);}}}
 drop(r);
 let words=[0u32,0,w as u32,h as u32,0,0];let bytes:Vec<u8>=words.iter().flat_map(|w|w.to_le_bytes()).collect();let _=screen.write_all(&bytes);
 present_times.push(present_start.elapsed().as_secs_f64()*1000.);
 if window.elapsed().as_secs_f64()>=5.{
 let r=R.get().unwrap().lock().unwrap();eprintln!("ROADKILL BACKEND images={} translations={} batch_ms={:.2} cache={} surfaces={} pixels={}",r.images,r.translations,r.batch_ms,r.handles.len(),r.surfaces.len(),r.surfaces.values().map(|s|s.pix.width() as u64*s.pix.height() as u64).sum::<u64>());drop(r);
 let seconds=window.elapsed().as_secs_f64();let draws=unsafe{engine_frames()};let n=render_times.len();render_times.sort_by(f64::total_cmp);
 eprintln!("ROADKILL PERF seconds={:.2} ticks={} actual_draws={} actual_fps={:.2} render_mean_ms={:.2} render_p95_ms={:.2} render_max_ms={:.2} present_mean_ms={:.2} events={}",seconds,n,draws-before_draws,(draws-before_draws) as f64/seconds,render_times.iter().sum::<f64>()/n as f64,render_times[n*95/100],render_times[n-1],present_times.iter().sum::<f64>()/n as f64,event_count);
 render_times.clear();present_times.clear();event_count=0;window=Instant::now();before_draws=draws;
 }

 }
 let elapsed=frame.elapsed();if elapsed<Duration::from_micros(16667){std::thread::sleep(Duration::from_micros(16667)-elapsed)}
}
}

#[export_name="main"] pub extern "C" fn roadkill_c_entry()->i32 {main();0}
