<div align="center">

<img src="docs/images/icon.png" width="96" height="96" alt="YuanFTP Icon" />

# YuanFTP

**专为 Apple Silicon 打造的原生高速多协议文件传输客户端**

*零注册 · 零遥测 · 双栏多窗格 · 自动编码与时区校准 · 订阅推送 · 全局模糊/拼音搜索*

<p>
  <a href="https://github.com/qianyu0620/yuanftp/releases">
    <img src="https://img.shields.io/badge/version-1.2.10-0071e3?style=flat-square" alt="Version 1.2.10" />
  </a>
  <img src="https://img.shields.io/badge/macOS-14.0%2B%20%7C%20Apple%20Silicon-111111?style=flat-square&logo=apple&logoColor=white" alt="macOS 14.0+ Apple Silicon" />
  <img src="https://img.shields.io/badge/Swift-5.10%2B-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 5.10+" />
  <img src="https://img.shields.io/badge/protocols-FTP%20%7C%20FTPS%20%7C%20SFTP%20%7C%20TFTP%20%7C%20S3-0ea5e9?style=flat-square" alt="Supported Protocols" />
  <img src="https://img.shields.io/badge/i18n-8%20Languages-8b5cf6?style=flat-square" alt="8 Languages" />
  <a href="LICENSE">
    <img src="https://img.shields.io/badge/license-MITNC--1.0-34c759?style=flat-square" alt="License MITNC-1.0" />
  </a>
  <a href="https://github.com/qianyu0620/yuanftp/stargazers">
    <img src="https://img.shields.io/github/stars/qianyu0620/yuanftp?style=flat-square&color=f59e0b" alt="GitHub Stars" />
  </a>
</p>

<p>
  <a href="#-产品宣传片">宣传视频</a> ·
  <a href="#-核心特性">核心特性</a> ·
  <a href="#-界面与功能预览">界面预览</a> ·
  <a href="#-快速开始">快速开始</a> ·
  <a href="#-架构与工作原理">架构设计</a> ·
  <a href="#-协议与编码矩阵">协议矩阵</a> ·
  <a href="#-快捷键与交互">快捷键</a> ·
  <a href="#-版本记录">版本记录</a> ·
  <a href="#-许可与声明">许可协议</a>
</p>

<img src="docs/images/preview-workbench.png" alt="YuanFTP 双栏多窗格主界面预览" width="96%" />

</div>

> [!IMPORTANT]
> **授权与隐私声明**：YuanFTP **无需注册登录即可使用全部功能**，零遥测、零广告、零云端上报。本项目采用 **MITNC-1.0（禁止二开与商用附加限制版）** 协议授权，仅限个人出于纯粹非商业目的正常使用，详情见 [`LICENSE`](LICENSE) 与 [`PRIVACY.md`](PRIVACY.md)。

---

## 🎬 产品宣传片

https://github.com/user-attachments/assets/baf6e165-cb06-44f8-97e9-964dd56c9528

<sub>60fps 高清宣传片（1080p · 原生渲染）：展示编码/时区自动校准、订阅目录主动推送、目录差异对比、直拖访达实体落盘、全局拼音秒搜与自定义 2–8 路多端点加速。如需原始高码率成片，可在 <a href="https://github.com/qianyu0620/yuanftp/releases/download/v1.2.5/YuanFTP-promo-60fps.mp4">Release v1.2.5 下载（17 MB）</a>。</sub>

---

## ✨ 核心特性

传统跨平台 FTP 工具通常依赖 JVM 或大型运行环境，启动慢、内存占用高，且面对国内/海外混合编码（GBK / UTF-8 / Big5 / Shift-JIS）及非标准 `LIST` 格式时容易乱码、时间偏移或断线卡死。

**YuanFTP** 基于 **SwiftUI + AppKit + POSIX/OpenSSL 3/libssh2** 原生构建，针对 Apple Silicon（M1 / M2 / M3 / M4）深度优化，打开安装包仅需约 **18 MB**，即开即用：

