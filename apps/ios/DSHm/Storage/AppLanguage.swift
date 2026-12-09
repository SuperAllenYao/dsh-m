import Foundation

/// In-app language switch (settings) and the single registry of shipped languages.
/// UI literals are localized through `Localizable.xcstrings` (zh-Hans source
/// strings + translated values).
///
/// Adding a language = add a case + one `LanguageSpec` row + its String Catalog
/// bundle (DD-06 / AC-20). `L10n` and the settings picker only read this
/// registry, so no rendering code changes when a language is added.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case zhHans
    case english

    /// Everything the app needs to know about one shipped language.
    struct LanguageSpec {
        /// `<name>.lproj` resource bundle in the app bundle.
        let resourceBundleName: String
        /// BCP-47 identifier for this language; `nil` while following the system.
        let localeIdentifier: String?
        /// Locale used for date/number formatting once `.system` is resolved.
        let displayLocaleIdentifier: String
        /// Localization key for the settings picker label.
        let labelKey: String?
        /// Untranslated label for languages whose name is a proper noun.
        let properName: String?
    }

    /// Single registry of app languages (DD-06). Keep it in sync with the cases:
    /// the settings picker, `L10n` and the server language code all read here.
    private static let specs: [AppLanguage: LanguageSpec] = [
        .system: LanguageSpec(
            resourceBundleName: "zh-Hans",
            localeIdentifier: nil,
            displayLocaleIdentifier: "zh_Hans_CN",
            labelKey: "跟随系统",
            properName: nil
        ),
        .zhHans: LanguageSpec(
            resourceBundleName: "zh-Hans",
            localeIdentifier: "zh-Hans",
            displayLocaleIdentifier: "zh_Hans_CN",
            labelKey: "简体中文",
            properName: nil
        ),
        .english: LanguageSpec(
            resourceBundleName: "en",
            localeIdentifier: "en",
            displayLocaleIdentifier: "en_US",
            labelKey: nil,
            properName: "English"
        ),
    ]

    /// Defensive fallback only; every case above has a spec.
    private static let fallbackSpec = LanguageSpec(
        resourceBundleName: "zh-Hans",
        localeIdentifier: "zh-Hans",
        displayLocaleIdentifier: "zh_Hans_CN",
        labelKey: nil,
        properName: nil
    )

    private var spec: LanguageSpec { Self.specs[self] ?? Self.fallbackSpec }

    var id: String { rawValue }

    /// `<name>.lproj` bundle that holds this language's String Catalog.
    var resourceBundleName: String { spec.resourceBundleName }

    var label: String {
        if let labelKey = spec.labelKey { return L10n.t(labelKey) }
        return spec.properName ?? rawValue
    }

    var locale: Locale? {
        spec.localeIdentifier.map(Locale.init(identifier:))
    }

    /// Locale used once the effective language is resolved (never `.system`).
    var displayLocaleIdentifier: String { spec.displayLocaleIdentifier }

    /// Language code reported to the desktop plugin (push copy / server text,
    /// shared contract C-1): `zh` or `en`. `.system` resolves exactly like the
    /// UI does (`L10n.effectiveLanguage`): a system language without shipped
    /// resources falls back to English, so push copy matches what the user sees
    /// on screen (DD-11 / AC-17).
    var serverLanguageCode: String {
        switch self {
        case .zhHans: return "zh"
        case .english: return "en"
        case .system: return L10n.effectiveLanguage == .zhHans ? "zh" : "en"
        }
    }

    var storageKey: String { rawValue }

    static func fromStored(_ value: String?) -> AppLanguage {
        guard let value, let language = AppLanguage(rawValue: value) else { return .system }
        return language
    }
}
