# FlyTV 便携优化版 · 系统说明（README）

> 面向维护者 / 接续开发者。普通使用者请看同目录的「使用说明.txt」；
> 工作区整体结构、清理记录与开发路线见上层 `..\README.md`、`..\PROJECT_STRUCTURE.md`。
> 本文件描述**完整便携包**。GitHub 仓库 `tvbox-pc` 只收录外围控制台代码与文档，
> 官方引擎 / JRE / 前端需自备，见上层 `README.md` 第 0 节。

## 1. 这是什么

基于官方 **FlyTV 1.0.61**（build 2026-10-09）Windows 便携包的外围增强版。
**官方引擎 jar、jar 宿主与官方 Web 前端均未改动**，新增的是一个独立 Java 控制台，负责：

- 统一启动：探活 → 拉起引擎 → 打开浏览器；重复双击不会误判
- 源管理：点播源增删改切换、批量检测、推荐源清单、PC 可用源实时筛选
- 把官方界面以 iframe 嵌入「点播」页签

设计原则：**不接管用户的源，不改引擎内部**。控制台只通过引擎的本地 HTTP 接口工作，所有源都是普通条目，可随时删除。

## 2. 运行模型

| 组件 | 进程 | 端口 | 由谁启动 | 说明 |
|---|---|---|---|---|
| 控制台 `flytv-control.jar` | `javaw.exe` (`FlyControl`) | 9988（占用时 9988~9999 顺延） | 桌面快捷方式 / `启动.cmd` | 提供控制台页面与 `/api/*` |
| 引擎 `flytv-engine.jar` | `javaw.exe` (`dev.flytv.engine.Main`) | 9978 | 控制台 `bootEngineAsync()` | 官方引擎，提供官方 Web 与 `/api/*` |
| 爬虫宿主 `jar-host.jar` | `javaw.exe` (`host.Host`) | 9790 | 引擎按需拉起 | dex2jar 转换并加载 TVBox jar 爬虫 |

```
桌面「FlyTV 影视」/ 启动.cmd
   └─ javaw  -cp "control\flytv-control.jar;libs\*"  FlyControl        [9988]
        ├─ HttpServer  →  control\web\*  与  /api/*
        ├─ 若 9978 无响应 → javaw -Dflytv.port=9978 -cp "libs\*;flytv-engine.jar"
        │                     dev.flytv.engine.Main                    [9978]
        │      └─ 遇到 jar 站点时拉起 jar-host.jar                    [9790]
        └─ 打开 http://127.0.0.1:9988/
              └─ iframe → http://127.0.0.1:9978/web?site=<entrySite>
```

`entrySite` 由 `/api/health` 决定：推荐源用内置映射表，精简源取 `web\pc-sites.json` 的第一个站点。原版前端硬编码优先选「玩偶」，在第三方源里常是空站点，所以必须显式指定。

## 3. 目录职责

