use nearview_core::{
    input::{Action, Control::*, Cutoff, Sender},
    pairing::HostPlatform::*,
    trackpad::{Direction::*, Operation::*, Phase::*, Trackpad::*, *},
    viewport::Point,
    wire::{Kind, Packet},
    Error,
};
use std::time::{Duration, Instant};
fn chord(keys: &[u16]) -> Vec<Operation> {
    keys.iter()
        .map(|&k| Edge(Key(k), true))
        .chain(keys.iter().rev().map(|&k| Edge(Key(k), false)))
        .collect()
}
#[test]
fn os_shortcuts_are_balanced_and_platform_specific() {
    for (host, g, keys) in [
        (Macos, SwitchSpace(Left), vec![224, 80]),
        (Macos, SwitchVirtualDesktop(Right), vec![224, 79]),
        (Macos, ShowAllWindows, vec![224, 82]),
        (Macos, AppExposeOrShowDesktop, vec![224, 81]),
        (Macos, ShowDesktop, vec![68]),
        (Macos, WindowsSearch, vec![227, 44]),
        (Windows, WindowsSearch, vec![227, 22]),
        (Windows, ShowAllWindows, vec![227, 43]),
        (Windows, AppExposeOrShowDesktop, vec![227, 7]),
        (Windows, ShowDesktop, vec![227, 7]),
        (Windows, SwitchVirtualDesktop(Left), vec![227, 224, 80]),
        (Windows, SwitchSpace(Right), vec![227, 224, 79]),
        (Windows, NotificationCenter, vec![227, 17]),
        (Windows, WindowsSnap(Snap::Left), vec![227, 80]),
        (Windows, WindowsSnap(Snap::Right), vec![227, 79]),
        (Windows, WindowsSnap(Snap::Maximize), vec![227, 82]),
        (Linux, SwitchVirtualDesktop(Left), vec![224, 226, 80]),
        (Linux, ShowDesktop, vec![227, 7]),
    ] {
        let mut mapper = Mapper::default();
        assert_eq!(mapper.apply(host, g).unwrap(), chord(&keys));
        assert!(mapper.held().is_empty());
        assert_eq!(Trackpad::decode(&g.encode().unwrap()), Ok(g));
    }
    let mut m = Mapper::default();
    assert_eq!(
        m.apply(Macos, NotificationCenter).unwrap(),
        [MacNotificationCenter]
    );
    assert!(m.apply(Macos, WindowsSnap(Snap::Left)).is_err());
    for host in [Macos, Windows, Linux] {
        for (g, key) in [(MiddleClick, 3), (SecondaryClick, 2)] {
            assert_eq!(
                m.apply(host, g).unwrap(),
                [Edge(Button(key), true), Edge(Button(key), false)]
            );
        }
    }
}

