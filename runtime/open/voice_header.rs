//! Voice header state shared by the runtime and host integration tests.
//! Reports acknowledge the last command so an in-flight report cannot undo End or Mute.
use alloc::string::String;

pub const LEVEL_FRESH_NS: u64 = 1_200_000_000;
// Installation and storage work can stall the Agent loop without ending its call.
pub const REPORT_LEASE_NS: u64 = 5_000_000_000;
pub const CONNECT_TIMEOUT_NS: u64 = 15_000_000_000;

#[derive(Default)]
pub struct VoiceUi {
    pub active: bool,
    pub muted: bool,
    pub connecting: bool,
    pub out_level: u8,
    pub in_level: u8,
    pub last_agent_ns: u64,
    pub started_ns: u64,
    pub cmd_seq: u32,
    reported: bool,
    command: Option<String>,
    awaiting_report: bool,
    command_ns: u64,
    expired: bool,
}

impl VoiceUi {
    pub fn command(&mut self, token: &str, verb: &str, now: u64) -> bool {
        if !matches!(verb, "talk" | "barge" | "mute" | "end") { return false; }
        let starting = !self.active && verb != "end";
        if starting { self.started_ns = now; }
        self.active = verb != "end";
        self.muted = matches!(verb, "mute" | "end");
        self.connecting = self.active && (starting || self.connecting);
        if starting || !self.active { self.out_level = 0; }
        self.in_level = 0;
        self.expired = false;
        self.command = Some(String::from(token));
        self.awaiting_report = true;
        self.command_ns = now;
        true
    }

    pub fn report(&mut self, active: bool, muted: bool, out: u8, input: u8,
                  token: Option<&str>, connecting: bool, now: u64) -> bool {
        if self.expired && active { return false; }
        if let Some(expected) = self.command.as_deref() {
            match token {
                Some(token) if token != expected => return false,
                // Older Agent binaries have no acknowledgement. While a command is
                // outstanding they may confirm it, but cannot reverse its state.
                None if self.awaiting_report && (active != self.active || (active && muted != self.muted)) => return false,
                _ => {}
            }
        }
        if active && !self.active { self.started_ns = now; }
        self.active = active;
        self.muted = muted;
        self.connecting = active && connecting;
        self.out_level = if active && !connecting { out } else { 0 };
        self.in_level = if active && !muted && !connecting { input } else { 0 };
        self.last_agent_ns = now;
        self.reported = true;
        self.awaiting_report = false;
        self.expired = false;
        true
    }

    /// Demo animation is confined to a host with no paired or real reporting Agent.
    pub fn demo(&self, host_demo: bool) -> bool { host_demo && !self.reported }

    /// A live call may remain quiet during a brief Agent stall. Old levels never animate.
    pub fn levels(&self, now: u64) -> (u8, u8) {
        if !self.active || self.connecting || now.saturating_sub(self.last_agent_ns) >= LEVEL_FRESH_NS {
            (0, 0)
        } else {
            (self.out_level, if self.muted { 0 } else { self.in_level })
        }
    }

    pub fn expire(&mut self, now: u64, host_demo: bool) {
        if !self.active || self.demo(host_demo) { return; }
        let waiting = self.awaiting_report;
        let since = if waiting { self.command_ns } else { self.last_agent_ns };
        let lease = if waiting && self.connecting { CONNECT_TIMEOUT_NS } else { REPORT_LEASE_NS };
        if now.saturating_sub(since) >= lease {
            self.expired = true;
            self.active = false;
            self.muted = true;
            self.connecting = false;
            self.out_level = 0;
            self.in_level = 0;
        }
    }
}

/// SCREEN_SYNC tail[7], leaving the existing bottom three layout bits intact.
pub fn options(layout: u8, style: &str, reduce: bool, connecting: bool) -> u8 {
    let style = match style.trim() {
        "bars" => 1, "wave" => 2, "gauge" => 3, "lamp" => 4, "glow" => 5, _ => 0,
    };
    layout & 7 | style << 3 | (reduce as u8) << 6 | (connecting as u8) << 7
}
