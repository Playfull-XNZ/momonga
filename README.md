<p align="center">
  <img src="docs/images/momonga.png" width="104" alt="小飞鼠图标">
</p>
<h1 align="center">小飞鼠 Momonga</h1>
<p align="center"><strong>轻量原生的 macOS 中文输入法，拼音与听写按需组合。</strong></p>
<p align="center">
  安装包约 24 MB，内置简体朙月拼音，按需下载并离线切换万象拼音与雾凇拼音。<br>
  打字与听写共用个人词典，支持本地离线与云端识别分离配置，无需辅助功能、输入监控或屏幕录制权限。
</p>
<p align="center">
  <a href="https://github.com/Playfull-XNZ/momonga/releases/latest"><strong>下载小飞鼠</strong></a>　·　
  <a href="docs/guide.md">使用指南</a>　·　
  <a href="docs/guide.md#构建与测试">从源码构建</a>
</p>
<p align="center"><sub>macOS 15 及以上　·　Apple 芯片与 Intel　·　安装包约 24 MB（双应用 &lt; 50 MB）　·　已通过 Apple 公证</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="docs/images/candidate-right-dark.png">
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/candidate-right-light.png">
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/pinyin-dark.png">
    <img src="docs/images/pinyin-light.png" width="708" alt="在“就决定是你了，”后输入 xiao fei shu，胶囊候选栏首选“小飞鼠”">
  </picture>
</p>
<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="docs/images/dictation-dark.png">
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/dictation-light.png">
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/speech-dark.png">
    <img src="docs/images/speech-light.png" width="500" alt="听写浮窗随语音起伏，流式滚动显示“在一个人让 AI 模仿自己的 voice 之前，他应该先经历过 finding your own voice 这个漫长、曲折，甚至常常令人难堪的过程。”">
  </picture>
</p>

## 原生胶囊候选栏，跟随光标自适应排布

输入正文时，候选栏默认贴近文字下方；切到浏览器地址栏或聚焦搜索时，会优先排在拼音右侧，为下拉建议留出空间，靠近屏幕边缘时自动调整位置。

候选栏和听写浮窗共用深浅色、强调色和形状设置，在 macOS 26 及以上采用原生 Liquid Glass。拖动滑条可预览三档玻璃效果。候选栏的字体、字号、宽度、高度、展开箭头与显示位置均可单独调整。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/appearance-dark.png">
    <img src="docs/images/appearance-light.png" width="740" alt="小飞鼠“外观”设置，实时预览胶囊候选栏的字体、宽度、高度与显示位置">
  </picture>
</p>

## 内置基础拼音，按需切换万象与雾凇

小飞鼠安装包约 24 MB（伴侣应用与输入法合计小于 50 MB），内置简体朙月拼音，启用输入法后即可直接打字。

