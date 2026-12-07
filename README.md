# FlyTV PC 便携优化版 · 工作区总览

> 这是**接续开发的主入口**。只想用软件 → `FlyTV-Portable\使用说明.txt`；
> 想了解系统内部 → `FlyTV-Portable\README.md`；
> 想知道每个文件是什么 → `PROJECT_STRUCTURE.md`。

## 0. 本仓库包含什么（公开仓库请先读这一节）

GitHub 上的 `tvbox-pc` **只包含本版自研的外围代码与文档**，共 12 个文件：

| 分组 | 文件 |
|---|---|
| 根目录 | `.gitignore`、`README.md`、`PROJECT_STRUCTURE.md` |
| 说明与入口 | `FlyTV-Portable\README.md`、`使用说明.txt`、`启动.cmd`、`结束旧进程.cmd` |
| 控制台 | `control\src\FlyControl.java`、`control\build.cmd`、`control\web\` 下的 `index.html` / `app.js` / `style.css` |

**不包含**：官方 `flytv-engine.jar` / `jar-host.jar`、自带 JRE 17、`libs\`、`dex2jar\`、官方前端 `web\`、`chmod.exe`、`control\flytv-control.jar`（编译产物），以及 `FlyTV-main\` 上游源码、`reference\` 里 88MB 原始发布包、`logs\`、`.workbuddy\`。排除规则见 `.gitignore`（白名单模式）。

**要让软件跑起来**：先从 [官方 Release](https://github.com/LanLanff/FlyTV/releases/latest) 取 1.0.61 Windows 便携包，解压到本仓库的 `FlyTV-Portable\`，保留上述官方文件；再准备外部 JDK 17+，执行 `control\build.cmd` 生成 `flytv-control.jar`，最后双击 `启动.cmd`。文档里的 `D:\tvbox` 是本机工作区路径，clone 到任意目录都可以，路径参数会自动从 jar 位置推导。

**版权与免责**：引擎、JRE、前端、图标及上游源码版权归各自权利人，本仓库不分发它们，只收录外围控制台代码与文档。文档中的第三方源地址仅作示例，内容由第三方提供，使用前请自行判断合规性与可用性。

## 1. 一句话

把官方 [LanLanff/FlyTV](https://github.com/LanLanff/FlyTV) 1.0.61 Windows 便携包拉到本机，审计后做外围增强：
新增独立控制台（9988）统一启动与源管理，去掉内置源与直播，改用第三方纯 JSON 源，
并解决 PC 上「搜索出一堆、点进去全空」的问题。**引擎 jar 与官方前端未改动**。

| 项目 | 值 |
|---|---|
| 引擎版本 | 1.0.61（build 2026-10-09） |
| 控制台版本 | 1.1 |
| 端口 | 9988 控制台（9988~9999 顺延）/ 9978 引擎 / 9790 爬虫宿主 |
| 桌面入口 | `%USERPROFILE%\Desktop\FlyTV 影视.lnk` → `jre\bin\javaw.exe ... FlyControl` |
| 当前默认源 | `http://127.0.0.1:9978/web/pc-sites.json`（2 站点，实时筛选生成） |
| 用户数据 | `%LOCALAPPDATA%\TVBox for Windows\`（**不在项目目录内**） |

## 2. 快速开始

```bat
:: 启动（等同双击桌面图标）
D:\tvbox\FlyTV-Portable\启动.cmd

:: 改了后端之后：结束旧控制台 → 编译 → 打包 → 重启
D:\tvbox\FlyTV-Portable\control\build.cmd

