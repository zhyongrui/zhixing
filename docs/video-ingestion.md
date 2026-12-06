# 哔哩哔哩与抖音视频入库流程

本文用于知行地图的地点视频入库。每条视频都要经过「核实视频与地点 → 取得完整卡片信息 → 查重 → 写入 → 在公开接口和手机上复查」。账号批量分析也按同一标准逐条处理。

当前 iOS 仓库只包含客户端；生产地点、外链和管理接口仍由已有服务提供。当前生产服务器是 `root@101.42.37.194`，公开 API 根地址经现场健康检查确认为 `https://101.42.37.194`。后续入库必须先连接这台服务器确认部署配置；不要使用旧域名、旧 IP、记忆中的地址或客户端的 `APP_API_BASE` 猜测管理后台地址。

## 管理权限从哪里取得

本机没有 `.env` 或管理员令牌时，先检查**已经获授权的生产服务器**，不要据此断言无法入库，也不要要求用户重复提供视频资料。生产 Compose 从部署目录的 `.env.production` 读取 `ADMIN_TOKEN`；同一服务器上的 API 监听 `127.0.0.1:18787`（以当前 `compose.prod.yml` 为准）。可通过现有 SSH 授权登录，在服务器上确认该文件存在、`ADMIN_TOKEN` 已设置，再从服务器本机调用管理 API。令牌留在服务器，不复制到仓库、聊天或命令输出。

服务器上的当前部署目录为 `/opt/zhixing`；先检查该目录的 `.env.production`、Compose 文件、运行容器和反向代理配置。若目录或配置发生变化，再以这台服务器上的运行状态为准定位 API 和数据卷，不要在其他主机或旧域名上尝试。检查命令只输出容器名、项目路径、端口和配置文件位置，不打印环境变量值、令牌或完整容器环境。确认运行中的 API 确实属于知行生产服务后，再从它的 Compose 配置核对管理端口及公开 API 根地址。

操作前分别检查公开 HTTPS `/health` 和服务器本机管理接口。`/health` 成功只能证明服务可达；带令牌的 `GET /admin/links` 返回 200，才说明当前凭证可用于查重。可在服务器部署目录运行下面的只读探针，它只输出状态和外链数量：

```sh
python3 - <<'PY'
import json
import urllib.request
from pathlib import Path

lines = Path('.env.production').read_text().splitlines()
raw = next(line.split('=', 1)[1].strip() for line in lines if line.startswith('ADMIN_TOKEN='))
token = raw[1:-1] if len(raw) > 1 and raw[0] == raw[-1] and raw[0] in ('"', "'") else raw
request = urllib.request.Request(
    'http://127.0.0.1:18787/admin/links',
    headers={'Authorization': 'Bearer ' + token},
)
with urllib.request.urlopen(request, timeout=10) as response:
    links = json.load(response)['items']
    print('管理接口状态:', response.status, '外链数:', len(links))
PY
```

确认有权操作后，继续按下文查地点、按**平台视频 ID**查外链、核对封面和分类、写入、复查。若服务器 SSH 或管理接口确实无法访问，才记录具体失败环节并请用户恢复相应权限；不要把本地配置缺失当作生产服务不可用。服务器环境变量若改动过，先核对正在运行的 API 使用的是同一部署配置。

公开 API 只使用 `https://101.42.37.194`，并在每次操作前检查其 `/health`。不要访问或恢复使用已废弃的域名；若该 IP 的证书、DNS 或 HTTPS 入口发生变化，应先更新本节和部署配置，再继续入库。公开入口故障不能证明服务器本机管理接口不可用，也不能证明本机管理接口指向正确生产库。只有核对运行中的服务身份、数据库配置来源和管理员查重接口后，才能确认写入目标。不要绕过 TLS 校验或临时改用未经配置确认的域名。若目标库已确认但公开 HTTPS 复查仍不可用，停止新增写入并将已完成的核查与阻塞环节分开汇报；恢复公开访问后再按第 6 节完成复查。

## 管理权限从哪里取得

