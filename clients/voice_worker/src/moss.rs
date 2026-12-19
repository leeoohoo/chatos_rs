// CPU inference for OpenMOSS MOSS-TTS-Nano 100M ONNX, revision 1a901c37.
// The model-specific row layout and cache ordering follow ort_cpu_runtime.py
// (OpenMOSS, Apache-2.0). Only the fixed sampler and streaming graphs are loaded.
use anyhow::{ensure, Context, Result};
use ort::{
    session::{Session, SessionInputValue},
    value::{DynValue, Tensor},
};
use sentencepiece_rs::SentencePieceProcessor;
use serde::Deserialize;
use std::path::Path;

const BOOKS: usize = 16;
const PAD: i32 = 1024;
const WIDTH: usize = BOOKS + 1;
const HIDDEN: usize = 768;

fn graph(dir: &Path, name: &str) -> Result<Session> {
    Ok(Session::builder()?
        .with_intra_threads(2)
        .map_err(|e| anyhow::anyhow!(e.to_string()))?
        .with_inter_threads(1)
        .map_err(|e| anyhow::anyhow!(e.to_string()))?
        .with_intra_op_spinning(false)
        .map_err(|e| anyhow::anyhow!(e.to_string()))?
        .with_inter_op_spinning(false)
        .map_err(|e| anyhow::anyhow!(e.to_string()))?
        .commit_from_file(dir.join(name))?)
}

fn run(graph: &mut Session, values: Vec<DynValue>) -> Result<Vec<DynValue>> {
    let inputs: Vec<SessionInputValue> = values.into_iter().map(Into::into).collect();
    Ok(graph
        .run(inputs.as_slice())?
        .into_iter()
        .map(|(_, v)| v)
        .collect())
}

fn int<const N: usize>(shape: [usize; N], values: Vec<i32>) -> Result<DynValue> {
    Ok(Tensor::from_array((shape, values))?.into_dyn())
}
fn float<const N: usize>(shape: [usize; N], values: Vec<f32>) -> Result<DynValue> {
    Ok(Tensor::from_array((shape, values))?.into_dyn())
}

pub fn encode(dir: &Path, mut mono: Vec<f32>) -> Result<Vec<i32>> {
    let n = mono.len();
    ensure!((3 * 48000..=15 * 48000).contains(&n));
    ensure!(mono.iter().all(|s| s.is_finite() && s.abs() <= 1.5));
    ensure!(
        mono.iter().filter(|s| s.abs() > 0.01).count() > 4800,
        "silent reference"
    );
    mono.extend_from_within(..);
    let mut encoder = graph(dir, "moss_audio_tokenizer_encode.onnx")?;
    let out = run(
        &mut encoder,
        vec![float([1, 2, n], mono)?, int([1], vec![n as i32])?],
    )?;
    let len = out[1].try_extract_tensor::<i32>()?.1[0] as usize;
    let codes = out[0].try_extract_tensor::<i32>()?.1;
    Ok(codes
        .get(..len * BOOKS)
        .context("invalid reference length")?
        .to_vec())
}

#[derive(Deserialize)]
struct Prompt {
    user_prompt_prefix_token_ids: Vec<i32>,
    user_prompt_after_reference_token_ids: Vec<i32>,
    assistant_prompt_prefix_token_ids: Vec<i32>,
}

fn row(id: i32) -> [i32; WIDTH] {
    let mut row = [PAD; WIDTH];
    row[0] = id;
    row
}

fn prompt(codes: &[i32], tokens: &[usize]) -> Result<Vec<i32>> {
    ensure!(
        (32 * BOOKS..=200 * BOOKS).contains(&codes.len())
            && codes.len().is_multiple_of(BOOKS)
            && codes.iter().all(|v| (0..PAD).contains(v))
    );
    ensure!(!tokens.is_empty() && tokens.len() <= 180);
    let p: Prompt = serde_json::from_str(include_str!("prompt.json"))?;
    let mut ids = Vec::new();
    for id in p.user_prompt_prefix_token_ids {
        ids.extend(row(id));
    }
    ids.extend(row(6));
    for frame in codes.chunks_exact(BOOKS) {
        ids.push(8);
        ids.extend(frame);
    }
    ids.extend(row(7));
    for id in p.user_prompt_after_reference_token_ids {
        ids.extend(row(id));
    }
    for id in tokens {
        ids.extend(row(*id as i32));
    }
    for id in p.assistant_prompt_prefix_token_ids {
        ids.extend(row(id));
    }
    ids.extend(row(6));
    Ok(ids)
}

