# CozyTV 开发与打包

GitHub 的 `main` 是开发基线。已发布版本的标签对应安装包所用的提交。版本号和构建号来自 `apps/cozytv/pubspec.yaml`。

## 新电脑准备

- 安装 Git、CMake 和 Flutter 3.50.2，将可执行文件加入 PATH。
- Apple 平台需要完整 Xcode、命令行工具和 CocoaPods。打开 Xcode 完成首次初始化，确认命令行工具指向该版本。iOS 真机开发需要在 Xcode 中设置自己的签名 Team。
- Windows x64 需要 Visual Studio 的「使用 C++ 的桌面开发」工作负载、Windows SDK，以及用于运行初始化脚本的 Git Bash。
- 首次还原依赖和原生库需要网络。用 `flutter doctor -v` 检查所需平台的环境。

```sh
git clone https://github.com/zhengyuancode/CozyTV.git
cd CozyTV/apps/cozytv
bash tool/bootstrap.sh
flutter analyze --no-pub
flutter test --no-pub
```

原生平台工程、内置 JS 运行时和已生成的 HTML 解析器都随源码提供。只有修改解析器时才需在 `tool/script_host` 下执行 `npm ci` 和 `npm run build`。

## Android 手机、平板和电视（预览）

在 macOS 或 Linux 上使用 JDK 17、Android SDK 35 和 36、Build Tools 36.0.0、NDK 28.2.13676358、CMake 3.22.1 和 Rust 1.96.0。先设置 `ANDROID_HOME`，按上文完成 Flutter 依赖还原。确认 SDK 许可后，在 `apps/cozytv` 执行：

```sh
sdkmanager "platforms;android-35" "platforms;android-36" "build-tools;36.0.0" "ndk;28.2.13676358" "cmake;3.22.1"
rustup toolchain install 1.96.0 --profile minimal --target aarch64-linux-android
export RUSTUP_TOOLCHAIN=1.96.0
bash tool/build_android.sh
```

脚本检查播放器、QuickJS 和「一起看」原生库、APK 签名与 SHA-256。产物在 `build/app/outputs/flutter-apk/app-release.apk`，适用于 Android 7.0 起的 ARM64 设备。应用标识为 `app.cozytv.cozytv`。预览包用本机构建环境的调试密钥签名，CI 的临时密钥可能每次不同。正式分发前需配置并妥善保存固定签名密钥。覆盖安装必须使用相同签名。

Gradle 从锁定的 `iroh_quic` 包编译 Rust 代码。升级时同步核对 `Cargo.lock` 中的 `rustls-platform-verifier-android` 版本、Gradle 的 AAR 版本和 JNI 初始化方法。模拟器构建需按 CPU 添加对应 Rust target，例如 `rustup target add x86_64-linux-android`，再执行 `flutter run`。

在本机 Android 15 和 16 手机模拟器上，若播放器日志出现 `Could not create EGL context for GLES 2.x`，可在专用测试模拟器的开发者选项中为 CozyTV 选择 ANGLE 后重启应用。这里的设置只针对模拟器。使用 ADB 时，用 `adb -s <模拟器序列号>` 指定目标，避免改动真机或其他模拟器。

本机 Android TV 36 模拟器能验证电视启动器和焦点导航，但默认驱动无法创建播放器的 EGL 上下文，强制 ANGLE 后会在系统图形库中崩溃。可在能正常播放的 Android 手机模拟器上横屏，使用以下命令冷启动同一 APK 的电视入口，复测按键。该测试仍需用实体电视补充验证。

```bash
adb -s "$ANDROID_SERIAL" shell am start -S -n app.cozytv.cozytv/.MainActivity -a android.intent.action.MAIN -c android.intent.category.LEANBACK_LAUNCHER
```

真机验收应覆盖首次启动、源导入和 JS 搜索、直播与点播、换集和拖动、全屏旋转与返回、弹幕、各网盘登录和退出、历史恢复、代理切换，以及与同 Build 设备互发邀请和同步播放。UC 和百度登录依赖支持独立配置的系统 WebView。仅在无重要数据的测试设备上验证清除本机数据。

## macOS

在 `apps/cozytv` 下运行 `flutter run -d macos` 调试。构建和封装时使用如下命令。

```sh
flutter build macos --release
app=build/macos/Build/Products/Release/CozyTV.app
codesign --verify --deep --strict "$app"

stage=$(mktemp -d)
ditto "$app" "$stage/CozyTV.app"
ln -s /Applications "$stage/Applications"
mkdir -p build/macos/dmg
hdiutil create -volname CozyTV -srcfolder "$stage" -format UDZO -ov build/macos/dmg/CozyTV.dmg
hdiutil verify build/macos/dmg/CozyTV.dmg
(cd build/macos/dmg && shasum -a 256 CozyTV.dmg > CozyTV.dmg.sha256)
```

