use nearview_core::{
    abr::{Budget, Capture, Feedback, Link, Pacer, PathController, PathEstimator, Reason},
    ice::{Event, IcePlan, State},
    input::{Action, Control, Cutoff, Ledger, Sender},
    media::{AudioClock, Config, Continuity, Decision, Latest, Picture},
    wire::{capability as cap, Geometry, Kind, Packet, Revision},
    Error,
};

fn grant(token: u64) -> Packet {
    Packet::new(
        Kind::Grant,
        42,
        7,
        [token.to_be_bytes(), 2_u64.to_be_bytes()].concat(),
    )
    .unwrap()
}
fn down(k: u16) -> Action {
    Action::Change(Control::Key(k), true)
}
fn up(k: u16) -> Action {
    Action::Change(Control::Key(k), false)
}
#[test]
fn all_action_bodies_roundtrip_and_reject_other_grants_and_geometries() {
    let actions = [
        down(4),
        up(225),
        Action::Change(Control::Button(2), false),
        Action::Text("é 中文 🖱️".into()),
        Action::Absolute(1_000_000, 0),
        Action::Relative(-64, 1024),
        Action::Scroll(0, -32),
    ];
    for action in actions {
        let p = action.packet(42, 18, 2, 1).unwrap();
        assert!(Action::decode(&p, 18, 2).unwrap() == action);
        assert!(Action::decode(&p, 18, 3).is_err());
        assert!(Action::decode(&p, 17, 2).is_err());
        let mut extra = p.clone();
        extra.body.push(1);
        assert!(Action::decode(&extra, 18, 2).is_err());
        let mut other = p;
        other.kind = if other.kind == Kind::Input {
            Kind::Motion
        } else {
            Kind::Input
        };
        assert!(Action::decode(&other, 18, 2).is_err());
    }
    for bad in [
        down(57),
        down(70),
        down(232),
        Action::Text("\u{80}".into()),
        Action::Text("©".repeat(513)),
        Action::Absolute(0, 1_000_001),
        Action::Scroll(-1 - (1 << 42), 0),
    ] {
        assert!(bad.packet(42, 18, 2, 1).is_err());
    }
}
#[test]
fn grant_heartbeat_revoke_and_monotone_event_ids() {
    let mut s = Sender::new(42, 2).unwrap();
    let challenge = Packet::new(Kind::Challenge, 42, 70, 15_u64.to_be_bytes()).unwrap();
    assert!(s.receive(&challenge).unwrap().is_none());
    assert_eq!(s.batch(&[down(4)]), Err(Error::ViewOnly));
    s.receive(&grant(18)).unwrap();
    assert!(s.receive(&grant(19)).is_err());
    let response = s.receive(&challenge).unwrap().unwrap();
    assert_eq!(
        response,
        Packet::new(Kind::Heartbeat, 42, 70, challenge.body.clone()).unwrap()
    );
    assert!(s.receive(&challenge).unwrap().is_none());
    assert_eq!(s.batch(&[down(4)]).unwrap()[0].id, 1);
    s.receive(&Packet::new(Kind::Revoke, 42, 7, 19_u64.to_be_bytes()).unwrap())
        .unwrap();
    assert!(s.interactive());
    s.receive(&Packet::new(Kind::Revoke, 42, 7, 18_u64.to_be_bytes()).unwrap())
        .unwrap();
    assert!(!s.interactive() && s.held().is_empty());
    s.receive(&grant(20)).unwrap();
    assert_eq!(s.batch(&[down(4)]).unwrap()[0].id, 2);
    assert_eq!(s.change_geometry(3).unwrap(), [Control::Key(4)]);
    assert!(!s.interactive());
    assert!(s.receive(&grant(21)).is_err());
}
#[test]
fn partial_shortcuts_are_rejected_and_sticky_modifiers_keep_their_owner() {
    let mut s = Sender::new(42, 2).unwrap();
    s.receive(&grant(17)).unwrap();
    assert!(s.batch(&[down(4), up(5)]).is_err());
    assert!(s.held().is_empty());
    s.batch(&[down(224)]).unwrap();
    assert!(s.batch(&[down(224)]).is_err());
    assert!(s.chord(&[225, 6]).is_err());
    assert!(s.chord(&[224, 224, 6]).is_err());
    assert!(s.batch(&[Action::Text("p".into())]).is_err());
    let sent = s.chord(&[224, 225, 6]).unwrap();
    assert_eq!(sent.len(), 4);
    for (i, action) in [down(225), down(6), up(6), up(225)].into_iter().enumerate() {
        assert_eq!(sent[i], action.packet(42, 17, 2, 2 + i as u64).unwrap());
    }
    assert_eq!(s.held(), [Control::Key(224)]);
    assert_eq!(
        s.release_held().unwrap(),
        vec![up(224).packet(42, 17, 2, 6).unwrap()]
    );
    assert!(s.held().is_empty());
}
#[test]
fn bounded_ledger_releases_on_every_cutoff() {
    for why in [
        Cutoff::Background,
        Cutoff::Disconnect,
        Cutoff::HostStop,
        Cutoff::ScreenLock,
        Cutoff::SendFailed,
        Cutoff::Geometry,
        Cutoff::Revoke,
    ] {
        let mut s = Sender::new(42, 2).unwrap();
        s.receive(&grant(18)).unwrap();
        s.batch(&(4..36).map(down).collect::<Vec<_>>()).unwrap();
        assert!(s.batch(&[down(36)]).is_err());
        let list = s.cutoff(why);
        assert_eq!(list, (4..36).rev().map(Control::Key).collect::<Vec<_>>());
        assert!(!s.interactive() && s.held().is_empty());
        assert!(s.cutoff(why).is_empty());
    }
}
#[test]
fn cumulative_motion_has_independent_bounded_channels() {
    let mut l = Ledger::default();
    l.apply(&Action::Relative(1 << 20, -20)).unwrap();
    l.apply(&Action::Relative(1 << 21, 0)).unwrap();
    assert!(l.apply(&Action::Scroll(1 << 21, 0)).is_err());
    assert!(l.apply(&Action::Relative(i64::MIN, 0)).is_err());
    assert!(l.apply(&Action::Relative(0, 0)).is_err());
    l.cutoff(Cutoff::Revoke);
    l.apply(&Action::Relative(0, 0)).unwrap();
}
#[test]
fn rolling_minimum_route_hysteresis_and_immutable_overlay() {
    let mut p = PathEstimator::new(false, false);
    for bad in [f64::NAN, f64::INFINITY, 0., -1., 30_001.] {
        assert!(!p.record(bad, 0));
    }
    p.record(3., 1);
    assert_eq!(p.link, Link::Lan);
    for i in 1..=8 {
        p.record(35., i * 200_000_000);
    }
    assert_eq!(p.link, Link::Wan);
    assert!(!p.record(1., 1));
    assert_eq!(p.minimum, 3.);
    p.record(4., 23_000_000_000);
    assert_eq!((p.smoothed, p.minimum, p.jitter), (4., 4., 0.));
    p.record(4., 25_000_000_000);
    assert_eq!(p.link, Link::Lan);
    let mut overlay = PathEstimator::new(true, false);
    let mut loopback = PathEstimator::new(false, true);
    for i in 1..40 {
        overlay.record(2., i * 1_000_000_000);
        loopback.record(80., i * 1_000_000_000);
    }
    assert_eq!(overlay.link, Link::Wan);
    assert_eq!(loopback.link, Link::Lan);
}
#[test]
fn pressure_changes_rate_without_reusing_a_stale_rtt() {
    let mut p = PathController::new(20, true, 60, false);
    p.sample(80., 0, true);
    p.pressure(
        Feedback {
            age_ms: 40.,
            ..Default::default()
        },
        100_000_000,
    );
    assert_eq!(p.kbps(), 2625);
    p.pressure(
        Feedback {
            thermal: 3,
            ..Default::default()
        },
        101_000_000,
    );
    assert_eq!(p.kbps(), 2625);
    for i in 2..30 {
        p.sample(80., i * 100_000_000, false);
    }
    assert_eq!(p.kbps(), 2625);
    p.sample(80., 4_000_000_000, true);
    p.sample(80., 4_500_000_000, true);
    assert!(p.kbps() > 2625);
    assert_eq!(p.backlog(100., 10., 15.), 20.);
    let mut lan = PathController::new(20, false, 60, false);
    lan.pressure(
        Feedback {
            thermal: 3,
            ..Default::default()
        },
        0,
    );
    assert_eq!(lan.kbps(), 10_000);
    lan.pressure(Feedback::default(), 300_000_000);
    lan.pressure(Feedback::default(), 5_300_000_000);
    assert_eq!(lan.kbps(), 15_000);
}
#[test]
fn burst_headroom_refinements_and_newest_frame_priority() {
    let mut p = PathController::new(15, true, 60, false);
    let mut pacer = Pacer::default();
    let b = p.budget().unwrap();
    assert!(!b.admits(0, 0) && !b.admits(54_000, 1) && b.admits(54_000, 0));
    let job = Capture {
        frame: 2,
        newest: 2,
        applied_wan: true,
        ..Default::default()
    };
    assert!(p.permits(job, &mut pacer, 0));
    for bad in [
        Capture { newest: 3, ..job },
        Capture {
            writing: true,
            ..job
        },
        Capture { pending: 5, ..job },
        Capture {
            queue_ms: 35.,
            ..job
        },
        Capture {
            needs_sync: true,
            pending: 1,
            ..job
        },
        Capture {
            reason: Reason::Refine,
            applied_wan: false,
            ..job
        },
    ] {
        assert!(!p.permits(bad, &mut pacer, 0));
    }
    assert!(pacer.charge(b.picture_bytes(), b, 0, true));
    assert!(!pacer.available(b, 99_999_999, true));
    assert!(!pacer.charge(1, b, 12_345, false));
    assert_eq!(pacer.remaining(b, 100_000_000), b.window_bytes());
    assert!(pacer.available(b, 120_000_000, true));
    p.sample(20., 1, true);
    p.sample(240., 100_000_000, true);
    assert!(!p.allows_refinement());
    assert_eq!(p.flight_limit(), 1);
    assert_eq!(Budget::new(20).kbps(), 1200);
    assert_eq!(Budget::new(u32::MAX).kbps(), 14000);
}