本机没有 `.env` 或管理员令牌时，先检查**已经获授权的生产服务器**，不要据此断言无法入库，也不要要求用户重复提供视频资料。生产 Compose 从部署目录的 `.env.production` 读取 `ADMIN_TOKEN`；同一服务器上的 API 监听 `127.0.0.1:18787`（以当前正在运行的容器 `docker inspect zhixing-api-1` 中的 `com.docker.compose.project.working_dir` 及 `compose.prod.yml` 为准）。可通过现有 SSH 授权登录，在服务器上确认该文件存在、`ADMIN_TOKEN` 已设置，再从服务器本机调用管理 API。令牌留在服务器，不复制到仓库、聊天或命令输出。

操作前分别检查**当前有效的公开 HTTPS 入口**（`/health`、`/places`、`/places/pins`）和服务器本机管理接口。注意：旧域名 `api.pinyu.cc`（对应历史配置 `sites-available/zhixing`）**已废弃**，不要再使用或尝试连通它；应以服务器上当前启用的 `zhixing-ip` 配置为准，并实测确认该 HTTPS 地址能正常返回 `/health`（`{"ok":true}`）以及 `/places`、`/places/pins` 地点数据，再将其用于后续公开复查。`/health` 成功只能证明服务可达；带令牌的 `GET /admin/links` 返回 200，才说明当前凭证可用于查重。可在服务器部署目录运行下面的只读探针，它只输出状态和外链数量：

```sh
python3 - <<'PY'
import json
import urllib.request
from pathlib import Path

lines = Path('.env.production').read_text().splitlines()
raw = next(line.split('=', 1)[1].strip() for line in lines if line.startswith('ADMIN_TOKEN='))
token = raw[1:-1] if len(raw) > 1 and raw[0] == raw[-1] and raw[0] in ('"', "'") else raw
request = urllib.request.Request(
    'http://127.0.0.1:18787/admin/links',
    headers={'Authorization': 'Bearer ' + token},
)
with urllib.request.urlopen(request, timeout=10) as response:
    links = json.load(response)['items']
    print('管理接口状态:', response.status, '外链数:', len(links))
PY
```

确认有权操作后，继续按下文查地点、按**平台视频 ID**查外链、核对封面和分类、写入、复查。若服务器 SSH 或管理接口确实无法访问，才记录具体失败环节并请用户恢复相应权限；不要把本地配置缺失当作生产服务不可用。服务器环境变量若改动过，先核对正在运行的 API 使用的是同一部署配置。

## 发布标准

一条视频只有同时满足以下条件才算完成入库：

1. 原视频可打开，确认是目标作者、目标内容，且有明确地点证据。
2. 使用视频的标准 HTTPS 地址：哔哩哔哩 `https://www.bilibili.com/video/BV.../`；抖音 `https://www.douyin.com/video/<数字 ID>`。
3. 标题是可读的纯文本；作者昵称与视频所属平台一致；真实封面是可访问的 HTTPS 图片。
4. 地点名称、层级、父级和地图坐标正确；没有重复地点或重复视频。
5. 公开地点详情返回这些字段，手机上的卡片能显示封面和作者；发布时间核实时显示日期，点击能打开对应视频。

接口虽然允许 `creatorName`、`thumbnailUrl` 和 `publishedAt` 留空，日常发布不能因此省略前两项。当前 iOS 会尝试在线补取哔哩哔哩视频的封面和作者；抖音没有这个补取逻辑，缺封面就会显示默认图标。为了让两种平台的卡片稳定一致，**两个平台入库时都填写作者与封面**。拿不到可信封面时先记为待处理，不要把默认图标当作完成状态。

`publishedAt` 记录平台标示的视频发布时间（不是拍摄日期，也不是入库日期）。新增抖音链接时，API 会读取公开视频页的描述字段并自动写入发布时间；短链会先跟随抖音自身跳转。页面没有提供日期或暂时无法访问时保留为空，客户端不显示日期。已有数据可用批量补齐命令重试，无需人工抄录。

