import Foundation
import VPhoneCoreKit
import VPhonePatchKit

/// The host's MIL sources for the guest's TextRecognition E5 models.
///
/// The iPhone firmware ships each E5 model compiled for its own Neural Engine
/// only (`cr_td_model_v3_e5.mlmodelc.bundle/H18.bundle`), without the
/// `model.mil` it was built from; the `H18.e5` records the `espressoc`
/// invocation over that file. A guest has no Neural Engine to run that binary, so
/// E5RT compiles `<bundle>/model.mil`, which is absent. macOS ships the same
/// models as MIL and compiles them per process, so the host has exactly what is
/// missing.
///
/// This adds the host's `model.mil` and the weight files it reads beside the
/// hardware binaries, and nothing else. A model is accepted only when every
/// file both sides carry (the recognizers' code maps and positional encodings)
/// is byte-identical and each of the guest's hardware descriptors names every
/// input and output the host model declares. Every model is checked before
/// anything is written. What was written is journaled, so turning the patch off
/// removes exactly that. See `DyldSharedCacheTextRecognitionANEPatcher` for the
/// selection change that makes TextRecognition use these models, and for what
/// it reads from the guest about where they have to be.
///
/// Up to iOS 26 the framework opens a model source only in a folder with another
/// name than the one the firmware ships. That folder gets the program with plain
/// weights (`CustomFirmwarePlainModelProgram`), which the compiler of those
/// releases needs. Where the shipped folder is read, the host's files are added
/// as they are.
public enum CustomFirmwareTextRecognitionModels {
    public static let guestFramework = "System/Library/PrivateFrameworks/TextRecognition.framework"
    public static let hostResources = "/System/Library/PrivateFrameworks/TextRecognition.framework/Resources"
    public static let journalPath = "usr/share/vphone/TextRecognitionModels.plist"
    static let program = "model.mil"
    static let bundleSuffix = "_e5.mlmodelc.bundle"
    /// `bundleSuffix` as the name of a source folder.
    static let sourceFolderSuffix = "_e5.mlmodelc"
    /// The host's largest E5 model has 0.4 MiB of program and 5.4 MiB of weights.
    static let maximumFileSize = (program: 8 << 20, weights: 32 << 20)

    /// How the guest's TextRecognition reads the source of its E5 models, as
    /// `DyldSharedCacheTextRecognitionANEPatcher` found it.
    public struct Loader: Equatable, Sendable {
        /// The one folder in the framework it reads the detector's source from.
        /// Nil when it reads each model's from the folder the firmware ships.
        public var detectorFolder: String?
        /// The MIL operation sets the guest's compiler has, empty when unknown.
        public var operationSets: Set<String>

        public init(detectorFolder: String? = nil, operationSets: Set<String> = []) {
            self.detectorFolder = detectorFolder
            self.operationSets = operationSets
        }
    }

    public struct Plan: Sendable {
        /// System-relative path to contents.
        public let files: [String: Data]
        /// System-relative folders the files are put in that vphone creates.
        public let directories: [String]
        /// Models whose sources are added.
        public let models: [String]
    }

    /// What vphone added, relative to the system volume.
    public struct Journal: Equatable, Sendable {
        public var files: [String]
        public var directories: [String]
        /// Why this guest has no accurate text recognition. vphoned gives it as
        /// the reason when `ui.ocr` fails.
        public var leftOut: String?

        public init(files: [String], directories: [String], leftOut: String? = nil) {
            self.files = files
            self.directories = directories
            self.leftOut = leftOut
        }
    }

    // MARK: - Planning

    /// The fact that makes the models and the cache patch unnecessary, or nil.
    public static func notNeeded(system: VPhoneConfinedDirectory, hasNeuralEngine: Bool) throws -> String? {
        if hasNeuralEngine {
            return "the guest's device tree has a Neural Engine"
        }
        guard try system.isDirectory(guestFramework) else {
            return "the guest has no TextRecognition"
        }
        return try e5Bundles(in: system.directory(guestFramework)).isEmpty ? "TextRecognition has no E5 models" : nil
    }

