from datetime import datetime, timezone
from html import escape
import json

from report import EVENTS, HOSTS, REASONS, SCHEMES, STAGES, VOICES

PAGE_SIZE = 30
CSS = """
* {box-sizing:border-box}
body {margin:0; background:#f5f6f8; color:#1c222e; font:15px/1.6 system-ui,sans-serif}
main {max-width:940px; padding:5vh 5vw; margin:auto}
a {color:#135ac1; text-decoration:none}
a:hover {text-decoration:underline}
nav, header, article {display:flex; flex-wrap:wrap; justify-content:space-between; align-items:center; gap:8px}
h1 {font-size:26px; margin:16px 0}
h2 {font-size:17px; margin:0 0 4px; overflow-wrap:anywhere}
p {color:#526073; margin:4px 0; font-size:14px; overflow-wrap:anywhere}
section {background:white; border-radius:16px; border:1px solid #e0e6ed; margin-bottom:16px}
article,li {padding:14px 20px}
article+article, li+li {border-top:1px solid #edf0f5}
ol {margin:0; padding:0; list-style:none}
li {display:grid; grid-template-columns:7em 1fr; gap:12px; align-items:baseline}
li:last-child {background:#e6efff; color:#103a82; border-radius:0 0 16px 16px}
time {text-align:right; font-variant-numeric:tabular-nums; font-size:14px}
span {font:13px ui-monospace,monospace; color:#58657b; overflow-wrap:anywhere}
dl {display:grid; grid-template-columns:repeat(auto-fit,minmax(210px,1fr)); gap:14px; padding:14px 20px; margin:0}
dt {font-size:13px; color:#526073}
dd {margin:0; font-weight:550}
article div,li div {min-width:0}
li p {font-size:13px; margin-bottom:0}
@media(max-width:520px) {li {grid-template-columns:5.8em minmax(0,1fr); padding:10px 12px; gap:10px}}
"""


def page(content):
    return f"""<!doctype html><html lang="zh-Hans"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>小飞鼠 · Get Help</title><style>{CSS}</style>
<main><nav><a href="/">小飞鼠 / Get Help</a><p>仅维护者可见 · 最多保留 14 天</p></nav>
{content}</main></html>""".encode()


def target(data):
    host = HOSTS.get(data.get("host"))
    return " · ".join(escape(value) for value in (host, data.get("app")) if value)


def render_entry(row, detail=False):
    key, created, body = row
    data = json.loads(body)
    reason = escape(REASONS[data["reason"]])
    app = target(data)
    date = datetime.fromtimestamp(created, timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
    url = "/reports/" + escape(key)
    system = f'macOS {escape(data["macOS"])} · {escape(data["arch"])} · 小飞鼠 {escape(data["version"])}'
    if "context" in data:
        system += f' ({escape(data["context"]["build"])})'
    title = f'{reason} · {app}' if app else reason
    if not detail:
        title = f'<a href="{url}">{title}</a>'
    return f"""<article><div><h2>{title}</h2><p>{system}</p>
<p>{date} · {len(data['events'])} 条事件</p><span>{escape(key)}</span></div>
<a href="{url}.json" download>下载 JSON</a></article>"""


def inbox(rows, number):
    entries = "".join(render_entry(row) for row in rows[:PAGE_SIZE])
    previous = f'<a href="/?page={number - 1}">上一页</a>' if number > 1 else ""
    following = f'<a href="/?page={number + 1}">下一页</a>' if len(rows) > PAGE_SIZE else ""
    return page(f"""<h1>诊断收件箱</h1><section>{entries or '<article>暂无报告</article>'}</section>
<nav>{previous}<p>第 {number} 页</p>{following}</nav>""")


def seconds(ms):
    return f"{ms / 1000:.3f}".rstrip("0").rstrip(".") + " 秒"


def render_context(context, audio):
    # Existing reports remain readable until their original expiration date.
    if not context:
        return ""
    fields = (
        ("拼音方案", SCHEMES[context["scheme"]]),
        ("语音识别", VOICES[context["voice"]]),
        ("听写状态", STAGES[context["stage"]]),
        ("流式输入", "开启" if context["stream"] else "关闭"),
        ("文字整理", "开启" if context["polish"] else "关闭"),
        ("近两分钟输入法事件", "有" if context["ime"] else "无"),
    )
    if audio:
        fields += (
            ("听写时长", seconds(audio["durationMs"])),
            ("停顿次数", f'{audio["pauses"]} 次'),
            ("停顿总时长", seconds(audio["pauseMs"])),
        )
    details = "".join(f'<div><dt>{label}</dt><dd>{value}</dd></div>' for label, value in fields)
    return f'<h2>触发时的设置与状态</h2><section><dl>{details}</dl></section>'


def render_event(event):
    app = target(event)
    detail = f'<p>{app}</p>' if app else ""
    return (f'<li><time>{event["ms"]:,} ms</time><div>{escape(EVENTS[event["kind"]])} '
            f'<span>{escape(event["kind"])}</span>{detail}</div></li>')


def report_detail(row):
    data = json.loads(row[2])
    timeline = "".join(render_event(event) for event in data["events"])
    return page(f"""<h1>报告详情</h1><section>{render_entry(row, True)}</section>
{render_context(data.get("context"), data.get("audio"))}
<header><h2>事件时间线</h2><p>0 ms 为生成报告的时刻</p></header>
<section><ol>{timeline}</ol></section>""")