| 维度 | 核心能力 |
| --- | --- |
| ⚡ **原生轻量 · M 芯片适配** | 纯 `arm64` 原生编译，内置 `libssh2`、`OpenSSL 3` 动态库，无需 Java / Homebrew 等外部依赖 |
| 🧠 **字节级编码 & 时区自动校准** | 逐项保留原始 `rawNameBytes`；自动识别 UTF-8 / GB18030 / GBK / Big5 / Shift-JIS / EUC-KR / Windows-1252，混合编码目录共存不乱码；基于 `MDTM` 自动校准远端时区并转换为 Mac 本机时间 |
| 🔔 **目录变动提醒 & 订阅推送** | 每次打开目录自动对比快照，高亮 `新增` / `更新` 与子目录更新数；右键「订阅文件夹更新」后，每次连接服务器后台自动对比并推送变更明细，支持一键下载与代次防覆盖基线刷新 |
| 🪟 **双栏多窗格 · 拖放直达访达** | 本机与远端均支持 **1–4 个并列窗格**并记忆路径；支持本机 ↔ 远端双向拖放上传/下载，以及**直接拖入 macOS 访达（Finder）** 实体文件落盘 |
| 🔍 **全盘 & 远端全局模糊/拼音搜索** | 本地 `YFL4` 零拷贝 `mmap` 索引（C 并行 `getattrlistbulk` + `FSEvents` O(1) 增量同步 + Spotlight 回退）与独立设置开关；远端支持断点续索、递归文件夹总大小缓存、**当前目录优先排序**及离线汉字拼音首字母/模糊匹配 |
| 🚀 **多端点加速 & 自适应并发** | 大文件支持多端点分片并行下载（2–8 路）与断点续传；远端索引提供「自动识别最大化并发」与「手动指定（1–12 路）」互斥模式，自动匹配服务器并发上限并清晰提示 |
| 🔄 **断线自动回连 & 前台优先** | 遭遇服务器空闲踢出（`421`）或挂起状态（`451`）自动重连并重试；前台浏览目录或传输时自动让出后台索引槽位，杜绝卡死 |
| 🌍 **8 国语言 · 纯净无打扰** | 支持跟随系统、简体中文、繁體中文、English、日本語、한국어、Deutsch、Français、Español；内置 `.DS_Store` / `._*` 上传过滤开关、悬停即停提示，以及**仅在设置页内提示**的 GitHub Releases 版本检测 |

---

## 🎨 界面与功能预览

<table>
  <tr>
    <th width="50%">订阅文件夹更新推送 &amp; 新建连接</th>
    <th width="50%">全局模糊/拼音搜索 &amp; 偏好设置</th>
  </tr>
  <tr>
    <td><img src="docs/images/preview-features.png" alt="订阅文件夹更新推送与新建连接界面预览" width="100%" /></td>
    <td><img src="docs/images/preview-search-settings.png" alt="全局模糊拼音搜索与偏好设置界面预览" width="100%" /></td>
  </tr>
  <tr>
    <td><sub>左：连接后自动后台对比已订阅目录，支持混合编码同名文件独立基线与一键下载更新。<br />右：5 大协议统一入口，表单字段提供 <code>?</code> 悬停示例提示，凭据 AES-256-GCM 加密保存。</sub></td>
    <td><sub>左：当前目录优先 + 拼音/模糊全局检索，显示服务器并发上限匹配状态与断点续索缓存。<br />右：8 国语言切换、上传隐藏文件过滤、自适应/手动索引并发、图文手册与协议声明。</sub></td>
  </tr>
</table>

<details>
<summary><strong>📸 主工作台完整细节（点击展开）</strong></summary>

<br />

<img src="docs/images/preview-workbench.png" alt="YuanFTP 主工作台预览" width="94%" />

