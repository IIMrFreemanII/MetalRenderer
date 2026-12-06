import simd

/// The internal head assembly is dimensioned in registered millimetres. The head and neck use
/// separate rigid owners; the skull ball sits on the registered head pivot in both poses.
enum BotConceptHeadMechanism {
    private typealias Point = SIMD3<Float>
    private typealias Part = ProcMeshBuilder.Part
    private typealias Definition = BotConceptDesign.Part

    static func geometry(for part: BotConceptDesign.Part, design: BotConceptDesign,
                         headProfile: [[Float?]], collarDeckLip: [SIMD3<Float>] = [],
                         in builder: ProcMeshBuilder) throws -> ProcMeshBuilder.Part? {
        let c = part.center, size = part.size
        switch part.id {
        case "cranial_frame":
            return try frame(part, design: design, headProfile: headProfile, in: builder)
        case "neck_collar":
            guard let chest = design.parts.first(where: { $0.id == "breastplate" }),
                  let deckTop = try stations(chest).last?.y,
                  let seam = design.shared_interfaces.seams.first(where: { $0.id == "collar_breastplate" }),
                  let collarEdge = seam.edge_a_mm.first, let deckEdge = seam.edge_b_mm.first else {
                throw ProcGraph.EditError("Missing front collar seat")
            }
            return try neckSleeve(part, deckLip: collarDeckLip,
                                  frontSeat: deckTop + simd_distance(collarEdge, deckEdge), in: builder)
        case "neck_seal":
            return try neckSleeve(part, deckLip: [], in: builder)
        case "temple_shaft", "temple_disc", "neck_post":
            let upright = part.id == "neck_post"
            let h = (upright ? size.y : size.x) / 2, r = (upright ? size.x : size.y) / 2
            let bevel: Float = part.id == "temple_disc" ? 1 : 0.8
            let section: [SIMD2<Float>] = [
                [-h, 0], [-h, r-bevel], [-h+bevel, r], [h-bevel, r], [h, r-bevel], [h, 0],
            ]
            return try lathe(part.id, center: c, axis: upright ? [0,1,0] : [1,0,0], section: section, in: builder)
        case "temple_bezel":
            let h = size.x/2, outer = size.y/2, inner: Float = 16.5
            // Both retaining lips stand proud of the recessed outer face.
            let section: [SIMD2<Float>] = [
                [-h,outer-0.7], [-h+0.7,outer], [h-0.7,outer], [h,outer-0.7],
                [h,outer-1.4], [h-1.2,outer-2.4], [h-1.2,inner+1.1],
                [h-0.4,inner+0.45], [h-0.4,inner+0.2], [h-0.6,inner], [-h,inner],
            ]
            return try lathe(part.id, center: c, axis: [1,0,0], section: section, in: builder)
        case "sensor_bar":
            return try sensors(part, design: design, in: builder)
        case "sensor_lens_inner", "sensor_lens_outer", "skull_ball":
            return try builder.ellipsoid(part.id, radii: .init(size.x/2000, size.y/2000, size.z/2000),
                                         center: .init(c.x/1000, c.y/1000, c.z/1000), segments: 48, rows: 25)
        default:
            return nil
        }
    }

    /// Axial distance and radial distance form a closed turning profile. The tool's axis and
    /// starting radial direction are orthogonal for both the X temple axis and the Y neck axis.
    private static func lathe(_ name: String, center: Point, axis: Point, section: [SIMD2<Float>],
                              in builder: ProcMeshBuilder) throws -> Part {
        let radial: Point = axis.x == 0 ? [1,0,0] : [0,1,0]
        let points = section.map { (center + $0.x * axis + $0.y * radial) / 1000 }
        let profile = try builder.node(.add, named: name + "_section",
                                       params: ["points": .points(points), "connect": .string("closed")])
        return try profile.then(.revolve, named: name, params: ["origin": .vec3(center/1000),
                                "dir": .vec3(axis), "divs": .int(64)])
    }

    private struct Station {
        let y: Float
        let x, z, rx, rz: Float
    }

