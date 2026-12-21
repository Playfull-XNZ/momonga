"""Server-rendered, authenticated reports. No scripts or external assets."""
from datetime import datetime, timezone
from html import escape
import json
from urllib.parse import urlencode

from report import EVENTS, FREQUENCIES, HOSTS, ISSUES, REASONS, SCHEMES, STAGES, VOICES

PAGE_SIZE = 30
GROUPS = {"": "全部报告", "manual": "手动反馈", "fault": "自动故障", "usage": "使用汇总"}
FAULTS = {k: v for k, v in REASONS.items() if k not in ("manual", "usage")}
CSS = """
:root {color-scheme:light dark; --bg:#f5f6f8; --paper:white; --line:#e0e4eb; --ink:#192333; --muted:#536277;
 --blue:#075fc2; --tint:#eaf3ff; --red:#ae3b24; --amber:#864d06}
@media(prefers-color-scheme:dark) {
 :root {--bg:#111318; --paper:#1e2128; --line:#353a44; --ink:#e9edf5; --muted:#a3b0c4;
 --blue:#78b7ff; --tint:#203650; --red:#ff9986; --amber:#ffca78}
}
* {box-sizing:border-box}
body {margin:0; background:var(--bg); color:var(--ink); font:15px/1.6 system-ui,sans-serif}
main {max-width:1080px; padding:32px clamp(14px,4vw,52px) 64px; margin:auto}
a {color:var(--blue); text-decoration:none}
a:hover {text-decoration:underline}
nav, header, article, footer {display:flex; flex-wrap:wrap; justify-content:space-between; align-items:center; gap:10px}
nav {font-size:14px}
nav a {font-weight:650}
h1 {font-size:28px; margin:24px 0 14px}
h2 {font-size:16px; margin:0; overflow-wrap:anywhere}
p {color:var(--muted); margin:3px 0; font-size:14px; overflow-wrap:anywhere}
section, form, .group {background:var(--paper); border-radius:16px; border:1px solid var(--line)}
section, form, .groups {margin-bottom:18px}
.groups {display:grid; grid-template-columns:repeat(4,1fr); gap:10px}
.group {padding:12px 16px; color:var(--muted); font-size:14px}
.group[aria-current],.group:hover {color:var(--blue); border-color:var(--blue); text-decoration:none; background:var(--tint)}
strong {display:block; font-size:24px; font-variant-numeric:tabular-nums}
form {display:grid; grid-template-columns:repeat(4,minmax(0,1fr)); align-items:end; gap:12px; padding:16px}
label {font-size:13px; color:var(--muted)}
input,select,button {width:100%; background:var(--paper); color:var(--ink); padding:0 10px; height:36px;
 font:14px system-ui,sans-serif; border:1px solid var(--line); border-radius:9px; margin-top:4px}
button {background:var(--blue); color:var(--paper); font-weight:600; border:none; cursor:pointer}
.wide {grid-column:span 2}
article,li {padding:16px 20px}
article+article, li+li {border-top:1px solid var(--line)}
article>div {flex:1 1 250px}
article>a {font-size:14px}
article h2 a {color:inherit}
article h2 a:hover {color:var(--blue)}
code,time {font:13px ui-monospace,monospace; color:var(--muted); overflow-wrap:anywhere}
header {margin:18px 4px 8px}
footer {justify-content:center; gap:24px}
ol {margin:0; padding:0; list-style:none}
li {display:grid; grid-template-columns:7em 1fr; gap:14px; align-items:baseline}
li time {text-align:right; white-space:nowrap}
li.hit {background:var(--tint)}
.timeline {overflow:hidden}
.fault {color:var(--red)}
.manual {color:var(--blue)}
.usage {color:var(--muted)}
.badge {font-size:13px; margin-right:10px}
.warn {color:var(--amber)}
dl {display:grid; grid-template-columns:repeat(auto-fit,minmax(195px,1fr)); gap:16px; padding:16px 20px; margin:0}
dt {font-size:13px; color:var(--muted)}
dd {margin:0; font-weight:550}
article div,li div {min-width:0}
li p {font-size:13px; margin-bottom:0}
.empty {padding:42px 20px; text-align:center}
.details {white-space:pre-wrap; color:var(--ink); font-size:15px; padding:16px 20px; margin:0}
form.delete {display:flex; flex-wrap:wrap; justify-content:space-between; align-items:center}
form.delete label {font-size:14px}
form.delete input {width:auto; height:auto; margin:0 8px 0 0}
form.delete button {width:auto; padding:0 18px; background:var(--red)}
@media(max-width:700px) {
 .groups, form {grid-template-columns:repeat(2,minmax(0,1fr))}
 .group {padding:10px 14px}
 li {grid-template-columns:5.8em minmax(0,1fr); padding:12px; gap:10px}
}
"""


