# 翻译模型（`models/mt`，对应 `docs/项目日志.md` 第 17 条《实时翻译方案》§3.3 的本机 AI 翻译）

来源：`~/LocalEngines/models/`（2026-12-27 实测用的同一份文件）。
这几档是方案 §3.3 里的「本机 AI」翻译后端，和 `../asr/` 是一对：识别 → 翻译。
**现行策略（0.2.2 模型包）：翻译/复核默认官方版（`qwen3.5-4b-official` 高精度包 / `qwen3.5-0.8b` 标准包）；无审查版 `qwen3.5-4b-abliterated` 为独立可选档，不默认、不静默替换。**

| 档位 | 目录 | 磁盘 | 模型文件 | 实测（M2 16GB） |
|---|---|---|---|---|
| 轻 | `qwen3.5-0.8b/` | 1.0GB | `Qwen3.5-0.8B-Q4_K_M-nothink.gguf`（关思考版，Modelfile 用的就是它）、`Qwen3.5-0.8B-Q4_K_M.gguf`（原版） | 整句 0.12–0.19s，内存 341MB；`three thirty` 3/3 漏成「下午三点」，必须带数字兜底 |
| 官方 4B（默认） | `qwen3.5-4b-official/` | 2.5GB | `Qwen3.5-4B-Q4_K_M.gguf` | 官方版，高精度模型包组件 |
| 无审查 4B（可选） | `qwen3.5-4b-abliterated/` | 2.9GB | `Huihui-Qwen3.5-4B-abliterated.Q4_K_M.gguf` + `Huihui-Qwen3.5-4B-abliterated.mmproj-Q8_0.gguf` | 整句 0.43–0.99s，6 句 3 轮全对；建议 2K 上下文（Modelfile 里写的是 32768，跑翻译时改小） |

提示词（实测最短可用）：
`你是实时字幕翻译器。把用户输入的一句话翻译成自然、口语化的简体中文。只输出译文，不要解释，不要加引号。`

- 必须关思考：llama-server 加 `--reasoning off`，Ollama 口径 `think:false`，否则先吐一段思考、延迟翻倍。
- Modelfile 里的 `FROM` 还是 `~/LocalEngines/...` 的绝对路径，换目录用时要改成这里的路径（或 `ollama create -f Modelfile` 时按新路径）。
- 0.8B 不能裸替机翻：原文含数字而译文缺数字 → 回退端侧机翻，或直接上 4B。
- Qwen3-ASR 那批转写模型不能翻译（只做转写），翻译是这里的 Qwen3.5 LLM 的活。
- 用到的服务：llama-server `127.0.0.1:8088/v1/chat/completions`（0.8B）或 LocalModel/Ollama `127.0.0.1:11434/api/chat`（4B）。