| 路径 | 作用 | 来源 / 可否改 | 运行必需 |
|---|---|---|---|
| `jre\` | 自带 Amazon Corretto JRE 17（无 `javac`） | 官方，勿动 | 是 |
| `libs\` | 引擎与控制台共用的第三方 jar（含 gson 2.10.1） | 官方，勿动 | 是 |
| `flytv-engine.jar` / `jar-host.jar` | 官方引擎 / 爬虫宿主 | 官方，勿动 | 是 |
| `dex2jar\` | 宿主把 dex 转成 jar 用的库 | 官方，勿动 | 是（有 jar 站点时） |
| `chmod.exe` | 宿主 PATH 前置的 Windows 桩程序 | 官方，勿动 | 是（宿主内部调用） |
| `FlyTV.ico` | 图标（控制台 favicon 读 `web\FlyTV.ico`） | 官方，勿动 | 否 |
| `web\` | 官方前端单页 `index.html` + `libs\` + 图标；`pc-sites.json` 是精简源生成物 | 前端勿动 / json 可删 | 是 |
| `control\src\FlyControl.java` | 控制台全部后端逻辑（单文件） | 本版新增 | 是（源码） |
| `control\flytv-control.jar` | 编译产物，桌面快捷方式实际加载它 | 由 `build.cmd` 生成 | 是 |
| `control\web\` | 控制台前端 `index.html` / `app.js` / `style.css` | 本版新增，改完刷新即可 | 是 |
| `control\build.cmd` | 一键编译 + 打包 + 重启 | 本版新增 | 否 |
| `control\data\` | 预留的运行时数据目录，当前为空 | 程序启动时自动创建 | 否 |
| `logs\` | `control.log`（2MB 轮转）、`engine.log`（引擎 stdout） | 生成物 | 否 |
| `启动.cmd` / `结束旧进程.cmd` | 启动控制台 / 结束并重启全部 Java 进程 | 本版改写 | 是（入口） |
| `使用说明.txt` / `README.md` | 用户说明 / 本文件 | 文档 | 否 |

用户数据不在包内，在 `%LOCALAPPDATA%\TVBox for Windows\`：`configs.json`（源列表）、`prefs.json`、历史 / 收藏 / `jarcache\` / `cache\`。删除该目录等于清空所有记录。引擎自己也往该目录写一份 `engine.log`。

## 4. 构建与热更新

自带 JRE 17 **没有编译器**，需要外部 JDK 17+（本机为 `C:\Program Files\Java\jdk-23`）。

```bat
:: 一键：结束 9988 控制台 → 编译 → 打包 → 重启
control\build.cmd

