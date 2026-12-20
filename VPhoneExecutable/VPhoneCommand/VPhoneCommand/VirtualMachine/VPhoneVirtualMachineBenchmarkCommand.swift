import ArgumentParser
import Foundation
import VPhoneCoreKit

// MARK: - benchmark

struct VPhoneVirtualMachineBenchmarkCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "benchmark",
        abstract: "Run the native in-guest CPU, Metal GPU, and storage benchmark suite",
    )

    @OptionGroup var lib: VPhoneLibraryOption
    @Argument(help: "VM name") var name: String?
    @Option(name: .long, help: "Benchmark profile: quick or standard (default: standard)")
    var profile: String = "standard"
    @Flag(name: .shortAndLong, help: "Emit raw JSON")
    var json = false

    func run() throws {
        guard profile == "quick" || profile == "standard" else {
            throw ValidationError("profile must be 'quick' or 'standard'")
        }
        let vmName = try VPhoneVirtualMachineSelection.resolveExisting(name, in: lib.library)
        let bundleURL = lib.library.url(forName: vmName)
        let result = try VPhoneHostAutomationProbe.rpc(
            "benchmark.run",
            params: ["profile": profile],
            in: bundleURL,
            timeout: 180,
        )

        if json {
            let data = try JSONSerialization.data(
                withJSONObject: result,
                options: [.prettyPrinted, .sortedKeys],
            )
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
            return
        }

        let guest = result["guest"] as? [String: Any] ?? [:]
        let cpu = result["cpu"] as? [String: Any] ?? [:]
        let sc = cpu["single_core"] as? [String: Any] ?? [:]
        let mc = cpu["multi_core"] as? [String: Any] ?? [:]
        let mem = cpu["memory"] as? [String: Any] ?? [:]
        let gpu = result["gpu"] as? [String: Any] ?? [:]
        let storage = result["storage"] as? [String: Any] ?? [:]

        let machine = guest["machine"] as? String ?? "unknown"
        let osVer = guest["os_version"] as? String ?? "unknown"
        let osBuild = guest["os_build"] as? String ?? "unknown"
        let ncpu = (guest["ncpu"] as? NSNumber)?.intValue ?? 0
        let memMB = (guest["mem_mb"] as? NSNumber)?.intValue ?? 0
        let dur = (result["duration_sec"] as? NSNumber)?.doubleValue ?? 0

        print("=== vphone-cli vm benchmark (\(vmName), profile=\(profile)) ===")
        print(String(format: "Guest:   %@ | OS %@ (%@) | %d vCPUs | %d MiB RAM | %.2fs", machine, osVer, osBuild, ncpu, memMB, dur))
        print(String(
            format: "CPU:     Single-Core = %d | Multi-Core = %d (%.2fx scaling)",
            (cpu["single_core_score"] as? NSNumber)?.intValue ?? 0,
            (cpu["multi_core_score"] as? NSNumber)?.intValue ?? 0,
            (cpu["scaling_ratio"] as? NSNumber)?.doubleValue ?? 0,
        ))
        print(String(
            format: "  SC:    AES=%.1f MiB/s | SHA256=%.1f MiB/s | LZ=%.1f MiB/s | Sort=%.2f M/s | NEON GEMM=%.1f GFLOPS | FFT=%.0f MFLOPS | Ray=%.2f M/s",
            (sc["aes128_ctr_mibs"] as? NSNumber)?.doubleValue ?? 0,
            (sc["sha256_mibs"] as? NSNumber)?.doubleValue ?? 0,
            (sc["lz_compress_mibs"] as? NSNumber)?.doubleValue ?? 0,
            (sc["sort_mkeys_s"] as? NSNumber)?.doubleValue ?? 0,
            (sc["neon_gemm_gflops"] as? NSNumber)?.doubleValue ?? 0,
            (sc["fft_mflops"] as? NSNumber)?.doubleValue ?? 0,
            (sc["raytrace_mrays_s"] as? NSNumber)?.doubleValue ?? 0,
        ))
        print(String(
            format: "  MC:    AES=%.1f MiB/s | SHA256=%.1f MiB/s | NEON GEMM=%.1f GFLOPS | Ray=%.2f M/s",
            (mc["aes128_ctr_mibs"] as? NSNumber)?.doubleValue ?? 0,
            (mc["sha256_mibs"] as? NSNumber)?.doubleValue ?? 0,
            (mc["neon_gemm_gflops"] as? NSNumber)?.doubleValue ?? 0,
            (mc["raytrace_mrays_s"] as? NSNumber)?.doubleValue ?? 0,
        ))
        print(String(
            format: "  Mem:   STREAM=%.2f GiB/s | Pointer-Chase=%.1f ns/hop",
            (mem["stream_bw_gibs"] as? NSNumber)?.doubleValue ?? 0,
            (mem["pointer_chase_ns"] as? NSNumber)?.doubleValue ?? 0,
        ))
        if (gpu["available"] as? Bool) == true {
            print(String(
                format: "GPU:     %@ | Score=%d | 3D PBR 1488x2266=%.1f FPS (%.2f ms, %.2f Gtex/s) | FP32 Compute=%.1f GFLOPS | Blit=%.2f GiB/s",
                gpu["device_name"] as? String ?? "Metal",
                (gpu["score"] as? NSNumber)?.intValue ?? 0,
                (gpu["render_fps"] as? NSNumber)?.doubleValue ?? 0,
                (gpu["render_ms"] as? NSNumber)?.doubleValue ?? 0,
                (gpu["gtexels_s"] as? NSNumber)?.doubleValue ?? 0,
                (gpu["compute_gflops"] as? NSNumber)?.doubleValue ?? 0,
                (gpu["blit_gibs"] as? NSNumber)?.doubleValue ?? 0,
            ))
        } else {
            print("GPU:     unavailable (\(gpu["reason"] as? String ?? "headless"))")
        }
        if (storage["available"] as? Bool) == true {
            print(String(
                format: "Storage: SeqW=%.1f MiB/s | SeqR=%.1f MiB/s | Rand4K=%.0f IOPS (%.1f us)",
                (storage["seq_write_mibs"] as? NSNumber)?.doubleValue ?? 0,
                (storage["seq_read_mibs"] as? NSNumber)?.doubleValue ?? 0,
                (storage["rand4k_read_iops"] as? NSNumber)?.doubleValue ?? 0,
                (storage["rand4k_read_us"] as? NSNumber)?.doubleValue ?? 0,
            ))
        }
    }
}
