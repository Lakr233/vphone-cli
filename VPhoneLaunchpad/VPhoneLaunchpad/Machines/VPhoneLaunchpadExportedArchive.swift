import UniformTypeIdentifiers

extension UTType {
    /// `<name>.vpea`: a machine as `vm export` writes it, a gnutar of its
    /// folder compressed with zstd. Declared in Info.plist.
    static let vphoneExportedArchive = UTType(exportedAs: "com.vphone.exported-archive")
}
