// The host's MIL program of an E5 model in a form that the compiler of an iOS 26
// guest takes. Read from the errors of iOS 26.6.2's own compiler on the CPU:
//
// - It does not finish a program with packed weights
//   (`constexpr_blockwise_shift_scale`): BNNS works on it without an end. With
//   the same values as plain fp16 constants it compiles in a quarter of a second.
// - It refuses an operation on an 8-bit integer tensor ("Operation type
//   ios17.cast does not exist in opset ios18"). Only a cast of one is accepted,
//   so an `expand_dims` whose result is only cast moves behind the cast.
//
// Neither change alters a value. Anything else this program form would need is
// refused, because it has not been shown to compile.

import Foundation
import VPhonePatchKit

struct CustomFirmwarePlainModelProgram {
    let program: Data
    let weights: Data

    /// The largest of macOS 27's E5 text models has 0.4 MiB of program and
    /// 5.4 MiB of weights, 10.4 MiB once they are plain.
    static let maximumPlainWeightsSize = 64 << 20

    private static let packedConstant = "constexpr_blockwise_shift_scale"
    /// What may give or take an 8-bit integer tensor.
    private static let integerOperations: Set<String> = ["pixel_buffer_to_tensor", "const", "cast"]

    /// - Parameters:
    ///   - weightsPath: the one file `program` reads, relative to its folder.
    ///   - model: the model's name, for errors.
    init(program source: Data, weights packed: Data, weightsPath: String, model: String) throws {
        func refusal(_ reason: String) -> PatcherError { .invalidFormat("\(model): \(reason)") }
        guard let text = String(data: source, encoding: .utf8) else { throw refusal("its program is not text") }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blobs = BlobFile(packed: packed, path: weightsPath)

        for index in lines.indices where lines[index].contains(Self.packedConstant) {
            guard let statement = Statement(lines[index]), statement.operation == Self.packedConstant,
                  statement.arguments.count == 3, let data = statement["data"].flatMap(Tensor.init),
                  let offset = statement["offset"].flatMap(Tensor.init), let scale = statement["scale"].flatMap(Tensor.init),
                  statement.type == "tensor<fp16, \(data.shapeText)>", data.element == "uint8", offset.element == "uint8", scale.element == "fp16",
                  offset.shape == scale.shape, let channels = data.shape.first, let factors = offset.shape.first,
                  offset.shape.count == data.shape.count, factors == 1 || factors == channels, offset.shape.dropFirst().allSatisfy({ $0 == 1 })
            else { throw refusal("line \(index + 1) packs weights in a form that is not known") }
            do {
                let place = try blobs.appendPlain(
                    values: blobs.numbers(of: data), offsets: blobs.numbers(of: offset), scales: blobs.numbers(of: scale), channels: channels,
                )
                lines[index] = statement.indent + "\(statement.type) \(statement.name) = const()[name = string(\"\(statement.name)\"), "
                    + "val = \(statement.type)(BLOBFILE(path = string(\"@model_path/\(weightsPath)\"), offset = uint64(\(place))))];"
            } catch let error as BlobFile.Fault {
                throw refusal("line \(index + 1): \(error.reason)")
            }
        }
        guard blobs.plainCount > 0 else { throw refusal("it has no packed weights") }

        for index in lines.indices {
            guard let expand = Statement(lines[index]), expand.operation == "expand_dims", expand.isInteger else { continue }
            let uses = lines.indices.filter { $0 != index && Self.names(expand.name, in: lines[$0]) }
            guard uses.count == 1, let use = uses.first, use > index, let cast = Statement(lines[use]), cast.operation == "cast",
                  cast["x"] == expand.name, let kind = cast["dtype"], let input = expand["x"], let axes = expand["axes"],
                  let output = Tensor.type(cast.type),
                  let shape = lines[..<index].lazy.compactMap(Statement.init).first(where: { $0.name == input }).flatMap({ Tensor.type($0.type)?.shapeText })
            else { throw refusal("line \(index + 1) reshapes integers in a form that is not known") }
            lines[index] = ""
            lines[use] = "\(cast.indent)tensor<\(output.element), \(shape)> \(expand.name) = cast(dtype = \(kind), x = \(input));\n"
                + "\(cast.indent)\(cast.type) \(cast.name) = expand_dims(x = \(expand.name), axes = \(axes));"
        }

        lines = lines.flatMap { $0.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) }
        var integers: Set<String> = []
        for (index, line) in lines.enumerated() {
            guard let statement = Statement(line) else {
                guard !line.contains("constexpr_"), !line.contains("BLOBFILE(") else { throw refusal("line \(index + 1) has weights in a form that is not known") }
                continue
            }
            if statement.isInteger { integers.insert(statement.name) }
            guard Self.integerOperations.contains(statement.operation)
                || !statement.isInteger && !statement.arguments.contains(where: { integers.contains($0.value) })
            else { throw refusal("\(statement.operation) in line \(index + 1) works on 8-bit integers") }
            guard !statement.operation.hasPrefix("constexpr_") else { throw refusal("line \(index + 1) has weights in a form that is not known") }
            // Only the constants written above read the new weights file.
            let blobReferences = line.components(separatedBy: "BLOBFILE(").count - 1
            guard blobReferences == 0 || blobReferences == 1 && line.contains("BLOBFILE(path = string(\"@model_path/\(weightsPath)\"), offset = uint64(") else {
                throw refusal("line \(index + 1) reads weights that are not packed")
            }
        }
        program = Data(lines.joined(separator: "\n").utf8)
        weights = blobs.finished()
    }

    /// Whether `line` has `name` as a whole word outside its strings.
    private static func names(_ name: String, in line: String) -> Bool {
        func isWord(_ character: Character?) -> Bool { character.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false }
        return line.split(separator: "\"", omittingEmptySubsequences: false).enumerated().contains { index, part in
            guard index % 2 == 0 else { return false }
            var rest = part
            while let found = rest.range(of: name) {
                if !isWord(part[..<found.lowerBound].last), !isWord(part[found.upperBound...].first) { return true }
                rest = part[found.upperBound...]
            }
            return false
        }
    }
}

