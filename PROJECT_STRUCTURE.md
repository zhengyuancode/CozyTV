# CozyTV 项目结构

应用工程位于 [apps/cozytv](apps/cozytv/)。启动入口是 [lib/main.dart](apps/cozytv/lib/main.dart)，Flutter 依赖、资源和本地插件在 [pubspec.yaml](apps/cozytv/pubspec.yaml) 中声明。

## 共享代码

以下路径均相对于 `apps/cozytv/`。

| 功能 | 主要文件 |
| --- | --- |
| 首页与搜索 | `lib/ui/home.dart`、`lib/ui/search_suggestions.dart`、`lib/engine/global_search.dart` |
| 源管理 | `lib/ui/source_manager.dart`、`lib/engine/source_discovery.dart`、`lib/engine/source_checker.dart`、`lib/engine/catalog_maintenance.dart` |
| 内容接口与规则 | `lib/engine/cozy_engine.dart`、`lib/engine/models.dart`、`lib/engine/web_rules.dart`、`lib/engine/drpy_runtime.dart` |
| 详情与播放 | `lib/ui/watch.dart`、`lib/ui/cozy_player.dart`、`lib/ui/playback_cache.dart`、`lib/ui/seek_bar.dart` |
| 网盘目录与转存 | `lib/engine/cloud_catalog.dart`、`lib/engine/drive_session.dart`、`lib/engine/drive_transfer.dart`、`lib/engine/quark_temporary.dart` |
| 弹幕搜索与时间轴 | `lib/engine/episode_match.dart`、`lib/engine/danmaku_platforms.dart`、`lib/engine/danmaku_sync.dart`、`lib/ui/danmaku_overlay.dart` |
| 双人一起看 | `lib/engine/watch_room.dart`、`lib/engine/room_auto.dart`、`lib/engine/room_link.dart`、`lib/ui/room_playback.dart`、`lib/ui/room_chat.dart` |

## 平台与依赖

- `macos/`、`ios/`、`windows/`、`android/` 分别包含各平台的应用入口和打包配置。Apple 平台共用 `apple/DriveAccess.swift`。
- `packages/cozy_js_runtime/` 提供本地脚本运行环境。`tool/script_host/` 用于生成 HTML 解析器。
- `third_party/` 和 `assets/licenses/` 保留第三方组件及授权说明。更新依赖时同步核对许可证。

## 构建与验证

[客户端构建流程](.github/workflows/cozytv-client.yml) 通过 [初始化脚本](apps/cozytv/tool/bootstrap.sh) 准备依赖，执行静态检查和测试，再分别构建 macOS 与 Windows 应用。Android 任务运行 [ARM64 打包脚本](apps/cozytv/tool/build_android.sh) 校验 APK 架构、原生库、对齐和签名。iOS 签名步骤见 [客户端说明](apps/cozytv/README.md#安装到自己的-iphone)。

[测试目录](apps/cozytv/test/) 包括源解析、网盘、播放、弹幕和双人房间测试。单独验证联机功能时，在应用工程目录运行 `flutter test test/watch_room_test.dart test/room_auto_test.dart`。默认测试不连接公共中继。
