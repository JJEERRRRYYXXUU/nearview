//! multi_display_v1. Labels are derived from the ordered slot and built-in
//! flag. An untrusted host cannot supply a device name, serial, or markup.
use crate::{wire::Reader, Error, Result};

pub const MAX_DISPLAYS: usize = 32;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Display {
    pub id: u32,
    pub pixel_width: u16,
    pub pixel_height: u16,
    pub logical_width: u16,
    pub logical_height: u16,
    pub scale_milli: u16,
    pub primary: bool,
    pub active: bool,
    pub built_in: bool,
}
fn check(id: u32, width: u16, height: u16, scale: u16) -> Result<()> {
    if id == 0
        || !(1..=16384).contains(&width)
        || !(1..=16384).contains(&height)
        || !(250..=8000).contains(&scale)
    {
        return Err(Error::Malformed);
    }
    Ok(())
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DisplayInventory(pub Vec<Display>);
impl DisplayInventory {
    pub fn validate(&self) -> Result<()> {
        if !(1..=MAX_DISPLAYS).contains(&self.0.len())
            || self.0.iter().filter(|d| d.active).count() != 1
            || self.0.iter().filter(|d| d.primary).count() != 1
        {
            return Err(Error::Malformed);
        }
        for (index, d) in self.0.iter().enumerate() {
            check(d.id, d.pixel_width, d.pixel_height, d.scale_milli)?;
            check(d.id, d.logical_width, d.logical_height, d.scale_milli)?;
            if self.0[..index].iter().any(|p| p.id == d.id) {
                return Err(Error::Malformed);
            }
        }
        Ok(())
    }
    pub fn encode(&self) -> Result<Vec<u8>> {
        self.validate()?;
        let mut out = vec![self.0.len() as u8];
        for d in &self.0 {
            out.extend(d.id.to_be_bytes());
            for n in [
                d.pixel_width,
                d.pixel_height,
                d.logical_width,
                d.logical_height,
                d.scale_milli,
            ] {
                out.extend(n.to_be_bytes());
            }
            out.push(d.primary as u8 | (d.active as u8) << 1 | (d.built_in as u8) << 2);
        }
        Ok(out)
    }
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = Reader(bytes);
        let count = usize::from(r.u8()?);
        if count > MAX_DISPLAYS || r.0.len() != 15 * count {
            return Err(Error::Malformed);
        }
        let mut displays = Vec::with_capacity(count);
        for _ in 0..count {
            let (id, pixel_width, pixel_height, logical_width, logical_height, scale_milli) =
                (r.u32()?, r.u16()?, r.u16()?, r.u16()?, r.u16()?, r.u16()?);
            let flags = r.u8()?;
            if flags & !7 != 0 {
                return Err(Error::Malformed);
            }
            displays.push(Display {
                id,
                pixel_width,
                pixel_height,
                logical_width,
                logical_height,
                scale_milli,
                primary: flags & 1 != 0,
                active: flags & 2 != 0,
                built_in: flags & 4 != 0,
            });
        }
        let value = Self(displays);
        value.validate()?;
        Ok(value)
    }
    pub fn selection(&self, id: u32) -> Result<SelectDisplay> {
        self.0
            .iter()
            .find(|d| d.id == id && !d.active)
            .map(|_| SelectDisplay(id))
            .ok_or(Error::State)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SelectDisplay(pub u32);
impl SelectDisplay {
    pub fn encode(self) -> Result<[u8; 4]> {
        if self.0 == 0 {
            return Err(Error::Malformed);
        }
        Ok(self.0.to_be_bytes())
    }
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = Reader(bytes);
        let value = Self(r.u32()?);
        r.finish()?;
        value.encode()?;
        Ok(value)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DisplaySwitched {
    pub id: u32,
    pub width: u16,
    pub height: u16,
    pub scale_milli: u16,
}
impl DisplaySwitched {
    pub fn encode(self) -> Result<Vec<u8>> {
        check(self.id, self.width, self.height, self.scale_milli)?;
        let mut out = self.id.to_be_bytes().to_vec();
        for n in [self.width, self.height, self.scale_milli] {
            out.extend(n.to_be_bytes());
        }
        Ok(out)
    }
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = Reader(bytes);
        let value = Self {
            id: r.u32()?,
            width: r.u16()?,
            height: r.u16()?,
            scale_milli: r.u16()?,
        };
        r.finish()?;
        check(value.id, value.width, value.height, value.scale_milli)?;
        Ok(value)
    }
}
