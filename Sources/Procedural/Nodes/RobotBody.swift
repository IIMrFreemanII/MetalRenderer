import EngineCore
import simd

/// Rigid housings span the solved rig, and rotary joints cover the ends of adjacent housings.
/// The local Y axis of a machined part runs along its shaft and local Z points toward the front.
enum RobotBody {
    typealias Point = SIMD3<Float>

    static func geometry(joints: [String: Point], scales: [String: Point]) throws -> ProcGeo {
        var body = Assembly(joints: joints, scales: scales)
        try body.trunk()
        for side in ["Left", "Right"] {
            try body.arm(side)
            try body.leg(side)
        }
        return body.geometry()
    }

    private enum Finish: Int32, CaseIterable { case shell = 1, frame, alloy, accent, optic }

    private struct Assembly {
        let joints: [String: Point]
        let scales: [String: Point]
        var mesh = MeshBuilder()
        var points: [Point] = []
        var pointForVertex: [Int32] = []
        var finishes: [Int32] = []
        var parts: [Int32] = []
        var partNames = [""]
        var currentPart: Int32 = 0
        var bones: [Int32] = []
        var boneNames = [""]
        var currentBone: Int32 = 0
        let front = Point(0, 0, 1)
        let up = Point(0, 1, 0)

        func joint(_ name: String) throws -> Point {
            guard let p = joints[name] else { throw ProcCookError("Robot Body needs joint " + name) }
            return p
        }

        mutating func bone(_ name: String) {
            currentBone = Int32(boneNames.count)
            boneNames.append(name)
        }

        mutating func part(_ name: String, on joint: String) {
            bone(joint)
            currentPart = Int32(partNames.count)
            partNames.append(name)
        }

        /// Shading and UV seams duplicate MeshBuilder vertices. The primitive supplies each one's
        /// logical point number, so a cap shares its rim only with the shell it belongs to.
        mutating func finishShape(_ finish: Finish, pointNumbers: [Int], count: Int) {
            let firstVertex = pointForVertex.count, firstPoint = points.count
            points.append(contentsOf: repeatElement(.zero, count: count))
            for (v, p) in pointNumbers.enumerated() {
                points[firstPoint + p] = mesh.positions[firstVertex + v]
                pointForVertex.append(Int32(firstPoint + p))
            }
            let faces = mesh.triangleCount - finishes.count
            finishes.append(contentsOf: repeatElement(finish.rawValue, count: faces))
            parts.append(contentsOf: repeatElement(currentPart, count: faces))
            bones.append(contentsOf: repeatElement(currentBone, count: faces))
        }

        func frame(from a: Point, toward b: Point) -> float4x4 {
            let y = simd_normalize(b - a)
            let reference = abs(simd_dot(front, y)) < 0.9 ? front : up
            let x = simd_normalize(simd_cross(y, reference))
            return float4x4(columns: (SIMD4(x, 0), SIMD4(y, 0), SIMD4(simd_cross(x, y), 0), SIMD4(a, 1)))
        }

        /// An eight-sided shell with machined corners, sloping shoulders at both ends, and closed caps.
        mutating func shell(_ a: Point, _ b: Point, _ lower: SIMD2<Float>, _ upper: SIMD2<Float>, _ finish: Finish) {
            let length = simd_distance(a, b)
            guard length > 1e-6 else { return }
            mesh.frame = frame(from: a, toward: b)
            func ring(_ y: Float, _ radius: SIMD2<Float>) -> [Point] {
                let x = radius.x, z = radius.y, c = min(x, z) * 0.4
                return [[-x+c, y, -z], [-x, y, -z+c], [-x, y, z-c], [-x+c, y, z],
                        [x-c, y, z], [x, y, z-c], [x, y, -z+c], [x-c, y, -z]]
            }
            let lip = min(length * 0.14, min(lower.x, lower.y, upper.x, upper.y) * 0.45)
            let rings = [ring(0, lower * 0.84), ring(lip, lower), ring(length - lip, upper), ring(length, upper * 0.84)]
            mesh.polygon(Array(rings[0].reversed()), normal: [0, -1, 0])
            var pointNumbers = Array((0..<8).reversed())
            for level in 1..<rings.count {
                let bottom = rings[level - 1], top = rings[level]
                for i in bottom.indices {
                    let j = (i + 1) % bottom.count
                    let n = simd_normalize(simd_cross(bottom[j] - bottom[i], top[i] - bottom[i]))
                    mesh.polygon([bottom[i], bottom[j], top[j], top[i]], normal: n)
                    let lo = (level - 1) * 8, hi = level * 8
                    pointNumbers += [lo + i, lo + j, hi + j, hi + i]
                }
            }
            mesh.polygon(rings[3], normal: [0, 1, 0])
            pointNumbers += 24..<32
            finishShape(finish, pointNumbers: pointNumbers, count: 32)
        }

