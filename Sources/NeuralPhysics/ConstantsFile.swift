import Foundation

/// `constants/<seed>.safetensors` beside the episodes: its bodies' `BodyConstants`, found once from the seed's world
/// (`PileScene.world` builds every body's shape: 40 ms and more for a pile, which the loader paid at each batch).
/// Derived data, so it can be deleted; `constants(seed:far:)` makes and keeps it when it's missing.
extension BodyConstants {
    /// kind 3, extents 3, log mass, log moments 3, friction, restitution, radius, and 3 zeros.
    package static let width = 16
}

extension Dataset {
    private func constantsURL(seed: UInt64) -> URL { root.appendingPathComponent("constants/\(seed).safetensors") }

    /// The seed's constants: from their file, or found from its world and kept in one.
    package func constants(seed: UInt64, far: Bool) throws -> [BodyConstants] {
        let url = constantsURL(seed: seed)
        if FileManager.default.fileExists(atPath: url.path) {
            let (tensors, _) = try SafeTensors.read(url)
            guard let info = tensors["info"]?.int32s, info.count == 2, let rows = tensors["constants"]?.floats else {
                throw DatasetError(description: "constants/\(seed).safetensors is missing a tensor")
            }
            if Int(info[1]) == PileScene.version, rows.count == Int(info[0]) * BodyConstants.width {
                return (0..<Int(info[0])).map { i in
                    let r = i * BodyConstants.width
                    var c = BodyConstants()
                    c.kind = SIMD3(rows[r], rows[r + 1], rows[r + 2])
                    c.extents = SIMD3(rows[r + 3], rows[r + 4], rows[r + 5])
                    c.logMass = rows[r + 6]
                    c.logMoments = SIMD3(rows[r + 7], rows[r + 8], rows[r + 9])
                    c.friction = rows[r + 10]
                    c.restitution = rows[r + 11]
                    c.radius = rows[r + 12]
                    return c
                }
            }
        }
        let spec = PileScene.spec(seed: seed, far: far)
        let constants = BodyConstants.of(spec, PileScene.world(spec))
        let rows = constants.flatMap { c -> [Float] in
            [c.kind.x, c.kind.y, c.kind.z, c.extents.x, c.extents.y, c.extents.z, c.logMass, c.logMoments.x, c.logMoments.y, c.logMoments.z,
             c.friction, c.restitution, c.radius, 0, 0, 0]
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp")
        try? FileManager.default.removeItem(at: temp)
        try SafeTensors.write([
            SafeTensors.Tensor("constants", rows, shape: [constants.count, BodyConstants.width]),
            SafeTensors.Tensor("info", [Int32(constants.count), Int32(PileScene.version)], shape: [2])
        ], to: temp)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: url)
        }
        return constants
    }
}
