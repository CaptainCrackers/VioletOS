//! Removing a tile is distinct from uninstalling its program and saved data.
use violet::{Canvas, Rect};
use violet::faceplate::{self as fp, parts::{self, Tone}, Typography};

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Choice { Hide, Delete, Cancel }
#[derive(Clone, Copy, Debug, PartialEq)]
enum Step { Choose, Confirm, Error }

pub struct Remove {
    pub id: String,
    title: String,
    deletable: bool,
    step: Step,
    error: String,
    pressed: Option<usize>,
    pub under: Canvas,
}

/// Exact installed name only. Packages and built-in apps stay protected.
pub fn can_delete(id: &str, installed: &str, manifests: &str) -> bool {
    if !(1..=23).contains(&id.len()) || !id.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_')
        || crate::edit::protected(id) || crate::edit::image_apps(manifests).contains(id) {
        return false;
    }
    installed.lines().any(|line| {
        let fields: Vec<_> = line.split('\t').collect();
        fields.len() >= 3 && fields[0] == id && fields.get(3) != Some(&"package")
    })
}

impl Remove {
    pub fn open(id: String, title: String, deletable: bool, under: Canvas) -> Self {
        Self { id, title, deletable, under, step: Step::Choose, error: String::new(), pressed: None }
    }
    fn choices(&self) -> Vec<(&'static str, Choice, Tone)> {
        match self.step {
            Step::Choose => {
                let mut rows = vec![("Remove from Home", Choice::Hide, Tone::Key)];
                if self.deletable { rows.insert(0, ("Delete App", Choice::Delete, Tone::Fault)); }
                rows.push(("Cancel", Choice::Cancel, Tone::Key)); rows
            }
            Step::Confirm => vec![("Delete App", Choice::Delete, Tone::Fault), ("Cancel", Choice::Cancel, Tone::Key)],
            Step::Error => vec![("OK", Choice::Cancel, Tone::Key)],
        }
    }
    fn key(&self, i: usize) -> Rect {
        let n = self.choices().len();
        let y = 800.0 - 24.0 - (n - i) as f32 * 60.0;
        // Delete is first on both sheets. The shorter confirmation moves it down one row.
        fp::bounds(12.0, y, 336.0, 56.0)
    }
    pub fn failed(&mut self, error: &str) {
        self.step = Step::Error;
        self.error = error.trim().strip_prefix("error ").unwrap_or(error.trim()).chars().take(200).collect();
        self.pressed = None;
    }
    pub fn touch(&mut self, kind: u16, x: i32, y: i32) -> Option<Choice> {
        use violet::device::*;
        let hit = (0..self.choices().len()).find(|&i| self.key(i).contains(x,y));
        match kind {
            TOUCH_DOWN => self.pressed = hit,
            TOUCH_MOVE => { if self.pressed != hit { self.pressed = None; } },
            TOUCH_UP => {
                let pressed = self.pressed.take();
                if pressed.is_none() || pressed != hit { return None; }
                let choice = self.choices()[hit.unwrap()].1;
                if choice == Choice::Delete && self.step == Step::Choose {
                    self.step = Step::Confirm;
                } else { return Some(choice); }
            }
            _ => {}
        }
        None
    }
    pub fn draw(&self, c: &mut Canvas, f: &Typography) {
        c.reset_clip();
        c.px.copy_from_slice(&self.under.px);
        c.round_rect_alpha(c.bounds(), 0.0, 0xFF000000, 0.35);
        let height = if self.step == Step::Error { 156.0 } else { 118.0 };
        let top = self.key(0).y0 as f32 / fp::SCALE - height - 4.0;
        let bx = fp::b();
        fp::plate(c, fp::bounds(12.0,top,336.0,height), bx.key);
        let heading = match self.step { Step::Choose => format!("Remove {}?",self.title), Step::Confirm => format!("Delete {}?",self.title), Step::Error => "Couldn’t remove app".into() };
        f.label(c, fp::t().title, &f.fit(fp::t().title,&heading,296.0), 32.0,top+17.0,bx.ink_1);
        let message = match self.step {
            Step::Choose if self.deletable => "Remove from Home keeps this app and its data on your phone.",
            Step::Choose => "This app is built into Violet. You can remove its tile from Home.",
            Step::Confirm => "This deletes the app and its saved data from your phone. This cannot be undone.",
            Step::Error => &self.error,
        };
        for (i,line) in parts::wrap(f, fp::t().label,message,296.0).into_iter().take(4).enumerate() {
            f.label(c,fp::t().label,&line,32.0,top+51.0+i as f32*fp::t().label.line,bx.ink_2);
        }
        for (i,(label,_,tone)) in self.choices().iter().enumerate() {
            let r = self.key(i);
            let (fill,ink) = parts::key_tones(*tone,self.pressed==Some(i));
            if let Some(fill) = fill { fp::plate(c,r,fill); }
            f.label_mid(c,fp::t().label,label,12.0,348.0,r.y0 as f32/fp::SCALE+(56.0-fp::t().label.line)/2.0,ink);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn eligibility_requires_exact_nonpackage_install_and_protects_image() {
        let list="test\t12\tTest\npython\t42\tPython\tpackage\nsettings\t4\tSettings\n";
        assert!(can_delete("test",list,"@notes\n"));
        for id in ["tes","test extra","python","settings", "../test"] { assert!(!can_delete(id,list,"")); }
        assert!(!can_delete("test",list,"@test\n"));
    }
    fn tap(r: &mut Remove, i: usize) -> Option<Choice> {
        let area=r.key(i);let (x,y)=((area.x0+area.x1)/2,(area.y0+area.y1)/2);
        r.touch(violet::device::TOUCH_DOWN,x,y);r.touch(violet::device::TOUCH_UP,x,y)
    }
    #[test]
    fn delete_requires_separate_confirmation_and_cancel_is_safe() {
        let mut r=Remove::open("demo".into(),"Demo".into(),true,Canvas::new(1,1));
        assert_eq!(tap(&mut r,0),None);
        assert_eq!(r.step,Step::Confirm);
        assert_eq!(tap(&mut r,1),Some(Choice::Cancel));
        assert_eq!(tap(&mut r,0),Some(Choice::Delete));
    }
    #[test]
    fn double_tap_on_delete_cannot_confirm_and_slide_off_cancels_press() {
        let mut r=Remove::open("demo".into(),"Demo".into(),true,Canvas::new(1,1));
        let initial=r.key(0);let (x,y)=((initial.x0+initial.x1)/2,(initial.y0+initial.y1)/2);
        r.touch(violet::device::TOUCH_DOWN,x,y);
        assert_eq!(r.touch(violet::device::TOUCH_UP,x,y),None);
        r.touch(violet::device::TOUCH_DOWN,x,y);
        assert_eq!(r.touch(violet::device::TOUCH_UP,x,y),None);
        assert_eq!(r.step,Step::Confirm);
        let confirm=r.key(0); assert_eq!(confirm.y0,initial.y1+(4.0*fp::SCALE) as i32);let (x,y)=((confirm.x0+confirm.x1)/2,(confirm.y0+confirm.y1)/2);
        r.touch(violet::device::TOUCH_DOWN,x,y);
        r.touch(violet::device::TOUCH_MOVE,0,0);
        assert_eq!(r.touch(violet::device::TOUCH_UP,x,y),None);
    }
    #[test]
    fn builtin_only_hides_and_failures_offer_no_destructive_action() {
        let mut r=Remove::open("notes".into(),"Notes".into(),false,Canvas::new(1,1));
        assert_eq!(r.choices().len(),2);assert_eq!(tap(&mut r,0),Some(Choice::Hide));
        r.failed("error disk write failed");assert_eq!(r.choices().len(),1);assert_eq!(tap(&mut r,0),Some(Choice::Cancel));
    }
}
