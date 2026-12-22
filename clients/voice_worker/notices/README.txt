ChatOS on-device voice components

Native libraries
  sherpa-onnx v2.0.4, k2-fsa contributors (Apache-2.0.txt)
  https://github.com/k2-fsa/sherpa-onnx/releases/tag/v2.0.4
  ONNX Runtime v1.24.4, Microsoft Corporation (ONNXRuntime-MIT.txt
  and ONNXRuntime-ThirdParty.txt, scoped to the bundled runtime)
  https://github.com/microsoft/onnxruntime/tree/v1.24.4
  Full upstream notices at https://github.com/microsoft/onnxruntime/blob/v1.24.4/ThirdPartyNotices.txt

Rust interfaces and tokenizer (Apache-2.0.txt)
  sherpa-onnx and sherpa-onnx-sys 2.0.4, k2-fsa contributors
  ort and ort-sys 2.0.0-rc.12, https://github.com/pykeio/ort
  sentencepiece-rs 0.2.2, https://github.com/Rayato159/sentencepiece-rs

On-demand models (revisions, hashes and download URLs in VoiceModels.json)
  Streaming Zipformer bilingual zh-en, csukuangfj/k2fsa (Apache-2.0.txt)
  https://huggingface.co/csukuangfj/k2fsa-zipformer-bilingual-zh-en-t
  Silero VAD v6.2, Silero Team (Silero-MIT.txt)
  https://github.com/snakers4/silero-vad/tree/v6.2
  MOSS-TTS-Nano-100M-ONNX and MOSS-Audio-Tokenizer-Nano-ONNX
  OpenMOSS Team (Apache-2.0.txt)
  https://huggingface.co/OpenMOSS-Team/MOSS-TTS-Nano-100M-ONNX
  https://huggingface.co/OpenMOSS-Team/MOSS-Audio-Tokenizer-Nano-ONNX

ChatOS adapted the OpenMOSS prompt template and ONNX inference sequence
for streaming Rust inference with cancellation. Only the fixed sampling
graphs and prompt token IDs are used. No demo voices or recordings are
provided with the application.
https://github.com/OpenMOSS/MOSS-TTS-Nano/tree/dc75ef90620157bc73cd2950614c79b4eba3ee01
