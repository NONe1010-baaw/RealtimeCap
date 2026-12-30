# 阶段 3 TED 真实语料盲测 2026-12-30-132607（stage3-ted-blind-final3）

- App 0.2.9 / prompt v1 / 模型：Qwen3-ASR 0.6B + Qwen3.5 0.8B 翻译 + Qwen3.5 4B 官方复核
- 用例：23 段真实 TED 音频 / 29 句参考句子（Ramsey Musallam《3 rules to spark learning》，含交接文档指出的 Maddie/爆炸/Recently 原句）；按 ASR 句末标点切分为 30 句送翻译与复核
- 口径：识别率含分句边界系数；译文可用率=语言合同（非空、非照抄、纯中文无英文残留）；复核改动率=4B 复核返回 FIX 且通过二次校验的句数 / 复核句数

| 指标 | 数值 |
|---|---|
| 音频片段数 | 23 |
| 参考句子数 | 29 |
| 识别句子数 | 30 |
| 识别率 | 98.5 |
| 出句率 | 100.0 |
| 译文可用率 | 100.0 |
| 复核句数 | 30 |
| 复核改动句数 | 11 |
| 复核改动率 | 36.7 |
| 复核OK数 | 17 |
| 复核UNSURE数 | 0 |
| 复核拒绝数 | 2 |
| 严格重译句数 | 0 |
| 翻译墙钟P50ms | 495.9 |
| 翻译墙钟P95ms | 739.7 |
| 复核墙钟P50ms | 648.5 |
| 复核墙钟P95ms | 2095.7 |

## 明细