// MARK: - Program text

/// `type name = operation(a = x, b = y)[attributes];`, the form of every
/// statement of a compiled model's program, one to a line.
private struct Statement {
    let indent: String
    let type: String
    let name: String
    let operation: String
    let arguments: [(name: String, value: String)]

    subscript(argument: String) -> String? {
        let values = arguments.filter { $0.name == argument }
        return values.count == 1 ? values[0].value : nil
    }

    var isInteger: Bool { ["uint8", "int8"].contains(Tensor.type(type)?.element) }

    init?(_ line: String) {
        let body = line.drop { $0 == " " || $0 == "\t" }
        guard body.hasSuffix(";"), let equals = body.range(of: " = "), let space = body[..<equals.lowerBound].lastIndex(of: " "),
              let open = body[equals.upperBound...].firstIndex(of: "("),
              let parts = Self.arguments(body[body.index(after: open)...])
        else { return nil }
        indent = String(line[..<body.startIndex])
        type = String(body[..<space])
        name = String(body[body.index(after: space) ..< equals.lowerBound])
        operation = String(body[equals.upperBound ..< open])
        var arguments: [(name: String, value: String)] = []
        for part in parts {
            guard let separator = part.firstIndex(of: "=") else { return nil }
            arguments.append((
                part[..<separator].trimmingCharacters(in: .whitespaces),
                part[part.index(after: separator)...].trimmingCharacters(in: .whitespaces),
            ))
        }
        self.arguments = arguments
    }

    /// The parts between the commas of the outermost level, up to the bracket
    /// that closes the list `text` starts in.
    private static func arguments(_ text: Substring) -> [Substring]? {
        var parts: [Substring] = []
        var depth = 0
        var quoted = false
        var start = text.startIndex
        for index in text.utf8.indices {
            switch text.utf8[index] {
            case UInt8(ascii: "\""): quoted.toggle()
            case _ where quoted: continue
            case UInt8(ascii: "("), UInt8(ascii: "["), UInt8(ascii: "<"), UInt8(ascii: "{"): depth += 1
            case UInt8(ascii: ")") where depth == 0:
                if start < index { parts.append(text[start ..< index]) }
                return parts
            case UInt8(ascii: ")"), UInt8(ascii: "]"), UInt8(ascii: ">"), UInt8(ascii: "}"): depth -= 1
            case UInt8(ascii: ",") where depth == 0:
                parts.append(text[start ..< index])
                start = text.utf8.index(after: index)
            default: continue
            }
        }
        return nil
    }
}

/// `tensor<element, [shape]>(content)`.
private struct Tensor {
    let element: String
    let shapeText: String
    let shape: [Int]
    let content: String

    init?(_ text: String) {
        guard let end = text.range(of: ">("), text.hasSuffix(")"), let type = Self.type(String(text[...end.lowerBound])) else { return nil }
        (element, shapeText) = type
        shape = shapeText.dropFirst().dropLast().split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        content = String(text[end.upperBound...].dropLast())
        guard !shape.isEmpty, shape.allSatisfy({ $0 > 0 }), "[\(shape.map(String.init).joined(separator: ", "))]" == shapeText else { return nil }
    }

    static func type(_ text: String) -> (element: String, shapeText: String)? {
        guard text.hasPrefix("tensor<"), text.hasSuffix("]>"), let comma = text.firstIndex(of: ",") else { return nil }
        return (
            String(text[text.index(text.startIndex, offsetBy: 7) ..< comma]),
            text[text.index(after: comma)...].dropLast().trimmingCharacters(in: .whitespaces),
        )
    }

    /// The number of elements, or nil when it is more than `limit`.
    func count(upTo limit: Int) -> Int? {
        var count = 1
        for dimension in shape {
            let (product, overflow) = count.multipliedReportingOverflow(by: dimension)
            guard !overflow, product <= limit else { return nil }
            count = product
        }
        return count
    }
}

// MARK: - Weights

/// A MIL weights file: a 64-byte header with the number of blobs, then blobs,
/// each a 64-byte description at a 64-byte boundary with its data behind it.
private struct BlobFile {
    struct Fault: Error { let reason: String }

