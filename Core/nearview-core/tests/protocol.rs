use nearview_core::{
    pairing::{canonical, overlay, Gate, Invitation, Pin, PORT},
    transport::{Identity, Review},
    wire::{
        capability as cap, Channel, Framer, Geometry, Header, Kind, Packet, Revision, Sender,
        HEADER, MAX_READ,
    },
    Error,
};
use std::sync::Arc;

#[test]
fn all_kinds_have_direction_channel_and_exact_bounds() {
    for raw in 1..=41 {
        let kind = Kind::try_from(raw).unwrap();
        let feedback = matches!(raw, 6 | 7 | 10..=16 | 18 | 19 | 24 | 27 | 30..=35 | 37..=41);
        assert_eq!(kind.feedback(), feedback);
        let channel = match raw {
            22 | 23 => Channel::Audio,
            28 => Channel::Feedback,
            _ if feedback => Channel::Feedback,
            _ => Channel::Primary,
        };
        assert_eq!(kind.channel(true), channel);
        let viewer = matches!(raw,1|5|6|8|9|12..=15|18|22|24..=29|31|33|35|37..=39);
        let host = matches!(raw,2..=4|7|9..=11|16|17|19..=21|23..=32|34|36|39..=41);
        assert_eq!(kind.from(Sender::Viewer), viewer);
        assert_eq!(kind.from(Sender::Host), host);
        let range = kind.size();
        let mut header = [0; HEADER];
        header[..5].copy_from_slice(b"NVW1\x01");
        header[5] = raw;
        header[15] = 1;
        header[23] = 1;
        for size in [
            *range.start(),
            *range.end(),
            range.end() + 1,
            u32::MAX as usize,
            range.start().saturating_sub(1),
        ] {
            header[24..].copy_from_slice(&(size as u32).to_be_bytes());
            assert_eq!(Header::parse(&header).is_ok(), range.contains(&size));
        }
    }
    assert!(Kind::try_from(0).is_err());
    assert!(Kind::try_from(42).is_err());
}

#[test]
fn full_resolution_requires_a_quality_response_after_the_handshake() {
    let large = Geometry::new(77, 2560, 1600).unwrap();
    let caps = cap::REQUIRED | cap::REFINE | cap::SESSION;
    assert!(Revision::V2.reply(123, large, caps).is_err());
    let mut body = large.encode().unwrap();
    body.extend_from_slice(&caps.to_be_bytes());
    let packet = Packet::new(Kind::Accepted, 123, 1, body).unwrap();
    assert!(Revision::V2.parse_reply(&packet, caps).is_err());
}

#[test]
fn framing_rejects_malformed_before_body_and_never_resynchronizes() {
    let accepted = Revision::V2
        .reply(1, Geometry::new(2, 1280, 720).unwrap(), cap::REQUIRED)
        .unwrap();
    let data = accepted.encode().unwrap();
    for (i, value) in [
        (0, 0),
        (4, 2),
        (5, 0),
        (6, 1),
        (7, 1),
        (15, 0),
        (23, 0),
        (24, 255),
    ] {
        let mut bad = data.clone();
        bad[i] = value;
        let mut framer = Framer::default();
        assert!(framer.push(&bad[..HEADER]).is_err());
        assert!(framer.push(&data).is_err());
        assert!(framer.finish().is_err());
    }
    let mut wrong = Framer::routed(Sender::Host, Channel::Feedback, true, 1);
    assert!(wrong.push(&data[..HEADER]).is_err());
    let mut different = Framer::routed(Sender::Host, Channel::Primary, true, 2);
    assert!(different.push(&data[..HEADER]).is_err());
    assert!(Framer::default().push(&vec![0; MAX_READ + 1]).is_err());
    let mut framer = Framer::default();
    assert!(framer.push(&data[..data.len() - 1]).unwrap().is_empty());
    assert!(framer.finish().is_err());
    assert!(Packet::decode(&[data.as_slice(), &[0]].concat()).is_err());
}

#[test]
fn coalesced_and_fragmented_frames_preserve_zero_length_and_max_payload() {
    let close = Packet::new(Kind::Close, 10, 1, []).unwrap();
    let body = vec![0xf1; *Kind::Picture.size().end()];
    let frame = Packet::new(Kind::Picture, 10, 57, body).unwrap();
    let data = [
        close.encode().unwrap(),
        frame.encode().unwrap(),
        close.encode().unwrap(),
    ]
    .concat();
    let mut framer = Framer::default();
    let mut result = Vec::new();
    for chunk in data.chunks(16383) {
        result.extend(framer.push(chunk).unwrap());
    }
    framer.finish().unwrap();
    assert_eq!(result, vec![close.clone(), frame, close]);
    for i in [0, 1, 2] {
        assert_eq!(
            Packet::new(Kind::Sharing, i, 2, [1; 8]),
            Err(Error::Malformed)
        );
    }
    assert_eq!(
        Packet::new(Kind::Echo, 1, 3, [0; 24]),
        Err(Error::Malformed)
    );
}

