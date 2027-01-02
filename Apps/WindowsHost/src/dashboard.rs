//! Native studio dashboard shared by the real host and the visual QA fixture.
use crate::{
    control::Mode,
    host::{Host, Pair},
    roster::friendly,
    screen::Bounds,
};
use eframe::egui::{
    self, pos2, vec2, Align, Button, Color32, ComboBox, Context, FontId, Frame, Id, Layout, Margin,
    Rect, Response, RichText, ScrollArea, Sense, Stroke, StrokeKind, TextureHandle, TextureOptions,
    Ui,
};
use nearview_core::{p2p::Destination, pairing::unix_time};
use qrcode::{Color, EcLevel, QrCode};
use std::time::{Duration, Instant};

const BLUE: Color32 = Color32::from_rgb(18, 87, 201);
const RED: Color32 = Color32::from_rgb(190, 40, 58);
const AMBER: Color32 = Color32::from_rgb(255, 203, 121);
const WHITE: Color32 = Color32::WHITE;
const SUPPORT: &str = include_str!("../../../Core/Support.txt");

#[derive(Clone, Copy)]
pub enum Command {
    Open,
    Revoke,
    Pair,
    Stop,
    DisplayChanged,
}
pub trait Shell {
    fn commands(&mut self) -> Vec<Command>;
    fn local(&self) -> bool;
    fn indicator(&mut self, screen: Option<Bounds>);
    fn private(&self) -> bool;
}
#[derive(Clone, Copy)]
struct Palette {
    page: Color32,
    card: Color32,
    raised: Color32,
    line: Color32,
    ink: Color32,
    muted: Color32,
    accent: Color32,
    live: Color32,
    warning: Color32,
}
fn colors(dark: bool) -> Palette {
    let rgb = Color32::from_rgb;
    if dark {
        Palette {
            page: rgb(14, 17, 23),
            card: rgb(22, 27, 36),
            raised: rgb(35, 43, 57),
            line: rgb(49, 59, 75),
            ink: rgb(241, 245, 252),
            muted: rgb(171, 185, 204),
            accent: rgb(161, 197, 255),
            live: rgb(119, 222, 170),
            warning: AMBER,
        }
    } else {
        Palette {
            page: rgb(245, 247, 250),
            card: WHITE,
            raised: rgb(234, 239, 247),
            line: rgb(207, 216, 229),
            ink: rgb(20, 33, 52),
            muted: rgb(78, 96, 120),
            accent: BLUE,
            live: rgb(0, 107, 64),
            warning: rgb(122, 74, 0),
        }
    }
}
fn palette(ui: &Ui) -> Palette {
    colors(ui.visuals().dark_mode)
}
// Keep the portable binary free of redistributed fonts. The visual test
// fixture uses the platform's own proportional and monospaced typefaces.
fn font_paths() -> Vec<std::path::PathBuf> {
    #[cfg(windows)]
    {
        let mut path = [0u16; 32768];
        let n = unsafe {
            windows::Win32::System::SystemInformation::GetWindowsDirectoryW(Some(&mut path))
        } as usize;
        if n == 0 || n >= path.len() {
            return vec![];
        }
        let base = std::path::PathBuf::from(String::from_utf16_lossy(&path[..n])).join("Fonts");
        [
            "segoeui.ttf",
            "consola.ttf",
            "seguisym.ttf",
            "seguisb.ttf",
            "arial.ttf",
            "cour.ttf",
        ]
        .map(|file| base.join(file))
        .to_vec()
    }
    #[cfg(target_os = "macos")]
    {
        [
            "/System/Library/Fonts/Supplemental/Arial.ttf",
            "/System/Library/Fonts/Menlo.ttc",
            "/System/Library/Fonts/Apple Symbols.ttf",
            "/System/Library/Fonts/Supplemental/Arial Bold.ttf",
        ]
        .into_iter()
        .map(Into::into)
        .collect()
    }
    #[cfg(not(any(windows, target_os = "macos")))]
    {
        [
            "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
        ]
        .into_iter()
        .map(Into::into)
        .collect()
    }
}
fn system_fonts(ctx: &Context) -> nearview_core::Result<()> {
    use egui::{FontData, FontDefinitions, FontFamily};
    let mut fonts = FontDefinitions::empty();
    let mut names = vec![];
    for (i, path) in font_paths().into_iter().enumerate() {
        if let Ok(data) = std::fs::read(path) {
            let name = format!("system-{i}");
            fonts
                .font_data
                .insert(name.clone(), FontData::from_owned(data).into());
            names.push(name);
        }
    }
    if names.is_empty() {
        return Err(nearview_core::Error::State);
    }
    fonts
        .families
        .insert(FontFamily::Proportional, names.clone());
    names.sort_by_key(|s| s != "system-3");
    fonts.families.insert(heading_face(), names.clone());
    names.sort_by_key(|s| s != "system-1");
    fonts.families.insert(FontFamily::Monospace, names);
    ctx.set_fonts(fonts);
    Ok(())
}
fn appearance(ctx: &Context, dark: bool) {
    let c = colors(dark);
    let mut v = if dark {
        egui::Visuals::dark()
    } else {
        egui::Visuals::light()
    };
    v.panel_fill = c.page;
    v.window_fill = c.card;
    v.extreme_bg_color = c.page;
    v.faint_bg_color = c.raised;
    v.hyperlink_color = c.accent;
    v.window_stroke = Stroke::new(1_f32, c.line);
    v.window_corner_radius = 16.into();
    v.widgets.noninteractive.fg_stroke.color = c.ink;
    v.widgets.noninteractive.bg_stroke.color = c.line;
    v.widgets.inactive.fg_stroke.color = c.ink;
    v.widgets.inactive.weak_bg_fill = c.raised;
    v.widgets.inactive.bg_fill = c.raised;
    v.widgets.hovered.fg_stroke.color = c.ink;
    v.widgets.hovered.bg_stroke = Stroke::new(1_f32, c.accent);
    v.widgets.active.bg_stroke = Stroke::new(2_f32, c.accent);
    for item in [
        &mut v.widgets.inactive,
        &mut v.widgets.hovered,
        &mut v.widgets.active,
        &mut v.widgets.open,
    ] {
        item.corner_radius = 8.into();
    }
    ctx.set_visuals(v);
    ctx.all_styles_mut(|style| {
        style.animation_time = 0.;
        style.spacing.item_spacing = vec2(8., 8.);
        style.spacing.interact_size.y = 30.;
        style.spacing.button_padding = vec2(11., 6.);
        for (role, size) in [
            (egui::TextStyle::Body, 14.),
            (egui::TextStyle::Button, 14.),
            (egui::TextStyle::Heading, 18.),
            (egui::TextStyle::Small, 12.),
        ] {
            style.text_styles.insert(role, FontId::proportional(size));
        }
    });
}
fn heading_face() -> egui::FontFamily {
    egui::FontFamily::Name("Semibold".into())
}
fn title(ui: &mut Ui, s: &str) {
    ui.label(
        RichText::new(s)
            .family(heading_face())
            .size(18.)
            .color(palette(ui).ink),
    );
}
fn detail(ui: &mut Ui, s: impl Into<String>) {
    ui.label(RichText::new(s).size(13.).color(palette(ui).muted));
}
fn panel(ui: &mut Ui, body: impl FnOnce(&mut Ui)) {
    let c = palette(ui);
    Frame::new()
        .fill(c.card)
        .stroke(Stroke::new(1_f32, c.line))
        .corner_radius(16)
        .inner_margin(18)
        .show(ui, |ui| {
            ui.set_min_width(ui.available_width());
            body(ui);
        });
}
fn action(ui: &mut Ui, label: &str, bg: Color32, width: f32, enabled: bool) -> Response {
    let fg = if bg == AMBER {
        Color32::from_rgb(45, 30, 6)
    } else {
        WHITE
    };
    let button = Button::new(RichText::new(label).strong().color(fg))
        .fill(bg)
        .corner_radius(9)
        .min_size(vec2(width, 37.));
    let response = ui
        .allocate_ui_with_layout(
            vec2(width, 37.),
            Layout::centered_and_justified(egui::Direction::LeftToRight),
            |ui| ui.add_enabled(enabled, button),
        )
        .inner;
    if response.has_focus() || response.hovered() {
        ui.painter().rect_stroke(
            response.rect.expand(2.),
            11,
            Stroke::new(
                if response.has_focus() { 2_f32 } else { 1_f32 },
                palette(ui).accent,
            ),
            StrokeKind::Outside,
        );
    }
    response
}
fn quiet(ui: &mut Ui, label: &str) -> Response {
    let c = palette(ui);
    let color = if label == "Remove" { c.muted } else { c.accent };
    let r = ui.add(
        Button::new(RichText::new(label).color(color).size(13.))
            .frame(false)
            .min_size(vec2(0., 30.)),
    );
    if r.has_focus() || r.hovered() {
        ui.painter().rect_stroke(
            r.rect.expand2(vec2(4., 0.)),
            6,
            Stroke::new(if r.has_focus() { 2_f32 } else { 1_f32 }, c.accent),
            StrokeKind::Inside,
        );
    }
    r.on_hover_cursor(egui::CursorIcon::PointingHand)
}
fn row(ui: &mut Ui, left: impl FnOnce(&mut Ui), right: impl FnOnce(&mut Ui)) {
    ui.horizontal(|ui| {
        left(ui);
        ui.with_layout(Layout::right_to_left(Align::Center), right);
    });
}
fn switch(ui: &mut Ui, value: &mut bool, name: &str) {
    let c = palette(ui);
    let (r, response) = ui.allocate_exact_size(vec2(ui.available_width(), 32.), Sense::click());
    if response.clicked() {
        *value = !*value;
    }
    response.widget_info(|| {
        egui::WidgetInfo::selected(egui::WidgetType::Checkbox, ui.is_enabled(), *value, name)
    });
    let pill = Rect::from_center_size(pos2(r.right() - 21., r.center().y), vec2(42., 24.));
    let outline = if response.hovered() || response.has_focus() {
        c.accent
    } else {
        c.line
    };
    ui.painter().rect(
        pill,
        12,
        if *value { BLUE } else { c.raised },
        Stroke::new(1_f32, outline),
        StrokeKind::Inside,
    );
    ui.painter().circle_filled(
        pill.center() + vec2(if *value { 9. } else { -9. }, 0.),
        9.,
        if *value { WHITE } else { c.muted },
    );
    ui.painter().text(
        r.left_center(),
        egui::Align2::LEFT_CENTER,
        name,
        FontId::proportional(14.),
        c.ink,
    );
    if response.has_focus() {
        ui.painter()
            .rect_stroke(r, 6, Stroke::new(1_f32, c.accent), StrokeKind::Outside);
    }
    response.on_hover_cursor(egui::CursorIcon::PointingHand);
}
fn segments(ui: &mut Ui, current: bool, labels: [&str; 2], enabled: bool) -> Option<bool> {
    let mut result = None;
    let c = palette(ui);
    Frame::new()
        .fill(c.page)
        .corner_radius(10)
        .inner_margin(3)
        .show(ui, |ui| {
            let half = (ui.available_width() - 4.) / 2.;
            ui.horizontal(|ui| {
                ui.spacing_mut().item_spacing.x = 4.;
                for (i, name) in labels.iter().enumerate() {
                    let picked = (i == 1) == current;
                    let control = i == 1 && *name == "Control";
                    let bg = if picked && control {
                        AMBER
                    } else if picked {
                        c.raised
                    } else {
                        Color32::TRANSPARENT
                    };
                    let fg = if control && picked {
                        Color32::from_rgb(52, 32, 4)
                    } else if picked {
                        c.ink
                    } else {
                        c.muted
                    };
                    let r = ui.add_enabled(
                        picked || enabled,
                        Button::new(RichText::new(*name).color(fg))
                            .selected(picked)
                            .fill(bg)
                            .stroke(Stroke::NONE)
                            .corner_radius(8)
                            .min_size(vec2(half, 31.)),
                    );
                    if r.has_focus() || r.hovered() {
                        ui.painter().rect_stroke(
                            r.rect,
                            8,
                            Stroke::new(if r.has_focus() { 2_f32 } else { 1_f32 }, c.accent),
                            StrokeKind::Inside,
                        );
                    }
                    if r.clicked() && enabled && !picked {
                        result = Some(i == 1);
                    }
                }
            });
        });
    result
}

