import Foundation

/// Identity of one step in the「DSH 插件安装」guide (design v2, DEC-02/DEC-03).
///
/// `rawValue` is the 1-based step number shown in the kicker ("第 1 步 / 共 3 步")
/// and drives the three-segment progress bar. It is also the position into
/// `SetupGuideContent.steps` (minus one).
enum SetupGuideStep: Int, CaseIterable, Identifiable {
    case install = 1
    case connect = 2
    case relay = 3

    var id: Int { rawValue }
}

/// One content block inside a step pane. Blocks render in array order; the view
/// only has to switch over the cases (DD-02: the structure is exhaustive in code,
/// no resource file to parse).
enum SetupGuideBlock: Equatable {
    /// Numbered action rows (3 in step 1, 4 in step 3). Values are localization keys.
    case steps([String])
    /// Repository address card (real constant, never localized, DD-15).
    case repoAddress(String)
    /// Screenshot slot: asset catalog name + caption localization key (AC-10).
    case screenshot(asset: String, caption: String)
    /// Hint note (`.hint-note` / `.shot-note` in the prototype): pairing outcome,
    /// relay safety, screenshot language note.
    case note(String)
    /// A/B sub-section (`sect-head`) with its own numbered rows, e.g. the two
    /// pairing methods in step 2 (AC-06).
    case section(title: String, steps: [String])
}

/// Localized copy of one step pane. `kicker`, `title`, `lead` are localization
/// keys; `blocks` carry localization keys (or the repository constant).
struct SetupGuideStepContent {
    let kicker: String
    let title: String
    let lead: String
    let blocks: [SetupGuideBlock]
}

/// All copy and structure of the「DSH 插件安装」guide (design v2; AC-05/06/07/09).
///
/// Copy lives in `Resources/Localizable.xcstrings` with the Chinese source text as
/// the key (DD-10); the English values come from the prototype's `data-en`
/// attributes. Every content item cites the product surface it repeats so the
/// guide can be re-checked against the real product (AC-17).
enum SetupGuideContent {
    /// DSH-m repository (README.md:9). Copy and comparison use this exact string;
    /// only the displayed form may insert zero-width spaces after `/` (DD-15).
    static let repositoryAddress = "https://github.com/SuperAllenYao/dsh-m"

    // MARK: - Chrome and navigation copy

    static let headerTitleKey = "DSH 插件安装"
    static let headerSubtitleKey = "约 5 分钟 · 3 步"

    /// Stepper labels as localization keys. The visible short English wording
    /// ("Install" / "Connect" / "Relay (optional)") lives in the String Catalog
    /// en column, so all copy goes through `L10n` and the language list stays in
    /// one place (DD-06, AC-14).
    static let stepTitles: [String] = [
        "安装插件",
        "连接手机",
        "公网中转（可选）",
    ]

    /// Footer action copy (AC-15). `copiedKey` reuses the existing catalog entry.
    static let copyButtonKey = "复制"
    static let copiedKey = "已复制"
    static let copyFailedKey = "复制失败"
    static let nextKey = "下一步"
    static let backKey = "上一步"
    static let laterKey = "稍后再配"
    static let doOnMacKey = "去 Mac 上部署"

    /// Repository card label (prototype `div.lbl`). Additive to the task-card
    /// contract so the view never hard-codes copy.
    static let repositoryAddressLabelKey = "DSH-m 项目地址"

    /// Screenshot language note (DD-09): screenshots are captured per App
    /// language, so the guide no longer asks the user to align the desktop UI
    /// language by hand.
    static let screenshotLanguageNoteKey = "截图中的桌面端界面语言会随 App 语言切换"

    /// Screenshot asset names in design order S1…S5, distributed 1 / 3 / 1 across
    /// the steps (AC-10, DD-04).
    static let screenshotAssets: [String] = [
        "GuideAddPlugin",
        "GuidePairingPanel",
        "GuideScan",
        "GuideCode",
        "GuideRelay",
    ]

    // MARK: - Step content

    static let steps: [SetupGuideStepContent] = [
        installStep,
        connectStep,
        relayStep,
    ]

    /// Content of `step`; `steps` is ordered by `SetupGuideStep.rawValue - 1`.
    static func content(for step: SetupGuideStep) -> SetupGuideStepContent {
        steps[step.rawValue - 1]
    }

