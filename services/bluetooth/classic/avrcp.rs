//! AVCTP single packets, AVRCP pass-through target and absolute volume controller.
//! Notification transactions live until CHANGED, unlike a one-shot SetAbsoluteVolume.
use alloc::vec::Vec;

const SET_VOLUME: u8 = 0x50;
const NOTIFY: u8 = 0x31;
const VOLUME_CHANGED: u8 = 0x0d;

#[derive(Default)]
pub struct Remote {
    label: u8,
    subscription: Option<u8>,
    setting: Option<(u8, u8)>,
    pressed: Option<u8>,
    pub out: Vec<Vec<u8>>,
    pub absolute: bool,
}

impl Remote {
    fn command(&mut self, ctype: u8, pdu: u8, data: &[u8]) -> u8 {
        loop {
            self.label = (self.label + 1) & 15;
            if self.subscription != Some(self.label) && self.setting.map(|p| p.0) != Some(self.label) {
                break;
            }
        }
        let mut p = Vec::from([self.label << 4, 0x11, 0x0e, ctype, 0x48, 0, 0, 0x19, 0x58, pdu, 0, 0, data.len() as u8]);
        p.extend_from_slice(data);
        self.out.push(p);
        self.label
    }

    pub fn subscribe(&mut self) {
        self.subscription = Some(self.command(3, NOTIFY, &[VOLUME_CHANGED, 0, 0, 0, 0]));
    }

    pub fn set(&mut self, level: u8) {
        let level = level.min(127);
        let label = self.command(0, SET_VOLUME, &[level]);
        self.setting = Some((label, level));
    }

    pub fn receive(&mut self, p: &[u8], keys: &mut Vec<u8>, volume: &mut Option<u8>) {
        if p.len() < 6 || p[0] & 0x0d != 0 || p[1..3] != [0x11, 0x0e] {
            return;
        }
        let label = p[0] >> 4;
        if p[0] & 2 == 0 {
            // Echo the operation, including releases. Only one action per press.
            let mut answer = p.to_vec();
            answer[0] |= 2;
            answer[3] = 8; // NOT IMPLEMENTED
            if p[3..6] == [0, 0x48, 0x7c] && p.len() == 8 && p[7] == 0 {
                let op = p[6] & 0x7f;
                if matches!(op, 0x41 | 0x42 | 0x44 | 0x46 | 0x4b | 0x4c) {
                    answer[3] = 9;
                    if p[6] & 128 == 0 {
                        if self.pressed != Some(op) && keys.len() < 16 {
                            keys.push(op);
                        }
                        self.pressed = Some(op);
                    } else if self.pressed == Some(op) {
                        self.pressed = None;
                    }
                }
            }
            self.out.push(answer);
            return;
        }
        if p.len() < 13
            || p[4..9] != [0x48, 0, 0, 0x19, 0x58]
            || p[10] != 0
            || p.len() != 13 + u16::from_be_bytes([p[11], p[12]]) as usize
        {
            return;
        }
        match (p[9], p[3], &p[13..]) {
            (NOTIFY, response @ (0x0f | 0x0d), [VOLUME_CHANGED, level]) if self.subscription == Some(label) && *level <= 127 => {
                if response == 0x0d {
                    *volume = Some(*level);
                    self.subscribe();
                }
            }
            (SET_VOLUME, 9, [level]) if self.setting.map(|v| v.0) == Some(label) && *level <= 127 => {
                self.absolute = true;
                if self.setting.take().map(|v| v.1) != Some(*level) {
                    *volume = Some(*level);
                }
            }
            (SET_VOLUME, 8 | 10, _) if self.setting.map(|v| v.0) == Some(label) => {
                self.absolute = false;
                self.setting = None;
            }
            _ => {}
        }
    }
}