#[test]
fn revision_offers_select_only_declared_compatible_features() {
    let all = u16::MAX;
    for version in [Revision::V1, Revision::V2, Revision::V3] {
        assert_eq!(Revision::from_alpn(version.alpn()).unwrap(), version);
        let flags = version.offer(all);
        assert_eq!(flags, version.negotiate(flags, all, true, true).unwrap());
        let view = Geometry::new(44, 1920, 1080).unwrap();
        let reply = version.reply(5, view, flags).unwrap();
        assert_eq!(version.parse_reply(&reply, flags).unwrap(), (view, flags));
        assert!(version.negotiate(flags, cap::REQUIRED, true, true).is_err());
        assert!(version.capabilities(&[0, 0]).is_err());
        if version != Revision::V1 {
            assert!(version.parse_reply(&reply, cap::REQUIRED).is_err());
        }
    }
    assert_eq!(Revision::V1.offer(all), cap::LEGACY);
    assert_eq!(
        Revision::V2.capabilities(&all.to_be_bytes()).unwrap(),
        cap::CURRENT
    );
    assert!(Revision::V1.capabilities(&all.to_be_bytes()).is_err());
    assert_eq!(Revision::V3.offer(all), cap::CURRENT);
    assert!(Revision::from_alpn(b"nearview/pair/3").is_err());
    assert!(Revision::from_alpn(b"nearview/pair/1").is_err());
    assert!(Geometry::new(7, 1919, 1080).is_err());
    assert!(Geometry::new(7, 128, 62).is_err());
}

#[test]
fn endpoints_require_private_destinations_and_canonical_labels() {
    for n in [63, 64, 127, 128] {
        let name = format!("100.{n}.1.2");
        assert_eq!(canonical(&name).is_ok(), (64..128).contains(&n));
        assert_eq!(overlay(&name), (64..128).contains(&n));
    }
    assert!(overlay(&["computer", "ts", "net"].join(".")));
    assert!(!overlay("router.home.arpa"));
    assert_eq!(canonical("FC00:0::8").unwrap(), "fc00::8");
    assert_eq!(canonical("Study.LOCAL").unwrap(), "study.local");
    for invalid in [
        "127.0.0.1",
        "192.168.1.2:80",
        concat!("172.", "15.3.2"),
        "localhost",
        "a..lan",
        "1.lan.",
        "127.1",
        "fè.local",
        "a.local/b",
        "[fc00::8]",
        "fe80::1",
        "2001:db8::5",
        " ::1",
    ] {
        assert_eq!(canonical(invalid), Err(Error::Endpoint));
    }
    assert!(canonical(&format!("{}.local", "a".repeat(64))).is_err());
}

#[test]
fn pin_digest_display_and_redaction() {
    let pin = Pin::certificate(b"abc");
    assert_eq!(pin.display(), "BA78 16BF 8F01 CFEA 4141 40DE 5DAE 2223");
    assert_eq!(
        pin.display()
            .to_lowercase()
            .replace(' ', "-")
            .parse::<Pin>()
            .unwrap(),
        pin
    );
    assert!(!format!("{pin:?}").contains("BA78"));
    assert!(!pin.matches(b"abcd"));
    assert!("bad".parse::<Pin>().is_err());
}
#[test]
fn identity_roundtrip_preserves_key_pair_and_rejects_a_mismatched_key() {
    let a = Identity::generate().unwrap();
    let b = Identity::generate().unwrap();
    let record = a.record();
    assert_eq!(Identity::restore(&record).unwrap().pin(), a.pin());
    assert!(Identity::restore(&record[..record.len() - 1]).is_err());
    assert!(Identity::restore(&[record.to_vec(), vec![0]].concat()).is_err());
    let other = b.record();
    let split = |v: &[u8]| 3 + usize::from(u16::from_be_bytes([v[1], v[2]]));
    let mixed = [&record[..split(&record)], &other[split(&other)..]].concat();
    assert!(Identity::restore(&mixed).is_err());
}

#[test]
fn enrollment_replay_race_has_one_winner() {
    let host = Pin::certificate(b"host");
    let peer = Pin::certificate(b"viewer");
    let offer = Invitation::issue(vec!["desk.local".into()], PORT, host, 100).unwrap();
    let text = offer.compact();
    assert!(!format!("{offer:?}").contains(text.as_str()));
    assert!(Invitation::parse(&text, 99).is_err());
    assert!(Invitation::parse(&text, 220).is_err());
    assert!(offer.proof(host, 110).is_err());
    let proof = *offer.proof(peer, 120).unwrap();
    let gate = Arc::new(Gate::new(offer));
    assert!(gate.consume(peer, &[0; 32], 120).is_err());
    assert!(gate
        .consume(Pin::certificate(b"other"), &proof, 120)
        .is_err());
    let joiners: Vec<_> = (0..12)
        .map(|_| {
            let gate = gate.clone();
            std::thread::spawn(move || gate.consume(peer, &proof, 120))
        })
        .collect();
    assert_eq!(
        joiners
            .into_iter()
            .map(|j| j.join().unwrap())
            .filter(Result::is_ok)
            .count(),
        1
    );
}
#[test]
fn cancelled_review_and_unoffered_endpoint_cannot_open_a_socket() {
    let host = Pin::certificate(b"host");
    let id = Identity::generate().unwrap();
    let current = nearview_core::pairing::unix_time().unwrap();
    let offer = Invitation::issue(vec!["desk.local".into()], PORT, host, current).unwrap();
    let review = Review::parse(&offer.compact()).unwrap();
    review.cancel();
    assert!(review.approve(&id, "desk.local", host).is_err());
    let review = Review::parse(&offer.compact()).unwrap();
    assert!(review.approve(&id, "other.local", host).is_err());
    assert!(review.approve(&id, "desk.local", host).is_err());
}
