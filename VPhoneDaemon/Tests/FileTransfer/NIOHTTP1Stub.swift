import NIOCore

public struct HTTPHeaders: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public let name: String
        public let value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    public private(set) var entries: [Entry] = []

    public init() {}

    public mutating func add(name: String, value: String) {
        entries.append(Entry(name: name, value: value))
    }

    public func first(name: String) -> String? {
        let needle = name.lowercased()
        return entries.first(where: { $0.name.lowercased() == needle })?.value
    }
}

public enum HTTPVersion: Sendable, Equatable {
    case http1_1
}

public enum HTTPResponseStatus: Sendable, Equatable {
    case ok
}

public struct HTTPResponseHead: Sendable, Equatable {
    public let version: HTTPVersion
    public let status: HTTPResponseStatus
    public let headers: HTTPHeaders

    public init(version: HTTPVersion, status: HTTPResponseStatus, headers: HTTPHeaders) {
        self.version = version
        self.status = status
        self.headers = headers
    }
}

public enum HTTPServerResponsePart: Sendable, Equatable {
    case head(HTTPResponseHead)
    case body(IOData)
    case end(HTTPHeaders?)
}
