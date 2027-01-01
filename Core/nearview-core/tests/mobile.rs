use nearview_core::{
    display::{DisplayInventory, DisplaySwitched, SelectDisplay},
    input::{Action, Control, Cutoff, Sender},
    viewport::{Point, Viewport},
    wire::{capability as cap, Kind, Packet, Revision},
};
use serde_json::Value;

fn vectors() -> Value {
    serde_json::from_str(include_str!("../../../Tests/Fixtures/CoreParity.json")).unwrap()
}

#[test]
fn negotiated_display_vectors_validate_flags_selection_and_legacy_downgrade() {
    for version in [Revision::V2, Revision::V3] {
        for (offered, supported) in [(cap::CURRENT, 0x7fff), (0x7fff, cap::CURRENT)] {
            assert_eq!(
                version.negotiate(offered, supported, false, false).unwrap(),
                0x7fff
            );
        }
        assert_ne!(
            version
                .negotiate(cap::CURRENT, cap::CURRENT, false, false)
                .unwrap()
                & cap::MULTI_DISPLAY_V1,
            0
        );
    }
    assert_eq!(Revision::V1.offer(cap::CURRENT) & cap::MULTI_DISPLAY_V1, 0);
    let root = vectors();
    let body = |i: usize| {
        let s = root["frames"][i - 1]["body"].as_str().unwrap();
        (0..s.len())
            .step_by(2)
            .map(|n| u8::from_str_radix(&s[n..n + 2], 16).unwrap())
            .collect::<Vec<_>>()
    };
    let data = body(32);
    let list = DisplayInventory::decode(&data).unwrap();
    assert_eq!(list.encode().unwrap(), data);
    assert!(list.0[0].built_in && list.0[0].active && list.0[0].primary);
    assert_eq!(list.0[0].scale_milli, 2000);
    for id in [0, 1, 3] {
        assert!(list.selection(id).is_err());
    }
    let selected = SelectDisplay::decode(&body(33)).unwrap();
    assert_eq!(list.selection(2).unwrap(), selected);
    assert_eq!(selected.encode().unwrap().to_vec(), body(33));
    let switched = DisplaySwitched::decode(&body(34)).unwrap();
    assert_eq!(switched.id, selected.0);
    assert_eq!(switched.encode().unwrap(), body(34));
    assert!(SelectDisplay::decode(&[0; 4]).is_err());
    for i in 0..data.len() {
        assert!(DisplayInventory::decode(&data[..i]).is_err())
    }
    for (i, b) in [(0, 0), (0, 33), (15, 0), (15, 8), (19, 1), (30, 2), (30, 1)] {
        let mut bad = data.clone();
        bad[i] = b;
        assert!(DisplayInventory::decode(&bad).is_err());
    }
}

#[test]
fn shared_initial_mode_in_split_and_expanded_windows() {
    use nearview_core::viewport::Mode;
    for row in vectors()["initialViewport"].as_array().unwrap() {
        let s = &row["screen"];
        let screen = Point::new(s[0].as_f64().unwrap(), s[1].as_f64().unwrap());
        let mode = Mode::initial(screen, row["tablet"].as_bool().unwrap());
        assert_eq!(format!("{mode:?}"), row["mode"].as_str().unwrap());
    }
    assert_eq!(Mode::initial(Point::new(0., 100.), false), Mode::Fit);
    assert_eq!(Mode::initial(Point::new(400., f64::NAN), false), Mode::Fit);
}

#[test]
fn shared_viewport_pan_projection_and_speed() {
    for v in vectors()["viewport"].as_array().unwrap() {
        let pair = |key: &str| Point::new(v[key][0].as_f64().unwrap(), v[key][1].as_f64().unwrap());
        let n = |key: &str| v[key].as_f64().unwrap();
        let view = Viewport::new(pair("screen"), pair("video"), n("scale"), pair("pan")).unwrap();
        assert_eq!(view.origin, pair("rect"));
        assert_eq!(
            view.size,
            Point::new(
                v["rect"][2].as_f64().unwrap(),
                v["rect"][3].as_f64().unwrap()
            )
        );
        assert_eq!(view.project(pair("point")), Some(pair("unit")));
        let d = view
            .trackpad(
                pair("delta"),
                n("elapsed"),
                n("sensitivity"),
                n("logicalWidth"),
            )
            .unwrap();
        let expected = pair("result");
        assert!((d.x - expected.x).abs() < 1e-8 && (d.y - expected.y).abs() < 1e-8);
    }
    let zero = Point::new(0., 0.);
    let v = Viewport::new(Point::new(400., 400.), Point::new(800., 400.), 0., zero).unwrap();
    assert_eq!(v.project(zero), None);
    let focus = Point::new(100., 200.);
    let zoom = v.adjusted(2., focus, zero).unwrap();
    assert_eq!(v.project(focus), zoom.project(focus));
    assert_eq!(zoom.adjusted(0.01, focus, zero).unwrap(), v);
    assert!(v.adjusted(f64::NAN, focus, zero).is_err());
    assert!(v.trackpad(focus, 0., 1., 800.).is_err());
}

