//! Viewer-side clock matching and role-checked, content-free v2 feedback.
use crate::{
    abr::{Link, PathEstimator},
    p2p::{PathKind, PathSample},
    wire::{capability as cap, Kind, Packet, Reader},
    Error, Result,
};
use std::collections::VecDeque;

pub(crate) struct Stats {
    session: u64,
    flags: u16,
    probes: VecDeque<u64>,
    pub(crate) path: PathEstimator,
    pub(crate) active: Option<PathSample>,
    pub(crate) audio_off: bool,
    pub(crate) audio_drops: u32,
    pub(crate) decoded_audio: u32,
    pub(crate) depth: u8,
    pub(crate) video_drops: u32,
    pub(crate) remote_wan: bool,
    pub(crate) target_kbps: Option<u16>,
    video: VecDeque<(u64, u64)>,
}

impl Stats {
    pub(crate) fn new(session: u64, flags: u16, overlay: bool) -> Self {
        Self {
            session,
            flags,
            probes: VecDeque::new(),
            path: PathEstimator::new(overlay, false),
            active: None,
            audio_off: false,
            audio_drops: 0,
            decoded_audio: 0,
            depth: 0,
            video_drops: 0,
            remote_wan: false,
            target_kbps: None,
            video: VecDeque::with_capacity(10),
        }
    }
    pub(crate) fn observe_active(&mut self, path: PathSample, now: u64) {
        if self.active.is_none_or(|old| old.kind != path.kind) {
            self.path = PathEstimator::new(path.kind != PathKind::Lan, false);
        }
        // Keep the selected path's own floor and smoothed queue, including
        // when one UDP path replaces another without changing its class.
        if self.path.record(path.rtt_ms, now) {
            self.path.minimum = path.minimum_ms;
            self.path.smoothed = path.minimum_ms + path.queue_ms;
            self.path.link = if path.kind == PathKind::Lan {
                Link::Lan
            } else {
                Link::Wan
            };
            self.active = Some(path);
        }
    }
    pub(crate) fn wan(&self) -> bool {
        self.remote_wan || self.path.link == Link::Wan
    }
    fn features(&self) -> bool {
        self.flags & (cap::AUDIO | cap::REFINE | cap::IDLE) != 0
    }

    pub(crate) fn probe(&mut self, now: u64) -> Result<Vec<Packet>> {
        let mut packets = vec![Packet::new(
            Kind::Probe,
            self.session,
            now,
            now.to_be_bytes(),
        )?];
        if self.probes.len() >= 24 {
            self.probes.pop_front();
        }
        self.probes.push_back(now);
        if self.features() {
            packets.push(self.feature_packet(now)?);
        }
        Ok(packets)
    }

    pub(crate) fn feature_packet(&self, id: u64) -> Result<Packet> {
        let mut bytes = vec![1];
        append(&mut bytes, &[0, 0, self.decoded_audio, self.audio_drops]);
        bytes.extend_from_slice(&[self.depth.min(60), u8::from(self.audio_off), 0]);
        append(&mut bytes, &[0, 0, u32::MAX, u32::MAX]);
        Packet::new(Kind::FeatureStats, self.session, id, bytes)
    }

    pub(crate) fn count_video(&mut self, now: u64, bytes: usize) {
        let tick = now / 100_000_000;
        if let Some((last, total)) = self.video.back_mut() {
            if *last == tick {
                *total = total.saturating_add(bytes as u64);
                return;
            }
        }
        if self.video.len() == 10 {
            self.video.pop_front();
        }
        self.video.push_back((tick, bytes as u64));
    }
    pub(crate) fn recent_kbps(&self, now: u64) -> Option<u32> {
        let tick = now / 100_000_000;
        let bytes = self
            .video
            .iter()
            .filter(|(t, _)| tick.saturating_sub(*t) < 10)
            .fold(0u64, |sum, (_, n)| sum.saturating_add(*n));
        (!self.video.is_empty()).then_some((bytes / 125).min(u32::MAX as u64) as u32)
    }

