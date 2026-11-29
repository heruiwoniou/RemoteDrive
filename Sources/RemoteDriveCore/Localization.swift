import Foundation

/// Looks up a user-facing string in the main bundle's `Localizable.strings`.
///
/// The keys are the Chinese source strings, so a missing localization (or a
/// CLI tool, which has no `.lproj` resources) falls back to readable Chinese
/// instead of a symbolic key. Arguments are only used for format strings; an
/// empty argument list returns the lookup unchanged, so a literal `%` in a
/// translated string is not interpreted.
public func localized(_ key: String, _ arguments: CVarArg...) -> String {
    let format = NSLocalizedString(key, comment: "")
    guard !arguments.isEmpty else { return format }
    return String(format: format, arguments: arguments)
}
