//! WASAPI is requested at the wire sample rate. Feed only complete 10 ms
//! stereo blocks to Opus. The audio thread never blocks the video producer.
use nearview_core::{
    wire::{Kind, Packet},
    Error, Result,
};
use opus_pure::{Application, OpusEncoder};

pub const RATE: u32 = 48_000;
pub const FRAMES: usize = 480;
pub const SAMPLES: usize = FRAMES * 2;
pub const SPAN_NS: u64 = 10_000_000;

pub struct Audio {
    codec: OpusEncoder,
    pcm: [f32; SAMPLES],
    used: usize,
    id: u64,
    stamp: u64,
}
impl Audio {
    pub fn new() -> Result<Self> {
        let mut codec =
            OpusEncoder::new(RATE as i32, 2, Application::Audio).map_err(|_| Error::Media)?;
        codec.bitrate_bps = 96_000;
        codec.complexity = 5;
        Ok(Self {
            codec,
            pcm: [0.; SAMPLES],
            used: 0,
            id: 0,
            stamp: 0,
        })
    }
    pub fn push(
        &mut self,
        session: u64,
        input: &[i16],
        now_ns: u64,
        mut deliver: impl FnMut(Packet),
    ) -> Result<()> {
        if !input.len().is_multiple_of(2) || input.len() > RATE as usize * 2 {
            return Err(Error::Media);
        }
        // Stamp from the same monotonic origin as video feedback. Preserve
        // intra-batch spacing rather than assigning a single burst timestamp.
        let mut left = input.len();
        for sample in input {
            self.pcm[self.used] = f32::from(*sample) / 32768.;
            self.used += 1;
            left -= 1;
            if self.used == SAMPLES {
                let mut out = [0; 1275];
                let n = self
                    .codec
                    .encode(&self.pcm, FRAMES, &mut out)
                    .map_err(|_| Error::Media)?;
                if !(1..=out.len()).contains(&n) {
                    return Err(Error::Media);
                }
                let end = now_ns
                    .saturating_sub(left as u64 * 1_000_000_000 / (2 * u64::from(RATE)))
                    .max(1);
                self.stamp = if self.stamp == 0 || end > self.stamp + 4 * SPAN_NS {
                    end
                } else {
                    self.stamp + SPAN_NS
                };
                self.id += 1;
                let mut body = self.stamp.to_be_bytes().to_vec();
                body.extend(&out[..n]);
                deliver(Packet::new(Kind::Opus, session, self.id, body)?);
                self.used = 0;
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn fragmented_stereo_loopback_decodes_in_ten_millisecond_units() {
        std::thread::Builder::new()
            .stack_size(12 << 20)
            .spawn(|| {
                let mut audio = Audio::new().unwrap();
                let mut decoder = opus_pure::OpusDecoder::new(48_000, 2).unwrap();
                let mut clock = nearview_core::media::AudioClock::default();
                let input: Vec<_> = (0..SAMPLES * 5)
                    .map(|n| ((n / 2) as f32 * 0.0576).sin().mul_add(12000., 0.) as i16)
                    .collect();
                let mut now = 100_000_000;
                let mut packets = vec![];
                for chunk in input.chunks(320) {
                    now += 3_333_333;
                    audio.push(5, chunk, now, |p| packets.push(p)).unwrap();
                }
                assert_eq!(packets.len(), 5);
                let mut signal = false;
                for (i, p) in packets.into_iter().enumerate() {
                    let block = clock
                        .accept(p, now + i as u64 * SPAN_NS, false)
                        .unwrap()
                        .unwrap();
                    assert_eq!(block.sequence, i as u64 + 1);
                    let mut pcm = [0.; SAMPLES];
                    assert_eq!(
                        decoder.decode(&block.opus, FRAMES, &mut pcm).unwrap(),
                        FRAMES
                    );
                    signal |= pcm.iter().any(|v| v.abs() > 0.02);
                }
                assert!(signal);
            })
            .unwrap()
            .join()
            .unwrap();
    }
}
