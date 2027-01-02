//! Native visual test fixture. No desktop capture, key store, audio or input.
use nearview_core::{
    p2p::{Destination, Key},
    pairing::ViewerKind,
    Error, Result,
};
use nearview_host_windows::{
    control::{Sink, Stroke},
    dashboard::{options, Command, Dashboard, Shell},
    host::Host,
    packets::Format,
    roster::{Roster, Vault},
    screen::{Bounds, Monitor, Rotation},
    stream::{Listen, Platform, Preview, Video},
};
use std::sync::Arc;
use zeroize::Zeroizing;

struct Studio;
impl Shell for Studio {
    fn commands(&mut self) -> Vec<Command> {
        vec![]
    }
    fn local(&self) -> bool {
        true
    }
    fn indicator(&mut self, _: Option<Bounds>) {}
    fn private(&self) -> bool {
        true
    }
}
impl Sink for Studio {
    fn permitted(&self) -> bool {
        false
    }
    fn post(&mut self, _: Bounds, _: Stroke) -> bool {
        false
    }
}
impl Vault for Studio {
    fn read(&self) -> Result<Option<Zeroizing<Vec<u8>>>> {
        Ok(None)
    }
    fn replace(&mut self, _: &[u8]) -> Result<()> {
        Ok(())
    }
}
impl Platform for Studio {
    fn available(&self) -> bool {
        true
    }
    fn monitors(&self) -> Result<Vec<Monitor>> {
        Ok(vec![
            Monitor {
                id: 1,
                adapter: 0,
                output: 0,
                bounds: Bounds::edges(0, 0, 3456, 2234)?,
                rotation: Rotation::Normal,
                dpi: 192,
                primary: true,
            },
            Monitor {
                id: 2,
                adapter: 0,
                output: 1,
                bounds: Bounds::edges(-1080, 0, 0, 1920)?,
                rotation: Rotation::Right,
                dpi: 120,
                primary: false,
            },
        ])
    }
    fn preview(&self, m: &Monitor) -> Result<Preview> {
        // Synthetic landscape, never the machine's actual desktop.
        let (w, h) = if m.primary { (864, 558) } else { (270, 480) };
        let mut pixels = Vec::with_capacity(w * h * 4);
        for y in 0..h {
            for x in 0..w {
                let (u, v) = (x as f32 / w as f32, y as f32 / h as f32);
                let glow = (1. - ((u - 0.67).powi(2) + (v - 0.47).powi(2)).sqrt() * 1.6).max(0.);
                let mut rgb = [
                    40. + v * 235. + glow * 65.,
                    85. + v * 120. + glow * 54.,
                    180. + v * 39.,
                ];
                if ((u - 0.67) * w as f32 / h as f32).powi(2) + (v - 0.47).powi(2) < 0.004 {
                    rgb = [255., 246., 212.];
                }
                for layer in 0..5 {
                    let f = layer as f32;
                    let ridge = 0.55
                        + f * 0.086
                        + (u * 7.3 + f * 2.4).sin() * 0.09
                        + (u * 20. + f).sin() * 0.023
                        + (u * 43. + f).sin() * 0.008;
                    if v > ridge {
                        rgb = [147. - f * 31., 143. - f * 24., 202. - f * 27.];
                    }
                }
                pixels.extend([rgb[0] as u8, rgb[1] as u8, rgb[2] as u8, 255]);
            }
        }
        Ok((w, h, pixels))
    }
    fn video(&self, _: &Monitor, _: Format) -> Result<Box<dyn Video>> {
        Err(Error::Media)
    }
    fn audio(&self) -> Result<Box<dyn Listen>> {
        Err(Error::Media)
    }
}
fn sample_host(empty: bool) -> Host {
    let mut roster = Roster::open(Studio).unwrap();
    if !empty {
        for kind in ["iphone", "ipad", "android_tablet"] {
            roster
                .paired(
                    Destination::pin_only(Key::generate().id()),
                    ViewerKind::named(kind),
                )
                .unwrap();
        }
    }
    Host::new(roster, Arc::new(Studio), Studio).unwrap()
}
fn main() -> eframe::Result {
    let mut host = sample_host(std::env::args().any(|a| a == "--empty"));
    host.local = std::env::args().any(|a| a == "--local");
    let mut options = options();
    if std::env::args().any(|a| a == "--compact") {
        options.viewport = options.viewport.with_inner_size([406., 614.]);
    }
    eframe::run_native(
        "Nearview Studio Preview",
        options,
        Box::new(move |cc| {
            Ok(Box::new(Dashboard::new(
                &cc.egui_ctx,
                host,
                Box::new(Studio),
            )?))
        }),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use eframe::egui::{self, vec2, Context, Event, Key, Modifiers, Pos2, RawInput, Rect, Shape};
    use std::time::{Duration, Instant};
    type Texts = Vec<(String, Pos2)>;
    fn collect(shape: &Shape, clip: Rect, labels: &mut Texts) {
        match shape {
            Shape::Text(t) if clip.contains(t.visual_bounding_rect().center()) => labels.push((
                t.galley.text().to_owned(),
                t.visual_bounding_rect().center(),
            )),
            Shape::Vec(shapes) => {
                for shape in shapes {
                    collect(shape, clip, labels)
                }
            }
            _ => {}
        }
    }
    fn find(labels: &Texts, s: &str) -> Pos2 {
        labels
            .iter()
            .rev()
            .find(|(name, _)| name == s)
            .unwrap_or_else(|| panic!("missing {s}"))
            .1
    }
    struct Surface {
        ctx: Context,
        app: Dashboard,
        size: [f32; 2],
    }
    impl Surface {
        fn new(empty: bool) -> Self {
            let ctx = Context::default();
            let mut host = sample_host(empty);
            let start = Instant::now();
            while host.loading && start.elapsed() < Duration::from_secs(5) {
                host.update();
                std::thread::sleep(Duration::from_millis(5));
            }
            assert!(host.preview.is_some());
            // Exercise the offline status without opening a real listener.
            host.local = true;
            host.network = None;
            host.networks.clear();
            let app = Dashboard::new(&ctx, host, Box::new(Studio)).unwrap();
            Self {
                ctx,
                app,
                size: [962., 682.],
            }
        }
        fn frame(&mut self, events: Vec<Event>) -> Texts {
            let modifiers = events
                .iter()
                .find_map(|e| {
                    if let Event::Key { modifiers, .. } = e {
                        Some(*modifiers)
                    } else {
                        None
                    }
                })
                .unwrap_or_default();
            let input = RawInput {
                screen_rect: Some(Rect::from_min_size(
                    Pos2::ZERO,
                    vec2(self.size[0], self.size[1]),
                )),
                events,
                modifiers,
                ..Default::default()
            };
            let o = self.ctx.run(input, |ctx| self.app.view(ctx));
            let mut text = vec![];
            for shape in &o.shapes {
                collect(&shape.shape, shape.clip_rect, &mut text);
            }
            text
        }
        fn settle(&mut self) -> Texts {
            self.frame(vec![]);
            self.frame(vec![]);
            self.frame(vec![])
        }
        fn press(&mut self, key: Key, modifiers: Modifiers) -> Texts {
            for pressed in [true, false] {
                self.frame(vec![Event::Key {
                    key,
                    physical_key: None,
                    pressed,
                    repeat: false,
                    modifiers,
                }]);
            }
            self.settle()
        }
        fn click(&mut self, pos: Pos2) -> Texts {
            self.frame(vec![Event::PointerMoved(pos)]);
            for pressed in [true, false] {
                self.frame(vec![Event::PointerButton {
                    pos,
                    button: egui::PointerButton::Primary,
                    pressed,
                    modifiers: Modifiers::NONE,
                }]);
            }
            self.settle()
        }
    }
    #[test]
    fn ready_with_preview_keyboard_settings_theme_and_pairing_error() {
        let mut s = Surface::new(true);
        let view = s.settle();
        assert!(find(&view, "Ready").x > find(&view, "What you’re sharing").x);
        find(&view, "No devices paired");
        assert!(!view.iter().any(|(name, _)| name == "Start Sharing"));
        assert!(!view
            .iter()
            .any(|(name, _)| name == "Remove" || name == "Verify ID"));
        s.press(Key::Tab, Modifiers::NONE);
        assert!(s.ctx.memory(|m| m.focused().is_some()));
        let sheet = s.press(Key::Comma, Modifiers::COMMAND);
        find(&sheet, "Support Nearview");
        let light = s.click(find(&sheet, "Light"));
        assert!(!s.ctx.style().visuals.dark_mode);
        find(&light, "About Nearview");
        let home = s.press(Key::Escape, Modifiers::NONE);
        assert!(!home.iter().any(|(n, _)| n == "Support Nearview"));
        let pair = s.press(Key::N, Modifiers::COMMAND);
        find(&pair, "New Code");
        find(&pair, "Check connection settings and try a new code.");
        s.press(Key::Escape, Modifiers::NONE);
        s.size = [406., 550.];
        let compact = s.settle();
        assert!(find(&compact, "Ready").y < find(&compact, "+ Pair Device").y);
        assert!(find(&compact, "+ Pair Device").y < find(&compact, "What you’re sharing").y);
        let failure = s.click(find(&compact, "+ Pair Device"));
        find(&failure, "New Code");
    }
    #[test]
    fn short_pairing_status_grows_to_show_the_whole_invitation() {
        use nearview_host_windows::host::Pair;
        let mut s = Surface::new(true);
        for size in [[406., 614.], [962., 648.]] {
            s.size = size;
            let mut present = |pair| {
                let mut host = sample_host(true);
                host.pair = Some(pair);
                // The modal identifier and layout memory survive the transition.
                s.app = Dashboard::new(&s.ctx, host, Box::new(Studio)).unwrap();
                s.settle()
            };
            let short = present(Pair::Generating);
            find(&short, "Creating a single-use code…");
            let full = present(Pair::Code(
                Zeroizing::new("nearview://sample/".repeat(15)),
                u64::MAX,
            ));
            let top = find(&full, "Pair Device");
            let copy = find(&full, "Copy Code");
            assert!(copy.y - top.y >= 260.);
            assert!(find(&full, "New Code").y < size[1]);
        }
    }
    #[test]
    fn verify_and_remove_affect_only_the_selected_row() {
        let mut s = Surface::new(false);
        let home = s.settle();
        assert_eq!(home.iter().filter(|(name, _)| name == "Remove").count(), 3);
        let verify = s.click(find(&home, "Verify ID"));
        find(&verify, "This computer");
        let home = s.press(Key::Escape, Modifiers::NONE);
        let remove = s.click(find(&home, "Remove"));
        find(&remove, "Remove device?");
        let home = s.click(find(&remove, "Remove"));
        assert_eq!(home.iter().filter(|(name, _)| name == "Remove").count(), 2);
    }
}