def page(content):
    return f"""<!doctype html><html lang="zh-Hans"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>小飞鼠 · 诊断收件箱</title><style>{CSS}</style>
<main><nav><a href="/">小飞鼠　/　诊断收件箱</a><p>仅维护者可见 · 保留 14 天</p></nav>
{content}</main></html>""".encode()


def target(data):
    host = HOSTS.get(data.get("host"))
    return " · ".join(escape(value) for value in (host, data.get("app")) if value)


def render_entry(row, detail=False):
    key, created, body = row
    data = json.loads(body)
    reason = data["reason"]
    group = reason if reason in ("manual", "usage") else "fault"
    feedback = data.get("feedback")
    if feedback:
        title = ISSUES[feedback["issue"]] + " · " + FREQUENCIES[feedback["frequency"]]
    elif group == "fault":
        title = REASONS[reason]
    else:
        title = "未指定问题" if group == "manual" else "近期活动"
    app = target(data)
    if app:
        title += " · " + app
    if feedback and feedback.get("details"):
        title += " · 附说明"
    date = datetime.fromtimestamp(created, timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
    url = "/reports/" + escape(key)
    system = f'小飞鼠 {escape(data["version"])}'
    if "context" in data:
        system += f' ({escape(data["context"]["build"])})'
    system += f' · macOS {escape(data["macOS"])} · {escape(data["arch"])}'
    if not detail:
        title = f'<a href="{url}">{title}</a>'
    return f"""<article><div><h2><span class="badge {group}">{GROUPS[group]}</span>{title}</h2>
<p>{system} · {len(data['events'])} 条事件</p><p>{date}　<code>{escape(key)}</code></p></div>
<a href="{url}.json" download>下载 JSON</a></article>"""


def link(params):
    return "/?" + escape(urlencode(params)) if params else "/"


def groups(params, totals, quotas):
    tabs = []
    for name, label in GROUPS.items():
        args = {k: v for k, v in params.items() if k in ("version", "host", "q")}
        count = totals.get(name, 0) if name else sum(totals.values())
        if name:
            args["bucket"] = name
        active = ' aria-current="page"' if name == params.get("bucket", "") else ""
        tabs.append(f'<a class="group" href="{link(args)}"{active}>{label}<strong>{count:,}</strong></a>')
    warnings = []
    for name in ("manual", "fault"):
        remaining = quotas[name] - totals.get(name, 0)
        if remaining <= quotas[name] // 10:
            text = f"仅余 {remaining} 份" if remaining > 0 else "已满，暂停接收"
            warnings.append(f'<p class="warn">{GROUPS[name]}配额{text}</p>')
    return '<div class="groups">' + "".join(tabs) + '</div>' + "".join(warnings)


def filters(params):
    def select(key, label, choices):
        options = "".join(f'<option value="{k}"{" selected" if params.get(key) == k else ""}>{value}</option>'
                          for k, value in choices.items())
        return f'<label>{label}<select name="{key}"><option value="">全部</option>{options}</select></label>'

    bucket = params.get("bucket", "")
    controls = select("host", "目标应用", HOSTS)
    if bucket in ("", "manual"):
        controls += select("issue", "反馈问题", ISSUES) + select("frequency", "出现频率", FREQUENCIES)
    if bucket in ("", "fault"):
        controls += select("reason", "故障原因", FAULTS)
    return rf"""<form method="get" action="/" autocomplete="off">
<input type="hidden" name="bucket" value="{escape(bucket)}">
<label class="wide">报告编号<input name="q" placeholder="粘贴完整编号或前几位" maxlength="36"
 pattern="[0-9A-Fa-f\-]+" value="{escape(params.get('q',''))}" spellcheck="false"></label>
<label>小飞鼠版本<input name="version" maxlength="17" placeholder="如 1.4.0"
 pattern="[0-9]{{1,5}}[.][0-9]{{1,5}}[.][0-9]{{1,5}}" value="{escape(params.get('version',''))}"></label>
{controls}<button type="submit">查找报告</button></form>"""


def inbox(rows, number, params, count, totals, quotas):
    entries = "".join(render_entry(row) for row in rows)
    message = "暂无报告" if not sum(totals.values()) else "没有匹配的报告"
    previous = f'<a href="{link(dict(params, page=number-1))}">上一页</a>' if number > 1 else ""
    following = f'<a href="{link(dict(params, page=number+1))}">下一页</a>' if number * PAGE_SIZE < count else ""
    return page(f"""<h1>诊断收件箱</h1>{groups(params, totals, quotas)}{filters(params)}
<header><h2>匹配 {count:,} 份</h2><a href="/">清空筛选</a></header>
<section>{entries or f'<p class="empty">{message}</p>'}</section>
<footer>{previous}<p>第 {number} 页</p>{following}</footer>""")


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
        ("附带输入法组件事件", "有" if context["ime"] else "无"),
    )
    if audio:
        fields += (
            ("听写时长", seconds(audio["durationMs"])),
            ("停顿次数", f'{audio["pauses"]} 次'),
            ("停顿总时长", seconds(audio["pauseMs"])),
        )
    details = "".join(f'<div><dt>{label}</dt><dd>{value}</dd></div>' for label, value in fields)
    return f'<h2>触发时的设置与状态</h2><section><dl>{details}</dl></section>'


