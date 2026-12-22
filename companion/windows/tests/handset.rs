#![cfg(windows)]
use serde_json::{json, Value};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    mpsc, Arc,
};
use std::time::{Duration, Instant};
use violet_windows_companion::{
    client::{Client, Room},
    direct, install, link,
    pairing::{self, Invitation},
    profile::{Peer, Profile, Store},
    secure,
    service::{self, Provider},
};

const SCOPE: &str = "11111111111111111111111111111111";
const MESSAGE: &str = "22222222222222222222222222222222";
const NEW_SCOPE: &str = "33333333333333333333333333333333";
fn app() -> Vec<u8> {
    let mut data = b"#!/bin/python3\nprint('Hello from Windows')\n".to_vec();
    for _ in 0..12000 {
        data.extend_from_slice(b"# test transfer bytes\n");
    }
    data
}

struct CancelOnPanic(Arc<AtomicBool>);
impl Drop for CancelOnPanic {
    fn drop(&mut self) {
        if std::thread::panicking() {
            self.0.store(true, Ordering::Relaxed);
        }
    }
}

fn wait<T>(room: &Room, mut select: impl FnMut(link::Net) -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let event = room
            .incoming
            .recv_timeout(deadline.saturating_duration_since(Instant::now()))
            .expect("relay event timeout");
        if let Some(result) = select(event) {
            return result;
        }
    }
}
fn peer_up(room: &Room) {
    wait(room, |event| {
        matches!(event, link::Net::PeerUp).then_some(())
    });
}
fn message(room: &Room) -> Vec<u8> {
    wait(room, |event| match event {
        link::Net::Message(bytes) => Some(bytes),
        _ => None,
    })
}
fn send_record(room: &Room, session: &mut secure::Session, record: &[u8]) {
    room.outgoing.send(session.seal(record)).unwrap();
}
fn send(room: &Room, session: &mut secure::Session, value: Value) {
    let mut record = vec![0x10];
    record.extend(serde_json::to_vec(&value).unwrap());
    send_record(room, session, &record);
}
fn record(room: &Room, session: &mut secure::Session) -> Vec<u8> {
    loop {
        let bytes = message(room);
        if let Some(data) = session.open(&bytes) {
            return data;
        }
    }
}
fn receive(room: &Room, session: &mut secure::Session, kind: &str) -> Value {
    loop {
        let bytes = record(room, session);
        if let Some(body) = bytes.strip_prefix(&[0x10]) {
            let value: Value = serde_json::from_slice(body).unwrap();
            if value["t"] == kind {
                return value;
            }
        }
    }
}
fn handshake(
    room: &Room,
    phone: &secure::Identity,
    desktop: &[u8; 32],
    room_id: &[u8; 16],
    mode: u8,
    secret: Option<&[u8; 32]>,
) -> secure::Session {
    peer_up(room);
    let offer = secure::offer(phone, secure::PHONE, mode, room_id, secret);
    room.outgoing.send(offer.message.clone()).unwrap();
    let reply = secure::parse_hello(&message(room), room_id).unwrap();
    assert_eq!(reply.role, secure::MAC);
    assert_eq!(reply.mode, mode);
    assert_eq!(reply.ed, *desktop);
    assert_eq!(reply.answer, offer.x);
    secure::complete(
        offer,
        &reply,
        secure::PHONE,
        room_id,
        &phone.public(),
        desktop,
    )
    .unwrap()
}
fn hello(room: &Room, session: &mut secure::Session, ids: Vec<&str>) {
    send(
        room,
        session,
        json!({"t":"hello","name":"Fixture handset","version":1,"python":true,"arch":"aarch64","conversation_id":SCOPE,"typed_status":true,"message_ids":ids,"reset_pending":false}),
    );
}