#[test]
fn drag_and_physical_key_releases_are_grant_scoped() {
    for why in [
        Cutoff::Geometry,
        Cutoff::Background,
        Cutoff::ScreenLock,
        Cutoff::Disconnect,
        Cutoff::HostStop,
        Cutoff::SendFailed,
        Cutoff::Revoke,
    ] {
        let mut s = Sender::new(1, 3).unwrap();
        assert!(s.delta(1., 0., false).is_err());
        let token = [2u64.to_be_bytes(), 3u64.to_be_bytes()].concat();
        s.receive(&Packet::new(Kind::Grant, 1, 1, token).unwrap())
            .unwrap();
        let controls = [
            Control::Key(227),
            Control::Key(225),
            Control::Key(58),
            Control::Button(1),
        ];
        for c in controls {
            s.batch(&[Action::Change(c, true)]).unwrap();
        }
        assert!(s.batch(&[Action::Change(Control::Key(58), true)]).is_err());
        assert!(s.delta(0.005, 0., false).unwrap().is_empty());
        for (scroll, action) in [
            (false, Action::Relative(64, -32)),
            (true, Action::Scroll(64, -32)),
        ] {
            let packets = s.delta(1., -0.5, scroll).unwrap();
            assert!(Action::decode(&packets[0], 2, 3).unwrap() == action);
        }
        assert_eq!(
            s.cutoff(why),
            controls.into_iter().rev().collect::<Vec<_>>()
        );
        assert!(s.held().is_empty() && !s.interactive());
        assert!(s.cutoff(why).is_empty());
    }
}

#[test]
fn shared_preset_edge_and_keyboard_vectors() {
    use nearview_core::viewport::Mode;
    for row in vectors()["phoneViewport"].as_array().unwrap() {
        let n = |key: &str| row[key].as_f64().unwrap();
        let pair =
            |key: &str| Point::new(row[key][0].as_f64().unwrap(), row[key][1].as_f64().unwrap());
        let close = |p: Point, key: &str| {
            let q = pair(key);
            assert!(
                (p.x - q.x).abs() < 1e-8 && (p.y - q.y).abs() < 1e-8,
                "{key}: {p:?} != {q:?}"
            );
        };
        let mode = match row["mode"].as_str().unwrap() {
            "Fit" => Mode::Fit,
            "Readable" => Mode::Readable,
            "Actual" => Mode::Actual,
            _ => unreachable!(),
        };
        let v = Viewport::new(pair("screen"), pair("video"), 1., Point::new(0., 0.))
            .unwrap()
            .preset(mode, n("density"))
            .unwrap();
        assert!((v.scale - n("scale")).abs() < 1e-8);
        close(v.size, "size");
        let focus = pair("focus");
        close(v.follow(focus, 0.18).unwrap().pan, "follow");
        let target = v.keyboard(n("inset"), n("density"), focus).unwrap();
        close(target.pan, "keyboard");
        assert_eq!(v.keyboard(0., n("density"), focus).unwrap(), v);
        assert_eq!(target.step(v.pan, 16., n("density"), true).unwrap(), v);
    }
}