        mutating func rod(_ a: Point, _ b: Point, radius: Float, _ finish: Finish, segments: Int = 20) {
            let length = simd_distance(a, b)
            guard length > 1e-6 else { return }
            mesh.frame = frame(from: a, toward: b)
            mesh.cylinder(.zero, radius: radius, height: length, segments: segments)
            let bottom = (0..<segments).map { i -> Point in
                let angle = 2 * Float.pi * Float(i) / Float(segments)
                return [cos(angle) * radius, 0, sin(angle) * radius]
            }
            mesh.polygon(bottom, normal: [0, -1, 0])
            // Cylinder sides are interleaved bottom/top, including a repeated seam. Its top
            // polygon is wound backwards from the first rim point; the bottom cap is forward.
            var pointNumbers = Array(0..<(segments * 2)) + [0, 1]
            pointNumbers += (0..<segments).map { ((segments - $0) % segments) * 2 + 1 }
            pointNumbers += (0..<segments).map { $0 * 2 }
            finishShape(finish, pointNumbers: pointNumbers, count: segments * 2)
        }

        /// Stepped bearing with a dark spindle, raised end caps, and contrasting hub inserts.
        mutating func bearing(_ center: Point, axis: Point, radius r: Float) {
            rod(center - axis * (r * 0.85), center + axis * (r * 0.85), radius: r, .frame)
            for sign: Float in [-1, 1] {
                let dir = axis * sign
                rod(center + dir * (r * 0.82), center + dir * (r * 0.96), radius: r * 0.77, .alloy)
                rod(center + dir * (r * 0.95), center + dir * r, radius: r * 0.42, .accent, segments: 8)
            }
        }

        /// A dark structural shaft remains visible at either end of the overlapping armor sleeve.
        mutating func limb(_ base: Point, _ end: Point, lower: SIMD2<Float>, upper: SIMD2<Float>) {
            let d = end - base, r = min(lower.x, lower.y)
            rod(base, end, radius: r * 0.54, .alloy)
            shell(base + d * 0.10, base + d * 0.89, lower, upper, .shell)
            shell(base + d * 0.23, base + d * 0.29, lower * 1.015, lower * 1.015, .accent)
            let panel = front * (min(lower.y, upper.y) * 0.95)
            shell(base + d * 0.43 + panel, base + d * 0.77 + panel,
                  [r * 0.4, 0.007], [r * 0.28, 0.007], .frame)
        }