#[test]
#[ignore = "requires local Chariot relay"]
fn paired_chat_and_install_round_trip() {
    let relay = std::env::var("VIOLET_WINDOWS_TEST_RELAY").unwrap();
    assert!(relay.starts_with("http://127.0.0.1:"));
    let dir = std::env::temp_dir().join(format!(
        "violet-e2e-{}",
        secure::hex(&secure::random::<8>())
    ));
    let store = Store::open(dir.clone()).unwrap();
    let mut profile = store.load().unwrap();
    // The fixture reads the actual desktop QR invitation just as Agent does.
    let invitation = Invitation::desktop(&relay).unwrap();
    let code = invitation.code(&profile.identity()).unwrap();
    let scanned = secure::parse_invitation(&code).unwrap();
    assert!(scanned.from_mac);
    let phone = secure::Identity::from_seed([83; 32]);
    let phone_key = phone.public();
    let desktop_key = profile.identity().public();
    let (install_done_tx, install_done_rx) = mpsc::channel();
    let (service_start_tx, service_start_rx) = mpsc::channel();
    let (commands_tx, commands_rx) = mpsc::channel();
    let (archive_tx, archive_rx) = mpsc::channel();
    let package = dir.join("live-install.pkg");
    std::fs::write(&package, app()).unwrap();
    let cancel = Arc::new(AtomicBool::new(false));
    let fixture_cancel = cancel.clone();
    let fixture = std::thread::spawn(move || {
        let _guard = CancelOnPanic(fixture_cancel);
        let pairing_room = secure::pairing_room(&scanned.secret);
        let pair_link = Room::open(&relay, pairing_room, "phone");
        let _ = handshake(
            &pair_link,
            &phone,
            &desktop_key,
            &pairing_room,
            secure::PAIRING,
            Some(&scanned.secret),
        );
        drop(pair_link);
        let room_id = secure::session_room(&phone_key, &desktop_key);
        let room = Room::open(&relay, room_id, "phone");
        let mut session = handshake(&room, &phone, &desktop_key, &room_id, secure::SESSION, None);
        hello(&room, &mut session, vec![]);
        let _ = receive(&room, &mut session, "hello");
        let header = receive(&room, &mut session, "install");
        assert_eq!(header["name"], "hello");
        assert_eq!(header["size"], app().len());
        let mut bytes = vec![];
        loop {
            let data = record(&room, &mut session);
            if data[0] == 0x30 {
                let offset = u32::from_le_bytes(data[1..5].try_into().unwrap()) as usize;
                assert_eq!(offset, bytes.len());
                bytes.extend_from_slice(&data[5..]);
            } else if data[0] == 0x10 {
                let payload: Value = serde_json::from_slice(&data[1..]).unwrap();
                if payload["t"] == "install_end" {
                    break;
                }
            }
        }
        assert_eq!(bytes, app());
        assert_eq!(header["sha256"], secure::hex(&secure::sha256(&[&bytes])));
        send(
            &room,
            &mut session,
            json!({"t":"installed","name":"hello","request":header["request"],"ok":true}),
        );
        assert_eq!(receive(&room, &mut session, "apps")["t"], "apps");
        send(
            &room,
            &mut session,
            json!({"t":"apps","apps":[{"name":"hello","title":"Hello","bytes":app().len()}],"python":true}),
        );
        assert_eq!(receive(&room, &mut session, "open")["name"], "hello");
        send(
            &room,
            &mut session,
            json!({"t":"opened","name":"different","ok":false}),
        );
        send(
            &room,
            &mut session,
            json!({"t":"opened","name":"hello","ok":true}),
        );
        assert_eq!(receive(&room, &mut session, "uninstall")["name"], "hello");
        send(
            &room,
            &mut session,
            json!({"t":"uninstalled","name":"hello","ok":true}),
        );
        assert_eq!(receive(&room, &mut session, "apps")["t"], "apps");
        send(
            &room,
            &mut session,
            json!({"t":"apps","apps":[],"python":true}),
        );
        install_done_tx.send(()).unwrap();
        // A fresh relay connection exercises the persisted peer identity.
        service_start_rx
            .recv_timeout(Duration::from_secs(30))
            .unwrap();
        drop(room);
        let room = Room::open(&relay, room_id, "phone");
        let mut session = handshake(&room, &phone, &desktop_key, &room_id, secure::SESSION, None);
        hello(&room, &mut session, vec![]);
        let announced = receive(&room, &mut session, "hello");
        assert_eq!(announced["typed_status"], true);
        assert_eq!(announced["llm"], true);
        send(
            &room,
            &mut session,
            json!({"t":"llm","id":1,"app":"fixture","prompt":"{\"answer\":7}","schema":{"type":"object","required":["answer"],"properties":{"answer":{"type":"integer"}},"additionalProperties":false},"images":[{"type":"rgb","width":1,"height":1,"bytes":3}]}),
        );
        let mut image = vec![0x40];
        image.extend_from_slice(&1u32.to_le_bytes());
        image.push(0);
        image.extend_from_slice(&0u32.to_le_bytes());
        image.extend_from_slice(&[255, 0, 0]);
        send_record(&room, &mut session, &image);
        let model_result = receive(&room, &mut session, "llm_result");
        assert_eq!(model_result["id"], 1);
        assert_eq!(model_result["ok"], true);
        assert_eq!(model_result["json"]["answer"], 7);
        send(
            &room,
            &mut session,
            json!({"t":"llm","id":2,"app":"fixture","prompt":"question","schema":{"$ref":"file:///private.json"}}),
        );
        let error = receive(&room, &mut session, "llm_result");
        assert_eq!(error["id"], 2);
        assert_eq!(error["code"], "invalid");
        send(
            &room,
            &mut session,
            json!({"t":"llm","id":3,"app":"fixture","prompt":"cancelled","images":[{"type":"rgb","width":1,"height":1,"bytes":3}]}),
        );
        send(&room, &mut session, json!({"t":"llm_cancel","id":3}));
        image[1..5].copy_from_slice(&3u32.to_le_bytes());
        send_record(&room, &mut session, &image);
        send(
            &room,
            &mut session,
            json!({"t":"llm","id":4,"app":"fixture","prompt":"isolated answer"}),
        );
        let reply = receive(&room, &mut session, "llm_result");
        assert_eq!(reply["id"], 4);
        assert_eq!(reply["text"], "isolated answer");
        let typed =
            json!({"t":"typed","conversation_id":SCOPE,"message_id":MESSAGE,"text":"Hello Violet"});
        send(&room, &mut session, typed.clone());
        assert_eq!(
            receive(&room, &mut session, "typed_status")["status"],
            "accepted"
        );
        let answer = receive(&room, &mut session, "transcript");
        assert!(answer["text"].as_str().unwrap().contains("Hello Violet"));
        send(&room, &mut session, typed);
        assert_eq!(
            receive(&room, &mut session, "typed_status")["status"],
            "accepted"
        );
        assert_eq!(receive(&room, &mut session, "transcript"), answer);
        // Reconnect and ask for the terminal answer again, without dispatching a duplicate request.
        drop(room);
        let room = Room::open(&relay, room_id, "phone");
        let mut session = handshake(&room, &phone, &desktop_key, &room_id, secure::SESSION, None);
        hello(&room, &mut session, vec![MESSAGE]);
        assert_eq!(receive(&room, &mut session, "hello")["typed_status"], true);
        assert_eq!(
            receive(&room, &mut session, "typed_status")["status"],
            "accepted"
        );
        assert_eq!(receive(&room, &mut session, "transcript"), answer);
        commands_tx
            .send(service::ServiceCommand::Text("Hello from desktop".into()))
            .unwrap();
        let desktop_message = receive(&room, &mut session, "transcript");
        assert_eq!(desktop_message["who"], "user");
        assert_eq!(desktop_message["text"], "Hello from desktop");
        let desktop_reply = receive(&room, &mut session, "transcript");
        assert_eq!(desktop_reply["who"], "agent");
        assert_eq!(desktop_reply["message_id"], desktop_message["message_id"]);
        assert_eq!(
            desktop_reply["text"],
            "Windows companion test: User: Hello from desktop"
        );
        send(
            &room,
            &mut session,
            json!({"t":"new_conversation","conversation_id":NEW_SCOPE}),
        );
        assert_eq!(
            receive(&room, &mut session, "conversation_status")["status"],
            "accepted"
        );
        commands_tx
            .send(service::ServiceCommand::ListArchives)
            .unwrap();
        let archives = archive_rx.recv_timeout(Duration::from_secs(5)).unwrap();
        match archives {
            service::ServiceUpdate::Archives(items) => {
                assert_eq!(items.len(), 1);
                assert_eq!(items[0].scope, SCOPE);
                assert_eq!(items[0].turns, 2);
            }
            _ => panic!("Expected archive list"),
        }
        commands_tx
            .send(service::ServiceCommand::ReadArchive(SCOPE.into()))
            .unwrap();
        match archive_rx.recv_timeout(Duration::from_secs(5)).unwrap() {
            service::ServiceUpdate::Archived(archive) => {
                assert_eq!(archive.turns[0].text, "Hello Violet");
                assert_eq!(archive.turns[1].text, "Hello from desktop");
            }
            _ => panic!("Expected archived transcript"),
        }
        send(
            &room,
            &mut session,
            json!({"t":"new_conversation","conversation_id":SCOPE}),
        );
        assert_eq!(
            receive(&room, &mut session, "conversation_status")["status"],
            "error"
        );
        commands_tx
            .send(service::ServiceCommand::NewConversation)
            .unwrap();
        let reset = receive(&room, &mut session, "new_conversation");
        assert_ne!(reset["conversation_id"], NEW_SCOPE);
        send(
            &room,
            &mut session,
            json!({"t":"conversation_status","conversation_id":reset["conversation_id"],"status":"accepted"}),
        );
        commands_tx
            .send(service::ServiceCommand::InstallPackage {
                name: "liveapp".into(),
                title: "Live app".into(),
                path: package,
            })
            .unwrap();
        let header = receive(&room, &mut session, "install");
        assert_eq!(header["name"], "liveapp");
        let mut bytes = vec![];
        loop {
            let data = record(&room, &mut session);
            if data[0] == 0x30 {
                let offset = u32::from_le_bytes(data[1..5].try_into().unwrap()) as usize;
                assert_eq!(offset, bytes.len());
                bytes.extend_from_slice(&data[5..]);
            } else if data[0] == 0x10
                && serde_json::from_slice::<Value>(&data[1..]).unwrap()["t"] == "install_end"
            {
                break;
            }
        }
        assert_eq!(bytes, app());
        // The service must accept handset events while awaiting the install receipt.
        send(
            &room,
            &mut session,
            json!({"t":"typed", "conversation_id":reset["conversation_id"], "message_id":MESSAGE, "text":"During install"}),
        );
        assert_eq!(
            receive(&room, &mut session, "typed_status")["status"],
            "accepted"
        );
        send(
            &room,
            &mut session,
            json!({"t":"installed","name":"liveapp","request":header["request"],"ok":true}),
        );
        let response = receive(&room, &mut session, "transcript");
        assert_eq!(response["who"], "agent");
        assert!(response["text"]
            .as_str()
            .unwrap()
            .contains("During install"));
        send(&room, &mut session, json!({"t":"unpair"}));
        // Keep link alive until its queued unpair record is sent.
        let deadline = Instant::now() + Duration::from_secs(5);
        while room.outgoing.queued() > 0 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
        std::thread::sleep(Duration::from_millis(150));
    });
    let (mut client, hello) =
        pairing::pair(&mut profile, &invitation, Duration::from_secs(30), |p| {
            store.save(p)
        })
        .unwrap();
    assert_eq!(profile.peer.as_ref().unwrap().key, phone_key);
    assert!(profile.peer.as_ref().unwrap().confirmed);
    assert!(store.load().unwrap().peer.unwrap().confirmed);
    client.announce(false).unwrap();
    assert_eq!(
        install::install(&mut client, &hello, "hello", "Hello", &app()).unwrap()["ok"],
        true
    );
    assert!(
        install::app_action(&mut client, install::AppAction::Uninstall, "agent", &cancel).is_err()
    );
    assert_eq!(
        install::inventory(&mut client, &cancel).unwrap()["apps"][0]["name"],
        "hello"
    );
    install::app_action(&mut client, install::AppAction::Open, "hello", &cancel).unwrap();
    install::app_action(&mut client, install::AppAction::Uninstall, "hello", &cancel).unwrap();
    assert!(install::inventory(&mut client, &cancel).unwrap()["apps"]
        .as_array()
        .unwrap()
        .is_empty());
    install_done_rx
        .recv_timeout(Duration::from_secs(5))
        .unwrap();
    drop(client);
    let mut loaded = store.load().unwrap();
    let client = Client::connect(loaded.identity(), loaded.peer.as_ref().unwrap());
    service_start_tx.send(()).unwrap();
    service::serve_with_voice(
        client,
        &mut loaded,
        &store,
        Provider::EchoTest,
        &cancel,
        Some(&commands_rx),
        |update| {
            if matches!(update, service::ServiceUpdate::Archives(ref items) if !items.is_empty())
                || matches!(
                    update,
                    service::ServiceUpdate::Archived(_) | service::ServiceUpdate::ArchiveError(_)
                )
            {
                archive_tx.send(update).unwrap();
            }
        },
        None,
        true,
    )
    .unwrap();
    fixture.join().unwrap();
    assert!(store.load().unwrap().peer.is_none());
    assert_eq!(std::fs::read_dir(dir.join("archives")).unwrap().count(), 0);
    drop(store);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn pairing_invitation_requires_either_the_pinned_phone_or_secret_proof() {
    let profile = Profile::fresh();
    let desktop = profile.identity();
    let phone = secure::Identity::from_seed([5; 32]);
    let other = secure::Identity::from_seed([6; 32]);
    let invitation = Invitation::desktop("http://127.0.0.1:8787").unwrap();
    let parsed = secure::parse_invitation(&invitation.code(&desktop).unwrap()).unwrap();
    let room = secure::pairing_room(&parsed.secret);
    let unsigned = secure::offer(&phone, secure::PHONE, secure::PAIRING, &room, None);
    assert!(invitation
        .answer(&desktop, &unsigned.message, None)
        .is_none());
    let proven = secure::offer(
        &phone,
        secure::PHONE,
        secure::PAIRING,
        &room,
        Some(&parsed.secret),
    );
    assert!(invitation
        .answer(&desktop, &proven.message, Some(other.public()))
        .is_none());
    assert!(invitation.answer(&desktop, &proven.message, None).is_some());
    let secret = [12; 32];
    let code = format!(
        "violet-agent:1?r=http://127.0.0.1:8787&k={}&s={}&n=Phone",
        secure::b64url(&phone.public()),
        secure::b64url(&secret)
    );
    let invitation = Invitation::phone(&code).unwrap();
    let room = secure::pairing_room(&secret);
    let offer = secure::offer(&phone, secure::PHONE, secure::PAIRING, &room, None);
    let (_, reply) = invitation.answer(&desktop, &offer.message, None).unwrap();
    assert!(secure::proof_ok(
        &secret,
        &secure::parse_hello(&reply, &room).unwrap()
    ));
    let other_offer = secure::offer(&other, secure::PHONE, secure::PAIRING, &room, None);
    assert!(invitation
        .answer(&desktop, &other_offer.message, None)
        .is_none());
}

#[test]
#[ignore = "requires local Chariot relay"]
fn direct_path_then_relay_fallback() {
    use ring::hmac;
    use std::net::{SocketAddr, UdpSocket};

    fn udp_record(
        socket: &UdpSocket,
        transport: &mut direct::Transport,
        auth: &hmac::Key,
        host: SocketAddr,
    ) -> Vec<u8> {
        let deadline = Instant::now() + Duration::from_secs(15);
        let mut buffer = [0u8; 2048];
        while Instant::now() < deadline {
            for datagram in transport.outgoing(Instant::now()) {
                socket.send_to(&datagram, host).unwrap();
            }
            let Ok((size, source)) = socket.recv_from(&mut buffer) else {
                continue;
            };
            if source != host {
                continue;
            }
            let Some(packet) = direct::parse(auth, &buffer[..size]) else {
                continue;
            };
            if packet.kind == direct::PROBE {
                socket
                    .send_to(
                        &direct::packet(auth, direct::PROBE_ACK, packet.seq, 0, 0, &[]),
                        source,
                    )
                    .unwrap();
            } else if let Some(record) = transport.receive(&packet).into_iter().next() {
                return record;
            }
        }
        panic!("timed out waiting for a direct record");
    }

    let relay = std::env::var("VIOLET_WINDOWS_TEST_RELAY").unwrap();
    assert!(relay.starts_with("http://127.0.0.1:"));
    let phone = secure::Identity::from_seed([9; 32]);
    let phone_key = phone.public();
    let desktop = secure::Identity::from_seed([8; 32]);
    let desktop_key = desktop.public();
    let room_id = secure::session_room(&phone_key, &desktop_key);
    let peer = Peer {
        key: phone_key,
        relay: relay.clone(),
        name: "Direct fixture".into(),
        confirmed: true,
    };
    let fixture = std::thread::spawn(move || {
        let room = Room::open(&relay, room_id, "phone");
        let mut session = handshake(&room, &phone, &desktop_key, &room_id, secure::SESSION, None);
        hello(&room, &mut session, vec![]);
        let _ = receive(&room, &mut session, "hello");
        let socket = UdpSocket::bind("127.0.0.1:0").unwrap();
        socket
            .set_read_timeout(Some(Duration::from_millis(30)))
            .unwrap();
        let key = [3; 32];
        let auth = hmac::Key::new(hmac::HMAC_SHA256, &key);
        let mut transport = direct::Transport::new(&key);
        send(
            &room,
            &mut session,
            json!({"t":"direct","key":secure::hex(&key),"cands":[socket.local_addr().unwrap().to_string()]}),
        );
        let answer = receive(&room, &mut session, "direct");
        let host: SocketAddr = answer["cands"][0].as_str().unwrap().parse().unwrap();
        assert!(host.ip().is_loopback());
        let first = udp_record(&socket, &mut transport, &auth, host);
        let plain = session.open(&first).unwrap();
        assert_eq!(
            serde_json::from_slice::<Value>(&plain[1..]).unwrap()["t"],
            "apps"
        );
        let mut response = vec![0x10];
        response.extend(serde_json::to_vec(&json!({"t":"apps","apps":[],"via":"direct"})).unwrap());
        transport.queue(session.seal(&response));
        let second = udp_record(&socket, &mut transport, &auth, host);
        assert_eq!(
            serde_json::from_slice::<Value>(&session.open(&second).unwrap()[1..]).unwrap()["t"],
            "apps"
        );
        // Leave the second record unacknowledged and tell the desktop the path
        // failed. It must relay exactly the same ciphertext, not reseal it.
        send(
            &room,
            &mut session,
            json!({"t":"direct","down":"fixture loss"}),
        );
        assert_eq!(message(&room), second);
        assert!(session.open(&second).is_none());
        send(
            &room,
            &mut session,
            json!({"t":"apps","apps":[],"via":"relay"}),
        );
        std::thread::sleep(Duration::from_millis(300));
    });
    let mut client = Client::connect(desktop, &peer);
    client.wait_hello(Duration::from_secs(25)).unwrap();
    client.announce(false).unwrap();
    let cancel = AtomicBool::new(false);
    let deadline = Instant::now() + Duration::from_secs(20);
    while !client.direct_ready() && Instant::now() < deadline {
        client.poll(Duration::from_millis(50)).unwrap();
    }
    assert!(client.direct_ready(), "authenticated UDP path never opened");
    assert_eq!(
        install::inventory(&mut client, &cancel).unwrap()["via"],
        "direct"
    );
    assert_eq!(
        install::inventory(&mut client, &cancel).unwrap()["via"],
        "relay"
    );
    assert!(!client.direct_ready());
    fixture.join().unwrap();
}

#[test]
#[ignore = "requires local Chariot relay and prepared official runtime"]
fn python_runtime_precedes_app_install() {
    let relay = std::env::var("VIOLET_WINDOWS_TEST_RELAY").unwrap();
    assert!(relay.starts_with("http://127.0.0.1:"));
    let desktop = secure::Identity::from_seed([91; 32]);
    let phone = secure::Identity::from_seed([92; 32]);
    let desktop_key = desktop.public();
    let phone_key = phone.public();
    let room_id = secure::session_room(&phone_key, &desktop_key);
    let peer = Peer {
        key: phone_key,
        relay: relay.clone(),
        name: "Runtime fixture".into(),
        confirmed: true,
    };
    let payload = std::env::var_os("VIOLET_WINDOWS_TEST_BUNDLE")
        .map(|path| std::fs::read(path).unwrap())
        .unwrap_or_else(app);
    let expected = payload.clone();
    let fixture = std::thread::spawn(move || {
        let room = Room::open(&relay, room_id, "phone");
        let mut session = handshake(&room, &phone, &desktop_key, &room_id, secure::SESSION, None);
        send(
            &room,
            &mut session,
            json!({"t":"hello","name":"Runtime fixture","version":1,"arch":"aarch64","python":false,"python_https":false}),
        );
        for name in ["python", "hello"] {
            let header = receive(&room, &mut session, "install");
            assert_eq!(header["name"], name);
            let mut bytes = Vec::new();
            loop {
                let data = record(&room, &mut session);
                if data[0] == 0x30 {
                    let offset = u32::from_le_bytes(data[1..5].try_into().unwrap()) as usize;
                    assert_eq!(offset, bytes.len());
                    bytes.extend_from_slice(&data[5..]);
                } else if data[0] == 0x10
                    && serde_json::from_slice::<Value>(&data[1..]).unwrap()["t"] == "install_end"
                {
                    break;
                }
            }
            assert_eq!(header["size"], bytes.len());
            assert_eq!(header["sha256"], secure::hex(&secure::sha256(&[&bytes])));
            if name == "python" {
                assert!(bytes.starts_with(b"VGZ1"));
            } else {
                assert_eq!(bytes, expected);
            }
            send(
                &room,
                &mut session,
                json!({"t":"installed","name":name,"request":header["request"],"ok":true,"restart":name=="python"}),
            );
        }
        std::thread::sleep(Duration::from_millis(500));
    });
    let mut client = Client::connect(desktop, &peer);
    let hello = client.wait_hello(Duration::from_secs(45)).unwrap();
    client.announce(false).unwrap();
    let receipt = install::install(&mut client, &hello, "hello", "Hello", &payload).unwrap();
    assert_eq!(receipt["ok"], true);
    assert_eq!(receipt["restart"], true);
    fixture.join().unwrap();
}
