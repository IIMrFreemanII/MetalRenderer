import Foundation

/// A plain-Swift safetensors writer and reader (F32, U32, I32, U64; little endian), so that the tests needn't load
/// MLX's Metal library. MLX's `loadArrays` reads the same files.
package enum SafeTensors {
    package enum DType: String {
        case f32 = "F32", u32 = "U32", i32 = "I32", u64 = "U64"
        package var size: Int { self == .u64 ? 8 : 4 }
    }

    package struct Tensor {
        package var name: String
        package var dtype: DType
        package var shape: [Int]
        package var data: Data

        package init(name: String, dtype: DType, shape: [Int], data: Data) {
            self.name = name
            self.dtype = dtype
            self.shape = shape
            self.data = data
        }

        package init(_ name: String, _ values: [Float], shape: [Int]) { self.init(name, .f32, values, shape) }
        package init(_ name: String, _ values: [UInt32], shape: [Int]) { self.init(name, .u32, values, shape) }
        package init(_ name: String, _ values: [Int32], shape: [Int]) { self.init(name, .i32, values, shape) }
        package init(_ name: String, _ values: [UInt64], shape: [Int]) { self.init(name, .u64, values, shape) }

        private init<T>(_ name: String, _ dtype: DType, _ values: [T], _ shape: [Int]) {
            precondition(shape.reduce(1, *) == values.count, "\(name): shape \(shape) doesn't fit \(values.count) values")
            self.init(name: name, dtype: dtype, shape: shape, data: values.withUnsafeBytes { Data($0) })
        }

        package var floats: [Float] { values(.f32) }
        package var uint32s: [UInt32] { values(.u32) }
        package var int32s: [Int32] { values(.i32) }
        package var uint64s: [UInt64] { values(.u64) }

        private func values<T>(_ expected: DType) -> [T] {
            precondition(dtype == expected, "\(name) is \(dtype.rawValue), not \(expected.rawValue)")
            return [T](unsafeUninitializedCapacity: data.count / MemoryLayout<T>.stride) { buffer, count in
                count = data.count / MemoryLayout<T>.stride
                _ = data.copyBytes(to: UnsafeMutableRawBufferPointer(buffer))
            }
        }
    }

    package struct Failure: Error, CustomStringConvertible {
        package var description: String
    }

    /// Writes the tensors (in name order) and the metadata to `url`.
    package static func write(_ tensors: [Tensor], metadata: [String: String] = [:], to url: URL) throws {
        var header: [String: Any] = [:]
        if !metadata.isEmpty { header["__metadata__"] = metadata }
        var offset = 0
        let ordered = tensors.sorted { $0.name < $1.name }
        for t in ordered {
            header[t.name] = ["dtype": t.dtype.rawValue, "shape": t.shape, "data_offsets": [offset, offset + t.data.count]] as [String: Any]
            offset += t.data.count
        }
        var json = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        json.append(Data(repeating: 0x20, count: (8 - json.count % 8) % 8))
        var file = Data()
        withUnsafeBytes(of: UInt64(json.count).littleEndian) { file.append(contentsOf: $0) }
        file.append(json)
        for t in ordered { file.append(t.data) }
        try file.write(to: url)
    }

    /// The tensors by name, and the metadata.
    package static func read(_ url: URL) throws -> (tensors: [String: Tensor], metadata: [String: String]) {
        let file = try Data(contentsOf: url, options: .mappedIfSafe)
        guard file.count >= 8 else { throw Failure(description: "\(url.lastPathComponent): too short for a safetensors file") }
        let length = Int(file.prefix(8).enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) })
        guard 8 + length <= file.count else { throw Failure(description: "\(url.lastPathComponent): the header is cut off") }
        let start = file.startIndex
        let json = try JSONSerialization.jsonObject(with: file[(start + 8)..<(start + 8 + length)])
        guard let header = json as? [String: Any] else { throw Failure(description: "\(url.lastPathComponent): bad header") }
        let body = file[(start + 8 + length)...]
        var tensors: [String: Tensor] = [:], metadata: [String: String] = [:]
        for (name, value) in header {
            if name == "__metadata__" {
                metadata = value as? [String: String] ?? [:]
                continue
            }
            guard let entry = value as? [String: Any], let code = entry["dtype"] as? String, let dtype = DType(rawValue: code),
                  let shape = entry["shape"] as? [Int], let offsets = entry["data_offsets"] as? [Int], offsets.count == 2,
                  offsets[0] >= 0, offsets[0] <= offsets[1], offsets[1] <= body.count else {
                throw Failure(description: "\(url.lastPathComponent): bad entry \(name)")
            }
            guard shape.reduce(1, *) * dtype.size == offsets[1] - offsets[0] else {
                throw Failure(description: "\(url.lastPathComponent): \(name)'s shape doesn't fit its bytes")
            }
            let from = body.startIndex + offsets[0], to = body.startIndex + offsets[1]
            tensors[name] = Tensor(name: name, dtype: dtype, shape: shape, data: Data(body[from..<to]))
        }
        return (tensors, metadata)
    }
}
