"""Configure CozyTV branding and network access; preserve Flutter debug settings."""
from pathlib import Path
import plistlib

for name in ('DebugProfile.entitlements', 'Release.entitlements'):
    path = Path('macos/Runner') / name
    if not path.exists():
        continue
    with path.open('rb') as stream:
        value = plistlib.load(stream)
    value['com.apple.security.network.client'] = True
    # DLNA discovery needs UDP responses from local media renderers.
    value['com.apple.security.network.server'] = True
    with path.open('wb') as stream:
        plistlib.dump(value, stream)

# Content endpoints are user-supplied and may use HTTP; HTTPS validation remains on.
info = Path('macos/Runner/Info.plist')
if info.exists():
    with info.open('rb') as stream:
        value = plistlib.load(stream)
    value['CFBundleDisplayName'] = 'CozyTV'
    value['NSLocalNetworkUsageDescription'] = '在同一 Wi-Fi 下查找电视并控制你选择的投屏设备。'
    value['NSAppTransportSecurity'] = {'NSAllowsArbitraryLoads': True}
    with info.open('wb') as stream:
        plistlib.dump(value, stream)

config = Path('macos/Runner/Configs/AppInfo.xcconfig')
if config.exists():
    config.write_text(config.read_text().replace('PRODUCT_NAME = cozytv', 'PRODUCT_NAME = CozyTV'))

for path in (Path('windows/CMakeLists.txt'), Path('windows/runner/main.cpp')):
    if path.exists():
        text = path.read_text()
        text = text.replace('set(BINARY_NAME "cozytv")', 'set(BINARY_NAME "CozyTV")')
        text = text.replace('L"cozytv"', 'L"CozyTV"')
        path.write_text(text)

for path in (Path('macos/Runner.xcodeproj/project.pbxproj'), Path('macos/Runner.xcodeproj/xcshareddata/xcschemes/Runner.xcscheme')):
    if path.exists():
        text = path.read_text().replace('cozytv.app', 'CozyTV.app')
        text = text.replace('/cozytv";', '/CozyTV";')
        path.write_text(text)

resource = Path('windows/runner/Runner.rc')
if resource.exists():
    resource.write_text(resource.read_text().replace('"cozytv"', '"CozyTV"').replace('cozytv.exe', 'CozyTV.exe'))
