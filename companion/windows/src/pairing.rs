use crate::{
    client::{Client, Event, Room},
    link,
    profile::{Peer, Profile},
    secure, Result,
};
use qrcodegen::{QrCode, QrCodeEcc};
use serde_json::Value;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};
use url::{form_urlencoded, Url};

pub const DEFAULT_RELAY: &str = "https://relay.chariots.sh";

pub enum Invitation {
    Desktop { relay: String, secret: [u8; 32] },
    Phone(secure::Invitation),
}

impl Invitation {
    pub fn desktop(relay: &str) -> Result<Self> {
        validate_relay(relay)?;
        Ok(Self::Desktop {
            relay: relay.to_owned(),
            secret: secure::random(),
        })
    }

    pub fn phone(text: &str) -> Result<Self> {
        let invitation =
            secure::parse_invitation(text).ok_or("Invalid Violet pairing invitation")?;
        if invitation.from_mac {
            return Err("This is a desktop invitation. Scan it with a Violet phone.".into());
        }
        validate_relay(&invitation.relay)?;
        Ok(Self::Phone(invitation))
    }

    pub fn relay(&self) -> &str {
        match self {
            Self::Desktop { relay, .. } => relay,
            Self::Phone(i) => &i.relay,
        }
    }

    fn secret(&self) -> &[u8; 32] {
        match self {
            Self::Desktop { secret, .. } => secret,
            Self::Phone(i) => &i.secret,
        }
    }

    pub fn code(&self, identity: &secure::Identity) -> Option<String> {
        let Self::Desktop { relay, secret } = self else {
            return None;
        };
        let query = form_urlencoded::Serializer::new(String::new())
            .append_pair("r", relay)
            .append_pair("k", &secure::b64url(&identity.public()))
            .append_pair("s", &secure::b64url(secret))
            .append_pair("n", "Violet for Windows")
            .append_pair("o", "m")
            .finish();
        Some(format!("violet-agent:1?{query}"))
    }

    pub fn answer(
        &self,
        identity: &secure::Identity,
        message: &[u8],
        pinned: Option<[u8; 32]>,
    ) -> Option<(Peer, Vec<u8>)> {
        let room = secure::pairing_room(self.secret());
        let hello = secure::parse_hello(message, &room)?;
        if hello.role != secure::PHONE
            || hello.mode != secure::PAIRING
            || hello.answer != [0; 32]
            || pinned.is_some_and(|key| hello.ed != key)
        {
            return None;
        }
        let (secret, name) = match self {
            Self::Desktop { secret, .. } => {
                if !secure::proof_ok(secret, &hello) {
                    return None;
                }
                (None, "Violet phone".to_owned())
            }
            Self::Phone(invitation) => {
                if hello.ed != invitation.key {
                    return None;
                }
                (Some(&invitation.secret), invitation.name.clone())
            }
        };
        let offer = secure::answer(
            identity,
            secure::MAC,
            secure::PAIRING,
            &room,
            secret,
            &hello.x,
        );
        let message = offer.message.clone();
        // Complete locally before sending: reject invalid X25519 public keys.
        secure::complete(
            offer,
            &hello,
            secure::MAC,
            &room,
            &hello.ed,
            &identity.public(),
        )?;
        Some((
            Peer {
                key: hello.ed,
                relay: self.relay().to_owned(),
                name,
                confirmed: false,
            },
            message,
        ))
    }
}

fn validate_relay(value: &str) -> Result<()> {
    if value.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err("Invalid relay URL".into());
    }
    let url = Url::parse(value).map_err(|_| "Invalid relay URL")?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || url.host_str().is_some_and(|h| h.contains(':'))
    {
        return Err("Relay must be an HTTP(S) URL without credentials, query or fragment".into());
    }
    Ok(())
}

pub fn print_qr(code: &str) -> Result<()> {
    let qr =
        QrCode::encode_text(code, QrCodeEcc::Low).map_err(|_| "Pairing invitation is too large")?;
    // Two character-wide modules make a square image even on traditional terminals.
    // ANSI colours are explicit to preserve the quiet zone in dark mode.
    for y in -4..qr.size() + 4 {
        let mut line = String::new();
        for x in -4..qr.size() + 4 {
            line.push_str(if qr.get_module(x, y) {
                "\x1b[40m  "
            } else {
                "\x1b[47m  "
            });
        }
        println!("{line}\x1b[0m");
    }
    Ok(())
}

/// Persist the selected phone before responding to its pairing HELLO. Keep
/// listening in the invitation room until the authenticated session confirms
/// the transition, so a lost pairing reply can be retried by the handset.
pub fn pair(
    profile: &mut Profile,
    invitation: &Invitation,
    timeout: Duration,
    save: impl FnMut(&Profile) -> Result<()>,
) -> Result<(Client, Value)> {
    pair_controlled(profile, invitation, timeout, &AtomicBool::new(false), save)
}

pub fn pair_controlled(
    profile: &mut Profile,
    invitation: &Invitation,
    timeout: Duration,
    cancel: &AtomicBool,
    mut save: impl FnMut(&Profile) -> Result<()>,
) -> Result<(Client, Value)> {
    if profile.peer.as_ref().is_some_and(|peer| peer.confirmed) {
        return Err("A phone is already paired. Unpair it before pairing another.".into());
    }
    let room = Room::open(
        invitation.relay(),
        secure::pairing_room(invitation.secret()),
        "mac",
    );
    let identity = profile.identity();
    let mut client = None;
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        if cancel.load(Ordering::Relaxed) {
            return Err("Pairing cancelled.".into());
        }
        if let Ok(link::Net::Message(bytes)) =
            room.incoming.recv_timeout(Duration::from_millis(100))
        {
            let pinned = profile.peer.as_ref().map(|p| p.key);
            if let Some((peer, reply)) = invitation.answer(&identity, &bytes, pinned) {
                if client.is_none() {
                    profile.peer = Some(peer.clone());
                    save(profile)?;
                    client = Some(Client::connect(profile.identity(), &peer));
                }
                room.outgoing
                    .send(reply)
                    .map_err(|_| "Pairing relay closed")?;
            }
        }
        if let Some(connection) = client.as_mut() {
            if let Event::Json(hello) = connection.poll(Duration::from_millis(100))? {
                if hello["t"] == "hello" {
                    let peer = profile.peer.as_mut().unwrap();
                    peer.confirmed = true;
                    if let Some(name) = hello["name"].as_str() {
                        peer.name = name.chars().take(64).collect();
                    }
                    save(profile)?;
                    return Ok((client.take().unwrap(), hello));
                }
            }
        }
    }
    Err("Pairing timed out. Try reconnecting if the phone shows it paired, or forget the pending phone and pair again.".into())
}
