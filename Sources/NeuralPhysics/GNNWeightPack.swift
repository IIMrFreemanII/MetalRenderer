import Foundation
import MLX
import MLXNN

/// The contact GNN's weights and its normaliser in one byte array, laid out for the engine's kernels (the neural GPU stepper): each tensor an entry at a 64-byte-aligned offset.
package struct GNNWeightPack {
    package enum Element: String {
        case float32, float16
        package var size: Int { self == .float32 ? 4 : 2 }
    }

    /// One tensor: `rows` x `columns`, row-major, starting `offset` bytes into `bytes`.
    package struct Entry: Equatable {
        package let name: String
        package let offset: Int
        package let rows: Int
        package let columns: Int
        package let element: Element
        package var count: Int { rows * columns }
    }

    package let width: Int
    package let rounds: Int
    /// The LayerNorms' epsilon (all of them equal; precondition).
    package let eps: Float
    /// What the Dense layers' weights and biases are stored in. LayerNorm parameters and the normaliser are always float32.
    package let element: Element
    package let entries: [Entry]
    package let bytes: [UInt8]
    package static let alignment = 64

    package init(_ m: ContactGNN, normaliser: Normaliser, element: Element = .float32) {
        let w = m.config.width
        width = w
        rounds = m.config.rounds
        self.element = element
        let eps = m.nodeEncoder.norm.eps

        var entries: [Entry] = []
        var bytes: [UInt8] = []

        func floats(_ a: MLXArray) -> [Float] {
            let f = a.asType(.float32)
            eval(f)
            return f.asArray(Float.self)
        }
        func add(_ name: String, rows: Int, columns: Int, _ values: [Float], _ e: Element) {
            precondition(values.count == rows * columns, "\(name): \(values.count) values for \(rows) x \(columns)")
            let a = GNNWeightPack.alignment
            bytes.append(contentsOf: [UInt8](repeating: 0, count: (a - bytes.count % a) % a))
            entries.append(Entry(name: name, offset: bytes.count, rows: rows, columns: columns, element: e))
            switch e {
            case .float32:
                for v in values { withUnsafeBytes(of: v.bitPattern.littleEndian) { bytes.append(contentsOf: $0) } }
            case .float16:
                for v in values { withUnsafeBytes(of: Float16(v).bitPattern.littleEndian) { bytes.append(contentsOf: $0) } }
            }
        }
        /// A Linear's weight [out, in] as [in][out] (its input columns `inputs` only), and its bias.
        func dense(_ name: String, _ l: Linear, inputs: Range<Int>? = nil) {
            let out = l.weight.dim(0), inAll = l.weight.dim(1)
            let r = inputs ?? 0..<inAll
            let src = floats(l.weight)
            var t = [Float](repeating: 0, count: r.count * out)
            for o in 0..<out {
                for i in 0..<r.count { t[i * out + o] = src[o * inAll + r.lowerBound + i] }
            }
            add("\(name).weight", rows: r.count, columns: out, t, element)
            guard let b = l.bias else { preconditionFailure("\(name): no bias") }
            add("\(name).bias", rows: 1, columns: out, floats(b), element)
        }
        func norm(_ name: String, _ n: LayerNorm) {
            precondition(n.eps == eps, "\(name): eps differs")
            add("\(name).weight", rows: 1, columns: w, floats(n.weight ?? MLXArray.ones([w])), .float32)
            add("\(name).bias", rows: 1, columns: w, floats(n.bias ?? MLXArray.zeros([w])), .float32)
        }
        func block(_ name: String, _ b: GNNBlock) {
            dense("\(name).first", b.first)
            dense("\(name).second", b.second)
            norm("\(name).norm", b.norm)
        }

        block("nodeEncoder", m.nodeEncoder)
        block("edgeEncoder", m.edgeEncoder)
        for (r, round) in m.processors.enumerated() {
            let p = "rounds.\(r)."
            let first = round.edgeUpdate.first
            dense(p + "edgeE", first, inputs: 0..<w)
            // The sender and receiver parts side by side: [W in][2W out].
            let all = floats(first.weight)
            let inAll = first.weight.dim(1)
            var sr = [Float](repeating: 0, count: w * 2 * w)
            for o in 0..<w {
                for i in 0..<w {
                    sr[i * 2 * w + o] = all[o * inAll + w + i]
                    sr[i * 2 * w + w + o] = all[o * inAll + 2 * w + i]
                }
            }
            add(p + "edgeSR.weight", rows: w, columns: 2 * w, sr, element)
            dense(p + "edgeSecond", round.edgeUpdate.second)
            norm(p + "edgeNorm", round.edgeUpdate.norm)
            block(p + "node", round.nodeUpdate)
        }
        dense("decoderHidden", m.decoderHidden)
        dense("decoderOut", m.decoderOut)
        add("normaliser.nodeMean", rows: 1, columns: FeatureLayout.node, normaliser.nodeMean, .float32)
        add("normaliser.nodeStd", rows: 1, columns: FeatureLayout.node, normaliser.nodeStd, .float32)
        add("normaliser.edgeMean", rows: 1, columns: FeatureLayout.edge, normaliser.edgeMean, .float32)
        add("normaliser.edgeStd", rows: 1, columns: FeatureLayout.edge, normaliser.edgeStd, .float32)
        add("normaliser.targetMean", rows: 1, columns: FeatureLayout.target, normaliser.targetMean, .float32)
        add("normaliser.targetStd", rows: 1, columns: FeatureLayout.target, normaliser.targetStd, .float32)

        let a = GNNWeightPack.alignment
        bytes.append(contentsOf: [UInt8](repeating: 0, count: (a - bytes.count % a) % a))
        self.eps = eps
        self.entries = entries
        self.bytes = bytes
    }

    /// The entry of this name; preconditionFailure if none.
    package func entry(_ name: String) -> Entry {
        guard let e = entries.first(where: { $0.name == name }) else { preconditionFailure("no weight entry \(name)") }
        return e
    }

    /// An entry's values widened to Float (for tests and the CPU side).
    package func floats(_ name: String) -> [Float] {
        let e = entry(name)
        return bytes.withUnsafeBytes { raw in
            (0..<e.count).map { k in
                let at = e.offset + k * e.element.size
                switch e.element {
                case .float32: return Float(bitPattern: raw.loadUnaligned(fromByteOffset: at, as: UInt32.self))
                case .float16: return Float(Float16(bitPattern: raw.loadUnaligned(fromByteOffset: at, as: UInt16.self)))
                }
            }
        }
    }
}
