//! Studio's reversible reveal, download control and product information.
use super::*;
use fp::studio as st;
use github::InstallStage as Stage;

pub fn status(stage: Stage) -> String {
    match stage {
        Stage::Checking => "Checking release".into(),
        Stage::Downloading => "Downloading".into(),
        Stage::Bytes(done, total) => {
            format!("{}% downloaded", done.saturating_mul(100) / total.max(1))
        }
        Stage::Verifying => "Verifying SHA-256".into(),
        Stage::Installing => "Installing".into(),
    }
}

/// Reveal through the selected card, without stretching the text or icons.
pub fn expand(dst: &mut Canvas, src: &Canvas, origin: f32, t: f32) {
    let margin = fp::px(studio::X * (1. - t));
    let top = fp::px(origin * (1. - t));
    let h = fp::px(studio::ROW_H + (H - studio::ROW_H) * t);
    let r = fp::px(st::ROW_RADIUS * (1. - t));
    let width = dst.w as i32 - 2 * margin;
    let start = fp::px((page_top() + 8.) * (1. - t));
    for y in top.max(0)..(top + h).min(dst.h as i32) {
        let dy = (r - (y - top).min(top + h - y - 1)).max(0);
        let cut = r - ((r * r - dy * dy) as f32).sqrt().round() as i32;
        let sy = (start + y - top).min(src.h as i32 - 1) as usize;
        let from = sy * src.w + (margin + cut) as usize;
        let to = y as usize * dst.w + (margin + cut) as usize;
        let len = (width - 2 * cut) as usize;
        dst.px[to..to + len].copy_from_slice(&src.px[from..from + len]);
    }
}

fn shot(cv: &mut Canvas, pic: &github::detail::Shot, x: f32, y: f32) {
    let scale = (280. / pic.w as f32).min(524. / pic.h as f32);
    let (w, h) = ((pic.w as f32 * scale) as i32, (pic.h as f32 * scale) as i32);
    let left = fp::px(x) + (280 - w) / 2;
    let top = fp::px(y) + (524 - h) / 2;
    let clip = cv.clip();
    for dy in (clip.y0 - top).max(0)..h.min(clip.y1 - top) {
        let row = (dy as usize * pic.h / h as usize) * pic.w;
        let off = (top + dy) as usize * cv.w + left as usize;
        for dx in (clip.x0 - left).max(0)..w.min(clip.x1 - left) {
            cv.px[off + dx as usize] = pic.pixels[row + dx as usize * pic.w / w as usize];
        }
    }
}

impl Store {
    pub(super) fn progress(&self, cv: &mut Canvas, e: &Entry, x: f32, y: f32) {
        let t = match self.downloading.get(&e.key) {
            Some(Stage::Bytes(n, d)) => *n as f32 / (*d).max(1) as f32,
            Some(Stage::Verifying | Stage::Installing) => 1.,
            _ => 0.,
        };
        let (cx, cy) = (x * fp::SCALE, y * fp::SCALE);
        cv.circle(cx, cy, 24., 0xffcccccc);
        cv.circle(cx, cy, 20., 0xffe2e2e2);
        let n = if t > 0. { (t * 64.) as i32 } else { 16 };
        let turn = if t > 0. || fp::look().settings.is("reduce", "on") {
            0.
        } else {
            self.fetching
                .get(&e.key)
                .map_or(0., |a| a.elapsed().as_secs_f32() * 5.)
        };
        let pt = |i: i32| {
            let (s, c) = (i as f32 * std::f32::consts::TAU / 64. + turn).sin_cos();
            (cx + 22. * s, cy - 22. * c)
        };
        for i in 0..n {
            let (a, b) = pt(i);
            let (c, d) = pt(i + 1);
            cv.line(a, b, c, d, 4., st::INK);
        }
        cv.round_rect(st::rect(x - 4., y - 4., 8., 8.), 3., st::INK);
    }