fn scroll(x: i32, y: i32, p: Phase, natural: bool) -> Trackpad {
    TrackpadScroll {
        dx_px: x,
        dy_px: y,
        phase: p,
        natural_scroll: natural,
    }
}
fn pinch(d: i32, p: Phase) -> Trackpad {
    TrackpadPinch {
        scale_delta: d,
        phase: p,
        velocity: 0,
    }
}
#[test]
fn fixed_point_scroll_zoom_and_bounded_coalescing() {
    let mut g = scroll(64, -128, Changed, true);
    assert!(g.merge(scroll(1, 7, Changed, true)));
    assert_eq!(g, scroll(65, -121, Changed, true));
    for next in [
        scroll(0, 0, Ended, true),
        scroll(1, 7, Changed, false),
        scroll(1, 7, Momentum, true),
        pinch(2, Changed),
        SecondaryClick,
    ] {
        assert!(!g.merge(next))
    }
    let mut zoom = pinch(5_000, Changed);
    assert!(zoom.merge(pinch(4_000, Changed)));
    assert!(!zoom.merge(pinch(-1, Changed)));
    assert_eq!(zoom, pinch(9_000, Changed));
    let mut m = Mapper::default();
    assert_eq!(
        m.apply(Macos, scroll(64, -128, Began, false)).unwrap(),
        [Pixels(-1., 2.)]
    );
    assert_eq!(
        m.apply(Macos, scroll(32, -16, Momentum, false)).unwrap(),
        [Pixels(-0.5, 0.25)]
    );
    m.apply(Macos, scroll(0, 0, Ended, false)).unwrap();
    assert_eq!(
        m.apply(Windows, scroll(-64 * 48, 64 * 48, Began, true))
            .unwrap(),
        [Wheel(120, 120)]
    );
    assert!(m
        .apply(Windows, scroll(16, 16, Changed, true))
        .unwrap()
        .is_empty());
    assert_eq!(
        m.apply(Windows, scroll(16, 16, Changed, true)).unwrap(),
        [Wheel(-1, 1)]
    );
    m.apply(Windows, scroll(0, 0, Cancelled, true)).unwrap();
    assert!(m.apply(Macos, pinch(95_000, Began)).unwrap().is_empty());
    assert_eq!(
        m.apply(Macos, pinch(21_000, Changed)).unwrap(),
        [MacZoom(true)]
    );
    assert!(m.apply(Macos, pinch(-490_000, Changed)).unwrap().is_empty());
    m.apply(Macos, pinch(0, Ended)).unwrap();
    assert!(m.apply(Macos, pinch(-95_000, Began)).unwrap().is_empty());
    m.apply(Macos, pinch(0, Cancelled)).unwrap();
    let mut m = Mapper::default();
    assert!(m.apply(Windows, pinch(32_000, Began)).unwrap().is_empty());
    assert_eq!(
        m.apply(Windows, pinch(83_000, Changed)).unwrap(),
        [Edge(Key(224), true), Wheel(0, 120), Edge(Key(224), false)]
    );
    assert!(m.held().is_empty());
}

#[test]
fn negotiated_only_and_strict_canonical_wire() {
    for old in [
        0,
        1,
        OFFER,
        OFFER + 4,
        nearview_core::pipeline::OFFER,
        nearview_core::pipeline::MIDDLE_BUTTON_REPLY | 1,
    ] {
        assert_eq!(platform(old), None)
    }
    assert_eq!(platform(OFFER | 1), Some(Macos));
    assert_eq!(platform(OFFER | 2), Some(Windows));
    assert_eq!(platform(OFFER | 3), Some(Linux));
    for g in [
        scroll(-1, 45, Momentum, true),
        pinch(123, Changed),
        MiddleClick,
        TapDrag(Cancelled),
        SwitchWindow(Left, Ended),
        NotificationCenter,
    ] {
        let mut wire = g.encode().unwrap();
        assert_eq!(Trackpad::decode(&wire), Ok(g));
        for n in 0..wire.len() {
            assert!(Trackpad::decode(&wire[..n]).is_err())
        }
        wire.push(0);
        assert!(Trackpad::decode(&wire).is_err());
        wire.pop();
        wire[1] += 1;
        assert!(Trackpad::decode(&wire).is_err());
    }
    for bad in [
        TapDrag(Momentum),
        pinch(1, Ended),
        pinch(i32::MIN, Began),
        scroll(1, i32::MAX, Changed, true),
    ] {
        assert!(bad.encode().is_err());
    }
}