#[test]
fn pan_is_monotone_interruptible_and_independent_of_tick_rate() {
    use nearview_core::viewport::Mode;
    let zero = Point::new(0., 0.);
    let v = Viewport::new(
        Point::new(390., 844.),
        Point::new(2476., 1600.),
        2.,
        Point::new(25., 0.),
    )
    .unwrap();
    let target = v.keyboard(1164., 3., Point::new(0.6, 0.6)).unwrap();
    let mid = v.step(target.pan, 16., 3., false).unwrap();
    assert!(mid.pan.y < 0. && mid.pan.y > target.pan.y);
    let halves = v
        .step(target.pan, 8., 3., false)
        .unwrap()
        .step(target.pan, 8., 3., false)
        .unwrap();
    assert!((halves.pan.y - mid.pan.y).abs() < 1e-10);
    let mut restore = mid;
    for _ in 0..48 {
        let next = restore.step(v.pan, 16., 3., false).unwrap();
        assert!(next.pan.y >= restore.pan.y && next.pan.y <= 0.);
        restore = next;
    }
    assert_eq!(restore, v);
    assert_eq!(v.follow(Point::new(0.5, 0.5), 0.18).unwrap(), v);
    let edge = v.follow(Point::new(1., 1.), 0.18).unwrap();
    assert_eq!(edge.follow(Point::new(1., 1.), 0.18).unwrap(), edge);
    let actual = v.preset(Mode::Actual, 3.).unwrap();
    assert!((actual.size.x * 3. - 2476.).abs() < 1e-10);
    assert!(v.preset(Mode::Actual, 0.).is_err());
    assert!(v.keyboard(-1., 3., zero).is_err());
    assert!(v.follow(zero, f64::NAN).is_err());
    assert!(v.follow(Point::new(1.1, 0.), 0.18).is_err());
    assert!(v.step(zero, -1., 3., false).is_err());
}

#[test]
fn sticky_key_edges_and_compose_obey_the_grant_and_cutoffs() {
    use nearview_core::typing::{compose, parts, sticky_tap, usage, Sticky};
    assert_eq!(sticky_tap(false, false, 0), Sticky::Once);
    assert_eq!(sticky_tap(true, false, 320), Sticky::Locked);
    assert_eq!(sticky_tap(true, false, 321), Sticky::Off);
    assert_eq!(sticky_tap(true, true, 50), Sticky::Off);
    assert_eq!(usage("c"), Some(6));
    assert_eq!(usage("C"), Some(6));
    assert_eq!(usage("é"), None);
    assert_eq!(
        parts("A🦀\r\n中文\tβ").unwrap(),
        ["A🦀", "\n", "中文", "\t", "β"]
    );
    let long = "é".repeat(511) + "🦀";
    assert_eq!(parts(&long).unwrap().concat(), long);
    assert_eq!(parts(&"a".repeat(8192)).unwrap().len(), 8);
    for bad in ["", "a\u{0}b", &"\n".repeat(33), &"x".repeat(8193)] {
        assert!(compose(bad).is_err());
    }
    let cmd = Control::Key(227);
    for why in [
        Cutoff::Background,
        Cutoff::Pause,
        Cutoff::Revoke,
        Cutoff::Disconnect,
        Cutoff::ScreenLock,
        Cutoff::HostStop,
        Cutoff::SendFailed,
    ] {
        let mut s = Sender::new(1, 3).unwrap();
        let composed = compose("🙂\r\nx\tend").unwrap();
        assert!(s.batch(&composed).is_err());
        s.receive(
            &Packet::new(
                Kind::Grant,
                1,
                1,
                [2u64.to_be_bytes(), 3u64.to_be_bytes()].concat(),
            )
            .unwrap(),
        )
        .unwrap();
        s.batch(&[Action::Change(cmd, true)]).unwrap();
        assert!(s.batch(&composed).is_err());
        assert_eq!(s.chord(&[227, 6]).unwrap().len(), 2);
        assert_eq!(s.release_held().unwrap().len(), 1);
        let sent = s.batch(&composed).unwrap();
        assert_eq!(sent.len(), 7);
        for (packet, action) in sent.iter().zip(&composed) {
            assert!(&Action::decode(packet, 2, 3).unwrap() == action);
        }
        assert!(s.held().is_empty());
        s.batch(&[Action::Change(cmd, true)]).unwrap();
        assert_eq!(s.cutoff(why), [cmd]);
        assert!(s.held().is_empty() && s.batch(&composed).is_err());
    }
}

#[test]
fn only_new_host_pipeline_replies_advertise_middle_click() {
    use nearview_core::pipeline::{supports_middle_button, MIDDLE_BUTTON_REPLY, OFFER};
    for lane in 0..=1 {
        assert!(!supports_middle_button(OFFER | lane));
        assert!(supports_middle_button(MIDDLE_BUTTON_REPLY | lane));
    }
    assert!(!supports_middle_button(3));
    assert!(!supports_middle_button(OFFER | 6));
}
