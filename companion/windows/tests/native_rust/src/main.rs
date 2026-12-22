use violet::{device, Screen};

fn main() {
    let mut screen = Screen::open().expect("display");
    let mut canvas = screen.canvas();
    canvas.fill(canvas.bounds(), 0xff1f4b6d);
    screen.show_all(&canvas);
    for event in violet::events().expect("touch") {
        if event.kind == device::TOUCH_DOWN {
            canvas.fill(canvas.bounds(), 0xff0f8050);
            screen.show_all(&canvas);
        }
    }
}
