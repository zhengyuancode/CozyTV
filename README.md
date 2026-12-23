# CozyTV

CozyTV 是一款基于 Flutter 的跨平台视频播放器。macOS、iOS 和 Windows 共用 [同一套客户端](apps/cozytv/)，从内容源发现、搜索到播放都在客户端完成。

[下载已发布版本](https://github.com/zhengyuancode/CozyTV/releases) · [客户端说明](apps/cozytv/README.md) · [免责声明](#免责声明)

## 免责声明

CozyTV 用于个人观影和播放器技术研究。本仓库提供播放器源码和构建工具，不托管或分发影视正片。

- **内容来源**　客户端内置部分公开配置仓库地址，也支持用户自行添加配置。影片、海报、简介和弹幕由第三方服务提供，相关权利归各自权利人。搜索结果和可用性检测只反映技术上的可访问性，不代表已获版权授权。
- **使用范围**　请仅访问、播放和转存你有权使用的内容，遵守所在地法律法规和相关平台的服务条款。请勿利用本项目未经授权传播、销售影视资源或提供收费点播服务。
- **第三方服务**　配置、接口和播放权限可能随时变化，项目无法保证内容准确、持续可用或达到特定画质。部分规则会在设备上执行脚本，请只启用可信来源。开启网盘临时转存后，副本会占用个人网盘空间，异常退出或网络中断后可能需要手动清理。
- **权利反馈**　如认为仓库中的代码、配置引用或文档侵犯了你的权益，请通过 [GitHub Issues](https://github.com/zhengyuancode/CozyTV/issues) 提供相关文件路径、具体位置和权利说明，以便维护者核查处理。请勿在公开反馈中附上身份证件、账号密码、Cookie 或私人分享链接。

## 开始使用

1. 打开「源管理」，点击「发现并导入可用源」。也可以在「仓库配置」中添加可信的配置地址。部分规则会在本机执行脚本。
2. 在首页搜索片名，分别查看普通源和网盘源。进入详情后可切换线路、选择剧集。使用网盘时按需登录。
3. 在播放器中调整弹幕、选择可用画质。具体功能以所安装的版本为准。

## 本地开发

使用 Flutter 3.50.2 和 Python 3。在仓库根目录执行以下命令。

```sh
cd apps/cozytv
bash tool/bootstrap.sh
flutter analyze
flutter test
```

| 平台 | 启动方式 |
| --- | --- |
| macOS | 安装 Xcode 和 CocoaPods，执行 `flutter run -d macos` |
| iPhone / iPad | 在 Mac 上打开 `ios/Runner.xcworkspace`，按照 [iOS 签名与安装说明](apps/cozytv/README.md#安装到自己的-iphone) 选择设备并运行 |
| Windows | 在 Windows 上安装 Visual Studio 的 C++ 桌面开发工具，使用 Git Bash 初始化后执行 `flutter run -d windows` |

## 项目文档

- [客户端说明](apps/cozytv/README.md) 介绍内容源兼容性、网盘账号、弹幕和联机设置。
- [代码结构](PROJECT_STRUCTURE.md) 列出核心模块、平台工程和测试入口。
- [跨平台计划](CROSS_PLATFORM_PLAN.md) 记录后续适配和验收重点。
