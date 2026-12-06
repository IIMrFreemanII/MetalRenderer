import simd

/// Longitude on the registered cranium starts at the nose and increases toward anatomical left.
/// The panels share the same surface evaluator. The full-body elevations set its exterior, while
/// the dedicated part drawing sets the lip, light insert, shell returns and transverse temple bore.
struct BotConceptHeadExterior {
    private typealias Point = SIMD3<Float>
    private let front, back, width, lensLip, lensLongitude, lensDepth, forehead: Rail
    private let seam: BotConceptDesign.Interfaces.Seam
    private let crownHeight, chinHeight, lampWidth, lampHeight, lampY: Float
    private let temple: Point
    private let bore: Float
    private let lensEnd: Float = 84 * .pi / 180
    private let halfReveal: Float

    /// A dense monotone rail in one drawing plane, evaluated without a per-vertex contour search.
    private struct Rail {
        let points: [SIMD2<Float>]
        init(_ knots: [SIMD2<Float>]) throws {
            guard knots.count >= 2, zip(knots, knots.dropFirst()).allSatisfy({ $0.x < $1.x }),
                  let guide = BotConceptContour(id: "", points: knots) else {
                throw ProcGraph.EditError("Invalid BotConcept head profile")
            }
            points = guide.samples
        }
        func at(_ x: Float) -> Float {
            if x <= points[0].x { return points[0].y }
            if x >= points[points.count-1].x { return points[points.count-1].y }
            var lo = 0, hi = points.count-1
            while lo + 1 < hi {
                let m = (lo + hi)/2
                if x > points[m].x { lo = m } else { hi = m }
            }
            let a = points[lo], b = points[hi]
            return a.y + (b.y-a.y)*(x-a.x)/(b.x-a.x)
        }
    }

    init(design: BotConceptDesign, profiles: [String: [[Float?]]]) throws {
        func part(_ id: String) throws -> BotConceptDesign.Part {
            guard let p = design.parts.first(where: { $0.id == id }) else {
                throw ProcGraph.EditError("Missing head part " + id)
            }
            return p
        }
        let top = design.nominal_height_mm
        let light = try part("visor_light"), bezel = try part("temple_bezel")
        guard let rows = profiles["head"], rows.allSatisfy({ $0.count == 5 }),
              let seam = design.shared_interfaces.seams.first(where: { $0.id == "crown_visor" }),
              seam.edge_a_mm.count >= 3, seam.edge_a_mm.count == seam.edge_b_mm.count else {
            throw ProcGraph.EditError("Missing crown and visor registration")
        }
        self.seam = seam
        let mid = seam.edge_a_mm.count/2
        halfReveal = simd_distance(seam.edge_a_mm[mid], seam.edge_b_mm[mid])/2
        crownHeight = top
        chinHeight = top - 249
        // Registered front elevation: 58 native pixels across the illuminated arc.
        lampWidth = 106
        lampHeight = light.size.y
        lampY = 1656
        temple = bezel.center
        bore = bezel.size.y/2 + 0.15
        let full = rows.compactMap { row -> SIMD4<Float>? in
            guard let y = row[0], let x = row[2], let z0 = row[3], let z1 = row[4] else { return nil }
            return [y, x, z0, z1]
        }
        guard !full.isEmpty else { throw ProcGraph.EditError("Missing head elevation stations") }
        let first = top-249
        // The stripe interrupts the face outline on the 1660 mm scanline. Span that
        // short interruption with the uninterrupted convex profile above and below it.
        let faceRows = full.filter { $0.x > first && $0.x != 1660 }.map { SIMD2($0.x,$0.w) }
        front = try Rail([[first,92.5],[1551.7,95],[1554,98.5]] + faceRows + [[top,27.08]])
        // Below the ears the rear outline of the head and the rear neck are distinct. The
        // body silhouette contains both; trace the underside of the cheek up from its chin.
        back = try Rail([[first,91.8],[1551.7,88.9],[1554,82.8],[1560,75],[1570,59],[1580,43],[1590,33],[1600,21],[1610,6],[1620,-5],
                         [1630,-20]] + full.filter { $0.x >= 1640 }.map { [$0.x,$0.z] } + [[top,26.92]])
        // The protruding end discs set the overall measured width in the temple band. Use
        // the visible inner contour of the housing there; its bevel emerges around the bore.
        let small: [SIMD2<Float>] = [[first,1.4],[1551.7,7.5],[1554,14],[1560,23],[1570,34],[1580,40],[1590,46]]
        let templeWidths: [SIMD2<Float>] = [[1640,68],[1650,72],[1660,74],[1680,77],[1700,79],[1710,79]]
        width = try Rail(small + full.filter { $0.x >= 1600 && $0.x < 1640 }.map { [$0.x,$0.y] }
                         + templeWidths + full.filter { $0.x >= 1720 }.map { [$0.x,$0.y] } + [[top,0.15]])
        // The body elevation places the visible lower edge of the glass at these longitudes.
        // Behind the temple its last short return meets the authored crown lip.
        let degrees: [SIMD2<Float>] = [[0,1566],[12,1567],[25,1570],[38,1578],[50,1589],[57,1600],
                                       [62,1614],[67,1630],[71,1650],[73,1670],[74,1696],[76,1720],
                                       [79,1742],[84,1758]]
        lensLip = try Rail(degrees)
        lensLongitude = try Rail(degrees.map { [$0.y,$0.x * .pi/180] })
        lensDepth = try Rail([[1566,108],[1570,103],[1575,97],[1580,91.5],[1594,82.3],
                              [1623,67.1],[1662,51.8],[1697,45.8],[1724,38.1],[1744,22.9],
                              [1758,3]])
        // Visible lip traced in the registered side elevation, from the nose around the
        // temple. The hidden mating tongues remain on the dimensioned interface.
        forehead = try Rail([[0,1661],[9,1661.7],[29,1672],[35.1,1684],[43,1707],
                             [53.8,1724],[62.5,1742],[70.5,1752.5],[77.1,1758.3],[86,1761.2],
                             [114,1762],[146,1767],[180,1768]])
    }

