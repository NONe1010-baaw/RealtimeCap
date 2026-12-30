# 阶段 3 TED 真实语料盲测 2026-12-30-142628（stage4-friends-blind）

- App 0.2.9 / prompt v1 / 模型：Qwen3-ASR 0.6B + Qwen3.5 0.8B 翻译 + Qwen3.5 4B 官方复核
- 用例：6 段真实 TED 音频 / 54 句参考句子（Ramsey Musallam《3 rules to spark learning》，含交接文档指出的 Maddie/爆炸/Recently 原句）；按 ASR 句末标点切分为 54 句送翻译与复核
- 口径：识别率含分句边界系数；译文可用率=语言合同（非空、非照抄、纯中文无英文残留）；复核改动率=4B 复核返回 FIX 且通过二次校验的句数 / 复核句数

| 指标 | 数值 |
|---|---|
| 音频片段数 | 6 |
| 参考句子数 | 54 |
| 识别句子数 | 54 |
| 识别率 | 71.0 |
| 出句率 | 100.0 |
| 译文可用率 | 100.0 |
| 复核句数 | 54 |
| 复核改动句数 | 13 |
| 复核改动率 | 24.1 |
| 复核OK数 | 39 |
| 复核UNSURE数 | 0 |
| 复核拒绝数 | 2 |
| 严格重译句数 | 3 |
| 翻译墙钟P50ms | 428.3 |
| 翻译墙钟P95ms | 644.5 |
| 复核墙钟P50ms | 545.9 |
| 复核墙钟P95ms | 1179.3 |

## 明细

