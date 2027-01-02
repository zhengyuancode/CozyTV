# CozyTV 电视检测

独立的 Android 5.1（API 22）及以上设备诊断工具，包名为 `app.cozytv.tvcheck`。仅使用系统 Java API 和系统播放器。用 JDK 17、Android SDK Platform 22、Build Tools 36.0.0、FFmpeg（libx264）和 zip 构建。脚本使用现有 Android 调试密钥。

在 `apps/cozytv` 设置好 `ANDROID_HOME` 后执行 `bash tool/legacy_tv/build.sh`，产物为 `build/legacy-tv/CozyTV-TV-Check.apk` 及同名 SHA-256 文件。

- 按确定播放内置 12 秒 H.264 Baseline 样片，短音由系统单独生成。观察是否有动态图、短音，能否暂停、恢复及结束。
- 按右键选择联网测试，再按确定。测试会请求百度首页，仅反馈 HTTPS 连接及 HTTP 状态，不上传设备信息。
- 拍下设备信息、测试结果及错误码，记录声音和遥控器的实际表现。解码器列表来自系统声明，H.265 和 AAC 仅枚举。返回键退出。

## CozyTV · Android 5.1 ARM64

这是主应用的 Android API 22 构建目标。桌面名称、图标和版本跟随 CozyTV。保留首次测试安装时的应用标识 `app.cozytv.legacy` 和本地调试签名，便于直接覆盖更新。独立检测工具和较新系统的 Android APK 使用不同标识。

首页按确定输入搜索词，或选择海报搜索。「源管理」可发现、导入和检测内容源。播放时按方向键唤出控制栏，左右选择按钮，确定执行，上下移到页面其他区域。全屏时按返回先隐藏控件，再按返回回到小窗。隐藏控件后左右短按跳转 10 秒，长按连续选择目标时间，按确定显示按钮。内置仓库的 GitHub 原始文件和 API 无法连接时自动尝试 jsDelivr，自定义仓库只访问 GitHub。

### 构建

在 `apps/cozytv` 使用主项目的 Flutter 执行一次 `flutter pub get`，提供锁定的 iroh_quic 与 flutter_rust_bridge 源码位置。随后将 Flutter 3.32.8 加入当前终端 PATH 首位，设置 ANDROID_HOME 和 JDK 17。另需 Python 3、Rust 与 aarch64-linux-android 目标、Android SDK Platform 34 至 36、Build Tools 34.0.0 和 36.0.0、CMake 3.22.1、NDK 28.2.13676358。

执行 `bash tool/legacy_tv/client/build.sh` 构建、测试、验证签名与平台，产物为 `build/legacy-tv/CozyTV-Android-5.1-arm64.apk` 和对应的 SHA-256。Mac 开发机安装 CMake 后可运行 `bash tool/legacy_tv/client/test_scripts.sh` 验证 QuickJS。

### 平台差异

构建时在 build 目录生成独立 Flutter 工程。适配器同步主程序入口、业务代码、界面、遥控器控件、Android 网盘和联机实现。旧 Flutter 使用自带 Material 库，QuickJS 通过动态库绑定，联机原生库使用 API 22 重新链接。视频通过 LibVLC 3.6.5 输出到 Android 原生视图，主程序负责播放菜单、进度、弹幕和房间状态。媒体请求转发 User-Agent 和 Referer。部分网盘登录要求系统 WebView 支持多配置文件，旧电视可能不具备该能力。

`initial_catalog.json` 来自内置公开仓库中经 CozyCloudCatalog.update 抽检的十个 HTTPS JSON 接口，保留来源信息，不包含用户配置和凭证。接口状态会变化，媒体抽样不保证所有影片都能播放。已保存的设置和停用记录在加载默认目录之后恢复。

`offline_sites.json` 用于「源管理 → 发现并导入可用源」。内置仓库读取失败时，按原仓库地址补入对应的普通源候选。清单仅保存去重后的 HTTPS 接口、名称和类型，不包含脚本、请求头和令牌。导入前仍会执行内容过滤、停用检查和网络抽检。离线候选不计入在线仓库读取成功数。源检测期间可选择先导入已通过的源。
