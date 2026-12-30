import Foundation

public struct TranscriptionSettings: Codable, Equatable, Sendable {
    /// ISO 639-1 codes of the languages people speak in their conversations.
    public var languages: [String]
    /// Names and terms to recognize (people, companies, jargon).
    public var vocabulary: [String]
    public var completedOnboarding: Bool

    public static let `default` = TranscriptionSettings(
        languages: [], vocabulary: [], completedOnboarding: false
    )

    static let key = "transcriptionSettings"

    public static func load(from defaults: UserDefaults = .standard) -> TranscriptionSettings {
        guard let data = defaults.data(forKey: key),
              let settings = try? JSONDecoder().decode(TranscriptionSettings.self, from: data) else { return .default }
        return settings
    }

    public func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}

public struct LanguageOption: Identifiable, Hashable, Sendable {
    public var code: String
    public var name: String
    public var english: String
    public var flag: String
    public var id: String { code }

    /// Every language here has a model in `TinyASRFiles`.
    public static let all: [LanguageOption] = [
        .init(code: "en", name: "English", english: "English", flag: "🇬🇧"),
        .init(code: "tr", name: "Türkçe", english: "Turkish", flag: "🇹🇷"),
        .init(code: "it", name: "Italiano", english: "Italian", flag: "🇮🇹"),
        .init(code: "de", name: "Deutsch", english: "German", flag: "🇩🇪"),
        .init(code: "es", name: "Español", english: "Spanish", flag: "🇪🇸"),
        .init(code: "fr", name: "Français", english: "French", flag: "🇫🇷"),
        .init(code: "pt", name: "Português", english: "Portuguese", flag: "🇵🇹"),
        .init(code: "nl", name: "Nederlands", english: "Dutch", flag: "🇳🇱"),
        .init(code: "ru", name: "Русский", english: "Russian", flag: "🇷🇺"),
        .init(code: "ar", name: "العربية", english: "Arabic", flag: "🇸🇦"),
        .init(code: "ja", name: "日本語", english: "Japanese", flag: "🇯🇵"),
        .init(code: "zh", name: "中文", english: "Chinese", flag: "🇨🇳"),
        .init(code: "ko", name: "한국어", english: "Korean", flag: "🇰🇷"),
    ]

    public static func named(_ code: String) -> LanguageOption? { all.first { $0.code == code } }
}
