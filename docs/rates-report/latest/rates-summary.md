# 验证前 / 验证后识别率与翻译率对照（B-4）

固定 10 句语料（含数字/时间、短碎片、长句、重复短句）；A=验证关，B=规则开，C=规则+复核4B，D=规则+复核0.8B（与当前翻译模型相同）。

> 注意：本脚本是**规则/结果契约夹具**（`measurement_kind=contract_fixture`），语料、延迟和修正文本为固定值，不调用真实 ASR/翻译/复核模型；**不能作为真实准确率或延迟证据**。真实全链路评测见 `eval/run.sh`。

| 指标 | A | B | C | D |
|---|---|---|---|---|
| shown_rate | 0.900 | 0.900 | 0.900 | 0.900 |
| translated_nonempty_rate | 1.000 | 1.000 | 1.000 | 1.000 |
| translated_valid_rate | 0.000 | 1.000 | 1.000 | 0.778 |
| degraded_rate | 0.000 | 0.000 | 0.000 | 0.000 |
| fallback_machine_rate | 0.000 | 0.000 | 0.000 | 0.000 |
| review_adopted | 0 | 0 | 2 | 0 |
| review_rejected | 0 | 0 | 0 | 2 |
| latency_p50_ms | 110 | 125 | 145 | 130 |
| latency_p95_ms | 155 | 170 | 190 | 175 |
| cutter_stall_sec | 0.00 | 0.00 | 0.00 | 0.00 |

逐句明细见 `rates-detail.csv`。

门禁：cutter_stall_sec == 0；shown_rate / translated_nonempty_rate 相对 A 下降 ≤ 5%；所有配置必须带 contract_fixture 标记。
本夹具不作为识别率/翻译正确率/复核正确率的证据。