    // MARK: - Private content

    /// Step 1 — install the plugin on the Mac (AC-05).
    /// Source: README.md:9 (「插件 → 添加插件」 + paste the repository address) and
    /// README.md:15 (restart, then「DSH-m 手机连接」appears in Settings).
    private static let installStep = SetupGuideStepContent(
        kicker: "第 1 步 / 共 3 步",
        title: "在 Mac 上安装 DSH 插件",
        lead: "DSH 桌面端可以直接粘贴仓库地址安装，不需要构建，也不需要命令行。",
        blocks: [
            .repoAddress(repositoryAddress),
            .steps([
                "打开 DSH 桌面端，进入 插件 → 添加插件",
                "把上面的仓库地址粘贴到输入框，确认安装",
                "装好后重启 DSH 桌面端，设置里会出现 DSH-m 手机连接",
            ]),
            .screenshot(
                asset: "GuideAddPlugin",
                caption: "截图 · DSH 桌面端「插件 → 添加插件」"
            ),
            .note(screenshotLanguageNoteKey),
        ]
    )

    /// Step 2 — pair the phone with this Mac (AC-06/AC-07).
    /// Source: client.js:1306 (panel「DSH-m 手机连接」), :1343 + :1371 (「配对码」
    /// card, 8 digits, 2 minutes, single use); App pairing page「输入 8 位配对码」
    /// (PairingView.swift:87) and「配对成功后自动进入工作区」
    /// (PairingView.swift:164, AppModel.swift:493).
    private static let connectStep = SetupGuideStepContent(
        kicker: "第 2 步 / 共 3 步",
        title: "让手机连上这台 Mac",
        lead: "先在 Mac 上打开配对面板：DSH 桌面端 → 设置 → DSH-m 手机连接。下面两种方式任选一种，效果一样。",
        blocks: [
            .screenshot(
                asset: "GuidePairingPanel",
                caption: "截图 · 桌面端「DSH-m 手机连接」"
            ),
            .section(
                title: "扫码连接",
                steps: [
                    "Mac 面板上的二维码，就是这台 Mac 的配对入口",
                    "回到手机，点配对页的大扫码框，对准这个二维码",
                ]
            ),
            .screenshot(
                asset: "GuideScan",
                caption: "截图 · 手机扫码"
            ),
            .section(
                title: "输入 8 位配对码",
                steps: [
                    "Mac 面板「配对码」卡片里是 8 位数字，2 分钟有效，只会用一次",
                    "回到手机，点 输入 8 位配对码，把这 8 位数字输进去",
                ]
            ),
            .screenshot(
                asset: "GuideCode",
                caption: "截图 · 手机输入配对码"
            ),
            .note("配对成功后手机会自动进入工作区，不用再点别的；之后随时能在设置里解绑。"),
        ]
    )

    /// Step 3 — optional public relay (AC-08/AC-09).
    /// Source: client.js:829 (「远程中转（自建服务器）」card), :921 (「开始部署」),
    /// :1005 (cloud security group: allow the control port and the bridge port
    /// range by hand; deployment never changes or restarts other services);
    /// PairingCodeEntryView.swift:169 (「配置远程服务器」).
    private static let relayStep = SetupGuideStepContent(
        kicker: "第 3 步 / 共 3 步 · 可跳过",
        title: "出门在外也能连",
        lead: "这一步可选。手机和 Mac 在同一个 Wi-Fi 时，上一步配对完就已经能用了；只有你想在外面用手机连回家的 Mac，才需要一台服务器做中转。",
        blocks: [
            .steps([
                "准备一台能 SSH 登录的服务器（Linux，有公网地址）",
                "在 Mac 的 DSH-m 手机连接 里填服务器地址，点 开始部署；面板会自己装好并启动中转",
                "到云服务商控制台，按面板给出的端口放行控制端口与中转端口段",
                "回到 App 配对页，点 配置远程服务器，粘贴面板生成的那一行配置",
            ]),
            .note("部署只会新增中转服务自己的文件与账号，不会改动、也不会重启服务器上原有的服务。"),
            .screenshot(
                asset: "GuideRelay",
                caption: "截图 · 桌面端「远程中转（自建服务器）」"
            ),
        ]
    )
}
