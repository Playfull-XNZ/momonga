<p align="center">
  <img src="docs/images/momonga.png" width="112" alt="小飞鼠图标">
</p>
<h1 align="center">小飞鼠</h1>
<p align="center"><strong>在 Mac 上，用拼音打字，也能按住快捷键说话。</strong></p>
<p align="center">
  <a href="https://github.com/XNZ-xnz/momonga/releases/latest"><strong>下载最新版</strong></a>　·　
  <a href="#安装与更新">安装与更新</a>　·　
  <a href="#用快捷键听写">听写</a>　·　
  <a href="#隐私">隐私</a>　·　
  <a href="#构建与测试">从源码构建</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="docs/images/candidate-right-dark.png">
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/candidate-right-light.png">
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/pinyin-dark.png">
    <img src="docs/images/pinyin-light.png" width="708" alt="逐字输入 xiao fei shu，选中「小飞鼠」，写下「就决定是你了，小飞鼠！」">
  </picture>
</p>

- **拼音输入**　基于 [Rime](https://rime.im)，可搭配[万象拼音](https://github.com/amzxyz/rime-wanxiang)。候选栏可跟随光标、显示在文字右侧或下方，也能展开成多行。
- **语音听写**　可选 Apple 本地听写、MLX 本地模型、豆包、阿里云百炼或兼容 OpenAI 的服务。保留原文，或让 AI 帮你整理。
- **个人词典**　在同一个窗口管理常用词、听写记录和万象更新，按需开启 iCloud 云盘同步。

## 安装与更新

支持 **macOS 15 及以上版本**。打开苹果菜单 →「关于本机」，按「芯片」或「处理器」选择[下载包](https://github.com/XNZ-xnz/momonga/releases/latest)。

| 你的 Mac | 下载文件名结尾 | 本地听写 |
| --- | --- | --- |
| Apple 芯片（M 系列） | `arm64.tar.gz` | MLX 模型、Apple 本地听写 |
| Intel 处理器 | `x86_64.tar.gz` | Apple 本地听写 |

Apple 本地听写和系统玻璃效果需要 macOS 26 或更高版本。Apple 智能还需要受支持的设备、语言和已下载的模型。

1. 解压下载包，把「小飞鼠」拖到「应用程序」文件夹。
2. 打开「小飞鼠」，按提示安装内置输入法。在「系统设置 → 键盘 → 输入法」中添加小飞鼠。
3. 切换到小飞鼠，试着打出「就决定是你了，小飞鼠！」。

**从 1.2.1 及以后的正式版升级**　打开「通用 → 检查更新」，点小飞鼠旁的「更新」。应用会验证安装包，同时更新应用和输入法，再在后台重启。无需重启 Mac。

<details>
<summary>从 1.2.0 或开发版手动升级，以及如何回退</summary>

1. 切换到其他输入源，退出小飞鼠应用和输入法。备份原来的两个程序、`~/Library/Rime` 和 `~/Library/Application Support/Momonga`。
2. 用同一下载包中的两个程序分别替换 `/Applications/小飞鼠.app` 和 `~/Library/Input Methods/Momonga.app`。
3. 打开小飞鼠。如果系统仍显示旧输入法，请注销后重新登录。使用过旧版 MLX 的用户需重新安装一次运行环境，校验通过的模型可继续使用。
4. 如需回退，先退出两个程序，再一起恢复原来的版本，必要时恢复配置备份。

请避免让小飞鼠和其他 Rime 前端同时写入同一个用户词库。

</details>

## 用快捷键听写

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/dictation-dark.png">
    <img src="docs/images/dictation-light.png" width="364" alt="听写浮窗显示录音波形、时长和实时识别结果「今天下午三点，我们在楼下见。」">
  </picture>
</p>

在「语音识别」里打开「启用听写」，选好麦克风和识别服务，允许小飞鼠使用麦克风。到「快捷键 → 开始听写」添加一组或多组按键。比如用笔记本自带键盘时按 <kbd>Fn</kbd>，换到外接键盘时按 <kbd>⌃</kbd> <kbd>⌥</kbd> <kbd>D</kbd>。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/shortcuts-dark.png">
    <img src="docs/images/shortcuts-light.png" width="760" alt="小飞鼠快捷键设置示例，按 Control、Option 和 D 的组合键或单独按 Fn 均可开始听写">
  </picture>
</p>

- **智能模式**　长按说话，松开结束。轻按可锁定录音，再按任一听写快捷键结束。按 <kbd>Esc</kbd> 取消。
- **更换按键**　点键帽重新录制，或用「移除」删掉一组。某组快捷键被占用时，其他组仍可使用。
- **单独使用右侧修饰键**　右 <kbd>⌘</kbd> 和右 <kbd>⌥</kbd> 只支持按住说话，按住 0.3 秒开始，松开结束。<kbd>Fn</kbd> 和组合键遵循所选触发方式。

关闭「启用听写」后，语音识别、快捷键和 AI 整理设置会变灰，仍可查看听写记录。

## 语音识别与听写记录

在「语音识别」中可以查看音频和转写文本会发往哪里。开启「AI 整理」后，还能在「听写记录」里展开原文，对照整理前后的内容。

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

## 隐私

如果希望语音和识别结果留在本机，请选本地听写，搭配「原样输出」或本地整理，并关闭云端词典。iCloud 同步、更新检查和模型下载可单独控制。各项功能会发送哪些数据、文件存放位置及漏洞报告方式，见[安全与数据处理](SECURITY.md)。

## 构建与测试

安装 Xcode 和 macOS 26 或更新的 SDK，在仓库根目录执行以下命令。两个程序使用同一个签名身份，默认使用 Apple 开发证书。只需编译和测试时，可先执行 `export MOMONGA_SIGN_ID=-`。

```bash
export MOMONGA_STAGE="$(mktemp -d)"
bash build-and-deploy.sh
bash SquirrelStudio/build-studio.sh
bash Tests/run.sh
```

<details>
<summary>构建选项与发布流程</summary>

- 默认构建当前架构。交叉编译时设置 `MOMONGA_ARCH=arm64` 或 `MOMONGA_ARCH=x86_64`，为每个架构使用独立的空目录，并在对应机型运行完整测试。
- 未设置 `MOMONGA_STAGE` 时，产物写入 `dist/stage`。构建不会替换已安装的程序或修改系统服务。
- 脚本下载指定版本的鼠须管安装包，核验 SHA-256 后直接提取运行库。离线构建时，将 `MOMONGA_SQUIRREL_PKG` 指向[对应安装包](THIRD_PARTY_NOTICES.md)。
- 如需使用「中」字输入源图标，在构建前设置 `MOMONGA_ICON=zhong`。图标随应用一起签名。

测试、签名、公证和打包流程见[贡献指南](CONTRIBUTING.md)。

</details>

## 项目来源与许可

小飞鼠是独立维护的开源项目。**输入法前端是 [Rime 鼠须管](https://github.com/rime/squirrel) 的衍生版本**，具体改动见[前端修改记录](squirrel/MODIFICATIONS.md)。感谢鼠须管、Rime 和万象拼音的开发者与贡献者。

小飞鼠应用、构建脚本、测试及本项目对前端的修改采用 [GNU 通用公共许可证第 3 版](LICENSE)（仅限该版本，`GPL-3.0-only`）。[鼠须管前端](squirrel/LICENSE.txt)保留上游许可声明。引擎、插件、词库和模型等分别遵循[第三方许可](THIRD_PARTY_NOTICES.md)。

你可以使用、修改和再分发这些代码，包括商业用途。分发修改版时，请保留许可声明、标注修改内容和日期，并按许可证要求向接收者提供相应源码。软件不附带担保，许可不授予项目名称或标识的商标权。