#[test]
fn structural_codec_configuration_rejects_unsupported_video() {
    let view = Geometry::new(3, 1920, 1080).unwrap();
    let mut config = vec![1, 0, 7, 128, 4, 56, 60, 15, 1, 1];
    config.extend_from_slice(&[0, 4, 0x67, 100, 0, 42, 0, 3, 0x68, 1, 2]);
    let c = Config::decode(&config, view, cap::CURRENT).unwrap();
    assert_eq!(
        c.codec_data(),
        (
            vec![0, 0, 0, 1, 0x67, 100, 0, 42],
            vec![0, 0, 0, 1, 0x68, 1, 2]
        )
    );
    assert!(Config::decode(&config, view, cap::REQUIRED).is_err());
    for (index, value) in [
        (0, 2),
        (1, 10),
        (4, 0),
        (6, 24),
        (7, 1),
        (8, 2),
        (9, 0),
        (10, 128),
        (12, 0x68),
        (13, 101),
        (15, 41),
        (18, 0x67),
    ] {
        let mut bad = config.clone();
        bad[index] = value;
        assert!(Config::decode(&bad, view, cap::CURRENT).is_err());
    }
    let mut hevc = vec![1, 2, 7, 128, 4, 56, 60, 15, 0, 1];
    for tag in [32, 33, 34] {
        hevc.extend_from_slice(&[0, 3, tag << 1, 1, 2]);
    }
    let c = Config::decode(&hevc, view, cap::CURRENT).unwrap();
    assert!(c.hevc());
    assert_eq!(c.codec_data().0.len(), 21);
    assert!(c.codec_data().1.is_empty());
    assert!(Config::decode(&hevc, view, cap::REQUIRED).is_err());
}
#[test]
fn picture_nal_types_lengths_and_sync_flags_must_agree() {
    let picture = |kind: Kind, sync: u8, nal: &[u8]| {
        let mut bytes = Vec::new();
        if kind == Kind::TimedPicture {
            bytes.extend_from_slice(&9_u64.to_be_bytes());
        }
        bytes.extend_from_slice(&3_u64.to_be_bytes());
        bytes.push(sync);
        bytes.extend_from_slice(&(nal.len() as u32).to_be_bytes());
        bytes.extend_from_slice(nal);
        Packet::new(kind, 1, 5, bytes).unwrap()
    };
    let h264 = Picture::decode(picture(Kind::Picture, 1, &[0x65, 42]), false, false).unwrap();
    assert_eq!(h264.annex_b, [0, 0, 0, 1, 0x65, 42]);
    let hevc = Picture::decode(picture(Kind::TimedPicture, 1, &[38, 1]), true, true).unwrap();
    assert_eq!(hevc.source_ns, Some(9));
    assert!(Picture::decode(picture(Kind::Picture, 0, &[0x65, 42]), false, false).is_err());
    for tag in [0u8, 6, 7, 8, 15, 0x80 | 5] {
        assert!(Picture::decode(picture(Kind::Picture, 0, &[tag, 42]), false, false).is_err());
    }
    let mut truncated = picture(Kind::Picture, 1, &[0x65, 42]);
    truncated.body.pop();
    assert!(Picture::decode(truncated, false, false).is_err());
}
#[test]
fn decoder_waits_for_a_real_idr_after_a_missing_reference() {
    let mut gate = Continuity::default();
    assert_eq!(gate.receive(1, false, 1), Decision::RequestIdr);
    assert_eq!(gate.receive(2, false, 10), Decision::Skip);
    assert_eq!(gate.receive(3, true, 12), Decision::Decode);
    assert_eq!(gate.receive(4, false, 13), Decision::Decode);
    assert_eq!(gate.receive(6, false, 20), Decision::Skip);
    assert_eq!(gate.receive(7, false, 250_000_001), Decision::RequestIdr);
    assert_eq!(gate.receive(8, true, 250_000_002), Decision::Decode);
    gate.invalidate();
    assert_eq!(gate.receive(9, false, 250_000_003), Decision::Skip);
    assert_eq!(gate.receive(9, true, 250_000_004), Decision::Skip);
    let mut last = Latest::default();
    assert!(last.submit(1, "one"));
    assert!(last.submit(3, "new"));
    assert!(!last.submit(2, "old"));
    assert_eq!(last.take(), Some("new"));
    assert_eq!(last.take(), None);
    assert_eq!(last.drops(), 2);
}
#[test]
fn opus_clock_handles_gaps_and_rejects_stale_wan_bursts() {
    let packet = |id, stamp: u64| {
        Packet::new(
            Kind::Opus,
            4,
            id,
            [stamp.to_be_bytes().as_slice(), &[1]].concat(),
        )
        .unwrap()
    };
    let mut clock = AudioClock::default();
    assert!(
        !clock
            .accept(packet(1, 10), 1000, true)
            .unwrap()
            .unwrap()
            .reset
    );
    assert!(clock
        .accept(packet(2, 20), 40_001_011, true)
        .unwrap()
        .is_none());
    assert!(
        clock
            .accept(packet(3, 30), 1020, true)
            .unwrap()
            .unwrap()
            .reset
    );
    assert!(
        clock
            .accept(packet(5, 40), 1030, true)
            .unwrap()
            .unwrap()
            .reset
    );
    assert!(clock.accept(packet(5, 40), 1031, true).is_err());
    assert!(clock.accept(packet(6, 39), 1032, true).is_err());
}
#[test]
fn direct_ice_requires_opt_in_v3_and_an_authenticated_nomination() {
    let mut plan = IcePlan::default();
    assert!(plan.start(Revision::V2, u16::MAX, true, 3, 0).is_err());
    assert!(plan.start(Revision::V3, cap::CURRENT, true, 3, 0).is_err());
    assert!(plan.start(Revision::V3, u16::MAX, false, 3, 0).is_err());
    for missing in [cap::SESSION, cap::H264, cap::BT709] {
        assert!(plan.start(Revision::V3, !missing, true, 3, 0).is_err());
    }
    assert_eq!(plan.state(), State::Disabled);
    plan.start(Revision::V3, u16::MAX, true, 3, 0).unwrap();
    for (i, (event, state)) in [
        (
            Event::Candidates {
                local: 1,
                remote: 4,
            },
            State::Checking,
        ),
        (
            Event::VerifiedChecks {
                local: 1,
                remote: 4,
            },
            State::Nominated,
        ),
        (Event::PinnedHandshake, State::Connected),
        (Event::Consent { check: 1 }, State::Connected),
        (Event::Stop, State::Stopped),
    ]
    .into_iter()
    .enumerate()
    {
        assert_eq!(plan.advance(3, event, 1 + i as u64), Ok(state));
    }
    assert!(plan.advance(3, Event::Consent { check: 1 }, 10).is_err());
}
#[test]
fn ice_never_falls_through_on_changed_share_route_timeout_or_pair() {
    for (id, event, at) in [
        (4, Event::Tick, 2),
        (3, Event::NetworkChange, 2),
        (3, Event::PinnedHandshake, 2),
        (3, Event::Tick, 8_000_000_001),
        (3, Event::Tick, 0),
        (
            3,
            Event::VerifiedChecks {
                local: 9,
                remote: 2,
            },
            32,
        ),
    ] {
        let mut p = IcePlan::default();
        p.start(Revision::V3, u16::MAX, true, 3, 0).unwrap();
        p.advance(
            3,
            Event::Candidates {
                local: 1,
                remote: 2,
            },
            1,
        )
        .unwrap();
        assert!(p.advance(id, event, at).is_err());
        assert_eq!(p.state(), State::Failed);
    }
}