| id | 识别/译文 | 可用 | 复核 | 终稿 |
|---|---|---|---|---|
| ted-01#1 | I teach chemistry. → 我教化学。 | Y | ok | 我教化学。 |
| ted-02#1 | So more than just explosions, chemistry is everywhere. → 所以，化学不仅仅是爆炸，它无处不在。 | Y | ok | 所以，化学不仅仅是爆炸，它无处不在。 |
| ted-03#1 | Have you ever found yourself at a restaurant spacing out, just doing t → 你有没有过那种感觉，在餐厅里不停地重复着同样的动作？ | Y | ok | 你有没有过那种感觉，在餐厅里不停地重复着同样的动作？ |
| ted-04#1 | Some people nodding yes. → 有些人点头说“是”。 | Y | fix | 有些人点头表示同意。 |
| ted-05#1 | Recently, I showed this to my students, and I just asked them to try a → 最近，我把这个案例展示给了我的学生们，并让他们尝试解释为什么会这样。 | Y | ok | 最近，我把这个案例展示给了我的学生们，并让他们尝试解释为什么会这样。 |
| ted-06#1 | Questions and conversations that followed were fascinating. → 随后的问答环节十分有趣。 | Y | ok | 随后的问答环节十分有趣。 |
| ted-07#1 | Yeah, check out this video that Maddie from my period three class sent → 是的，看看我周三期班麦迪老师发来的这个视频。 | Y | fix | 是的，看看我周三期班麦迪发来的这个视频。 |
| ted-08#1 | Now, obviously, as Maddie's chemistry teacher, I love that she went ho → 当然，当然，作为麦迪老师的化学老师，我非常喜欢她回家继续对刚才在课堂上进行的这种令人发笑的演示着迷。 | Y | fix | 当然，作为麦迪的化学老师，我非常喜欢她回家继续对刚才在课堂上进行的这种令人发笑的演示着迷。 |
| ted-09#1 | What fascinated me more is that Maddie's curiosity took her to a new l → 更让我着迷的是麦迪老师的好奇心让她达到了一个新的高度。 | Y | fix | 更让我着迷的是麦迪的好奇心让她达到了一个新的高度。 |
| ted-10#1 | You look inside that beaker. → 你正在看那个烧杯内部。 | Y | ok | 你正在看那个烧杯内部。 |
| ted-10#2 | You might see a candle. → 你可能看到蜡烛。 | Y | ok | 你可能看到蜡烛。 |
| ted-11#1 | Matt is using temperature to extend this phenomenon, to a new scenario → 马特正在用温度来延长这一现象，并应用到新的场景。 | Y | ok | 马特正在用温度来延长这一现象，并应用到新的场景。 |
| ted-12#1 | Questions and curiosity, like Maddie's, are magnets that draw us towar → 好奇与求知欲，就像麦迪一样，是吸引我们走向教师的磁铁，它们超越了教育中的任何技术或术语。 | Y | fix_rejected | 好奇与求知欲，就像麦迪一样，是吸引我们走向教师的磁铁，它们超越了教育中的任何技术或术语。 |
| ted-13#1 | But if we place these technologies before student inquiry, we can be r → 但如果我们把这些技术放在学生提问之前，我们就会自毁于我们的最大工具——即我们的学生提出的问题。 | Y | ok | 但如果我们把这些技术放在学生提问之前，我们就会自毁于我们的最大工具——即我们的学生提出的问题。 |
| ted-14#1 | In May of 2010, at 35 years old, with a two-year-old at home and my se → 2010 年 5 月，我 35 岁，家中有一个两岁大的孩子，而我的第二个孩子正从路上赶来，我因主动脉基底大动脉瘤被诊断。 | Y | fix | 2010 年 5 月，我 35 岁，家中有一个两岁大的孩子，而我的第二个孩子正待产，我因主动脉基底大动脉瘤被诊断。 |
| ted-15#1 | This led to open heart surgery. → 这导致进行了开胸手术。 | Y | ok | 这导致进行了开胸手术。 |
| ted-15#2 | This is the actual real email from my doctor right there. → 这是医生当面给我的真实邮件。 | Y | fix_rejected | 这是医生当面给我的真实邮件。 |
| ted-16#1 | But I found surprising moments of comfort, in the confidence that my s → 但我在某个时刻发现了令人意外的舒适感，那是因为我那位外科医生所展现出的自信。 | Y | fix | 但我发现了一些令人意外的舒适时刻，源于我那位外科医生所展现出的自信。 |
| ted-16#2 | Where did this guy get this confidence? → 这个自信是怎么来的？ | Y | fix | 这个家伙是从哪儿来的这种自信？ |
| ted-16#3 | The audacity of it. → 这勇气的魄力。 | Y | fix | 它的胆量。 |
| ted-17#1 | So when I asked him, he told me three things. → 所以当我问他时，他告诉我三点事。 | Y | ok | 所以当我问他时，他告诉我三点事。 |
| ted-18#1 | He said, "First, his curiosity drove him to ask hard questions about t → 他说：“首先，他的好奇心驱使他去追问关于程序的问题：哪些问题有效，哪些问题无效。 | Y | ok | 他说：“首先，他的好奇心驱使他去追问关于程序的问题：哪些问题有效，哪些问题无效。 |
| ted-19#1 | Second, embraced and didn't fear the messy process of trial and error— → 第二，拥抱并不怕面对试错的过程——这不可避免的试错过程。 | Y | ok | 第二，拥抱并不怕面对试错的过程——这不可避免的试错过程。 |
| ted-20#1 | Rule number one: Curiosity comes first. → 规则第一条：好奇心第一。 | Y | fix | 规则第一条：好奇心优先。 |
| ted-21#1 | Questions can be windows to great instruction, but not the other way a → 问题可以是窗户，但绝不是窗户是问题。 | Y | fix | 问题可以是通往伟大知识的窗口，但绝非反之。 |
| ted-22#1 | And rule number three: practice reflection. → 第三条：实践反思。 | Y | ok | 第三条：实践反思。 |
| ted-22#2 | What we do is important. → 我们做的事情很重要。 | Y | ok | 我们做的事情很重要。 |
| ted-22#3 | It deserves our care, but it also deserves our revision. → 它值得我们的关怀，但也同样值得我们的修订。 | Y | ok | 它值得我们的关怀，但也同样值得我们的修订。 |
| ted-23#1 | Can we be the surgeons of our classrooms, as if what we are doing one  → 我们能否成为我们教室里的外科医生，仿佛我们今天所做的那件事能挽救生命？ | Y | ok | 我们能否成为我们教室里的外科医生，仿佛我们今天所做的那件事能挽救生命？ |
| ted-23#2 | Our students are worth it. → 我们的学生值得珍惜。 | Y | fix | 我们的学生值得培养。 |
