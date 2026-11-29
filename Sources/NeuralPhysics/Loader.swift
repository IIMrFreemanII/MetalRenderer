import Foundation
import EngineCore

/// Batches of graphs for training: (episode, step) picked from a pool of `poolSize` episodes held in memory, which
/// swaps one of them for another of the split every `swapEvery` batches (an episode and its contacts are about 15 MB to read:
/// picking uniformly over the whole split read one per graph, and training waited on the disk at 1.6 s a step).
/// Each step's graph is built from the episode, its contacts and its bodies' constants. A seed makes the batches the same: the picks and each
/// graph's noise come from the seed in order, whatever the threads do.
///
/// Call `fitNormaliser` before the first `next()` (both draw from the same stream of picks).
package final class BatchLoader {
    private typealias Loaded = LoadedEpisode

    private struct Pick {
        var seed: UInt64
        var step: Int
        var noiseSeed: UInt64
    }

    private let dataset: Dataset
    private let graphsPerBatch: Int
    private let noise: FeatureBuilder.Noise?
    private let seeds: [UInt64]
    private let far: [UInt64: Bool]
    private let contactSource: ContactSource
    /// Cumulative steps over `seeds`.
    private let cumulative: [Int]

    private var rng: SplitMix64
    /// The episodes picks come from, and those loaded (the pool's; read by the workers only while `build` waits).
    private var pool: [UInt64] = []
    private var cache: [UInt64: Loaded] = [:]
    package static let poolSize = 48
    private let stepsOf: [UInt64: Int]

    private let queue = NSCondition()
    private var ready: [GraphBatch] = []
    private var failure: Error?
    private var producing = false
    private var stopped = false
    private static let queueLimit = 4

    /// `far`: which episodes the split holds (false: the usual ones, true: the far ones, nil: all). `contacts`: whose
    /// contacts files its graphs are built from.
    package init(dataset: Dataset, split: DatasetSplit, graphsPerBatch: Int = 16, noise: FeatureBuilder.Noise? = nil, seed: UInt64 = 1,
                 far farEpisodes: Bool? = false, contacts: ContactSource = .narrow) {
        self.dataset = dataset
        contactSource = contacts
        self.graphsPerBatch = graphsPerBatch
        self.noise = noise
        rng = SplitMix64(seed: seed)
        let entries = dataset.index.episodes.filter { (farEpisodes == nil || $0.far == farEpisodes) && $0.split == split }
        seeds = entries.map(\.seed)
        far = Dictionary(uniqueKeysWithValues: entries.map { ($0.seed, $0.far) })
        stepsOf = Dictionary(uniqueKeysWithValues: entries.map { ($0.seed, $0.steps) })
        var total = 0
        cumulative = entries.map { total += $0.steps; return total }
    }

    deinit { stop() }

    /// The steps the split has.
    package var stepCount: Int { cumulative.last ?? 0 }

    /// A step of an episode of the pool (filled on the first pick).
    private func pick() -> Pick {
        if pool.isEmpty {
            var chosen = Set<UInt64>()
            while pool.count < min(BatchLoader.poolSize, seeds.count) {
                let s = seeds[rng.int(seeds.count)]
                if chosen.insert(s).inserted { pool.append(s) }
            }
        }
        let seed = pool[rng.int(pool.count)]
        return Pick(seed: seed, step: rng.int(max(stepsOf[seed] ?? 1, 1)), noiseSeed: rng.nextUInt64())
    }

    /// One of the pool's episodes for another of the split's.
    private func swapOne() {
        guard seeds.count > pool.count, !pool.isEmpty else { return }
        var s: UInt64
        repeat { s = seeds[rng.int(seeds.count)] } while pool.contains(s)
        pool[rng.int(pool.count)] = s
    }

    /// The pool's episodes in the cache, and none other (on the thread that builds the batches).
    private func loadPool() throws {
        for seed in pool where cache[seed] == nil { cache[seed] = try load(seed) }
        if cache.count > pool.count {
            let keep = Set(pool)
            for seed in cache.keys where !keep.contains(seed) { cache[seed] = nil }
        }
    }

    private func load(_ seed: UInt64) throws -> Loaded {
        let episode = try dataset.read(seed: seed)
        let contacts = try dataset.readContacts(seed: seed, source: contactSource)
        return LoadedEpisode(episode: episode, contacts: contacts, constants: try dataset.constants(seed: seed, far: far[seed] ?? false))
    }

    /// Batches come out scaled by this (set after `fitNormaliser`, before the first `next()`); nil: unscaled.
    package var normaliser: Normaliser? {
        didSet { scale = normaliser.map(GraphWriter.Scale.init) }
    }
    private var scale: GraphWriter.Scale?

    /// A batch of picks from the pool, written by GraphWriter (on every core, into one set of buffers).
    private func batch(_ picks: [Pick], scale: GraphWriter.Scale?) throws -> GraphBatch {
        try loadPool()
        let items = picks.map { GraphWriter.Item(episode: pool.firstIndex(of: $0.seed)!, step: $0.step, noiseSeed: $0.noiseSeed) }
        return GraphWriter.batch(pool.map { cache[$0]! }, items, noise: noise, scale: scale)
    }

    /// Batches built, and how often the pool swaps an episode (reading one is most of a batch's 17 ms).
    private var built = 0
    package static let swapEvery = 2

    private func build() throws -> GraphBatch {
        built += 1
        if !pool.isEmpty && built % BatchLoader.swapEvery == 0 { swapOne() }
        return try batch((0..<graphsPerBatch).map { _ in pick() }, scale: scale)
    }

    /// The next batch (built ahead on a background thread, up to 4).
    package func next() throws -> GraphBatch {
        queue.lock()
        defer { queue.unlock() }
        if !producing {
            producing = true
            let thread = Thread { [weak self] in self?.produce() }
            thread.stackSize = 8 << 20
            thread.start()
        }
        while ready.isEmpty && failure == nil { queue.wait() }
        if ready.isEmpty, let failure { throw failure }
        let b = ready.removeFirst()
        queue.broadcast()
        return b
    }

    private func produce() {
        while true {
            queue.lock()
            while ready.count >= BatchLoader.queueLimit && !stopped { queue.wait() }
            let done = stopped
            queue.unlock()
            if done { return }
            do {
                let b = try build()
                queue.lock()
                ready.append(b)
                queue.broadcast()
                queue.unlock()
            } catch {
                queue.lock()
                failure = error
                queue.broadcast()
                queue.unlock()
                return
            }
        }
    }

    /// Stops the background thread.
    package func stop() {
        queue.lock()
        stopped = true
        queue.broadcast()
        queue.unlock()
    }

    /// The normaliser of `graphs` graphs without noise, from picks in this loader's stream. Call before `next()`.
    package func fitNormaliser(graphs count: Int = 256) throws -> Normaliser {
        precondition(!producing, "fitNormaliser shares the picks' stream with next(): call it first")
        var parts: [GraphBatch] = []
        var made = 0
        while made < count {
            if !pool.isEmpty && made > 0 { swapOne() }   // (the pool turning over as in training)
            let n = min(graphsPerBatch, count - made)
            parts.append(try batch((0..<n).map { _ in pick() }, scale: nil))
            made += n
        }
        return Normaliser.fit(parts)
    }

}