    func geometry(for part: BotConceptDesign.Part, in builder: ProcMeshBuilder) throws -> ProcMeshBuilder.Part? {
        switch part.id {
        case "crown_shell": return try crown(in: builder)
        case "visor_lens": return try lens(in: builder)
        case "jaw_rail": return try cheek(in: builder)
        case "visor_light": return try lamp(in: builder)
        default: return nil
        }
    }

    private func surface(_ theta: Float, _ y: Float) -> Point {
        let rx = width.at(y), front = front.at(y), rear = back.at(y)
        let side = rear + (front-rear)*0.225
        let s = sin(theta)
        // The same panel edge appears in both elevations. Select the cross-section fullness
        // that passes through its observed depth at its frontal longitude. This keeps the
        // long chin-to-temple sweep smooth in profile as well as in the front view.
        let edge = lensLongitude.at(y)
        let edgeCos = min(0.985,cos(edge)), edgeSin = sin(edge)
        let depth = (lensDepth.at(y)-side)/max(0.1,front-side)
        let factor = min(0.998,max(0.005,depth/(1+0.24*edgeSin*edgeSin)))
        let fitted = max(0.64,min(6.5,log(factor)/log(edgeCos)))
        let fade = min(1,max(0,(1768-y)/10))
        let taper = 1 + (fitted-1)*fade
        // At the stripe's tips the front drawing gives the width and the side drawing
        // gives its depth. Ease the cross-section through both, keeping the cheek edge
        // fixed. The angular map has unit slope at the midline and at the cheek.
        let q = min(1, abs(theta)/max(edge, 0.001))
        let lower = min(1, max(0, (y-1590)/64))
        let upper = min(1, max(0, (crownHeight-y)/130))
        let roll = lower*lower*(3-2*lower) * upper*upper*(3-2*upper)
        let arc = sin(.pi*q)
        let angle = abs(theta) + edge*0.21*roll*arc*arc
        let c = cos(angle), sideSin = sin(angle)
        let z = c > 0 ? side + (front-side)*pow(c,taper)*(1 + 0.24*sideSin*sideSin) : side + (side-rear)*c
        var x = rx*s
        let r = simd_length(SIMD2(y-temple.y,z-temple.z))
        // The cheek sweeps forward into the machined temple seat. A short annular land gives
        // the bezel a flat mounting face without flattening the rest of the curved cheek.
        let u = min(1,max(0,(r-bore)/40))
        // Blend the annulus into the broad cheek. The fade near the rear midline
        // preserves the registered skull width where the two cheek halves meet.
        let flank = min(1,max(0,(abs(s)-0.12)/0.53))
        let weight = (1-u*u*u*(10+u*(6*u-15))) * flank*flank*(3-2*flank)
        x += (copysign(temple.x-0.8,s) - x)*weight
        return [x,y,z]
    }

