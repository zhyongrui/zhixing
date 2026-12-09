#!/usr/bin/env python3
"""Daily incremental scan of watched creators: auto-ingest clear places, log uncertain.

Designed to run on the production host under /opt/zhixing/ingestion/.
Reads ADMIN_TOKEN from /opt/zhixing/.env.production; never prints the token.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone, timedelta
from http.cookiejar import MozillaCookieJar
from pathlib import Path
from typing import Any

CST = timezone(timedelta(hours=8))
DEFAULT_BASE = Path(os.environ.get("ZHIXING_INGESTION_DIR", "/opt/zhixing/ingestion"))
ENV_PRODUCTION = Path(os.environ.get("ZHIXING_ENV_FILE", "/opt/zhixing/.env.production"))
API_BASE = os.environ.get("ZHIXING_API_BASE", "http://127.0.0.1:18787")
TRAVEL_TAG_ID = os.environ.get("ZHIXING_TRAVEL_TAG_ID", "cmwvi3ogg00gkpi2i5uwvov4l")

SKIP_RE = re.compile(
    r"(食谱|教程|做法|开箱|测评|幕后|花絮|厨艺|厨房|烹饪|在家做|自己做|"
    r"办公室|互联网食堂|RoomTour|租到|领证|粉丝|抽奖|答疑|问答|百大|"
    r"器材|相机|麦克风|调色|软件|AE|PR|达芬奇|配音|游戏|番剧|动画|"
    r"用爱发电|结婚先等等|死肌肉|高考|英语听力|期末|宿舍)"
)
TRAVEL_HINT_RE = re.compile(
    r"(旅行|旅游|游记|逛吃|之行|边境|街头|城市|自驾|徒步|露营|打卡|"
    r"去了一趟|在.{0,8}(拍|吃|逛|玩)|vlog|Vlog|VLOG|样片|入境|"
    r"探访|慢游|暴走|组团|带.+去|景区|古镇|岛|湖|山|沙漠|草原)"
)

WBI_OE = [
    46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35, 27, 43, 5, 49,
    33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13, 37, 48, 7, 16, 24, 55, 40, 61,
    26, 17, 0, 1, 60, 51, 30, 4, 22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36,
    20, 34, 44, 52,
]


def today_cst() -> str:
    return datetime.now(CST).strftime("%Y-%m-%d")


def load_json(path: Path, default: Any) -> Any:
    if not path.exists():
        return default
    return json.loads(path.read_text(encoding="utf-8"))


def save_json(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def read_admin_token(env_file: Path) -> str:
    lines = env_file.read_text(encoding="utf-8").splitlines()
    raw = next(line.split("=", 1)[1].strip() for line in lines if line.startswith("ADMIN_TOKEN="))
    if len(raw) > 1 and raw[0] == raw[-1] and raw[0] in ("\"", "'"):
        return raw[1:-1]
    return raw


def api(token: str, method: str, path: str, payload: dict | None = None) -> Any:
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Authorization": "Bearer " + token}
    if data is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(API_BASE + path, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.load(resp)


def load_cookie_header(cookie_path: Path) -> str:
    """Accept Netscape cookie file or a simple `name=value; ...` text file."""
    if not cookie_path.exists():
        return ""
    text = cookie_path.read_text(encoding="utf-8").strip()
    if not text:
        return ""
    if "\t" in text or text.startswith("# Netscape") or text.startswith("# HttpOnly"):
        jar = MozillaCookieJar(str(cookie_path))
        jar.load(ignore_discard=True, ignore_expires=True)
        return "; ".join(f"{c.name}={c.value}" for c in jar)
    # Already a Cookie header or JSON list
    if text.startswith("["):
        items = json.loads(text)
        return "; ".join(f"{c['name']}={c['value']}" for c in items if "name" in c and "value" in c)
    if text.startswith("{"):
        obj = json.loads(text)
        if isinstance(obj, dict) and "cookies" in obj:
            return "; ".join(f"{c['name']}={c['value']}" for c in obj["cookies"])
        return "; ".join(f"{k}={v}" for k, v in obj.items())
    return text.replace("\n", "; ")


def http_get_json(url: str, cookie: str = "", referer: str = "") -> dict:
    headers = {
        "User-Agent": (
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
            "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
        ),
    }
    if cookie:
        headers["Cookie"] = cookie
    if referer:
        headers["Referer"] = referer
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=25) as resp:
        return json.load(resp)


def cover_ok(url: str) -> bool:
    if not url or not url.startswith("https://"):
        return False
    try:
        req = urllib.request.Request(
            url,
            method="HEAD",
            headers={
                "User-Agent": "Mozilla/5.0",
                "Referer": "https://www.bilibili.com/",
            },
        )
        with urllib.request.urlopen(req, timeout=12) as resp:
            ct = (resp.headers.get("Content-Type") or "").lower()
            return 200 <= resp.status < 300 and ct.startswith("image/")
    except Exception:
        try:
            req = urllib.request.Request(
                url,
                headers={"User-Agent": "Mozilla/5.0", "Referer": "https://www.douyin.com/"},
            )
            with urllib.request.urlopen(req, timeout=12) as resp:
                ct = (resp.headers.get("Content-Type") or "").lower()
                chunk = resp.read(32)
                return 200 <= resp.status < 300 and (ct.startswith("image/") or chunk[:3] in (b"\xff\xd8\xff", b"\x89PN"))
        except Exception:
            return False


def existing_video_ids(token: str) -> set[str]:
    links = api(token, "GET", "/admin/links")["items"]
    ids: set[str] = set()
    for item in links:
        url = item.get("url") or ""
        if m := re.search(r"(BV[0-9A-Za-z]+)", url):
            ids.add(m.group(1))
        if m := re.search(r"/video/(\d+)", url):
            ids.add(m.group(1))
    return ids


def place_index(token: str) -> list[tuple[str, str]]:
    """Return (name, id) sorted by name length descending for greedy match."""
    pins = api(token, "GET", "/places/pins")
    if isinstance(pins, dict):
        pins = pins.get("items") or pins
    pairs = [(p["name"], p["id"]) for p in pins if p.get("name") and p.get("id")]
    pairs.sort(key=lambda x: len(x[0]), reverse=True)
    return pairs


def match_place(title: str, places: list[tuple[str, str]]) -> tuple[str, str] | None:
    # Prefer longer official names; skip ultra-short ambiguous tokens.
    for name, pid in places:
        if len(name) < 2:
            continue
        if name in title:
            return name, pid
        # Allow matching without 省/市/区 suffix when title uses short form
        for suffix in ("特别行政区", "维吾尔自治区", "壮族自治区", "回族自治区", "自治区", "省", "市", "地区", "县"):
            if name.endswith(suffix) and len(name) - len(suffix) >= 2:
                short = name[: -len(suffix)]
                if short and short in title:
                    return name, pid
    return None


def classify(title: str, places: list[tuple[str, str]]) -> tuple[str, str | None, str]:
    """Return (action, place_id_or_none, reason). action: ingest|uncertain|skip"""
    if SKIP_RE.search(title):
        return "skip", None, "非旅行关键词"
    hit = match_place(title, places)
    travelish = bool(TRAVEL_HINT_RE.search(title))
    if hit and travelish:
        return "ingest", hit[1], f"匹配地点「{hit[0]}」"
    if hit and not travelish:
        return "skip", None, f"命中地点「{hit[0]}」但缺少旅行信号"
    if travelish:
        return "uncertain", None, "旅行向但未匹配到已有地点"
    return "skip", None, "无明确旅行/地点信号"


# ---------- Bilibili ----------

def bilibili_mixin_key(cookie: str) -> str:
    nav = http_get_json("https://api.bilibili.com/x/web-interface/nav", cookie=cookie, referer="https://www.bilibili.com/")
    img = nav["data"]["wbi_img"]["img_url"].rsplit("/", 1)[-1].split(".")[0]
    sub = nav["data"]["wbi_img"]["sub_url"].rsplit("/", 1)[-1].split(".")[0]
    raw = img + sub
    return "".join(raw[i] for i in WBI_OE)[:32]


def bilibili_sign(params: dict, mixin_key: str) -> str:
    params = dict(params)
    params["wts"] = int(time.time())
    query = urllib.parse.urlencode(sorted(params.items()))
    params["w_rid"] = hashlib.md5((query + mixin_key).encode()).hexdigest()
    return urllib.parse.urlencode(params)


def fetch_bilibili(mid: int, cookie: str, since_id: str | None, limit: int = 40) -> list[dict]:
    mixin = bilibili_mixin_key(cookie)
    out: list[dict] = []
    pn = 1
    while len(out) < limit and pn <= 5:
        qs = bilibili_sign({"mid": mid, "ps": 30, "pn": pn, "order": "pubdate"}, mixin)
        url = "https://api.bilibili.com/x/space/wbi/arc/search?" + qs
        data = None
        last_err = None
        for attempt in range(3):
            data = http_get_json(url, cookie=cookie, referer=f"https://space.bilibili.com/{mid}")
            if data.get("code") == 0:
                break
            last_err = f"Bilibili API code={data.get('code')} msg={data.get('message')}"
            if data.get("code") in (-352, -412, 412):
                time.sleep(1.5 * (attempt + 1))
                mixin = bilibili_mixin_key(cookie)
                qs = bilibili_sign({"mid": mid, "ps": 30, "pn": pn, "order": "pubdate"}, mixin)
                url = "https://api.bilibili.com/x/space/wbi/arc/search?" + qs
                continue
            raise RuntimeError(last_err)
        if not data or data.get("code") != 0:
            raise RuntimeError(last_err or "Bilibili API failed")
        vlist = data["data"]["list"]["vlist"]
        if not vlist:
            break
        stop = False
        for v in vlist:
            bvid = v["bvid"]
            if since_id and bvid == since_id:
                stop = True
                break
            pic = v.get("pic") or ""
            if pic.startswith("//"):
                pic = "https:" + pic
            if pic.startswith("http://"):
                pic = "https://" + pic[7:]
            out.append(
                {
                    "id": bvid,
                    "title": (v.get("title") or "").strip(),
                    "url": f"https://www.bilibili.com/video/{bvid}",
                    "cover": pic,
                    "platform": "BILIBILI",
                    "created": v.get("created"),
                }
            )
            if len(out) >= limit:
                break
        if stop or len(vlist) < 30:
            break
        pn += 1
        time.sleep(0.35)
    return out


# ---------- Douyin ----------

def fetch_douyin(sec_uid: str, cookie: str, since_id: str | None, limit: int = 30) -> list[dict]:
    if not cookie:
        raise RuntimeError("抖音 cookie 文件为空或不存在，请续期")
    out: list[dict] = []
    max_cursor = 0
    pages = 0
    while len(out) < limit and pages < 5:
        params = {
            "device_platform": "webapp",
            "aid": "6383",
            "channel": "channel_pc_web",
            "sec_user_id": sec_uid,
            "max_cursor": str(max_cursor),
            "count": "20",
            "publish_video_strategy_type": "2",
        }
        url = "https://www.douyin.com/aweme/v1/web/aweme/post/?" + urllib.parse.urlencode(params)
        try:
            data = http_get_json(url, cookie=cookie, referer=f"https://www.douyin.com/user/{sec_uid}")
        except urllib.error.HTTPError as e:
            raise RuntimeError(f"抖音接口 HTTP {e.code}，cookie 可能失效") from e
        if data.get("status_code") not in (0, None) and data.get("status_code") != 0:
            # some responses use status_code 0 for ok
            if data.get("status_code"):
                raise RuntimeError(f"抖音接口 status_code={data.get('status_code')}，cookie 可能失效")
        aweme_list = data.get("aweme_list") or []
        if not aweme_list:
            # empty can also mean cookie/login wall
            if pages == 0 and not data.get("has_more"):
                raise RuntimeError("抖音未返回作品列表，cookie 可能失效或需验证")
            break
        stop = False
        for a in aweme_list:
            vid = str(a.get("aweme_id") or "")
            if not vid:
                continue
            if since_id and vid == since_id:
                stop = True
                break
            title = (a.get("desc") or "").strip() or (a.get("share_info") or {}).get("share_title") or vid
            cover = ""
            for key in ("video",):
                video = a.get(key) or {}
                cover_obj = video.get("cover") or video.get("origin_cover") or {}
                urls = cover_obj.get("url_list") or []
                if urls:
                    cover = urls[0]
                    break
            if cover.startswith("http://"):
                cover = "https://" + cover[7:]
            out.append(
                {
                    "id": vid,
                    "title": re.sub(r"\s+", " ", title)[:100],
                    "url": f"https://www.douyin.com/video/{vid}",
                    "cover": cover,
                    "platform": "DOUYIN",
                    "created": a.get("create_time"),
                }
            )
            if len(out) >= limit:
                break
        if stop:
            break
        if not data.get("has_more"):
            break
        max_cursor = data.get("max_cursor") or 0
        pages += 1
        time.sleep(0.5)
    return out


def ingest_link(token: str, place_id: str, video: dict, creator_name: str) -> dict:
    payload = {
        "platform": video["platform"],
        "title": video["title"][:100],
        "url": video["url"][:500],
        "creatorName": creator_name[:100],
        "thumbnailUrl": video["cover"][:1000],
        "sortOrder": 0,
        "tagId": TRAVEL_TAG_ID,
    }
    return api(token, "POST", f"/admin/places/{place_id}/links", payload)


def write_report(
    log_path: Path,
    latest_path: Path,
    date_str: str,
    ingested: list[dict],
    uncertain: list[dict],
    skipped: int,
    failures: list[str],
) -> None:
    lines = [
        f"# {date_str} 增量扫描",
        "",
        f"## 摘要：新入库 {len(ingested)} / 待核实 {len(uncertain)} / 跳过 {skipped} / 失败 {len(failures)}",
        "",
        "## 已入库",
        "",
    ]
    if ingested:
        for row in ingested:
            lines.append(
                f"- [{row['platform']}] {row['creator']} → {row['place']} | "
                f"`{row['id']}` | {row['title']} | {row['url']}"
            )
    else:
        lines.append("- （无）")
    lines += ["", "## 待核实", "", "| 平台 | 作者 | ID | 标题 | 原因 | 链接 |", "| --- | --- | --- | --- | --- | --- |"]
    if uncertain:
        for row in uncertain:
            title = row["title"].replace("|", "/")
            reason = row["reason"].replace("|", "/")
            lines.append(
                f"| {row['platform']} | {row['creator']} | `{row['id']}` | {title} | {reason} | {row['url']} |"
            )
    else:
        lines.append("| — | — | — | — | — | — |")
    lines += ["", "## 失败", ""]
    if failures:
        for f in failures:
            lines.append(f"- {f}")
    else:
        lines.append("- （无）")
    lines.append("")
    log_path.parent.mkdir(parents=True, exist_ok=True)
    log_path.write_text("\n".join(lines), encoding="utf-8")
    try:
        if latest_path.exists() or latest_path.is_symlink():
            latest_path.unlink()
        latest_path.symlink_to(log_path.name)
    except OSError:
        latest_path.write_text(log_path.read_text(encoding="utf-8"), encoding="utf-8")


def run(base: Path, dry_run: bool = False, limit: int = 40) -> int:
    watchlist_path = base / "watchlist.json"
    state_path = base / "state.json"
    logs_dir = base / "logs"
    bili_cookie_path = base / "cookies" / "bilibili.txt"
    dy_cookie_path = base / "cookies" / "douyin.txt"

    watchlist = load_json(watchlist_path, {"creators": []})
    creators = watchlist.get("creators") or []
    if not creators:
        print("watchlist.json 为空，退出", file=sys.stderr)
        return 2

    token = read_admin_token(ENV_PRODUCTION)
    known = existing_video_ids(token)
    places = place_index(token)
    state = load_json(state_path, {})

    bili_cookie = load_cookie_header(bili_cookie_path)
    dy_cookie = load_cookie_header(dy_cookie_path)

    ingested: list[dict] = []
    uncertain: list[dict] = []
    failures: list[str] = []
    skipped = 0

    for creator in creators:
        platform = (creator.get("platform") or "").upper()
        name = creator.get("creatorName") or creator.get("name") or "unknown"
        key = creator.get("id") or f"{platform}:{name}"
        since = (state.get(key) or {}).get("latest_id")
        print(f"SCAN {platform} {name} since={since or '-'}", flush=True)
        time.sleep(1.2)
        try:
            if platform == "BILIBILI":
                mid = int(creator["mid"])
                videos = fetch_bilibili(mid, bili_cookie, since, limit=limit)
            elif platform == "DOUYIN":
                sec_uid = creator["sec_uid"]
                videos = fetch_douyin(sec_uid, dy_cookie, since, limit=limit)
            else:
                failures.append(f"{name}: 未知平台 {platform}")
                continue
        except Exception as e:
            failures.append(f"{name}({platform}): {e}")
            continue

        newest_id = videos[0]["id"] if videos else since
        for video in videos:
            if video["id"] in known:
                skipped += 1
                continue
            action, place_id, reason = classify(video["title"], places)
            if action == "skip":
                skipped += 1
                continue
            if action == "uncertain":
                uncertain.append(
                    {
                        "platform": video["platform"],
                        "creator": name,
                        "id": video["id"],
                        "title": video["title"],
                        "reason": reason,
                        "url": video["url"],
                    }
                )
                continue
            # ingest
            if not video.get("cover") or not cover_ok(video["cover"]):
                uncertain.append(
                    {
                        "platform": video["platform"],
                        "creator": name,
                        "id": video["id"],
                        "title": video["title"],
                        "reason": "地点可匹配但封面校验失败",
                        "url": video["url"],
                    }
                )
                continue
            place_name = next((n for n, i in places if i == place_id), place_id)
            if dry_run:
                ingested.append(
                    {
                        "platform": video["platform"],
                        "creator": name,
                        "id": video["id"],
                        "title": video["title"],
                        "place": place_name,
                        "url": video["url"],
                    }
                )
                known.add(video["id"])
                continue
            try:
                ingest_link(token, place_id, video, name)
                ingested.append(
                    {
                        "platform": video["platform"],
                        "creator": name,
                        "id": video["id"],
                        "title": video["title"],
                        "place": place_name,
                        "url": video["url"],
                    }
                )
                known.add(video["id"])
            except Exception as e:
                failures.append(f"入库失败 {name} {video['id']}: {e}")

        if newest_id:
            state[key] = {
                "latest_id": newest_id,
                "updated_at": datetime.now(CST).isoformat(timespec="seconds"),
                "creatorName": name,
                "platform": platform,
            }

    date_str = today_cst()
    log_path = logs_dir / f"{date_str}.md"
    latest_path = logs_dir / "latest.md"
    write_report(log_path, latest_path, date_str, ingested, uncertain, skipped, failures)
    if not dry_run:
        save_json(state_path, state)
    print(
        f"DONE ingested={len(ingested)} uncertain={len(uncertain)} "
        f"skipped={skipped} failures={len(failures)} log={log_path}",
        flush=True,
    )
    return 1 if failures else 0


def main() -> None:
    parser = argparse.ArgumentParser(description="Scan watched creators for new travel videos")
    parser.add_argument("--base", type=Path, default=DEFAULT_BASE, help="ingestion data directory")
    parser.add_argument("--dry-run", action="store_true", help="classify only, do not POST links or update state")
    parser.add_argument("--limit", type=int, default=40, help="max new videos to inspect per creator")
    args = parser.parse_args()
    raise SystemExit(run(args.base, dry_run=args.dry_run, limit=args.limit))


if __name__ == "__main__":
    main()
