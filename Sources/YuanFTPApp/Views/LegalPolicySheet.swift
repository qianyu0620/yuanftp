import SwiftUI
import YuanFTPCore

enum LegalPolicyTab: String, CaseIterable, Identifiable {
    case license
    case privacy
    case thirdParty

    var id: String { rawValue }
}

struct LegalPolicySheet: View {
    @ObservedObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: LegalPolicyTab

    init(settings: AppSettings, initialTab: LegalPolicyTab = .license) {
        self.settings = settings
        _selectedTab = State(initialValue: initialTab)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                HStack {
                    Text(settings.t("legal.sheetTitle"))
                        .font(.title3.weight(.semibold))
                    Spacer()
                }
                Picker("", selection: $selectedTab) {
                    Text(settings.t("legal.tab.license")).tag(LegalPolicyTab.license)
                    Text(settings.t("legal.tab.privacy")).tag(LegalPolicyTab.privacy)
                    Text(settings.t("legal.tab.thirdParty")).tag(LegalPolicyTab.thirdParty)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 12)

            Divider()

            ScrollView {
                Text(policyContent(for: selectedTab, language: settings.resolvedLanguage))
                    .font(.callout)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
            }
            .background(Color(nsColor: .textBackgroundColor))

            Divider()

            HStack {
                Link(settings.t("legal.officialSite"), destination: URL(string: "https://www.qianyujinyuan.top/")!)
                    .font(.caption)
                Spacer()
                Button(settings.t("common.close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 520, idealWidth: 620, maxWidth: 760, minHeight: 420, idealHeight: 520, maxHeight: 680)
    }

    private func policyContent(for tab: LegalPolicyTab, language: AppLanguage) -> String {
        switch (tab, language) {
        case (.license, .zhHans):
            return Self.licenseZhHans
        case (.license, .zhHant):
            return Self.licenseZhHant
        case (.license, _):
            return Self.licenseEn
        case (.privacy, .zhHans):
            return Self.privacyZhHans
        case (.privacy, .zhHant):
            return Self.privacyZhHant
        case (.privacy, _):
            return Self.privacyEn
        case (.thirdParty, .zhHans), (.thirdParty, .zhHant):
            return Self.thirdPartyZh
        case (.thirdParty, _):
            return Self.thirdPartyEn
        }
    }

    private static let licenseZhHans = """
    YuanFTP 软件许可协议 — MITNC-1.0（禁止二开与商用附加限制版）
    版权所有 © 2026 qianyujinyuan (https://www.qianyujinyuan.top/)。保留所有权利。
    生效日期：2026-12-31 · 适用版本：1.2.10 及后续官方版本

    一、协议基础与附加限制
    YuanFTP 采用 MITNC-1.0（MIT Non-Commercial License 1.0）协议授权，并附加版权所有人明确声明的「禁止二次开发（No Derivative Works）」与「禁止商用（No Commercial Use）」强制限制条款。如通用 MITNC-1.0 条款与本附加限制存在冲突，一律以本附加限制条款为准。

    二、允许的非商业使用范围
    在完整保留版权声明、MITNC-1.0 协议标识与本许可文本的前提下，免费授予个人用户一项非独占、不可转让、可撤销的有限许可：
    • 仅允许出于纯粹非商业目的下载、安装并运行未经修改的 YuanFTP 官方版本。
    • 仅允许将本软件用于合法、日常的文件传输业务（FTP / FTPS / SFTP / TFTP / S3）。

    三、严格禁止的行为（禁止二开 · 禁止商用）
    在未取得作者事前书面明确授权的情况下，严禁任何个人、团队、组织或机构实施以下行为：
    1. 禁止二次开发与修改：不得修改、改编、合并、派生、翻译、反编译、反汇编、逆向工程、套壳包装，或基于本软件开发任何衍生作品、二次开发版本、分支或魔改版。
    2. 禁止商用与盈利变现：不得将本软件用于任何商业目的、企业商业运营、商业生产环境或有偿服务；不得出售、出租、出借、转授权、收费分发，不得捆绑进商业产品、付费课程或付费工具包，亦不得通过广告或其他方式获取任何直接或间接商业利益。
    3. 禁止去标识与篡改分发：不得删除、隐藏、替换或篡改版权声明、MITNC-1.0 协议文本、品牌名称（YuanFTP）、作者主页、赞助链接或隐私政策。如需分享推荐，请直接提供官方主页链接：https://www.qianyujinyuan.top/ 。

    四、自愿赞助说明
    通过爱发电（https://ifdian.net/a/qianyujinyuan）请作者喝一杯咖啡属于完全自愿的赞赏行为，不构成商业授权，不赋予任何二次开发、修改、商用或再分发权利。

    五、MITNC-1.0 免责声明（AS IS）
    本软件按“现状”（AS IS）提供，不附带任何明示或默示担保。在适用法律允许的最大范围内，作者不对因使用或无法使用本软件（包括网络中断、远端服务器异常、误操作删除或传输错误）导致的任何索赔、损害或其他责任承担责任。

    六、第三方组件
    应用包内嵌的 OpenSSL 3 与 libssh2 动态库仍分别受其各自原始开源许可证约束（详见“第三方开源声明”），不改变 YuanFTP 主程序的 MITNC-1.0（禁止二开与商用）授权属性。
    """

    private static let licenseZhHant = """
    YuanFTP 軟體授權協議 — MITNC-1.0（禁止二開與商用附加限制版）
    版權所有 © 2026 qianyujinyuan (https://www.qianyujinyuan.top/)。保留所有權利。
    生效日期：2026-12-31 · 適用版本：1.2.10 及後續官方版本

    一、協議基礎與附加限制
    YuanFTP 採用 MITNC-1.0（MIT Non-Commercial License 1.0）協議授權，並附加「禁止二次開發（No Derivative Works）」與「禁止商用（No Commercial Use）」強制限制條款。如有衝突，以本附加限制條款為準。

    二、允許的非商業使用範圍
    • 在保留版權聲明與 MITNC-1.0 協議文本的前提下，僅允許個人出於純粹非商業目的下載、安裝並執行未經修改的 YuanFTP 官方版本。
    • 僅允許將本軟體用於合法、正常的檔案傳輸用途（FTP / FTPS / SFTP / TFTP / S3）。

    三、嚴格禁止的行為（禁止二開 · 禁止商用）
    1. 禁止二次開發與修改：不得修改、改編、合併、派生、翻譯、反編譯、反組譯、逆向工程，或基於本軟體開發任何衍生作品或修改版本。
    2. 禁止商用與營利變現：不得用於任何商業目的、企業商業營運或有償服務；不得販售、出租、轉授權、收費散佈、捆綁商業產品或透過廣告獲取任何直接或間接商業利益。
    3. 禁止去識別與竄改分發：不得移除或竄改版權聲明、MITNC-1.0 條款、品牌標識、作者主頁、贊助連結或隱私權政策。分享請直接提供官方主頁：https://www.qianyujinyuan.top/ 。

    四、自願贊助說明
    透過愛發電（https://ifdian.net/a/qianyujinyuan）贊助屬完全自願行為，不賦予任何二開、修改或商業使用權利。

    五、MITNC-1.0 免責聲明（AS IS）
    本軟體依「現狀」（AS IS）提供，不附帶任何明示或默示擔保。作者不對因使用或無法使用本軟體所生之任何損失負責。
    """

    private static let licenseEn = """
    YuanFTP Software License — MITNC-1.0 (No-Derivatives & Non-Commercial Edition)
    Copyright © 2026 qianyujinyuan (https://www.qianyujinyuan.top/). All Rights Reserved.
    Effective Date: 2026-12-31 · Version: 1.2.10 and subsequent official releases

    1. License Basis & Additional Restrictions
    YuanFTP is licensed under MITNC-1.0 (MIT Non-Commercial License 1.0) with explicit additional No-Derivative-Works and No-Commercial-Use restrictions. If generic MITNC-1.0 terms conflict with these restrictions, these additional restrictions prevail.

    2. Permitted Non-Commercial Use
    Subject to keeping the copyright notice and this license intact, you are granted a free, non-exclusive, non-transferable, revocable license solely to download, install, and run the unmodified official YuanFTP release for lawful, strictly non-commercial file transfer use (FTP / FTPS / SFTP / TFTP / S3).

    3. Strict Prohibitions (No Derivatives · No Commercial Use)
    Without prior written authorization from qianyujinyuan, you are STRICTLY PROHIBITED from:
    • No Derivative Works or Modification: Modifying, adapting, merging, translating, decompiling, disassembling, reverse engineering, repackaging, or creating derivative builds/second-development forks of YuanFTP.
    • No Commercial Use or Monetization: Using YuanFTP for any commercial purpose, business operation, or paid service; selling, renting, leasing, sublicensing, charging for access/distribution, bundling into commercial products/courses, monetizing with ads, or generating any direct or indirect commercial benefit.
    • No Tampering or Unauthorized Redistribution: Removing or altering copyright notices, MITNC-1.0 terms, branding ("YuanFTP"), official links, sponsorship links, or privacy policy. Share only via https://www.qianyujinyuan.top/ .

    4. Voluntary Sponsorship
    Optional tips via https://ifdian.net/a/qianyujinyuan are purely voluntary goodwill support and grant no modification, derivative-work, commercial, or redistribution rights.

    5. MITNC-1.0 Disclaimer ("AS IS")
    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY ARISING FROM USE OF THE SOFTWARE.

    6. Third-Party Components
    Bundled dynamic libraries (OpenSSL 3 under Apache-2.0 and libssh2 under BSD-3-Clause) remain governed by their own licenses (see Third-Party Notices) and do not alter YuanFTP's MITNC-1.0 (No-Derivatives & Non-Commercial) terms.
    """

    private static let privacyZhHans = """
    YuanFTP 隐私政策
    生效日期：2026-12-29 · 官方主页：https://www.qianyujinyuan.top/

    一、核心原则
    • 无需注册与登录：不收集姓名、手机号、邮箱或任何个人身份信息。
    • 零遥测、零统计、零广告：不包含任何第三方统计 SDK、行为追踪、崩溃自动上报或后台静默联网逻辑。
    • 仅按指令联网：仅在你主动连接/传输时与目标 FTP / FTPS / SFTP / TFTP / S3 服务器直接通信（不经过作者服务器）。当你打开「设置」页或点击「检查更新」时，软件会向 GitHub Releases（api.github.com/repos/qianyu0620/yuanftp/releases/latest）发送一次只读 GET 请求对比版本号（不上传任何个人或设备数据，本地缓存 6 小时），仅在设置页内提示更新。主页、GitHub 与爱发电外链仅在你主动点击时由系统浏览器打开。

    二、本机存储的数据与位置（绝不上传）
    • 服务器书签配置（不含明文密码）：
      ~/Library/Application Support/YuanFTP/profiles.json
    • 加密凭据保险库（密码 / S3 Secret Key，使用 Apple CryptoKit AES-256-GCM 加密，0600 权限）：
      ~/Library/Application Support/YuanFTP/credentials.enc（密钥：.vault.key）
    • 目录更新快照（仅文件名、大小、修改时间元数据，不含文件内容）：
      ~/Library/Application Support/YuanFTP/snapshots.json
    • 文件夹更新订阅（仅路径、服务器标识及最近检查计数，不含文件内容）：
      ~/Library/Application Support/YuanFTP/subscriptions.json
    • 搜索索引与目录大小缓存（仅路径、名称、大小元数据，不含文件内容，用于全局搜索与断点续索）：
      ~/Library/Application Support/YuanFTP/search_index/、local_folder_sizes.json
    • 传输队列与日志历史（跨重启保留，可在底部抽屉手动清除）：
      ~/Library/Application Support/YuanFTP/transfers_history.json、logs_history.json
    • 软件偏好设置（语言、1–4 个本地打开路径、最近目录、.DS_Store / ._* 过滤开关、超时等）：
      macOS UserDefaults（com.yuanftp.macos）
    • 临时预览与编辑文件：
      $TMPDIR/YuanFTPPreview/

    注：FTP 登录密码在日志中自动脱敏为 PASS ******；历史记录绝不上传。

    三、本地文件访问与安全
    仅访问你主动浏览、选择或拖拽的文件与文件夹；下载时内置路径穿越防护（拦截 .. / 分隔符 / 空字节）；上传文件名始终保持标准 UTF-8；.DS_Store 与 ._* 过滤可在设置中自由开关。

    四、数据删除
    退出软件后删除 ~/Library/Application Support/YuanFTP、$TMPDIR/YuanFTPPreview，并执行 defaults delete com.yuanftp.macos，即可彻底清除所有本机数据。
    """

    private static let privacyZhHant = """
    YuanFTP 隱私權政策
    生效日期：2026-12-29 · 官方主頁：https://www.qianyujinyuan.top/

    一、核心原則
    • 無需註冊與登入，不收集任何個人身分資訊。
    • 零遙測、零統計、零廣告，無任何背景靜默回傳。
    • 僅在你主動操作時直接連線至目標 FTP / FTPS / SFTP / TFTP / S3 伺服器，不經過作者伺服器。開啟「設定」頁或點擊「檢查更新」時，會向 GitHub Releases（api.github.com/repos/qianyu0620/yuanftp/releases/latest）發送唯讀 GET 請求比對版本號（不上傳任何個人資料，本地快取 6 小時），僅於設定頁內提醒。

    二、本機儲存資料與位置（絕不上傳）
    • 伺服器書籤（不含明文密碼）：~/Library/Application Support/YuanFTP/profiles.json
    • 加密憑證（AES-256-GCM 本機加密，0600 權限）：~/Library/Application Support/YuanFTP/credentials.enc（金鑰：.vault.key）
    • 目錄更新快照（僅檔名、大小、修改時間中繼資料）：~/Library/Application Support/YuanFTP/snapshots.json
    • 資料夾更新訂閱（僅路徑、伺服器識別與最近檢查計數）：~/Library/Application Support/YuanFTP/subscriptions.json
    • 搜尋索引與資料夾大小快取（僅路徑、名稱、大小中繼資料，不含檔案內容）：~/Library/Application Support/YuanFTP/search_index/、local_folder_sizes.json
    • 偏好設定（語言、1–4 個本機資料夾、最近目錄、.DS_Store / ._* 過濾開關等）：macOS UserDefaults（com.yuanftp.macos）
    • 暫存預覽檔案：$TMPDIR/YuanFTPPreview/

    三、安全與資料刪除
    內建下載路徑穿越防護；FTP 密碼於日誌中顯示為 PASS ******。退出應用後刪除上述資料夾並執行 defaults delete com.yuanftp.macos 即可徹底清除。
    """

    private static let privacyEn = """
    YuanFTP Privacy Policy
    Effective Date: 2026-12-29 · Official Site: https://www.qianyujinyuan.top/

    1. Core Principles
    • No Accounts Required: No registration, login, or personal identity collection.
    • Zero Telemetry & Zero Ads: No analytics SDKs, no tracking, no automatic crash uploads, and no background phone-home.
    • Direct Connections Only: Network connections are made strictly to the FTP / FTPS / SFTP / TFTP / S3 servers you specify. Opening Settings or clicking "Check for Updates" sends a read-only GET request to GitHub Releases (api.github.com/repos/qianyu0620/yuanftp/releases/latest) with zero personal/device data uploaded (cached for 6 hours); update notices appear exclusively inside Settings. External links open in your default browser only when explicitly clicked.

    2. Local-Only Data Stored on Your Mac
    • Bookmarks (no plaintext secrets):
      ~/Library/Application Support/YuanFTP/profiles.json
    • Encrypted credentials (passwords / S3 Secret Keys encrypted locally via Apple CryptoKit AES-256-GCM with 0600 permissions):
      ~/Library/Application Support/YuanFTP/credentials.enc (key: .vault.key)
    • Directory update snapshots (metadata only: name, size, modified date — never file contents):
      ~/Library/Application Support/YuanFTP/snapshots.json
    • Subscribed folders list (path, server key, last check count — never file contents):
      ~/Library/Application Support/YuanFTP/subscriptions.json
    • Search index & folder size cache (metadata only: paths, names, sizes — never file contents):
      ~/Library/Application Support/YuanFTP/search_index/, local_folder_sizes.json
    • Transfer queue & log history (retained locally across restarts until manually cleared):
      ~/Library/Application Support/YuanFTP/transfers_history.json, logs_history.json
    • App preferences (language, 1–4 open local folder paths, recent folders, .DS_Store / ._* filter toggle, timeout):
      macOS UserDefaults (com.yuanftp.macos)
    • Temporary preview/edit files:
      $TMPDIR/YuanFTPPreview/

    FTP passwords are masked as PASS ****** in logs. History is never uploaded.

    3. Local File Security
    YuanFTP only accesses local folders you explicitly browse, select, or drop. Downloads enforce path-traversal protection against "..", separators, and NUL bytes. Upload filenames remain standard UTF-8.

    4. Data Removal
    Quit YuanFTP, remove ~/Library/Application Support/YuanFTP and $TMPDIR/YuanFTPPreview, and run `defaults delete com.yuanftp.macos` to completely erase all stored data.
    """

    private static let thirdPartyZh = """
    第三方开源组件声明
    YuanFTP 主程序采用 MITNC-1.0（禁止二开与商用）协议授权（详见“MITNC-1.0 许可协议”）。应用包 Contents/Frameworks/ 内嵌以下第三方动态链接库，各自受其原始开源许可证约束：

    1. OpenSSL 3（libssl.3.dylib、libcrypto.3.dylib）
       许可证：Apache License 2.0 (Apache-2.0)
       版权：Copyright © 1998–2026 The OpenSSL Project Authors. All rights reserved.
       主页：https://www.openssl.org/
       全文：https://www.apache.org/licenses/LICENSE-2.0

    2. libssh2（libssh2.1.dylib）
       许可证：BSD 3-Clause License (BSD-3-Clause)
       版权：Copyright © 2004–2026 Sara Golemon, The libssh2 project and its contributors.
       主页：https://libssh2.org/
       本组件按“现状”提供，不附带任何明示或默示担保。完整许可条款见应用包 Resources/THIRD_PARTY_NOTICES.md。

    3. Apple macOS 系统框架
       SwiftUI、AppKit、Foundation、CryptoKit、Combine、CoreServices、QuickLookUI、UniformTypeIdentifiers 及 libz.1.dylib 由 macOS 系统提供，权利归 Apple Inc. 所有。
    """

    private static let thirdPartyEn = """
    Third-Party Open Source Notices
    YuanFTP itself is licensed under MITNC-1.0 (No Derivative Works & Non-Commercial; see MITNC-1.0 License). The following dynamic libraries bundled in Contents/Frameworks/ remain governed by their own open-source licenses:

    1. OpenSSL 3 (libssl.3.dylib, libcrypto.3.dylib)
       License: Apache License, Version 2.0 (Apache-2.0)
       Copyright © 1998–2026 The OpenSSL Project Authors. All rights reserved.
       Website: https://www.openssl.org/
       License text: https://www.apache.org/licenses/LICENSE-2.0

    2. libssh2 (libssh2.1.dylib)
       License: BSD 3-Clause License (BSD-3-Clause)
       Copyright © 2004–2026 Sara Golemon, The libssh2 project and its contributors.
       Website: https://libssh2.org/
       Provided "AS IS" without warranty. Full license text is bundled in Contents/Resources/THIRD_PARTY_NOTICES.md.

    3. macOS System Frameworks
       SwiftUI, AppKit, Foundation, CryptoKit, Combine, CoreServices, QuickLookUI, UniformTypeIdentifiers, and libz.1.dylib are provided by Apple macOS.
    """
}
