# Cookie 文件（勿提交真实 cookie）

生产机路径：`/opt/zhixing/ingestion/cookies/`

- `bilibili.txt`
- `douyin.txt`

权限建议：`chmod 600`。

## 格式

任选其一：

1. **Cookie 请求头原文**（推荐，最简单）  
   浏览器登录后，从开发者工具复制 `Cookie:` 后面的整段，粘贴进文件。

2. **Netscape cookie 文件**  
   可用浏览器扩展导出，含制表符分隔字段。

3. **JSON 数组**  
   `[{"name":"SESSDATA","value":"..."}, ...]`

## 续期

日志出现 `cookie 可能失效` 或抖音扫不到作品时：

1. 本机浏览器重新登录对应站点  
2. 复制最新 Cookie 覆盖服务器上的对应文件  
3. 手动跑一次：`python3 /opt/zhixing/ingestion/scan_creators.py`