面向其他 Mac 分发时，可按 Apple 流程配置 Developer ID 签名和公证。项目的本机签名脚本属于可选配置，普通开发构建和 CI 由各自环境处理签名。[Flutter macOS 分发说明](https://docs.flutter.dev/deployment/macos)

### 开发版日志

Debug 或 profile 构建（`flutter run`、Xcode ⌘R）会把房间连接、握手、播放准备、广告跳过和播放器报错写到一个日志文件里；`--release` 构建因为 `kReleaseMode` 为常量，完全不写日志。日志文件在系统临时目录的 `cozytv-dev.log`，「一起看」面板底部会显示路径并提供「复制最近日志」，排查问题时直接复制粘贴即可。

## iPhone 和 iPad

在 Mac 上执行以下命令，将设备版 Runner.app 放进 IPA 要求的 `Payload` 目录。

```sh
flutter build ios --release --no-codesign
app="$(pwd)/build/ios/iphoneos/Runner.app"
mkdir -p build/ios/ipa
out="$(pwd)/build/ios/ipa"
stage=$(mktemp -d)
mkdir "$stage/Payload"
ditto "$app" "$stage/Payload/Runner.app"
(cd "$stage" && /usr/bin/zip -qry CozyTV.ipa Payload)
unzip -tq "$stage/CozyTV.ipa"
mv "$stage/CozyTV.ipa" "$out/CozyTV.ipa"
(cd "$out" && shasum -a 256 CozyTV.ipa > CozyTV.ipa.sha256)
```

生成的是未签名真机 IPA，安装前需签名。也可以打开 `ios/Runner.xcworkspace`，给 Runner 选择自己的 Team 后直接运行到设备。在已有安装上覆盖更新时，保持签名账号与应用标识一致。[真机步骤](apps/cozytv/README.md#安装到自己的-iphone) · [Flutter iOS 分发说明](https://docs.flutter.dev/deployment/ios)

## Windows x64

初始化后执行 `flutter run -d windows` 调试。在客户端目录打开 PowerShell，构建并压缩完整发行目录。

```powershell
flutter build windows --release
if ($LASTEXITCODE -ne 0) { throw "Windows build failed" }
$release = 'build/windows/x64/runner/Release'
$zip = 'build/windows/CozyTV-Windows-x64.zip'
Compress-Archive -Path "$release/*" -DestinationPath $zip -Force
Get-FileHash -Algorithm SHA256 $zip
```

解压到新目录后运行 `CozyTV.exe`，保留同目录的 DLL 和 `data` 子目录。Windows 构建在 CMake 配置阶段从 `iroh_dart` 官方 Release 下载 `irohdart_ffi.dll` 并核验 SHA-256，随发行包放在 `CozyTV.exe` 同目录，用于「一起看」的 QUIC 公共中继自动连接；CI 会冒烟验证该 DLL 的哈希、加载和 ABI 版本。发行目录同时包含可双击的 `uninstall.exe`：应用内「更多 → 卸载 CozyTV」也会启动它。卸载程序会删除安装目录、`%APPDATA%\app.cozytv\CozyTV`（设置、历史与令牌）、指向安装目录的桌面和开始菜单快捷方式，以及 `%TEMP%` 中 `cozytv-*` 与 `cozytv.quark.temp*.lock` 残留。发行目录还包含应用内更新辅助程序 `updater.exe`：应用下载并校验 `CozyTV-Windows-x64.zip` 及同名 `.sha256` 后交给它，在应用退出后替换程序文件、清理旧版残留与临时目录并重新启动。CI 的 Windows 冒烟测试会验证更新替换、残留清理、数据保留和版本不匹配拒绝。[Flutter Windows 分发说明](https://docs.flutter.dev/deployment/windows)

## 提交与发布

提交源码、测试、原生工程、依赖锁文件和文档。SDK、依赖缓存、日志、签名材料、账号状态和构建产物留在本机。正式安装包与校验文件通过 GitHub Releases 提供。

桌面 CI 在 macOS 和 Windows 上执行依赖还原、静态检查、测试和构建。发布时以同一提交打包各平台，核对应用版本与构建号，并附上 SHA-256 校验值。[桌面 CI](.github/workflows/cozytv-client.yml)

Release 正文使用[发布说明模板](.github/RELEASE_NOTES_TEMPLATE.md)，在「本次更新」后必须保留「如何更新」和「下载与校验」：应用内「查看发布页」会直接把用户带到 Release 页面，macOS、Windows、iPhone / iPad 都要写清如何覆盖更新并保留用户数据。尤其要写明 iPhone / iPad 需在 SideInstaller 的「安装 → 自定义 .ipa → 导入 .ipa」选择新版 `CozyTV.ipa` 后按原样安装，不要先卸载旧版；Windows 要区分应用内「立即更新」和手动解压，并提醒保留 `data`、DLL、`uninstall.exe` 和 `updater.exe`。已发布版本的说明缺少这些内容时也要补全。