pub fn icon() -> egui::IconData {
    let mut rgba = vec![];
    for y in 0_i32..32 {
        for x in 0_i32..32 {
            let dx = (x - x.clamp(7, 24)).abs();
            let dy = (y - y.clamp(7, 24)).abs();
            let on = (5..=26).contains(&x)
                && (7..=21).contains(&y)
                && (!(7..=24).contains(&x) || !(9..=19).contains(&y))
                || (14..=17).contains(&x) && (20..=24).contains(&y)
                || (10..=21).contains(&x) && (24..=25).contains(&y);
            rgba.extend(if dx * dx + dy * dy > 52 {
                [0, 0, 0, 0]
            } else if on {
                [255, 255, 255, 255]
            } else {
                [18, 87, 201, 255]
            });
        }
    }
    egui::IconData {
        rgba,
        width: 32,
        height: 32,
    }
}
pub fn options() -> eframe::NativeOptions {
    eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_icon(icon())
            .with_inner_size([962., 648.])
            .with_min_inner_size([396., 490.]),
        renderer: eframe::Renderer::Glow,
        ..Default::default()
    }
}

fn device(ui: &mut Ui, kind: &str) {
    let (rect, _) = ui.allocate_exact_size(vec2(24., 28.), Sense::hover());
    let c = palette(ui);
    let tablet = matches!(kind, "ipad" | "android_tablet");
    let computer = matches!(kind, "mac" | "windows" | "linux");
    let size = if computer {
        vec2(21., 14.)
    } else {
        vec2(if tablet { 17. } else { 12. }, 21.)
    };
    let r = Rect::from_center_size(
        rect.center() - vec2(0., if computer { 2. } else { 0. }),
        size,
    );
    ui.painter()
        .rect_stroke(r, 3, Stroke::new(1.6_f32, c.accent), StrokeKind::Middle);
    let center = r.center_bottom() + vec2(0., if computer { 3. } else { -3. });
    let half = vec2(if computer { 11. } else { 2. }, 0.);
    ui.painter().line_segment(
        [center - half, center + half],
        Stroke::new(1.6_f32, c.accent),
    );
}