    static func e5Bundles(in framework: VPhoneConfinedDirectory) throws -> [String] {
        try framework.entries().filter { try $0.hasSuffix(bundleSuffix) && framework.isDirectory($0) }
    }

    /// Check the host's models against the guest's and read what to add.
    /// Nothing is written.
    public static func plan(
        system: VPhoneConfinedDirectory,
        host: VPhoneConfinedDirectory,
        journal: Journal?,
        loader: Loader,
    ) throws -> Plan {
        let ownedFiles = Set(journal?.files ?? [])
        let ownedDirectories = Set(journal?.directories ?? [])
        guard try system.isDirectory(guestFramework) else {
            throw PatcherError.fileNotFound("/\(guestFramework)")
        }
        let framework = try system.directory(guestFramework)
        let bundles = try e5Bundles(in: framework).filter { name in
            loader.detectorFolder.map { $0 == (name as NSString).deletingPathExtension } ?? true
        }
        guard !bundles.isEmpty else {
            throw PatcherError.patchSiteNotFound(
                loader.detectorFolder.map { "TextRecognition has no E5 model for \($0)" } ?? "TextRecognition has no E5 models",
            )
        }

        var files: [String: Data] = [:]
        var directories: Set<String> = []
        var models: [String] = []
        for name in bundles {
            let path = "\(guestFramework)/\(loader.detectorFolder ?? name)"
            let guest = try framework.directory(name)
            let entries = try guest.entries()
            if loader.detectorFolder == nil, entries.contains(program), !ownedFiles.contains("\(guestFramework)/\(name)/\(program)") {
                // The firmware already carries this model's source where it is read.
                continue
            }
            let variants = try entries.filter { try $0.hasPrefix("H") && $0.hasSuffix(".bundle") && guest.isDirectory($0) }
            guard !variants.isEmpty else {
                throw PatcherError.invalidFormat("\(name) has neither a hardware binary nor MIL")
            }
            guard try host.isDirectory(name) else {
                throw PatcherError.fileNotFound("\(hostResources)/\(name)")
            }
            let source = try host.directory(name)
            let mil = try read(program, from: source, model: name, limit: maximumFileSize.program)
            let install = [program] + (try weightPaths(in: mil, model: name))
            if !loader.operationSets.isEmpty {
                let needed = try operationSet(of: mil, model: name)
                guard loader.operationSets.contains(needed) else {
                    throw PatcherError.patchVerificationFailed("\(name) of the host needs the operation set \(needed), which the guest's compiler does not have")
                }
            }

            for entry in entries where !install.contains(entry) {
                guard try guest.isRegularFile(entry), try source.isRegularFile(entry) else { continue }
                guard try guest.readData(entry) == source.readData(entry) else {
                    throw PatcherError.patchVerificationFailed("\(name)/\(entry) differs from the host's; the host has another version of this model")
                }
            }
            let names = try interface(of: source.readData("metadata.json"), model: name)
            for variant in variants {
                let descriptor = try guest.readData("\(variant)/\(variant.dropLast(".bundle".count)).e5")
                for feature in names where descriptor.range(of: flatBufferString(feature)) == nil {
                    throw PatcherError.patchVerificationFailed("\(name)/\(variant) does not name the host model's \(feature)")
                }
            }

            var contents = [program: mil]
            for relative in install.dropFirst() {
                contents[relative] = try read(relative, from: source, model: name, limit: maximumFileSize.weights)
            }
            if loader.detectorFolder != nil {
                guard install.count == 2, let packed = contents[install[1]] else {
                    throw PatcherError.invalidFormat("\(name)/\(program) reads \(install.count - 1) weight files, expected one")
                }
                let plain = try CustomFirmwarePlainModelProgram(program: mil, weights: packed, weightsPath: install[1], model: name)
                contents = [program: plain.program, install[1]: plain.weights]
            }
            for (relative, data) in contents {
                let destination = "\(path)/\(relative)"
                if try system.exists(destination), !ownedFiles.contains(destination) {
                    throw PatcherError.patchVerificationFailed("\((path as NSString).lastPathComponent)/\(relative) already exists and was not added by vphone")
                }
                files[destination] = data
                var parent = (destination as NSString).deletingLastPathComponent
                while parent != guestFramework {
                    if try !system.exists(parent) || ownedDirectories.contains(parent) {
                        directories.insert(parent)
                    }
                    parent = (parent as NSString).deletingLastPathComponent
                }
            }
            models.append(name)
        }
        return Plan(files: files, directories: directories.sorted(), models: models)
    }