    private static func stations(_ part: Definition) throws -> [Station] {
        let c = part.construction
        guard let data = c.stations, data.count >= 2 else {
            throw ProcGraph.EditError("Missing section profile for " + part.id)
        }
        let rows = try data.map { row -> Station in
            guard row.count == 5, row[3] > 0, row[4] > 0 else {
                throw ProcGraph.EditError("Invalid head section in " + part.id)
            }
            return Station(y: c.center.y + c.size.y*(row[0]-0.5), x: c.center.x+row[1],
                           z: c.center.z+row[2], rx: row[3]/2, rz: row[4]/2)
        }
        guard zip(rows, rows.dropFirst()).allSatisfy({ $0.y < $1.y }) else {
            throw ProcGraph.EditError("Head sections must increase in elevation for " + part.id)
        }
        return rows
    }

    private static func sample(_ rows: [Station], at y: Float) -> Station {
        guard let i = rows.indices.dropFirst().first(where: { rows[$0].y >= y }) else { return rows.last! }
        let a = rows[i-1], b = rows[i], t = max(0, (y-a.y)/(b.y-a.y))
        return Station(y: y, x: a.x+t*(b.x-a.x), z: a.z+t*(b.z-a.z),
                       rx: a.rx+t*(b.rx-a.rx), rz: a.rz+t*(b.rz-a.rz))
    }

    /// Sweep a closed meridian (outer wall up, inner wall down) round Y. The loft returns
    /// across each rim. Welding the repeated longitude gives one watertight open-bore sleeve.
    private static func sleeve(_ name: String, heights: [Float], sides: Int, in builder: ProcMeshBuilder,
                               point: (Float, Float, Bool) -> Point) throws -> Part {
        let sections = (0...sides).map { i -> [Point] in
            let a = Float(i % sides) * 2 * .pi / Float(sides)
            return heights.map { point($0, a, false)/1000 } + heights.reversed().map { point($0, a, true)/1000 }
        }
        return try builder.loft(name + "_wall", sections: sections, capped: false)
            .then(.fuse, named: name, params: ["dist": .float(0.0000005)])
    }

    private static func neckSleeve(_ part: Definition, deckLip: [Point], frontSeat: Float? = nil,
                                   in builder: ProcMeshBuilder) throws -> Part {
        let collar = part.id == "neck_collar"
        let rows: [Station]
        if collar {
            rows = try stations(part)
        } else {
            // Horizontal sections traced across the registered front and side elevations.
            // The lip finishes inside the lower skull, where the rear nape meets the jaw.
            let outline: [(height: Float, halfWidth: Float, back: Float, front: Float)] = [
                (1513,44,-44,42), (1527,47,-46,46), (1534,49,-49,46),
                (1540,50,-46,47), (1550,52,-41,49), (1560,50,-38,52),
                (1570,48,-34,53), (1580,45,-32,53), (1590,41,-30.5,54),
                (1601,37,-30,56), (1616,32,-30,56), (1626,29,-26,50),
                (1640,23,-22,42),
            ]
            rows = outline.map { s in
                Station(y: s.height, x: 0, z: (s.back+s.front)/2,
                        rx: s.halfWidth, rz: (s.front-s.back)/2)
            }
        }
        let wall: Float = collar ? 3 : 2.5
        let base = rows[0].y
        let grooves: [Float] = collar ? [] : [1536,1544,1552]
        var heights = rows.map(\.y)
        // The middle ordinate reaches the full groove depth. The flanks roll into the sleeve.
        for y in grooves { heights += [-0.5, -0.32, 0, 0.32, 0.5].map { y+$0 } }
        if collar && !deckLip.isEmpty { heights.append(base + 12) }
        heights = Array(Set(heights)).sorted()
        return try sleeve(part.id, heights: heights, sides: 64, in: builder) { y, a, inner in
            let s = sample(rows, at: y), ax = cos(a), az = sin(a)
            let recess = grooves.reduce(Float(0)) { max($0, max(0, 1 - abs(y-$1)/0.5)) }
            let rear = min(1, max(0, -az*4))
            let offset = inner ? wall : 0.7*rear*recess
            var p = Point(s.x + (s.rx-offset)*ax, y, s.z + (s.rz-offset)*az)
            if collar, deckLip.count >= 2, y < base+12 {
                // The chassis deck is fitted independently to the body elevations. Follow its
                // actual front lip around the bottom edge with the specified 2 mm reveal.
                let angle = acos(min(1, max(-1, -ax)))
                let u = angle / .pi * Float(deckLip.count-1)
                let i = min(Int(u), deckLip.count-2), t = u-Float(i)
                let deck = deckLip[i] + t*(deckLip[i+1]-deckLip[i])
                let r = rows[0], fade = (base+12-y)/12
                let deltaX = deck.x - (r.x+(r.rx+2)*ax)
                let deltaZ = deck.z - (r.z+(r.rz+2)*abs(az))
                p.x += fade*deltaX
                // Ease the two temple-side end offsets into the unobserved rear half.
                let rearBlend = az >= 0 ? 1 : max(0, 1+az*3)
                p.z += fade * deltaZ * rearBlend
            }
            if let frontSeat {
                // The shoulder deck rises from its inside edge to the top breastplate ring.
                // Lift the front skirt over that ledge and blend into the free rear skirt.
                func eased(_ value: Float) -> Float {
                    let t = min(1, max(0, value))
                    return t*t*(3 - 2*t)
                }
                let upperLip = rows[rows.count - 1].y
                p.y += (frontSeat - base) * eased(1 + 2*az) * eased((upperLip - y)/(upperLip - base))
            }
            return p
        }
    }