fn code_pixels(code: &str) -> Option<egui::ColorImage> {
    let qr = QrCode::with_error_correction_level(code.as_bytes(), EcLevel::M).ok()?;
    let width = qr.width();
    let n = width + 12;
    let mut pixels = vec![WHITE; n * n];
    for y in 0..width {
        for x in 0..width {
            if qr[(x, y)] == Color::Dark {
                pixels[(y + 6) * n + x + 6] = Color32::BLACK;
            }
        }
    }
    Some(egui::ColorImage::new([n, n], pixels))
}

enum Dialog {
    Settings,
    Relays,
    Verify(Destination),
    Remove(Destination),
    Control(crate::control::Scope),
}
pub struct Dashboard {
    host: Host,
    shell: Box<dyn Shell>,
    dialog: Option<Dialog>,
    dark: bool,
    preview: Option<(u64, TextureHandle)>,
    qr: Option<TextureHandle>,
    copied: Option<Instant>,
}
impl Dashboard {
    pub fn new(ctx: &Context, host: Host, shell: Box<dyn Shell>) -> nearview_core::Result<Self> {
        system_fonts(ctx)?;
        appearance(ctx, true);
        Ok(Self {
            host,
            shell,
            dialog: None,
            dark: true,
            preview: None,
            qr: None,
            copied: None,
        })
    }
    fn pair(&mut self) {
        if self.host.active() && !self.shell.private() {
            self.host.notice =
                Some("Stop sharing to show a private QR code on this version of Windows.");
            return;
        }
        self.dialog = None;
        self.qr = None;
        self.copied = None;
        self.host.open_pairing();
    }
    fn close(&mut self) {
        self.dialog = None;
        self.qr = None;
        self.copied = None;
        self.host.cancel_pairing();
    }
    fn header(&mut self, ui: &mut Ui) {
        let live = self.host.active();
        row(
            ui,
            |ui| {
                let (r, _) = ui.allocate_exact_size(vec2(34., 34.), Sense::hover());
                let p = ui.painter();
                p.rect_filled(r, 9, BLUE);
                let screen = Rect::from_center_size(r.center() - vec2(0., 2.), vec2(20., 14.));
                p.rect_stroke(screen, 2, Stroke::new(2_f32, WHITE), StrokeKind::Middle);
                let foot = screen.center_bottom() + vec2(0., 4.);
                p.line_segment([screen.center_bottom(), foot], Stroke::new(2_f32, WHITE));
                p.line_segment(
                    [foot - vec2(6., 0.), foot + vec2(6., 0.)],
                    Stroke::new(2_f32, WHITE),
                );
                ui.add_space(3.);
                ui.label(
                    RichText::new("Nearview Host")
                        .family(heading_face())
                        .size(22.),
                );
            },
            |ui| {
                if ui.button("Settings").clicked() {
                    self.dialog = Some(Dialog::Settings);
                }
                if live && action(ui, "Stop", RED, 78., true).clicked() {
                    self.host.stop();
                }
            },
        );
    }
    fn source(&mut self, ui: &mut Ui) {
        let active = self.host.active();
        panel(ui, |ui| {
            row(
                ui,
                |ui| title(ui, "What you’re sharing"),
                |ui| {
                    if ui
                        .add_enabled(!active && !self.host.loading, Button::new("Refresh"))
                        .clicked()
                    {
                        self.host.refresh();
                    }
                },
            );
            ui.add_space(4.);
            let width = ui.available_width();
            let (r, _) = ui.allocate_exact_size(
                vec2(width, (width * 0.62).clamp(174., 282.)),
                Sense::hover(),
            );
            let c = palette(ui);
            ui.painter()
                .rect_filled(r, 10, Color32::from_rgb(9, 12, 17));
            if self
                .preview
                .as_ref()
                .is_some_and(|(token, _)| *token != self.host.image_epoch)
            {
                self.preview = None;
            }
            if let Some((w, h, rgba)) = &self.host.preview {
                let (_, image) = self.preview.get_or_insert_with(|| {
                    (
                        self.host.image_epoch,
                        ui.ctx().load_texture(
                            "Selected display",
                            egui::ColorImage::from_rgba_unmultiplied([*w, *h], rgba),
                            TextureOptions::LINEAR,
                        ),
                    )
                });
                let fit = (r.width() / *w as f32).min(r.height() / *h as f32);
                let target = Rect::from_center_size(r.center(), vec2(*w as f32, *h as f32) * fit);
                egui::Image::new((image.id(), target.size()))
                    .corner_radius(9)
                    .paint_at(ui, target);
            } else {
                let label = if active {
                    "Display selected"
                } else if self.host.loading {
                    "Loading preview…"
                } else {
                    "Display unavailable · Refresh to retry"
                };
                ui.painter().text(
                    r.center(),
                    egui::Align2::CENTER_CENTER,
                    label,
                    FontId::proportional(14.),
                    Color32::LIGHT_GRAY,
                );
            }
            ui.add_space(6.);
            detail(ui, "Display");
            let current = self
                .host
                .selected_monitor()
                .map(|m| m.label())
                .unwrap_or_else(|| "No display".into());
            let mut selected = self.host.selected;
            ComboBox::from_id_salt("display")
                .width(width)
                .selected_text(current)
                .show_ui(ui, |ui| {
                    for m in &self.host.monitors {
                        ui.selectable_value(&mut selected, m.id, m.label());
                    }
                });
            if selected != self.host.selected && self.shell.local() {
                self.host.select(selected);
            }
            ui.add_space(6.);
            ui.separator();
            ui.add_enabled_ui(!active, |ui| {
                switch(ui, &mut self.host.switch, "Allow display switching");
            });
            let mut sharing_audio = self.host.audio;
            ui.add_enabled_ui(!active || sharing_audio, |ui| {
                switch(ui, &mut sharing_audio, "Share audio");
            });
            if !active {
                self.host.audio = sharing_audio;
            } else if !sharing_audio && self.host.audio {
                self.host.mute_audio();
            }
            ui.add_space(2.);
            let progress = self.host.progress();
            if let Some((hevc, hardware)) = progress.encoder {
                ui.colored_label(
                    c.muted,
                    format!(
                        "{} · {} · {:.1} Mbps",
                        if hevc { "HEVC" } else { "H.264" },
                        if hardware {
                            "Hardware"
                        } else {
                            "Software fallback"
                        },
                        progress.kbps as f32 / 1000.
                    ),
                );
            } else {
                detail(
                    ui,
                    if self.host.switch {
                        "The viewer can choose any listed display."
                    } else {
                        "Only the selected display is shared."
                    },
                );
            }
            if progress.audio_failed {
                ui.colored_label(c.warning, "Audio unavailable. Video is still live.");
            }
        });
    }

