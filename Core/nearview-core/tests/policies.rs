use nearview_core::{
    abr::{Budget, Capture, Feedback, Link, Pacer, PathController, PathEstimator, Reason},
    input::{Action, Control, Cutoff, Ledger, Sender},
    media::{AudioClock, Config, Continuity, Decision, Latest, Picture},
    wire::{capability as cap, Geometry, Kind, Packet},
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
fn cellular_jitter_preserves_detail_but_a_queue_cuts_promptly() {
    let mut state: u64 = 731;
    let mut path = PathController::new(20, true, 60, false);
    for i in 0..300 {
        state = state
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        let ms = 20. + ((state >> 32) % 51) as f64;
        let now = i * 100_000_000;
        path.sample(ms, now, true);
        assert!(path.kbps() >= 7000 && path.allows_refinement());
        // Two frames still awaiting ACK must not permanently veto probing.
        assert!(path.can_send(path.kbps() * 2_000 / (8 * 60)));
        let budget = path.budget().unwrap();
        let mut pacer = Pacer::default();
        let job = Capture {
            reason: Reason::Refine,
            frame: i + 1,
            newest: i + 1,
            applied_wan: true,
            ..Default::default()
        };
        let still = now + 180_000_000;
        assert!(path.permits(job, &mut pacer, still));
        assert!(pacer.charge(budget.refinement_bytes(), budget, still, false));
        assert!(budget.duration_ns(budget.refinement_bytes()) <= 60_000_000);
    }
    assert_eq!(path.kbps(), 20_000);
    let before = path.kbps();
    path.sample(220., 30_000_000_000, true);
    for i in 0..10 {
        path.pressure(Feedback::default(), 30_000_000_000 + i * 1_000_000);
    }
    assert_eq!(path.kbps(), before);
    for i in 1..=8 {
        path.sample(220., 30_000_000_000 + i * 100_000_000, true);
        if i == 1 {
            assert!(path.kbps() < before && !path.allows_refinement());
        }
    }
    assert!(path.kbps() <= 2500 && path.flight_limit() == 1);
    for i in 1..=100 {
        path.sample(24., 31_000_000_000 + i * 100_000_000, true);
    }
    assert!(path.kbps() >= 7000 && path.allows_refinement());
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
    assert_eq!(p.kbps(), 3500);
    p.pressure(
        Feedback {
            thermal: 3,
            ..Default::default()
        },
        101_000_000,
    );
    assert_eq!(p.kbps(), 3500);
    for i in 2..30 {
        p.sample(80., i * 100_000_000, false);
    }
    assert_eq!(p.kbps(), 3500);
    p.sample(80., 4_000_000_000, true);
    p.sample(80., 4_500_000_000, true);
    assert!(p.kbps() > 3500);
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
    assert!(!b.admits(0, 0) && !b.admits(62_000, 1) && b.admits(62_000, 0));
    let job = Capture {
        frame: 2,
        newest: 2,
        applied_wan: true,
        ..Default::default()
    };
    assert!(p.permits(job, &mut pacer, 0));
    let mut lan = PathController::new(20, false, 60, false);
    assert_eq!(lan.send_limit(), 2);
    assert!(!lan.permits(Capture { pending: 2, ..job }, &mut pacer, 0));
    for bad in [
        Capture { newest: 3, ..job },
        Capture {
            writing: true,
            ..job
        },
        Capture { pending: 5, ..job },
        Capture { pending: 2, ..job },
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
    assert!(p.allows_refinement());
    p.sample(240., 200_000_000, true);
    assert!(!p.allows_refinement());
    assert_eq!(p.flight_limit(), 1);
    assert_eq!(Budget::new(20).kbps(), 1200);
    assert_eq!(Budget::new(u32::MAX).kbps(), 20_000);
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

fn opus_at(clock: &mut AudioClock, id: u64, source_ms: u64, arrive_ns: u64) -> Option<bool> {
    let stamp = ((source_ms + 1000) * 1_000_000).to_be_bytes();
    let packet = Packet::new(Kind::Opus, 4, id, [stamp.as_slice(), &[1]].concat()).unwrap();
    clock
        .accept(packet, arrive_ns, true)
        .unwrap()
        .map(|block| block.reset)
}

#[test]
fn opus_clock_recovers_a_paced_slower_path_without_replaying_old_bursts() {
    let mut clock = AudioClock::default();
    assert_eq!(opus_at(&mut clock, 1, 10, 10_000_000), Some(false));
    // The first six are late. Six regular intervals establish the new path.
    for id in 2..8 {
        assert_eq!(
            opus_at(&mut clock, id, id * 10, (id * 10 + 95) * 1_000_000),
            None
        );
    }
    assert_eq!(opus_at(&mut clock, 8, 80, 175_000_000), Some(true));
    assert_eq!(opus_at(&mut clock, 9, 90, 185_000_000), Some(false));
    // A reliable backlog arriving in a burst must never move the floor up.
    for id in 10..23 {
        assert_eq!(
            opus_at(&mut clock, id, id * 10, 400_000_000 + id * 10_000),
            None
        );
    }
    assert_eq!(opus_at(&mut clock, 23, 320, 415_000_000), Some(true));
    assert_eq!(opus_at(&mut clock, 24, 330, 425_000_000), Some(false));
}

#[test]
fn opus_clock_tolerates_clock_skew_and_resets_after_silence() {
    let mut clock = AudioClock::default();
    for id in 1..=5000 {
        assert_eq!(
            opus_at(&mut clock, id, id * 10, id * 10_010_000),
            Some(false)
        );
    }
    assert_eq!(
        opus_at(&mut clock, 5001, 50_250, 50_300_000_000),
        Some(true)
    );
}

#[test]
fn one_approval_five_pauses_and_no_resurrection() {
    use nearview_core::{approval::InteractiveLease, pairing::Pin};
    let pin = Pin::certificate(b"approved viewer");
    let mut lease = InteractiveLease::default();
    let mut viewer = Sender::new(42, 2).unwrap();
    assert!(!lease.set_paused(7, pin, false));
    assert_eq!(viewer.set_input_enabled(true), Err(Error::ViewOnly));
    assert!(lease.remember(7, pin));
    viewer.receive(&grant(20)).unwrap();
    for i in 1..=5 {
        viewer
            .batch(&[down(227), Action::Change(Control::Button(1), true)])
            .unwrap();
        assert_eq!(viewer.held().len(), 2);
        let pause = viewer.set_input_enabled(false).unwrap();
        assert!(lease.set_paused(7, pin, true));
        assert!(lease.paused() && lease.permits(7, pin));
        assert!(viewer.authorized() && !viewer.interactive() && viewer.held().is_empty());
        assert_eq!(viewer.batch(&[down(4)]), Err(Error::ViewOnly));
        assert_eq!(viewer.delta(1., 0., false), Err(Error::ViewOnly));
        assert!(viewer
            .receive(&Packet::new(Kind::Challenge, 42, i, 19u64.to_be_bytes()).unwrap())
            .unwrap()
            .is_some());
        let resume = viewer.set_input_enabled(true).unwrap();
        assert!(lease.set_paused(7, pin, false));
        assert!(viewer.interactive() && lease.permits(7, pin) && !lease.paused());
        assert!(resume.id > pause.id && pause.kind == Kind::ViewerInput);
        assert_eq!(&pause.body[..16], &grant(20).body);
        assert_eq!((pause.body[16], resume.body[16]), (0, 1));
    }
    viewer.set_input_enabled(false).unwrap();
    viewer
        .receive(&Packet::new(Kind::Revoke, 42, 9, 20u64.to_be_bytes()).unwrap())
        .unwrap();
    lease.forget();
    assert!(!lease.set_paused(7, pin, false));
    assert_eq!(viewer.set_input_enabled(true), Err(Error::ViewOnly));
    assert!(lease.remember(7, pin));
    let mut paused = grant(21);
    paused.kind = Kind::PausedGrant;
    viewer.receive(&paused).unwrap();
    assert!(viewer.authorized() && !viewer.interactive());
    viewer.cutoff(Cutoff::HostStop);
    lease.finish();
    assert!(!lease.remember(7, pin));
    assert_eq!(viewer.set_input_enabled(true), Err(Error::ViewOnly));
}

#[test]
fn move_wire_is_bounded_sequenced_and_falls_back_to_stream() {
    use nearview_core::pipeline::{Movement, Newest, Sample};
    let mut newest = Newest::default();
    for (id, keep) in [(1, true), (3, true), (2, false), (3, false), (6, true)] {
        let p = Action::Relative(-200, 310).packet(1, 5, 1, id).unwrap();
        let m = Movement::from_motion(&p, 0).unwrap();
        let bytes = m.wire();
        assert!(bytes.len() < 32 && Movement::decode(&bytes).unwrap() == m);
        assert_eq!(newest.accept(&bytes), keep);
        for i in 0..bytes.len() {
            assert!(Movement::decode(&bytes[..i]).is_err());
        }
    }
    for action in [
        Action::Scroll(12, 0),
        down(4),
        up(4),
        Action::Relative(i64::from(i32::MAX) + 1, 0),
    ] {
        assert!(Movement::from_motion(&action.packet(1, 5, 1, 8).unwrap(), 5).is_none());
    }
    let report = Sample {
        queue: 1,
        stage_us: 4000,
        pointer_hz: 60,
        ..Sample::default()
    };
    assert_eq!(Sample::decode(&report.wire()).unwrap(), report);
    let mut bad = report.wire();
    bad[2] = 3;
    assert!(Sample::decode(&bad).is_err());
}

/// The same 60 Hz captures, 50 ms round trip and application ACK times must
/// produce an identical admission schedule under all three input patterns.
#[test]
fn input_independent_video_schedule() {
    use nearview_core::{
        pipeline::{Movement, Newest},
        quality::Preset,
    };
    let run = |approved: bool, moving: bool| {
        let mut sender = Sender::new(42, 2).unwrap();
        let mut host = Newest::default();
        let mut path = PathController::new(7, true, 60, false);
        let mut pacer = Pacer::default();
        let mut flight = Vec::new();
        let mut schedule = Vec::new();
        let mut datagrams = 0;
        for tick in 1..=180 {
            let now = tick * 1_000_000_000_u64 / 60;
            if tick == 31 && approved {
                sender.receive(&grant(20)).unwrap();
            }
            if sender.interactive() {
                for packet in sender
                    .delta(if moving { 1. } else { 0. }, 0., false)
                    .unwrap()
                {
                    let point = Movement::from_motion(&packet, 0).unwrap();
                    datagrams += 1;
                    if datagrams % 5 != 0 {
                        assert!(host.accept(&point.wire()));
                    }
                }
            }
            flight.retain(|&until| until > now);
            if tick % 6 == 1 {
                path.sample(50., now, true);
            }
            let capture = Capture {
                frame: tick,
                newest: tick,
                applied_wan: true,
                pending: flight.len() as u32,
                in_flight: flight.len() as u32 * 9000,
                needs_sync: tick == 1,
                ..Default::default()
            };
            if path.permits(capture, &mut pacer, now) {
                let budget = path.budget().unwrap();
                assert!(pacer.charge(9000, budget, now, capture.needs_sync));
                let until = now + budget.duration_ns(9000) + 50_000_000;
                flight.push(until);
                assert!(flight.len() <= 2);
                assert_eq!(budget.kbps(), 7000);
                schedule.push((tick, until, flight.len(), capture.needs_sync, budget.kbps()));
            }
        }
        assert_eq!(datagrams, if moving { 150 } else { 0 });
        assert_eq!(schedule.iter().filter(|s| s.3).count(), 1);
        assert!(schedule.len() > 60);
        assert_eq!(Preset::SharpText.fitted(2476, 1600).unwrap(), (2476, 1600));
        schedule
    };
    let view = run(false, false);
    assert_eq!(run(true, false), view);
    assert_eq!(run(true, true), view);
}
