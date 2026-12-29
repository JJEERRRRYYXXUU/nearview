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
