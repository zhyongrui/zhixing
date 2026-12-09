# Cookie 文件（勿提交真实 cookie）

生产机路径：`/opt/zhixing/ingestion/cookies/`

- `bilibili.txt`
- `douyin.txt`

权限建议：`chmod 600`。

## 必须含 HttpOnly 字段

仅复制页面里的 `document.cookie` **不够**：关键会话往往是 HttpOnly，JS 读不到。

| 平台 | 至少需要 | 缺了会怎样 |
| --- | --- | --- |
| B 站 | `SESSDATA`（建议同时有 `bili_jct`、`DedeUserID`） | 空间稿件接口常见 `-352` / 空列表 |
| 抖音 | `sessionid`（或 `sessionid_ss` / `sid_guard` 等等价会话） | `aweme/post` 空列表或未登录 |

推荐用浏览器扩展导出 **Netscape** 格式，或从 DevTools → Application → Cookies 逐项确认上述名字存在后再拼成请求头。

## 格式

任选其一：

1. **Cookie 请求头原文**（推荐，最简单）  
   登录后确认含上表关键字段，把 `Cookie:` 后面的整段粘贴进文件。

2. **Netscape cookie 文件**  
   浏览器扩展导出，含制表符分隔字段（通常含 HttpOnly）。

3. **JSON 数组**  
   `[{"name":"SESSDATA","value":"..."}, ...]`

## 续期

日志出现 `cookie 可能失效`、B 站 `-352`、或抖音扫不到作品时：

1. 本机浏览器重新登录对应站点  
2. 用能带出 HttpOnly 的方式导出，覆盖服务器上的对应文件  
3. 手动跑一次：`python3 /opt/zhixing/ingestion/scan_creators.py`

更完整的「自动入库还缺什么」见 `docs/video-ingestion.md` §7。
