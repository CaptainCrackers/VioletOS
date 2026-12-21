extern crate alloc;
#[path = "../sbc.rs"]
mod sbc;
use sbc::*;
fn snr(a:&[f32], b:&[f32]) -> (f64, usize, f64) {
    // best delay and gain
    let mut best=(f64::MIN,0,0.0);
    for d in 0..400 { 
        let n=a.len().min(b.len().saturating_sub(d)) ; if n<2000 {break}
        let (mut ab, mut bb)=(0f64,0f64);
        for i in 1000..n { ab+=a[i] as f64*b[i+d] as f64; bb+=(b[i+d] as f64).powi(2);}
        let g=ab/bb; let (mut s, mut e)=(0f64,0f64);
        for i in 1000..n { s+=(a[i] as f64).powi(2); e+=(a[i] as f64-g*b[i+d] as f64).powi(2);}
        let r=10.0*(s/e).log10(); if r>best.0 {best=(r,d,g)}
    }
    best
}
// A fitted delay can shift a periodic tone by half a cycle, masking
// polarity errors. Check both channels at the eight-band filter delay.
fn check_channel(input: &[f32], decoded: &[f32]) {
    let mut power = 0.;
    let mut cross = 0.;
    let mut received = 0.;
    for (&a, &b) in input.iter().zip(decoded.iter().skip(73)).skip(1000) {
        let (a, b) = (a as f64, b as f64);
        power += a * a;
        cross += a * b;
        received += b * b;
    }
    let correlation = cross / (power * received).sqrt();
    assert!(correlation > 0.98, "independent channel correlation {correlation}");
}

fn main(){
    let args: Vec<String> = std::env::args().collect();
    let cfg=Config{rate:44100,blocks:16,mode:if args.len() > 2 { Mode::Joint } else {Mode::Stereo},snr:false,subbands:8,bitpool:53};
    let mut e=Encoder::new(cfg);
    let n=e.samples(); let frames=200;
    let mut pcm=vec![0i16; n*frames*2];
    for i in 0..n*frames { let t=i as f64/44100.0; pcm[2*i]=(12000.0*(2.0*std::f64::consts::PI*1000.0*t).sin()) as i16; pcm[2*i+1]=(8000.0*(2.0*std::f64::consts::PI*440.0*t).sin()) as i16; }
    let mut out=Vec::new();
    for f in 0..frames { out.extend(e.frame(&pcm[f*n*2..(f+1)*n*2])); }
    std::fs::write(&args[1], &out).unwrap();
    // own decode
    let mut d=Decoder::new(8); let mut dec=Vec::new(); let mut at=0;
    while at<out.len() { let f=parse(&out[at..]).expect("parse"); dec.extend(d.decode(&f)); at+=f.len; }
    let l: Vec<f32>=pcm.iter().step_by(2).map(|&v| v as f32).collect();
    let dl: Vec<f32>=dec.iter().step_by(2).copied().collect();
    println!("frame {} bytes; own round trip left: {:?}", cfg.frame_len(), snr(&l,&dl));
    if let Ok(w)=std::fs::read(format!("{}.raw",&args[1])) {
        let ff: Vec<f32>=w.chunks(4).map(|c| i16::from_le_bytes([c[0],c[1]]) as f32).collect();
        check_channel(&l, &ff);
        println!("ffmpeg decode left: {:?}", snr(&l,&ff));
        let r: Vec<f32>=pcm.iter().skip(1).step_by(2).map(|&v| v as f32).collect();
        let ffr: Vec<f32>=w.chunks(4).map(|c| i16::from_le_bytes([c[2],c[3]]) as f32).collect();
        check_channel(&r, &ffr);
        println!("ffmpeg decode right: {:?}", snr(&r,&ffr));
    }
}