fn sender() -> Sender {
    let mut s = Sender::new(1, 2).unwrap();
    assert!(matches!(
        s.trackpad(Some(Macos), SecondaryClick),
        Err(Error::ViewOnly)
    ));
    let mut grant = 3_u64.to_be_bytes().to_vec();
    grant.extend(2_u64.to_be_bytes());
    s.receive(&Packet::new(Kind::Grant, 1, 1, grant).unwrap())
        .unwrap();
    assert!(matches!(
        s.trackpad(None, SecondaryClick),
        Err(Error::Unsupported)
    ));
    s
}
#[test]
fn each_cutoff_and_interruption_releases_the_exact_owner() {
    for (host, g, owner) in [
        (Macos, TapDrag(Began), Button(1)),
        (Macos, SwitchWindow(Left, Began), Key(227)),
        (Windows, SwitchWindow(Right, Began), Key(226)),
    ] {
        for why in [
            Cutoff::Disconnect,
            Cutoff::HostStop,
            Cutoff::Background,
            Cutoff::Pause,
            Cutoff::Geometry,
            Cutoff::Revoke,
            Cutoff::ScreenLock,
            Cutoff::SendFailed,
        ] {
            let mut s = sender();
            let sent = s.trackpad(Some(host), g).unwrap();
            assert_eq!(Trackpad::decode(&sent[0].body[16..]), Ok(g));
            assert_eq!(s.held(), [owner]);
            assert!(s.batch(&[Action::Change(owner, false)]).is_err());
            assert_eq!(s.cutoff(why), [owner]);
            assert!(s.held().is_empty());
        }
        let mut s = sender();
        s.trackpad(Some(host), g).unwrap();
        let release = s.release_held().unwrap();
        assert_eq!(release.len(), 1);
        assert!(s.held().is_empty());
        s.trackpad(Some(host), g).unwrap();
        s.set_input_enabled(false).unwrap();
        assert!(s.held().is_empty());
        s.set_input_enabled(true).unwrap();
        assert!(s.trackpad(Some(host), TapDrag(Ended)).is_err());
        let mut m = Mapper::default();
        m.apply(host, g).unwrap();
        assert_eq!(m.held(), [owner]);
        assert!(m.apply(host, MiddleClick).is_err());
        if owner != Button(1) {
            assert_eq!(
                m.apply(host, SwitchWindow(Left, Changed)).unwrap(),
                chord(&[225, 43])
            );
            assert_eq!(
                m.apply(host, SwitchWindow(Right, Changed)).unwrap(),
                chord(&[43])
            );
        }
        let release = m.apply(host, m.cancel().unwrap()).unwrap();
        assert_eq!(release.last(), Some(&Edge(owner, false)));
        assert!(m.held().is_empty());
    }
}
fn pts(n: usize, dx: f64, dy: f64, spacing: f64) -> Vec<Point> {
    (0..n)
        .map(|i| Point::new((i as f64 - (n - 1) as f64 / 2.) * spacing + dx, dy))
        .collect()
}
#[test]
fn all_contact_counts_and_release_paths() {
    for (n, action) in [
        (1, Effect::Primary),
        (2, Effect::Remote(SecondaryClick)),
        (3, Effect::Remote(MiddleClick)),
        (4, Effect::Remote(NotificationCenter)),
    ] {
        let mut r = Recognizer::default();
        for i in 1..=n {
            r.begin(&pts(i, 0., 0., 48.), i as f64 * 0.01, Options::default());
        }
        let mut reversed = pts(n, 0., 0., 48.);
        reversed.reverse();
        assert!(r.update(&reversed, 0.09).is_empty());
        assert_eq!(r.end(0.12), [action]);
    }
    let mut r = Recognizer::default();
    let one = pts(1, 0., 0., 0.);
    r.begin(&one, 0., Options::default());
    r.end(0.1);
    r.begin(&one, 0.28, Options::default());
    assert_eq!(
        r.update(&pts(1, 4., 0., 0.), 0.32).first(),
        Some(&Effect::Remote(TapDrag(Began)))
    );
    assert_eq!(
        r.begin(&pts(2, 0., 0., 32.), 0.36, Options::default()),
        [Effect::Remote(TapDrag(Cancelled))]
    );
    assert!(r.end(0.38).is_empty());
    for n in [3, 4] {
        for (dx, dy, g) in [
            (0., -40., ShowAllWindows),
            (0., 40., AppExposeOrShowDesktop),
            (
                -40.,
                0.,
                if n == 3 {
                    SwitchSpace(Left)
                } else {
                    SwitchVirtualDesktop(Left)
                },
            ),
        ] {
            r.begin(&pts(n, 0., 0., 40.), 1., Options::default());
            assert_eq!(r.update(&pts(n, dx, dy, 40.), 1.05), [Effect::Remote(g)]);
            assert!(r.update(&pts(n, -dx, -dy, 40.), 1.06).is_empty());
            assert!(r.end(1.1).is_empty());
        }
    }
    r.begin(&pts(4, 0., 0., 40.), 2., Options::default());
    assert_eq!(
        r.update(&pts(4, 0., 0., 60.), 2.1),
        [Effect::Remote(ShowDesktop)]
    );
    r.end(2.15);
    r.begin(
        &pts(3, 0., 0., 40.),
        3.,
        Options {
            switch_windows: true,
            ..Options::default()
        },
    );
    assert_eq!(
        r.update(&pts(3, 42., 0., 40.), 3.1),
        [Effect::Remote(SwitchWindow(Right, Began))]
    );
    assert_eq!(
        r.update(&pts(3, -18., 0., 40.), 3.2),
        [Effect::Remote(SwitchWindow(Left, Changed))]
    );
    assert_eq!(r.cancel(), [Effect::Remote(SwitchWindow(Left, Cancelled))]);
    assert!(r.cancel().is_empty());
}
#[test]
fn exclusive_two_finger_lock_coasting_interruption_and_accessibility() {
    let mut r = Recognizer::default();
    for reduced_motion in [true, false] {
        r.begin(
            &pts(2, 0., 0., 60.),
            1.,
            Options {
                reduced_motion,
                ..Options::default()
            },
        );
        assert!(r.update(&pts(2, 1., 1., 64.), 1.005).is_empty());
        assert_eq!(
            r.update(&pts(2, 12., 4., 66.), 1.01),
            [Effect::Remote(scroll(768, 256, Began, true))]
        );
        for j in 1..=6 {
            assert!(r
                .update(&pts(2, 12. + j as f64, 4., 110.), 1.01 + j as f64 * 0.001)
                .is_empty());
        }
        let end = r.end(1.018);
        assert_eq!(
            end.first(),
            Some(&Effect::Remote(scroll(384, 0, Changed, true)))
        );
        assert_ne!(r.needs_frame(), reduced_motion);
        if !reduced_motion {
            assert!(matches!(
                r.frame(1.04).as_slice(),
                [Effect::Remote(TrackpadScroll {
                    phase: Momentum,
                    ..
                })]
            ));
            assert_eq!(
                r.begin(&pts(1, 0., 0., 0.), 1.05, Options::default()),
                [Effect::Remote(scroll(0, 0, Cancelled, true))]
            );
            assert!(!r.needs_frame());
            r.cancel();
        }
    }
    for local_pinch in [true, false] {
        r.begin(
            &pts(2, 0., 0., 60.),
            2.,
            Options {
                local_pinch,
                ..Options::default()
            },
        );
        let e = r.update(&pts(2, 0., 1., 80.), 2.03);
        assert_eq!(
            matches!(e.as_slice(), [Effect::LocalZoom { .. }]),
            local_pinch
        );
        let e = r.update(&pts(2, 25., 1., 90.), 2.06);
        assert!(!matches!(
            e.as_slice(),
            [Effect::Remote(TrackpadScroll { .. })]
        ));
        r.cancel();
    }
}

