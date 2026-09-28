import Foundation

/// Path normalization shared by grant scopes, tools and runtime facts, so every layer compares the same form.
public enum CanonicalPath {
    /// Standardized (`.`, `..` and repeated slashes removed) without resolving symlinks: the form grant scopes are
    /// stored and compared in. Tools resolve symlinks before computing effects.
    public static func standardized(_ path: String) -> String {
        trimmingTrailingSlash((path as NSString).standardizingPath)
    }

    /// `~` expanded and a relative path joined onto `base`; nothing else is normalized.
    public static func absolute(_ path: String, relativeTo base: String = FileManager.default.currentDirectoryPath) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        return expanded.hasPrefix("/") ? expanded : (base as NSString).appendingPathComponent(expanded)
    }

    /// Absolute, standardized and symlink-resolved; relative paths resolve against `base`. Effects and scope
    /// checks are computed on this form, so a link cannot escape a granted folder (spec §15.1).
    public static func resolved(_ path: String, relativeTo base: String = FileManager.default.currentDirectoryPath) -> String {
        trimmingTrailingSlash(URL(filePath: absolute(path, relativeTo: base)).standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false))
    }

    static func trimmingTrailingSlash(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