- 左侧栏集中管理已保存站点与快捷入口，可自由折叠动画流畅不闪烁。
- 左栏支持 `① Downloads`、`② Projects` 等 1–4 个本地窗格并排开启，提供「是否显示隐藏文件」眼睛勾选切换。
- 右栏顶部自动呈现橙色**订阅推送条**与绿色**当前目录变动条**，底部状态栏实时显示识别编码、列表格式、时区校准与并发状态。
- 底部可拖拽调整高度的**传输队列 / 通信日志**抽屉，历史记录跨重启保留，支持单条删除、清除已完成及一键清空。

</details>

> <sub>说明：上述界面预览图均使用虚构演示站点与示例数据渲染，不包含任何真实服务器地址、账号信息或用户文件。</sub>

---

## 🚀 快速开始

### 系统要求

- **芯片**：Apple Silicon（M1 / M2 / M3 / M4 系列）
- **系统**：macOS 14.0（Sonoma）及更高版本
- **依赖**：无（DMG / `.app` 已内置 `libssh2` 与 `OpenSSL 3` 动态库）

### 方式一：通过 DMG 安装（推荐）

1. 前往 [Releases 页面](https://github.com/qianyu0620/yuanftp/releases) 下载最新 `YuanFTP-<version>-arm64.dmg`。
2. 双击打开 DMG，将 **`YuanFTP.app`** 拖入 **`Applications`（应用程序）** 文件夹。
3. 从「应用程序」或启动台打开即可直接使用。

> [!TIP]
> **首次打开提示说明（本地 ad-hoc 签名，未购买 Apple Developer ID 公证）**  
> 若 macOS 弹出「无法验证开发者」或「已损坏，无法打开」：
> - **图形界面**：右键点击 `YuanFTP.app` → **「打开」**，或在「系统设置 → 隐私与安全性」中点击 **「仍要打开」**。
> - **终端一行解决**：
>   ```bash
>   xattr -cr /Applications/YuanFTP.app
>   ```

### 方式二：从源码编译运行

确保已安装 Xcode Command Line Tools 与 Homebrew：

```bash
# 1. 安装底层依赖（仅编译时需要）
brew install libssh2 openssl@3

# 2. 克隆仓库并运行测试
git clone https://github.com/qianyu0620/yuanftp.git
cd yuanftp
swift test

# 3. 打包独立可分发的 YuanFTP.app 与 arm64 DMG
./scripts/package_app.sh      # 输出至 dist/YuanFTP.app
./scripts/package_dmg.sh      # 输出至 dist/YuanFTP-<version>-arm64.dmg + .sha256
```

---

## 🧠 架构与工作原理

```mermaid
flowchart LR
    subgraph UI["YuanFTPApp (SwiftUI + AppKit)"]
        MW["MainWindowView<br/>统一工具栏 · 侧边栏 · 抽屉"]
        LP["LocalPaneView<br/>1–4 本地窗格 · 访达拖拽"]
        RP["RemotePaneView<br/>1–4 远端窗格 · 订阅/变动横幅"]
        GS["GlobalSearchWindow<br/>全局模糊 / 拼音搜索"]
        SET["Settings / Guide / Legal<br/>8 语言 · 图文手册 · MITNC-1.0"]
    end

    subgraph Core["YuanFTPCore"]
        DET["Detection<br/>EncodingDetector · ListingParser<br/>TimeCalibrator · FuzzyMatcher"]
        PRO["Protocols<br/>FTP / FTPS · SFTP · TFTP · S3<br/>MultiEndpointDownloader"]
        SNAP["Snapshot<br/>DirectorySnapshotStore<br/>FolderSubscriptionStore"]
        STO["Storage<br/>CredentialVault · Local/Remote Index<br/>TransferHistory · AppSettings"]
    end

    subgraph Native["CShim + 内嵌原生库"]
        CS["POSIX Socket / TLS Stream<br/>libssh2 · OpenSSL 3 · libz"]
    end

    UI --> Core
    PRO --> CS
    PRO --> DET
    RP --> SNAP
    GS --> STO
    SET --> STO
```

### 目录结构

```text
YuanFTP/
├── Package.swift                      # Swift Package Manager 配置（macOS 14+, Swift 5.10）
├── Sources/
│   ├── CShim/                         # C 桥接层（socket / libssh2 / OpenSSL 3）
│   ├── YuanFTPCore/
│   │   ├── Detection/                 # 编码探测、多格式目录解析、MDTM 时区校准、模糊/拼音匹配
│   │   ├── Models/                    # 连接配置、远端条目（含字节指纹 ID）、传输任务、日志
│   │   ├── Protocols/                 # FTP/FTPS、SFTP、TFTP、S3 引擎、多端点分片下载与并发探测
│   │   ├── Snapshot/                  # 目录快照对比与文件夹订阅持久化（代次防覆盖写盘）
│   │   └── Storage/                   # AES-GCM 凭据库、YFL4 mmap 本地索引、远端断点索引、8 语言包
│   └── YuanFTPApp/
│       ├── ViewModels/                # 多窗格工作区状态机与远端会话调度
│       └── Views/                     # 双栏界面、拖放载荷、订阅推送、全局搜索、设置与图文手册
├── Tests/YuanFTPTests/                # 128 项单元测试、并发模拟与回环协议集成测试（FTP / S3 / TFTP）
├── scripts/                           # 应用图标生成、app bundle 打包与 DMG 构建脚本
├── docs/images/                       # 图标与 README 界面预览图
├── LICENSE                            # MITNC-1.0（禁止二开与商用附加限制版）
├── PRIVACY.md                         # 隐私政策与本机数据清理指南
└── THIRD_PARTY_NOTICES.md             # OpenSSL 3 / libssh2 第三方开源声明
```

---

## 🔌 协议与编码矩阵

### 支持协议

| 协议 | 目录浏览 | 断点续传 | 多端点并行下载 | 自动重连 | 文件夹大小 / 索引 | 备注 |
| --- | :---: | :---: | :---: | :---: | :---: | --- |
| **FTP** | ✅ | ✅ | ✅ | ✅ | ✅ | 支持 `MLSD` / Unix `ls -l` / Windows IIS / Huawei VRP / `EPLF`，`EPSV`/`PASV` 自动修正内网 IP |
| **FTPS (Explicit)** | ✅ | ✅ | ✅ | ✅ | ✅ | `AUTH TLS` / `AUTH SSL` + `PBSZ 0` + `PROT P` 数据通道加密，可选信任自签证书 |
| **FTPS (Implicit)** | ✅ | ✅ | ✅ | ✅ | ✅ | 隐式 TLS 加密端口（默认 `990`） |
| **SFTP** | ✅ | ✅ | ✅ | ✅ | ✅ | 基于原生 `libssh2` + `OpenSSL 3` 加密传输 |
| **TFTP** | — | — | — | — | — | 轻量直传（指定远端文件名拉取 / 推送） |
| **S3 Compatible** | ✅ | ✅ | ✅ | ✅ | ✅ | AWS SigV4 签名，支持 `ListObjectsV2` 批量高速建索与 Range 并行拉取 |

### 自动识别编码与目录格式

- **编码探测**：`UTF-8`、`GB18030 / GBK`、`Big5`、`Shift-JIS`、`EUC-KR`、`Windows-1252`，自动拦截 2 字节 UTF-8 碰撞造成的中文误判，支持混合编码目录（GBK + UTF-8 同目录共存甚至同名文件独立跟踪）。
- **上传编码**：支持「匹配当前服务器编码」与「仅 UTF-8」策略，并在传输中对齐编码展示。
- **格式兼容**：`MLSD`（RFC 3659）、`Unix ls -l`、`Windows IIS/MS-DOS`、`Huawei VRP`、`EPLF`、`SFTP`、`S3 ListObjectsV2`。

---

## ⌨️ 快捷键与交互

| 快捷键 / 操作 | 功能说明 |
| --- | --- |
| <kbd>⌘</kbd> + <kbd>N</kbd> | 新建服务器连接 |
| <kbd>⌘</kbd> + <kbd>⇧</kbd> + <kbd>N</kbd> | 新建独立 YuanFTP 工作窗口 |
| <kbd>⌘</kbd> + <kbd>R</kbd> | 刷新当前远端目录 |
| <kbd>⌘</kbd> + <kbd>⇧</kbd> + <kbd>F</kbd> | 打开全局模糊 / 拼音搜索（已连接搜远端，未连接搜本机） |
| 右键远端文件夹 → **订阅文件夹更新** | 每次连接服务器时在后台自动对比快照并推送更新 |
| 本地 ↔ 远端 **拖拽** | 直接上传 / 下载，支持拖入指定子文件夹 |
| 远端 → **macOS 访达（Finder）拖拽** | 通过原生文件承诺直接将远端文件下载到访达当前目录 |
| 双击远端文本文件 | 临时下载并内置编码识别在线编辑，保存后自动回传覆盖 |
| 悬停任意工具栏图标 / `?` 图标 | 持续显示中文/多语言功能名称与填写示例（拖拽时自动静音防遮挡） |

---

## 🔒 本地存储与隐私安全

YuanFTP 坚持「**纯本地、零上报、零追踪**」原则，所有数据仅存储在你的 Mac 本机；仅在打开「设置」页或点击「检查更新」时向 GitHub Releases（`api.github.com/repos/qianyu0620/yuanftp/releases/latest`）发起只读版本比对（本地缓存 6 小时、不上传任何个人或设备数据，且仅在设置页内提醒）。详见 [`PRIVACY.md`](PRIVACY.md)：

| 数据项 | 内容说明 | 本机位置 |
| --- | --- | --- |
| 站点书签 | 名称、协议、地址、端口、用户名、编码（不含明文密码） | `~/Library/Application Support/YuanFTP/profiles.json` |
| 加密凭据 | 密码 / S3 Secret（`AES-256-GCM` 加密，`0600` 权限） | `~/Library/Application Support/YuanFTP/credentials.enc` + `.vault.key` |
| 快照与订阅 | 目录元数据（文件名、大小、时间戳、字节指纹）与订阅列表 | `snapshots.json`、`subscriptions.json` |
| 搜索与大小缓存 | 本地 `YFL4` 零拷贝 `mmap` 索引、远端 `YRI2` 紧凑二进制断点索引、文件夹大小缓存 | `search_index/`、`local_folder_sizes.json` |
| 传输与日志历史 | 任务记录与脱敏日志（`PASS ******`），可随时手动清空 | `transfers_history.json`、`logs_history.json` |

---

## 📋 版本记录

<details>
<summary><strong>点击展开历史版本更新日志（v1.2.10 → v1.0.x）</strong></summary>

| 版本 | 核心更新内容 |
| --- | --- |
| **v1.2.10** | 彻底升级**同服多连接池、零 CoW 二进制索引引擎 `YRI2`、前台优先调度与默认关闭自动索引**：① `WorkspaceRegistry` 升级为多连接池 + 主机串行建连闸门 + 握手/回收全链路追踪 + 同服唯一索引/订阅/自动扫描拥有者，精确识别 `421` / 并发会话上限错误（如 2 会话/IP 限流），`MultiEndpointDownloader` 改为顺序建连并支持单独立通道优雅退化，修复传输期间误抢占 `transferWorkerClient` / `finderExportWorkerClient` 与重连先断后连；② 远端索引迁移至紧凑二进制 **`YRI2` + `.meta.json`**（`174 MB` 旧 JSON 自动瘦身为 `33 MB`，完成态清空已访列表使 `.meta.json` 瘦身至 `< 1 KB`），并改为引用类型 `ServerIndexState` + **$O(\text{depth})$ 增量目录大小汇总** + `visibleFolderSizes` 可见目录查询（彻底消除 CoW 整表复制与 `flushAsync` 死循环）；③ 修复悬停提示 `_CGSFindWindow` IPC 卡顿、支持多行 `?` 提示；④ **新装默认关闭**远程/本地自动索引（启动不挂全盘 `FSEvents`、不预 `mmap` 大缓存，支持 `pread` 轻量读头与陈旧 `.tmp.*` 清理），并在设置与全局搜索处新增 8 语言 `?` 权限与运行内存说明（`128/128` 测试通过，0 Swift 警告）。 |
| **v1.2.9** | 大幅优化**单连接（1-slot）服务器在后台索引时的前台开文件夹速度**：新增 `listDirectoryForSharedIndex` 共享通道优雅取消（`450ms` 缓冲窗口 + `50ms` poll 切片），常规目录列表平滑收尾并直接复用已认证热连接，彻底消除取消索引即断线重连与 `421` 限连风暴；卡死目录（`> 450ms`）仍迅速中断且重连不再无效 `CWD` 回索引旧路径；移除 `@MainActor` 上的同步索引写盘、`stats()` 与 `folderSizes()` 阻塞，改为后台异步与内存直读；共享单通道增加 `35ms` 呼吸间隙、记住 1-slot 主机跳过重复探测，并在退出时通过 `flushAllPendingSaves()` 后台落盘（`89/89` 测试通过，0 Swift 警告）。 |
| **v1.2.8** | 全面重构订阅文件夹更新检查引擎为 **`SubscriptionScanner`**：修复同会话二次检查吞掉更新的 `DirectorySnapshot??` 基线漏洞、后台索引/静默轮询覆盖订阅未读快照、ASCII 子目录重置已确认编码（如 GBK）会话、以及目录尾随空格被裁切与 MLSD 软链目录漏扫问题；引入**严格单连接逐个检查（FTP/FTPS 优先单连接顺序扫 + 同 IP 多账号串行 + 会话级 1-slot 主机记忆）+ 先 `disconnect` 再重连 + Stage 2 单连接串行补扫**，任意子目录失败或超限均标为「未完整检查」且准确区分 `421` 连接受限与 `550` 目录缺失；默认深度 `64 层 / 10,000 目录`；在线/离线主界面与铃铛弹窗**常驻显示「暂无更新」绿色核对横幅、逐个检查实时进度行、排队状态及子目录「进入查看」直达按钮**（`87/87` 测试通过，0 Swift 警告）。 |
| **v1.2.7** | 统一并拆分**「本文件夹搜索」**（`🔍`）与**「全局搜索」**（原生 `🔍` 紧贴 `全` 字图标，与 `+`/`⋯` 线宽视觉完全一致）及智能顶栏搜索菜单；顶部工具栏新增**「已订阅文件夹」铃铛按钮**（支持跨站点管理与一键连接跳转、未读更新橙色角标）；修复订阅父文件夹无法在父级感知深层子目录更新的问题（强制递归补建子目录基线、`depth ≥ 6 / 512` 目录上限、后台扫描不覆盖订阅未读与角标）；新增**「打开软件时自动刷新全部已订阅文件夹的更新数据」**设置开关（仅启动时拉取一次，无定时轮询，`78/78` 测试通过）。 |
| **v1.2.6** | 全新重构本地文件索引与缓存引擎（**`YFL4`**：C 层并行 `getattrlistbulk(2)` 抓取 + `IOPOL_THROTTLE` 低优先级 I/O + 零拷贝 `mmap` 二进制缓存 `local_index_v4.bin` + O(1) 增量 delta 覆盖层），并在**设置页新增独立的「本地文件索引与缓存」开关与管理区**（后台自动建立开关、实时进度、一键重建与清除缓存），冷启动加载 `< 0.03 ms`、10 万项检索 `< 8 ms`、零主线程卡顿（`76/76` 测试通过）。 |
| **v1.2.5** | 新增**仅限设置页内提醒**的 GitHub Releases 自动版本检测（数据源：`qianyu0620/yuanftp`），支持 6 小时本地缓存、手动「检查更新」、语义版本比较、落后时一键下载新版 DMG 或跳转 Release 详情，并同步 8 国语言与隐私政策说明（`74/74` 测试通过）。 |
| **v1.2.4** | 修复混合编码（GBK + UTF-8）同名文件导致快照基线被覆盖、「已知晓」后重连反复弹出更新推送的问题；引入 `rawNameBytes` 字节指纹 ID 与 `mutationGeneration` 代次防覆盖落盘；完善绿/橙横幅与多窗格「已知晓」跨入口同步、重复建连守卫及后台 worker 种子继承（`72/72` 测试通过）。 |
| **v1.2.3** | 新增远端索引并发模式（**自动识别最大化并发** vs **手动 1–12 路**互斥开关），支持探测远端并发上限并在 UI 明确提示速度受服务器限制；增加前台操作主动让渡索引逻辑。 |
| **v1.2.2** | 全面代码审计与性能优化：零分配 ASCII 模糊评分与深度排序、符号链接循环防护、拖拽防误触、底部抽屉可拖拽调节高度、窄窗格布局加固及死代码清理。 |
| **v1.2.1** | 正式切换为 **MITNC-1.0（禁止二开与商用附加限制版）** 协议并同步 8 语言许可文本与打包声明。 |
| **v1.2.0** | 新增**订阅文件夹更新推送**（连接即在后台对比并推送新增/更新/删除明细）与设置内 4 标签页**图文并茂快速入门手册**。 |
| **v1.1.8** | 主界面精简为 macOS Finder 极简风格：`.DS_Store` / `._*` 过滤移入设置、「是否显示隐藏文件」眼睛勾选切换、修复窄屏面包屑截断与 `+` 快捷选单。 |
| **v1.1.x** | 1–4 双侧多窗格与记忆恢复、全局模糊/拼音搜索、断点续索、递归文件夹大小缓存、`YFL3` 全盘索引与 `FSEvents` 实时更新、多端点并行下载、拖拽导出至访达、8 语言国际化、自动回连（`421`/`451`）、悬停常驻提示。 |
| **v1.0.x** | 首个原生 Apple Silicon 版本发布：FTP/FTPS/SFTP/TFTP/S3 核心引擎、字节级编码与 `MDTM` 时区自动校准、目录更新快照提醒、AES-256-GCM 凭据库与 DMG 打包分发。 |

</details>

---

## 📜 许可与声明

- **软件许可协议**：本项目采用 **MITNC-1.0（MIT Non-Commercial License 1.0）— 禁止二开与商用附加限制版**（详见 [`LICENSE`](LICENSE)）。
  - ✅ 允许个人用户出于纯粹非商业目的下载、安装并运行未经修改的官方版本。
  - ❌ 严禁二次开发、修改、反编译、逆向工程、套壳包装或制作衍生版本。
  - ❌ 严禁任何商业使用、付费分发、捆绑销售或直接/间接盈利变现。
  - ❌ 严禁删除或篡改版权声明、协议文本、品牌名称及官方链接。
- **第三方开源组件**：应用包内嵌的 `OpenSSL 3`（Apache-2.0）与 `libssh2`（BSD-3-Clause）受其各自原始许可证约束，详见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)。
- **隐私政策**：详见 [`PRIVACY.md`](PRIVACY.md)。
- **官方主页**：[https://www.qianyujinyuan.top/](https://www.qianyujinyuan.top/)

### ☕ 请作者喝一杯咖啡

如果 YuanFTP 帮你省下了时间、觉得体验不错，欢迎自愿请作者喝一杯咖啡（注：赞助属完全自愿赞赏行为，不构成商业授权或二次开发授权）：

<a href="https://ifdian.net/a/qianyujinyuan">
  <img src="https://img.shields.io/badge/爱发电-请我喝一杯咖啡-946ce6?style=for-the-badge&logo=buymeacoffee&logoColor=white" alt="爱发电赞助" />
</a>

<div align="center">
  <br />
  <sub>Made with ❤️ for Apple Silicon · 如果这个项目对你有帮助，欢迎点个 ⭐ Star 支持一下！</sub>
</div>
