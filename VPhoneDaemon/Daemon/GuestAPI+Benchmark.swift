import Foundation
import VphonedNative

enum GuestBenchmark {
    static func run(profile: String) throws -> [String: Any] {
        let pointer = profile.withCString { vp_benchmark_copy_json($0) }
        guard let pointer else {
            throw GuestAPIError.operationFailed("Benchmark runner returned no reply")
        }
        defer { free(pointer) }
        let data = Data(bytes: pointer, count: strlen(pointer))
        guard let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GuestAPIError.operationFailed("Invalid benchmark JSON reply")
        }
        guard envelope["ok"] as? Bool == true else {
            throw GuestAPIError.operationFailed(envelope["error"] as? String ?? "Benchmark failed")
        }
        return envelope["result"] as? [String: Any] ?? [:]
    }
}

extension GuestAPI {
    static func executeBenchmark(_ m: BenchmarkMethod, _ params: [String: Any]) throws -> [String: Any] {
        switch m {
        case .benchmarkRun:
            let profile = optionalString(params, "profile") ?? "standard"
            guard profile == "quick" || profile == "standard" else {
                throw GuestAPIError.invalidRequest("profile must be 'quick' or 'standard'")
            }
            return try GuestBenchmark.run(profile: profile)
        }
    }
}