    fn status(&mut self, ui: &mut Ui) {
        let p = self.host.progress();
        let active = self.host.active();
        let mode = self.host.mode();
        let controlling = mode == Mode::Control;
        let access = mode != Mode::Viewing;
        let title = if controlling {
            "Live · Control"
        } else if mode == Mode::Paused {
            "Live · Paused"
        } else if p.viewer.is_some() {
            "Live · View Only"
        } else if self.host.busy() {
            "Starting…"
        } else if active {
            "Waiting for viewer"
        } else {
            "Ready"
        };
        panel(ui, |ui| {
            let c = palette(ui);
            let small = ui.available_width() < 347.;
            let mut start = false;
            let mut stop = false;
            let button = |ui: &mut Ui| {
                if active {
                    stop = action(
                        ui,
                        "Stop",
                        RED,
                        if small { ui.available_width() } else { 92. },
                        true,
                    )
                    .clicked();
                } else {
                    start = action(
                        ui,
                        "Start Sharing",
                        BLUE,
                        if small { ui.available_width() } else { 124. },
                        self.host.can_start(),
                    )
                    .clicked();
                }
            };
            let label = |ui: &mut Ui| {
                let (r, _) = ui.allocate_exact_size(vec2(12., 16.), Sense::hover());
                ui.painter().circle_filled(
                    r.center(),
                    5.,
                    if controlling {
                        c.warning
                    } else if active {
                        c.live
                    } else {
                        c.muted
                    },
                );
                ui.label(RichText::new(title).size(19.).family(heading_face()));
            };
            if !active && self.host.viewers().is_empty() {
                ui.horizontal(label);
            } else if small {
                ui.horizontal(label);
                let mut button = button;
                button(ui);
            } else {
                row(ui, label, button);
            }
            if start && self.shell.local() {
                self.host.start();
            }
            if stop {
                self.host.stop();
            }
            if let Some(grant) = segments(
                ui,
                access,
                ["View Only", "Control"],
                p.ready.is_some() || access,
            ) {
                if grant {
                    if let Some(scope) = p.ready {
                        self.dialog = Some(Dialog::Control(scope));
                    }
                } else {
                    self.host.revoke();
                }
            }
            let hint = if self.host.pending() {
                "Waiting for Windows to release held input."
            } else if mode == Mode::Paused {
                "Viewer paused input. View Only revokes access."
            } else if controlling {
                "View Only immediately releases all held input."
            } else if self.host.viewers().is_empty() {
                "Pair a viewer before starting a share."
            } else if active && p.viewer.is_none() {
                "Open Nearview on a paired device and choose Connect."
            } else if p.viewer.is_some() {
                "Only you can approve control for this viewer."
            } else {
                "Every new share starts in View Only."
            };
            detail(ui, hint);
        });
    }
    fn roster(&mut self, ui: &mut Ui) {
        panel(ui, |ui| {
            let empty = self.host.viewers().is_empty();
            let connected = self.host.progress().viewer;
            row(
                ui,
                |ui| title(ui, "Paired Devices"),
                |ui| {
                    if !empty
                        && ui
                            .add_enabled(!self.host.busy(), Button::new("+ Pair Device"))
                            .clicked()
                    {
                        self.pair();
                    }
                },
            );
            if empty {
                ui.label("No devices paired");
                detail(
                    ui,
                    "Use Scan QR or Paste Code in Nearview on your phone, tablet or computer.",
                );
                ui.add_space(4.);
                if action(ui, "+ Pair Device", BLUE, ui.available_width(), true).clicked() {
                    self.pair();
                }
            } else {
                let mut devices = self.host.viewers().to_vec();
                devices.sort_by_key(|v| !connected.as_ref().is_some_and(|d| v.peer.id() == d.id()));
                ScrollArea::vertical()
                    .id_salt("devices")
                    .max_height(145.)
                    .auto_shrink([false, true])
                    .show(ui, |ui| {
                        let c = palette(ui);
                        ui.spacing_mut().item_spacing.y = 5.;
                        ui.set_width(ui.available_width() - 7.);
                        for viewer in devices {
                            let is_connected = connected
                                .as_ref()
                                .is_some_and(|d| viewer.peer.id() == d.id());
                            let name = viewer.name();
                            ui.push_id(viewer.peer.id(), |ui| {
                                ui.separator();
                                let narrow = ui.available_width() < 362.;
                                let left = |ui: &mut Ui| {
                                    device(ui, viewer.kind.name());
                                    let label = RichText::new(&name).size(14.).color(c.ink);
                                    if is_connected {
                                        ui.vertical(|ui| {
                                            ui.spacing_mut().item_spacing.y = 1.;
                                            ui.label(label);
                                            ui.label(
                                                RichText::new("Connected").size(12.).color(c.live),
                                            );
                                        });
                                    } else {
                                        ui.label(label);
                                    }
                                };
                                let buttons = |ui: &mut Ui| {
                                    if quiet(ui, "Remove").clicked() {
                                        self.dialog = Some(Dialog::Remove(viewer.peer.clone()));
                                    }
                                    ui.add_space(7.);
                                    if quiet(ui, "Verify ID").clicked() {
                                        self.dialog = Some(Dialog::Verify(viewer.peer.clone()));
                                    }
                                };
                                if narrow {
                                    ui.horizontal(left);
                                    ui.horizontal(|ui| {
                                        ui.with_layout(
                                            Layout::right_to_left(Align::Center),
                                            buttons,
                                        );
                                    });
                                } else {
                                    row(ui, left, buttons);
                                }
                            });
                        }
                    });
            }
        });
    }
    fn connection(&mut self, ui: &mut Ui) {
        panel(ui, |ui| {
            let active = self.host.active();
            let p = self.host.progress();
            row(
                ui,
                |ui| title(ui, "Connection"),
                |ui| {
                    if let Some(route) = p.route {
                        use nearview_core::p2p::PathKind::*;
                        detail(
                            ui,
                            match route {
                                Lan => "Local",
                                Direct => "Direct P2P",
                                Relay => "Relay",
                                CustomRelay => "Custom relay",
                            },
                        );
                    }
                },
            );
            if let Some(local) = segments(ui, self.host.local, ["Anywhere", "Local Wi-Fi"], !active)
            {
                self.host.local = local;
            }
            if self.host.local {
                ui.add_enabled_ui(!active, |ui| {
                    self.network(ui);
                });
            } else {
                row(
                    ui,
                    |ui| {
                        detail(
                            ui,
                            if self.host.custom {
                                "Relay · Custom"
                            } else {
                                "Relay · Auto"
                            },
                        )
                    },
                    |ui| {
                        if quiet(ui, "Relay Settings").clicked() {
                            self.dialog = Some(Dialog::Relays);
                        }
                    },
                );
            }
        });
    }
    fn network(&mut self, ui: &mut Ui) {
        let net = self.host.network;
        let fmt = |n: crate::route::Network| format!("{} / {}", n.address, n.prefix);
        ComboBox::from_id_salt("private-network")
            .width(ui.available_width())
            .selected_text(
                net.map(fmt)
                    .unwrap_or_else(|| "No private IPv4 connection".into()),
            )
            .show_ui(ui, |ui| {
                for n in &self.host.networks {
                    ui.selectable_value(&mut self.host.network, Some(*n), fmt(*n));
                }
            });
    }
    fn stack(&mut self, ui: &mut Ui) {
        self.status(ui);
        ui.add_space(6.);
        self.roster(ui);
        ui.add_space(6.);
        self.connection(ui);
    }

