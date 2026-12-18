# CozyTV local JavaScript runtime

Project-local integration of dart_qjs 1.0.6 (MIT), derived from flutter_qjs.
Original API/binding names are retained for upstream updates; this package is
named cozy_js_runtime and belongs to the CozyTV engine.

Changes from upstream:

- Native asset ID uses the local package name.
- QuickJS-NG v0.15.0 C sources and its LICENSE are vendored under src/quickjs;
  builds do not clone or delete source trees and do not require engine downloads.
- macOS SDK is resolved using the invoking Xcode environment and explicitly
  passed to CMake, including when xcode-select still points at CommandLineTools.
- Upstream binding style is excluded from the application's lint rules.

Build prerequisites: CMake, platform C/C++ toolchain, Dart native assets.
Runtime requires no Node, Java, Python, shell executable or HTTP server.
macOS arm64 has been exercised locally. Other platform builds and device behavior
must be validated independently; upstream support is not a device test.

Sources:
- https://github.com/ynyxx/dart_qjs (package release 1.0.6)
- https://github.com/quickjs-ng/quickjs/tree/v0.15.0

Retain LICENSE and src/quickjs/LICENSE when redistributing.
