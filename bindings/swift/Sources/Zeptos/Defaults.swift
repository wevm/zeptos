import Foundation

/// Types of `defaults`.
public enum Defaults {
  /// The options of `defaults`.
  public struct Options: Sendable {
    /// The workspace's root. @default the process's working directory
    public var root: String?

    /// Creates the options.
    public init(root: String? = nil) { self.root = root }
  }
}

/// The plugins `Client.create` adds to every session, as `defaults()` in `zeptos/plugins`: a
/// `workspace` in `root` on macOS, which may start processes, as TypeScript gives one on a host
/// that reads files, and none on iOS, which may not, as TypeScript gives none in a browser.
public func defaults(_ options: Defaults.Options = .init()) -> [Plugin] {
  #if os(macOS)
    let root = options.root ?? FileManager.default.currentDirectoryPath
    return ((try? workspace(.init(root: root))).map { [$0] } ?? []) + [sandbox(), codeMode()]
  #else
    return [sandbox(), codeMode()]
  #endif
}
