# iOS 真机安装与 API 配置

本文用于把知行安装到 iPhone 并确认 App 能连接知行服务。安装成功只说明签名和传输正常；如果 API 地址错了或不可达，地图、登录、注册仍会报网络错误。每次真机安装都按以下顺序检查，不根据记忆猜地址。

## 安装前检查

### 1. 确认 Xcode 签名

1. 用 Xcode 打开 `apps/ios/Zhixing.xcodeproj`，选择 `Zhixing` scheme 和已连接的 iPhone。
2. 在 Target → Signing & Capabilities 中启用 Automatically manage signing，选择已登录且有开发团队权限的 Apple Developer Team。
3. 确认 Bundle Identifier 是 `app.zhixing.ios`，Xcode 能为所选 Team 和这台设备取得有效的 provisioning profile。开发 profile 必须包含当前 iPhone 的 UDID。
4. 如 Xcode 报“找不到开发团队/描述文件/设备不在 profile 中”，先核对实际 Team、Bundle ID、设备注册和 profile，再安装。证书存在不代表该 App 和设备已有可用描述文件；证书名称里的字符串也不一定是本次构建使用的 Team ID。

#### 本机当前签名配置（2026-11-23）

这台开发 Mac 最近一次成功安装使用的是：

- Bundle ID：`app.zhixing.ios`
- `DEVELOPMENT_TEAM`：`AYTKJWBTH2`
- 开发证书显示名：`Apple Development: 3106419588@qq.com (V3F89599VS)`
- 自动生成的 profile：`iOS Team Provisioning Profile: app.zhixing.ios`
- 当时 profile 包含的 iPhone UDID：`00008150-000C08EE1441401C`
- 当时 profile 到期时间：**2026-11-27 15:18:45 CST**

这里曾把证书显示名末尾的 `V3F89599VS` 误当作 `DEVELOPMENT_TEAM`。该值不是上述成功构建所用的 Team ID；显式使用 `DEVELOPMENT_TEAM=V3F89599VS` 时，Xcode 找不到对应的账号/profile，于是报没有该 Team 的账号或 `app.zhixing.ios` 描述文件。改用本机自动签名配置实际使用的 `AYTKJWBTH2` 后，Xcode 为该 Bundle ID 和连接的 iPhone 生成了包含设备 UDID 的开发 profile，签名、安装成功。因此遇到同类错误时，应从 Xcode 的 Signing & Capabilities 和构建产物中的签名/profile 核对 Team，不要仅凭钥匙串证书名称猜 Team ID。

profile 是临时开发描述文件，以上到期时间之后必须让 Xcode 重新生成/更新 profile 并重新构建；到期时间也可能因自动签名刷新而变化。可以用以下命令检查本机证书和构建产物的实际签名信息：

```sh
# 可用的开发证书；括号内标识不能单独作为 DEVELOPMENT_TEAM 的依据
security find-identity -v -p codesigning

# 构建后读取 App 签名和内嵌 profile 的团队、名称、到期时间及设备列表
codesign -dv --verbose=4 '/tmp/zhixing-device-build/Build/Products/Debug-iphoneos/知行.app' 2>&1 | rg '^(Identifier|TeamIdentifier)='
security cms -D -i '/tmp/zhixing-device-build/Build/Products/Debug-iphoneos/知行.app/embedded.mobileprovision' | plutil -p - | rg 'TeamIdentifier|Name|ExpirationDate|ProvisionedDevices'
```

命令行构建可显式指定团队。通用情况下不要照抄占位值；Team ID 必须和 Xcode 中可用的开发团队及 profile 相符。本机当前配置可按下面命令构建：

```sh
xcodebuild \
  -project apps/ios/Zhixing.xcodeproj \
  -scheme Zhixing \
  -configuration Debug \
  -destination 'id=<当前 iPhone 的 UDID>' \
  -derivedDataPath /tmp/zhixing-device-build \
  CODE_SIGN_STYLE=Automatic \
  DEVELOPMENT_TEAM=AYTKJWBTH2 \
  APP_API_BASE=https://101.42.37.194 \
  build
```

### 2. 确认 API 地址

`apps/ios/project.yml` 的默认 `APP_API_BASE` 是 `http://localhost:8787`，仅供 iOS Simulator 访问 Mac 上的本地开发 API。真机上的 `localhost` 指 iPhone 自己，不是开发 Mac，也不是生产服务器。不可把这个默认值用于 iPhone 真机。

每次真机或发布构建前：

1. 从当前部署配置或服务负责人处确认 API 的正式 HTTPS 根地址。不要凭旧对话、旧 IP、旧域名、管理后台地址或 S3 地址猜测；客户端 API 地址必须指向提供 `/health`、`/places/pins`、`/auth/email/send` 等 API 路由的服务。
2. 从开发 Mac 的网络环境检查该地址：

   ```sh
   curl -fsS --max-time 10 '<API HTTPS 地址>/health'
   ```

   预期返回健康 JSON（例如 `{"ok":true}`）。TLS 握手、证书校验或连接失败时，先修复地址、证书或网络入口，不要继续把它当作可用地址打包。