#[test]
fn three_finger_alternatives_when_system_reserves_four() {
    for (dx, span, g) in [
        (0., 70., ShowDesktop),
        (44., 40., SwitchVirtualDesktop(Right)),
    ] {
        let mut r = Recognizer::default();
        r.begin(
            &pts(3, 0., 0., 40.),
            1.,
            Options {
                switch_windows: true,
                ..Options::default()
            },
        );
        assert_eq!(r.update(&pts(3, dx, 0., span), 1.6), [Effect::Remote(g)]);
        assert!(r.end(1.61).is_empty());
    }
    let mut r = Recognizer::default();
    r.begin(&pts(3, 0., 0., 40.), 2., Options::default());
    assert_eq!(r.end(2.55), [Effect::Remote(NotificationCenter)]);
}

#[test]
fn closely_spaced_pinch_starts_from_motion_and_limits_first_step() {
    let mut r = Recognizer::default();
    r.begin(&pts(2, 0., 0., 7.), 0., Options::default());
    for gap in [8., 9., 10., 12.] {
        assert!(r.update(&pts(2, 0., 0., gap), gap / 1000.).is_empty());
    }
    let events = r.update(&pts(2, 0., 0., 15.), 0.02);
    let [Effect::Remote(g @ TrackpadPinch { phase: Began, .. })] = events.as_slice() else {
        panic!("missing pinch")
    };
    let mut mapper = Mapper::default();
    let ops = mapper.apply(Macos, *g).unwrap();
    assert_eq!(ops, [MacZoom(true)]);
    assert!(mapper.held().is_empty());
}

