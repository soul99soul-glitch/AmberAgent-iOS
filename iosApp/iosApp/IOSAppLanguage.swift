import Foundation

enum IOSAppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case english = "en"
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case japanese = "ja"
    case korean = "ko"
    case russian = "ru"

    static let explicitLanguages: [IOSAppLanguage] = [
        .english,
        .simplifiedChinese,
        .traditionalChinese,
        .japanese,
        .korean,
        .russian,
    ]

    var id: String { rawValue }

    var nativeDisplayName: String {
        switch self {
        case .system: "System"
        case .english: "English"
        case .simplifiedChinese: "简体中文"
        case .traditionalChinese: "繁體中文"
        case .japanese: "日本語"
        case .korean: "한국어"
        case .russian: "Русский"
        }
    }

    init(storedValue: String) {
        self = Self(rawValue: storedValue) ?? .system
    }

    func resolvedLanguage(preferredLanguages: [String] = Locale.preferredLanguages) -> IOSAppLanguage {
        guard self == .system else { return self }

        for identifier in preferredLanguages {
            if let language = Self.supportedLanguage(matching: identifier) {
                return language
            }
        }
        return .english
    }

    func resolvedLocale(preferredLanguages: [String] = Locale.preferredLanguages) -> Locale {
        Locale(identifier: resolvedLanguage(preferredLanguages: preferredLanguages).rawValue)
    }

    private static func supportedLanguage(matching identifier: String) -> IOSAppLanguage? {
        let canonical = Locale.identifier(.bcp47, from: identifier)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()

        if canonical == "en" || canonical.hasPrefix("en-") { return .english }
        if canonical == "ja" || canonical.hasPrefix("ja-") { return .japanese }
        if canonical == "ko" || canonical.hasPrefix("ko-") { return .korean }
        if canonical == "ru" || canonical.hasPrefix("ru-") { return .russian }
        if canonical == "zh" || canonical.hasPrefix("zh-") {
            let parts = Set(canonical.split(separator: "-").map(String.init))
            if !parts.isDisjoint(with: ["hant", "tw", "hk", "mo"]) {
                return .traditionalChinese
            }
            return .simplifiedChinese
        }
        return nil
    }
}

enum IOSAppLanguagePreference {
    static let defaultsKey = "app.amber.ios.language"

    static func selected(from defaults: UserDefaults = .standard) -> IOSAppLanguage {
        guard let storedValue = defaults.string(forKey: defaultsKey) else { return .system }
        return IOSAppLanguage(storedValue: storedValue)
    }

    static func set(_ language: IOSAppLanguage, in defaults: UserDefaults = .standard) {
        defaults.set(language.rawValue, forKey: defaultsKey)
    }

    static func normalize(in defaults: UserDefaults = .standard) {
        guard let storedValue = defaults.string(forKey: defaultsKey),
              IOSAppLanguage(rawValue: storedValue) == nil else {
            return
        }
        set(.system, in: defaults)
    }
}

enum IOSAppLocalization {
    private static let bundleCacheLock = NSLock()
    nonisolated(unsafe) private static var localizedBundleCache: [String: Bundle?] = [:]

    private static func localizedBundle(for resolved: IOSAppLanguage, in bundle: Bundle) -> Bundle? {
        let cacheKey = "\(bundle.bundlePath)|\(resolved.rawValue)"
        bundleCacheLock.lock()
        if let cached = localizedBundleCache[cacheKey] {
            bundleCacheLock.unlock()
            return cached
        }
        bundleCacheLock.unlock()

        let resolvedBundle: Bundle?
        if let localizationPath = bundle.path(forResource: resolved.rawValue, ofType: "lproj") {
            resolvedBundle = Bundle(path: localizationPath)
        } else {
            resolvedBundle = nil
        }

        bundleCacheLock.lock()
        localizedBundleCache[cacheKey] = .some(resolvedBundle)
        bundleCacheLock.unlock()
        return resolvedBundle
    }

    static func string(
        _ key: String,
        table: String? = nil,
        defaultValue: String? = nil,
        language: IOSAppLanguage = IOSAppLanguagePreference.selected(),
        preferredLanguages: [String] = Locale.preferredLanguages,
        bundle: Bundle = .main
    ) -> String {
        let resolved = language.resolvedLanguage(preferredLanguages: preferredLanguages)
        guard let localizedBundle = localizedBundle(for: resolved, in: bundle) else {
            return defaultValue ?? key
        }
        return localizedBundle.localizedString(forKey: key, value: defaultValue, table: table)
    }

    static func formatted(
        _ key: String,
        defaultValue: String? = nil,
        arguments: [CVarArg],
        language: IOSAppLanguage = IOSAppLanguagePreference.selected(),
        preferredLanguages: [String] = Locale.preferredLanguages,
        bundle: Bundle = .main
    ) -> String {
        let format = string(
            key,
            defaultValue: defaultValue,
            language: language,
            preferredLanguages: preferredLanguages,
            bundle: bundle
        )
        let locale = language.resolvedLocale(preferredLanguages: preferredLanguages)
        return String(format: format, locale: locale, arguments: arguments)
    }
}

// Xcode 27.2 SDK marks Foundation.Date.<= and >= as @backDeployed(before: iOS 27.2),
// causing the compiler-emitted thunk to jump to Foundation's exported symbol whenever
// _stdlib_isOSVersionAtLeast(27, 2, 0) returns true. On iOS 27.2 Beta (24B5089g),
// Foundation.framework does not yet export these symbols, leaving the weak import at
// 0x0 and crashing with EXC_BAD_ACCESS on launch. Providing strong definitions here
// satisfies the linker and prevents the null-pointer jump on 27.2 beta builds.
// Match the SDK's static-method calling convention, including Date.Type.
extension Date {
    @_silgen_name("$s10Foundation4DateV2leoiySbAC_ACtFZ")
    public static func __amber_ios27_2_beta_date_le(_ lhs: Date, _ rhs: Date) -> Bool {
        lhs.timeIntervalSinceReferenceDate <= rhs.timeIntervalSinceReferenceDate
    }

    @_silgen_name("$s10Foundation4DateV2geoiySbAC_ACtFZ")
    public static func __amber_ios27_2_beta_date_ge(_ lhs: Date, _ rhs: Date) -> Bool {
        lhs.timeIntervalSinceReferenceDate >= rhs.timeIntervalSinceReferenceDate
    }
}