        mutating func trunk() throws {
            let hips = try joint("Hips"), spine = try joint("Spine"), chest = try joint("Spine2")
            let neck = try joint("Neck"), head = try joint("Head"), crown = try joint("HeadTop_End")
            let shoulder = try joint("LeftArm"), otherShoulder = try joint("RightArm")
            let hip = try joint("LeftUpLeg"), otherHip = try joint("RightUpLeg")
            let shoulderHalf = simd_distance(shoulder, otherShoulder) * 0.5
            let hipHalf = simd_distance(hip, otherHip) * 0.5
            let pelvisWidth = hipHalf + 0.049
            let waistLength = chest - hips

            part("pelvis", on: "Hips")
            shell(hips - up * 0.074, hips + up * 0.035, [pelvisWidth * 0.77, 0.075], [pelvisWidth, 0.092], .shell)
            shell(hips + front * 0.08 - up * 0.05, hips + front * 0.083 + up * 0.02,
                  [pelvisWidth * 0.25, 0.017], [pelvisWidth * 0.42, 0.017], .frame)
            part("waist", on: "Spine")
            rod(hips, chest, radius: 0.063, .frame)
            for i in 0..<4 {
                let p = hips + waistLength * (0.14 + Float(i) * 0.14)
                shell(p, p + waistLength * 0.08, [pelvisWidth * 0.71, 0.072], [pelvisWidth * 0.75, 0.079], .alloy)
            }

            part("torso", on: "Spine2")
            let chestBase = spine + (chest - spine) * 0.36
            let chestTop = neck - (neck - chest) * 0.12
            shell(chestBase, chestTop, [pelvisWidth * 0.85, 0.088], [shoulderHalf * 0.93, 0.098], .shell)
            rod(otherShoulder, shoulder, radius: 0.055, .frame)
            // The contrasting breastplate tapers to a keel above the abdominal bellows.
            let panelBase = chestBase + (chestTop - chestBase) * 0.24 + front * 0.084
            let panelTop = chestTop - (chestTop - chestBase) * 0.15 + front * 0.095
            shell(panelBase, panelTop, [shoulderHalf * 0.35, 0.012], [shoulderHalf * 0.76, 0.012], .frame)
            let badge = panelBase + (panelTop - panelBase) * 0.72 + front * 0.012
            shell(badge - up * 0.007, badge + up * 0.007, [0.044, 0.004], [0.051, 0.004], .optic)
            let pack = -front * 0.082
            shell(chestBase + pack, chestTop + pack, [pelvisWidth * 0.64, 0.044], [shoulderHalf * 0.71, 0.049], .frame)

            part("neck", on: "Neck")
            rod(chestTop, head, radius: 0.040, .alloy)
            rod(chestTop, chestTop + (head - chestTop) * 0.24, radius: 0.064, .frame)
            part("head", on: "Head")
            let unit = scales["Head"]?.x ?? 1
            let jaw = head - up * (0.023 * unit), h = crown - jaw
            shell(jaw, jaw + h * 0.5, [0.056 * unit, 0.062 * unit], [0.092 * unit, 0.091 * unit], .alloy)
            shell(jaw + h * 0.30, crown, [0.097 * unit, 0.091 * unit], [0.081 * unit, 0.080 * unit], .shell)
            for sign: Float in [-1, 1] {
                let ear = jaw + h * 0.60 + Point(sign * 0.082 * unit, 0, 0)
                bearing(ear, axis: [sign, 0, 0], radius: 0.024 * unit)
            }
            part("visor", on: "Head")
            let face = front * (0.084 * unit)
            shell(jaw + h * 0.41 + face, jaw + h * 0.73 + face,
                  [0.078 * unit, 0.014 * unit], [0.090 * unit, 0.014 * unit], .frame)
            let lens = jaw + h * 0.60 + front * (0.100 * unit)
            for sign: Float in [-1, 1] {
                let p = lens + Point(sign * 0.038 * unit, 0, 0)
                shell(p - up * (0.007 * unit), p + up * (0.007 * unit),
                      [0.029 * unit, 0.003 * unit], [0.029 * unit, 0.003 * unit], .optic)
            }
        }

