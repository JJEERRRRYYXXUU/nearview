//! These exact JSON values are also consumed by CoreParityTests.swift.
//! All addresses, keys, tokens, times and certificates are synthetic.
use nearview_core::{
    abr::{Budget, Feedback, Link, PathController},
    input::{Action, Control, Cutoff, Ledger},
    media::{Continuity, Decision},
    pairing::{canonical, Gate, Invitation, Pin},
    wire::{capability, Framer, Kind, Packet, Revision, Sender},
    Error,
};
use serde_json::Value;

fn vectors() -> Value {
    serde_json::from_str(include_str!("../../../Tests/Fixtures/CoreParity.json")).unwrap()
}
fn bytes(v: &Value) -> Vec<u8> {
    let s = v.as_str().unwrap();
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap())
        .collect()
}
fn n(v: &Value) -> u64 {
    v.as_u64().unwrap()
}

#[test]
fn shared_framing_every_split_and_selection() {
    let root = vectors();
    let frames = root["frames"].as_array().unwrap();
    assert_eq!(frames.len(), 34);
    for (number, row) in frames.iter().enumerate() {
        assert_eq!(n(&row["kind"]), number as u64 + 1);
        let kind = Kind::try_from(n(&row["kind"]) as u8).unwrap();
        let packet =
            Packet::new(kind, n(&row["session"]), n(&row["id"]), bytes(&row["body"])).unwrap();
        assert_eq!(kind.from(Sender::Host), row["host"].as_bool().unwrap());
        assert_eq!(kind.from(Sender::Viewer), row["viewer"].as_bool().unwrap());
        assert_eq!(kind.feedback(), row["feedback"].as_bool().unwrap());
        assert_eq!(
            kind.size(),
            n(&row["min"]) as usize..=n(&row["max"]) as usize
        );
        let data = bytes(&row["hex"]);
        assert_eq!(data, packet.encode().unwrap());
        assert_eq!(packet, Packet::decode(&data).unwrap());
        for split in 0..=data.len() {
            let mut framer = Framer::default();
            let mut result = framer.push(&data[..split]).unwrap();
            result.extend(framer.push(&data[split..]).unwrap());
            assert_eq!(result.as_slice(), std::slice::from_ref(&packet));
            framer.finish().unwrap();
            assert_eq!(framer.retained(), 0);
        }
        match kind {
            Kind::View => assert_eq!(
                Revision::V1.parse_reply(&packet, u16::MAX).unwrap().1,
                capability::LEGACY
            ),
            Kind::Accepted => {
                let (view, flags) = Revision::V2.parse_reply(&packet, u16::MAX).unwrap();
                assert_eq!(
                    (view.generation, view.width, view.height, flags),
                    (9, 960, 540, 0x981f)
                );
            }
            Kind::Input => assert_eq!(
                Action::Change(Control::Key(224), true)
                    .packet(7, 18, 9, 2)
                    .unwrap(),
                packet
            ),
            Kind::Motion => assert_eq!(
                Action::Relative(-100, 4096).packet(7, 18, 9, 3).unwrap(),
                packet
            ),
            _ => {}
        }
    }
}

#[test]
fn shared_invalid_streams_rejected_at_every_split() {
    for (reason, hex) in vectors()["reject"].as_object().unwrap() {
        let data = bytes(hex);
        assert!(Packet::decode(&data).is_err(), "{reason}");
        for split in 0..=data.len() {
            let mut framer = Framer::default();
            let result = framer
                .push(&data[..split])
                .and_then(|_| framer.push(&data[split..]))
                .and_then(|_| framer.finish());
            assert!(result.is_err(), "{reason} at {split}");
        }
    }
}

#[test]
fn shared_prediction_chain_and_refresh_throttle() {
    let mut continuity = Continuity::default();
    for step in vectors()["continuity"].as_array().unwrap() {
        let action = continuity.receive(
            n(&step["sequence"]),
            step["sync"].as_bool().unwrap(),
            n(&step["now"]),
        );
        let name = match action {
            Decision::Decode => "decode",
            Decision::Skip => "skip",
            Decision::RequestIdr => "refresh",
        };
        assert_eq!(name, step["decision"]);
    }
}

#[test]
fn shared_pairing_canonical_proof_and_replay() {
    let root = vectors();
    let row = &root["pair"];
    let now = n(&row["now"]);
    let valid = row["valid"].as_str().unwrap();
    let invitation = Invitation::parse(valid, now).unwrap();
    assert_eq!(invitation.compact().as_str(), valid);
    assert_eq!(invitation.addresses().len(), 5);
    assert_eq!(invitation.port(), 49514);
    assert_eq!(invitation.expires(), n(&row["expires"]));
    assert!(!invitation.valid_at(invitation.expires()));
    assert_eq!(
        invitation.host(),
        row["host"].as_str().unwrap().parse::<Pin>().unwrap()
    );
    let peer: Pin = row["viewer"].as_str().unwrap().parse().unwrap();
    let proof = bytes(&row["proof"]);
    assert_eq!(&*invitation.proof(peer, now).unwrap(), proof.as_slice());
    let gate = Gate::new(invitation);
    gate.consume(peer, &proof, now).unwrap();
    assert_eq!(gate.consume(peer, &proof, now), Err(Error::Expired));
    for item in row["invalid"].as_array().unwrap() {
        assert!(Invitation::parse(item.as_str().unwrap(), now).is_err());
    }
    for (address, valid) in row["addresses"].as_object().unwrap() {
        assert_eq!(canonical(address).is_ok(), valid.as_bool().unwrap());
    }
}

