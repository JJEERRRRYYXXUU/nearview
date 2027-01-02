//! All coordinates are physical desktop pixels. Only the inventory contains
//! logical sizes. Negative origins and portrait outputs are normal.
use nearview_core::{
    display::{Display, DisplayInventory},
    pipeline::Cursor,
    Error, Result,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Bounds {
    pub left: i32,
    pub top: i32,
    pub width: u32,
    pub height: u32,
}

impl Bounds {
    pub fn edges(left: i32, top: i32, right: i32, bottom: i32) -> Result<Self> {
        if left >= right || top >= bottom {
            return Err(Error::Media);
        }
        let w = right.abs_diff(left);
        let h = bottom.abs_diff(top);
        if w > 65_536 || h > 65_536 {
            return Err(Error::Media);
        }
        Ok(Self {
            left,
            top,
            width: w,
            height: h,
        })
    }

    pub fn contains(&self, x: i32, y: i32) -> bool {
        x >= self.left
            && y >= self.top
            && x.abs_diff(self.left) < self.width
            && y.abs_diff(self.top) < self.height
    }

    pub fn clamp(&self, x: i32, y: i32) -> (i32, i32) {
        (
            x.clamp(self.left, self.left + self.width as i32 - 1),
            y.clamp(self.top, self.top + self.height as i32 - 1),
        )
    }

    pub fn point(&self, x: u32, y: u32) -> (i32, i32) {
        let offset = |n: u32, len: u32| {
            ((u64::from(n.min(1_000_000)) * u64::from(len - 1) + 500_000) / 1_000_000) as i32
        };
        (
            self.left + offset(x, self.width),
            self.top + offset(y, self.height),
        )
    }

    /// SendInput wants the center of the physical pixel on the entire desktop.
    pub fn normalized(&self, x: i32, y: i32) -> Result<(i32, i32)> {
        if !self.contains(x, y) {
            return Err(Error::ViewOnly);
        }
        let axis = |d: u32, n: u32| ((u64::from(d) * 65536 + 32768) / u64::from(n)) as i32;
        Ok((
            axis(x.abs_diff(self.left), self.width),
            axis(y.abs_diff(self.top), self.height),
        ))
    }

    pub fn cursor(&self, x: i32, y: i32, through: u32) -> Option<Cursor> {
        if !self.contains(x, y) {
            return None;
        }
        let scale = |p: u32, n: u32| (u64::from(p) * 1_000_000 / u64::from((n - 1).max(1))) as u32;
        Some(Cursor {
            x: scale(x.abs_diff(self.left), self.width),
            y: scale(y.abs_diff(self.top), self.height),
            width: self.width as u16,
            height: self.height as u16,
            through,
        })
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Rotation {
    Normal,
    Right,
    Inverted,
    Left,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Monitor {
    pub id: u32,
    pub adapter: u32,
    pub output: u32,
    pub bounds: Bounds,
    pub rotation: Rotation,
    pub dpi: u32,
    pub primary: bool,
}

impl Monitor {
    pub fn label(&self) -> String {
        format!(
            "Display {}{}  ·  {} × {}",
            self.id,
            if self.primary { " (main)" } else { "" },
            self.bounds.width,
            self.bounds.height
        )
    }
    fn descriptor(&self, active: u32) -> Result<Display> {
        let Bounds { width, height, .. } = self.bounds;
        if !(24..=768).contains(&self.dpi)
            || !(1..=16384).contains(&width)
            || !(1..=16384).contains(&height)
        {
            return Err(Error::Media);
        }
        let logical = |px: u32| ((px * 96 + self.dpi / 2) / self.dpi).max(1) as u16;
        Ok(Display {
            id: self.id,
            pixel_width: width as u16,
            pixel_height: height as u16,
            logical_width: logical(width),
            logical_height: logical(height),
            scale_milli: ((self.dpi * 1000 + 48) / 96) as u16,
            primary: self.primary,
            active: self.id == active,
            built_in: false,
        })
    }
}

pub fn inventory(screens: &[Monitor], active: u32) -> Result<DisplayInventory> {
    let list = DisplayInventory(
        screens
            .iter()
            .map(|m| m.descriptor(active))
            .collect::<Result<_>>()?,
    );
    list.validate()?;
    Ok(list)
}

/// Desktop Duplication returns the unrotated surface including row padding.
/// Sample at pixel centers after applying the inverse display transform.
pub struct Surface<'a> {
    pub data: &'a [u8],
    pub pitch: usize,
    pub width: usize,
    pub height: usize,
    pub rotation: Rotation,
}
impl Surface<'_> {
    pub fn sample(&self, w: usize, h: usize, dst: &mut Vec<u8>) -> Result<()> {
        let (sw, sh) = (self.width, self.height);
        if [w, h, sw, sh].iter().any(|n| !(1..=16384).contains(n))
            || w * h > 16_777_216
            || self.pitch < sw * 4
            || self
                .pitch
                .checked_mul(sh)
                .is_none_or(|n| n > self.data.len())
        {
            return Err(Error::Media);
        }
        dst.resize(w * h * 4, 0);
        if self.rotation == Rotation::Normal && w == sw && h == sh {
            for (to, from) in dst
                .chunks_exact_mut(w * 4)
                .zip(self.data.chunks_exact(self.pitch))
            {
                to.copy_from_slice(&from[..4 * w]);
            }
            return Ok(());
        }
        let (rw, rh) = match self.rotation {
            Rotation::Right | Rotation::Left => (sh, sw),
            _ => (sw, sh),
        };
        // The two axes are separable even on a portrait display.
        let xpos: Vec<_> = (0..w)
            .map(|i| {
                let x = (2 * i + 1) * rw / (2 * w);
                match self.rotation {
                    Rotation::Normal => x * 4,
                    Rotation::Right => (sh - 1 - x) * self.pitch,
                    Rotation::Inverted => (sw - 1 - x) * 4,
                    Rotation::Left => x * self.pitch,
                }
            })
            .collect();
        for (j, row) in dst.chunks_exact_mut(4 * w).enumerate() {
            let y = (2 * j + 1) * rh / (2 * h);
            let base = match self.rotation {
                Rotation::Normal => y * self.pitch,
                Rotation::Right => y * 4,
                Rotation::Inverted => (sh - 1 - y) * self.pitch,
                Rotation::Left => (sw - 1 - y) * 4,
            };
            for (pixel, x) in row.as_chunks_mut::<4>().0.iter_mut().zip(&xpos) {
                let start = base + x;
                pixel.copy_from_slice(&self.data[start..start + 4]);
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn negative_origins_and_exact_virtual_pixel_centers() {
        let whole = Bounds::edges(-2160, -120, 3840, 3720).unwrap();
        let left = Bounds::edges(-2160, -120, 0, 3720).unwrap();
        for n in [0, 1, 200_000, 500_000, 999_999, 1_000_000] {
            let (x, y) = left.point(n, n);
            let (a, b) = whole.normalized(x, y).unwrap();
            assert_eq!(
                (
                    whole.left + ((a * 6000) >> 16),
                    whole.top + ((b * 3840) >> 16)
                ),
                (x, y)
            );
            let c = left.cursor(x, y, 18).unwrap();
            assert_eq!(left.point(c.x, c.y), (x, y));
        }
        assert!(left.cursor(0, 0, 1).is_none());
        assert!(whole.normalized(3840, 0).is_err());
    }
    #[test]
    fn dpi_and_selection_do_not_rescale_wire_pixels() {
        let a = Monitor {
            id: 1,
            adapter: 0,
            output: 0,
            dpi: 144,
            primary: true,
            rotation: Rotation::Normal,
            bounds: Bounds::edges(0, 0, 3840, 2160).unwrap(),
        };
        let b = Monitor {
            id: 2,
            output: 1,
            primary: false,
            dpi: 96,
            ..a.clone()
        };
        let screens = [a, b];
        let list = inventory(&screens, 2).unwrap();
        assert_eq!(list.0[0].logical_width, 2560);
        assert_eq!(list.0[0].pixel_width, 3840);
        assert_eq!(list.0[0].scale_milli, 1500);
        assert_eq!(
            DisplayInventory::decode(&list.encode().unwrap()).unwrap(),
            list
        );
        assert!(inventory(&screens, 3).is_err());
    }
    #[test]
    fn rotated_staging_readback_honors_pitch() {
        let mut bytes = vec![255; 32];
        for (i, p) in [0, 4, 8, 16, 20, 24].iter().enumerate() {
            bytes[*p] = i as u8;
        }
        for (rotation, w, expected) in [
            (Rotation::Normal, 3, [0, 1, 2, 3, 4, 5]),
            (Rotation::Right, 2, [3, 0, 4, 1, 5, 2]),
            (Rotation::Inverted, 3, [5, 4, 3, 2, 1, 0]),
            (Rotation::Left, 2, [2, 5, 1, 4, 0, 3]),
        ] {
            let s = Surface {
                data: &bytes,
                pitch: 16,
                width: 3,
                height: 2,
                rotation,
            };
            let mut dst = Vec::new();
            s.sample(w, 6 / w, &mut dst).unwrap();
            assert_eq!(dst.iter().step_by(4).copied().collect::<Vec<_>>(), expected);
            assert!(s.sample(0, 2, &mut dst).is_err());
        }
    }
}