        mutating func arm(_ side: String) throws {
            let shoulder = try joint(side + "Arm"), elbow = try joint(side + "ForeArm"), wrist = try joint(side + "Hand")
            let prefix = side.lowercased() + "_"
            part(prefix + "shoulder", on: side + "Arm")
            bearing(shoulder, axis: front, radius: 0.082)
            part(prefix + "upper_arm", on: side + "Arm")
            limb(shoulder, elbow, lower: [0.071, 0.071], upper: [0.050, 0.052])
            part(prefix + "elbow", on: side + "ForeArm")
            bearing(elbow, axis: front, radius: 0.047)
            part(prefix + "forearm", on: side + "ForeArm")
            limb(elbow, wrist, lower: [0.061, 0.062], upper: [0.037, 0.040])
            let handScale = scales[side + "Hand"]?.x ?? 1
            part(prefix + "wrist", on: side + "Hand")
            bearing(wrist, axis: up, radius: 0.028 * handScale)
            part(prefix + "hand", on: side + "Hand")
            let knuckle = try joint(side + "HandMiddle1"), palm = knuckle - wrist
            shell(wrist, knuckle + palm * 0.05, [0.021 * handScale, 0.031 * handScale],
                  [0.020 * handScale, 0.047 * handScale], .alloy)
            let back = up * (0.016 * handScale)
            shell(wrist + palm * 0.15 + back, knuckle + back,
                  [0.008 * handScale, 0.029 * handScale], [0.008 * handScale, 0.041 * handScale], .shell)
            for digit in ["Thumb", "Index", "Middle", "Ring", "Pinky"] {
                part(prefix + digit.lowercased(), on: side + "Hand")
                let baseName = side + "Hand" + digit
                let start = try joint(baseName + "1")
                // Tie the knuckles into the palm even when the thumb projects beyond its side.
                let socket = wrist + palm * (digit == "Thumb" ? 0.40 : 0.84)
                rod(socket, start, radius: 0.008 * handScale, .frame, segments: 10)
                for k in 1...3 {
                    bone(baseName + String(k))
                    let a = try joint(baseName + String(k)), b = try joint(baseName + String(k + 1))
                    let r = (0.010 - Float(k - 1) * 0.0015) * handScale
                    rod(a, b, radius: r * 0.66, .frame, segments: 10)
                    shell(a + (b - a) * 0.11, b - (b - a) * 0.08, [r, r], [r * 0.82, r * 0.84], .shell)
                    rod(a - up * r, a + up * r, radius: r * 0.83, .alloy, segments: 10)
                }
            }
        }

        mutating func leg(_ side: String) throws {
            let hip = try joint(side + "UpLeg"), knee = try joint(side + "Leg"), ankle = try joint(side + "Foot")
            let toe = try joint(side + "Toe_End"), prefix = side.lowercased() + "_"
            part(prefix + "hip", on: side + "UpLeg")
            bearing(hip, axis: [1, 0, 0], radius: 0.068)
            part(prefix + "thigh", on: side + "UpLeg")
            limb(hip, knee, lower: [0.082, 0.088], upper: [0.056, 0.060])
            part(prefix + "knee", on: side + "Leg")
            bearing(knee, axis: [1, 0, 0], radius: 0.065)
            let guardCenter = knee + front * 0.049
            shell(guardCenter - up * 0.045, guardCenter + up * 0.036, [0.041, 0.022], [0.058, 0.026], .accent)
            part(prefix + "shin", on: side + "Leg")
            limb(knee, ankle, lower: [0.063, 0.067], upper: [0.044, 0.050])
            part(prefix + "ankle", on: side + "Foot")
            bearing(ankle, axis: [1, 0, 0], radius: 0.043)
            part(prefix + "foot", on: side + "Foot")
            let unit = scales[side + "Foot"]?.x ?? 1
            let length = max(abs(toe.z - ankle.z) + 0.058 * unit, 0.10 * unit)
            let sole = Point((ankle.x + toe.x) * 0.5, min(ankle.y - 0.035 * unit, toe.y - 0.012 * unit),
                             toe.z - length * 0.5 + 0.020 * unit)
            let radius = SIMD2<Float>(0.053 * unit, length * 0.51)
            shell(sole - up * (0.013 * unit), sole + up * (0.012 * unit), radius, radius, .frame)
            shell(sole + up * (0.010 * unit), ankle + up * (0.027 * unit), radius * 0.96,
                  [0.048 * unit, 0.055 * unit], .shell)
        }

        func geometry() -> ProcGeo {
            var g = ProcGeo()
            g.P = points
            g.vertexPoint = mesh.indices.map { pointForVertex[Int($0)] }
            g.primStart = (0...mesh.triangleCount).map { Int32($0 * 3) }
            g.primClosed = Array(repeating: true, count: mesh.triangleCount)
            g.syncCounts()
            g.vertices.set("N", .vector3(mesh.indices.map { mesh.normals[Int($0)] }))
            g.vertices.set("uv", .vector2(mesh.indices.map { mesh.uvs[Int($0)] }))
            g.prims.set("material", .string(finishes, table: [""] + Finish.allCases.map { String(describing: $0) }))
            g.prims.set("part", .string(parts, table: partNames))
            g.prims.set("bone", .string(bones, table: boneNames))
            return g
        }
    }
}
