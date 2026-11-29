import XCTest
import MLX
import MLXNN
@testable import NeuralPhysics

final class GNNWeightPackTests: XCTestCase {
    private func normaliser() -> Normaliser {
        var state: UInt64 = 12345
        func next() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(state >> 40) / Float(1 << 24)
        }
        func mean(_ n: Int) -> [Float] { (0..<n).map { _ in next() * 4 - 2 } }
        func std(_ n: Int) -> [Float] { (0..<n).map { _ in next() * 3 + 0.1 } }
        return Normaliser(nodeMean: mean(FeatureLayout.node), nodeStd: std(FeatureLayout.node),
                          edgeMean: mean(FeatureLayout.edge), edgeStd: std(FeatureLayout.edge),
                          targetMean: mean(FeatureLayout.target), targetStd: std(FeatureLayout.target))
    }

    private func values(_ a: MLXArray) -> [Float] {
        let f = a.asType(.float32)
        eval(f)
        return f.asArray(Float.self)
    }

    private func assertBits(_ a: [Float], _ b: [Float], _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.count, b.count, what, file: file, line: line)
        guard a.count == b.count else { return }
        for k in 0..<a.count where a[k].bitPattern != b[k].bitPattern {
            XCTFail("\(what): element \(k) is \(a[k]), expected \(b[k])", file: file, line: line)
            return
        }
    }

    /// Rebuilds [out, in] from a pack's [in][out] entry (columns `cols` of it).
    private func rebuilt(_ pack: GNNWeightPack, _ name: String, columns cols: Range<Int>? = nil) -> [Float] {
        let e = pack.entry(name)
        let v = pack.floats(name)
        let c = cols ?? 0..<e.columns
        var out = [Float](repeating: 0, count: c.count * e.rows)
        for o in 0..<c.count {
            for i in 0..<e.rows { out[o * e.rows + i] = v[i * e.columns + c.lowerBound + o] }
        }
        return out
    }

    /// Checks every tensor of the module against the pack; `round` maps a Dense value to what the pack stores it as.
    private func check(_ m: ContactGNN, _ n: Normaliser, _ pack: GNNWeightPack, round: (Float) -> Float) {
        let w = m.config.width
        func dense(_ name: String, _ l: Linear) {
            assertBits(rebuilt(pack, "\(name).weight"), values(l.weight).map(round), "\(name).weight")
            assertBits(pack.floats("\(name).bias"), values(l.bias!).map(round), "\(name).bias")
        }
        func norm(_ name: String, _ l: LayerNorm) {
            assertBits(pack.floats("\(name).weight"), values(l.weight ?? MLXArray.ones([w])), "\(name).weight")
            assertBits(pack.floats("\(name).bias"), values(l.bias ?? MLXArray.zeros([w])), "\(name).bias")
        }
        func block(_ name: String, _ b: GNNBlock) {
            dense("\(name).first", b.first)
            dense("\(name).second", b.second)
            norm("\(name).norm", b.norm)
        }
        block("nodeEncoder", m.nodeEncoder)
        block("edgeEncoder", m.edgeEncoder)
        for (r, round1) in m.processors.enumerated() {
            let p = "rounds.\(r)."
            let first = round1.edgeUpdate.first
            let full = values(first.weight).map(round)
            let inAll = 3 * w
            func part(_ cols: Range<Int>) -> [Float] {
                var out = [Float](repeating: 0, count: w * cols.count)
                for o in 0..<w { for i in 0..<cols.count { out[o * cols.count + i] = full[o * inAll + cols.lowerBound + i] } }
                return out
            }
            assertBits(rebuilt(pack, p + "edgeE.weight"), part(0..<w), p + "edgeE.weight")
            assertBits(pack.floats(p + "edgeE.bias"), values(first.bias!).map(round), p + "edgeE.bias")
            assertBits(rebuilt(pack, p + "edgeSR.weight", columns: 0..<w), part(w..<(2 * w)), p + "edgeSR sender")
            assertBits(rebuilt(pack, p + "edgeSR.weight", columns: w..<(2 * w)), part((2 * w)..<(3 * w)), p + "edgeSR receiver")
            dense(p + "edgeSecond", round1.edgeUpdate.second)
            norm(p + "edgeNorm", round1.edgeUpdate.norm)
            block(p + "node", round1.nodeUpdate)
        }
        dense("decoderHidden", m.decoderHidden)
        dense("decoderOut", m.decoderOut)
        assertBits(pack.floats("normaliser.nodeMean"), n.nodeMean, "nodeMean")
        assertBits(pack.floats("normaliser.nodeStd"), n.nodeStd, "nodeStd")
        assertBits(pack.floats("normaliser.edgeMean"), n.edgeMean, "edgeMean")
        assertBits(pack.floats("normaliser.edgeStd"), n.edgeStd, "edgeStd")
        assertBits(pack.floats("normaliser.targetMean"), n.targetMean, "targetMean")
        assertBits(pack.floats("normaliser.targetStd"), n.targetStd, "targetStd")
    }

    func testFloat32PackRebuildsTheModule() {
        let m = ContactGNN(width: 64, rounds: 2)
        let n = normaliser()
        let pack = GNNWeightPack(m, normaliser: n)
        XCTAssertEqual(pack.width, 64)
        XCTAssertEqual(pack.rounds, 2)
        check(m, n, pack, round: { $0 })
    }

    func testFloat16PackRoundsEachWeight() {
        let m = ContactGNN(width: 64, rounds: 2)
        let n = normaliser()
        let pack = GNNWeightPack(m, normaliser: n, element: .float16)
        check(m, n, pack, round: { Float(Float16($0)) })
        for e in pack.entries {
            let isNorm = e.name.contains("Norm.") || e.name.contains(".norm.") || e.name.hasPrefix("normaliser.")
            XCTAssertEqual(e.element, isNorm ? .float32 : .float16, e.name)
        }
    }

    func testLayout() {
        for rounds in [1, 3] {
            let pack = GNNWeightPack(ContactGNN(width: 32, rounds: rounds), normaliser: normaliser())
            XCTAssertEqual(pack.entries.count, 12 + 13 * rounds + 4 + 6)
            XCTAssertEqual(Set(pack.entries.map(\.name)).count, pack.entries.count)
            var end = 0
            for e in pack.entries {
                XCTAssertEqual(e.offset % 64, 0, e.name)
                XCTAssertGreaterThanOrEqual(e.offset, end, e.name)
                XCTAssertLessThan(e.offset - end, 64, e.name)
                for b in end..<e.offset { XCTAssertEqual(pack.bytes[b], 0, "gap before \(e.name)") }
                end = e.offset + e.count * e.element.size
            }
            XCTAssertEqual(pack.bytes.count, (end + 63) / 64 * 64)
        }
    }
}
