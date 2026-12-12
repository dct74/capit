import Foundation

/// Two languages, chosen once at launch from the system's preferred language.
///
/// The strings are written as inline pairs at their call sites (`L10n.s("中文", "English")`) rather than
/// in `.strings` files: this app is a hand-assembled bundle with no localisation pipeline, and keeping
/// a string next to the code that uses it means a translation cannot silently go missing — there is no
/// key to forget. English is the fallback for every language that is not Chinese.
enum L10n {
    /// Resolved once: the system language does not change while the app runs.
    static let isChinese: Bool = {
        // `CAPIT_LANG=zh|en` forces a language, for testing the other layout without changing the
        // system setting.
        if let forced = ProcessInfo.processInfo.environment["CAPIT_LANG"]?.lowercased() {
            return forced.hasPrefix("zh")
        }
        let preferred = Locale.preferredLanguages.first ?? "en"
        return preferred.hasPrefix("zh") || preferred.hasPrefix("yue")
    }()

    /// Picks the string for the current language.
    static func s(_ zh: String, _ en: String) -> String {
        isChinese ? zh : en
    }
}
