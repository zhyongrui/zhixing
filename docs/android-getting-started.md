# Android 开发入门

本文给准备开发 Android 客户端的同学一条从了解项目到提交首个功能的路径。仓库目前只有 iOS 客户端，尚无 Android 工程；本文记录的是现状和协作边界，不代表 Android 的技术选型或全部产品需求已经定稿。

## 先看什么

| 目的 | 位置 |
| --- | --- |
| 产品简介、仓库结构和多端原则 | [仓库 README](../README.md) |
| 当前 iOS 功能与本机相册行为 | [iOS README](../apps/ios/README.md) |
| 主流程、页面入口 | [RootView.swift](../apps/ios/RootView.swift)、[MapScreen.swift](../apps/ios/MapScreen.swift) |
| 地点、外链等客户端数据字段 | [Models.swift](../apps/ios/Models.swift) |
| 网络请求、登录与凭证处理的现有实现 | [APIClient.swift](../apps/ios/APIClient.swift)、[AccountSession.swift](../apps/ios/AccountSession.swift) |
| 相册地图和整理行为 | [PhotoLibraryMap.swift](../apps/ios/PhotoLibraryMap.swift)、[PhotoReview.swift](../apps/ios/PhotoReview.swift) |
| 视觉素材和颜色 | [Assets.xcassets](../apps/ios/Assets.xcassets)、[BrandTheme.swift](../apps/ios/BrandTheme.swift) |
| 内容入库流程（主要供内容维护者使用） | [video-ingestion.md](video-ingestion.md) |

iOS 代码是现有产品行为的参考，不是跨端 API 的正式规格，也不要求逐像素复制 iOS 界面。设计稿、Android 包名、地图 SDK 等若未在任务中确定，应与项目负责人确认后再固定到工程里。

## 当前产品边界

- 「知」展示有视频链接的地点；点击地点查看简介、层级路径和外部视频链接。地点和链接来自服务端。
- 「行」读取设备相册中带位置信息的照片、视频，在地图上聚合并浏览。浏览相册不会自动上传媒体或创建服务端足迹。
- 账号支持邮箱注册、登录和找回密码。现有 iOS 还包含相册整理、收藏、删除确认、本机草稿等行为；Android 应按阶段确定范围，不能把 iOS 的 PhotoKit 实现直接视为 Android 需求或能力。
- 地点 ID、账号和服务端足迹应跨端一致；照片权限、图库操作、地图交互和本地存储由各平台按自身机制实现。

## API 和环境

服务端源码目前不在本仓库。iOS 的 `http://localhost:8787` 是 iOS 模拟器访问开发 Mac 的默认值，**不能作为 Android 模拟器或真机地址**。Android 开发前，向服务负责人取得当前可用的开发或测试 API 根地址、测试账号、接口说明和需要的访问权限。真机使用的 HTTPS 地址要在设备上实际验证；不要照搬历史文档中的生产 IP，也不要关闭 TLS 校验。API 地址和密钥不提交 Git。

从现有客户端可确认的接口：

| 用途 | 方法与路径 | 现有代码 |
| --- | --- | --- |
| 地图地点 | `GET /places/pins` | `MapScreen.swift` |
| 地点详情与外链 | `GET /places/:id` | `PlaceVideosSheet.swift` |
| 当前用户 | `GET /me`，Bearer token | `AccountSession.swift` |
| 发送注册验证码、验证邮箱 | `POST /auth/email/send`、`POST /auth/email/verify` | `AccountSession.swift` |
| 注册、密码登录 | `POST /auth/email/register`、`POST /auth/email/password` | `AccountSession.swift` |
| 发送重置验证码、重置密码 | `POST /auth/password-reset/send`、`POST /auth/password-reset` | `AccountSession.swift` |
| 服务端足迹 | `GET /me/footprints`、`POST /footprints` | `apps/ios/README.md` 中列出；当前 iOS 相册地图不依赖这些接口 |

这张表是代码索引，不是完整契约。字段、错误码、分页、鉴权和兼容策略需对照当前服务端确认；不要仅依据 Swift 模型猜测服务端的全部响应。未来形成稳定契约时放到 `packages/contracts/`，供所有客户端共同校验。

## 建议的第一阶段

1. 与项目负责人确认 Android 首期功能范围、目标设备与系统版本、包名、设计稿，以及地图服务选型。首期可先贯通邮箱登录、「知」地图、地点详情和外链打开。
2. 确认开发 API、测试账号和接口响应；先在设备上检查 `/health`、`/places/pins`，再开始界面开发。
3. 在 `apps/android/` 建独立 Android 工程，记录 Android Studio、JDK、SDK 版本和运行命令到 `apps/android/README.md`。本机地址、签名文件和令牌放在不入库的配置中，提供无密钥的配置示例。
4. 将请求模型、网络层、登录状态和 UI 分开，保留可替换的 API 地址。若接口与现有 iOS 行为不一致，先记录差异并核对服务端，而不是在 Android 单端私自定义新字段。
5. 用模拟器和至少一台真机走通启动、登录、地图加载、地点详情、外链打开、网络失败与登录过期。若首期包含相册功能，再单列媒体权限、定位元数据、图库变更和删除确认的验收清单。

## 提交与协作

- Android 代码放在 `apps/android/`；跨端约定或接口变化同步更新仓库文档，并通知其他客户端维护者。
- 不提交账号密码、token、签名材料、私有 API 地址或用户相册内容。
- 首个 PR 附上运行步骤、已实现范围、截图或录屏、测试设备和未完成事项。涉及服务端字段或鉴权改动时，说明兼容旧客户端的方案。
- 如果缺少 API 权限、设计稿或产品决策，记录具体阻塞项和需要谁确认；可以先完成不依赖该决定的工程搭建与界面骨架。