页面仅给出发布日期而没有时分秒时，可将当天 `00:00:00+08:00` 写入 `publishedAt`，只把它当作**日期精度**的记录；接口返回的 UTC 时间可能显示为前一天 16:00，客户端按中国时区展示仍是原发布日期。不得把这个占位时间解释为视频实际发布时刻。

## 1. 建立候选清单

从博主主页分析「所有视频」时，先逐页收集可见作品，记录主页显示的作品数、实际取得的作品数和检查日期。逐条建立工作记录，不要只凭搜索结果或第一页就宣称全部分析完成。推荐记录以下字段：

| 字段 | 记录内容 |
| --- | --- |
| 视频 | 原始分享链接、标准地址、BV 号或抖音数字 ID |
| 内容 | 原标题、作者、平台、发布时间（能取得时） |
| 地点 | 候选地点、精度（省/市/景区/具体 POI）、证据出处 |
| 处理 | 待核实 / 已入库 / 不适合 / 链接失效、原因、地点 ID 与外链 ID |

标题、简介、视频画面与讲述、字幕、地点标记、评论可以互相印证。**账号归属地、相似风景、泛泛的旅行标签、单条未经核实的评论不足以确定地点。** 用户明确指出视频地点时也要核对链接确实指向所说的视频。只有一个宽泛区域能确认时，关联那个区域；能确认具体酒店或景点时，优先关联具体地点。跨多地的路线视频可以建明确的路线地点；不要为了多放几个地图点而猜测途经地点。

多城市或景区作品按作品页标注、字幕/讲述和实景地标逐处核实。只证明省份或城市时关联该行政地点；作品明确标注具体景区且画面相符时，应优先查找并关联该景区 POI。新建 POI 前必须取得可复核的地图坐标（地点库统一 GCJ-02）；仅有地名和地址、但地图点或坐标无法确认时，先列为待核实，不以城市中心或估算坐标代替。

无法确定的视频保留在待核实清单，写明缺少什么证据；失效、私密或 404 的链接单列，不入库。一个视频跨平台重复发布时先比较内容，按用户对该博主的既定平台偏好保留或替换，避免同一地点出现重复卡片。

## 2. 取得标准视频地址

- 哔哩哔哩：打开 `b23.tv` 等短链接，取得最终 BV 号，保存 `https://www.bilibili.com/video/BV.../`。去掉分享追踪参数。
- 抖音：打开 `v.douyin.com` 短链接，取得最终 `/video/<数字 ID>`，保存 `https://www.douyin.com/video/<数字 ID>`。短链接和搜索页链接不要直接入库：当前 iOS 依赖抖音域名路径中的 `/video/<数字 ID>` 提取 ID，标准长链接可让它优先唤起抖音 App。
- 核对跳转后的 ID、视频标题和作者与原分享内容一致。跳转到首页、搜索页、登录页或其他作品时停止入库。

查重以平台视频 ID 为主，不能只比原始 URL；同一视频的短链接和带参数的长链接可能不同。管理后台「外链」总览能查看全量链接。现有外链表没有 URL 唯一约束，重复入库需要在写入前主动排除。

## 3. 取得标题、作者和真实封面

### 哔哩哔哩

优先从视频详情取得 `data.title`、`data.owner.name`、`data.pic`，当前客户端使用的详情接口是：

```text
https://api.bilibili.com/x/web-interface/view?bvid=<BV号>
```

确认响应 `code == 0`、BV 号与目标一致，再使用这些字段。封面若以 `http://` 开头，换成可用的 `https://` 地址并验证图片。接口失败时打开原视频页核对，不要用搜索摘要猜作者或封面。

### 抖音

先确认本机网络/代理分流：若代理处于全局海外模式（如 Clash `global` 模式），抖音主页和视频页容易触发海外风控、默认 `+1` 区号登录弹窗或作品列表报「服务异常，重新刷新拉取数据」。抓取前先切换为规则模式，并确认 `douyin.com`、`iesdouyin.com`、`douyinpic.com` 走国内直连（`DIRECT`）。