#[test]
fn momentum_and_pinch_cannot_borrow_a_keyboard_modifier() {
    for g in [
        TrackpadScroll {
            dx_px: 100,
            dy_px: 200,
            phase: Began,
            natural_scroll: true,
        },
        TrackpadPinch {
            scale_delta: 100,
            velocity: 50,
            phase: Began,
        },
    ] {
        let mut s = sender();
        s.trackpad(Some(Macos), g).unwrap();
        let press = Action::Change(Key(227), true);
        assert!(s.batch(std::slice::from_ref(&press)).is_err());
        assert_eq!(s.release_held().unwrap().len(), 1);
        assert!(s.batch(&[press]).is_ok());
        assert!(s.trackpad(Some(Macos), g).is_err());
        assert_eq!(s.cutoff(Cutoff::Background), [Key(227)]);
    }
}

#[test]
fn long_pinch_bounds_travel_reverses_and_rearms_on_lift() {
    for platform in [Macos, Windows, Linux] {
        let mut m = Mapper::default();
        let mut now = Instant::now();
        for end in [Ended, Cancelled] {
            let mut units = 0;
            for i in 0..120 {
                let phase = if i == 0 { Began } else { Changed };
                now += Duration::from_nanos(8_333_333);
                let ops = m.apply_at(platform, pinch(495_000, phase), now).unwrap();
                for op in ops {
                    match op {
                        MacZoom(true) | Edge(Key(46), true) => units += 120,
                        Wheel(0, n) => {
                            assert_eq!(n, 120);
                            units += n;
                        }
                        _ => {}
                    }
                }
                assert!(m.held().is_empty());
            }
            assert_eq!(units, 720);
            // Reverse gradually. A saturated gesture must still accumulate
            // fractional travel in the opposite direction.
            let mut back = Vec::new();
            for _ in 0..12 {
                now += Duration::from_millis(10);
                back.extend(m.apply_at(platform, pinch(-10_000, Changed), now).unwrap());
            }
            assert_eq!(back, zoom_step(platform, false));
            assert!(m.apply_at(platform, pinch(0, end), now).unwrap().is_empty());
            assert!(!m.active() && m.held().is_empty());
            now += Duration::from_millis(120);
        }
    }
}

fn zoom_step(host: nearview_core::pairing::HostPlatform, increase: bool) -> Vec<Operation> {
    match host {
        Macos => vec![MacZoom(increase)],
        Windows => vec![
            Edge(Key(224), true),
            Wheel(0, if increase { 120 } else { -120 }),
            Edge(Key(224), false),
        ],
        Linux => chord(&[224, if increase { 46 } else { 45 }]),
        Unknown => unreachable!(),
    }
}

