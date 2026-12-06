import Characters
import EngineCore
import Foundation
import Modeling
import simd

/// The builder robots as native crowd characters. Cooking, rest-pose alignment and LOD generation
/// happen once per recipe revision. Instances and pose slots use the same buffers as imported rigs.
package enum RobotCrowdCast {
    package typealias Member = (character: SkinnedCharacter, materials: [MaterialSlot])

    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var members: [String: (key: String, member: Member)] = [:]
    }
    private static let cache = Cache()

    package static func load() throws -> [Member] {
        guard let kit = CharacterKit.shared(), let walk = kit.clips.first(where: { $0.name == "Walking" }) else {
            throw ProcCookError("The robot crowd needs the character rig and Walking animation in Assets/Characters")
        }
        let shipped = Assets.directory.appendingPathComponent("Procedural")
        return try ["builder-character", "builder-human"].map { slug in
            guard let asset = ProcStore.cachedRead(slug) ?? ProcStore.cachedRead(slug, in: shipped) else {
                throw ProcCookError("Could not read the crowd robot recipe \(slug)")
            }
            let key = asset.cacheName([:], environment: .assets)
            cache.lock.lock()
            defer { cache.lock.unlock() }
            if let entry = cache.members[slug], entry.key == key { return entry.member }
            let member = try build(asset, compact: slug == "builder-character", reference: kit.base.character, walk: walk)
            cache.members[slug] = (key, member)
            return member
        }
    }

    private static func build(_ asset: ProcAsset, compact: Bool, reference: SkinnedCharacter,
                              walk: SkinnedCharacter.Clip) throws -> Member {
        let asset = asset.synced(.assets)
        let graph = asset.graph.applying([:])
        guard let output = graph.outputNode else { throw ProcCookError("\(asset.name) has no output") }
        let geo = try ProcCooker(environment: .assets).cook(graph, output).get()
        let rig = try RobotCrowdRig(geo: geo, reference: reference, compact: compact)
        let (mesh, names) = geo.editMesh()
        guard mesh.faceCount == geo.primCount, mesh.faceCount > 0 else {
            throw ProcCookError("\(asset.name) needs polygonal armor panels")
        }
        let slots = asset.slots(.assets)
        let slotIDs = try names.map { name -> UInt8 in
            guard let index = slots.firstIndex(where: { $0.name == name }), let id = UInt8(exactly: index) else {
                throw ProcCookError("\(asset.name) has an unknown material \(name)")
            }
            return id
        }
        let triangles = TriangleMesh(mesh)
        var robot = reference
        robot.name = asset.name
        robot.joints = CharacterBuilder.joints(reference, bind: rig.bind)
        robot.clips = [walk]
        robot.positions = []; robot.normals = []; robot.uvs = []; robot.skin = []
        robot.indices = []; robot.materials = []; robot.coarser = []
        var vertexMaterials: [UInt8] = [], positionIDs: [Int32] = []
        var vertices: [SIMD3<Int32>: UInt32] = [:], welded: [SIMD3<Int32>: Int32] = [:]
        for t in 0..<triangles.triangleCount {
            let a = rig.attachments[Int(triangles.triangleFace[t])]
            let material = slotIDs[Int(triangles.triangleMaterial[t])]
            robot.materials.append(material)
            for v in triangles.indices[(3 * t)..<(3 * t + 3)] {
                let key = SIMD3(Int32(v), Int32(a.joint), Int32(material))
                if let id = vertices[key] { robot.indices.append(id); continue }
                let id = UInt32(robot.positions.count)
                vertices[key] = id
                robot.indices.append(id)
                robot.positions.append(a.rotation.act(triangles.positions[Int(v)]) + a.translation)
                robot.normals.append(a.rotation.act(triangles.normals[Int(v)]))
                let uv = triangles.uvs[Int(v)]
                robot.uvs.append(SIMD2(uv.x, 1 - uv.y))
                robot.skin.append(GPUSkinVertex(rigidJoint: a.joint))
                vertexMaterials.append(material)
                let topo = SIMD3(triangles.sourceVertex[Int(v)], key.y, key.z)
                if welded[topo] == nil { welded[topo] = Int32(welded.count) }
                positionIDs.append(welded[topo]!)
            }
        }
        let base = slots.first!.baseColor
        robot.color = SIMD3(base.x, base.y, base.z)
        try retargetWalk(&robot, reference: reference, bind: rig.bind)
        robot.prepareRigidMesh(positionIDs: positionIDs, vertexMaterials: vertexMaterials)
        return (robot, slots)
    }

    private static func retargetWalk(_ robot: inout SkinnedCharacter, reference: SkinnedCharacter,
                                     bind: [SIMD3<Float>]) throws {
        guard let hips = reference.joints.firstIndex(where: { $0.parent < 0 }),
              let leg = CharacterBase.joint("LeftUpLeg", in: reference),
              let knee = CharacterBase.joint("LeftLeg", in: reference),
              let foot = CharacterBase.joint("LeftFoot", in: reference) else {
            throw ProcCookError("The walk rig has no hips or leg chain")
        }
        let rest = CharacterBase.bindPositions(reference)
        func legLength(_ p: [SIMD3<Float>]) -> Float {
            simd_distance(p[leg], p[knee]) + simd_distance(p[knee], p[foot])
        }
        let stride = legLength(bind) / legLength(rest)
        var clip = robot.clips[0]
        clip.root = clip.root.map { key in
            let offset = SIMD3(key.x, key.y, key.z) - rest[hips]
            return SIMD4(bind[hips] + offset * stride, key.w)
        }
        clip.velocity *= stride
        robot.clips[0] = clip

        // At least one foot supports a walking pose. Different soles have different thickness and
        // toe length; keep the lowest boot point on the paving at each key of the imported cycle.
        let feet = Set(["LeftFoot", "RightFoot", "LeftToeBase", "RightToeBase"].compactMap { CharacterBase.joint($0, in: reference) })
        let boots = robot.positions.indices.filter { feet.contains(Int(robot.skin[$0].joints)) }
        guard !boots.isEmpty else { throw ProcCookError("\(robot.name) has no bound feet") }
        for k in 0..<clip.keyCount {
            let palette = robot.palette(clipA: 0, timeA: Float(k))
            var bottom = Float.infinity
            for v in boots {
                let m = palette[Int(robot.skin[v].joints)]
                bottom = min(bottom, m.point(robot.positions[v]).y)
            }
            clip.root[k].y -= bottom
        }
        robot.clips[0] = clip
    }
}