    pub(crate) fn receive(&mut self, p: &Packet, now: u64) -> Result<Option<Packet>> {
        let mut r = Reader(&p.body);
        match p.kind {
            Kind::Echo => {
                let t1 = r.id()?;
                let t2 = r.u64()?;
                let t3 = r.u64()?;
                r.finish()?;
                let Some(index) = self.probes.iter().position(|&id| id == t1 && p.id == id) else {
                    return Ok(None);
                };
                let elapsed = now
                    .checked_sub(t1)
                    .filter(|d| *d <= 30_000_000_000)
                    .ok_or(Error::Malformed)?;
                let remote = t3.checked_sub(t2).ok_or(Error::Malformed)?;
                let ns = elapsed.checked_sub(remote).ok_or(Error::Malformed)?;
                self.probes.drain(..=index);
                if self.active.is_none() {
                    self.path.record(ns as f64 / 1_000_000., now);
                }
                if self.flags & cap::PATH_STATS != 0 {
                    let path = &self.path;
                    let mut bytes = vec![1, u8::from(path.link == Link::Wan), 0, 0];
                    let micros = |ms: f64| {
                        if ms > 0. {
                            ((ms * 1000.).round() as u32).max(1)
                        } else {
                            0
                        }
                    };
                    append(
                        &mut bytes,
                        &[
                            micros(path.latest),
                            micros(path.minimum),
                            micros(path.smoothed),
                            micros(path.jitter),
                            self.video_drops,
                        ],
                    );
                    return Packet::new(Kind::PathStats, self.session, t1, bytes).map(Some);
                }
                return Ok(None);
            }
            Kind::PathStats if self.flags & cap::PATH_STATS != 0 => {
                version(&mut r)?;
                let wan = r.bit()?;
                let kbps = r.u16()?;
                let (latest, min, avg, jitter) = (r.u32()?, r.u32()?, r.u32()?, r.u32()?);
                let _drops = r.u32()?;
                let all = [latest, min, avg, jitter];
                if !(1000..=30_000).contains(&kbps)
                    || all.iter().any(|v| *v > 30_000_000)
                    || (all != [0; 4] && (min == 0 || min > latest || min > avg))
                {
                    return Err(Error::Malformed);
                }
                self.remote_wan = wan;
                self.target_kbps = Some(kbps);
            }
            Kind::FeatureStats if self.features() => {
                version(&mut r)?;
                let (captured, encoded) = (r.u32()?, r.u32()?);
                r.take(8)?;
                let depth = r.u8()?;
                let unavailable = r.bit()?;
                let idle = r.bit()?;
                let _refinements = r.u32()?;
                let entries = r.u32()?;
                r.take(8)?;
                if captured < encoded || depth > 60 || (idle && entries == 0) {
                    return Err(Error::Malformed);
                }
                self.audio_off |= unavailable && self.flags & cap::AUDIO != 0;
            }
            Kind::AudioStats
                if self.flags & (cap::AUDIO | cap::SESSION) == cap::AUDIO | cap::SESSION =>
            {
                version(&mut r)?;
                // The host may only supply connection state and capture/send counts.
                r.bit()?;
                if r.u8()? != 0 || r.u32()? != 0 {
                    return Err(Error::Malformed);
                }
                r.take(16)?;
                if r.take(32)? != [0; 32] {
                    return Err(Error::Malformed);
                }
            }
            _ => return Err(Error::Unsupported),
        }
        r.finish()?;
        Ok(None)
    }
}

fn version(r: &mut Reader<'_>) -> Result<()> {
    if r.u8()? != 1 {
        return Err(Error::Unsupported);
    }
    Ok(())
}
fn append(v: &mut Vec<u8>, counters: &[u32]) {
    for n in counters {
        v.extend_from_slice(&n.to_be_bytes());
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn recent_video_decays_and_offer_only_changes_the_id() {
        let mut stats = Stats::new(9, cap::CURRENT, false);
        assert_eq!(stats.recent_kbps(0), None);
        for i in 0..10 {
            stats.count_video(i * 100_000_000, 87_500);
        }
        assert_eq!(stats.recent_kbps(999_999_999), Some(7000));
        assert_eq!(stats.recent_kbps(1_000_000_000), Some(6300));
        assert_eq!(stats.recent_kbps(2_000_000_000), Some(0));
        let id = crate::quality::Preset::Balanced.offer_id();
        let offer = stats.feature_packet(id).unwrap();
        let ordinary = stats.probe(1).unwrap().remove(1);
        assert_eq!(offer.id, id);
        assert_eq!(offer.body, ordinary.body);
        assert_eq!(offer.kind, Kind::FeatureStats);
    }
    #[test]
    fn echo_matches_an_outstanding_probe_and_excludes_host_processing() {
        let mut s = Stats::new(1, cap::CURRENT, false);
        let query = s.probe(10).unwrap();
        assert_eq!(query.len(), 2);
        assert_eq!(query[1].body.len(), 36);
        let reply = Packet::new(
            Kind::Echo,
            1,
            10,
            [
                10_u64.to_be_bytes(),
                100_u64.to_be_bytes(),
                1100_u64.to_be_bytes(),
            ]
            .concat(),
        )
        .unwrap();
        let report = s.receive(&reply, 4_001_010).unwrap().unwrap();
        assert_eq!(report.id, 10);
        assert_eq!(report.kind, Kind::PathStats);
        assert_eq!(s.path.latest, 4.);
        assert_eq!(&report.body[..8], &[1, 0, 0, 0, 0, 0, 15, 160]);
        assert!(s.receive(&reply, 8_000_000).unwrap().is_none());
        assert_eq!(s.path.latest, 4.);
    }
    #[test]
    fn host_stats_are_negotiated_directional_and_have_no_input_authority() {
        let mut muted = Stats::new(1, cap::REQUIRED, false);
        let mut s = Stats::new(1, cap::CURRENT, false);
        let mut feature = Packet::new(Kind::FeatureStats, 1, 1, [0; 36]).unwrap();
        feature.body[0] = 1;
        feature.body[18] = 1;
        assert!(muted.receive(&feature, 1).is_err());
        s.receive(&feature, 1).unwrap();
        assert!(s.audio_off);
        feature.body[19] = 1;
        assert!(s.receive(&feature, 2).is_err());
        let mut audio = Packet::new(Kind::AudioStats, 1, 1, [0; 55]).unwrap();
        audio.body[0] = 1;
        audio.body[1] = 1;
        s.receive(&audio, 3).unwrap();
        audio.body[54] = 1;
        assert!(s.receive(&audio, 4).is_err());
        let mut path = Packet::new(Kind::PathStats, 1, 1, [0; 24]).unwrap();
        path.body[..4].copy_from_slice(&[1, 1, 4, 176]);
        s.receive(&path, 5).unwrap();
        assert!(s.wan());
        path.body[11] = 1;
        assert!(s.receive(&path, 6).is_err());
    }
}