先用标准视频地址在浏览器中打开，核对页面标题、作者和视频 ID。抖音普通 `curl` 可能只返回反爬脚本；上次遗漏封面正是因为停在了这一步。当前浏览器渲染后的页面提供 `lark:url:video_cover_image_url` 元数据，可用于取得封面。例如在装有 Microsoft Edge 的 Mac 上：

```sh
"/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge" \
  --headless=new --no-first-run --disable-gpu \
  --user-data-dir=/tmp/zhixing-douyin-meta \
  --dump-dom 'https://www.douyin.com/video/<数字 ID>' \
  > /tmp/zhixing-douyin.html
```

检查生成页面的 `link[rel=canonical]`、`title`、`meta[name=description]` 和 `meta[name="lark:url:video_cover_image_url"]`。封面地址中的 HTML 实体要解码，例如把 `&amp;` 还原为 `&`。页面若仍只有验证脚本、没有目标 ID 或元数据，就换正常浏览器核实或保留待处理；不要拿其他视频、博主头像或自制图片冒充封面。

两个平台都需要在保存前对封面 URL 发起 HEAD 或小范围 GET，确认返回 2xx 且 `Content-Type` 是图片，并在浏览器中查看图片确实属于该视频。抖音图片可能是带 `x-expires` 的签名 URL：检查到期时间；临近到期或返回 403 时重新取封面。不要把 `&amp;`、搜索高亮标签、验证码页面地址当成图片 URL。

**标题必须是纯文本。** 取原视频标题或文案的主要内容，去掉“复制打开抖音”等分享说明和无关的推广标签，不改动地点与内容事实。搜索结果可能把命中词包在 `<em class="keyword">...</em>` 里；优先使用视频详情原题。若只有带高亮标签的摘要，去除标签并解码 HTML 实体后，还要和原视频核对。崇明岛等 5 条卡片曾因直接保存搜索结果标题而在 iOS 显示 `<em class`，这类内容不能通过发布检查。

## 4. 确认地点和坐标

先在管理后台「地点」按名称及别名搜索，再比对地图位置，避免把同一酒店、景点建成多个地点。选择与视频证据匹配的最具体层级：省、市、区县或 POI。具体酒店应定位到酒店，不用城市中心代替。

新地点优先在管理后台用高德地图搜索、选点或拖动图钉。地点库的 `Place.lat/lng` 统一采用 **GCJ-02**，顺序是 `lat, lng`；高德地图组件返回 `[lng, lat]`，写入时不要颠倒。GPS、EXIF、Core Location 等 WGS-84 来源需要先转换成 GCJ-02，再与地图核对。不要未经转换就把 Apple 地理编码坐标直接入库。

地点层级按「省 → 市 → 区县（可选）→ POI」维护。管理后台可自动识别并补建省市；新建省市要使用各自的行政中心坐标，**不能把酒店或景点的坐标复制给省市**，否则会影响足迹照片的位置匹配。地点有父级是正常的数据关系，不要把“江苏省 · 南通市”之类的路径写进视频标题；当前 iOS 视频页只需展示地点名和视频卡片。

## 5. 写入管理后台

1. 在「地点」页确认现有地点；不存在时新建，核对名称、层级、父级和高德选点坐标。
2. 打开该地点的「外链」页，选择 `BILIBILI` 或 `DOUYIN`，填写纯文本标题、标准视频地址、平台作者昵称、已验证的封面 HTTPS 地址。
3. 选择内容标签：能执行路线/费用/交通等信息选「实用攻略」；第一人称旅行或沉浸影像选「旅行记录」；侧重历史、人文、地理解释选「深度讲解」；确实不属这三类选「其他」。内容看不清时不要猜标签，先待核实。
4. 同地点有多条视频时设置非负整数排序；默认 `0`，相同时按创建时间排序。保存前再次检查视频 ID 和地点。

批量操作可走管理 API，但必须先 SSH 到 `root@101.42.37.194`，从 `/opt/zhixing/.env.production` 读取管理配置，并在服务器本机调用 `http://127.0.0.1:18787`。不能复用任何旧地址。管理接口需要管理员令牌；脚本不要打印令牌或使用会输出请求头的 `curl -v`。当前接口契约如下：

