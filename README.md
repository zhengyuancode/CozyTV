<div align="center">
  <img src="apps/cozytv/assets/cozytv-icon.svg" width="128" alt="CozyTV icon" />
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
    <a href="#选择你的平台">选择平台</a> ·
    <a href="#常见问题">常见问题</a>
  </p>
</div>

CozyTV 是独立研发、基于 Flutter 构建的跨平台视频播放器。macOS、iPhone / iPad 和 Windows 共用同一套客户端，内容发现、全源搜索、播放、弹幕和双人观看都在本机完成。

当前版本：**v0.1.12（Build 68）**。使用「一起看」时，双方必须安装相同的构建版本。

## 选择你的平台

不同平台的安装方式不同。请先选择你的设备，然后只查看对应的安装指南；详细步骤、更新和排障都在 [CozyTV 安装使用手册](USER_GUIDE.md) 中。

| 平台 | 安装包 | 安装方式 | 查看指南 |
| --- | --- | --- | --- |
| **macOS** | [`CozyTV.dmg`](https://github.com/zhengyuancode/CozyTV/releases/latest) | 打开镜像，将应用拖入「应用程序」。本机签名，未经 Apple 公证。 | [macOS 安装指南](USER_GUIDE.md#macos) |
| **Windows x64** | [`CozyTV-Windows-x64.zip`](https://github.com/zhengyuancode/CozyTV/releases/latest) | 完整解压到新目录后运行 `CozyTV.exe`，保留全部依赖文件；新版支持应用内一键更新。 | [Windows x64 安装指南](USER_GUIDE.md#windows-x64) |
| **iPhone / iPad** | [`CozyTV.ipa`](https://github.com/zhengyuancode/CozyTV/releases/latest) | 未签名真机包，由 SideInstaller 使用 Apple ID 在本机签名安装。 | [iPhone / iPad 安装指南](USER_GUIDE.md#iphone--ipad) |

> **iPhone / iPad 首次安装**需要配置 SideInstaller 和配对文件；只有纯远程配对文件（iOS 26.4–26.x）或 iOS 27 自配对才需要 WireGuard Loopback，iloader 导出的含 lockdown 记录的配对文件可直连、无需 VPN。已经配置好的用户可以直接按指南安装、覆盖更新或续签。

### 更新已有版本

- **macOS**：在 Releases 下载新版 `CozyTV.dmg`，退出 CozyTV 后打开镜像，把 `CozyTV` 拖到「应用程序」并选择替换旧版。设置、观看历史和登录状态会保留。
- **Windows x64**：在应用启动后的更新提示中点击「立即更新」即可下载、校验并自动重启完成替换。从旧版首次升级或应用内更新失败时，下载 `CozyTV-Windows-x64.zip` 完整解压到新目录后运行 `CozyTV.exe`，保留同目录的 DLL、`data` 子目录、`uninstall.exe` 和 `updater.exe`；不要只复制 `CozyTV.exe`。
- **iPhone / iPad**：下载新版 `CozyTV.ipa`，打开 SideInstaller →「安装」页 → 选择「自定义 .ipa」→「导入 .ipa」选中新版，沿用原 Apple ID、签名团队和默认应用标识点「按原样安装」。不要先卸载旧版，覆盖安装会保留本机设置、观看历史和登录状态；续签只延长签名有效期，不会升级版本。

详细更新步骤见[自动检查更新](USER_GUIDE.md#自动检查更新)，各平台安装指南见上表。

Release 页面为每个安装包提供同名的 `.sha256` 校验文件。需要校验时，可在下载目录执行：

```sh
# macOS
shasum -a 256 CozyTV.dmg

# Windows PowerShell
Get-FileHash -Algorithm SHA256 .\CozyTV-Windows-x64.zip
```

## 快速开始

1. 在 [Releases](https://github.com/zhengyuancode/CozyTV/releases/latest) 下载与你设备对应的安装包。
2. 按上方「选择你的平台」进入对应指南，完成安装或签名。
3. 打开 CozyTV，进入「源管理 → 发现并导入可用源」，然后回到首页或搜索片名开始播放。

更多内容源、弹幕、网盘账号、观看历史和联机玩法见 **[安装使用手册](USER_GUIDE.md)**。

## 功能亮点

| 能力 | 你能做什么 |
| --- | --- |
| 首页推荐 | 默认查看电影、电视剧、综艺、日漫和纪录片的近期热门，也可切换到综合推荐或手动刷新。 |
| 全源搜索 | 一次搜索普通源与网盘源，分别查看结果，支持多条线路和相近片名提示。 |
| 流畅播放 | 切换线路、剧集与清晰度，调整倍速、亮度和音量；点击视频区域即可暂停或继续。 |
| 同步弹幕 | 自动匹配多个弹幕平台，支持自定义搜索、弹幕合并、时间校准、字号、密度、透明度与显示区域调整。 |
| 观看历史 | 记住上次的片源、线路、剧集、播放位置和弹幕状态，支持单条删除或一键清空。 |
| 双人一起看 | 通过一次性邀请连接好友，先在首页建房再按双方共有的普通片源搜索选片，同步播放进度、暂停、倍速、换集和弹幕设置，并提供临时聊天。 |
| 网盘播放 | 支持内置网盘目录、按需登录、原文件直链与临时转存播放，并在后台清理本机创建的临时副本。 |
| 应用内更新 | 启动后自动检查 GitHub Releases 新版本，可稍后处理、忽略此版本或前往发布页；Windows 版可直接在应用内下载、校验并自动重启完成更新，还提供应用内卸载。 |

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
<summary><b>Windows 启动提示缺少 DLL 或 data？</b></summary>

通常是只解压了单个 `CozyTV.exe`。请重新将整个 ZIP 完整解压，并保留全部文件：`data` 子目录、DLL、`CozyTV.exe`、`uninstall.exe` 和 `updater.exe`。
</details>

<details>
<summary><b>iPhone 安装 CozyTV 失败？</b></summary>

请按[手机安装排障步骤](USER_GUIDE.md#iphone--ipad)核对 Wi‑Fi、配对文件、Apple ID 登录和签名状态；只有纯远程配对文件或 iOS 27 自配对才需要 Loopback。iOS 26.4 以上需要远程配对记录；已有旧版时优先用原账号覆盖更新，不要先卸载。
</details>

<details>
<summary><b>「一起看」连不上或不同步？</b></summary>

双方必须使用完全相同的构建版本（配对时会核对版本，不一致会提示并拒绝加入），房主在首页「一起看」建房，好友加入前核对六位数字安全码。连接后双方只按共有的普通片源搜索、选片和匹配；房主返回首页不会解散房间。自动连接依赖公共中继，网络受限时可能失败，可用同一 Wi‑Fi 下的手动邀请。
</details>

<details>
<summary><b>网盘临时副本占空间？</b></summary>

勾选「自动转存当前视频并播放」后，应用只转存当前选中的一集到个人网盘的 `CozyTV/临时播放`，并在启动、定时维护和释放播放资源后尝试清理。也可在「源管理 → 网盘账号」中手动清理本机创建的临时副本。
</details>

## 数据与隐私

- 内容源、观看历史、搜索历史和设置保存在本机；观看历史默认保留最近 100 条。
- 网盘账号令牌使用系统安全存储保存，不在设备之间同步；网盘视频仅在各自设备单人播放。
- 应用无自建服务端。双人房间同步播放状态和聊天消息，只交换片源摘要用于匹配，不转发视频文件、视频地址、片源名称或网盘凭据；连接可能经过公共中继，请只向可信好友发送邀请。
- 应用启动时仅读取 GitHub Releases 公开源检查版本，离线、限流或解析失败时保持静默。

## 免责声明

CozyTV 用于个人观影和播放器技术研究。本仓库提供播放器源码和构建工具，不托管或分发影视正片。

- **内容来源**　客户端内置部分公开配置仓库地址，也支持用户自行添加配置。影片、海报、简介和弹幕由第三方服务提供，相关权利归各自权利人。搜索结果和可用性检测只反映技术上的可访问性，不代表已获版权授权。
- **使用范围**　请仅访问、播放和转存你有权使用的内容，遵守所在地法律法规和相关平台的服务条款。请勿利用本项目未经授权传播、销售影视资源或提供收费点播服务。
- **第三方服务**　配置、接口和播放权限可能随时变化，项目无法保证内容准确、持续可用或达到特定画质。部分规则会在设备上执行脚本，请只启用可信来源。开启网盘临时转存后，副本会占用个人网盘空间，异常退出或网络中断后可能需要手动清理。
- **一起看**　双方各自从有权访问的片源加载视频。房间同步播放状态、聊天消息和用于匹配片源的摘要，不转发视频文件、片源名称或网盘凭据。连接可能经过公共中继，请只向可信好友发送邀请，并在加入前核对安全码。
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