    pub(super) fn choices(&self, cv: &mut Canvas, f: &Typography, entry: &Entry) {
        st::page(cv);
        let title = fp::Style {
            size: 28.,
            line: 34.,
            ..fp::t().title
        };
        f.label(cv, title, "Make My Own", 20., 138., st::INK);
        st::words(cv, f, &entry.title, 20., 186., 320., st::TILE_INK);
        for (target, y, name, lines) in [
            (
                Target::Local,
                297.,
                "Private copy",
                [
                    "Edit locally in Violet Agent.",
                    "Nothing is published to GitHub.",
                ],
            ),
            (
                Target::Fork,
                410.,
                "GitHub fork",
                [
                    "Create a public repository on GitHub.",
                    "Review the account and name first.",
                ],
            ),
        ] {
            st::tile(
                cv,
                20.,
                y,
                320.,
                105.,
                if self.pressed == Some(target) {
                    st::CHOSEN
                } else {
                    st::TILE
                },
            );
            f.label(cv, fp::t().title, name, 40., y + 16., st::INK);
            for (i, line) in lines.iter().enumerate() {
                st::words(
                    cv,
                    f,
                    line,
                    40.,
                    y + 46. + i as f32 * 20.,
                    280.,
                    st::TILE_INK,
                );
            }
        }
        f.label_mid(cv, fp::t().title, "Cancel", 20., 340., 563., st::INK);
        fp::home_indicator(cv);
    }
    pub(super) fn product_header(
        &self,
        cv: &mut Canvas,
        f: &Typography,
        e: &Entry,
        mut y: f32,
    ) -> f32 {
        let p = self.page.as_ref().expect("active page");
        let details = p.details.as_ref().and_then(|r| r.as_ref().ok());
        let repo = self.page_repo(e);
        let author = repo
            .as_deref()
            .and_then(|r| r.split('/').next())
            .or(e.maker.as_deref())
            .unwrap_or("VioletOS");
        st::tile(cv, 20., y, 80., 80., st::TILE);
        picture(cv, &e.picture, 0, 34., y + 14., 52., st::INK);
        let title = fp::Style {
            size: 24.,
            line: 30.,
            ..fp::t().title
        };
        parts::clip(cv, f, title, &e.title, 116., y + 12., 224., st::INK);
        st::words(cv, f, author, 116., y + 48., 224., st::TILE_INK);
        y += 100.;
        let info = |cv: &mut Canvas, y: &mut f32, label: &str, value: &str| {
            parts::clip(cv, f, fp::t().title, label, 20., *y, 320., st::INK);
            *y += 29.;
            for line in parts::wrap(f, st::text_style(), value, 320.).iter().take(8) {
                st::words(cv, f, line, 20., *y, 320., st::TILE_INK);
                *y += 21.;
            }
            *y += 20.;
        };
        if let Some(d) = details {
            if !d.screenshots.is_empty() {
                f.label(cv, fp::t().title, "Screenshots", 20., y, st::INK);
                y += 32.;
                for (i, pic) in d.screenshots.iter().enumerate() {
                    let x = if d.screenshots.len() == 1 {102.} else {20. + i as f32 * 164.};
                    st::tile(cv, x, y, 156., 278., st::TILE);
                    shot(cv, pic, x + 8., y + 8.);
                }
                y += 300.;
            }
            let arch = match github::TargetArch::current() {
                github::TargetArch::Aarch64 => "AArch64",
                _ => "ARMv7",
            };
            match &d.release {
                Some(a)=>{
                    let tag=a.tag.as_deref().unwrap_or("Release");
                    let verify=if a.digest.is_some(){"SHA-256 available"}else{"Missing digest · Install blocked"};
                    info(cv,&mut y,"Compatibility",&format!("VioletOS {arch} · {} · {verify}",format_size(a.size)));
                    info(cv,&mut y,&format!("What’s new · {tag}"),if d.notes.trim().is_empty(){"No release notes provided"}else{&d.notes});
                }
                None=>info(cv,&mut y,"Source only","No compatible verified release. Get checks for a Python script at a pinned commit. Native apps need a build in Violet Agent."),
            }
            info(
                cv,
                &mut y,
                "Source",
                &format!("{} · {}", d.repo, &d.commit[..12]),
            );
            info(cv, &mut y, "License", &d.license);
        } else if p.loading {
            info(
                cv,
                &mut y,
                "Checking GitHub",
                "Looking up the source and releases…",
            );
        } else if let Some(Err(error)) = &p.details {
            info(cv, &mut y, "Couldn’t load details", error);
        }
        if let Some(line) = &e.line {
            info(cv, &mut y, "About", line);
        }
        let caps = details
            .and_then(|d| d.manifest.as_deref())
            .map(|m| catalogue::caps_of(&format!("@app\n{m}"), "app").unwrap_or_default())
            .unwrap_or_else(|| e.uses.clone());
        let uses = caps
            .iter()
            .map(|s| catalogue::use_row(s).1)
            .collect::<Vec<_>>()
            .join(" · ");
        info(
            cv,
            &mut y,
            "Permissions",
            if !uses.is_empty() {
                &uses
            } else if e.built_in {
                "No extra permissions declared"
            } else {
                "No permissions listed by the author"
            },
        );
        y
    }
}
