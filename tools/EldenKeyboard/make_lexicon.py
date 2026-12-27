# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Optional regeneration with jieba==0.42.1 and pypinyin==0.56.0."""
from importlib.util import find_spec
from pathlib import Path
import re
from pypinyin import lazy_pinyin, pinyin, Style

root = Path(__file__).parent
words = {}
for line in Path(find_spec('jieba').origin).with_name('dict.txt').read_text().splitlines():
    word, freq, _ = line.split()
    if re.fullmatch('[一-龥]{1,6}', word) and (len(word) == 1 or int(freq) >= 24):
        words[word] = int(freq)
for word in '你好 谢谢 再见 世界 中国 中文 输入法 键盘 拼音 繁体 简体 表情 早上好 晚安 没关系 对不起 不客气 你好吗 我爱你 你好世界 天气 今天 明天 现在 可以 什么 怎么 微信 手机 平板 电脑 滑行 设置 选择 复制 粘贴 撤销 测试 重庆 音乐 银行 快乐 朋友 吃饭 早安 哈哈 好的 知道 没有 是的 一起 工作 学习 时间 时候 在吗 收到 拜拜'.split():
    words[word] = 500000
with (root / 'Pinyin.txt').open('w') as out:
    print("# SPDX-License-Identifier: MIT", file=out)
    for word, freq in sorted(words.items(), key=lambda item: -item[1]):
        readings = (pinyin(word, style=Style.NORMAL, heteronym=True)[0]
                    if len(word) == 1 else [''.join(lazy_pinyin(word))])
        for i, code in enumerate(readings):
            if re.fullmatch('[a-z]+', code):
                print(code, word, freq if i == 0 else freq // 50, file=out)