| 操作 | 接口 | 关键字段 |
| --- | --- | --- |
| 查地点与标签 | `GET /places`, `GET /admin/link-tags` | 复用地点 ID；取得已有标签的 `tagId` |
| 建地点 | `POST /admin/places` | `name`, `level`, `lat`, `lng`, `parentId` 或 `ancestors` |
| 修正地点 | `PATCH /admin/places/:id` | 名称、层级、坐标、父级等需要修正的字段 |
| 建外链 | `POST /admin/places/:id/links` | `platform`, `title`, `url`, `creatorName`, `thumbnailUrl`, `publishedAt`, `sortOrder`, `tagId` |
| 修正外链 | `PATCH /admin/links/:id` | 仅传需要修改的字段 |
| 删除失效外链 | `DELETE /admin/links/:id` | 删除前确认链接确实失效或关联错误 |
| 查重与复查 | `GET /admin/links`, `GET /admin/places/:id/links` | 管理端需要令牌 |
| 公开验证 | `GET /places/:id`, `GET /places/pins` | 检查实际下发给客户端的数据 |

给已有抖音外链补齐页面公开的发布时间（只更新 `publishedAt` 为空的记录；API 服务器的 `.env` / `DATABASE_URL` 必须指向目标数据库）：

```sh
pnpm --filter @zhixing/api backfill:douyin-published-at
```

管理 API 要求外链地址和封面地址为 HTTPS；标题最多 100 字、作者最多 100 字、视频 URL 最多 500 字、封面 URL 最多 1000 字。`tagId` 是标签 ID，不是标签名称。校验允许作者、封面和标签为空；本流程的发布标准更严格。错误数据优先用 `PATCH` 修正，别通过再建一条来“覆盖”。视频失效或位置明显错误时在核实后删除外链；地点删除没有对应的日常管理接口，错误地点要单独确认是否有关联内容再处理。

## 6. 发布后复查

每批入库完成后逐条检查：

- 公开 `GET /places/:id` 的 `name`、`ancestors`、`lat/lng`、`links` 与预期相符；视频 ID、平台、标题、作者、封面都正确。
- `GET /places/pins` 中目标地点 `linkCount > 0`，地图上能找到；无视频地点不会显示在「知」地图。
- 封面 URL 仍返回图片，标题没有 `<em`、`</em>`、`&amp;` 或其他搜索/HTML 残留；全量管理外链中没有同 ID 重复项。
- 在手机上点开目标地点，确认卡片有真实封面和作者；点击抖音标准地址时优先进入抖音 App，哔哩哔哩链接打开目标视频。数据修正后退出该地点再进入即可重新拉取；只有改了客户端界面才需要重新构建和安装。

最后向用户汇报已入库的视频及地点、待核实项和失效/404 项，分别说明数量和原因。批量账号分析需要同时报告主页作品数与实际检查数；没有逐条检查到的作品不能计入“已完成”。

## 7. 每日博主增量扫描

生产机在 `/opt/zhixing/ingestion/` 运行无人值守增量扫描：对 `watchlist.json` 中的已入库博主拉新作品；**标题同时具备旅行信号且能匹配现有地点库地名的自动入库**；旅行向但地点不清、匹配不上已有地点、或封面校验失败的写入当日日志，**不自动新建地点**。

### 目录

| 路径 | 用途 |
| --- | --- |
| `/opt/zhixing/ingestion/scan_creators.py` | 主程序（仓库源文件：`tools/scan_creators.py`） |
| `/opt/zhixing/ingestion/watchlist.json` | 监控博主名单 |
| `/opt/zhixing/ingestion/cookies/bilibili.txt` | B 站 Cookie（权限 `600`，勿提交仓库） |
| `/opt/zhixing/ingestion/cookies/douyin.txt` | 抖音 Cookie（权限 `600`，勿提交仓库） |
| `/opt/zhixing/ingestion/state.json` | 各博主上次扫到的最新视频 ID |
| `/opt/zhixing/ingestion/logs/YYYY-MM-DD.md` | 当日报告 |
| `/opt/zhixing/ingestion/logs/latest.md` | 指向最近一次报告 |

