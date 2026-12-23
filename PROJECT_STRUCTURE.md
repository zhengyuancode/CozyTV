# CozyTV 项目结构

应用工程位于 [apps/cozytv](apps/cozytv/)。启动入口是 [lib/main.dart](apps/cozytv/lib/main.dart)，Flutter 依赖、资源和本地插件在 [pubspec.yaml](apps/cozytv/pubspec.yaml) 中声明。

## 共享代码

以下路径均相对于 `apps/cozytv/`。

| 功能 | 主要文件 |
| --- | --- |
| 首页与搜索 | `lib/ui/home.dart`、`lib/engine/global_search.dart` |
| 源管理 | `lib/ui/source_manager.dart`、`lib/engine/source_discovery.dart`、`lib/engine/source_checker.dart`、`lib/engine/catalog_maintenance.dart` |
| 内容接口与规则 | `lib/engine/cozy_engine.dart`、`lib/engine/models.dart`、`lib/engine/web_rules.dart`、`lib/engine/drpy_runtime.dart` |
| 详情与播放 | `lib/ui/watch.dart`、`lib/ui/cozy_player.dart`、`lib/ui/playback_levels.dart`、`lib/ui/seek_bar.dart` |
| 网盘目录与转存 | `lib/engine/cloud_catalog.dart`、`lib/engine/cloud_transfer.dart`、`lib/ui/transfer_settings.dart` |
| 弹幕搜索与时间轴 | `lib/engine/platform_danmaku.dart`、`lib/engine/danmaku.dart`、`lib/ui/danmaku.dart` |

## 平台与依赖

- `macos/`、`ios/`、`windows/` 分别包含各平台的应用入口和打包配置。
- `packages/cozy_js_runtime/` 提供本地脚本运行环境。`tool/script_host/` 用于生成 HTML 解析器。
- `third_party/` 和 `assets/licenses/` 保留第三方组件及授权说明。更新依赖时同步核对许可证。

## 构建与验证

[初始化脚本](apps/cozytv/tool/bootstrap.sh) 准备开发依赖。[双平台发布流程](.github/workflows/cozytv-ios.yml) 在手动触发或推送版本标签后检查代码、运行测试、构建 iOS 和 macOS 安装包。仅推送版本标签时发布 Release。iOS 签名步骤见 [客户端说明](apps/cozytv/README.md#安装到自己的-iphone)。

[测试目录](apps/cozytv/test/) 包含内容接口、仓库配置、网盘、播放和弹幕测试。在应用工程目录运行 `flutter test`。