    private static func read(_ path: String, from folder: VPhoneConfinedDirectory, model: String, limit: Int) throws -> Data {
        guard let size = try folder.status(path)?.st_size else { throw PatcherError.fileNotFound("\(hostResources)/\(model)/\(path)") }
        guard size > 0, size <= limit else {
            throw PatcherError.invalidFormat("\(model)/\(path) has \(size) bytes, expected 1 to \(limit)")
        }
        return try folder.readData(path)
    }

    /// The operation set of a program's one function: `func main<ios18>(…)`.
    static func operationSet(of mil: Data, model: String) throws -> String {
        let declarations = String(decoding: mil, as: UTF8.self).components(separatedBy: "func ").dropFirst()
        guard declarations.count == 1, let declaration = declarations.first,
              let start = declaration.firstIndex(of: "<"), let end = declaration[start...].firstIndex(of: ">"),
              declaration[..<start].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" })
        else { throw PatcherError.invalidFormat("\(model)/\(program) does not declare one function with an operation set") }
        return String(declaration[declaration.index(after: start) ..< end])
    }

    /// The files a MIL program reads through `@model_path`, relative to its bundle.
    static func weightPaths(in mil: Data, model: String) throws -> [String] {
        let text = String(decoding: mil, as: UTF8.self)
        let marker = "@model_path/"
        var paths: Set<String> = []
        var cursor = text.startIndex
        while let start = text.range(of: marker, range: cursor ..< text.endIndex) {
            guard let end = text[start.upperBound...].firstIndex(of: "\"") else {
                throw PatcherError.invalidFormat("\(model)/\(program) has an unterminated @model_path")
            }
            let path = String(text[start.upperBound ..< end])
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !path.isEmpty, !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
                throw PatcherError.invalidFormat("\(model)/\(program) reads an unsupported path: \(path)")
            }
            paths.insert(path)
            cursor = end
        }
        return paths.sorted()
    }

    /// Input and output feature names from a compiled model's `metadata.json`.
    static func interface(of metadata: Data, model: String) throws -> [String] {
        let root = try JSONSerialization.jsonObject(with: metadata)
        guard let description = (root as? [[String: Any]])?.first ?? root as? [String: Any] else {
            throw PatcherError.invalidFormat("\(model)/metadata.json is not a model description")
        }
        func names(_ key: String) -> [String] {
            (description[key] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        }
        let inputs = names("inputSchema"), outputs = names("outputSchema")
        guard !inputs.isEmpty, !outputs.isEmpty else {
            throw PatcherError.invalidFormat("\(model)/metadata.json declares no inputs or outputs")
        }
        return inputs + outputs
    }

    /// A FlatBuffers string: its length, its UTF-8 bytes and a terminating NUL.
    static func flatBufferString(_ value: String) -> Data {
        let bytes = Data(value.utf8)
        var length = UInt32(bytes.count).littleEndian
        return Data(bytes: &length, count: 4) + bytes + Data([0])
    }

    // MARK: - Install and removal

    /// Write a checked plan, replacing what an earlier run added.
    public static func install(
        _ plan: Plan,
        system: VPhoneConfinedDirectory,
        journal: Journal?,
        owner: (uid: uid_t, gid: gid_t),
    ) throws {
        let next = Journal(files: plan.files.keys.sorted(), directories: plan.directories)
        let previous = journal ?? Journal(files: [], directories: [])
        // Journal everything this run may leave behind before touching it.
        try writeJournal(
            Journal(
                files: Array(Set(previous.files).union(next.files)).sorted(),
                directories: Array(Set(previous.directories).union(next.directories)).sorted(),
            ),
            system: system, owner: owner,
        )
        try remove(
            Journal(
                files: previous.files.filter { plan.files[$0] == nil },
                directories: previous.directories.filter { !next.directories.contains($0) },
            ),
            from: system,
        )
        for directory in next.directories {
            _ = try system.directory(directory, create: true, mode: 0o755)
            try system.setOwner(directory, uid: owner.uid, gid: owner.gid)
            try system.setMode(directory, 0o755)
        }
        for (path, data) in plan.files.sorted(by: { $0.key < $1.key }) {
            // E5RT keys every app's compiled models by the source file, not
            // its contents: rewriting an identical file recompiles them all.
            if try system.isRegularFile(path), try system.readData(path) == data { continue }
            try system.writeFile(path, contents: data, mode: 0o644, owner: owner)
        }
        try writeJournal(next, system: system, owner: owner)
    }

    /// Remove what an earlier run added and keep the reason for vphoned.
    public static func leaveOut(
        _ reason: String, system: VPhoneConfinedDirectory, owner: (uid: uid_t, gid: gid_t),
    ) throws {
        if let journal = try readJournal(system: system) { try remove(journal, from: system) }
        try writeJournal(Journal(files: [], directories: [], leftOut: reason), system: system, owner: owner)
    }

    /// Remove what the journal records, then the journal. Returns false when
    /// it records no model.
    @discardableResult
    public static func uninstall(system: VPhoneConfinedDirectory) throws -> Bool {
        guard let journal = try readJournal(system: system) else { return false }
        try remove(journal, from: system)
        try system.removeItem(journalPath)
        // The journal's folder is vphone's; leave it only if something else uses it.
        let folder = (journalPath as NSString).deletingLastPathComponent
        if try system.isDirectory(folder), try system.directory(folder).entries().isEmpty {
            try system.removeItem(folder)
        }
        return !journal.files.isEmpty
    }

    static func remove(_ journal: Journal, from system: VPhoneConfinedDirectory) throws {
        for file in journal.files {
            try system.removeItem(file)
        }
        // Deepest first; a folder something else has since filled stays.
        for directory in journal.directories.sorted(by: { $0.count > $1.count }) {
            guard try system.isDirectory(directory), try system.directory(directory).entries().isEmpty else { continue }
            try system.removeItem(directory)
        }
    }

    // MARK: - Journal

    public static func readJournal(system: VPhoneConfinedDirectory) throws -> Journal? {
        guard try system.exists(journalPath) else { return nil }
        guard let root = try PropertyListSerialization.propertyList(from: system.readData(journalPath), format: nil) as? [String: Any],
              let files = root["Files"] as? [String], let directories = root["Directories"] as? [String]
        else { throw PatcherError.invalidFormat("/\(journalPath) is not a TextRecognition model journal") }
        // A journal only ever names an added source folder and paths inside
        // that or an E5 bundle.
        for path in files + directories {
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard path.hasPrefix(guestFramework + "/"), components.count > 5 || components.count == 5 && directories.contains(path),
                  components[4].hasSuffix(sourceFolderSuffix) || components.count > 5 && components[4].hasSuffix(bundleSuffix),
                  !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
            else { throw PatcherError.invalidFormat("/\(journalPath) names a path outside the E5 models: \(path)") }
        }
        return Journal(files: files, directories: directories, leftOut: root["LeftOut"] as? String)
    }

    static func writeJournal(_ journal: Journal, system: VPhoneConfinedDirectory, owner: (uid: uid_t, gid: gid_t)) throws {
        _ = try system.directory((journalPath as NSString).deletingLastPathComponent, create: true, mode: 0o755)
        var root: [String: Any] = ["Files": journal.files, "Directories": journal.directories]
        root["LeftOut"] = journal.leftOut
        let data = try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
        try system.writeFile(journalPath, contents: data, mode: 0o644, owner: owner)
    }
}