#[test]
fn direct_consent_requires_fresh_responses_and_an_unexpired_pair() {
    fn advance(to: State) -> IcePlan {
        let mut plan = IcePlan::default();
        plan.start(Revision::V3, u16::MAX, true, 42, 1).unwrap();
        for (i, event) in [
            Event::Candidates {
                local: 5,
                remote: 8,
            },
            Event::VerifiedChecks {
                local: 5,
                remote: 8,
            },
            Event::PinnedHandshake,
        ]
        .into_iter()
        .enumerate()
        {
            if plan.state() == to {
                break;
            }
            plan.advance(42, event, 2 + i as u64).unwrap();
        }
        assert_eq!(plan.state(), to);
        plan
    }
    for (state, deadline) in [
        (State::Gathering, 5_000_000_001),
        (State::Checking, 8_000_000_002),
        (State::Nominated, 6_000_000_003),
        (State::Connected, 15_000_000_004),
    ] {
        let mut p = advance(state);
        assert_eq!(p.advance(42, Event::Tick, deadline - 1), Ok(state));
        assert_eq!(
            p.advance(42, Event::Tick, deadline),
            Err(nearview_core::Error::Timeout)
        );
        assert_eq!(p.state(), State::Failed);
        assert!(p
            .advance(42, Event::Consent { check: 1 }, deadline + 1)
            .is_err());
    }
    for duplicate in [0, 1, 2] {
        let mut p = advance(State::Connected);
        assert_eq!(
            p.advance(42, Event::Consent { check: 2 }, 14_000_000_004),
            Ok(State::Connected)
        );
        assert_eq!(
            p.advance(42, Event::Tick, 15_000_000_004),
            Ok(State::Connected)
        );
        assert!(p
            .advance(42, Event::Consent { check: duplicate }, 16_000_000_000)
            .is_err());
        assert_eq!(p.state(), State::Failed);
    }
}