#[test]
fn pinch_storm_120_hz_is_paced_on_both_hosts_and_never_borrows_a_modifier() {
    for host in [Macos, Windows] {
        for period in [1, 17, 200] {
            let start = Instant::now();
            let mut m = Mapper::default();
            let mut times = Vec::new();
            for i in 0..200 {
                let now = start + Duration::from_nanos(i * 1_000_000_000 / 120);
                let positive = (i / period) % 2 == 0;
                let g = TrackpadPinch {
                    scale_delta: if positive { 500_000 } else { -500_000 },
                    velocity: if positive { 32_000 } else { -32_000 },
                    phase: if i == 0 { Began } else { Changed },
                };
                let wire = g.encode().unwrap();
                let ops = m
                    .apply_at(host, Trackpad::decode(&wire).unwrap(), now)
                    .unwrap();
                if !ops.is_empty() {
                    assert_eq!(ops, zoom_step(host, positive));
                    times.push(now);
                }
                assert!(m.held().is_empty());
                // Float fields cannot reach this integer wire format.
                for bad in [i32::MIN, -500_001, 500_001, i32::MAX] {
                    assert_eq!(
                        m.apply_at(host, pinch(bad, Changed), now),
                        Err(Error::Malformed)
                    );
                    let mut malformed = wire.clone();
                    malformed[4..8].copy_from_slice(&bad.to_be_bytes());
                    assert_eq!(Trackpad::decode(&malformed), Err(Error::Malformed));
                }
            }
            assert!(times
                .windows(2)
                .all(|w| w[1] - w[0] >= Duration::from_millis(110)));
            assert!((1..=16).contains(&times.len()));
            match period {
                1 => assert_eq!(times.len(), 1),
                200 => assert_eq!(times.len(), 6),
                _ => assert!(times.len() >= 8),
            }
            assert!(m
                .apply_at(host, pinch(0, Ended), start + Duration::from_secs(2))
                .unwrap()
                .is_empty());
            assert!(!m.active() && m.held().is_empty());
        }
    }
}

#[test]
fn pinch_cooldown_survives_rapid_edges_and_clears_residual_on_idle_or_cutoff() {
    for host in [Macos, Windows] {
        for terminal in [Ended, Cancelled] {
            let mut m = Mapper::default();
            let epoch = Instant::now();
            let at = |ms| epoch + Duration::from_millis(ms);
            let plus = zoom_step(host, true);
            assert_eq!(
                m.apply_at(host, pinch(500_000, Began), at(0)).unwrap(),
                plus
            );
            for i in 0..200 {
                assert!(m
                    .apply_at(host, pinch(500_000, Changed), at(i / 2))
                    .unwrap()
                    .is_empty());
                assert!(m
                    .apply_at(host, pinch(0, terminal), at(i / 2))
                    .unwrap()
                    .is_empty());
                assert!(m
                    .apply_at(host, pinch(115_000, Began), at(i / 2))
                    .unwrap()
                    .is_empty());
                assert!(m.held().is_empty());
            }
            assert!(m.clear(Cutoff::Pause).is_empty());
            assert!(m
                .apply_at(host, pinch(115_000, Began), at(109))
                .unwrap()
                .is_empty());
            assert!(m
                .apply_at(host, pinch(0, terminal), at(109))
                .unwrap()
                .is_empty());
            assert!(m
                .apply_at(host, pinch(100_000, Began), at(110))
                .unwrap()
                .is_empty());
            assert_eq!(
                m.apply_at(host, pinch(15_000, Changed), at(110)).unwrap(),
                plus
            );
            assert!(m
                .apply_at(host, pinch(110_000, Changed), at(220))
                .unwrap()
                .is_empty());
            assert!(m
                .apply_at(host, pinch(5_000, Changed), at(471))
                .unwrap()
                .is_empty());
            assert!(m
                .apply_at(host, pinch(0, terminal), at(473))
                .unwrap()
                .is_empty());
            assert_eq!(
                m.apply_at(host, pinch(0, Changed), at(500)),
                Err(Error::State)
            );
            assert!(m
                .apply_at(host, pinch(110_000, Began), at(600))
                .unwrap()
                .is_empty());
            assert!(m
                .apply_at(host, pinch(0, terminal), at(610))
                .unwrap()
                .is_empty());
            assert!(!m.active() && m.held().is_empty());
        }
    }
}

