import Foundation
import Physics

/// `seed % 10`: 0 to 7 train, 8 validation, 9 test.
package enum DatasetSplit: String, Codable {
    case train, val, test

    package init(seed: UInt64) {
        switch seed % 10 {
        case 8: self = .val
        case 9: self = .test
        default: self = .train
        }
    }
}

package struct DatasetIndex: Codable {
    package struct Entry: Codable {
        package var seed: UInt64
        package var file: String
        package var bodies: Int
        package var steps: Int
        package var split: DatasetSplit
        package var far: Bool
        package var seconds: Double

        package init(seed: UInt64, file: String, bodies: Int, steps: Int, split: DatasetSplit, far: Bool, seconds: Double) {
            self.seed = seed
            self.file = file
            self.bodies = bodies
            self.steps = steps
            self.split = split
            self.far = far
            self.seconds = seconds
        }
    }

    /// The index file's own format.
    package static let format = 1

    package var version: Int
    package var pileVersion: Int
    package var stepLength: Float
    package var substeps: Int
    package var episodes: [Entry]

    package init(version: Int = DatasetIndex.format, pileVersion: Int = PileScene.version, stepLength: Float = PhysicsWorld.stepLength,
                 substeps: Int = 16, episodes: [Entry] = []) {
        self.version = version
        self.pileVersion = pileVersion
        self.stepLength = stepLength
        self.substeps = substeps
        self.episodes = episodes
    }
}

package struct DatasetError: Error, CustomStringConvertible {
    package var description: String
}

/// A folder of episodes: `index.json` and `episodes/<seed>.safetensors`.
package struct Dataset {
    package let root: URL
    package private(set) var index: DatasetIndex

    /// `~/MetalRendererNeuralPhysics/datasets/<name>`.
    package static func defaultRoot(name: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("MetalRendererNeuralPhysics/datasets/\(name)")
    }

    private var indexURL: URL { root.appendingPathComponent("index.json") }
    private func shardURL(_ file: String) -> URL { root.appendingPathComponent(file) }

    /// An existing dataset, or a new empty one (its folder made, its index written) when there is none yet.
    package static func create(root: URL) throws -> Dataset {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("episodes"), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("index.json").path) { return try open(root: root) }
        let dataset = Dataset(root: root, index: DatasetIndex())
        try dataset.writeIndex()
        return dataset
    }

    package static func open(root: URL) throws -> Dataset {
        let url = root.appendingPathComponent("index.json")
        guard FileManager.default.fileExists(atPath: url.path) else { throw DatasetError(description: "no dataset at \(root.path)") }
        return Dataset(root: root, index: try JSONDecoder().decode(DatasetIndex.self, from: Data(contentsOf: url)))
    }

    private init(root: URL, index: DatasetIndex) {
        self.root = root
        self.index = index
    }

    package func contains(seed: UInt64) -> Bool { index.episodes.contains { $0.seed == seed } }

    /// The seeds of one split (all when nil), in the order they were written. A split is of the training episodes
    /// only: the far ones (`far: true`) are a test set of their own, whatever their seed (nil: every episode).
    package func seeds(split: DatasetSplit? = nil, far: Bool? = false) -> [UInt64] {
        index.episodes.filter { (far == nil || $0.far == far) && (split == nil || $0.split == split) }.map(\.seed)
    }

    /// Writes the episode's shard, then the index with its entry (a seed written again replaces its entry).
    package mutating func write(_ episode: Episode, far: Bool, seconds: Double) throws {
        let file = "episodes/\(episode.seed).safetensors"
        let T = episode.steps + 1, B = episode.bodyCount
        try atomically(shardURL(file)) { url in
            try SafeTensors.write([
                SafeTensors.Tensor("state", episode.state, shape: [T, B, Episode.stateWidth]),
                SafeTensors.Tensor("flags", episode.flags, shape: [T, B]),
                SafeTensors.Tensor("grab", episode.grab, shape: [T, Episode.grabWidth]),
                SafeTensors.Tensor("kicks", episode.kicks, shape: [episode.kicks.count / Episode.kickWidth, Episode.kickWidth]),
                SafeTensors.Tensor("seed", [episode.seed], shape: [1]),
                SafeTensors.Tensor("info", [Int32(episode.steps), Int32(B), Int32(episode.version)], shape: [3])
            ], metadata: ["pileVersion": String(episode.version)], to: url)
        }
        let entry = DatasetIndex.Entry(seed: episode.seed, file: file, bodies: B, steps: episode.steps,
                                       split: DatasetSplit(seed: episode.seed), far: far, seconds: seconds)
        if let i = index.episodes.firstIndex(where: { $0.seed == episode.seed }) { index.episodes[i] = entry } else { index.episodes.append(entry) }
        try writeIndex()
    }

    /// The episode of `seed`; refuses a shard made by another `PileScene.version`.
    package func read(seed: UInt64) throws -> Episode {
        guard let entry = index.episodes.first(where: { $0.seed == seed }) else { throw DatasetError(description: "seed \(seed) is not in the dataset") }
        let (tensors, _) = try SafeTensors.read(shardURL(entry.file))
        guard let info = tensors["info"]?.int32s, info.count == 3, let state = tensors["state"], let flags = tensors["flags"],
              let grab = tensors["grab"], let kicks = tensors["kicks"], let stored = tensors["seed"]?.uint64s.first else {
            throw DatasetError(description: "\(entry.file) is missing a tensor")
        }
        guard Int(info[2]) == PileScene.version else {
            throw DatasetError(description: "\(entry.file) was made with pileVersion \(info[2]), this build's is \(PileScene.version): generate it again")
        }
        guard stored == seed else { throw DatasetError(description: "\(entry.file) holds seed \(stored), not \(seed)") }
        return Episode(seed: seed, version: Int(info[2]), steps: Int(info[0]), bodyCount: Int(info[1]), state: state.floats,
                       flags: flags.uint32s, grab: grab.floats, kicks: kicks.floats)
    }

    private func writeIndex() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(index)
        try atomically(indexURL) { try data.write(to: $0) }
    }

    /// Writes to a temporary file beside `url`, then renames it over `url`.
    private func atomically(_ url: URL, _ body: (URL) throws -> Void) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp")
        try? FileManager.default.removeItem(at: temp)
        try body(temp)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: url)
        }
    }
}