    fn qr_card(&mut self, ui: &mut Ui) {
        let Some(Pair::Code(code, expiry)) = &self.host.pair else {
            return;
        };
        let left = expiry.saturating_sub(unix_time().unwrap_or(u64::MAX));
        let mut refresh = false;
        if self.qr.is_none() {
            self.qr = code_pixels(code).map(|image| {
                ui.ctx()
                    .load_texture("Invitation", image, TextureOptions::NEAREST)
            });
        }
        ui.vertical_centered(|ui| {
            if left == 0 {
                ui.label("This code has expired.");
            } else if let Some(image) = &self.qr {
                let p = ui.ctx().pixels_per_point();
                let cells = image.size()[0] as f32;
                let target = (ui.available_width() - 24.).min(288.);
                let scale = (target * p / cells).floor().max(1.);
                let side = cells * scale / p;
                let (card, _) =
                    ui.allocate_exact_size(egui::Vec2::splat(side + 22.), Sense::hover());
                ui.painter().rect_filled(card, 16, WHITE);
                let origin = card.center() - egui::Vec2::splat(side / 2.);
                let snap = pos2((origin.x * p).round() / p, (origin.y * p).round() / p);
                ui.painter().image(
                    image.id(),
                    Rect::from_min_size(snap, egui::Vec2::splat(side)),
                    Rect::from_min_max(pos2(0., 0.), pos2(1., 1.)),
                    WHITE,
                );
            } else {
                detail(ui, "Use Copy Code on this computer.");
            }
            ui.add_space(3.);
            ui.label("1. Open Nearview on your phone, tablet, or computer.");
            ui.label("2. Choose Scan QR and point the camera here.");
            ui.add_space(4.);
            if action(
                ui,
                if self
                    .copied
                    .is_some_and(|t| t.elapsed() < Duration::from_secs(2))
                {
                    "Copied!"
                } else {
                    "Copy Code"
                },
                BLUE,
                150.,
                left > 0,
            )
            .clicked()
            {
                ui.ctx().copy_text(code.to_string());
                self.copied = Some(Instant::now());
            }
            if left > 0 {
                detail(
                    ui,
                    format!("Single use · Expires in {}:{:02}", left / 60, left % 60),
                );
            }
            refresh = quiet(ui, "New Code").clicked();
        });
        if refresh {
            self.pair();
        }
    }
    fn ids(&self, ui: &mut Ui, d: &Destination) {
        for (title, id) in [
            ("This computer", self.host.fingerprint()),
            ("Viewer", d.fingerprint()),
        ] {
            detail(ui, title);
            let code = id.display();
            ui.label(
                RichText::new(format!("{}\n{}", &code[..19], &code[20..]))
                    .monospace()
                    .size(18.),
            );
        }
    }
    fn modal_header(&mut self, ui: &mut Ui, name: &str) {
        let mut close = false;
        row(
            ui,
            |ui| title(ui, name),
            |ui| {
                close = quiet(ui, "Close").clicked();
            },
        );
        if close {
            self.close();
        }
        ui.add_space(5.);
    }
    fn pairing(&mut self, ui: &mut Ui) {
        self.modal_header(ui, "Pair Device");
        match &self.host.pair {
            Some(Pair::Code(..)) => self.qr_card(ui),
            Some(Pair::Review(peer, kind)) => {
                ui.label(format!("Pair this {}?", friendly(*kind)));
                detail(ui, "Check both IDs on the viewer before approving.");
                self.ids(ui, peer);
                if action(ui, "Pair Device", BLUE, ui.available_width(), true).clicked()
                    && self.shell.local()
                {
                    self.host.confirm();
                }
                if quiet(ui, "Decline").clicked() {
                    self.close();
                }
            }
            Some(Pair::Generating) => {
                ui.label("Creating a single-use code…");
            }
            Some(Pair::Confirming) => {
                ui.label("Waiting for the viewer…");
            }
            Some(Pair::Paired(name, _)) => {
                ui.colored_label(
                    palette(ui).live,
                    RichText::new("Paired!").size(22.).family(heading_face()),
                );
                ui.label(name);
            }
            Some(Pair::Failure(message)) => {
                ui.label(*message);
                if action(ui, "New Code", BLUE, 120., true).clicked() {
                    self.pair();
                }
            }
            None => {}
        }
    }
    fn modal(&mut self, ui: &mut Ui) {
        if self.host.pair.is_some() {
            self.pairing(ui);
            return;
        }
        let name = match &self.dialog {
            Some(Dialog::Settings) => "Settings",
            Some(Dialog::Relays) => "Relay Settings",
            Some(Dialog::Verify(_)) => "Verify ID",
            Some(Dialog::Remove(_)) => "Remove device?",
            Some(Dialog::Control(_)) => "Allow control?",
            None => return,
        };
        self.modal_header(ui, name);
        match &self.dialog {
            Some(Dialog::Settings) => {
                if let Some(light) = segments(ui, !self.dark, ["Dark", "Light"], true) {
                    self.dark = !light;
                    appearance(ui.ctx(), self.dark);
                }
                ui.add_enabled_ui(!self.host.active(), |ui| {
                    switch(ui, &mut self.host.nearby, "Show in Nearby Computers");
                    if self.host.nearby {
                        self.network(ui);
                    }
                });
                detail(ui,"Share an anonymous Wi-Fi address hint while sharing. Pairing still requires your approval.");
                ui.separator();
                title(ui, "About Nearview");
                detail(ui, format!("Windows Host · {}", env!("CARGO_PKG_VERSION")));
                if quiet(ui, "Support Nearview").clicked() {
                    ui.ctx().open_url(egui::OpenUrl::new_tab(SUPPORT.trim()));
                }
            }
            Some(Dialog::Relays) => {
                let can_edit = !self.host.active();
                if !can_edit {
                    detail(ui, "Stop sharing to change your relay.");
                }
                if let Some(custom) =
                    segments(ui, self.host.custom, ["Auto", "Custom Relays"], can_edit)
                {
                    self.host.custom = custom;
                }
                if self.host.custom {
                    detail(ui,"Enter one HTTPS origin per line. Pair again after changing the relay list.");
                    if ui
                        .add_enabled(
                            can_edit,
                            egui::TextEdit::multiline(&mut self.host.relays)
                                .hint_text("https://relay.example.org")
                                .desired_rows(4)
                                .desired_width(ui.available_width()),
                        )
                        .changed()
                    {
                        self.host.relays_changed();
                    }
                    if ui.button("Test Relays").clicked() {
                        self.host.test_relays();
                    }
                    detail(ui, &self.host.probe);
                } else {
                    detail(ui,"Nearview tries a direct connection and can use the default encrypted relay path.");
                }
            }
            Some(Dialog::Verify(d)) => {
                self.ids(ui, d);
                detail(ui, "Compare both IDs on the paired viewer.");
            }
            Some(Dialog::Remove(d)) => {
                let device = d.clone();
                if let Some(v) = self
                    .host
                    .viewers()
                    .iter()
                    .find(|v| v.peer.id() == device.id())
                {
                    ui.label(format!("{} will need to pair again.", v.name()));
                }
                detail(
                    ui,
                    "This immediately disconnects this viewer and releases its held input.",
                );
                if action(ui, "Remove", RED, ui.available_width(), true).clicked()
                    && self.shell.local()
                {
                    self.host.remove(&device);
                    self.close();
                }
            }
            Some(Dialog::Control(scope)) => {
                let scope = *scope;
                let name = self
                    .host
                    .viewers()
                    .iter()
                    .find(|v| v.peer.fingerprint() == scope.peer)
                    .map(|v| v.name())
                    .unwrap_or_default();
                ui.label(format!(
                    "{name} can use the keyboard and pointer in any application."
                ));
                detail(ui, "Use View Only or Stop to revoke access immediately.");
                if action(
                    ui,
                    "Allow Control",
                    AMBER,
                    ui.available_width(),
                    self.host.progress().ready == Some(scope),
                )
                .clicked()
                    && self.shell.local()
                {
                    self.host.approve(scope);
                    self.close();
                }
            }
            None => {}
        }
    }
}

