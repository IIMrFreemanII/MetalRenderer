import EngineCore
import Foundation
import Modeling
import simd

/// The blueprint and registered exterior profiles define the housing geometry and joint frames.
extension ProcAsset {
    package static func botConceptBlockout(blueprint: Data, elevations: Data, handPoses: Data? = nil) throws -> ProcAsset {
        let design = try JSONDecoder().decode(BotConceptDesign.self, from: blueprint)
        let elevations = try JSONDecoder().decode(BotConceptElevations.self, from: elevations)
        let data = try handPoses ?? Data(contentsOf: Assets.directory.appendingPathComponent("Characters/BotConcept/hand-poses.json"))
        let gestures = try JSONDecoder().decode([String: [Float]].self, from: data)
        return try design.asset(profiles: elevations.profiles, gestures: gestures)
    }
}

private struct BotConceptElevations: Decodable {
    let profiles: [String: [[Float?]]]
}

struct BotConceptDesign: Decodable {
    struct Construction: Decodable {
        let center, size: SIMD3<Float>
        let pivot, endpoint: SIMD3<Float>?
        let stations: [[Float]]?
        let z_sections_world_mm: [[Float]]?
    }
    struct Part: Decodable {
        let id, group, side, material, bone, shape, registration_field: String
        let center, size: SIMD3<Float>
        let construction: Construction
    }
    struct Registration: Decodable {
        let left_side_displacement_fields_mm: [String: [[Float]]]
    }
    struct Drawing: Decodable {
        struct Guide: Decodable {
            let id, role: String
            let points_mm: [SIMD2<Float>]
        }
        struct Panel: Decodable {
            let part_id: String
            let curves: [Guide]
        }
        let parts: [Panel]
    }
    struct Interfaces: Decodable {
        struct Seam: Decodable {
            let id: String
            let edge_a_mm, edge_b_mm: [SIMD3<Float>]
        }
        let seams: [Seam]
    }
    let shared_interfaces: Interfaces

    struct Pivot: Decodable {
        let bone, parent: String
        let position: SIMD3<Float>
    }
    struct PosePlan: Decodable {
        struct Pose: Decodable {
            struct Control: Decodable { let bone: String; let local_axis: SIMD3<Float>; let angle_deg: [Float] }
            let id: String
            let controls: [Control]
        }
        let poses: [Pose]
    }
    let pose_plan: PosePlan
    let major_pivots, digit_pivots: [Pivot]
    let units: String
    let nominal_height_mm: Float
    let parts: [Part]
    let registration: Registration
    let contour_guides: Drawing

    // The stations already include the exterior panels, palm, fingers and sole pads. Add the
    // exposed drums and inserts that connect or distinguish them; skip hidden mechanical hardware.
    private static let exposedHardware: Set<String> = [
        "sternum_lamp",
        "shoulder_rotor", "elbow_yoke", "elbow_outer_cap", "wrist_collar", "wrist_cross",
        "hip_journal", "hip_hub_cover", "knee_journal", "knee_cap_bezel", "knee_hub_cover",
        "ankle_journal", "ankle_hub_cover", "forefoot_barrel", "waist_bearing",
        "elbow_rotor", "elbow_axle", "knee_spindle", "knee_medial_cheek", "knee_lateral_cheek", "ankle_spindle", "forefoot_pin",
    ]

    static let finishes = [
        MaterialSlot(name: "shell", baseColor: [0.18, 0.19, 0.20, 1], metallic: 0.60, roughness: 0.36),
        MaterialSlot(name: "frame", baseColor: [0.025, 0.028, 0.032, 1], metallic: 0.38, roughness: 0.24),
        MaterialSlot(name: "alloy", baseColor: [0.35, 0.37, 0.39, 1], metallic: 0.85, roughness: 0.26),
        MaterialSlot(name: "rubber", baseColor: [0.034, 0.037, 0.04, 1], roughness: 0.85),
        MaterialSlot(name: "glass", baseColor: [0.012, 0.018, 0.026, 1], metallic: 0.35, roughness: 0.12),
        MaterialSlot(name: "light", baseColor: [0.92, 0.96, 1, 1], roughness: 0.22, emission: [1.6, 1.7, 1.8]),
    ]

    private typealias Rings = [[SIMD3<Float>]]
    private struct Housing {
        let part: Part
        let family: String
        let sections: Rings
        let deck: Rings?
    }

