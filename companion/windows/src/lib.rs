//! Windows companion protocol foundation. The handset's platform-independent
//! implementations are compiled directly, keeping both peers on one protocol.
#[path = "../../../apps/open/agent/src/direct.rs"]
pub mod direct;
mod direct_host;
#[path = "../../../apps/open/agent/src/link.rs"]
pub mod link;
#[path = "../../../apps/open/agent/src/secure.rs"]
pub mod secure;

extern crate alloc;
#[allow(dead_code, unexpected_cfgs)]
#[path = "../../../runtime/open/bundle.rs"]
mod bundle;

mod app_build;
mod app_model;
pub mod chat;
pub mod client;
pub mod install;
mod local_audio;
pub mod pairing;
pub mod profile;
mod runtime_package;
pub mod service;
pub mod voice;
#[path = "../../../apps/open/agent/src/voice_codec.rs"]
mod voice_codec;

pub type Error = Box<dyn std::error::Error + Send + Sync>;
pub type Result<T> = std::result::Result<T, Error>;

/// Respond to a signature-verified handset in the expected session or pairing
/// room. The handset leads the handshake and the desktop answers its offer.
/// During phone-initiated pairing, the invitation pins the handset's identity.
pub fn answer_phone(
    identity: &secure::Identity,
    phone_key: &[u8; 32],
    room: &[u8; 16],
    pairing_secret: Option<&[u8; 32]>,
    message: &[u8],
) -> Option<(Vec<u8>, secure::Session)> {
    let hello = secure::parse_hello(message, room)?;
    let mode = if pairing_secret.is_some() {
        secure::PAIRING
    } else {
        secure::SESSION
    };
    if hello.role != secure::PHONE || hello.mode != mode || hello.ed != *phone_key {
        return None;
    }
    if hello.answer != [0; 32] {
        return None;
    }
    let offer = secure::answer(identity, secure::MAC, mode, room, pairing_secret, &hello.x);
    let reply = offer.message.clone();
    let session = secure::complete(
        offer,
        &hello,
        secure::MAC,
        room,
        phone_key,
        &identity.public(),
    )?;
    Some((reply, session))
}

#[cfg(test)]
mod tests {
    use super::{answer_phone, link, secure};
    use std::sync::mpsc::{self, Receiver};
    use std::time::{Duration, Instant};

    #[test]
    fn answers_only_the_invited_handset() {
        let phone = secure::Identity::from_seed([1; 32]);
        let desktop = secure::Identity::from_seed([2; 32]);
        let unrelated = secure::Identity::from_seed([3; 32]);
        let secret = [4; 32];
        let room = secure::pairing_room(&secret);
        let offer = secure::offer(&phone, secure::PHONE, secure::PAIRING, &room, None);
        assert!(answer_phone(
            &desktop,
            &unrelated.public(),
            &room,
            Some(&secret),
            &offer.message
        )
        .is_none());
        assert!(answer_phone(&desktop, &phone.public(), &room, None, &offer.message).is_none());
        let (reply, mut desktop_session) = answer_phone(
            &desktop,
            &phone.public(),
            &room,
            Some(&secret),
            &offer.message,
        )
        .unwrap();
        let hello = secure::parse_hello(&reply, &room).unwrap();
        assert_eq!(hello.answer, offer.x);
        assert!(secure::proof_ok(&secret, &hello));
        let mut phone_session = secure::complete(
            offer,
            &hello,
            secure::PHONE,
            &room,
            &phone.public(),
            &desktop.public(),
        )
        .unwrap();
        let record = phone_session.seal(b"handset hello");
        assert_eq!(desktop_session.open(&record).unwrap(), b"handset hello");
        assert!(desktop_session.open(&record).is_none());
    }

    fn wait_event<T>(
        receiver: &Receiver<link::Net>,
        mut select: impl FnMut(link::Net) -> Option<T>,
    ) -> T {
        let until = Instant::now() + Duration::from_secs(30);
        loop {
            let event = receiver
                .recv_timeout(until.saturating_duration_since(Instant::now()))
                .expect("timed out waiting for relay event");
            if let Some(result) = select(event) {
                return result;
            }
        }
    }

    fn message(receiver: &Receiver<link::Net>) -> Vec<u8> {
        wait_event(receiver, |event| match event {
            link::Net::Message(bytes) => Some(bytes),
            _ => None,
        })
    }

    /// Run against the existing local Chariot relay, including --poll-only.
    /// Both identities are synthetic fixtures and are never stored or printed.
    #[test]
    #[ignore = "requires a running local Chariot relay"]
    fn relay_round_trip() {
        let url = std::env::var("VIOLET_WINDOWS_TEST_RELAY").expect("set local test relay URL");
        assert!(
            url.starts_with("http://127.0.0.1:"),
            "use a loopback test relay"
        );
        let phone = secure::Identity::from_seed([1; 32]);
        let desktop = secure::Identity::from_seed([2; 32]);
        let room = secure::session_room(&phone.public(), &desktop.public());
        let (phone_tx, phone_rx) = mpsc::channel();
        let (desktop_tx, desktop_rx) = mpsc::channel();
        let phone_link = link::spawn(url.clone(), room, "phone", phone_tx);
        let desktop_link = link::spawn(url, room, "mac", desktop_tx);
        wait_event(&phone_rx, |event| {
            matches!(event, link::Net::PeerUp).then_some(())
        });
        let offer = secure::offer(&phone, secure::PHONE, secure::SESSION, &room, None);
        phone_link.send(offer.message.clone()).unwrap();
        let (reply, mut desktop_session) = answer_phone(
            &desktop,
            &phone.public(),
            &room,
            None,
            &message(&desktop_rx),
        )
        .unwrap();
        desktop_link.send(reply).unwrap();
        let hello = secure::parse_hello(&message(&phone_rx), &room).unwrap();
        assert_eq!(hello.ed, desktop.public());
        assert_eq!(hello.answer, offer.x);
        let mut phone_session = secure::complete(
            offer,
            &hello,
            secure::PHONE,
            &room,
            &phone.public(),
            &desktop.public(),
        )
        .unwrap();
        let sent = phone_session.seal(b"hello from handset");
        phone_link.send(sent).unwrap();
        assert_eq!(
            desktop_session.open(&message(&desktop_rx)).unwrap(),
            b"hello from handset"
        );
        desktop_link
            .send(desktop_session.seal(b"hello from Windows"))
            .unwrap();
        assert_eq!(
            phone_session.open(&message(&phone_rx)).unwrap(),
            b"hello from Windows"
        );
    }
}
