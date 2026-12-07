# 项目结构说明（PROJECT_STRUCTURE）

> 用途：让下一个人（或下一次会话）不用重新摸索就能接手。
> 总览与开发路线见 `README.md`，系统内部接口见 `FlyTV-Portable\README.md`。
> 本文所有大小、路径均为 2026-12-07 清理后实测。
>
> **注意**：本文描述的是**本机完整工作区** `D:\tvbox`。公开仓库 `tvbox-pc` 用白名单
> `.gitignore` 只推送自研代码与文档，官方二进制、JRE、上游源码、原始发布包、日志
> 与 `.workbuddy` 都不在仓库内；clone 后需自备官方 1.0.61 便携包，见根 `README.md` 第 0 节。

## 1. 分区

| 分区 | 路径 | 定位 | 能否删 |
|---|---|---|---|
| 交付物 | `FlyTV-Portable\` | 可独立运行的成品（145 MB，清理前 152 MB） | 不能 |
| 上游参考 | `FlyTV-main\` | 官方仓库源码（约 72 MB），只读，用于查引擎接口与审计 | 可删，但会失去离线查证能力 |
| 原始归档 | `reference\` | 官方 1.0.61 发布包（88 MB），哈希核对 / 恢复原版文件 | 可删（可从 GitHub Release 重下） |
| 项目元数据 | `.workbuddy\` | 工作记忆与每日日志 | **勿删** |
| 文档 | `README.md`、`PROJECT_STRUCTURE.md` | 接续开发入口 | 不能 |

用户数据不在这四个分区里，而是 `%LOCALAPPDATA%\TVBox for Windows\`（源列表、历史、收藏、Cookie、爬虫缓存）。

## 2. 结构树

```
D:\tvbox\
├── README.md                      工作区总览 / 接续开发路线 / 清理记录
├── PROJECT_STRUCTURE.md           本文件
├── FlyTV-Portable\                ★ 交付物
│   ├── 使用说明.txt                使用者文档
│   ├── README.md                   系统说明（架构 / 接口 / 构建 / 排障）
│   ├── 启动.cmd                    统一启动入口
│   ├── 结束旧进程.cmd              结束并重启（实为重启）
│   ├── control\                    ★ 本版新增（约 40 KB 源码 + jar）
│   │   ├── src\FlyControl.java        后端全部逻辑
│   │   ├── build.cmd                  一键编译 / 打包 / 重启
│   │   ├── flytv-control.jar          编译产物（桌面图标加载它）
│   │   ├── build\                     [生成物] 编译中间 class
│   │   ├── data\                      [运行时] 当前为空，程序自动创建
│   │   └── web\
│   │       ├── index.html             控制台骨架（两个页签）
│   │       ├── app.js                 状态轮询 / 源管理交互
│   │       └── style.css              样式
│   ├── web\                        官方前端（约 868 KB）
│   │   ├── index.html                单页应用（222 KB）
│   │   ├── libs\                     hls.js / plyr / qrcode
│   │   ├── icon-*.png / favicon.svg  图标
│   │   ├── FlyTV.ico / manifest.json / sw.js
│   │   └── pc-sites.json             [生成物] 精简源配置
│   ├── jre\                        自带 JRE 17（约 42 MB，无 javac）
│   ├── libs\                       引擎依赖 jar（约 71 MB，含 gson 2.10.1）
│   ├── dex2jar\                    dex → jar 转换库（约 20 MB）
│   ├── flytv-engine.jar            官方引擎（180 KB）
│   ├── jar-host.jar                官方爬虫宿主（89 KB）
│   ├── chmod.exe                   jar-host PATH 前置桩（3.5 KB）
│   ├── FlyTV.ico                   图标
│   └── logs\                       [生成物] control.log / engine.log（约 12 MB）
├── FlyTV-main\                    上游官方源码（只读参考）
│   ├── engine\src\...\Api.java       引擎 HTTP 路由全表
│   ├── engine\src\...\JarHost.java   jar-host 启动 / 看门狗
│   ├── engine\src\...\SiteService.java / PlayService.java
│   ├── host\src\host\Host.java       爬虫宿主实现
│   ├── launcher\main.go              官方托盘启动器源码
│   ├── web\ / docs\ / libs\ / update.json / README.md
├── reference\
│   └── FlyTV-1.0.61-win.zip        官方原始发布包（88 MB）
└── .workbuddy\
    └── memory\2026-12-07.md        当日工作日志