    private func housings() throws -> [Housing] {
        var result: [Housing] = []

        func perimeters(_ part: Part) throws -> Rings {
            let guides = contour_guides.parts.first { $0.part_id == part.id }?.curves ?? []
            let contours = guides.filter { $0.role == "outer_silhouette" }.compactMap {
                BotConceptContour(id: $0.id, points: $0.points_mm)
            }
            return try part.rings(guides: contours)
        }
        // Mounts also work when the blueprint lists a light or a supporting frame before its cover.
        let breastplate = try parts.first(where: { $0.id == "breastplate" }).map(perimeters)
        for part in parts where part.group != "Head" {
            let c = part.construction
            guard c.stations != nil || c.z_sections_world_mm != nil || Self.exposedHardware.contains(part.id)
                    || part.group == "Hand" && (part.id.hasSuffix("_race") || part.id.hasSuffix("_pin") || part.shape == "pad") else { continue }
            guard let field = registration.left_side_displacement_fields_mm[part.registration_field],
                  !field.isEmpty, field.allSatisfy({ $0.count == 4 }),
                  zip(field, field.dropFirst()).allSatisfy({ $0[0] < $1[0] }) else {
                throw ProcGraph.EditError("Missing or invalid rest registration for " + part.id)
            }
            guard Self.finishes.contains(where: { $0.name == part.material }),
                  part.side == "center" || part.side == "pair" else {
                throw ProcGraph.EditError("Unknown material or side for " + part.id)
            }
            var trimmed = try (part.id == "breastplate" ? breastplate : nil) ?? perimeters(part)
            switch part.id {
            case "sternum_lamp":
                guard let breastplate else { throw ProcGraph.EditError("Missing sternum lamp mount") }
                trimmed = part.seatedLamp(trimmed, on: breastplate)
            case "rib_cage":
                if let breastplate { trimmed = part.recessFrame(trimmed, behind: breastplate) }
            default: break
            }
            func register(_ rings: Rings) -> Rings {
                rings.map { $0.map { $0 + Self.displacement($0.y, field: field) } }
            }
            let family: String
            switch part.group {
            case "Foot", "Leg": family = "leg"
            case "Hand", "Arm": family = "arm"
            default: family = part.group.lowercased()
            }
            // Add working sections across the waist transition, where the abdominal sleeve is
            // exposed between the breastplate and pelvis. The authored longitudinal profile is retained.
            if family == "trunk", c.stations != nil {
                var dense: Rings = []
                for (a, b) in zip(trimmed, trimmed.dropFirst()) {
                    let steps = max(1, Int(ceil(abs(b[0].y - a[0].y) / 3)))
                    for i in 0..<steps {
                        let t = Float(i) / Float(steps)
                        dense.append(zip(a, b).map { $0 + ($1 - $0) * t })
                    }
                }
                trimmed = dense + [trimmed[trimmed.count - 1]]
            }
            let deck = try part.collarDeck(seams: shared_interfaces.seams)
            result.append(Housing(part: part, family: family, sections: register(trimmed), deck: deck.map(register)))
        }
        return result
    }

