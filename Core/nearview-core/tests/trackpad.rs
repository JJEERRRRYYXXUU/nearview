use nearview_core::{
    input::{Action, Control::*, Cutoff, Sender},
    pairing::HostPlatform::*,
    trackpad::{Direction::*, Operation::*, Phase::*, Trackpad::*, *},
    viewport::Point,
    wire::{Kind, Packet},
    Error,
};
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
        chord(&[227, 46])
    );
    assert_eq!(
        m.apply(Macos, pinch(-490_000, Changed)).unwrap(),
        chord(&[227, 45]).repeat(2)
    );
    m.apply(Macos, pinch(0, Ended)).unwrap();
    assert!(m.apply(Macos, pinch(-95_000, Began)).unwrap().is_empty());
    m.apply(Macos, pinch(0, Cancelled)).unwrap();
    assert_eq!(
        m.apply(Windows, pinch(32_000, Began)).unwrap(),
        [Edge(Key(224), true), Wheel(0, 32), Edge(Key(224), false)]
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
    assert_eq!(ops, chord(&[227, 46]).repeat(2));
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
        for end in [Ended, Cancelled] {
            let mut units = 0;
            for i in 0..120 {
                let phase = if i == 0 { Began } else { Changed };
                let ops = m.apply(platform, pinch(495_000, phase)).unwrap();
                for op in ops {
                    match op {
                        Edge(Key(46), true) => units += 120,
                        Wheel(0, n) => {
                            assert!((1..=240).contains(&n));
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
                back.extend(m.apply(platform, pinch(-10_000, Changed)).unwrap());
            }
            if platform == Windows {
                assert_eq!(back.iter().filter(|&&op| op == Wheel(0, -10)).count(), 12);
            } else {
                assert_eq!(
                    back,
                    chord(&[if platform == Macos { 227 } else { 224 }, 45])
                );
            }
            assert!(m.apply(platform, pinch(0, end)).unwrap().is_empty());
            assert!(!m.active() && m.held().is_empty());
        }
    }
}