:: 快速自检
curl http://127.0.0.1:9988/api/ping
curl http://127.0.0.1:9988/api/health
curl http://127.0.0.1:9978/api/status
```

## 3. 项目结构

> 下面是**本机完整工作区**的结构；公开仓库只保留第 0 节列出的白名单文件。

```
D:\tvbox\
├─ README.md                     ← 本文件：工作区总览、接续开发路线、清理记录
├─ PROJECT_STRUCTURE.md          ← 文件级清单：作用 / 依赖 / 可否删除 / 恢复方式
├─ FlyTV-Portable\               ★ 交付物，可独立运行
│  ├─ 使用说明.txt               面向使用者
│  ├─ README.md                  面向维护者（架构 / 接口 / 构建 / 排障）
│  ├─ 启动.cmd                   统一入口：只启动控制台，由控制台拉起引擎
│  ├─ 结束旧进程.cmd             结束全部 java 进程并重启控制台（名字是旧叫法）
│  ├─ control\                   ★ 本版新增的控制台
│  │  ├─ src\FlyControl.java       全部后端逻辑（单文件，约 880 行）
│  │  ├─ web\                     index.html / app.js / style.css（改完刷新即可）
│  │  ├─ build.cmd                一键编译 + 打包 + 重启（需外部 JDK 17+）
│  │  ├─ data\                    预留运行时数据目录，当前为空
│  │  ├─ build\                   编译中间产物（由 build.cmd 重建，可不入库）
│  │  └─ flytv-control.jar        编译产物，桌面快捷方式实际加载它
│  ├─ web\                       官方前端单页 + libs\ + 图标
│  │  └─ pc-sites.json            「生成 PC 可用源」写出的精简配置（生成物）
│  ├─ libs\  jre\  dex2jar\      引擎依赖 / 自带 JRE 17 / dex 转换库
│  ├─ flytv-engine.jar           官方引擎（勿改）
│  ├─ jar-host.jar               官方爬虫宿主（勿改）
│  ├─ chmod.exe                  宿主 PATH 前置的 Windows 桩（勿删）
│  ├─ FlyTV.ico                  图标
│  └─ logs\                      control.log / engine.log（生成物）
├─ FlyTV-main\                   上游官方源码，只读参考（审计、查引擎接口用）
├─ reference\
│  └─ FlyTV-1.0.61-win.zip       官方原始发布包，用于哈希核对 / 恢复原版文件
└─ .workbuddy\                   工作记忆与日志（项目数据，勿删）
```

文件级说明、运行时依赖矩阵与清理明细见 `PROJECT_STRUCTURE.md`。

## 4. 架构边界

```
桌面快捷方式 / 启动.cmd
   └─ FlyControl [9988]  ──HTTP──>  引擎 [9978]  ──按需──>  jar-host [9790]
        │                              │
        ├─ control\web\*（控制台页面）   └─ web\*（官方前端，iframe 嵌入）
        └─ 不碰引擎 jar，只调用 /api/*
```

三条硬边界，接续开发时不要越线：

1. **不改引擎 jar**：上游源码与发布包不一致（仓库 `build.ps1` 版本停在 1.0.39），改了无法可靠重建。
2. **不接管用户的源**：不自动下载、不解码、不缓存、不强制切换；`ensureUsableConfig()` 只在站点数为 0 时从用户已有列表里试切。
3. **只绑 127.0.0.1**：控制台不对外提供局域网服务；`CORS: *` 只是为了 iframe / 本地页面调试，不要扩大监听范围。

## 5. 接续开发指南

### 5.1 环境

| 需要 | 说明 |
|---|---|
| JDK 17+ | 本机 `C:\Program Files\Java\jdk-23`；自带 `jre\` 只有运行时，没有 `javac` |
| 编译目标 | 必须 `--release 17`（JRE 17 → class major 61） |
| 依赖 | 只有 `libs\gson-2.10.1.jar`（引擎自带），无 Maven / Gradle |
| 前端 | 原生 HTML + JS，无构建步骤 |

### 5.2 改什么、怎么生效

| 改动对象 | 文件 | 生效方式 |
|---|---|---|
| 控制台页面 / 交互 | `control\web\*.html/js/css` | 刷新浏览器（HttpServer 每次读盘，`no-cache`） |
| 控制台后端 / 接口 / 源逻辑 | `control\src\FlyControl.java` | 跑 `control\build.cmd`，自动重编译打包并重启 |
| 精简源内容 | `web\pc-sites.json` | 重新点「生成 PC 可用源」，或手工编辑后切换一次 |
| 官方前端 / 引擎 | `web\index.html`、`flytv-engine.jar` | **不要改**，需改请先升级官方版本并重新审计 |

### 5.3 标准验证清单（每次改完）

```bat
curl http://127.0.0.1:9988/api/ping                      :: 返回 flytv-control
curl http://127.0.0.1:9988/api/health                    :: engine=true / siteCount / configUrl
curl http://127.0.0.1:9978/api/sites                     :: 站点列表
curl "http://127.0.0.1:9978/api/home?site=百度"            :: 首页有 list
curl "http://127.0.0.1:9978/api/search?site=百度&wd=流浪地球"  :: 搜索有结果
curl "http://127.0.0.1:9978/api/detail?site=百度&id=<id>"    :: 简介 + flags
curl "http://127.0.0.1:9978/api/play?site=百度&flag=<flag>&id=<id>"  :: parse=0
```

再双击一次桌面图标，确认日志写「已有可用控制台…直接打开页面」且监听 PID 不变。
接口全表见 `FlyTV-Portable\README.md` 第 5、6 节。

### 5.4 关键实现约束（踩过的坑）

| 约束 | 原因 |
|---|---|
| 引擎进程不能重定向 stdin | jar-host 靠 stdin EOF 判断父进程存活；早期重定向 `NUL` 导致宿主自杀，所有 jar 站点全挂 |
| iframe 的 `src` 只在目标变化时赋值 | 每 4 秒重赋一次会让整页不断刷新 |
| `/api/health` 走 2.5 秒快速路径 + 无界线程池 | 「检测全部源」是长请求，会堵死固定线程池，前端误判断连 |
| 启动前用 `/api/ping` 探活并校验 `flytv-control` 标记 | 只看端口占用会把残留进程 / 别的软件误判为「已在运行」 |
| `pcFilter()` 必须两阶段校验 | 直连能返回 ≠ 引擎读得出；写完本地配置先切过去，再用引擎 `/api/home` 复核并剔除 |
| `relaxTls()` 放宽了控制台自身 HTTPS 的证书校验 | 源站证书链常不完整；**仅限公开源探测，不要用于账号 / Cookie 等敏感请求** |

### 5.5 待办（按优先级，均可独立接手）

1. **浏览器内真实播放验证**：目前只验到 m3u8 直链 HTTP 200、`CORS: *`、引擎 `parse=0`；hls.js 解码与各 CDN 限速未逐片验证。
2. **控制台进程被外部结束**：本次整理时又观察到 9988 不在而 9978/9790 活着（日志无 shutdown hook 记录，属强杀）。页面已能自恢复，但可考虑加轻量守护或让引擎反向拉起控制台。
3. **端口顺延 / 页面自动跳转实机验证**：`findHealthyConsole()` 与 `findConsole()` 只做了代码审查，未用第三方程序占 9988 触发过。
4. **`pcFilter()` 判定可加强**：现在用字符串包含 `.m3u8`/`.mp4` 判断，可改为调用引擎 `/api/play` 确认 `parse=0`。
5. **「极速资源」搜索返 0 条**：排查 `searchable` 与采集站参数，改善精简源的搜索覆盖。
6. **日志轮转**：包内 `logs\engine.log` 与数据目录里的 `engine.log` 都已约 12MB，引擎侧没有轮转。
7. **引擎 1.0.62 升级评估**：官方修了 JS 型站点 `import/export` 语法报错；升级需重新审计更新链路与哈希。
8. **源健康检测持久化**：「检测全部源」结果目前只在页面内存里，刷新即丢。

## 6. 验证状态（如实记录）

**已实测（2026-12-07，本机）**

- 桌面图标启动、重复双击不误判、`ping / health / configs / recommended / about` 接口均正常
- 4 个推荐源加载出 161 / 135 / 162 / 86 站点；批量检测并恢复原配置
- `pc-filter` 从 15 个采集站筛出 2 个（百度、影视 · 极速[直连]），含引擎首页复核剔除「非凡」
- 端到端：搜索 → 详情（51 字简介 + `dbm3u8` 线路）→ `/api/play` `parse=0` → m3u8 直链 200 + CORS
- 精简源不再触发 spider 加载；内置源 / 直播旧接口返回 404
- `control\build.cmd` 实测：编译 → 打包 → 重启成功，字节码 major=61；并在控制台运行中触发「结束旧进程 → 覆盖被占用的 jar → 重启」分支（PID 42400 → 32520），接口随后全部恢复
- 源码审计：发布包未发现后门；风险集中在无签名、HTTP 更新通道、第三方反代与默认第三方源

**未实测 / 已知限制**

1. 浏览器里没有真的播放出视频画面。
2. 端口顺延与页面离线自动跳转未实机触发。
3. 161 个站点未逐站测完；jar-host 曾在并发搜索时 JVM 原生崩溃（`EXCEPTION_ACCESS_VIOLATION`），看门狗约 15 秒后重启。
4. 「检测全部源」只测能否加载出站点数，不等于能否播放。
5. PC 端不支持加固 spider、drpy/JS 站点常超时；1.0.61 存在 JS `import/export` 语法问题。
6. 可执行文件无数字签名；引擎自动更新的包本体仍走作者自建 HTTP 通道。
7. 第三方源随时可能失效。

## 7. 本次清理记录

清理原则：**送回收站（可恢复），不做不可逆删除**；原始发布包只归档不删。

| 项 | 原因 | 恢复方式 |
|---|---|---|
| `control\data\live.json.removed` | 直播模块残留，功能已按要求移除 | 回收站 |
| `web\builtin.json.removed` | 内置源残留，逻辑已删除 | 回收站 |
| `hs_err_pid35328.log`、`hs_err_pid38048.log` | jar-host JVM 崩溃转储，诊断已完成 | 回收站 |
| `logs\engine-manual.err` | 0 字节空文件 | 回收站 |
| `FlyTV-selfcheck.cmd` | 原包自检工具会把报告 PUT 到第三方 HTTP 服务器，且引用本包不存在的日志路径 | 回收站 / `reference` 原始包 |
| `FlyTV.exe` | 官方托盘启动器：会独立拉起引擎、绕过控制台，形成双入口，是「只有引擎没有控制台」的隐患 | 回收站 / 原始包 / `FlyTV-main\launcher` 源码 `go build` |
| `使用说明（优化版）.txt` | 临时命名，内容已重写进正式的 `使用说明.txt` | 回收站 |
| `control\build\` | 编译中间产物 | 回收站 / `build.cmd` 重建 |
| `FlyTV-1.0.61-win.zip` | 88MB 原始包，根目录冗余 | 已移到 `reference\`，未删除 |

**刻意保留**（都核实过用途，别误删）：`chmod.exe`（jar-host PATH 桩）、`dex2jar\`（宿主转换 dex 用）、`FlyTV.ico`、`libs\`、`jre\`、`jar-host.jar`、`flytv-engine.jar`、`web\` 官方前端、`FlyTV-main\` 上游源码、`logs\`（运行日志）、`.workbuddy\`（工作记忆）。

**未处理**：用户数据目录 `%LOCALAPPDATA%\TVBox for Windows\` 不在项目内，未改动；里面有两份约 12MB 的 `engine.log` 和若干 `.bak` 配置备份，属于用户数据，需要时请手动确认后再清理。

## 8. 文档索引

| 文件 | 给谁 | 内容 |
|---|---|---|
| `README.md` | 接续开发者 | 本文件：结构、路线、验证状态、清理记录 |
| `PROJECT_STRUCTURE.md` | 接续开发者 | 文件级清单、依赖矩阵、恢复方法 |
| `FlyTV-Portable\使用说明.txt` | 使用者 | 启动、源管理、常见问题、安全提醒 |
| `FlyTV-Portable\README.md` | 维护者 | 系统架构、端口、接口全表、构建、排障 |
| `FlyTV-main\README.md` | 参考 | 上游官方项目说明（版本与本包不完全对应） |
