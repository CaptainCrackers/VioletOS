//! Bake the system edit menu's fixed ink masks from the same Studio drawings
//! and type as apps. From the root, run cargo run --manifest-path apps/Cargo.toml
//! -p violet --example edit_art -- runtime/open/edit-art.bin
use violet::{
    faceplate::{self as fp, studio, Typography},
    Canvas,
};

fn main() {
    let fonts = Typography::load();
    let style = fp::look::STUDIO_TYPE.body;
    let mut bytes = Vec::new();
    let mut runs = Vec::new();
    for (name, label) in [
        ("expand", "Select All"),
        ("copy", "Copy"),
        ("copy", "Copy All"),
        ("cut", "Cut"),
        ("paste", "Paste"),
        ("undo", "Undo"),
        ("more", "More"),
    ] {
        let mut cv = Canvas::new(144, 84);
        let ops: &[(char, &[f32])] = match name {
            "cut" => &[
                ('c', &[6., 6., 3.]),
                ('c', &[6., 18., 3.]),
                ('l', &[8., 8., 20., 20.]),
                ('l', &[8., 16., 20., 4.]),
            ],
            "paste" => &[
                ('r', &[5., 4.5, 14., 16., 2.5]),
                ('r', &[9., 2.5, 6., 4., 1.5]),
                ('l', &[9., 11., 15., 11.]),
                ('l', &[9., 15., 13., 15.]),
            ],
            _ => fp::art::line(name),
        };
        fp::drawing(&mut cv, ops, 25., 0., 22., 1.6, studio::GROUND);
        let width = fonts.width(style, label);
        assert!(width <= 71.);
        fonts.label(&mut cv, style, label, (36. - width / 2.).round(), 22., studio::GROUND);
        // One offset per scanline, followed by lossless (length, ink) runs.
        for row in cv.px.chunks_exact(144) {
            bytes.extend_from_slice(&u16::try_from(runs.len()).unwrap().to_le_bytes());
            let mut start = 0;
            while start < row.len() {
                let ink = row[start] as u8;
                let n = row[start..].iter().take_while(|c| **c as u8 == ink).count();
                runs.extend_from_slice(&[n as u8, ink]);
                start += n;
            }
        }
    }
    bytes.extend(runs);
    std::fs::write(std::env::args().nth(1).unwrap(), bytes).unwrap();
}
