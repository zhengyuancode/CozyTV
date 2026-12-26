<div align="center">
  <img src="apps/cozytv/macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_256.png" width="128" alt="CozyTV icon" />
  <h1>CozyTV</h1>
  <p><strong>把内容源、搜索、播放、弹幕和「一起看」，装进一个客户端。</strong></p>
  <p>
    <a href="https://github.com/zhengyuancode/CozyTV/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/zhengyuancode/CozyTV?style=flat-square" /></a>
    <img alt="Platforms" src="https://img.shields.io/badge/platform-macOS%20%7C%20iPhone%20%2F%20iPad%20%7C%20Windows-1f6feb?style=flat-square" />
    <img alt="Flutter" src="https://img.shields.io/badge/Flutter-3.50.2-02569B?style=flat-square&logo=flutter&logoColor=white" />
  </p>
  <p>
    <a href="https://github.com/zhengyuancode/CozyTV/releases/latest"><b>下载最新版</b></a> ·
    <a href="USER_GUIDE.md"><b>安装使用手册</b></a> ·
    <a href="#平台安装">平台安装</a> ·
    <a href="#常见问题">常见问题</a>
  </p>
</div>

CozyTV 是独立研发、基于 Flutter 构建的跨平台视频播放器。macOS、iPhone / iPad 和 Windows 共用同一套客户端，内容发现、全源搜索、播放、弹幕和双人观看都在本机完成。

当前源码版本：**v0.1.11（Build 67）**。使用「一起看」时，建议双方安装相同构建版本。

## 功能亮点

| 能力 | 你能做什么 |
| --- | --- |
| 首页推荐 | 默认查看电影、电视剧、综艺、日漫和纪录片的近期热门，也可切换到综合推荐或手动刷新。 |
| 全源搜索 | 一次搜索普通源与网盘源，分别查看结果，支持多条线路和相近片名提示。 |
| 流畅播放 | 切换线路、剧集与清晰度，调整倍速、亮度和音量；点击视频区域即可暂停或继续。 |
| 同步弹幕 | 自动匹配多个弹幕平台，支持自定义搜索、弹幕合并、时间校准、字号、密度、透明度与显示区域调整。 |
| 观看历史 | 记住上次的片源、线路、剧集、播放位置和弹幕状态，支持单条删除或一键清空。 |
| 双人一起看 | 通过一次性邀请连接好友，同步播放进度、暂停、倍速、换集和弹幕设置，并提供临时聊天。 |
| 网盘播放 | 支持内置网盘目录、按需登录、原文件直链与临时转存播放，并在后台清理本机创建的临时副本。 |
| 应用内更新 | 启动后自动检查 GitHub Releases 新版本，可稍后处理、忽略此版本或前往发布页；Windows 版还提供应用内卸载。 |

## 下载与平台支持