// The streaming audio codec has its own offsets and attention state per utterance.
// Never carry these between replies or switch speakers on a live cache.
fn audio_state() -> Result<Vec<DynValue>> {
    let mut state = Vec::new();
    for _ in 0..4 {
        state.push(int([1], vec![0])?);
    }
    for n in [
        500, 500, 500, 500, 800, 800, 1200, 1200, 1600, 1600, 1600, 1600,
    ] {
        state.push(int([1], vec![0])?);
        for _ in 0..2 {
            state.push(float([1, 4, n, 64], vec![0.; 4 * n * 64])?);
        }
        state.push(int([1, n], vec![-1; n])?);
    }
    Ok(state)
}

pub struct Moss {
    tokenizer: SentencePieceProcessor,
    prefill: Session,
    decode: Session,
    sampler: Session,
    codec: Session,
    codes: Vec<i32>,
}
impl Moss {
    pub fn new(dir: &Path, codes: Vec<i32>) -> Result<Self> {
        prompt(&codes, &[1])?;
        Ok(Self {
            tokenizer: SentencePieceProcessor::open(dir.join("tokenizer.model"))?,
            prefill: graph(dir, "moss_tts_prefill.onnx")?,
            decode: graph(dir, "moss_tts_decode_step.onnx")?,
            sampler: graph(dir, "moss_tts_local_fixed_sampled_frame.onnx")?,
            codec: graph(dir, "moss_audio_tokenizer_decode_step.onnx")?,
            codes,
        })
    }
    pub fn speak(
        &mut self,
        text: &str,
        cancelled: impl Fn() -> bool,
        mut pcm: impl FnMut(Vec<f32>) -> Result<()>,
    ) -> Result<()> {
        let tokens = self.tokenizer.encode_to_ids(text)?;
        let ids = prompt(&self.codes, &tokens)?;
        let n = ids.len() / WIDTH;
        let mut model = run(
            &mut self.prefill,
            vec![int([1, n, WIDTH], ids)?, int([1, n], vec![1; n])?],
        )?;
        let mut audio = audio_state()?;
        let mut seen = vec![0i32; BOOKS * 1024];
        for step in 0..300 {
            if cancelled() {
                return Ok(());
            }
            let hidden = model.remove(0);
            let h = hidden.try_extract_tensor::<f32>()?.1;
            let result = run(
                &mut self.sampler,
                vec![
                    float([1, HIDDEN], h[h.len() - HIDDEN..].to_vec())?,
                    int([1, BOOKS, 1024], seen.clone())?,
                    float([1], vec![rand::random()])?,
                    float([1, BOOKS], (0..BOOKS).map(|_| rand::random()).collect())?,
                ],
            )?;
            if result[0].try_extract_tensor::<i32>()?.1[0] == 0 {
                ensure!(step > 0, "empty output");
                return Ok(());
            }
            let frame = result[1].try_extract_tensor::<i32>()?.1;
            ensure!(frame.len() == BOOKS);
            let mut next = vec![9];
            for (i, &v) in frame.iter().enumerate() {
                ensure!((0..PAD).contains(&v));
                seen[i * 1024 + v as usize] = 1;
                next.push(v);
            }
            let mut input = vec![int([1, 1, BOOKS], frame.to_vec())?, int([1], vec![1])?];
            input.append(&mut audio);
            audio = run(&mut self.codec, input)?;
            let wave = audio.remove(0);
            let len = audio.remove(0).try_extract_tensor::<i32>()?.1[0] as usize;
            let (_, samples) = wave.try_extract_tensor::<f32>()?;
            let stride = samples.len() / 2;
            ensure!(len <= stride && len <= 48000);
            if len > 0 && !cancelled() {
                pcm((0..len)
                    .map(|i| ((samples[i] + samples[stride + i]) * 0.5).clamp(-1., 1.))
                    .collect())?;
            }
            let mut input = vec![
                int([1, 1, WIDTH], next)?,
                int([1], vec![(n + step) as i32])?,
            ];
            input.append(&mut model);
            model = run(&mut self.decode, input)?;
        }
        anyhow::bail!("speech duration limit")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prompt_contains_whole_codec_frames_and_bounded_text() {
        let codes = [13; 32 * BOOKS];
        let ids = prompt(&codes, &[200, 201]).unwrap();
        assert_eq!(ids.len() % WIDTH, 0);
        assert_eq!(
            ids.chunks_exact(WIDTH).filter(|row| row[0] == 8).count(),
            32
        );
        assert!(ids.chunks_exact(WIDTH).any(|r| r == row(200)));
        assert!(prompt(&codes[1..], &[200]).is_err());
        assert!(prompt(&[PAD; 32 * BOOKS], &[200]).is_err());
        assert!(prompt(&codes, &[1; 181]).is_err());
        assert!(prompt(&codes, &[]).is_err());
    }

    #[test]
    fn invalid_recording_fails_before_loading_models() {
        for data in [vec![0.; 144000], vec![0.5; 500], vec![f32::NAN; 144000]] {
            assert!(encode(Path::new("unused"), data).is_err());
        }
    }
}
