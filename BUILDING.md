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

解压到新目录后运行 `CozyTV.exe`，保留同目录的 DLL 和 `data` 子目录。发行目录同时包含 `uninstall-cozytv.ps1`：应用内「更多 → 卸载 CozyTV」会把它复制到临时目录后启动，删除安装目录、`%APPDATA%\app.cozytv`（设置、历史与令牌）、指向安装目录的桌面快捷方式和 `%TEMP%\cozytv-*` 残留。[Flutter Windows 分发说明](https://docs.flutter.dev/deployment/windows)

## 提交与发布

提交源码、测试、原生工程、依赖锁文件和文档。SDK、依赖缓存、日志、签名材料、账号状态和构建产物留在本机。正式安装包与校验文件通过 GitHub Releases 提供。

桌面 CI 在 macOS 和 Windows 上执行依赖还原、静态检查、测试和构建。发布时以同一提交打包各平台，核对应用版本与构建号，并附上 SHA-256 校验值。[桌面 CI](.github/workflows/cozytv-client.yml)