    func asset(profiles: [String: [[Float?]]], gestures: [String: [Float]]) throws -> ProcAsset {
        guard units == "mm", nominal_height_mm.isFinite, nominal_height_mm > 0,
              !parts.isEmpty, Set(parts.map(\.id)).count == parts.count else {
            throw ProcGraph.EditError("BotConcept requires millimetre dimensions, unique part IDs and a positive design height")
        }
        let builder = ProcMeshBuilder()
        let height = try builder.scalar("height", default: nominal_height_mm / 1000, span: 0.9...3.6)
        try builder.control("headOnly", value: .bool(false))
        let separation = try builder.scalar("headExplode", default: 0, span: 0...1)
        var batches: [String: [ProcMeshBuilder.Part]] = [:]
        let housings = try housings()
        var families: [String: [Rings]] = [:]
        for housing in housings {
            if housing.part.group == "Hand" && housing.part.shape == "pad" { continue }
            families[housing.family, default: []].append(housing.sections)
            if let deck = housing.deck { families[housing.family, default: []].append(deck) }
            // The trunk envelope spans both sides. Their paired fittings are still only
            // authored once and are mirrored in the graph after registration.
            if housing.part.side == "pair", housing.family == "trunk" {
                families[housing.family, default: []].append(housing.sections.map { $0.map { SIMD3(-$0.x, $0.y, $0.z) } })
            }
        }
        let fit = try BotConceptElevationFit(profiles: profiles.filter { $0.key != "head" }, families: families)
        let relief = try BotConceptJointRelief(major_pivots)
        let registeredJoints = major_pivots + digit_pivots
        let byID = Dictionary(uniqueKeysWithValues: parts.map { ($0.id, $0) })
        for housing in housings {
            let part = housing.part
            func installed(_ rings: Rings) -> Rings {
                // Journals and pins keep their registered axis and diameter. The exterior fit
                // acts on the fairings around them and on lamps seated in those fairings.
                let keepsAxis = part.shape == "cylinder" || part.shape == "ring" || part.id == "wrist_cross" || part.id == "shoulder_rotor"
                var fitted = keepsAxis ? rings : fit.fitted(rings, family: housing.family)
                if part.construction.z_sections_world_mm != nil {
                    // Foot profiles advance heel to toe. Move the whole section along Z so a
                    // fitted toe cannot fold back through the preceding station at its roof.
                    var previousZ = -Float.infinity
                    for i in fitted.indices {
                        let base = rings[i].map(\.z).reduce(0, +) / Float(rings[i].count)
                        let mean = fitted[i].map(\.z).reduce(0, +) / Float(fitted[i].count)
                        let station = max(mean, previousZ + 0.05)
                        for j in fitted[i].indices { fitted[i][j].z = rings[i][j].z + (station - base) }
                        previousZ = station
                    }
                }
                if part.id == "abdomen_sleeve" { fitted = fit.waistSleeve(fitted) }
                fitted = BotConceptSagittalFit.apply(fitted, part: part.id)
                fitted = BotConceptHandFit.apply(fitted, part: part, registered: rings)
                fitted = relief.apply(fitted, part: part.id)
                return fitted.map { $0.map { $0 / 1000 } }
            }
            var geometry: ProcMeshBuilder.Part
            if let bearing = try part.articulatedBearing(in: builder, pivots: registeredJoints, parts: byID) {
                geometry = bearing
            } else {
                geometry = try builder.loft(part.id, sections: installed(housing.sections))
            }
            if let deck = housing.deck {
                let lip = try builder.loft("collar_deck", sections: installed(deck))
                geometry = try builder.merge([geometry, lip], named: "breastplate_and_deck")
            }
            batches[part.material, default: []] += try part.boundInstances(geometry)
        }
        let body = try finished(batches, name: "body", in: builder)
        guard let deck = housings.first(where: { $0.part.id == "breastplate" })?.deck,
              let rim = fit.fitted(deck, family: "trunk").first else {
            throw ProcGraph.EditError("Missing collar mounting deck")
        }
        let head = try detailedHead(profiles: profiles, collarDeckLip: Array(rim.prefix(rim.count / 2)),
                                    separation: separation, in: builder)
        let assembledBody = try builder.merge(named: "blockout") {
            body
            head
        }
        let robot = try builder.node(.switchnode, named: "isolate_head", inputs: [assembledBody, head])
            .expression("input", #"ch("../headOnly")"#)
        let scaled = try robot.uniformlyScaled(by: height / (nominal_height_mm / 1000), named: "height_in_metres")
        // The blueprint already gives the registered pivots. Keep this graph branch independent
        // of the heavy shell geometry so editing the height also scales the pivot measurements.
        var rig = try builder.node(.add, named: "registered_pivots")
        for pivot in major_pivots + digit_pivots {
            let paired = pivot.bone.hasPrefix("Left")
            for mirrored in paired ? [false, true] : [false] {
                let name = mirrored ? "Right" + pivot.bone.dropFirst(4) : pivot.bone
                var p = pivot.position / nominal_height_mm
                if mirrored { p.x = -p.x }
                let xyz = try ProcMeshBuilder.Vector3(height*p.x, height*p.y, height*p.z).bind("value", in: builder)
                rig = try builder.drivenNode(.attribcreate, named: "pivot_" + name, inputs: [rig],
                    params: ["class": .string("detail"), "name": .string("joint_" + name), "type": .string("vector3"),
                             "value": .vec4(SIMD4(xyz.value, 0))], channels: xyz.channels)
            }
        }
        let assembled = try builder.merge([scaled, rig], named: "registered_blockout")
        let posed = try articulate(assembled, in: builder, gestures: gestures)
        return try ProcAsset(name: "BotConcept blockout", graph: builder.build(output: posed), materials: Self.finishes)
    }

    private static func displacement(_ y: Float, field: [[Float]]) -> SIMD3<Float> {
        func delta(_ row: [Float]) -> SIMD3<Float> { [row[1], row[2], row[3]] }
        for (a, b) in zip(field, field.dropFirst()) where y <= b[0] {
            let t = max(0, (y-a[0]) / (b[0]-a[0]))
            return delta(a) + (delta(b)-delta(a)) * t
        }
        return delta(field[field.count-1])
    }
}
