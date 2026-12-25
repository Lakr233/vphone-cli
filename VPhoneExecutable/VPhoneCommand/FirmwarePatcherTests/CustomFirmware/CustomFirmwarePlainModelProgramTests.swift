@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

/// A small program written for these tests in the form `coremlc` gives one.
struct PackedModelFixture {
    static let path = "weights/weight.bin"
    static let weightsReference = #"BLOBFILE(path = tensor<string, []>("@model_path/weights/weight.bin"), offset = tensor<uint64, []>("#

    var weights = Data(count: 64)
    var statements: [String] = []

    /// Two filters of three numbers with a scale each, a bias in the text and
    /// one scale for all of a third constant; an input that is reshaped, then cast.
    init() {
        let data = add(type: 3, Data([10, 12, 8, 0, 255, 128]))
        let offset = add(type: 3, Data([10, 128]))
        let scale = add(type: 1, Self.half([0.5, 2]))
        let whole = add(type: 3, Data([1, 2, 3, 4]))
        statements = [
            "tensor<uint8, [2, 3]> raw = pixel_buffer_to_tensor(input=image);",
            "tensor<int32, [1]> axes = const()[name = string(\"axes\"), val = tensor<int32, [1]>([0])];",
            "tensor<uint8, [1, 2, 3]> batch = expand_dims(x = raw, axes = axes);",
            "string kind = const()[name = string(\"kind\"), val = string(\"fp16\")];",
            "tensor<fp16, [1, 2, 3]> batch_fp16 = cast(dtype = kind, x = batch);",
            "tensor<fp16, [2, 3]> filter = constexpr_blockwise_shift_scale(data = tensor<uint8, [2, 3]>(\(blob(data))), "
                + "offset = tensor<uint8, [2, 1]>(\(blob(offset))), scale = tensor<fp16, [2, 1]>(\(blob(scale))));",
            "tensor<fp16, [2]> bias = constexpr_blockwise_shift_scale(data = tensor<uint8, [2]>([3, 0]), "
                + "offset = tensor<uint8, [2]>([1, 0]), scale = tensor<fp16, [2]>([0x1p-2, 1.5]));",
            "tensor<fp16, [4]> whole = constexpr_blockwise_shift_scale(data = tensor<uint8, [4]>(\(blob(whole))), "
                + "offset = tensor<uint8, [1]>([1]), scale = tensor<fp16, [1]>([4.0]));",
            "tensor<fp16, [1, 2]> result = linear(weight = filter, bias = bias, x = batch_fp16)[name = string(\"batch\")];",
        ]
    }

    static func half(_ values: [Float16]) -> Data {
        values.reduce(into: Data()) { data, value in withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
    }

    func blob(_ offset: Int) -> String { "\(Self.weightsReference)\(offset)))" }

    mutating func add(type: UInt32, _ data: Data) -> Int {
        weights.append(Data(count: (64 - weights.count % 64) % 64))
        let start = weights.count
        weights.append(ARM64.encodeU32(0xDEAD_BEEF) + ARM64.encodeU32(type))
        for value in [UInt64(data.count), UInt64(start + 64)] { withUnsafeBytes(of: value.littleEndian) { weights.append(contentsOf: $0) } }
        weights.append(Data(count: 40) + data)
        return start
    }

    var program: Data {
        Data(("program(1.2)\n{\n    func main<ios18>(pixel_buffer<FMT_32BGRA, shape=[2, 3]> image) {\n"
                + statements.map { "        \($0)\n" }.joined() + "    } -> (result);\n}").utf8)
    }

    func plain() throws -> CustomFirmwarePlainModelProgram {
        try .init(program: program, weights: weights, weightsPath: Self.path, model: "m")
    }

    func replacing(_ index: Int, _ old: String, _ new: String) throws -> Self {
        var copy = self
        try #require(copy.statements[index].contains(old))
        copy.statements[index] = copy.statements[index].replacingOccurrences(of: old, with: new)
        return copy
    }
}

@Suite("E5 model programs with plain weights")
struct CustomFirmwarePlainModelProgramTests {
    /// The numbers a constant of the written program has in the written file.
    func constant(_ name: String, in plain: CustomFirmwarePlainModelProgram) throws -> (type: String, values: [Float16]) {
        let text = String(decoding: plain.program, as: UTF8.self)
        let line = try #require(text.split(separator: "\n").first { $0.contains("> \(name) = const()") })
        let offset = try #require(Int(line.components(separatedBy: "offset = uint64(").last?.prefix { $0 != ")" } ?? ""))
        #expect(offset % 64 == 0)
        #expect(plain.weights.loadLE(UInt32.self, at: offset) == 0xDEAD_BEEF)
        #expect(plain.weights.loadLE(UInt32.self, at: offset + 4) == 1)
        #expect(plain.weights.loadLE(UInt64.self, at: offset + 16) == UInt64(offset + 64))
        let size = Int(plain.weights.loadLE(UInt64.self, at: offset + 8))
        let values = stride(from: offset + 64, to: offset + 64 + size, by: 2).map { Float16(bitPattern: plain.weights.loadLE(UInt16.self, at: $0)) }
        return (String(line.trimmingCharacters(in: .whitespaces).prefix { $0 != ">" }) + ">", values)
    }

