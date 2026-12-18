<p align="center">
  <img src="docs/images/momonga.png" width="104" alt="小飞鼠图标">
</p>
<h1 align="center">小飞鼠 Momonga</h1>
<p align="center"><strong>熟悉的 Mac 手感，开箱即用的万象拼音。</strong></p>
<p align="center">
  小飞鼠是一款开源的 macOS 原生中文输入法。打字和说话，共用一本词典。<br>
  不用手改配置，无需授权控制 Mac。听写模型自己选，也能全程离线。
</p>
<p align="center">
  <a href="https://github.com/Playfull-XNZ/momonga/releases/latest"><strong>下载小飞鼠</strong></a>　·　
  <a href="docs/guide.md">使用指南</a>　·　
  <a href="docs/guide.md#构建与测试">从源码构建</a>
</p>
<p align="center"><sub>macOS 15 及以上　·　Apple 芯片与 Intel　·　已通过 Apple 公证</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="docs/images/candidate-right-dark.png">
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/candidate-right-light.png">
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/pinyin-dark.png">
    <img src="docs/images/pinyin-light.png" width="708" alt="在“就决定是你了，”后输入 xiao fei shu，候选栏首选“小飞鼠”">
  </picture>
</p>
<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="docs/images/dictation-dark.png">
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/dictation-light.png">
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/speech-dark.png">
    <img src="docs/images/speech-light.png" width="364" alt="听写浮窗里，声波随语音起伏，逐字显示“今天下午三点，我们在楼下见。”">
  </picture>
</p>

## 像系统拼音一样，跟着光标走

写正文时，候选栏在文字下方。到了浏览器地址栏或 Spotlight，它会优先排在拼音右侧，把下方留给搜索建议。空间不够时自动换位置。

圆润的胶囊候选栏跟随系统切换深浅色，从 macOS 26 起使用原生 Liquid Glass。想换字体、调宽度或固定位置，在“外观”里边调边看。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/appearance-dark.png">
    <img src="docs/images/appearance-light.png" width="740" alt="小飞鼠外观设置，直接预览候选栏的字体、宽度和位置">
  </picture>
</p>

## 拼音方案，按需选择

正式版 1.2.2 在向导里一键安装[万象拼音](https://github.com/amzxyz/rime-wanxiang)、词库和语法模型。[Rime](https://rime.im) 在本机学习你的选词习惯。

**当前源码**还支持[雾凇拼音](https://github.com/iDvel/rime-ice)。在“拼音与按键”里选一个下载，装好后随时切换。两个方案共用个人词典，各自学习选词。万象的语法模型也可以等需要时再装。[了解两种方案](docs/guide.md#拼音方案)

## 一个名字，只记一次

同事叫“林沐”，读起来和“林木”一样。把“林沐”加进个人词典，打 `linmu` 时就有了这个候选。说“明天请林沐看一下稿子”时，Apple 本地听写也能参考这个写法。

用英文键盘写代码，也能按住快捷键说一句中文。选“填入时切换输入法”，文字落到光标处，键盘就切回英文。

<details>
<summary>笔记本用 Fn，外接键盘用另一组快捷键</summary>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/shortcuts-dark.png">
    <img src="docs/images/shortcuts-light.png" width="760" alt="按 Control、Option 和 D 的组合键或单独按 Fn 均可开始听写">
  </picture>
</p>

</details>

## 听写和整理，模型分开选

在 macOS 26 及以上版本，用 **Apple 本地听写** 就能离线转写。Apple 芯片还可以用 **MLX** 运行 Qwen3-ASR 或 Whisper。想用云端，可以选豆包、阿里云百炼，或填入自己的 OpenAI 兼容服务地址和模型名。

说完可以直接填入原话，也可以让本机运行的 Ollama 把读书会的时间、地点和要带的书整理成清单。打开听写记录，随时对照原文。

<table>
  <tr>
    <td width="50%" align="center"><strong>选择麦克风与识别引擎</strong></td>
    <td width="50%" align="center"><strong>回看原文与整理结果</strong></td>
  </tr>
  <tr>
    <td width="50%">
      <a href="docs/images/recognition-light.png">
        <picture>
          <source media="(prefers-color-scheme: dark)" srcset="docs/images/recognition-dark.png">
          <img src="docs/images/recognition-light.png" alt="选择 Apple 本地听写，音频和转写文本都仅在本机处理">
        </picture>
      </a>
    </td>
    <td width="50%">
      <a href="docs/images/history-light.png">
        <picture>
          <source media="(prefers-color-scheme: dark)" srcset="docs/images/history-dark.png">
          <img src="docs/images/history-light.png" alt="听写记录示例，将一段口述的读书会安排整理成三条要点">
        </picture>
      </a>
    </td>
  </tr>
</table>

## 听写，无需把 Mac 的控制权交给输入法

小飞鼠通过 macOS 输入法框架把文字填到光标处。**无需辅助功能、输入监控或屏幕录制权限**，也不申请 macOS 27.3 的[“系统与 App 保护覆盖”或“完全磁盘访问权限”](https://developer.apple.com/cn/news/?id=oqng0zjk)。

拼音在本机处理。听写默认关闭，用时再授权麦克风。选“本地离线”，搭配原样输出或本地整理，录音和转写就留在 Mac 上。向云端发送个人词典、把本地转写交给云端整理，各有独立开关，默认都关闭。[查看模型要求与数据去向](docs/guide.md#模型与隐私)

## 安装与更新

[下载最新版](https://github.com/Playfull-XNZ/momonga/releases/latest)，Apple 芯片选 `arm64`，Intel 选 `x86_64`。解压后将小飞鼠拖入“应用程序”，打开后跟着向导完成设置。以后在“通用”里就能更新。

[安装与回退](docs/guide.md#安装与更新) · [快捷键](docs/guide.md#用快捷键听写) · [安全与隐私](SECURITY.md) · [参与贡献](CONTRIBUTING.md)

---

小飞鼠独立维护，输入法前端基于 [Rime 鼠须管](https://github.com/rime/squirrel) 修改。感谢鼠须管、Rime、万象拼音和雾凇拼音的开发者与贡献者。

[GPL-3.0-only](LICENSE) · [前端修改记录](MomongaIME/MODIFICATIONS.md) · [上游许可证](MomongaIME/LICENSE.txt) · [第三方许可](THIRD_PARTY_NOTICES.md)
