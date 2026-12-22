<p align="center">
  <img src="docs/images/momonga.png" width="104" alt="小飞鼠图标">
</p>
<h1 align="center">小飞鼠 Momonga</h1>
<p align="center"><strong>小飞鼠，一个有点洁癖的 Mac 原生输入法</strong></p>
<p align="center">
  <a href="https://github.com/Playfull-XNZ/momonga/releases/latest"><strong>下载小飞鼠</strong></a>（<a href="https://www.modelscope.cn/models/Playfull/momonga-downloads/files">国内下载</a>）　·　
  <a href="docs/guide.md">使用指南</a>　·　
  <a href="docs/guide.md#构建与测试">从源码构建</a>
</p>
<p align="center"><sub>macOS 15+　·　Apple 芯片与 Intel　·　约 42 MB　·　已通过 Apple 公证</sub></p>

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
- **语音一体**：打字与听写合一，共用个人词典；本机或云端识别、AI 整理自由组合。
- **隐私**：拼音在本机处理，问题报告只在你预览并确认后发送。日常使用无需辅助功能、输入监控或录屏权限。
- **易用**：三步设置，免改配置文件，应用与词库一键更新。

## 原生

简洁克制的 Mac 原生设计，候选栏与听写浮窗跟随系统深浅色和强调色，支持 macOS 26 原生 Liquid Glass。正文输入贴近光标，地址栏与聚焦搜索自动右置，不遮挡下拉建议。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/appearance-dark.png">
    <img src="docs/images/appearance-light.png" width="728" alt="小飞鼠“外观”设置：上方实时预览候选栏与听写浮窗，下方选择显示模式、强调色、形状和玻璃效果">
  </picture>
</p>

## 强大

基于 [Rime](https://rime.im) 引擎，直接提供[万象拼音](https://github.com/amzxyz/rime-wanxiang)与[雾凇拼音](https://github.com/iDvel/rime-ice)两套顶级词库，万象随应用附带，雾凇一键下载，随时离线切换，万象词库每日更新。长句增强按需下载、随时可卸，既强又不臃肿。全拼和七种双拼任选，Shift 切换中英文、模糊拼音、拼音容错（默认关闭）、繁体字、Emoji 候选、全角字符都只是一个开关。[了解两套词库](docs/guide.md#输入)

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/input-dark.png">
    <img src="docs/images/input-light.png" width="728" alt="小飞鼠“输入”设置：显示“小飞鼠已启用”，词库可在万象与雾凇之间切换，下方是拼音方式（全拼），以及 Shift 与 Caps Lock 切换中英文、模糊拼音、拼音容错、繁体字、Emoji 候选和英文标点开关">
  </picture>
</p>

## 语音一体

打字与听写融进同一个输入法，共用个人词典——人名与专业术语添加一次，拼音候选和语音识别同时生效。写代码或用英文键盘时，按快捷键即可直接说中文，落字自动切回英文。快捷键可以设多组，比如自带键盘按 Fn、外接键盘按 ⌃⌥D。

- **本机识别**：Apple 芯片推荐 Qwen 本机模型，你同意后才下载（约 1.7 GB），之后断网也能用；macOS 26 上也可用 Apple 本机听写，模型下载期间先用它。
- **云端识别**：支持豆包语音、阿里云百炼、Groq、OpenAI、硅基流动及任意 OpenAI 兼容接口，设置里直接给出获取密钥的入口，并显示本月分钟数、按公开价格估算的费用和账单入口。
- **AI 整理**：可原样上屏，也可交给 Apple 智能、本机 Ollama 或云端模型去口癖、理要点，原文随时对照。

<table>
  <tr>
    <td width="50%" align="center"><strong>识别引擎、用量与快捷键</strong></td>
    <td width="50%" align="center"><strong>听写记录与原文对照</strong></td>
  </tr>
  <tr>
    <td width="50%">
      <a href="docs/images/dictation-settings-light.png">
        <picture>
          <source media="(prefers-color-scheme: dark)" srcset="docs/images/dictation-settings-dark.png">
          <img src="docs/images/dictation-settings-light.png" alt="小飞鼠“听写”设置：识别引擎选豆包语音，显示“本月 42 分钟 · 约 ¥0.70 · 查看账单”；快捷键 ⌃⌥D 可再添加，触发方式为智能">
        </picture>
      </a>
    </td>
    <td width="50%">
      <a href="docs/images/history-light.png">
        <picture>
          <source media="(prefers-color-scheme: dark)" srcset="docs/images/history-dark.png">
          <img src="docs/images/history-light.png" alt="小飞鼠“听写记录”页面：按天分组的中英文听写，整理成要点的一条可展开原文，没填进去的一条标着“未填入”">
        </picture>
      </a>
    </td>
  </tr>
</table>

## 隐私

拼音在本机处理。听写通过 macOS 原生输入法框架填入文字，选用本机识别和本机整理即可离线使用。光标前的文字只在你同意后才发给云端服务。日常打字与听写**无需辅助功能、输入监控或屏幕录制权限**。[查看数据去向](docs/guide.md#隐私与数据)

愿意帮忙找问题的人可以装开发者版：在你同意后，它把听写录音、打字记录和运行日志原样保存在这台 Mac 上，不上传。正式版不保存这些，只有没能识别的录音会留在这台 Mac 上，直到识别出来或被删除。[了解开发者版](docs/guide.md#开发者版)

遇到问题，在「通用 › 报告问题」里先预览，再决定是否发送。小飞鼠不会自动发送报告。报告不含你在其他 App 中输入或听写的文字、录音和 App 标识。[了解问题报告](docs/guide.md#问题排查)

## 易用

按芯片选择 [Apple 芯片版或 Intel 版](https://github.com/Playfull-XNZ/momonga/releases/latest)（国内可从[魔搭](https://www.modelscope.cn/models/Playfull/momonga-downloads/files)的 `app` 文件夹下载，文件相同），解压后把小飞鼠拖到“应用程序”并打开。跟着向导启用小飞鼠、选择词库、设置语音输入。万象词库随应用附带，雾凇在后台下载。应用与词库都可以在设置里更新。

[安装与回退](docs/guide.md#安装与更新) · [听写与识别引擎](docs/guide.md#听写) · [问题排查](docs/guide.md#问题排查) · [安全与隐私](SECURITY.md) · [参与贡献](CONTRIBUTING.md)

---

小飞鼠独立维护，输入法前端基于 [Rime 鼠须管](https://github.com/rime/squirrel) 修改。感谢鼠须管、Rime、万象拼音和雾凇拼音的开发者与贡献者。

[GPL-3.0-only](LICENSE) · [前端修改记录](MomongaIME/MODIFICATIONS.md) · [上游许可证](MomongaIME/LICENSE.txt) · [第三方许可](THIRD_PARTY_NOTICES.md)