fn control(id: &Value) -> Control {
    let key = id.as_i64().unwrap();
    if key < 0 {
        Control::Button((-key) as u8)
    } else {
        Control::Key(key as u16)
    }
}

#[test]
fn shared_ledger_releases_all_in_reverse_once() {
    for row in vectors()["ledger"].as_array().unwrap() {
        for reason in [
            Cutoff::Disconnect,
            Cutoff::Background,
            Cutoff::HostStop,
            Cutoff::ScreenLock,
        ] {
            let mut ledger = Ledger::default();
            for item in row["press"].as_array().unwrap() {
                ledger.apply(&Action::Change(control(item), true)).unwrap();
            }
            let released: Vec<_> = row["release"]
                .as_array()
                .unwrap()
                .iter()
                .map(control)
                .collect();
            assert_eq!(ledger.cutoff(reason), released);
            assert!(ledger.held().is_empty());
            assert!(ledger.cutoff(reason).is_empty());
        }
    }
}

#[test]
fn shared_delay_backoff_recovery_and_budget() {
    let mut path = PathController::new(15, true, 60, false);
    let us = |ms: f64| (ms * 1000.).round() as u64;
    for sample in vectors()["abr"].as_array().unwrap() {
        assert!(path.sample(n(&sample["ms"]) as f64, n(&sample["t"]) * 1_000_000, true));
        assert_eq!(u64::from(path.kbps()), n(&sample["kbps"]));
        assert_eq!(us(path.rtt.minimum), n(&sample["minimum"]));
        assert_eq!(us(path.rtt.smoothed), n(&sample["srtt"]));
        assert_eq!(us(path.rtt.queue_delay()), n(&sample["queue"]));
        assert_eq!(us(path.rtt.jitter), n(&sample["jitter"]));
    }
    for row in vectors()["budgets"].as_array().unwrap() {
        let b = Budget::new(n(&row["kbps"]) as u32);
        assert_eq!(u64::from(b.window_bytes()), n(&row["window"]));
        assert_eq!(u64::from(b.picture_bytes()), n(&row["picture"]));
        assert_eq!(u64::from(b.refinement_bytes()), n(&row["refine"]));
        assert_eq!(u64::from(b.quantum()), n(&row["quantum"]));
        assert_eq!(b.duration_ns(1200), n(&row["duration"]));
    }
}

#[test]
fn shared_lan_wan_transition_and_recovery() {
    let mut path = PathController::new(15, false, 60, false);
    for step in vectors()["transition"].as_array().unwrap() {
        let now = n(&step["t"]) * 1_000_000;
        let ms = step["ms"].as_f64().unwrap();
        let active = step["active"].as_bool().unwrap();
        assert!(path.sample(ms, now, active));
        if active {
            let pressure = Feedback {
                rtt_ms: ms,
                age_ms: step["age"].as_f64().unwrap(),
                loss: step["loss"].as_f64().unwrap(),
                thermal: n(&step["heat"]) as u8,
            };
            path.pressure(pressure, now);
        }
        let backlog = path.backlog(95., 3., 8.);
        assert_eq!(path.rtt.link == Link::Wan, step["wan"].as_bool().unwrap());
        assert_eq!(u64::from(path.kbps()), n(&step["rate"]));
        assert_eq!(u64::from(path.flight_limit()), n(&step["limit"]));
        assert_eq!(path.allows_refinement(), step["refine"].as_bool().unwrap());
        assert_eq!((backlog * 1000.).round() as u64, n(&step["backlogUS"]));
    }
}

#[test]
fn shared_v3_destination_pairing_and_expiry() {
    use nearview_core::p2p::{Destination, Invite};
    let root = vectors();
    let multi = &root["peerV4"];
    let row = &root["peerV3"];
    let code = multi["valid"].as_str().unwrap();
    let invitation = Invite::parse_at(code, n(&row["now"])).unwrap();
    let ordered = invitation.target().custom_relays();
    assert_eq!(ordered, multi["origins"].as_array().unwrap().as_slice());
    assert_eq!(invitation.code().as_str(), code);
    assert_eq!(invitation.target().saved(), multi["saved"]);
    assert!(Invite::parse_at(code, n(&row["expires"])).is_err());
    assert!(Destination::restore(&invitation.target().saved()).unwrap() == *invitation.target());
    let now = n(&row["now"]);
    let expiry = n(&row["expires"]);
    for fixture in row["valid"].as_array().unwrap() {
        let code = fixture["valid"].as_str().unwrap();
        let offer = Invite::parse_at(code, now).unwrap();
        assert_eq!(offer.code().as_str(), code);
        assert_eq!(offer.expires(), expiry);
        assert!(Invite::parse_at(code, expiry).is_err());
        let dest = offer.target();
        assert_eq!(dest.id().as_bytes().as_slice(), bytes(&row["publicKey"]));
        assert_eq!(dest.fingerprint().display(), row["fingerprint"]);
        assert_eq!(dest.has_lan(), fixture["lan"] != "");
        assert_eq!(dest.has_relay(), fixture["relay"] != "");
        assert_eq!(dest.saved(), fixture["saved"]);
        assert!(Destination::restore(&dest.saved()).unwrap() == *dest);
        assert!(Destination::restore(code).is_err());
    }
    for invalid in row["invalid"].as_array().unwrap() {
        assert!(Invite::parse_at(invalid.as_str().unwrap(), now).is_err());
    }
}