def render_event(event, reason):
    app = target(event)
    detail = f'<p>{app}</p>' if app else ""
    kind = event["kind"]
    mark = ' class="hit"' if kind == reason else ""
    return (f'<li{mark}><time>{event["ms"]:,} ms</time><div>{escape(EVENTS[kind])} '
            f'<code>{escape(kind)}</code>{detail}</div></li>')


def render_details(feedback):
    text = (feedback or {}).get("details")
    if not text:
        return ""
    return f'<h2>用户的描述</h2><section><p class="details" dir="auto">{escape(text)}</p></section>'


def delete_form(key, token):
    return f"""<form class="delete" method="post" action="/reports/{escape(key)}/delete">
<input type="hidden" name="token" value="{escape(token)}">
<label><input type="checkbox" name="confirm" value="1" required>永久删除这份报告，无法恢复</label>
<button type="submit">删除报告</button></form>"""


def report_detail(row, token):
    data = json.loads(row[2])
    timeline = "".join(render_event(event, data["reason"]) for event in data["events"])
    return page(f"""<h1>报告详情</h1><section>{render_entry(row, True)}</section>
{render_details(data.get("feedback"))}
{render_context(data.get("context"), data.get("audio"))}
<header><h2>事件时间线</h2><p>高亮标记触发原因 · 0 ms 为生成报告的时刻</p></header>
<section class="timeline"><ol>{timeline}</ol></section>
{delete_form(row[0], token)}""")


def deleted(key):
    return page(f"""<h1>报告已删除</h1><section><p class="empty">已永久删除 <code>{escape(key)}</code>。</p></section>
<footer><a href="/">返回诊断收件箱</a></footer>""")