    private static func frame(_ part: Definition, design: BotConceptDesign, headProfile: [[Float?]], in builder: ProcMeshBuilder) throws -> Part {
        let rows = try stations(part)
        let silhouette = headProfile.compactMap { row -> Station? in
            guard row.count == 5, let y = row[0], let xl = row[1], let xr = row[2],
                  let zl = row[3], let zr = row[4] else { return nil }
            return Station(y: y, x: (xl+xr)/2, z: (zl+zr)/2, rx: (xr-xl)/2, rz: (zr-zl)/2)
        }
        guard silhouette.count >= 2 else { throw ProcGraph.EditError("Missing registered head silhouette") }
        // Partition the elliptical wall at the service-door sill and lintel. Two returned
        // strips wrap each cheek around the round transverse socket. The socket's Z edges
        // are the exact chords of its YZ circle at each elevation, including the inside wall.
        let doorLow: Float = 1652, doorHigh: Float = 1728
        let center = Point(0,1698,-18)
        let bore: Float = 12.65
        let rimLevels = (0...32).map { center.y + bore*cos(Float($0) * .pi/32) }
        let elevations = Array(Set(rows.map(\.y) + silhouette.map(\.y) + rimLevels)).sorted()
        let limits = [rows[0].y, doorLow, doorHigh, rows.last!.y]
        var cheek: [Part] = []
        for band in 0..<3 {
            let low = limits[band], high = limits[band+1]
            let levels = [low] + elevations.filter { $0 > low && $0 < high } + [high]
            for anterior in [true, false] {
                let rings = levels.map { y -> [Point] in
                    let row = sample(rows, at: y), hull = sample(silhouette, at: y)
                    let rx = min(row.rx, hull.rx-12)
                    let rear = max(row.z-row.rz, hull.z-hull.rz+12)
                    let front = min(row.z+row.rz, hull.z+hull.rz-14)
                    let rz = (front-rear)/2, zc = (front+rear)/2
                    let halfChord = sqrt(max(0, bore*bore - (y-center.y)*(y-center.y)))
                    func arc(inset: Float) -> [Point] {
                        func angle(atZ z: Float) -> Float { acos(min(1,max(-1,(z-zc)/(rz-inset)))) }
                        let door = min(asin(min(1,54/(rx-inset))), angle(atZ: 32))
                        let split = min(0.86 * .pi, max(0.35 * .pi, angle(atZ: center.z)))
                        let a = anterior ? (band == 1 ? door : 0) : (halfChord > 0 ? angle(atZ: center.z-halfChord) : split)
                        let b = anterior ? (halfChord > 0 ? angle(atZ: center.z+halfChord) : split) : .pi
                        return (0...16).map { i in
                            let phi = a + (b-a)*Float(i)/16
                            return Point(row.x+(rx-inset)*sin(phi), y, zc+(rz-inset)*cos(phi))/1000
                        }
                    }
                    return arc(inset: 0) + arc(inset: 3).reversed()
                }
                let region = anterior ? "front" : "rear"
                cheek.append(try builder.loft("cranial_" + region + String(band), sections: rings, caps: .strip))
            }
        }
        // H09 seats the sensor housing on the inner frame. Two shoulders reach from
        // the cheek to thin runners at the back corners of the bar. Only these 4 mm
        // runners project into the clearance volume of the 108 × 76 service opening.
        guard let bar = design.parts.first(where: { $0.id == "sensor_bar" }) else {
            throw ProcGraph.EditError("Missing sensor bar mounting datum")
        }
        let x = bar.size.x/2-6, back = bar.center.z-bar.size.z/2
        let footprint: [SIMD2<Float>] = [[x,back+1], [x+4,back+1], [x+4,31],
                                          [70,22], [70,18], [x,27]]
        let runner = [-2,2].map { (dy: Float) in
            footprint.map { Point($0.x, bar.center.y+dy, $0.y)/1000 }
        }
        cheek.append(try builder.loft("cranial_sensor_mount", sections: runner))
        let leftWall = try builder.merge(cheek, named: "cranial_left_wall")
        let socketed = try leftWall.then(.mirror, named: "cranial_frame_walls", params: ["keeporiginal": .bool(true)])
        let boss: [SIMD2<Float>] = [[52,15],[54,17],[76,17],[78,15],[78,12.65],[52,12.65]]
        let left = try lathe("cranial_left_boss", center: center, axis: [1,0,0], section: boss, in: builder)
        let right = try lathe("cranial_right_boss", center: center, axis: [-1,0,0], section: boss, in: builder)
        return try builder.merge([socketed,left,right], named: part.id)
    }