3. 确认 iPhone 当前网络也能访问这个 HTTPS 地址。若手机使用蜂窝网络、VPN、代理或不同 Wi-Fi，Mac 成功不能证明手机也能访问；可在 iPhone Safari 打开 `/health` 验证 TLS 和网络路径。
4. 构建时显式传入已确认地址：`APP_API_BASE=https://...`。成功构建后，检查产物内的配置确实不是 localhost：

   ```sh
   /usr/libexec/PlistBuddy \
     -c 'Print :APIBase' \
     /tmp/zhixing-device-build/Build/Products/Debug-iphoneos/知行.app/Info.plist
   ```

   输出应与已验证的 API 根地址一致。检查通过后再安装，避免把模拟器配置误装到手机。

若目前没有确认可用的真机 API 地址，先停止在“待配置 API”状态：可以构建供本地检查，但地图、登录、注册等网络功能不会在手机上正常工作。不要自行把 `localhost` 换成未经核实的 IP；HTTPS 证书也必须对该主机名或 IP 有效。

上面的 `https://101.42.37.194` 是本机最近一次真机安装前实际检查并成功返回 `{"ok":true}` 的 API 地址。它只代表当时检查结果；每次安装仍要按本节步骤确认服务和手机网络当前可达。

### 3. 确认安装对象

确认 iPhone 已连接、已配对，并已开启 Developer Mode：

```sh
xcrun devicectl list devices
```

安装时使用刚才成功构建的 `.app` 路径和对应设备 UDID：

```sh
xcrun devicectl device install app \
  --device '<当前 iPhone 的 UDID>' \
  /tmp/zhixing-device-build/Build/Products/Debug-iphoneos/知行.app
```

确认安装成功后启动：

```sh
xcrun devicectl device process launch \
  --device '<当前 iPhone 的 UDID>' \
  app.zhixing.ios
```

本机最近一次成功安装使用的设备 UDID 是 `00008150-000C08EE1441401C`。构建、安装、启动的完整命令如下（API 地址和签名 profile 使用前仍需按上文检查）：

```sh
xcodebuild \
  -project apps/ios/Zhixing.xcodeproj \
  -scheme Zhixing \
  -configuration Debug \
  -destination 'id=00008150-000C08EE1441401C' \
  -derivedDataPath /tmp/zhixing-device-build \
  CODE_SIGN_STYLE=Automatic \
  DEVELOPMENT_TEAM=AYTKJWBTH2 \
  APP_API_BASE=https://101.42.37.194 \
  build

xcrun devicectl device install app \
  --device 00008150-000C08EE1441401C \
  /tmp/zhixing-device-build/Build/Products/Debug-iphoneos/知行.app

xcrun devicectl device process launch \
  --device 00008150-000C08EE1441401C \
  app.zhixing.ios
```

## 从登录/注册页开始

登录令牌保存在 iOS Keychain 中。卸载 App 再安装**不保证**清除 Keychain 项；不能把卸载重装当成重置登录态的方法。

当前代码支持仅 Debug 生效的启动参数 `--reset-session`。在 Xcode 的 Zhixing scheme → Run → Arguments Passed On Launch 中添加它，启动一次后会删除本地令牌，并重置欢迎视频完成状态、顺序和播放页，再移除该参数。Release 构建会忽略此参数。此操作会重置本机登录和欢迎页状态，不会删除服务器账号，也不会修复 API 地址或签名问题。不要在真机上因登录页未出现而反复卸载，先判断是 Keychain 中仍有会话，还是 `/me` 网络请求失败。

## 安装后验证

1. 登录/注册页打开后，验证邮箱验证码服务可用；若提示连接失败，先检查构建产物中的 `APIBase`、手机到 `/health` 的访问和 TLS 证书，不要先清账号或重置服务器。
2. 登录后确认地图地点加载。服务器访问日志中应能看到来自 App 的 `/me` 与 `/places/pins` 请求，并返回成功状态。
3. 若需返回登录页，使用 Debug 的 `--reset-session` 参数；仅覆盖安装不会清除 Keychain 登录状态。
4. 若构建签名失败，不要卸载手机上现有版本。修复签名并成功生成新 `.app` 后，再执行安装命令。

## 故障快速判断

| 表现 | 先检查 |
| --- | --- |
| Xcode 找不到 Team 或 provisioning profile | 对照 Xcode 中实际可用的 Team 与 Bundle ID；不要把证书显示名括号中的值直接当作 Team ID；确认设备 UDID 已包含在开发 profile 中，且 profile 未过期 |
| App 打开但一直加载或提示 TLS error | 产物 `APIBase` 是否不是 localhost、域名/IP 是否当前有效、HTTPS 证书是否匹配且有效、手机网络是否能到达服务 |
| 手机还停留在已登录状态 | Keychain 会跨卸载保留；用 Debug 的 `--reset-session` 启动一次 |
| Safari `/health` 正常但 App 请求失败 | 确认安装的 `.app` 使用同一 API 地址，并查看 App 请求路径和服务器访问日志 |
| Mac 上 `/health` 正常但手机失败 | 手机所用 Wi-Fi/蜂窝网络、VPN/代理、DNS 和防火墙入口可能不同；以手机网络实测为准 |