    /// Both the aperture and the diffuser follow this swept centerline. Its tips rise
    /// 12 mm around the visor; the covered optics remain in their own machined carrier.
    private func lightElevation(_ a: Float) -> Float {
        let t = width.at(lampY)*sin(a)/(lampWidth/2)
        return lampY + 12*t*t
    }

    private func crownY(_ a: Float) -> Float {
        forehead.at(abs(a)*180 / .pi)
    }

    /// Vertical travel giving a half-reveal across the surface, perpendicular to its curved rim.
    private func crownReveal(_ a: Float) -> Float {
        let h: Float = 0.002, y = crownY(a)
        let du = (surface(a+h,y)-surface(a-h,y))/(2*h)
        let dv = (surface(a,y+0.15)-surface(a,y-0.15))/0.3
        let tangent = (surface(a+h,crownY(a+h))-surface(a-h,crownY(a-h)))/(2*h)
        return halfReveal * simd_length(tangent)/max(1,simd_length(simd_cross(du,dv)))
    }

    private func mountingY(_ a: Float) -> Float {
        let k = (a/lensEnd+1)/2*Float(seam.edge_a_mm.count-1)
        let i = min(Int(k),seam.edge_a_mm.count-2)
        let a0 = (seam.edge_a_mm[i].y+seam.edge_b_mm[i].y)/2
        let a1 = (seam.edge_a_mm[i+1].y+seam.edge_b_mm[i+1].y)/2
        return a0 + (a1-a0)*(k-Float(i))
    }

    /// Positive yaw runs along the outer arc. The return comes back on the inner skin.
    private func returned(_ angles: [Float], height: (Float) -> Float, wall: Float, slot: Bool = false) -> [Point] {
        let outer = angles.map { surface($0,height($0)) }
        let inner = zip(angles,outer).map { a,p -> Point in
            // Offset along the surface normal, including the Y component at the dome and chin.
            let y = p.y
            let u = surface(a + 0.001,y) - surface(a - 0.001,y)
            let v = surface(a,min(crownHeight,y+0.15)) - surface(a,max(chinHeight,y-0.15))
            let n = simd_cross(u,v)
            let fallback = Point(sin(a),0,cos(a))
            var normal = simd_length_squared(n) > 1e-10 ? simd_normalize(n) : fallback
            if y > crownHeight-2 {
                let weight = min(1,(y-crownHeight+2)/1.6)
                normal = simd_normalize(normal*(1-weight) + Point(0,weight,0))
            }
            if slot {
                let d = max(abs(y-lightElevation(a))-lampHeight/2,abs(p.x)-lampWidth/2)
                let w = max(0,min(1,(5-d)/4))
                normal = simd_normalize(normal*(1-w) + Point(0,0,w))
            }
            return p - wall*normal
        }
        return outer + inner.reversed()
    }

    private func series(_ lo: Float, _ hi: Float, _ count: Int) -> [Float] {
        (0...count).map { lo+(hi-lo)*Float($0)/Float(count) }
    }

    private func make(_ name: String, _ rings: [[Point]], _ builder: ProcMeshBuilder) throws -> ProcMeshBuilder.Part {
        try builder.loft(name, sections: rings.map { $0.map { $0/1000 } }, caps: .strip)
    }

    private func crown(in builder: ProcMeshBuilder) throws -> ProcMeshBuilder.Part {
        // Two longitudinal halves meet on the midline, closing the return at the rounded pole.
        var halves: [ProcMeshBuilder.Part] = []
        for (index,edges) in [(-Float.pi,Float(0)),(0,Float.pi)].enumerated() {
            let angles = series(edges.0,edges.1,64)
            let rings = series(0,1,34).map { t in
                returned(angles, height: { a in
                    let lower = crownY(a) + crownReveal(a)
                    return lower + (crownHeight-lower)*(1 - (1-t)*(1-t))
                }, wall: 2.5)
            }
            halves.append(try make("crown_half_" + String(index),rings,builder))
        }
        halves += try mountingTabs(crown: true, in: builder)
        return try builder.merge(halves, named:"crown_shell")
    }

