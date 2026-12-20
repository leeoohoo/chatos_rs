use crate::Events;
use anyhow::{ensure, Context, Result};
use sherpa_onnx::{
    OnlineRecognizer, OnlineRecognizerConfig, OnlineStream, SileroVadModelConfig, VadModelConfig,
    VoiceActivityDetector,
};
use std::path::Path;

pub struct Ear {
    stream: Option<OnlineStream>,
    model: OnlineRecognizer,
    vad: VoiceActivityDetector,
    previous: String,
    prefix: Vec<f32>,
    partial: Vec<f32>,
    events: Events,
    epoch: u64,
}

impl Ear {
    pub fn new(dir: &Path, events: Events) -> Result<Self> {
        let path = |name: &str| Some(dir.join(name).to_string_lossy().into_owned());
        let mut cfg = OnlineRecognizerConfig::default();
        cfg.model_config.transducer.encoder = path("encoder-epoch-99-avg-1.int8.onnx");
        cfg.model_config.transducer.decoder = path("decoder-epoch-99-avg-1.onnx");
        cfg.model_config.transducer.joiner = path("joiner-epoch-99-avg-1.onnx");
        cfg.model_config.tokens = path("tokens.txt");
        cfg.model_config.num_threads = 2;
        // Bias short turn references without changing the installed Zipformer model.
        cfg.decoding_method = Some("modified_beam_search".into());
        cfg.max_active_paths = 4;
        cfg.model_config.modeling_unit = Some("cjkchar".into());
        cfg.hotwords_buf = Some(
            "上上句\n上一句\n上句话\n上上句话\n前一句\n前两句\n刚才\n"
                .as_bytes()
                .to_vec(),
        );
        cfg.hotwords_score = 1.5;
        let model = OnlineRecognizer::create(&cfg).context("zipformer init")?;
        let cfg = VadModelConfig {
            silero_vad: SileroVadModelConfig {
                model: path("silero_vad.onnx"),
                threshold: 0.5,
                min_silence_duration: 0.35,
                min_speech_duration: 0.16,
                window_size: 512,
                max_speech_duration: 28.0,
            },
            sample_rate: 16000,
            num_threads: 1,
            provider: Some("cpu".into()),
            ..Default::default()
        };
        let vad = VoiceActivityDetector::create(&cfg, 40.).context("vad init")?;
        Ok(Self {
            model,
            vad,
            stream: None,
            previous: String::new(),
            prefix: Vec::new(),
            partial: Vec::new(),
            events,
            epoch: 0,
        })
    }

    pub fn reset(&mut self, epoch: u64) {
        self.epoch = epoch;
        self.vad.reset();
        self.stream = None;
        self.previous.clear();
        self.partial.clear();
        self.prefix.clear();
    }
    fn result(&self, s: &OnlineStream) -> String {
        while self.model.is_ready(s) {
            self.model.decode(s);
        }
        self.model
            .get_result(s)
            .map(|r| {
                r.text
                    .split_whitespace()
                    .filter(|t| *t != "SIL")
                    .collect::<Vec<_>>()
                    .join(" ")
            })
            .unwrap_or_default()
    }
    pub fn finish(&mut self) -> Result<()> {
        if let Some(s) = self.stream.take() {
            s.accept_waveform(16000, &[0.; 8000]);
            s.input_finished();
            let text = self.result(&s);
            self.events.send("final", self.epoch, &text)?;
        }
        self.previous.clear();
        self.prefix.clear();
        Ok(())
    }
    pub fn accept(&mut self, epoch: u64, pcm: Vec<f32>) -> Result<()> {
        if epoch != self.epoch {
            return Ok(());
        }
        ensure!(pcm.len() <= 16000 && pcm.iter().all(|v| v.is_finite()));
        self.partial.extend(pcm);
        while self.partial.len() >= 512 {
            let block: Vec<_> = self.partial.drain(..512).collect();
            self.vad.accept_waveform(&block);
            if self.stream.is_none() && self.vad.detected() {
                self.events.send("onset", epoch, "")?;
                let s = self.model.create_stream();
                if !self.prefix.is_empty() {
                    s.accept_waveform(16000, &self.prefix);
                }
                self.prefix.clear();
                self.stream = Some(s);
            }
            if let Some(s) = &self.stream {
                s.accept_waveform(16000, &block);
                if self.model.is_ready(s) {
                    let text = self.result(s);
                    if !text.is_empty() && self.previous != text {
                        self.events.send("partial", epoch, &text)?;
                        self.previous = text;
                    }
                }
            } else {
                if self.prefix.len() >= 6144 {
                    self.prefix.drain(..512);
                }
                self.prefix.extend(block);
            }
            if !self.vad.is_empty() {
                self.vad.pop();
                self.finish()?;
            }
        }
        Ok(())
    }
}