impl Dashboard {
    fn dispatch(&mut self, ctx: &Context, command: Command) {
        match command {
            Command::Open => {
                ctx.send_viewport_cmd(egui::ViewportCommand::Minimized(false));
                ctx.send_viewport_cmd(egui::ViewportCommand::Focus);
            }
            Command::Pair => {
                self.dispatch(ctx, Command::Open);
                self.pair();
            }
            Command::Revoke => {
                self.host.revoke();
                if matches!(self.dialog, Some(Dialog::Control(_))) {
                    self.close();
                }
            }
            Command::Stop => {
                self.close();
                self.host.stop();
            }
            Command::DisplayChanged => {
                self.close();
                self.host.stop();
                self.host.refresh();
                self.host.notice =
                    Some("Display changed. Check the preview before starting a new share.");
            }
        }
    }
    pub fn view(&mut self, ctx: &Context) {
        self.host.update();
        for cmd in self.shell.commands() {
            self.dispatch(ctx, cmd);
        }
        if ctx.input_mut(|i| {
            i.consume_key(
                egui::Modifiers::COMMAND | egui::Modifiers::SHIFT,
                egui::Key::S,
            )
        }) {
            self.dispatch(ctx, Command::Stop);
        }
        if self.host.pair.is_none() {
            self.qr = None;
            self.copied = None;
            if self.dialog.is_none() {
                if ctx.input_mut(|i| i.consume_key(egui::Modifiers::COMMAND, egui::Key::N)) {
                    self.pair();
                } else if ctx
                    .input_mut(|i| i.consume_key(egui::Modifiers::COMMAND, egui::Key::Comma))
                {
                    self.dialog = Some(Dialog::Settings);
                }
            }
        }
        let c = colors(self.dark);
        let area = ctx.content_rect();
        let inset = if area.width() < 560. { 16 } else { 24 };
        egui::CentralPanel::default()
            .frame(
                Frame::new()
                    .fill(c.page)
                    .inner_margin(Margin::symmetric(inset, 18)),
            )
            .show(ctx, |ui| {
                self.header(ui);
                ui.add_space(6.);
                if let Some(notice) = self.host.notice {
                    Frame::new()
                        .fill(c.raised)
                        .corner_radius(10)
                        .inner_margin(10)
                        .show(ui, |ui| {
                            ui.set_min_width(ui.available_width());
                            ui.horizontal_wrapped(|ui| {
                                ui.colored_label(c.warning, notice);
                                if quiet(ui, "Dismiss").clicked() {
                                    self.host.notice = None;
                                }
                            });
                        });
                }
                ScrollArea::vertical()
                    .id_salt("dashboard")
                    .auto_shrink([false, false])
                    .show(ui, |ui| {
                        ui.spacing_mut().item_spacing.x = 18.;
                        if ui.available_width() >= 792. {
                            ui.columns(2, |cols| {
                                for col in cols.iter_mut() {
                                    col.spacing_mut().item_spacing.x = 8.;
                                }
                                self.source(&mut cols[0]);
                                self.stack(&mut cols[1]);
                            });
                        } else {
                            ui.spacing_mut().item_spacing.x = 8.;
                            self.status(ui);
                            ui.add_space(6.);
                            if self.host.viewers().is_empty() {
                                self.roster(ui);
                                ui.add_space(6.);
                                self.source(ui);
                            } else {
                                self.source(ui);
                                ui.add_space(6.);
                                self.roster(ui);
                            }
                            ui.add_space(6.);
                            self.connection(ui);
                        }
                        ui.add_space(8.);
                    });
            });
        if self.dialog.is_some() || self.host.pair.is_some() {
            let sheet = egui::Modal::new(Id::new("host sheet"))
                .frame(
                    Frame::new()
                        .fill(c.card)
                        .stroke(Stroke::new(1_f32, c.line))
                        .corner_radius(16)
                        .inner_margin(22),
                )
                .show(ctx, |ui| {
                    ui.set_width((area.width() - 76.).clamp(240., 390.));
                    // A floating area remembers its last content height. The
                    // compact "Creating" state must never cap the later QR.
                    // Offer the viewport budget on each frame, then shrink
                    // back to the actual body and reserve space for Stop.
                    let budget =
                        (area.height() - if self.host.active() { 142. } else { 82. }).max(220.);
                    ScrollArea::vertical()
                        .min_scrolled_height(budget)
                        .max_height(budget)
                        .auto_shrink([false, true])
                        .show(ui, |ui| {
                            self.modal(ui);
                        });
                    if self.host.active() {
                        ui.separator();
                        if action(ui, "Stop Sharing", RED, ui.available_width(), true).clicked() {
                            self.dispatch(ctx, Command::Stop);
                        }
                    }
                });
            if sheet.should_close() {
                self.close();
            }
        }
        self.shell.indicator(if self.host.active() {
            self.host.selected_monitor().map(|m| m.bounds)
        } else {
            None
        });
        let interval = if self.host.active() || self.host.loading || self.host.pair.is_some() {
            70
        } else {
            300
        };
        ctx.request_repaint_after(Duration::from_millis(interval));
    }
}
impl eframe::App for Dashboard {
    fn update(&mut self, ctx: &Context, _frame: &mut eframe::Frame) {
        self.view(ctx);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn invitation_is_opaque_black_and_white_with_six_quiet_modules() {
        let code = "nearview://sample/".repeat(15);
        let qr = code_pixels(&code).unwrap();
        let n = qr.size[0];
        let raw = QrCode::with_error_correction_level(code.as_bytes(), EcLevel::M).unwrap();
        assert_eq!(qr.size, [raw.width() + 12; 2]);
        for y in 0..n {
            for x in 0..n {
                let black = (6..n - 6).contains(&x)
                    && (6..n - 6).contains(&y)
                    && raw[(x - 6, y - 6)] == Color::Dark;
                assert_eq!(
                    qr.pixels[y * n + x],
                    if black { Color32::BLACK } else { WHITE }
                );
            }
        }
        assert!(code_pixels(&"a".repeat(8192)).is_none());
    }
}