:: 等价手工命令（在 FlyTV-Portable 目录执行）
set "JDK=C:\Program Files\Java\jdk-23\bin"
"%JDK%\javac.exe" --release 17 -encoding UTF-8 -cp "libs\*" -d control\build control\src\FlyControl.java
"%JDK%\jar.exe" cfe control\flytv-control.jar FlyControl -C control\build .
```

- 必须 `--release 17`：自带 JRE 17 只能加载 major=61 的字节码。
- `control\web\` 三个文件由 HttpServer 每次读盘且带 `no-cache`，**改完刷新浏览器即可，无需编译**。
- 改了 `FlyControl.java` 必须重新打包并重启控制台；运行中的 JVM 持有 jar 句柄，直接覆盖会被拒绝，所以 `build.cmd` 先按 PID 结束监听 9988 的进程。
- `build.cmd` **刻意写成纯 ASCII**：cmd.exe 会把 UTF-8 中文行按本地代码页解析，实测会破坏整段语法；中文说明统一放在文档里。

## 5. 控制台接口（9988）

| 方法 | 路径 | 作用 |
|---|---|---|
| GET | `/`、`/app.js`、`/style.css`、`/favicon.ico` | 控制台静态页面 |
| GET | `/api/ping` | 探活标记 `{"app":"flytv-control","port":9988,"version":"1.1"}` |
| GET | `/api/health` | 引擎存活、站点数、当前配置、首屏站点 |
| GET | `/api/vod/configs` | 源列表 |
| GET/POST | `/api/vod/add?url=&name=`、`/api/vod/select?url=`、`/api/vod/delete?url=` | 源增删改切换（转发引擎） |
| GET | `/api/vod/recommended` | 只读推荐源清单（含是否已添加） |
| POST | `/api/vod/recommended/add?url=` | 用户点击后才把推荐源写入列表 |
| POST | `/api/vod/check` | 逐个试切全部源并回显站点数，结束恢复原配置 |
| POST | `/api/vod/pc-filter` | 实测筛选 PC 可用源（详见第 7 节） |
| POST | `/api/engine/restart`、`/api/engine/stop` | 引擎重启 / 停止 |
| GET | `/api/about` | 版本、安装目录、数据目录、更新建议 |

已移除、返回 404：`/api/vod/builtin`、`/api/vod/refresh`（内置源）、`/api/live/*` 与 `/live/proxy`（直播）。

## 6. 依赖的引擎接口（9978）

控制台只调用下列接口，不与引擎内部类耦合：

| 路径 | 用途 |
|---|---|
| `GET /api/status`、`GET /api/settings` | 当前配置、站点数、配置列表 |
| `POST /api/config/add\|select\|delete` | 源管理 |
| `GET /api/home?site=`、`/api/category`、`/api/detail`、`/api/search`、`/api/play`、`/api/sites` | 精简源复核与链路验证（调试用） |
| `GET /api/update/status` | 读取引擎版本 |

完整路由见参考源码 `..\FlyTV-main\engine\src\dev\flytv\engine\Api.java` 的 `handle()`。

## 7. 关键实现约束（改动前必读）

| 约束 | 原因 | 代码位置 |
|---|---|---|
| 不要给引擎进程重定向 stdin | jar-host 用 stdin EOF 判断父进程存活，重定向到 `NUL` 会让宿主立刻自杀，表现为「所有 jar 站点都失败」 | `startEngine()` 只 `redirectOutput` |
| iframe 的 `src` 只在目标地址变化时赋值 | 早期每 4 秒重赋一次导致整页反复刷新 | `app.js` `refreshHealth()` |
| 健康检查走 2.5 秒快速路径 + 无界线程池 | 「检测全部源」是长请求，固定线程池会把状态请求堵死，前端误判「控制台连接异常」 | `health()`、`main()` |
| 启动前必须 `/api/ping` 探活，确认是本控制台 | 只看端口占用会把残留进程 / 别的软件误判为「已在运行」 | `findHealthyConsole()` |
| `ensureUsableConfig()` 只在 `siteCount=0` 时从用户列表切一个源 | 不下载、不解码、不添加、不接管任何源 | `ensureUsableConfig()` |
| PC 可用源是「点一次跑一次」的普通配置 | 结果写在 `web\pc-sites.json`，作为普通条目加入列表，可删可切回 | `pcFilter()` |
| `pcFilter()` 两阶段校验 | 直连能返回不等于引擎读得出（如「非凡」），先写文件切过去，再用引擎 `/api/home` 复核，不合格的剔除并重写文件 | `pcFilter()` 后半段 |
| `relaxTls()` 对控制台自身发起的 HTTPS 放宽证书校验 | 不少源站证书链不完整；**安全边界仅限本机工具，不要扩大到敏感请求** | `TRUST_ALL` / `relaxTls()` |

## 8. 安全与信任边界

| 项 | 现状 | 建议 |
|---|---|---|
| 可执行文件签名 | 官方包内 exe / jar 均无 Authenticode 数字签名 | 只从官方 Release 获取并自行核对哈希；`reference\FlyTV-1.0.61-win.zip` 是本机留存的原始包 |
| 自动更新 | `prefs.json` 的 `update_url` 已收敛为 `https://raw.githubusercontent.com/LanLanff/FlyTV/main/update.json`；但 1.0.61 的更新包本体仍走作者自建 HTTP 通道 | 不要用界面里的「检查更新」，需要新版时手动下载 Release 覆盖 |
| 第三方源 | 推荐源来自 `qist.wyfc.qzz.io`，内容与可用性不可控 | 用「检测全部源」定期复核；失效即删 |
| 监听范围 | 控制台只绑 `127.0.0.1`，但响应带 `Access-Control-Allow-Origin: *` | 不要把它暴露到局域网；引擎的「局域网访问」若开启，务必设口令 |
| TLS / 证书 | 控制台放宽了证书校验（见第 7 节） | 仅用于公开视频源探测，不要复用这段代码处理账号、Cookie 等敏感数据 |
| 已移除的自检工具 | 原包 `FlyTV-selfcheck.cmd` 会把自检报告 PUT 到第三方 HTTP 服务器，且引用了本包不存在的日志路径 | 已清理，需要时从 `reference\` 原始包取回，但不要在本机运行 |

## 9. 故障排查

| 症状 | 原因 | 处理 |
|---|---|---|
| 「控制台未响应 / 控制台连接异常」 | 9988 的 `javaw` 被任务管理器、清理工具或 `taskkill` 结束；9978 引擎往往还活着 | 重新双击桌面「FlyTV 影视」；页面会并行扫描 9988~9999 自动跳转。反复掉线看 `logs\control.log` |
| 搜索出一堆、点进去没简介没线路 | 第三方源里绝大多数是 type 3 爬虫站，PC 不支持加固 spider / drpy；聚合搜索并发加载上百爬虫曾把 jar-host 的 JVM 压崩（`EXCEPTION_ACCESS_VIOLATION`，看门狗约 15 秒后重启） | 「源管理 → 生成 PC 可用源」切到精简源 |
| 点播页每 4 秒刷新一次 | 已修复（见第 7 节） | 若复现，检查 `app.js` 的 `frameUrl` 比较逻辑 |
| 站点列表空 / 首屏空白 | 源失效或 `entrySite` 指向空站点 | 用「检测全部源」；必要时重新「生成 PC 可用源」 |
| 全部接口 502 | 上游源超时或 TLS 失败；直播代理已整体移除 | 换源；`logs\engine.log` 看具体上游错误 |
| 日志出现 `Guard spider not supported` | 引擎限制：加固 spider 依赖安卓 native lib | 换站点 / 换源，无法通过外围修复 |

## 10. 版本、验证状态与已知限制

当前：引擎 **1.0.61**，控制台 **1.1**，默认源 `http://127.0.0.1:9978/web/pc-sites.json`（2 站点）。

**已实测（2026-12-07，本机）**

- 桌面图标启动后 `/api/ping` 正常；重复双击只打开已有页面，监听 PID 不变
- `control\build.cmd` 全链路跑通：控制台运行中按 PID 结束 → 覆盖 jar → 重启（PID 42400 → 32520）→ `/api/ping` 恢复；产物 class major=61；`ping / health / configs / recommended / about` 全 200，旧接口 404
- 4 个推荐源均能加载（161 / 135 / 162 / 86 站点）；「检测全部源」逐个试切并恢复原配置
- `pc-filter` 从 jsm 的 15 个采集站里筛出 **百度**、**影视 · 极速[直连]** 两个站点
- 端到端：搜「流浪地球」→ 2 条结果 → 详情 51 字简介 + `dbm3u8` 线路 → `/api/play` 返回 `parse=0` → m3u8 直链 HTTP 200 且带 `CORS: *`
- 切到精简源后日志不再出现 spider 加载；旧接口（内置源 / 直播）返回 404

**未实测 / 已知限制（如实记录）**

1. 没有在浏览器里真正播放出视频画面；只验证到直链可访问、CORS 允许、引擎返回 `parse=0`。播放器解码与各 CDN 限速未逐片验证。
2. 第三方程序占用 9988 时的端口顺延、浏览器端自动跳转，只做了代码审查，未实机触发。
3. 「检测全部源」只验证能否加载出站点数，不验证能否播放；这与「生成 PC 可用源」的结论不是一回事。
4. 精简源只有 2 个站点，搜索结果远少于 161 站点；「极速资源」搜索常返 0 条，适合首页 / 分类浏览。
5. 官方 1.0.62 才修复 JS 型站点 `import/export` 语法报错，本版仍是 1.0.61。
6. 上游仓库源码与发布包不完全一致（仓库 `build.ps1` 版本停在 1.0.39），所以本版不改引擎 jar。
7. `logs\engine.log`（包内）与数据目录里的 `engine.log`（引擎自写）会持续增长，需先停止服务再清理。

## 11. 变更记录

| 序 | 变更 |
|---|---|
| 1 | 去掉内置源逻辑（base64 解码 / 本地 builtin.json / 自动接管 / 两个旧按钮与接口） |
| 2 | 改用 qist/tvbox 的 4 个纯 JSON 源，全部作为普通可删条目 |
| 3 | 新增「检测全部源」「添加推荐源」「生成 PC 可用源」 |
| 4 | 首屏用 `/web?site=<key>` 指定有内容的站点；修复 iframe 反复刷新 |
| 5 | 更新通道收敛到官方 GitHub HTTPS；修正 stdin 重定向导致 jar-host 自杀 |
| 6 | 移除直播模块（原 PC 端本无直播） |
| 7 | 启动探活 + 端口顺延 + 页面离线自恢复，修好「控制台连接异常」 |
| 8 | 新增实时实测筛选，解决「搜索很多、点进去全空」 |
| 9 | 清理审计 / 探测遗留文件，补齐使用说明、README、项目结构与一键构建脚本 |
