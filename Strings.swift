import Foundation

// MARK: - v0.8 新功能的中英文字串
/// 界面正文跟随系统首选语言：中文环境用中文（和本应用其余界面同一语气），其他环境用英文。
/// 命令面板的关键词两种语言都收，不看这个开关。
enum FBString {
    static let english: Bool = {
        let lang = Locale.preferredLanguages.first ?? "zh-Hans"
        return !lang.hasPrefix("zh")
    }()
    static func t(_ zh: String, _ en: String) -> String { english ? en : zh }
    /// 测试用：不改进程语言，直接取某一边。
    static func pick(_ zh: String, _ en: String, english: Bool) -> String { english ? en : zh }
}