| id | 识别/译文 | 可用 | 复核 | 终稿 |
|---|---|---|---|---|
| friends-01#1 | Push that man's chair. → 推一下那把椅子。 | Y | ok | 推一下那把椅子。 |
| friends-01#2 | Push that man's chair. → 推一下那人的椅子。 | Y | ok | 推一下那人的椅子。 |
| friends-01#3 | Come on, Daddy! → 来吧，爸爸！ | Y | ok | 来吧，爸爸！ |
| friends-01#4 | Listen to me. → 听我说话。 | Y | ok | 听我说话。 |
| friends-01#5 | It's like all of my life, everyone has always told me you're a shoe, y → 这就像我的一生，别人总说我是一双鞋，我是一双鞋，我是一双鞋，我是一双鞋，今天我就停下了，我说：“如果我不想要变成一双鞋呢？ | Y | fix | 这就像我的一生，别人总说我是一双鞋，我是一双鞋，我是一双鞋，我是一双鞋，今天我就停下了，我说：“如果我不想要做一双鞋呢？ |
| friends-01#6 | What if I want to be a a purse? → 如果我想成为一只钱包呢？ | Y | fix_rejected | 如果我想成为一只钱包呢？ |
| friends-01#7 | You know, or or or a hat?" No, I don't want you to buy me. → 您知道，或者一个帽子吗？不，我不想要您给我买。 | Y | fix | 您知道，或者……一顶帽子？不，我不想要您给我买。 |
| friends-01#8 | Saying that I am a hat, it's a metaphor, Daddy. → 说我是件帽子，那是个比喻，爸爸。 | Y | fix | 说我是一顶帽子，那是个比喻，爸爸。 |
| friends-02#1 | My life. → 我的生活。 | Y | ok | 我的生活。 |
| friends-02#2 | Life. → 生活。 | Y | ok | 生活。 |
| friends-02#3 | Maybe I'll just stay here with Monica. → 也许我就能在这里和莫妮卡待一会儿了。 | Y | ok | 也许我就能在这里和莫妮卡待一会儿了。 |
| friends-02#4 | Well, I guess we've established you staying here with Monica. → 嗯，我猜我们已经确认了你要在这里和莫妮卡待着。 | Y | ok | 嗯，我猜我们已经确认了你要在这里和莫妮卡待着。 |
| friends-02#5 | Well, maybe that's my decision. → 好吧，也许这就是我的决定。 | Y | ok | 好吧，也许这就是我的决定。 |
| friends-02#6 | Well, maybe I don't need your money. → 好吧，也许我不需要你的钱。 | Y | ok | 好吧，也许我不需要你的钱。 |
| friends-03#1 | Baby. → 宝宝。 | Y | ok | 宝宝。 |
| friends-03#2 | Breathe. → 深呼吸。 | Y | ok | 深呼吸。 |
| friends-03#3 | That's it. → 那就好。 | Y | ok | 那就好。 |
| friends-03#4 | Just try to think of nice, calm things. → 试着想一些安静、美好的事吧。 | Y | ok | 试着想一些安静、美好的事吧。 |
| friends-03#5 | Raindrops on roses and. → 雨滴落在玫瑰上。 | Y | fix | 雨滴落在玫瑰上，和。 |
| friends-03#6 | Floor bells and sleigh bells and. → 地铃和拉风铃。 | Y | fix | 地板铃和雪橇铃。 |
| friends-04#1 | Thing with mittens, la la la. → 这件有毛皮大衣的，啦啦啦。 | Y | fix | 带毛线帽的，啦啦啦。 |
| friends-04#2 | Something with strings. → 有些带线的东西。 | Y | ok | 有些带线的东西。 |
| friends-04#3 | I'm all better now. → 我现在好了。 | Y | ok | 我现在好了。 |
| friends-04#4 | Look, this is probably for the best, you know. → 看，这应该是最好的，懂了吗。 | Y | ok | 看，这应该是最好的，懂了吗。 |
| friends-04#5 | Independence, taking control of your life. → 独立，掌控自己的人生。 | Y | ok | 独立，掌控自己的人生。 |
| friends-04#6 | And hey, you need anything, you can always come to Joey. → 嘿，你随时能来找我。 | Y | fix_rejected | 嘿，你随时能来找我。 |
| friends-04#7 | Me and Chandler live right across the hall. → 我和查尔斯住在一楼正对面的地方。 | Y | fix | 我和钱德勒住在一楼正对面的地方。 |
| friends-05#1 | He's away a lot. → 他出去得很多。 | Y | ok | 他出去得很多。 |
| friends-05#2 | Stop hitting on her. → 停止骚扰她。 | Y | ok | 停止骚扰她。 |
| friends-05#3 | It's her wedding day. → 今天是她的婚礼。 | Y | ok | 今天是她的婚礼。 |
| friends-05#4 | What? → 啊？ | Y | ok | 啊？ |
| friends-05#5 | Like there's a rule or something? → 像是有条规则吗？ | Y | ok | 像是有条规则吗？ |
| friends-05#6 | Please don't do that again. → 别再做那回事了。 | Y | ok | 别再做那回事了。 |
| friends-05#7 | It's a horrible sound. → 这声音很糟糕。 | Y | ok | 这声音很糟糕。 |
| friends-05#8 | It's it's Paul. → 保罗。 | Y | fix | 是保罗。 |
| friends-05#9 | Buzz him in. → 把他叫起来。 | Y | fix | 让他进来。 |
| friends-05#10 | Who's Paul? → 保罗是谁？ | Y | ok | 保罗是谁？ |
| friends-05#11 | Paul the wine guy. → 保罗是酒鬼。 | Y | fix | 保罗是卖酒的那位。 |
| friends-05#12 | Paul. → 保罗。 | Y | ok | 保罗。 |
| friends-06#1 | Maybe. → 也许。 | Y | ok | 也许。 |
| friends-06#2 | Wait a minute! → 等一下！ | Y | ok | 等一下！ |
| friends-06#3 | You're not a real date tonight—is with Paul the wine guy? → 今晚你不是个真正的约会对象，是跟保罗喝酒的哥们儿吗？ | Y | ok | 今晚你不是个真正的约会对象，是跟保罗喝酒的哥们儿吗？ |
| friends-06#4 | He finally asked you out. → 他终于约你出来。 | Y | ok | 他终于约你出来。 |
| friends-06#5 | Yes. → 是的。 | Y | ok | 是的。 |
| friends-06#6 | Oh, this is a dear diary moment. → 哦，这是个好记的日记时刻。 | Y | fix | 哦，这是一个珍贵的日记时刻。 |
| friends-06#7 | Rich, wait—I can cancel. → 富，等一下，我可以取消。 | Y | ok | 富，等一下，我可以取消。 |
| friends-06#8 | Please, no, go. → 请，别走。 | Y | fix | 请，别去。 |
| friends-06#9 | I'll be fine. → 我会没事的。 | Y | ok | 我会没事的。 |
| friends-06#10 | Ross, are you okay? → 罗斯，你还好吗？ | Y | ok | 罗斯，你还好吗？ |
| friends-06#11 | I mean, do you want me to stay? → 我意思是，你要留在我身边吗？ | Y | ok | 我意思是，你要留在我身边吗？ |
| friends-06#12 | That'd be good. → 那就好。 | Y | ok | 那就好。 |
| friends-06#13 | Really? → 真的吗？ | Y | ok | 真的吗？ |
| friends-06#14 | No, go on. → 不，继续。 | Y | ok | 不，继续。 |
| friends-06#15 | It's Paul the wine guy. → 保罗是酒鬼。 | Y | fix | 保罗是卖酒的那位。 |