```

## 3. 文件级清单

### A. 运行必需（官方件，勿改勿删）

| 文件 | 作用 | 缺失后果 |
|---|---|---|
| `jre\bin\javaw.exe` | 运行控制台 / 引擎 / 宿主 | 完全起不来 |
| `libs\*.jar` | 引擎与控制台共用依赖（gson 等） | 类加载失败 |
| `flytv-engine.jar` | HTTP 服务、官方前端、源解析 | 9978 无服务 |
| `jar-host.jar` | 加载 TVBox jar 爬虫 | 所有 jar 站点失效 |
| `dex2jar\*.jar` | 宿主内部把 dex 转 jar | 爬虫包转换失败 |
| `chmod.exe` | 宿主 PATH 前置的 Windows 桩（`JarHost` 会前置宿主目录到 PATH） | 宿主内部命令调用异常 |
| `web\index.html` + `web\libs\` | 官方点播界面（iframe 内容） | 点播页 404 / 白屏 |
| `web\FlyTV.ico` | 控制台 `/favicon.ico` 读的就是它 | 图标 404（不影响功能） |
| `control\flytv-control.jar` | 控制台本体 | 桌面图标无反应 |
| `control\web\*` | 控制台页面三件套 | 9988 返回 404 |

### B. 本版新增 / 可改

| 文件 | 作用 | 改动后如何生效 |
|---|---|---|
| `control\src\FlyControl.java` | 启动探活、源管理、健康检查、PC 可用源筛选、全部 `/api/*` | 跑 `control\build.cmd` |
| `control\web\app.js` | 状态轮询、iframe 地址比较、按钮交互、离线端口扫描 | 刷新浏览器 |
| `control\web\index.html` | 页签与卡片结构 | 刷新浏览器 |
| `control\web\style.css` | 样式 | 刷新浏览器 |
| `control\build.cmd` | 编译 / 打包 / 重启脚本（纯 ASCII，避免 cmd 中文编码问题） | 直接改 |
| `启动.cmd` | 唯一推荐启动入口 | 直接改（注意别再单独起引擎） |
| `结束旧进程.cmd` | `taskkill` 全部 java 后重启控制台 | 直接改；名字与行为不符，已在文档说明 |
| `使用说明.txt` / `README.md` | 用户 / 维护者文档 | 直接改 |

### C. 生成物与运行时目录（可删，会自动重建）

| 路径 | 谁写的 | 清理方式 |
|---|---|---|
| `control\build\` | `build.cmd` | 可直接删，构建时自动创建 |
| `control\data\` | `FlyControl` 启动时 `createDirectories` | 当前为空；删了会重建 |
| `web\pc-sites.json` | 「生成 PC 可用源」 | 删了要重新点一次生成；不要手工当内置源维护 |
| `logs\control.log` | 控制台（超过 2MB 轮转为 `control.old.log`） | 停止服务后删 |
| `logs\engine.log` | 控制台启动引擎时的 stdout 重定向 | 停止服务后删；引擎另在数据目录写一份同名日志 |
| `%LOCALAPPDATA%\TVBox for Windows\engine.log` | 引擎自身 Logger | 属用户数据，本次未动 |

### D. 文档

| 文件 | 读者 | 内容 |
|---|---|---|
| `README.md` | 接续开发者 | 总览、结构、构建、验证状态、清理记录、待办 |
| `PROJECT_STRUCTURE.md` | 接续开发者 | 本文件 |
| `FlyTV-Portable\使用说明.txt` | 使用者 | 启动、源管理、常见问题、安全提醒 |
| `FlyTV-Portable\README.md` | 维护者 | 架构、端口、接口全表、实现约束、排障 |
| `FlyTV-main\README.md` | 参考 | 上游官方说明（与 1.0.61 发布包不完全对应） |

## 4. 运行时依赖矩阵

| 进程 | 端口 | 启动者 | 依赖文件 | 对外 |
|---|---|---|---|---|
| `FlyControl` (javaw) | 9988，占用时 9988~9999 顺延 | 桌面快捷方式 / `启动.cmd` | `control\flytv-control.jar`、`libs\gson-*`、`control\web\*` | 127.0.0.1 |
| `dev.flytv.engine.Main` (javaw) | 9978 | 控制台 `startEngine()`（仅当探活失败） | `flytv-engine.jar`、`libs\*`、`web\*`、`jre\` | 127.0.0.1 |
| `host.Host` (javaw) | 9790 | 引擎遇到 jar 站点时 | `jar-host.jar`、`dex2jar\*`、`chmod.exe` | 127.0.0.1 |

关键路径：

- 桌面图标 → `FlyControl` → `/api/ping` 探活 → 绑定端口 → 拉起引擎 → 打开浏览器
- 浏览器 iframe → `9978/web?site=<entrySite>` → 官方前端直接调 `9978/api/*`
- 控制台所有源操作 → HTTP 转发到 `9978/api/config/*`；源列表实际存放在用户数据目录 `configs.json`
- 「生成 PC 可用源」→ 下载当前在线源 JSON → 并发直连探测采集站 → 写 `web\pc-sites.json` → 加入配置列表并切换 → 用引擎 `/api/home` 复核 → 剔除不合格站点并重写文件

## 5. 清理与恢复

本次共 9 项送入 Windows 回收站（可恢复），1 项归档未删。完整原因表见 `README.md` 第 7 节。

| 恢复需求 | 做法 |
|---|---|
| 恢复任一被清理文件 | 打开回收站，按原路径还原 |
| 恢复官方托盘启动器 `FlyTV.exe` | 回收站还原；或从 `reference\FlyTV-1.0.61-win.zip` 解压；或用 `FlyTV-main\launcher` 的 `go build -ldflags "-H windowsgui -s -w"` 重编 |
| 恢复内置源 / 直播数据 | 只剩 `.removed` 归档文件（回收站），**相关代码逻辑已删除**，恢复文件本身不会恢复功能 |
| 重新生成编译产物 | `control\build.cmd` |
| 重新生成精简源 | 控制台「源管理 → 生成 PC 可用源」 |
| 校验官方文件是否被篡改 | 用 `reference\FlyTV-1.0.61-win.zip` 内文件与 `FlyTV-Portable\` 对应文件比对哈希 |

## 6. 结构完整性自检

```bat
:: 必需文件是否齐全
for %F in ("D:\tvbox\FlyTV-Portable\flytv-engine.jar" "D:\tvbox\FlyTV-Portable\jar-host.jar" "D:\tvbox\FlyTV-Portable\control\flytv-control.jar" "D:\tvbox\FlyTV-Portable\web\index.html" "D:\tvbox\FlyTV-Portable\control\web\app.js") do @if not exist %F echo 缺失: %F

:: 服务是否齐全
curl -s http://127.0.0.1:9988/api/ping
curl -s http://127.0.0.1:9978/api/status
netstat -ano | findstr "9978 9988 9790"
```

文档与代码不一致时，以 `control\src\FlyControl.java` 和 `control\web\app.js` 为准，并同步更新 `FlyTV-Portable\README.md` 的接口表。
