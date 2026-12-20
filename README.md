<p align="center">
  <img src="docs/images/momonga.png" width="104" alt="小飞鼠图标">
</p>
<h1 align="center">小飞鼠 Momonga</h1>
<p align="center"><strong>小飞鼠，一个有点洁癖的 Mac 原生输入法</strong></p>
<p align="center">
  <a href="https://github.com/Playfull-XNZ/momonga/releases/latest"><strong>下载小飞鼠</strong></a>　·　
  <a href="docs/guide.md">使用指南</a>　·　
  <a href="docs/guide.md#构建与测试">从源码构建</a>
</p>
<p align="center"><sub>macOS 15+　·　Apple 芯片与 Intel　·　约 14 MB　·　已通过 Apple 公证</sub></p>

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
    <img src="docs/images/speech-light.png" width="500" alt="听写浮窗随语音起伏，流式滚动显示“自从有了 time travel，大家就不太好意思管将来完成时叫 Future Perfect 了”">
  </picture>
</p>

- **原生**：简洁克制的 Mac 审美，原生 Liquid Glass 候选栏与听写浮窗。
- **强大**：集成万象与雾凇两大顶级拼音词库，随时离线切换、一键更新。
- **语音一体**：打字与听写合一，共用个人词典；本地或云端模型、AI 整理自由组合。
- **隐私**：拼音在本机处理，诊断只在你预览并确认后发送。日常使用无需辅助功能、输入监控或录屏权限。
- **易用**：免改配置文件，下载即用，应用与词库一键更新。

## 原生

简洁克制的 Mac 原生设计，候选栏与听写浮窗跟随系统深浅色，支持 macOS 26 原生 Liquid Glass。正文输入贴近光标，地址栏与聚焦搜索自动右置，不遮挡下拉建议。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/appearance-dark.png">
    <img src="docs/images/appearance-light.png" width="740" alt="小飞鼠“外观”设置，实时预览胶囊候选栏与听写浮窗样式">
  </picture>
</p>

## 强大

基于 [Rime](https://rime.im) 引擎，直接提供[万象拼音](https://github.com/amzxyz/rime-wanxiang)与[雾凇拼音](https://github.com/iDvel/rime-ice)两套顶级词库，一键下载、随时离线切换，词库持续更新。长句语法模型按需选装、随时可卸，既强又不臃肿。[了解方案差异](docs/guide.md#拼音方案)

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/schemes-dark.png">
    <img src="docs/images/schemes-light.png" width="740" alt="小飞鼠“拼音与按键”设置，展示万象拼音与雾凇拼音的方案对比、离线切换与可选语法模型">
  </picture>
</p>

## 语音一体

打字与听写融进同一个输入法，共用个人词典——人名与专业术语添加一次，拼音候选和语音识别同时生效。写代码或用英文键盘时，按快捷键即可直接说中文，落字自动切回英文。

- **本地离线**：支持 macOS 内置本地听写，以及 Apple 芯片本地运行 Qwen3-ASR、Whisper。
- **云端接入**：支持豆包语音、阿里云百炼及任意 OpenAI 兼容接口。
- **AI 整理**：可原样上屏，也可接入本机 Ollama 或云端模型去口癖、理要点，原文随时对照。

<table>
  <tr>
    <td width="50%" align="center"><strong>本地离线与云端识别引擎</strong></td>
    <td width="50%" align="center"><strong>听写记录与原文对照</strong></td>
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
          <img src="docs/images/history-light.png" alt="小飞鼠“听写记录”页面，顶部显示“本月 · 免费”，展示中英混排听写例句、整理要点与展开的原文">
        </picture>
      </a>
    </td>
  </tr>
</table>

<details>
<summary>为自带键盘与外接键盘分别配置听写快捷键</summary>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/shortcuts-dark.png">
    <img src="docs/images/shortcuts-light.png" width="760" alt="小飞鼠“快捷键与输入”设置，支持同时配置 Control+Option+D 与单独按 Fn 开始听写，并选择填入时切换输入法">
  </picture>
</p>

</details>

## 隐私

拼音在本机处理。听写通过 macOS 原生输入法框架填入文字，选用本地识别和本地整理即可离线使用。日常打字与听写**无需辅助功能、输入监控或屏幕录制权限**。[查看数据去向](docs/guide.md#模型与隐私)

遇到问题，在「实验性功能 → 报告问题」里先预览，再决定是否发送。小飞鼠不会自动发送诊断。诊断报告不含按键、拼音、候选词、听写原文或录音。[了解诊断与反馈](docs/guide.md#诊断日志)

## 易用

按芯片选择 [Apple 芯片版或 Intel 版](https://github.com/Playfull-XNZ/momonga/releases/latest)。将解压后的小飞鼠拖到“应用程序”并打开，点“开始设置”。安装期间可以继续配置，准备打字时再从菜单栏选择“小飞鼠”。应用与词库都可以在设置里更新。

[安装与回退](docs/guide.md#安装与更新) · [快捷键与听写](docs/guide.md#用快捷键听写) · [实验性功能](docs/guide.md#实验性功能) · [安全与隐私](SECURITY.md) · [参与贡献](CONTRIBUTING.md)

---

小飞鼠独立维护，输入法前端基于 [Rime 鼠须管](https://github.com/rime/squirrel) 修改。感谢鼠须管、Rime、万象拼音和雾凇拼音的开发者与贡献者。

[GPL-3.0-only](LICENSE) · [前端修改记录](MomongaIME/MODIFICATIONS.md) · [上游许可证](MomongaIME/LICENSE.txt) · [第三方许可](THIRD_PARTY_NOTICES.md)