    private func lens(in builder: ProcMeshBuilder) throws -> ProcMeshBuilder.Part {
        let rx = width.at(lampY), radius = lampHeight/2+0.65
        let shoulder = lampWidth/2-lampHeight/2
        let endAngle = asin((shoulder+radius)/rx)
        let lip: (Float) -> Float = { a in self.lensLip.at(abs(a)*180 / .pi) + self.halfReveal }
        let top: (Float) -> Float = { a in self.crownY(a) - self.crownReveal(a) }
        func slotHalfHeight(_ a: Float) -> Float {
            let d = max(0,abs(rx*sin(a))-shoulder)
            return sqrt(max(0,radius*radius - d*d))
        }
        var pieces: [ProcMeshBuilder.Part] = []
        func sheet(_ name: String, _ angles: [Float], _ low: (Float)->Float, _ high: (Float)->Float) throws {
            let rings = series(0,1,29).map { t in
                returned(angles, height: { a in low(a) + t*(high(a)-low(a)) }, wall: 2, slot: true)
            }
            pieces.append(try make("visor_"+name,rings,builder))
        }
        // Arc ends are sampled parametrically so the physical opening has the rounded ends
        // of the diffuser, including its reveal around both tips.
        let endXs = series(0,.pi/2,8).map { shoulder + radius*sin($0) }
        let central = series(-shoulder,shoulder,36)
        let xs = endXs.dropFirst().reversed().map { -$0 } + central + endXs.dropFirst()
        let slotAngles = xs.map { asin($0/rx) }
        let wing = (series(endAngle,lensEnd,36) + lensLip.points.map { $0.x * .pi/180 }.filter {
            $0 > endAngle && $0 < lensEnd
        }).sorted()
        // Leave a minimum spacing at the sampled transition to avoid coincident metre coordinates.
        var wingAngles: [Float] = []
        for a in wing where wingAngles.last.map({ a-$0 > 0.0002 }) ?? true { wingAngles.append(a) }
        try sheet("left_wing",wingAngles.reversed().map { -$0 },lip,top)
        try sheet("lower_lens",slotAngles,lip,{ self.lightElevation($0)-slotHalfHeight($0) })
        try sheet("upper_lens",slotAngles,{ self.lightElevation($0)+slotHalfHeight($0) },top)
        try sheet("right_wing",wingAngles,lip,top)
        pieces += try mountingTabs(crown: false, in: builder)
        return try builder.merge(pieces,named:"visor_lens")
    }

    /// The dimensioned forehead seam is recessed behind the visible overhang. Three mounting
    /// tongues carry the lens up to corresponding saddles on the underside of the crown.
    private func mountingTabs(crown: Bool, in builder: ProcMeshBuilder) throws -> [ProcMeshBuilder.Part] {
        try [-25,0,25].enumerated().map { i, longitude in
            let angles = series(Float(longitude-2) * .pi/180,Float(longitude+2) * .pi/180,6)
            let rings = series(0,1,8).map { t in
                var face: [Point] = [], inside: [Point] = []
                for a in angles {
                    let mount = mountingY(a)
                    let lower = crown ? mount+halfReveal : crownY(a)-6
                    let upper = crown ? mount+8 : mount-halfReveal
                    let y = lower+t*(upper-lower)
                    let inset: Float = crown ? 6.5-4.7*t : 1.6+4.9*min(1,(y-lower)/5)
                    let dir = Point(sin(a),0,cos(a))
                    let p = surface(a,y)-dir*inset
                    face.append(p)
                    inside.append(p-dir*1.4)
                }
                return face + inside.reversed()
            }
            return try make((crown ? "forehead_saddle_" : "forehead_tongue_")+String(i),rings,builder)
        }
    }

