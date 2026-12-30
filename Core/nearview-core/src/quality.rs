//! Negotiated desktop quality. The initial offer rides a legal viewer
//! feature report. Until a host answers, all traffic remains v2 compatible.
use crate::{
    wire::{Geometry, Reader},
    Error, Result,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Preset {
    SharpText = 1,
    Balanced,
    DataSaver,
}

impl TryFrom<u8> for Preset {
    type Error = Error;
    fn try_from(value: u8) -> Result<Self> {
        match value {
            1 => Ok(Self::SharpText),
            2 => Ok(Self::Balanced),
            3 => Ok(Self::DataSaver),
            _ => Err(Error::Malformed),
        }
    }
}

impl Preset {
    pub fn offer_id(self) -> u64 {
        0x4e56_5155_414c_0100 | self as u64
    }
    pub fn ceiling(self) -> u8 {
        match self {
            Self::SharpText => 20,
            Self::Balanced => 10,
            Self::DataSaver => 6,
        }
    }
    pub fn fitted(self, width: u16, height: u16) -> Result<(u16, u16)> {
        if !(64..=16384).contains(&width) || !(64..=16384).contains(&height) {
            return Err(Error::Malformed);
        }
        let (long, short) = match self {
            Self::SharpText => (2560., 1600.),
            Self::Balanced => (1920., 1080.),
            Self::DataSaver => (1280., 720.),
        };
        let scale = (long / f64::from(width.max(height)))
            .min(short / f64::from(width.min(height)))
            .min(1.);
        let even = |n: u16| ((f64::from(n) * scale / 2.).round() as u16).min(n / 2) * 2;
        let size = (even(width), even(height));
        Geometry::new(1, size.0, size.1)?;
        Ok(size)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Status {
    pub preset: Preset,
    pub capture: (u16, u16),
    pub coded: Geometry,
    pub ceiling: u8,
    pub detail: u8,
}
impl Status {
    pub fn decode(generation: u64, payload: &[u8]) -> Result<Self> {
        let mut r = Reader(payload);
        let preset = Preset::try_from(r.u8()?)?;
        let capture = (r.u16()?, r.u16()?);
        let coded = Geometry::new(generation, r.u16()?, r.u16()?)?;
        let ceiling = r.u8()?;
        let detail = r.u8()?;
        r.finish()?;
        if preset.fitted(capture.0, capture.1)? != (coded.width, coded.height)
            || !matches!(ceiling, 6 | 10 | 15 | 20)
            || ceiling > preset.ceiling()
            || detail > 4
            || (preset == Preset::DataSaver) != (detail == 0)
        {
            return Err(Error::Malformed);
        }
        Ok(Self {
            preset,
            capture,
            coded,
            ceiling,
            detail,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn native_fit_is_even_and_orientation_independent() {
        for (input, output) in [
            ((2880, 1800), (2560, 1600)),
            ((3840, 2160), (2560, 1440)),
            ((1600, 2560), (1600, 2560)),
            ((1179, 2556), (1178, 2556)),
            ((1440, 900), (1440, 900)),
        ] {
            assert_eq!(Preset::SharpText.fitted(input.0, input.1).unwrap(), output);
        }
        assert_eq!(Preset::Balanced.fitted(2880, 1800).unwrap(), (1728, 1080));
        assert_eq!(Preset::DataSaver.fitted(1800, 2880).unwrap(), (720, 1152));
        assert!(Preset::SharpText.fitted(64, 16384).is_err());
        assert_eq!(Preset::SharpText.offer_id(), 0x4e56_5155_414c_0101);
    }

    #[test]
    fn reject_impossible_dimensions_profiles_and_unbounded_reports() {
        let payload = [1, 11, 64, 7, 8, 10, 0, 6, 64, 20, 3];
        let status = Status::decode(17, &payload).unwrap();
        assert_eq!(status.capture, (2880, 1800));
        assert_eq!(status.coded, Geometry::new(17, 2560, 1600).unwrap());
        for (i, val) in [
            (0, 2),
            (0, 0),
            (1, 0),
            (3, 0),
            (5, 9),
            (7, 8),
            (8, 65),
            (9, 30),
            (9, 8),
            (10, 0),
            (10, 5),
        ] {
            let mut invalid = payload;
            invalid[i] = val;
            assert!(Status::decode(17, &invalid).is_err());
        }
        assert!(Status::decode(0, &payload).is_err());
        assert!(Status::decode(17, &payload[..10]).is_err());
        assert!(Status::decode(17, &[payload.as_slice(), &[3]].concat()).is_err());
    }
}
