import simd
import XCTest
@testable import Characters
@testable import EngineCore
@testable import Game
@testable import MetalRenderer
@testable import Modeling
@testable import Procedural

final class RobotCrowdTests: XCTestCase {
    private let slugs = ["builder-character", "builder-human"]

    private func asset(_ slug: String) throws -> ProcAsset {
        try XCTUnwrap(ProcStore.read(slug, in: SourceTree.packageRoot.appendingPathComponent("Assets/Procedural")))
    }

    func testBothRecipesKeepTheirArmorAndArticulateThroughAWalk() throws {
        let cast = try RobotCrowdCast.load()
        XCTAssertEqual(cast.count, slugs.count)
        for (member, slug) in zip(cast, slugs) {
            let recipe = try asset(slug)
            let robot = member.character
            XCTAssertEqual(robot.name, recipe.name)
            XCTAssertEqual(member.materials, recipe.materials)
            let authored = try recipe.cook([:]).get().rendered
            XCTAssertEqual(robot.triangleCount, authored.triangleCount)
            let offsets = Set(member.materials.indices.map { UInt8($0) })
            XCTAssertLessThan(robot.level(3).triangleCount, robot.triangleCount)
            for level in [robot.level(0), robot.level(3)] {
                XCTAssertEqual(level.materials.count, level.triangleCount)
                XCTAssertEqual(Set(level.materials), offsets)
                XCTAssertEqual(level.positions.count, level.skin.count)
                XCTAssertTrue(level.skin.allSatisfy { $0.w0 == 1 && $0.w1 == 0 && $0.w2 == 0 && Int($0.joints & 255) < robot.joints.count })
                let rigidFaces = stride(from: 0, to: level.indices.count, by: 3).allSatisfy { tri in
                    let j = level.skin[Int(level.indices[tri])].joints & 255
                    return (1...2).allSatisfy { level.skin[Int(level.indices[tri + $0])].joints & 255 == j }
                }
                XCTAssertTrue(rigidFaces, "\(robot.name) armor must turn as rigid pieces")
            }

            let walk = try XCTUnwrap(robot.clip(named: "Walking"))
            let clip = robot.clips[walk]
            XCTAssertGreaterThan(simd_length(clip.velocity), 0.1)
            let hips = try XCTUnwrap(CharacterBase.joint("Hips", in: robot))
            let bind = robot.bindPoses
            let attached = Set(robot.skin.map { Int($0.joints & 255) })
            for side in ["Left", "Right"] {
                let hip = try XCTUnwrap(CharacterBase.joint(side + "UpLeg", in: robot))
                let knee = try XCTUnwrap(CharacterBase.joint(side + "Leg", in: robot))
                let ankle = try XCTUnwrap(CharacterBase.joint(side + "Foot", in: robot))
                let wrist = try XCTUnwrap(CharacterBase.joint(side + "Hand", in: robot))
                XCTAssertTrue([hip, knee, ankle, wrist].allSatisfy(attached.contains))
                var feet: [Float] = [], hands: [Float] = []
                for phase in 0..<8 {
                    let pose = robot.jointPoses(clipA: walk, timeA: Float(clip.loopKeys * phase) / 8)
                    XCTAssertEqual(simd_distance(pose[knee].t, pose[ankle].t),
                                   simd_distance(bind[knee].t, bind[ankle].t), accuracy: 1e-4)
                    feet.append(pose[ankle].t.z - pose[hips].t.z)
                    hands.append(pose[wrist].t.z - pose[hips].t.z)
                }
                XCTAssertGreaterThan(feet.max()! - feet.min()!, 0.1, "\(robot.name) foot should swing through a stride")
                XCTAssertGreaterThan(hands.max()! - hands.min()!, 0.03, "\(robot.name) hand should swing with the arm")
            }
        }
    }

    func testChangingLegProportionsRefitsTheCrowdSkeleton() throws {
        let reference = try XCTUnwrap(CharacterKit.shared()).base.character
        let hip = try XCTUnwrap(CharacterBase.joint("LeftUpLeg", in: reference))
        let knee = try XCTUnwrap(CharacterBase.joint("LeftLeg", in: reference))
        for slug in slugs {
            let recipe = try asset(slug)
            let compact = slug == "builder-character"
            let cooker = ProcCooker()
            let output = try XCTUnwrap(recipe.graph.outputNode)
            func fitted(_ values: [String: ProcParam]) throws -> RobotCrowdRig {
                let geo = try cooker.cook(recipe.graph.applying(values), output).get()
                return try RobotCrowdRig(geo: geo, reference: reference, compact: compact)
            }
            let base = try fitted([:])
            let changed = try fitted(compact ? ["leg_length": .float(1.22)] : ["thigh_length": .float(1.25)])
            let baseY = abs(base.bind[hip].y - base.bind[knee].y)
            let changedY = abs(changed.bind[hip].y - changed.bind[knee].y)
            // The compact builder splits its extra 30 cm across its two leg segments.
            // The articulated builder scales its own thigh along the vertical axis.
            XCTAssertEqual(changedY, compact ? baseY + 0.15 : baseY * 1.25, accuracy: 1e-4)
        }
    }

    func testDefaultCrowdPlacesBothWalkingRobotsInSharedPoseSlots() throws {
        let settings = SceneSettings(kind: .crowd, characters: 8, poses: 4)
        XCTAssertEqual(settings.crowdBodies, .robots)
        let scene = Scene(settings)
        let crowd = try XCTUnwrap(scene.crowd)
        XCTAssertEqual(crowd.walkers.count, settings.characters)
        XCTAssertEqual(crowd.slots.count, settings.poses)
        let members = Dictionary(grouping: crowd.walkers) { crowd.states[crowd.slots[$0.slot].state].character }
        XCTAssertEqual(members.count, 2, "Both designs should appear even in a small crowd")
        scene.update(time: 0)
        scene.update(time: 1 / 30)
        for (id, walkers) in members {
            guard slugs.indices.contains(id) else { return XCTFail("Unexpected robot index \(id)") }
            let robot = crowd.characters[id]
            let recipe = try asset(slugs[id])
            XCTAssertEqual(robot.name, recipe.name)
            for walker in walkers {
                let slot = crowd.slots[walker.slot]
                let instance = scene.instances[walker.instance]
                XCTAssertEqual(instance.mesh, slot.mesh)
                XCTAssertGreaterThan(simd_distance(instance.transform.columns.3, instance.prevTransform.columns.3), 0.001)
                XCTAssertEqual(robot.clips[crowd.states[slot.state].motion.clipA].name, "Walking")
                guard instance.material >= 0, instance.material + recipe.materials.count <= scene.materials.count else {
                    return XCTFail("Incomplete crowd material palette for \(robot.name)")
                }
                for (offset, authored) in recipe.materials.enumerated() {
                    let material = scene.materials[instance.material + offset]
                    XCTAssertEqual(material.albedo, SIMD4(authored.baseColor.x, authored.baseColor.y, authored.baseColor.z, authored.metallic))
                    XCTAssertEqual(material.emission, SIMD4(authored.emission, authored.roughness))
                }
            }
        }
    }
}