    private func cheek(in builder: ProcMeshBuilder) throws -> ProcMeshBuilder.Part {
        // Trace both sides of the 47 mm transverse opening in horizontal section. Outside its
        // extent their edge samples meet, retaining the continuous bridge below and above it.
        let holeRows = series(-.pi/2,.pi/2,48).map { temple.y+bore*sin($0) }
        let top = crownY(.pi)-halfReveal-0.15
        let ys = series(chinHeight, holeRows[0], 68).dropLast() + holeRows
            + series(holeRows.last!,top,32).dropFirst()
        var frontPatch: [[Point]] = [], rearPatch: [[Point]] = []
        for y in ys {
            let frontAngle: Float
            if y <= lensLip.at(0)-halfReveal { frontAngle = 0 }
            else if y <= lensLip.at(84)-halfReveal {
                frontAngle = inverse(target: y + halfReveal, lo: 0, hi: lensEnd,
                                     function: { self.lensLip.at($0*180 / .pi) })
            } else if y < crownY(lensEnd)-halfReveal { frontAngle = lensEnd }
            else { frontAngle = inverse(target:y+halfReveal,lo:lensEnd,hi:.pi,function:crownY) }
            let derivative = simd_length(surface(frontAngle+0.002,y)-surface(frontAngle-0.002,y))/0.004
            let taper = min(1,max(0,(y-1570)/40)) * min(1,max(0,(1765-y)/3))
            let angularGap = min(0.022,1.7/max(1,derivative))*taper
            let lipAngle = min(.pi-0.01,frontAngle+angularGap)
            let start = surface(lipAngle,y), end = surface(.pi,y)
            let d = y-temple.y
            let r: Float = abs(d) >= bore-0.001 ? 0 : sqrt(bore*bore-d*d)
            let center = min(start.z-0.002,max(end.z+0.002,temple.z))
            func longitude(_ z: Float) -> Float {
                inverse(target: -z, lo:lipAngle, hi:.pi, function: { -self.surface($0,y).z })
            }
            // Beyond the bore a constant interior fraction prevents skinny artificial tails
            // in either loft as the complete cheek narrows toward the chin or rear pole.
            // Keep the split on the axle beyond each tangent: a fast diagonal drift
            // here twists the skin across the shallow, curved seat below the bezel.
            let u = min(1,max(0,(abs(d)-bore-20)/50))
            let w = u*u*(3-2*u)
            let split = center + w*((end.z+start.z)/2-center)
            let fore = longitude(min(start.z-0.00001,split+r))
            let aft = longitude(max(end.z+0.00001,split-r))
            func strip(_ a: Float,_ b: Float) -> [Point] {
                // Uniform steps in angle crowd triangles at the front/rear poles and
                // stretch them at the side tangent. Sample both depth and longitude to
                // resolve the curved annulus on either side of the vertical split.
                let za = surface(a,y).z, zb = surface(b,y).z
                let angles = series(0,1,40).map { t -> Float in
                    if t == 0 { return a }
                    if t == 1 { return b }
                    return (a+(b-a)*t + longitude(za+(zb-za)*t))/2
                }
                let outer = angles.map { surface($0,y) }
                let thickness = min(2.5, max(0.15,width.at(y)*0.2))
                let inner = zip(angles,outer).map { t,p -> Point in
                    let dist = simd_length(SIMD2(y-temple.y,p.z-temple.z))
                    let blend = min(1,max(0,(dist-bore)/12))
                    return p-thickness*simd_normalize(Point((1-blend)+blend*sin(t),0,blend*cos(t)))
                }
                return outer + inner.reversed()
            }
            frontPatch.append(strip(lipAngle,fore))
            rearPatch.append(strip(aft,.pi))
        }
        // Keep the bore wall. Above and below the opening both patches have a coincident
        // return at their join. Remove those internal faces before welding the skin.
        let joinedRows = zip(ys, ys.dropFirst()).enumerated().compactMap { row, ends in
            ends.1 <= holeRows[0] || ends.0 >= holeRows.last! ? row : nil
        }
        func joinedPatch(_ name: String, _ sections: [[Point]], forward: Bool) throws -> ProcMeshBuilder.Part {
            let width = sections[0].count
            let column = forward ? width/2-1 : width-1
            let faces = joinedRows.map { String($0*width+column) }.joined(separator: " ")
            return try make(name, sections, builder)
                .then(.blast, named: name+"_open", params: ["group": .string(faces)])
        }
        let panels = try [joinedPatch("cheek_forward",frontPatch,forward:true),
                          joinedPatch("cheek_rear",rearPatch,forward:false)]
        return try builder.merge(panels,named:"cheek_panels")
            .then(.fuse,named:"jaw_rail",params:["dist": .float(0.0000003)])
    }

    private func inverse(target: Float, lo: Float, hi: Float, function: (Float)->Float) -> Float {
        var a=lo,b=hi
        for _ in 0..<22 {
            let mid=(a+b)/2
            if function(mid)<target { a=mid } else { b=mid }
        }
        return (a+b)/2
    }

    private func lamp(in builder: ProcMeshBuilder) throws -> ProcMeshBuilder.Part {
        let r = lampHeight/2, shoulder = lampWidth/2-r
        let caps = series(0,.pi/2,8).map { shoulder+r*sin($0) }
        let xs = caps.dropFirst().reversed().map { -$0 } + series(-shoulder,shoulder,42) + caps.dropFirst()
        let rings = xs.map { x -> [Point] in
            let a = asin(x/width.at(lampY))
            let center = surface(a,lightElevation(a))
            let h = sqrt(max(0.015,r*r-pow(max(0,abs(x)-shoulder),2)))
            return (0..<16).map { i in
                let phi = Float(i)*2 * .pi/16
                return Point(center.x,center.y+h*cos(phi),center.z-0.6+1.15*sin(phi))
            }
        }
        return try builder.loft("visor_light", sections: rings.map { $0.map { $0/1000 } })
    }
}
