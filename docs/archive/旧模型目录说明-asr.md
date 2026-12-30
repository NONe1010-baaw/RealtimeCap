# 识别模型（`models/asr`，对应 `docs/项目日志.md` 第 17 条《实时翻译方案》§3.1 的 4 档）

来源：`~/LocalEngines/models/asr/`（2026-12-27 实测用的同一份文件）。
本机 M2 16GB 实测数据见 `../../docs/项目日志.md` 第 17 条 §3.1（中文 35.2s / 159 字，日语 27.3s / 137 字）。

| 档位    | 目录                         | 磁盘    | 说明                                                                        |
| ----- | -------------------------- | ----- | ------------------------------------------------------------------------- |
| ≤4GB  | `sense-voice/`             | 228MB | SenseVoice int8 + `silero_vad.onnx`（VAD 分段）。语言：中英日韩粤。CER 中 10.1% / 日 6.6% |
| 8GB   | `zipformer-zh-en/`         | 215MB | Zipformer 中英流式（sherpa-onnx online）。只支持中/英，日语不能用。CER 中 6.9%                |
| 16GB  | `qwen3-asr-mlx-8bit/`      | 801MB | Qwen3-ASR 0.6B MLX 8bit，2s chunk。CER 中 1.9% / 日 2.9%                      |
| 32GB+ | `qwen3-asr-mlx-8bit-1.7b/` | 2.0GB | Qwen3-ASR 1.7B MLX 8bit，1s chunk。CER 中 1.9% / 日 0.73%                     |

公共文件：`silero_vad.onnx`（VAD，SenseVoice 档用）。

现行模型包口径（0.2.2）：识别只用官方 Qwen3-ASR——标准包用 `qwen3-asr-mlx-8bit`（0.6B，minMemory 8GB），高精度包用 `qwen3-asr-mlx-8bit-1.7b`（1.7B，minMemory 16GB）；`sense-voice` 为 `fallback_only` 兜底识别，`zipformer-zh-en` 为旧流式后端。

注意事项（实测踩过的坑）：
- Zipformer 的 `decoder.onnx` / `joiner.onnx` 必须用 **fp32** 版（目录里 int8 与 fp32 都在，加载时选 `decoder.onnx` / `joiner.onnx`；int8 版会输出重复乱码）。
- Qwen3-ASR 用 MLX 8bit 权重（`weights.safetensors` + config/tokenizer）。
- Whisper / FireRed / qwen3-asr GGUF 不在 4 档内，未复制。