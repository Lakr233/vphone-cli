import Foundation

/// One host camera source of a VM, and the guest cameras it feeds.
///
/// The guest has two cameras: Back (index 0) and Front (index 1). A source
/// feeds the sides it holds; `cams` is the list of camera indexes sent with
/// each of its frames.
public struct VPhoneCameraSource: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case systemCamera
        case videoFile
        case testPattern
    }

    public var kind: Kind
    /// The system camera's unique ID; nil is the system default camera.
    public var cameraDeviceID: String?
    /// The video file's absolute path.
    public var videoPath: String?
    /// The system camera's rotation, a `VPhoneCameraRotation` raw value (0...3).
    public var rotation: Int?
    public var front: Bool
    public var back: Bool

    /// The guest camera indexes this source feeds, Back first.
    public var cams: [Int] {
        (back ? [0] : []) + (front ? [1] : [])
    }

    public init(
        kind: Kind,
        cameraDeviceID: String? = nil,
        videoPath: String? = nil,
        rotation: Int? = nil,
        front: Bool = false,
        back: Bool = false,
    ) {
        self.kind = kind
        self.cameraDeviceID = cameraDeviceID
        self.videoPath = videoPath
        self.rotation = rotation
        self.front = front
        self.back = back
    }

    private enum CodingKeys: String, CodingKey {
        case kind, cameraDeviceID, videoPath, rotation, front, back
    }

    struct InvalidSource: Error, CustomStringConvertible {
        let description: String
    }

    /// Refuses a video file without a path; a rotation outside 0...3 is 0.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(Kind.self, forKey: .kind)
        cameraDeviceID = try container.decodeIfPresent(String.self, forKey: .cameraDeviceID)
        videoPath = try container.decodeIfPresent(String.self, forKey: .videoPath)
        rotation = try container.decodeIfPresent(Int.self, forKey: .rotation).map { (0 ... 3).contains($0) ? $0 : 0 }
        front = try container.decode(Bool.self, forKey: .front)
        back = try container.decode(Bool.self, forKey: .back)
        if kind == .videoFile, videoPath?.isEmpty ?? true {
            throw InvalidSource(description: "a video file source has no videoPath")
        }
    }
}

/// A guest camera side.
public enum VPhoneCameraSide: Sendable {
    case front
    case back
}

/// The camera sources of a VM. While any source exists, each side is held by
/// exactly one source.
public struct VPhoneCameraSourceList: Equatable, Sendable {
    public private(set) var sources: [VPhoneCameraSource]

    /// Normalizes `sources`: for each side the first source holding it keeps
    /// it, and a side no source holds goes to the first source.
    public init(_ sources: [VPhoneCameraSource] = []) {
        self.sources = sources
        for side in [VPhoneCameraSide.front, .back] {
            guard !self.sources.isEmpty else { break }
            let holder = self.sources.firstIndex { $0[side] } ?? 0
            for index in self.sources.indices {
                self.sources[index][side] = index == holder
            }
        }
    }

    /// Adds `source`. The first source gets both sides; a later one gets none.
    public mutating func add(_ source: VPhoneCameraSource) {
        var source = source
        let first = sources.isEmpty
        source.front = first
        source.back = first
        sources.append(source)
    }

    /// Moves `side` to the source at `index`. Does nothing when `index` is
    /// out of range or that source already holds the side.
    public mutating func assign(_ side: VPhoneCameraSide, to index: Int) {
        guard sources.indices.contains(index), !sources[index][side] else { return }
        for i in sources.indices {
            sources[i][side] = i == index
        }
    }

    /// Removes the source at `index`; its sides go to the first remaining
    /// source. Does nothing when `index` is out of range.
    public mutating func remove(at index: Int) {
        guard sources.indices.contains(index) else { return }
        let removed = sources.remove(at: index)
        guard !sources.isEmpty else { return }
        if removed.front { sources[0].front = true }
        if removed.back { sources[0].back = true }
    }
}

extension VPhoneCameraSource {
    subscript(side: VPhoneCameraSide) -> Bool {
        get { side == .front ? front : back }
        set {
            if side == .front { front = newValue } else { back = newValue }
        }
    }
}

/// One `cameraSources` entry that decodes to nil instead of failing, so a
/// bad entry never stops the VM configuration loading.
struct LossyCameraSource: Decodable {
    let source: VPhoneCameraSource?

    init(from decoder: any Decoder) throws {
        do {
            source = try VPhoneCameraSource(from: decoder)
        } catch {
            print("[camera] dropping an invalid camera source in config.plist: \(error)")
            source = nil
        }
    }
}

/// The `cameraSources` list, decoded so it never fails: a bad entry is
/// dropped and the rest are normalized so each side has one source. A
/// missing key is nil and a nil list is not encoded.
@propertyWrapper
public struct LossyCameraSources: Codable, Sendable {
    public var wrappedValue: [VPhoneCameraSource]?

    public init(wrappedValue: [VPhoneCameraSource]?) {
        self.wrappedValue = wrappedValue
    }

    public init(from decoder: any Decoder) throws {
        do {
            let entries = try decoder.singleValueContainer().decode([LossyCameraSource].self)
            wrappedValue = VPhoneCameraSourceList(entries.compactMap(\.source)).sources
        } catch {
            print("[camera] ignoring cameraSources in config.plist: \(error)")
            wrappedValue = nil
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

extension KeyedDecodingContainer {
    func decode(_ type: LossyCameraSources.Type, forKey key: Key) throws -> LossyCameraSources {
        try decodeIfPresent(type, forKey: key) ?? LossyCameraSources(wrappedValue: nil)
    }
}

extension KeyedEncodingContainer {
    mutating func encode(_ value: LossyCameraSources, forKey key: Key) throws {
        guard value.wrappedValue != nil else { return }
        try encode(value.wrappedValue, forKey: key)
    }
}