查看最近结果：

```sh
ssh root@<生产机> 'cat /opt/zhixing/ingestion/logs/latest.md'
```

### 行为

- 查重：管理端 `GET /admin/links`，按 BV 号或抖音数字 ID。
- 地点：`GET /places/pins`，标题命中已有 `name`（长名优先）才入库。
- 封面：入库前 HEAD/GET 校验为图片 HTTPS。
- 标签：旅行记录 `tagId`（部署环境变量 `ZHIXING_TRAVEL_TAG_ID` 可覆盖）。
- 抖音比 B 站更依赖 Cookie；失败只记入「失败」节，不阻断 B 站扫描。

### Cron

服务器 crontab 示例（每天北京时间 09:30）：

```cron
30 9 * * * cd /opt/zhixing/ingestion && /usr/bin/python3 /opt/zhixing/ingestion/scan_creators.py >> /opt/zhixing/ingestion/logs/cron.log 2>&1
```

手动试跑（不写库、不改 state）：

```sh
python3 /opt/zhixing/ingestion/scan_creators.py --dry-run
```

### Cookie 续期

日志出现「cookie 可能失效」时：本机浏览器登录对应站点 → 复制 Cookie 覆盖服务器上的 `cookies/*.txt` → 再跑一次扫描。说明见 `tools/ingestion/cookies/README.md`。

### 真正无人值守自动入库还缺什么

当前 cron + `scan_creators.py` **链路已部署**，分类/查重/封面校验/写日志也齐；卡住点是**生产机拿不到完整登录态**，拉作品列表会空或报错（B 站常见 `-352`，抖音常见空列表）。

| 缺口 | 说明 | 怎么补 |
| --- | --- | --- |
| **完整 Cookie（硬性）** | `document.cookie` / 普通导出往往缺 **HttpOnly** 字段。B 站至少要有 `SESSDATA`（及常用的 `bili_jct`、`DedeUserID`）；抖音至少要有 `sessionid`（或等价会话字段，如 `sessionid_ss` / `sid_guard`）。没有这些，服务器侧 API 等同未登录。 | 用能导出 HttpOnly 的方式（浏览器扩展 Netscape 导出、DevTools Application 面板复制含 HttpOnly 的项，或本机已登录会话的桥接），写入 `/opt/zhixing/ingestion/cookies/*.txt`，`chmod 600`。 |
| **Cookie 保鲜** | 会话会过期；过期后 cron 仍会跑，但入库数为 0，只在日志「失败」里提示。 | 约定续期节奏（例如每周检查 `logs/latest.md`）；失效后按上一节覆盖 cookie 并手动试跑一次。 |
| **可选：浏览器桥接** | 若不愿把完整 cookie 长期放服务器：在已登录的本机/Cursor 浏览器里 `credentials:"include"` 拉作品 JSON，再 SSH 调 `POST /admin/places/:id/links` 入库（2026-12-09 已这样跑通）。 | 适合人工触发或本机定时；**不能替代**服务器 cron 的无人值守，除非再做成常驻本机 agent。 |
| **地点库覆盖** | 旅行向但标题对不上已有 `places/pins` 地名的只进「待核实」，**不会自动建点**（如斐济、北极、凉州/武威等）。 | 人工确认后补地点，或下次扫描时已有对应 `name` 再入库。 |
| **部署同步** | 仓库里改了 `tools/scan_creators.py` 后，需拷到生产机 `/opt/zhixing/ingestion/scan_creators.py` 才生效。 | `scp`/`rsync` 部署后再看 cron 日志。 |

**验收标准（自动入库算真正可用）：** 连续若干天 `logs/YYYY-MM-DD.md` 能扫到 B 站与抖音新作；明确匹配的进入「已入库」；cookie 失效时「失败」节有可读提示且不误删已有外链。
