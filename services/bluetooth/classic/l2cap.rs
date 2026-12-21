//! L2CAP on a BR/EDR link (Core v5.4 Vol 3 Part A): the signalling
//! channel (CID 1) that opens and configures the dynamic channels AVDTP and
//! RFCOMM run on, in basic mode. Pure: C-frames in, C-frames and events out.
use alloc::vec::Vec;

pub const SIGNALLING: u16 = 0x0001;
pub const PSM_RFCOMM: u16 = 0x0003;
pub const PSM_AVCTP: u16 = 0x0017;
pub const PSM_AVDTP: u16 = 0x0019;

const COMMAND_REJECT: u8 = 0x01;
const CONNECTION_REQUEST: u8 = 0x02;
const CONNECTION_RESPONSE: u8 = 0x03;
const CONFIGURE_REQUEST: u8 = 0x04;
const CONFIGURE_RESPONSE: u8 = 0x05;
const DISCONNECTION_REQUEST: u8 = 0x06;
const DISCONNECTION_RESPONSE: u8 = 0x07;
const INFORMATION_REQUEST: u8 = 0x0a;
const INFORMATION_RESPONSE: u8 = 0x0b;

/// The MTU this side takes on its channels.
pub const MTU: u16 = 1017;
const CHANNELS: usize = 8;
const MAX_COMMANDS: usize = 16;

