import Foundation

/// `contacts/<seed>.safetensors` beside the episodes (the narrow phase's; the probe's in `contacts-probe/`): derived data
/// (`StepContacts.find`, `ContactProbe.find` make it again), so it can be deleted.
extension Dataset {
    private static func folder(_ source: ContactSource) -> String { source == .narrow ? "contacts" : "contacts-\(source.rawValue)" }

    private func contactsURL(seed: UInt64, _ source: ContactSource) -> URL {
        root.appendingPathComponent("\(Dataset.folder(source))/\(seed).safetensors")
    }

    package func hasContacts(seed: UInt64, source: ContactSource = .narrow) -> Bool {
        FileManager.default.fileExists(atPath: contactsURL(seed: seed, source).path)
    }

    /// Written to a temporary file beside the target, then renamed over it.
    package func writeContacts(_ c: StepContacts, seed: UInt64, source: ContactSource = .narrow) throws {
        let url = contactsURL(seed: seed, source)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp")
        try? FileManager.default.removeItem(at: temp)
        try SafeTensors.write([
            SafeTensors.Tensor("pairStarts", c.pairStarts, shape: [c.pairStarts.count]),
            SafeTensors.Tensor("pairBodies", c.pairBodies, shape: [c.pairBodies.count / 2, 2]),
            SafeTensors.Tensor("pairData", c.pairData, shape: [c.pairData.count / StepContacts.pairWidth, StepContacts.pairWidth]),
            SafeTensors.Tensor("flags", c.flags, shape: [c.steps, c.bodyCount]),
            SafeTensors.Tensor("info", [Int32(c.steps), Int32(c.bodyCount), Int32(PileScene.version)], shape: [3])
        ], metadata: ["pileVersion": String(PileScene.version), "contacts": source.rawValue], to: temp)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: url)
        }
    }

    /// The seed's contacts; refuses a file made by another `PileScene.version`.
    package func readContacts(seed: UInt64, source: ContactSource = .narrow) throws -> StepContacts {
        let name = "\(Dataset.folder(source))/\(seed).safetensors"
        let (tensors, _) = try SafeTensors.read(contactsURL(seed: seed, source))
        guard let info = tensors["info"]?.int32s, info.count == 3, let starts = tensors["pairStarts"], let bodies = tensors["pairBodies"],
              let data = tensors["pairData"], let flags = tensors["flags"] else {
            throw DatasetError(description: "\(name) is missing a tensor")
        }
        guard Int(info[2]) == PileScene.version else {
            throw DatasetError(description: "\(name) was made with pileVersion \(info[2]), this build's is \(PileScene.version): prepare it again")
        }
        var c = StepContacts(steps: Int(info[0]), bodyCount: Int(info[1]))
        c.pairStarts = starts.int32s
        c.pairBodies = bodies.int32s
        c.pairData = data.floats
        c.flags = flags.uint32s
        let pairs = Int(c.pairStarts.last ?? 0)
        guard c.pairStarts.count == c.steps + 1, c.flags.count == c.steps * c.bodyCount,
              pairs * 2 == c.pairBodies.count, pairs * StepContacts.pairWidth == c.pairData.count else {
            throw DatasetError(description: "\(name): its sizes don't agree")
        }
        return c
    }
}