#[test]
fn pinch_sampler_coalesces_at_sixty_hz_and_discards_reversals_and_stale_frames() {
    let mut r = Recognizer::default();
    let pair = |span| pts(2, 0., 0., span);
    r.begin(&pair(100.), 0., Options::default());
    let begin = r.update(&pair(108.), 0.02);
    assert_eq!(
        begin,
        [Effect::Remote(TrackpadPinch {
            scale_delta: 76_961,
            velocity: 3848,
            phase: Began
        })]
    );
    assert!(r.update(&pair(109.), 0.025).is_empty());
    assert!(r.update(&pair(110.), 0.03).is_empty());
    assert!(r.needs_frame());
    assert!(r.frame(0.035).is_empty());
    assert_eq!(
        r.frame(0.04),
        [Effect::Remote(TrackpadPinch {
            scale_delta: 18_349,
            velocity: 917,
            phase: Changed
        })]
    );
    for i in 1..=200 {
        let now = 0.04 + f64::from(i) / 120.;
        let span = if i % 2 == 0 { 110.1 } else { 65. };
        assert!(r.update(&pair(span), now).is_empty());
        assert!(r.frame(now + 0.001).is_empty());
    }
    assert!(!r.needs_frame());
    assert!(r.update(&pair(107.), 1.72).is_empty());
    assert!(!r.needs_frame());
    assert!(r.frame(1.98).is_empty());
    assert!(!r.needs_frame());
    assert_eq!(r.end(2.), [Effect::Remote(pinch(0, Ended))]);
    assert!(r.frame(2.1).is_empty());
}

#[test]
fn pinch_turn_requires_new_movement_not_a_display_tick_or_repeated_span() {
    let mut r = Recognizer::default();
    let pair = |span| pts(2, 0., 0., span);
    r.begin(&pair(100.), 0., Options::default());
    assert_eq!(r.update(&pair(132.), 0.02).len(), 1);
    // A batched device can report one side of a spike for several frames.
    for i in 1..=200 {
        let now = 0.02 + f64::from(i) / 60.;
        let span = if (i + 2) % 6 < 4 { 80. } else { 132. };
        assert!(r.update(&pair(span), now).is_empty());
        assert!(r.frame(now + 0.012).is_empty());
    }
    assert!(r.update(&pair(124.), 3.4).is_empty());
    assert!(r.frame(3.45).is_empty());
    assert!(!r.needs_frame());
    // Sustained travel back through the previous span still zooms out.
    assert!(r.update(&pair(132.), 3.455).is_empty());
    assert!(r.update(&pair(124.), 3.46).is_empty());
    assert_eq!(
        r.update(&pair(106.), 3.50),
        [Effect::Remote(TrackpadPinch {
            phase: Changed,
            scale_delta: -115_000,
            velocity: -1150,
        })]
    );
    assert_eq!(r.end(3.52), [Effect::Remote(pinch(0, Ended))]);
    assert!(r.frame(3.9).is_empty() && !r.needs_frame());
}

#[test]
fn nonfinite_contacts_cancel_once_without_leaking_scroll_or_stale_scale() {
    for bad in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY, f64::MAX] {
        let mut r = Recognizer::default();
        r.begin(&pts(2, 0., 0., 80.), 0., Options::default());
        assert_eq!(
            r.update(&pts(2, 0., 0., 180.), 0.01),
            [Effect::Remote(TrackpadPinch {
                scale_delta: 115_000,
                velocity: 11_500,
                phase: Began
            })]
        );
        assert!(r.update(&pts(2, 0., 0., 184.), 0.014).is_empty());
        assert!(r.needs_frame());
        assert_eq!(
            r.update(&pts(2, bad, 0., 80.), 0.015),
            [Effect::Remote(pinch(0, Cancelled))]
        );
        assert!(!r.needs_frame() && r.cancel().is_empty() && r.frame(1.).is_empty());
        assert!(r.end(1.1).is_empty());
    }
}