    @Test func `gives every constant its values as fp16`() throws {
        let plain = try PackedModelFixture().plain()
        let text = String(decoding: plain.program, as: UTF8.self)
        #expect(!text.contains("constexpr_"))
        #expect(plain.weights.loadLE(UInt32.self, at: 0) == 3)
        #expect(plain.weights.loadLE(UInt32.self, at: 4) == 2)
        #expect(try constant("filter", in: plain) == ("tensor<fp16, [2, 3]>", [0, 1, -1, -256, 254, 0]))
        #expect(try constant("bias", in: plain) == ("tensor<fp16, [2]>", [0.5, 0]))
        #expect(try constant("whole", in: plain) == ("tensor<fp16, [4]>", [0, 4, 8, 12]))
        // Its own output has nothing left to change and says so.
        #expect(throws: (any Error).self) {
            try CustomFirmwarePlainModelProgram(program: plain.program, weights: plain.weights, weightsPath: PackedModelFixture.path, model: "m")
        }
    }

    @Test func `reads a scale in decimals as fp16`() throws {
        let plain = try PackedModelFixture().replacing(6, "[3, 0]", "[4, 0]").replacing(6, "0x1p-2", "0.1").plain()
        let rounded = Float16(0.1) * 3
        #expect(rounded != Float16(0.1 * 3.0))
        #expect(try constant("bias", in: plain).values == [rounded, 0])
    }

    @Test func `casts the input before it is reshaped`() throws {
        let fixture = PackedModelFixture()
        let lines = String(decoding: try fixture.plain().program, as: UTF8.self).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let cast = try #require(lines.firstIndex(of: "tensor<fp16, [2, 3]> batch = cast(dtype = kind, x = raw);"))
        #expect(lines[cast + 1] == "tensor<fp16, [1, 2, 3]> batch_fp16 = expand_dims(x = batch, axes = axes);")
        #expect(lines.firstIndex(of: fixture.statements[3])! < cast)
        // Statements without packed weights or integers stay as they are.
        #expect(lines.contains(fixture.statements[8]))
        #expect(lines.filter { $0.contains("expand_dims") }.count == 1)
    }

    @Test func `refuses operations on integers that a cast cannot go before`() throws {
        let fixture = PackedModelFixture()
        // Used twice, by something else than a cast, and an operation of another kind.
        var twice = fixture
        twice.statements.append("tensor<fp16, [1, 2, 3]> again = cast(dtype = kind, x = batch);")
        #expect(throws: (any Error).self) { try twice.plain() }
        #expect(throws: (any Error).self) { try fixture.replacing(4, "cast(dtype = kind, x = batch)", "dequantize(input = batch)").plain() }
        #expect(throws: (any Error).self) { try fixture.replacing(2, "expand_dims(x = raw, axes = axes)", "reshape(x = raw, shape = axes)").plain() }
        #expect(throws: (any Error).self) { try fixture.replacing(8, "x = batch_fp16", "x = raw").plain() }
    }

    @Test func `refuses weights in another form`() throws {
        let fixture = PackedModelFixture()
        for (index, old, new) in [
            (5, "constexpr_blockwise_shift_scale", "constexpr_lut_to_dense"),
            (5, "tensor<uint8, [2, 3]>", "tensor<uint4, [2, 3]>"),
            (5, "tensor<fp16, [2, 3]> filter", "tensor<fp32, [2, 3]> filter"),
            (5, "tensor<fp16, [2, 3]> filter", "tensor<fp16, [3, 2]> filter"),
            (5, "[2, 1]", "[1, 2]"),
            (5, "[2, 1]", "[2]"),
            (5, "weights/weight.bin", "weights/other.bin"),
            (6, "[3, 0]", "[3]"),
            (6, "[3, 0]", "[3, x]"),
            (6, "0x1p-2", "1e9"),
            (7, "offset = tensor<uint8, [1]>([1]), ", ""),
        ] {
            #expect(throws: (any Error).self, "\(new) in \(index)") { try fixture.replacing(index, old, new).plain() }
        }
        // A constant that reads the old file directly would read other weights.
        var direct = fixture
        direct.statements.append("tensor<fp16, [2]> direct = const()[name = string(\"direct\"), val = tensor<fp16, [2]>(\(fixture.blob(64)))];")
        #expect(throws: (any Error).self) { try direct.plain() }
        // In the form of the new constants as well.
        direct.statements[direct.statements.count - 1] = "tensor<fp16, [2]> direct = const()[name = string(\"direct\"), "
            + "val = tensor<fp16, [2]>(BLOBFILE(path = string(\"@model_path/weights/weight.bin\"), offset = uint64(64)))];"
        #expect(throws: (any Error).self) { try direct.plain() }
        var nothing = fixture
        nothing.statements.removeSubrange(5 ... 7)
        #expect(throws: (any Error).self) { try nothing.plain() }
    }

    @Test func `refuses a file whose sizes do not fit`() throws {
        let fixture = PackedModelFixture()
        let reference = fixture.blob(64)
        for offset in ["0", "65", "4096", "9223372036854775744", "18446744073709551552", "-64"] {
            #expect(throws: (any Error).self, "offset \(offset)") {
                try fixture.replacing(5, reference, "\(PackedModelFixture.weightsReference)\(offset)))").plain()
            }
        }
        // More elements than there are, also so many that their number overflows.
        for shape in ["[2, 300]", "[2, 4611686018427387904]", "[2, 0]", "[2, -3]"] {
            #expect(throws: (any Error).self, "shape \(shape)") { try fixture.replacing(5, "[2, 3]", shape).plain() }
        }
        // The description: its mark, type, size and place of the data.
        for (offset, value) in [(64, UInt8(0)), (68, 1), (72, 7), (79, 0xFF), (80, 0), (87, 0xFF)] {
            var changed = fixture
            changed.weights[offset] = value
            #expect(throws: (any Error).self, "byte \(offset)") { try changed.plain() }
        }
        for count in [0, 63, 64, 128, 130, fixture.weights.count - 1] {
            var short = fixture
            short.weights = fixture.weights.prefix(count)
            #expect(throws: (any Error).self, "\(count) bytes") { try short.plain() }
        }
    }
}