    /// Form a rounded housing by sampling parallel XY sections through the two end bevels.
    /// Four blind bores cut the front by 3.5 mm; the glass lenses seat halfway into them.
    private static func sensors(_ part: Definition, design: BotConceptDesign, in builder: ProcMeshBuilder) throws -> Part {
        let c = part.center, h = part.size/2, bevel: Float = 2.5
        let layers: [(z: Float, inset: Float)] = [(-h.z,bevel),(-h.z+0.7,0.8),(-h.z+bevel,0),
                                                  (h.z-bevel,0),(h.z-0.7,0.8),(h.z,bevel)]
        let rings = layers.map { layer -> [Point] in
            let radius = max(0.45, bevel-layer.inset)
            return (0..<4).flatMap { corner -> [Point] in
                let sx: Float = corner == 0 || corner == 3 ? 1 : -1
                let sy: Float = corner < 2 ? 1 : -1
                return (0...6).map { j in
                    let a = Float(corner) * .pi/2 + Float(j) * .pi/12
                    let x = sx*(h.x-layer.inset-radius) + radius*cos(a)
                    let y = sy*(h.y-layer.inset-radius) + radius*sin(a)
                    return (c + Point(x,y,layer.z))/1000
                }
            }
        }
        let housing = try builder.loft("sensor_housing", sections: rings)
        var bores: [Part] = []
        for id in ["sensor_lens_inner", "sensor_lens_outer"] {
            guard let lens = design.parts.first(where: { $0.id == id }) else {
                throw ProcGraph.EditError("Missing sensor recess datum for " + id)
            }
            for sign: Float in [-1,1] {
                let name = id + (sign > 0 ? "_left_tool" : "_right_tool")
                let origin = Point(sign*lens.center.x,lens.center.y,c.z+h.z)
                bores.append(try lathe(name, center: origin, axis: [0,0,1],
                             section: [[-3.5,0],[-3.5,4.5],[2,4.5],[2,0]], in: builder))
            }
        }
        let tool = try builder.merge(bores, named: "sensor_recess_cutters")
        return try housing.subtracting(tool, named: part.id)
    }
}
