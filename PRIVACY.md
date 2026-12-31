# YuanFTP 隐私政策 / Privacy Policy

生效日期 / Effective Date: 2026-12-29  
适用版本 / Applies to: YuanFTP 1.2.10 及后续官方版本  
官方主页 / Official Homepage: https://www.qianyujinyuan.top/

---

## 一、核心原则（简体中文）

YuanFTP 坚持「纯本地、零上报、零追踪」的隐私原则：

1. **无需注册与登录**：不收集姓名、手机号、邮箱或任何个人身份信息。
2. **零遥测与零广告**：不包含任何第三方统计 SDK、行为分析、错误/崩溃自动上报、广告 SDK 或后台静默联网功能。
3. **仅按你的指令联网**：
   - 仅在你主动点击连接、浏览或传输时，直接与你填写的 FTP / FTPS / SFTP / TFTP / S3 服务器建立点对点连接（不经过作者的服务器）。
   - 打开「设置」页或点击「检查更新」时，仅向 GitHub Releases（`https://api.github.com/repos/qianyu0620/yuanftp/releases/latest`）发起一次只读 `GET` 请求对比最新版本号（本地缓存 6 小时，零个人或设备数据上传），且**仅在设置页内提示**，不会在主界面弹窗打扰。
   - 应用内提供的个人主页（`https://www.qianyujinyuan.top/`）、GitHub 仓库（`https://github.com/qianyu0620/yuanftp`）与爱发电链接（`https://ifdian.net/a/qianyujinyuan`）仅在你主动点击时通过系统默认浏览器打开，软件本身不会自动请求这些链接。

---

## 二、本机保存的数据与存储位置

为实现书签记忆、密码安全保存、目录更新提醒与多窗格状态恢复，YuanFTP 仅在你的 Mac 本机保存以下数据，**不会上传至作者或任何第三方**：

| 数据类别 | 具体内容 | 本机存储位置 |
| --- | --- | --- |
| 服务器书签配置 | 站点名称、分组、协议、主机、端口、用户名、初始路径、编码与传输选项（**不含明文密码**） | `~/Library/Application Support/YuanFTP/profiles.json` |
| 加密凭据保险库 | 密码 / S3 Secret Access Key，使用 Apple CryptoKit **AES-256-GCM** 本机加密保存，文件权限为 `0600`（仅当前系统用户可读写） | `~/Library/Application Support/YuanFTP/credentials.enc`（密钥：`.vault.key`） |
| 目录更新快照 | 远端目录的文件名、大小、修改时间元数据（**不保存任何文件内容**），用于对比「自上次打开后新增/更新了什么」 | `~/Library/Application Support/YuanFTP/snapshots.json` |
| 文件夹更新订阅 | 你右键订阅的远端目录路径、服务器标识及最近检查计数（**不含文件内容**），用于每次连接后自动对比推送 | `~/Library/Application Support/YuanFTP/subscriptions.json` |
| 搜索索引与目录大小缓存 | 本地全盘及远端目录的文件路径/名称索引与文件夹总大小缓存（仅元数据，**不含文件内容**），用于加速全局搜索、断点续索与大小显示 | `~/Library/Application Support/YuanFTP/search_index/`、`local_folder_sizes.json` |
| 传输队列与日志历史 | 你发起过的传输任务记录与脱敏后的协议通信日志，跨重启保留直到你手动清除 | `~/Library/Application Support/YuanFTP/transfers_history.json`、`logs_history.json` |
| 软件偏好设置 | 界面语言、1–4 个本地打开的文件夹路径、最近访问路径、`.DS_Store` / `._*` 上传过滤开关、冲突策略、超时时间、布局模式等 | macOS `UserDefaults`（域 `com.yuanftp.macos`） |
| 临时预览与编辑文件 | 你主动双击预览/在线编辑远端文本或文档时下载的临时副本 | `$TMPDIR/YuanFTPPreview/` |

> 说明：密码在 FTP 通信日志中以 `PASS ******` 脱敏显示；传输队列与日志历史可随时在底部抽屉点击「清除已完成 / 清空全部 / 清空日志」手动清除。

---

## 三、本地文件访问与安全保护

- **按需访问**：仅读取或写入你在左侧本地文件窗格、系统文件选择对话框或拖拽操作中明确指定的文件夹与文件。
- **路径穿越防护**：下载远端文件/目录时自动拦截包含 `..`、`/`、`\` 或空字节的异常名称，确保文件只写入目标目录内。
- **上传编码与过滤可控**：上传文件名始终保持标准 UTF-8，不隐式转码；`.DS_Store` 与 `._*` 等 macOS 隐藏文件过滤可在设置中随时开启或关闭。

---

## 四、如何彻底删除你的本地数据

你可以随时自行彻底清除 YuanFTP 在本机保存的所有数据：

1. 在应用内右键删除单个书签（会同步删除对应加密凭据）；或在设置中关闭目录更新快照提醒。
2. 退出 YuanFTP 后，删除以下目录与偏好设置即可清空全部数据：
   ```bash
   rm -rf ~/Library/Application\ Support/YuanFTP
   rm -rf "$TMPDIR/YuanFTPPreview"
   defaults delete com.yuanftp.macos
   ```

---

## 五、政策更新与联系

如本政策后续随功能调整而更新，将随新版应用程序与官方主页同步发布。如有疑问，请访问作者主页：https://www.qianyujinyuan.top/ 。

---

## English Summary

YuanFTP is designed with a **local-only, zero-telemetry** architecture:

- **No Accounts, No Telemetry, No Ads**: No registration, no analytics, no crash reporting, and no background phone-home.
- **Direct Connections Only**: Network traffic goes solely to the FTP / FTPS / SFTP / TFTP / S3 servers you explicitly configure. Opening Settings or clicking "Check for Updates" sends a read-only `GET` request to `https://api.github.com/repos/qianyu0620/yuanftp/releases/latest` (cached 6 hours, zero personal/device data uploaded) and surfaces update notices inside Settings only. External links (`https://www.qianyujinyuan.top/`, `https://github.com/qianyu0620/yuanftp`, `https://ifdian.net/a/qianyujinyuan`) open in your default browser only when clicked.
- **Local-Only Storage**:
  - Bookmarks (no plaintext passwords): `~/Library/Application Support/YuanFTP/profiles.json`
  - Credentials (AES-256-GCM encrypted via Apple CryptoKit, `0600` permissions): `~/Library/Application Support/YuanFTP/credentials.enc` & `.vault.key`
  - Directory update snapshots (metadata only: name, size, timestamp — no file contents): `~/Library/Application Support/YuanFTP/snapshots.json`
  - Subscribed folders list (path, server key, and last check count — no file contents): `~/Library/Application Support/YuanFTP/subscriptions.json`
  - Search index & folder size cache (metadata only: paths, names, sizes — no file contents): `~/Library/Application Support/YuanFTP/search_index/`, `local_folder_sizes.json`
  - Preferences (language, 1–4 open local folder paths, recent folders, `.DS_Store`/._* filter toggle, conflict policy, timeout): macOS `UserDefaults` (`com.yuanftp.macos`)
  - Temporary preview/edit files: `$TMPDIR/YuanFTPPreview/`
- **Data Removal**: Delete bookmarks in-app or remove `~/Library/Application Support/YuanFTP`, `$TMPDIR/YuanFTPPreview`, and run `defaults delete com.yuanftp.macos`.
- **Contact**: https://www.qianyujinyuan.top/