| 平台 | 安装包 | 安装方式 |
| --- | --- | --- |
| macOS | [`CozyTV.dmg`](https://github.com/zhengyuancode/CozyTV/releases/latest) | 打开镜像，将应用拖入「应用程序」。本机签名，未经 Apple 公证。 |
| Windows x64 | [`CozyTV-Windows-x64.zip`](https://github.com/zhengyuancode/CozyTV/releases/latest) | 完整解压到新目录后运行 `CozyTV.exe`，保留依赖文件和 `uninstall-cozytv.ps1`。 |
| iPhone / iPad | [`CozyTV.ipa`](https://github.com/zhengyuancode/CozyTV/releases/latest) | 未签名真机包。首次用 Mac 的 iloader 配置 SideStore，之后在手机用 SideStore 签名安装与续签，或通过 Xcode 从源码签名运行。 |

Release 页面为每个安装包提供同名的 `.sha256` 校验文件。完整步骤、常见问题和功能介绍见 **[CozyTV 安装使用手册](USER_GUIDE.md)**。

## 平台安装

### macOS

1. 从 [Releases](https://github.com/zhengyuancode/CozyTV/releases/latest) 下载 `CozyTV.dmg`（可选下载 `.sha256` 校验文件）。
2. 退出正在运行的旧版，打开镜像，将 `CozyTV` 拖入「应用程序」；已有旧版时选择替换。
3. 首次启动若提示「无法验证开发者」，前往「系统设置 → 隐私与安全性 → 仍要打开」，或执行：

   ```sh
   xattr -dr com.apple.quarantine /Applications/CozyTV.app
   ```

4. 覆盖更新会保留本机设置和观看历史。确认新版本能正常启动后，可删除旧版安装包。
5. 也可以直接从源码使用 Xcode 运行或正式安装，详细步骤见[手册的 macOS 章节](USER_GUIDE.md#macos)。

### Windows x64

1. 从 [Releases](https://github.com/zhengyuancode/CozyTV/releases/latest) 下载 `CozyTV-Windows-x64.zip`。
2. **完整解压**到新目录，不要直接在压缩包里双击运行。保留同目录的 DLL、`data` 子目录和 `uninstall-cozytv.ps1`，然后运行 `CozyTV.exe`。
3. 如果出现 SmartScreen 提示，选择「更多信息 → 仍要运行」。
4. 更新时退出旧版并解压到新目录；本机设置、历史与令牌保存在 `%APPDATA%\app.cozytv`，不会因为替换程序目录而丢失。
5. 卸载请使用应用内「更多 → 卸载 CozyTV…」。该操作会删除程序目录和本机数据，无法撤销。

### iPhone / iPad

`CozyTV.ipa` 是未签名真机包，直接点击无法安装。推荐方案是 **Mac 上的 iloader + iPhone 上的 WireGuard 和 SideStore**：首次配置需要电脑，日常安装 IPA 和续签可以在手机上完成。

1. 从 [Releases](https://github.com/zhengyuancode/CozyTV/releases/latest) 下载 `CozyTV.ipa`，保存到 iPhone 的「文件」。
2. 如果这台 iPhone 上的 SideStore 已经完成首次配置（能在 My Apps 给 SideStore 自己刷新一次），直接跳到第 6 步。
3. **安装 SideStore 本身**：用数据线把 iPhone 连到 Mac，解锁并点「信任此电脑」；在 Mac 的 iloader 里选中这台设备，点击 **Install SideStore (Stable)** 并等待手机桌面出现 SideStore。随后在手机上按提示信任开发者并开启「开发者模式」。
4. **写入配对文件**：在 iloader 进入 **Manage Pairing File**，点 SideStore 旁的 **Place**；若旧版 SideStore 要求手动选择文件，则在 iloader 导出 `pairingFile.plist`，用 AirDrop 发到手机「文件」后在 SideStore 提示中选取。
5. **配置隧道并登录**：在 iPhone 打开 WireGuard，点「＋ → 从文件或压缩包创建隧道」，选择 SideStore 官方的 `SideStore.conf`（[下载地址](https://github.com/SideStore/SideStore/releases/download/0.3.1/SideStore.conf)），允许添加 VPN 配置并开启 SideStore 隧道。连接 Wi‑Fi，SideStore 使用与 iloader 相同的 Apple 账号登录，并在 **My Apps** 里先验证能给 SideStore 自己成功刷新一次。
6. 保持 Wi‑Fi 和隧道开启。在 SideStore 的 **My Apps** 点「＋」，选择 `CozyTV.ipa`，等待签名和安装完成；首次安装后确认能打开并查看剩余签名天数。
7. 升级 CozyTV 时另行下载新版 IPA，沿用原账号和应用标识覆盖安装以保留数据。**Refresh All** 只延长已安装应用的签名有效期，不会升级版本；免费账号通常需在 7 天到期前刷新，SideStore 自己也要一起续签。
8. `pairingFile.plist` 是每台设备的配对凭据，`SideStore.conf` 是 WireGuard 隧道配置，两者不能互相替代。换设备或配对失效时用 iloader 的 **Delete Stored Pairing** 清除旧配对并重新 **Place**；平时更新 CozyTV 无需重复配对。详见[手册的 iPhone / iPad 章节](USER_GUIDE.md#iphone--ipad)。
9. 如果你已配置 Xcode 和个人开发者签名，也可以打开 `apps/cozytv/ios/Runner.xcworkspace` 直接构建到自己的设备。

> `pairingFile.plist`、密码、验证码和签名私钥都留在本机。SideStore 使用与 iloader 相同的 Apple 账号登录。

## 快速上手

1. 打开「源管理」，点击「发现并导入可用源」；也可以在高级设置中添加可信的配置地址。部分规则会在本机执行脚本，请只启用可信来源。
2. 回到首页浏览近期热门，或在搜索框输入片名，分别查看「普通源」和「网盘源」结果。
3. 进入详情选择线路与剧集；播放页可切换清晰度、打开「弹幕设置」或点击视频区域暂停 / 继续。
4. 点击首页「观看历史」恢复上次进度；普通源支持「一起看」，网盘线路仅限单人播放。
5. 启动时如发现新版本，可选择「稍后」「忽略此版本」或「查看发布页」；忽略记录仅保存在本机。

更多内容源、弹幕、网盘账号、观看历史和联机玩法见 **[安装使用手册](USER_GUIDE.md)**。

## 常见问题

<details>
<summary><b>首页或搜索没有结果？</b></summary>

先进入「源管理 → 发现并导入可用源」，或添加可信的配置地址。片源和接口可能随时变化，可在源管理中使用「检测并清理」移除确定失效的源。
</details>

<details>
<summary><b>macOS 提示应用无法打开？</b></summary>

应用使用本机签名且未经 Apple 公证。请先在「系统设置 → 隐私与安全性」中允许打开，或使用手册中的终端命令移除隔离属性。
</details>

<details>
<summary><b>Windows 启动提示缺少 DLL 或脚本？</b></summary>

通常是只解压了单个 `CozyTV.exe`。请重新将整个 ZIP 完整解压，并保留 `data` 子目录、DLL、`CozyTV.exe` 和 `uninstall-cozytv.ps1`。
</details>

<details>
<summary><b>iPhone 安装 CozyTV 失败？</b></summary>

先确认 WireGuard 隧道已开启、`SideStore.conf` 已正确导入、配对文件 `pairingFile.plist` 有效且 SideStore 与 iloader 使用同一 Apple 账号，并确认 SideStore 版本兼容 WireGuard。已有旧版时不要先卸载，优先用原签名账号和应用标识覆盖更新。
</details>

<details>
<summary><b>「一起看」连不上或不同步？</b></summary>

双方尽量使用相同构建版本，房主使用普通源创建房间，好友加入前核对六位数字安全码。自动连接依赖公共中继，网络受限时可能失败，可用同一 Wi‑Fi 下的手动邀请。
</details>

<details>
<summary><b>网盘临时副本占空间？</b></summary>

勾选「自动转存当前视频并播放」后，应用只转存当前选中的一集到个人网盘的 `CozyTV/临时播放`，并在启动、定时维护和释放播放资源后尝试清理。也可在「源管理 → 网盘账号」中手动清理本机创建的临时副本。
</details>

## 数据与隐私

- 内容源、观看历史、搜索历史和设置保存在本机；观看历史默认保留最近 100 条。
- 网盘账号令牌使用系统安全存储保存，不在设备之间同步；网盘视频仅在各自设备单人播放。
- 应用无自建服务端。双人房间同步播放状态和聊天消息，不转发视频文件、视频地址或网盘凭据；连接可能经过公共中继，请只向可信好友发送邀请。
- 应用启动时仅读取 GitHub Releases 公开源检查版本，离线、限流或解析失败时保持静默。

## 免责声明

CozyTV 用于个人观影和播放器技术研究。本仓库提供播放器源码和构建工具，不托管或分发影视正片。

- **内容来源**　客户端内置部分公开配置仓库地址，也支持用户自行添加配置。影片、海报、简介和弹幕由第三方服务提供，相关权利归各自权利人。搜索结果和可用性检测只反映技术上的可访问性，不代表已获版权授权。
- **使用范围**　请仅访问、播放和转存你有权使用的内容，遵守所在地法律法规和相关平台的服务条款。请勿利用本项目未经授权传播、销售影视资源或提供收费点播服务。
- **第三方服务**　配置、接口和播放权限可能随时变化，项目无法保证内容准确、持续可用或达到特定画质。部分规则会在设备上执行脚本，请只启用可信来源。开启网盘临时转存后，副本会占用个人网盘空间，异常退出或网络中断后可能需要手动清理。
- **一起看**　双方各自从有权访问的片源加载视频。房间同步播放状态并传递聊天消息，不转发视频文件或网盘凭据。连接可能经过公共中继，请只向可信好友发送邀请，并在加入前核对安全码。
- **权利反馈**　如认为仓库中的代码、配置引用或文档侵犯了你的权益，请通过 [GitHub Issues](https://github.com/zhengyuancode/CozyTV/issues) 提供相关文件路径、具体位置和权利说明，以便维护者核查处理。请勿在公开反馈中附上身份证件、账号密码、Cookie 或私人分享链接。

## 本地开发与项目文档

源码构建、测试和打包说明见 [开发与打包手册](BUILDING.md)。快速开始：

```sh
git clone https://github.com/zhengyuancode/CozyTV.git
cd CozyTV/apps/cozytv
bash tool/bootstrap.sh
flutter analyze --no-pub
flutter test --no-pub
```

- [CozyTV 安装使用手册](USER_GUIDE.md) — 面向用户的安装、使用、更新和故障排查指南。
- [开发与打包手册](BUILDING.md) — 平台工具链、测试、DMG / IPA / Windows ZIP 制作与发布流程。
- [客户端详细说明](apps/cozytv/README.md) — 内容源兼容性、网盘、弹幕、联机设置及功能验收记录。
- [代码结构](PROJECT_STRUCTURE.md) — 核心模块、平台工程和测试入口。
- [待办与验收](TODO.md) · [跨平台计划](CROSS_PLATFORM_PLAN.md)