需要更丰富的词库与拼写规则时，可在分步向导或“拼音与按键”中按需下载[万象拼音](https://github.com/amzxyz/rime-wanxiang)或[雾凇拼音](https://github.com/iDvel/rime-ice)，安装后随时离线切换。万象拼音约 384 MB 的语法模型改为可选项，需要长句语境排序时再单独安装，不需要时也可在“通用”中卸载。两套方案共用个人词典，由 [Rime](https://rime.im) 在本机各自学习选词习惯。[了解方案差异](docs/guide.md#拼音方案)

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/schemes-dark.png">
    <img src="docs/images/schemes-light.png" width="740" alt="小飞鼠“拼音与按键”设置，展示万象拼音与雾凇拼音的方案对比、离线切换与可选语法模型">
  </picture>
</p>

## 个人词典，打字与听写共用

在“个人词典”中添加常用人名、项目术语或中英混用词汇后，词条会自动同步到已安装的拼音方案；开启听写时，本地离线模型与经授权的云端识别也会参考同一份词典，减少同音词与大小写误识。

使用英文键盘写代码或写文档时，同样可以直接按快捷键口述中文。启用“填入时切换输入法”后，小飞鼠仅在文字落入光标时切入输入法，填入完成后自动切回原输入源。

<details>
<summary>为自带键盘与外接键盘分别配置听写快捷键</summary>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/shortcuts-dark.png">
    <img src="docs/images/shortcuts-light.png" width="760" alt="小飞鼠“快捷键与输入”设置，支持同时配置 Control+Option+D 与单独按 Fn 开始听写，并选择填入时切换输入法">
  </picture>
</p>

</details>

## 本地离线与云端听写，识别与整理分开选

- **本地离线识别**：macOS 26 及以上版本可直接启用系统内置的 **Apple 本地听写**，支持实时流式转写；Apple 芯片 Mac 还可通过 **MLX** 在本机离线运行 Qwen3-ASR（0.6B / 1.7B）或 Whisper Large v3 Turbo。
- **云端语音识别**：支持豆包语音、阿里云百炼，以及任意 OpenAI 兼容接口，使用自有凭据并自由指定服务地址与模型。
- **独立 AI 整理**：可原样填入转写文本（例如中英混排口述：“在一个人让 AI 模仿自己的 voice 之前，他应该先经历过 finding your own voice 这个漫长、曲折，甚至常常令人难堪的过程。”），也可交给 Apple 智能、本机 Ollama 或云端模型去除口语停顿、梳理要点。从云端识别切回本地离线时，云端整理会自动关闭。所有历史与原文均可在“听写记录”中随时回看对照。

<table>
  <tr>
    <td width="50%" align="center"><strong>选择本地离线或云端识别引擎</strong></td>
    <td width="50%" align="center"><strong>回看中英混排听写与 AI 整理对照</strong></td>
  </tr>
  <tr>
    <td width="50%">
      <a href="docs/images/recognition-light.png">
        <picture>
          <source media="(prefers-color-scheme: dark)" srcset="docs/images/recognition-dark.png">
          <img src="docs/images/recognition-light.png" alt="小飞鼠“语音识别”设置，展示 Apple 本地听写与 4 个本地 MLX 模型（Qwen3-ASR 与 Whisper）">
        </picture>
      </a>
    </td>
    <td width="50%">
      <a href="docs/images/history-light.png">
        <picture>
          <source media="(prefers-color-scheme: dark)" srcset="docs/images/history-dark.png">
          <img src="docs/images/history-light.png" alt="小飞鼠“听写记录”页面，顶部显示“本月 · 免费”，第一条为中英混排听写例句，下方展示读书会整理要点与展开的原文">
        </picture>
      </a>
    </td>
  </tr>
</table>

## 零高危权限，数据去向清晰可控

小飞鼠完全通过 macOS 输入法框架向光标处填入文字，**无需辅助功能、输入监控或屏幕录制权限**，也不申请 macOS 27.3 的[“系统与 App 保护覆盖”或“完全磁盘访问权限”](https://developer.apple.com/cn/news/?id=oqng0zjk)。

拼音输入全程在本机完成。语音听写默认关闭，启用后才请求麦克风权限；使用本地离线引擎时，录音与转写文本均留在 Mac 上。向云端服务发送个人词典默认关闭，需在“个人词典”中单独开启。[查看模型要求与数据去向](docs/guide.md#模型与隐私)

## 安装与更新

前往 [Releases](https://github.com/Playfull-XNZ/momonga/releases/latest) 下载对应芯片的安装包（Apple 芯片选 `arm64`，Intel 选 `x86_64`），解压后将“小飞鼠”拖入“应用程序”。首次打开按**分步向导**即可完成输入法启用、拼音方案选择与可选的听写配置。

后续更新小飞鼠本体、内置输入法或万象词库时，直接在**“通用 → 更新”**中检查并一键更新，应用会自动校验签名并在后台平滑重启，无需重启 Mac。

[安装与回退](docs/guide.md#安装与更新) · [快捷键与听写](docs/guide.md#用快捷键听写) · [安全与隐私](SECURITY.md) · [参与贡献](CONTRIBUTING.md)

---

小飞鼠独立维护，输入法前端基于 [Rime 鼠须管](https://github.com/rime/squirrel) 修改。感谢鼠须管、Rime、万象拼音和雾凇拼音的开发者与贡献者。

[GPL-3.0-only](LICENSE) · [前端修改记录](MomongaIME/MODIFICATIONS.md) · [上游许可证](MomongaIME/LICENSE.txt) · [第三方许可](THIRD_PARTY_NOTICES.md)
