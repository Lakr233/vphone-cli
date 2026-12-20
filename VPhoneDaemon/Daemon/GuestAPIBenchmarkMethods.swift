import Foundation

enum BenchmarkMethod: String, GuestMethod {
    case benchmarkRun = "benchmark.run"

    var spec: MethodSpec {
        switch self {
        case .benchmarkRun: MethodSpec(.optional("profile", .string, "Benchmark profile", values: ["quick", "standard"], default: "standard"), summary: "Run the native in-guest CPU, Metal GPU, and storage benchmark suite.", result: [.required("cpu", .object),
                                                        .required("duration_sec", .number),
                                                        .required("gpu", .object),
                                                        .required("guest", .object),
                                                        .required("profile", .string),
                                                        .required("storage", .object)])
        }
    }
}
