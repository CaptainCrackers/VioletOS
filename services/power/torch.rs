//! Power is the only writer. Neither surface predicts the result of a command.
//! A failed write OR read latches an off request until hardware confirms off.
pub trait Lamp {
    /// Zero is dark. None means we cannot establish the level.
    fn read(&mut self) -> Option<u8>;
    fn drive(&mut self, level: u8);
    fn commit(&mut self, detent: bool);
    fn available(&self) -> bool {
        true
    }
}

#[derive(Default)]
pub struct Torch {
    camera: bool,
    retry: bool,
    deadline: Option<u64>,
}

impl Torch {
    pub fn wake_ms(&self) -> Option<u64> {
        if self.retry {
            Some(40)
        } else {
            self.deadline.map(|_| 250)
        }
    }

    pub fn camera(&mut self, owned: bool) {
        self.camera = owned;
    }

    pub fn update(
        &mut self,
        lamp: &mut impl Lamp,
        now: u64,
        battery: i32,
        warm: bool,
        request: Option<u8>,
        signals: bool,
    ) -> u32 {
        use crate::protocol::*;
        if !lamp.available() {
            return TORCH_ABSENT;
        }
        let blocked = if self.camera {
            TORCH_CAMERA
        } else if warm {
            TORCH_THERMAL
        } else if !(6..=100).contains(&battery) {
            TORCH_BATTERY
        } else {
            TORCH_OFF
        };
        let before = lamp.read();
        let expired = self.deadline.is_some_and(|end| now >= end);
        let forced = self.retry || expired || blocked != TORCH_OFF || before.is_none();
        let prior = if self.deadline.is_some() {
            before.unwrap_or(0)
        } else {
            0
        };
        let want = if forced {
            0
        } else {
            request.filter(|&v| v <= 4).unwrap_or(prior)
        };
        let after = if before == Some(want) {
            before
        } else {
            lamp.drive(want);
            lamp.read()
        };
        if after != Some(want) || before.is_none() {
            lamp.drive(0);
            self.retry = lamp.read() != Some(0);
            self.deadline = None;
            return if self.retry {
                TORCH_UNKNOWN
            } else {
                TORCH_FAULT
            };
        }
        self.retry = false;
        if want != 0 {
            self.deadline.get_or_insert(now + 300_000);
        } else {
            self.deadline = None;
        }
        if signals && request == Some(want) && before != Some(want) {
            lamp.commit(want > 0 && prior > 0);
        }
        if want != 0 {
            TORCH_OFF + u32::from(want)
        } else {
            blocked
        }
    }
}