    private static let unit = 64
    private static let sentinel: UInt32 = 0xDEAD_BEEF
    private static let types: [String: (code: UInt32, width: Int)] = ["fp16": (1, 2), "uint8": (3, 1)]

    let packed: Data
    let path: String
    private var plain: Data
    private(set) var plainCount = 0

    init(packed: Data, path: String) {
        self.packed = packed
        self.path = path
        plain = Data(count: Self.unit)
    }

    /// The elements of a constant, from the text or from the file.
    func numbers(of tensor: Tensor) throws -> [Double] {
        guard let type = Self.types[tensor.element] else { throw Fault(reason: "\(tensor.element) is not a known type of weights") }
        let isText = tensor.content.hasPrefix("[")
        guard let count = tensor.count(upTo: isText ? tensor.content.utf8.count : packed.count / type.width) else {
            throw Fault(reason: "weights of \(tensor.shapeText) are larger than what holds them")
        }
        if isText {
            let numbers = tensor.content.split { "[], ".contains($0) }.map { Double($0) }
            guard numbers.count == count, !numbers.contains(nil) else { throw Fault(reason: "a constant does not have \(count) numbers") }
            return numbers.compactMap { $0 }
        }
        let offset = try offset(in: tensor.content)
        guard offset >= Self.unit, offset % Self.unit == 0, offset <= packed.count - Self.unit else {
            throw Fault(reason: "weights at \(offset) are outside the \(packed.count) bytes of the file")
        }
        let size = count * type.width
        let start = offset + Self.unit
        guard packed.loadLE(UInt32.self, at: offset) == Self.sentinel, packed.loadLE(UInt32.self, at: offset + 4) == type.code,
              packed.loadLE(UInt64.self, at: offset + 8) == UInt64(size), packed.loadLE(UInt64.self, at: offset + 16) == UInt64(start)
        else { throw Fault(reason: "the file has no \(size) bytes of \(tensor.element) at \(offset)") }
        guard size <= packed.count - start else { throw Fault(reason: "the file ends inside the weights at \(offset)") }
        let bytes = packed.subdata(in: start ..< start + size)
        return type.width == 1 ? bytes.map(Double.init) : stride(from: 0, to: size, by: 2).map {
            Double(Float16(bitPattern: bytes.loadLE(UInt16.self, at: $0)))
        }
    }

    /// `BLOBFILE(path = …("@model_path/<path>"), offset = …(<number>))`
    private func offset(in content: String) throws -> Int {
        let quoted = content.split(separator: "\"", omittingEmptySubsequences: false)
        guard content.hasPrefix("BLOBFILE(path = "), quoted.count == 3, quoted[1] == "@model_path/\(path)",
              let marker = quoted[2].range(of: "offset = "), let open = quoted[2][marker.upperBound...].lastIndex(of: "("),
              let offset = Int(quoted[2][quoted[2].index(after: open)...].prefix { $0 != ")" })
        else { throw Fault(reason: "a constant is not in the weights file") }
        return offset
    }

    /// `(value - offset) * scale` as fp16, with one offset and scale for each
    /// index of the first dimension or for all. Returns where the blob starts.
    mutating func appendPlain(values: [Double], offsets: [Double], scales: [Double], channels: Int) throws -> Int {
        guard channels > 0, values.count % channels == 0, !offsets.isEmpty, offsets.count == scales.count, [1, channels].contains(offsets.count) else {
            throw Fault(reason: "the weights do not fit their scales")
        }
        let size = values.count * 2
        guard plain.count + size + 2 * Self.unit <= CustomFirmwarePlainModelProgram.maximumPlainWeightsSize else {
            throw Fault(reason: "the plain weights are larger than \(CustomFirmwarePlainModelProgram.maximumPlainWeightsSize >> 20) MiB")
        }
        let length = values.count / channels
        var words: [UInt16] = []
        words.reserveCapacity(values.count)
        for channel in 0 ..< channels {
            let factor = offsets.count == 1 ? 0 : channel
            let (offset, scale) = (offsets[factor], scales[factor])
            for index in channel * length ..< (channel + 1) * length {
                let value = Float16((values[index] - offset) * scale)
                guard value.isFinite else { throw Fault(reason: "a weight is too large for fp16") }
                words.append(value.bitPattern.littleEndian)
            }
        }
        plain.append(Data(count: (Self.unit - plain.count % Self.unit) % Self.unit))
        let start = plain.count
        let description = ARM64.encodeU32(Self.sentinel) + ARM64.encodeU32(1) + Self.little(UInt64(size)) + Self.little(UInt64(start + Self.unit))
        plain.append(description + Data(count: Self.unit - description.count))
        words.withUnsafeBytes { plain.append(contentsOf: $0) }
        plainCount += 1
        return start
    }

    /// The file: its header has the number of blobs and version 2.
    func finished() -> Data {
        var file = plain
        file.replaceSubrange(0 ..< 8, with: ARM64.encodeU32(UInt32(plainCount)) + ARM64.encodeU32(2))
        return file
    }

    private static func little(_ value: UInt64) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
}
