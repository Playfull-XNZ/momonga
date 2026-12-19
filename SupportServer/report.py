"""Report schema 2. Only bounded identifiers, enumerated events and typed context."""
import json
import re

LIMIT = 16 * 1024
VERSION = re.compile(r"[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}")
APP_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]{0,62}(?:\.[A-Za-z0-9][A-Za-z0-9-]{0,62})+")
FIELDS = {"schema", "version", "macOS", "arch", "reason", "context", "events"}
CONTEXT = {"scheme", "voice", "stream", "polish", "stage", "ime", "build"}
SCHEMES = {"wanxiang": "万象", "rimeIce": "雾凇", "other": "其他"}
VOICES = {
    "off": "已关闭", "apple": "Apple", "doubao": "豆包", "qwen": "本地离线",
    "dashscope": "阿里云百炼", "openAI": "OpenAI", "other": "其他",
}
STAGES = {"idle": "空闲", "recording": "录音中", "processing": "处理中"}
HOSTS = {
    "safari": "Safari", "chrome": "Chrome", "firefox": "Firefox", "arc": "Arc",
    "edge": "Edge", "wechat": "微信", "t3": "T3 Code", "vscode": "VS Code",
    "xcode": "Xcode", "notes": "备忘录", "textedit": "文本编辑", "pages": "Pages",
    "word": "Word", "terminal": "终端", "slack": "Slack", "mail": "邮件", "other": "其他",
}
REASONS = {
    "manual": "手动反馈", "insertFailed": "上屏失败", "recognitionFailed": "识别失败",
    "noClient": "未找到输入框", "bridgeTimeout": "输入法通信超时",
    "deploymentFailed": "部署失败", "usage": "使用汇总", "iconFailed": "图标切换失败",
    "audioFailed": "录音失败", "processingFailed": "文字处理失败", "updateFailed": "更新失败",
    "focusLost": "失去焦点", "previewFailed": "预览失败",
}
EVENTS = {
    **REASONS, "imeEnter": "进入输入法", "imeLeave": "离开输入法",
    "compositionStart": "开始组词", "compositionCommit": "组词上屏",
    "compositionCancel": "取消组词", "clientChange": "输入目标变化",
    "voiceStart": "开始听写", "voiceStop": "停止听写", "voiceCancel": "取消听写",
    "voiceInserted": "听写上屏", "voicePartial": "收到中间识别结果",
    "overlayShown": "显示浮窗", "inlineRestored": "恢复行内预览",
    "processing": "开始处理", "localSpeech": "本地识别", "cloudSpeech": "云端识别",
    "appChanged": "切换应用", "settingsOpen": "打开设置", "iconChanged": "更换输入法图标",
    "reportReady": "生成报告",
}


def require(condition):
    if not condition:
        raise ValueError("invalid report")


def unique_fields(items):
    obj = dict(items)
    require(len(obj) == len(items))
    return obj


def allowed(value, values):
    return isinstance(value, str) and value in values


def check_fields(obj, required, optional):
    require(isinstance(obj, dict) and required <= obj.keys() <= required | optional)
    require("host" not in obj or allowed(obj["host"], HOSTS))
    if "app" in obj:
        app = obj["app"]
        require(isinstance(app, str) and len(app) <= 128 and APP_ID.fullmatch(app))


def check_context(context):
    require(isinstance(context, dict) and context.keys() == CONTEXT)
    require(allowed(context["scheme"], SCHEMES))
    require(allowed(context["voice"], VOICES))
    require(allowed(context["stage"], STAGES))
    require(all(type(context[key]) is bool for key in ("stream", "polish", "ime")))
    require(isinstance(context["build"], str) and re.fullmatch(r"[0-9]{1,10}", context["build"]))


def check_audio(audio):
    require(isinstance(audio, dict) and audio.keys() == {"durationMs", "pauses", "pauseMs"})
    require(all(type(value) is int for value in audio.values()))
    require(0 <= audio["pauseMs"] <= audio["durationMs"] <= 86400000)
    require(0 <= audio["pauses"] <= 172800)


def parse(body):
    require(0 < len(body) <= LIMIT)
    data = json.loads(body.decode("utf-8"), object_pairs_hook=unique_fields)
    check_fields(data, FIELDS, {"host", "app", "audio"})
    require(type(data["schema"]) is int and data["schema"] == 2)
    check_context(data["context"])
    if "audio" in data:
        check_audio(data["audio"])
    for key in ("version", "macOS"):
        require(isinstance(data[key], str) and VERSION.fullmatch(data[key]))
    require(allowed(data["arch"], ("arm64", "x86_64")))
    require(allowed(data["reason"], REASONS))
    events = data["events"]
    require(isinstance(events, list) and 1 <= len(events) <= 64)
    previous = -120000
    for index, event in enumerate(events):
        check_fields(event, {"ms", "kind"}, {"host", "app"})
        require(type(event["ms"]) is int and previous <= event["ms"] <= 0)
        require(allowed(event["kind"], EVENTS))
        require(event["kind"] != "reportReady" or index == len(events) - 1)
        previous = event["ms"]
    require(previous == 0)
    reason = data["reason"]
    if events[-1]["kind"] == "reportReady":
        require(reason not in ("manual", "usage") and any(event["kind"] == reason for event in events[:-1]))
    else:
        require(events[-1]["kind"] == reason)
    return data