fn le16(b: &[u8], at: usize) -> u16 {
    b.get(at..at + 2).map_or(0, |s| u16::from_le_bytes([s[0], s[1]]))
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Event {
    /// Channel `local` (to the peer's `remote`) for `psm` is open both ways.
    Open { local: u16, remote: u16, psm: u16, mtu: u16 },
    Closed { local: u16 },
    /// A connection the peer asked for and this side refused.
    Refused { psm: u16 },
}

#[derive(Debug)]
struct Chan {
    psm: u16,
    local: u16,
    remote: u16,
    peer_mtu: u16,
    /// Match responses by both the identifier and the channel. Zero
    /// means no outstanding request. A pending reply keeps the same id.
    request: u8,
    closing: bool,
    /// Peer MTU staged during a continued configuration transaction.
    staged: Option<u16>,
    /// Our configuration accepted; theirs accepted.
    ours: bool,
    theirs: bool,
    open: bool,
}

pub struct Signalling {
    chans: Vec<Chan>,
    next: u16,
    ident: u8,
    /// PSMs this side accepts connections on.
    pub accepts: Vec<u16>,
    /// Signalling C-frames for the peer (the payload of CID 1).
    pub out: Vec<Vec<u8>>,
}

fn frame(code: u8, ident: u8, data: &[u8]) -> Vec<u8> {
    let mut f = Vec::from([code, ident]);
    f.extend_from_slice(&(data.len() as u16).to_le_bytes());
    f.extend_from_slice(data);
    f
}

impl Chan {
    fn new(psm: u16, local: u16, remote: u16, request: u8) -> Self {
        Self { psm, local, remote, request, peer_mtu: 672, closing: false, staged: None, ours: false, theirs: false, open: false }
    }
}

/// Basic mode. A continued configuration splits between complete options,
/// never inside a TLV (Core Vol 3 Part A §4.4). Keep only the proposed MTU.
fn options(mut data: &[u8], mut mtu: Option<u16>) -> Result<Option<u16>, (u8, Vec<u8>)> {
    let mut unknown = Vec::new();
    while !data.is_empty() {
        let Some(&[t, n]) = data.first_chunk::<2>() else { return Err((2, Vec::new())) };
        let end = 2 + n as usize;
        let Some(v) = data.get(2..end) else { return Err((2, Vec::new())) };
        match (t & 0x7f, n) {
            (1, 2) => {
                if le16(v, 0) < 48 {
                    return Err((1, Vec::from([1, 2, 48, 0])));
                }
                mtu = Some(le16(v, 0));
            }
            (2, 2) | (3, 22) => {} // Flush timeout and QoS
            (4, 9) if v[0] == 0 => {} // Basic retransmission mode
            _ if t & 0x80 != 0 => {} // optional hint
            _ => unknown.extend_from_slice(&data[..end]),
        }
        data = &data[end..];
    }
    if unknown.is_empty() { Ok(mtu) } else { Err((3, unknown)) }
}

impl Signalling {
    pub fn new(accepts: &[u16]) -> Signalling {
        Signalling { chans: Vec::new(), next: 0x40, ident: 0, accepts: accepts.to_vec(), out: Vec::new() }
    }
    fn ident(&mut self) -> u8 {
        loop {
            self.ident = self.ident % 255 + 1;
            if !self.chans.iter().any(|c| c.request == self.ident) {
                return self.ident;
            }
        }
    }
    fn configure(&mut self, i: usize, more: bool) {
        let id = self.ident();
        self.chans[i].request = id;
        let mut d = self.chans[i].remote.to_le_bytes().to_vec();
        d.extend_from_slice(&[0, 0]);
        if !more {
            d.extend_from_slice(&[0x01, 2]);
            d.extend_from_slice(&MTU.to_le_bytes());
        }
        self.out.push(frame(CONFIGURE_REQUEST, id, &d));
    }
    /// Opens a channel to `psm`: its local CID, or zero if out of resources.
    pub fn connect(&mut self, psm: u16) -> u16 {
        if self.chans.len() >= CHANNELS || self.next == u16::MAX {
            return 0;
        }
        let local = self.next;
        self.next += 1;
        let id = self.ident();
        self.chans.push(Chan::new(psm, local, 0, id));
        let mut d = psm.to_le_bytes().to_vec();
        d.extend_from_slice(&local.to_le_bytes());
        self.out.push(frame(CONNECTION_REQUEST, id, &d));
        local
    }
    pub fn disconnect(&mut self, local: u16) {
        let id = self.ident();
        if let Some(c) = self.chans.iter_mut().find(|c| c.local == local && c.remote != 0 && !c.closing) {
            c.request = id;
            c.closing = true;
            c.open = false;
            let mut d = c.remote.to_le_bytes().to_vec();
            d.extend_from_slice(&local.to_le_bytes());
            self.out.push(frame(DISCONNECTION_REQUEST, id, &d));
        }
    }
    pub fn remote_of(&self, local: u16) -> Option<u16> {
        self.chans.iter().find(|c| c.local == local && c.open).map(|c| c.remote)
    }
    pub fn local_of(&self, remote: u16) -> Option<u16> {
        self.chans.iter().find(|c| c.remote == remote).map(|c| c.local)
    }
    fn opened(&mut self, i: usize, ev: &mut Vec<Event>) {
        let c = &mut self.chans[i];
        if c.ours && c.theirs && !c.open {
            c.open = true;
            ev.push(Event::Open { local: c.local, remote: c.remote, psm: c.psm, mtu: c.peer_mtu });
        }
    }

    /// BR/EDR can combine several commands in one L2CAP PDU. Validate
    /// framing first: a truncated tail cannot partially activate a channel.
    pub fn receive(&mut self, mut p: &[u8]) -> Vec<Event> {
        let mut ev = Vec::new();
        if p.len() > MTU as usize { return ev; }
        let mut rest = p;
        for _ in 0..MAX_COMMANDS {
            if rest.is_empty() { break; }
            if rest.len() < 4 || rest[1] == 0 { return ev; }
            let Some(tail) = rest.get(4 + le16(rest, 2) as usize..) else { return ev };
            rest = tail;
        }
        if !rest.is_empty() { return ev; }
        while !p.is_empty() {
            let end = 4 + le16(p, 2) as usize;
            self.command(p[0], p[1], &p[4..end], &mut ev);
            p = &p[end..];
        }
        ev
    }

    fn command(&mut self, code: u8, id: u8, d: &[u8], ev: &mut Vec<Event>) {
        match code {
            CONNECTION_REQUEST if d.len() == 4 => {
                let (psm, scid) = (le16(d, 0), le16(d, 2));
                let result = if !self.accepts.contains(&psm) { 2 }
                    else if scid < 0x40 { 6 }
                    else if self.local_of(scid).is_some() { 7 }
                    else if self.chans.len() >= CHANNELS || self.next == u16::MAX { 4 }
                    else { 0 };
                if result != 0 {
                    self.out.push(frame(CONNECTION_RESPONSE, id, &[0, 0, d[2], d[3], result, 0, 0, 0]));
                    ev.push(Event::Refused { psm });
                    return;
                }
                let local = self.next;
                self.next += 1;
                self.chans.push(Chan::new(psm, local, scid, 0));
                let mut r = local.to_le_bytes().to_vec();
                r.extend_from_slice(&scid.to_le_bytes());
                r.extend_from_slice(&[0, 0, 0, 0]);
                self.out.push(frame(CONNECTION_RESPONSE, id, &r));
                self.configure(self.chans.len() - 1, false);
            }
            CONNECTION_RESPONSE if d.len() == 8 => {
                let (dcid, scid, result) = (le16(d, 0), le16(d, 2), le16(d, 4));
                let Some(i) = self.chans.iter().position(|c| c.local == scid && c.remote == 0 && c.request == id) else { return };
                match result {
                    0 => {
                        if dcid < 0x40 || self.local_of(dcid).is_some() || le16(d, 6) != 0 { return; }
                        self.chans[i].remote = dcid;
                        self.configure(i, false);
                    }
                    1 => {} // Pending: await the final reply, same identifier.
                    _ => {
                        self.chans.remove(i);
                        ev.push(Event::Closed { local: scid });
                    }
                }
            }
            CONFIGURE_REQUEST if d.len() >= 4 => {
                let dcid = le16(d, 0);
                let Some(i) = self.chans.iter().position(|c| c.local == dcid && c.remote != 0 && !c.closing) else {
                    self.out.push(frame(COMMAND_REJECT, id, &[2, 0, d[0], d[1], 0, 0]));
                    return;
                };
                let c = &mut self.chans[i];
                let more = le16(d, 2) & 1 != 0;
                let mut r = c.remote.to_le_bytes().to_vec();
                r.extend_from_slice(&[more as u8, 0]);
                match options(&d[4..], c.staged.take()) {
                    Ok(mtu) if !c.open || mtu.is_none_or(|n| n == c.peer_mtu) => {
                        r.extend_from_slice(&[0, 0]);
                        if more {
                            c.staged = mtu;
                        } else {
                            c.peer_mtu = mtu.unwrap_or(c.peer_mtu);
                            c.theirs = true;
                        }
                    }
                    Ok(_) => r.extend_from_slice(&[2, 0]), // fixed MTU once open
                    Err((result, bytes)) => {
                        r.extend_from_slice(&[result, 0]);
                        r.extend_from_slice(&bytes);
                    }
                }
                self.out.push(frame(CONFIGURE_RESPONSE, id, &r));
                self.opened(i, ev);
            }
            CONFIGURE_RESPONSE if d.len() >= 6 => {
                let (scid, result) = (le16(d, 0), le16(d, 4));
                let Some(i) = self.chans.iter().position(|c| c.local == scid && c.remote != 0 && !c.closing && c.request == id) else { return };
                match result {
                    4 => {} // Pending
                    0 if options(&d[6..], None).is_ok() => {
                        if le16(d, 2) & 1 != 0 {
                            // Fetch the rest with a fresh null-option request.
                            self.configure(i, true);
                        } else {
                            self.chans[i].request = 0;
                            self.chans[i].ours = true;
                            self.opened(i, ev);
                        }
                    }
                    _ => {
                        self.chans.remove(i);
                        ev.push(Event::Closed { local: scid });
                    }
                }
            }
            DISCONNECTION_REQUEST if d.len() == 4 => {
                let (dcid, scid) = (le16(d, 0), le16(d, 2));
                let Some(i) = self.chans.iter().position(|c| c.local == dcid) else {
                    self.out.push(frame(COMMAND_REJECT, id, &[2, 0, d[0], d[1], d[2], d[3]]));
                    return;
                };
                if scid != 0 && self.chans[i].remote == scid {
                    self.out.push(frame(DISCONNECTION_RESPONSE, id, d));
                    self.chans.remove(i);
                    ev.push(Event::Closed { local: dcid });
                }
            }
            DISCONNECTION_RESPONSE if d.len() == 4 => {
                let (dcid, scid) = (le16(d, 0), le16(d, 2));
                if let Some(i) = self.chans.iter().position(|c| c.local == scid && c.remote == dcid && c.request == id && c.closing) {
                    self.chans.remove(i);
                    ev.push(Event::Closed { local: scid });
                }
            }
            8 => self.out.push(frame(9, id, d)), // Echo
            9 => {}
            INFORMATION_REQUEST if d.len() == 2 => {
                // Extended features: none beyond basic mode; fixed channels: signalling.
                let r: Vec<u8> = match le16(d, 0) {
                    2 => Vec::from([2, 0, 0, 0, 0, 0, 0, 0]),
                    3 => Vec::from([3, 0, 0, 0, 0x02, 0, 0, 0, 0, 0, 0, 0]),
                    t => {
                        let b = t.to_le_bytes();
                        Vec::from([b[0], b[1], 1, 0])
                    }
                };
                self.out.push(frame(INFORMATION_RESPONSE, id, &r));
            }
            COMMAND_REJECT if d.len() >= 2 => {
                if let Some(i) = self.chans.iter().position(|c| c.request == id) {
                    ev.push(Event::Closed { local: self.chans.remove(i).local });
                }
            }
            COMMAND_REJECT | INFORMATION_RESPONSE => {}
            // Command not understood.
            _ => self.out.push(frame(COMMAND_REJECT, id, &[0, 0])),
        }
    }
}
