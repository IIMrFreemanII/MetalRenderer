/// Multipliers of the humanoid’s rest proportions. Shared attachments size both sides; left and right can override individual dimensions.
package struct HumanoidProportions {
    package struct Pelvis {
        package var width: Float
        package var torso = Torso()
        package var thigh = Thigh()

        package init(width: Float = 1) { self.width = width }

        package func attaching(torso: Torso) -> Self {
            var part = self
            part.torso = torso
            return part
        }

        package func attaching(thigh: Thigh) -> Self {
            var part = self
            part.thigh = thigh
            return part
        }
    }

    package struct Torso {
        package var length: Float
        package var neck = Neck()
        package var shoulders = Shoulders()

        package init(length: Float = 1) { self.length = length }

        package func attaching(neck: Neck) -> Self {
            var part = self
            part.neck = neck
            return part
        }

        package func attaching(shoulders: Shoulders) -> Self {
            var part = self
            part.shoulders = shoulders
            return part
        }
    }

    package struct Neck {
        package var length: Float
        package var head = Head()

        package init(length: Float = 1) { self.length = length }

        package func attaching(head: Head) -> Self {
            var part = self
            part.head = head
            return part
        }
    }

    package struct Head {
        package var size: Float
        package init(size: Float = 1) { self.size = size }
    }

    package struct Shoulders {
        package var width: Float
        package var upperArm = UpperArm()

        package init(width: Float = 1) { self.width = width }

        package func attaching(upperArm: UpperArm) -> Self {
            var part = self
            part.upperArm = upperArm
            return part
        }
    }

    package struct UpperArm {
        fileprivate var dimensionWasSet = true
        package var length: Float { didSet { dimensionWasSet = true } }
        package var forearm = Forearm()

        package init(length: Float = 1) { self.length = length }

        package func attaching(forearm: Forearm) -> Self {
            var part = self
            part.forearm = forearm
            return part
        }

        /// Attach to the current forearm while assembling this limb from root to tip.
        package func attaching(hand: Hand) -> Self {
            attaching(forearm: forearm.attaching(hand: hand))
        }
    }

    package struct Forearm {
        fileprivate var dimensionWasSet = true
        package var length: Float { didSet { dimensionWasSet = true } }
        package var hand = Hand()

        package init(length: Float = 1) { self.length = length }

        package func attaching(hand: Hand) -> Self {
            var part = self
            part.hand = hand
            return part
        }
    }

    package struct Hand {
        fileprivate var dimensionWasSet = true
        package var size: Float { didSet { dimensionWasSet = true } }
        package init(size: Float = 1) { self.size = size }
    }

    package struct Thigh {
        fileprivate var dimensionWasSet = true
        package var length: Float { didSet { dimensionWasSet = true } }
        package var shin = Shin()

        package init(length: Float = 1) { self.length = length }

        package func attaching(shin: Shin) -> Self {
            var part = self
            part.shin = shin
            return part
        }

        /// Attach to the current shin while assembling this limb from root to tip.
        package func attaching(foot: Foot) -> Self {
            attaching(shin: shin.attaching(foot: foot))
        }
    }

    package struct Shin {
        fileprivate var dimensionWasSet = true
        package var length: Float { didSet { dimensionWasSet = true } }
        package var foot = Foot()

        package init(length: Float = 1) { self.length = length }

        package func attaching(foot: Foot) -> Self {
            var part = self
            part.foot = foot
            return part
        }
    }

    package struct Foot {
        fileprivate var dimensionWasSet = true
        package var size: Float { didSet { dimensionWasSet = true } }
        package init(size: Float = 1) { self.size = size }
    }

    /// One anatomical side, using the same arm and leg attachment types as the shared rig.
    package struct Limbs {
        fileprivate var shoulderWasSet = true
        package var shoulderWidth: Float = 1 { didSet { shoulderWasSet = true } }
        package var upperArm = UpperArm()
        package var thigh = Thigh()

        package init() {}
    }

    // Store only the dimensions which override the shared chain. These keys are also the
    // native Robot Body parameters, so a saved graph keeps the same inheritance semantics.
    fileprivate var limbOverrides: [String: Float] = [:]
    fileprivate var editedLimbFields: Set<String> = []
    package var left: Limbs {
        get { limbs(on: .left) }
        set { setLimbs(newValue, on: .left) }
    }
    package var right: Limbs {
        get { limbs(on: .right) }
        set { setLimbs(newValue, on: .right) }
    }

    private var sharedLimbs: Limbs {
        var limbs = Limbs()
        limbs.shoulderWidth = shoulderWidth
        limbs.upperArm = upperArm
        limbs.thigh = thigh
        return limbs
    }

    private func limbs(on side: RobotLimbSide) -> Limbs {
        var limbs = sharedLimbs
        for part in RobotLimbPart.allCases {
            let field = part.limbField
            if let value = limbOverrides[part.parameter(on: side)] { limbs[keyPath: field.value] = value }
            limbs[keyPath: field.wasSet] = false
        }
        return limbs
    }

    private mutating func setLimbs(_ limbs: Limbs, on side: RobotLimbSide) {
        let shared = sharedLimbs
        for part in RobotLimbPart.allCases {
            let field = part.limbField, name = part.parameter(on: side)
            let inherited = shared[keyPath: field.value], value = limbs[keyPath: field.value]
            // A nested Swift write sets the whole side back. Preserve untouched overrides,
            // including those whose value happens to equal the current bilateral dimension.
            if limbs[keyPath: field.wasSet] || value != (limbOverrides[name] ?? inherited) {
                limbOverrides[name] = value == inherited ? nil : value
                editedLimbFields.insert(name)
            }
        }
    }

    package var pelvis = Pelvis()

    package init() {}

    // Convenient paths into the same hierarchy used by the typed attachments.
    package var upperArm: UpperArm {
        get { pelvis.torso.shoulders.upperArm }
        set { pelvis.torso.shoulders.upperArm = newValue }
    }

    package var thigh: Thigh {
        get { pelvis.thigh }
        set { pelvis.thigh = newValue }
    }

    package var hipWidth: Float {
        get { pelvis.width }
        set { pelvis.width = newValue }
    }

    package var torsoLength: Float {
        get { pelvis.torso.length }
        set { pelvis.torso.length = newValue }
    }

    package var neckLength: Float {
        get { pelvis.torso.neck.length }
        set { pelvis.torso.neck.length = newValue }
    }

    package var headSize: Float {
        get { pelvis.torso.neck.head.size }
        set { pelvis.torso.neck.head.size = newValue }
    }

    package var shoulderWidth: Float {
        get { pelvis.torso.shoulders.width }
        set { pelvis.torso.shoulders.width = newValue }
    }

    package var handSize: Float {
        get { pelvis.torso.shoulders.upperArm.forearm.hand.size }
        set { pelvis.torso.shoulders.upperArm.forearm.hand.size = newValue }
    }

    package var thighLength: Float {
        get { pelvis.thigh.length }
        set { pelvis.thigh.length = newValue }
    }

    package var shinLength: Float {
        get { pelvis.thigh.shin.length }
        set { pelvis.thigh.shin.length = newValue }
    }

    package var footSize: Float {
        get { pelvis.thigh.shin.foot.size }
        set { pelvis.thigh.shin.foot.size = newValue }
    }

    // In the rest pose arms point along X and the torso and legs along Y. These control names
    // are the saved asset's interface and the order is its slider order in the editor.
    fileprivate typealias Control = (name: String, field: WritableKeyPath<Self, Float>,
                                     group: String, axes: String, span: ClosedRange<Float>)
    fileprivate static let controls: [Control] = [
        ("hip_width", \.pelvis.width, "pelvis", "x", 0.7...1.35),
        ("torso_length", \.pelvis.torso.length, "torso", "y", 0.75...1.35),
        ("neck_length", \.pelvis.torso.neck.length, "neck", "y", 0.7...1.35),
        ("head_size", \.pelvis.torso.neck.head.size, "head", "xyz", 0.8...1.25),
        ("shoulder_width", \.pelvis.torso.shoulders.width, "shoulders", "x", 0.7...1.4),
        ("upper_arm_length", \.pelvis.torso.shoulders.upperArm.length, "upper_arms", "x", 0.7...1.4),
        ("forearm_length", \.pelvis.torso.shoulders.upperArm.forearm.length, "forearms", "x", 0.7...1.4),
        ("hand_size", \.pelvis.torso.shoulders.upperArm.forearm.hand.size, "hands", "xyz", 0.75...1.3),
        ("thigh_length", \.pelvis.thigh.length, "thighs", "y", 0.7...1.4),
        ("shin_length", \.pelvis.thigh.shin.length, "shins", "y", 0.7...1.4),
        ("foot_size", \.pelvis.thigh.shin.foot.size, "feet", "xyz", 0.75...1.3)
    ]

    fileprivate func validate() throws {
        for control in Self.controls {
            let value = self[keyPath: control.field]
            guard value.isFinite, value > 0 else {
                throw ProcGraph.EditError("\(control.name) needs a positive finite proportion")
            }
        }
        for (name, value) in limbOverrides where !value.isFinite || value <= 0 {
            throw ProcGraph.EditError("\(name) needs a positive finite proportion")
        }
    }
}

private extension RobotLimbPart {
    typealias Limbs = HumanoidProportions.Limbs
    var limbField: (value: WritableKeyPath<Limbs, Float>, wasSet: WritableKeyPath<Limbs, Bool>) {
        switch self {
        case .shoulderWidth: return (\.shoulderWidth, \.shoulderWasSet)
        case .upperArmLength: return (\.upperArm.length, \.upperArm.dimensionWasSet)
        case .forearmLength: return (\.upperArm.forearm.length, \.upperArm.forearm.dimensionWasSet)
        case .handSize: return (\.upperArm.forearm.hand.size, \.upperArm.forearm.hand.dimensionWasSet)
        case .thighLength: return (\.thigh.length, \.thigh.dimensionWasSet)
        case .shinLength: return (\.thigh.shin.length, \.thigh.shin.dimensionWasSet)
        case .footSize: return (\.thigh.shin.foot.size, \.thigh.shin.foot.dimensionWasSet)
        }
    }
}

extension ProcMeshBuilder {
    /// Start from the rest proportions and configure the body inline.
    package func humanoidRobot(_ configure: (inout HumanoidProportions) -> Void) throws -> Part {
        var proportions = HumanoidProportions()
        configure(&proportions)
        return try humanoidRobot(proportions)
    }

    /// Author a rest skeleton, its editable proportion controls, and the robot mesh on its solved joints.
    package func humanoidRobot(_ proportions: HumanoidProportions = .init()) throws -> Part {
        try proportions.validate()
        return try transaction {
            var skeleton = try node(.humanrest, named: "skeleton")
            for binding in HumanoidProportions.controls {
                try control(binding.name, value: .float(proportions[keyPath: binding.field]), span: binding.span)
                skeleton = try skeleton.then(.attribcreate, named: "adjust_" + binding.name, params: [
                    "class": .string("point"), "name": .string("scale"), "type": .string("vector3"),
                    "group": .string(binding.group), "value": .vec4([1, 1, 1, 0])
                ])
                for axis in binding.axes {
                    try skeleton.expression("value\(axis)", "ch(\"../\(binding.name)\")")
                }
            }
            return try skeleton.then(.robotbody, named: "robot_body", params: proportions.limbOverrides.mapValues(ProcParam.float))
        }
    }
}

extension ProcAsset {
    /// Cook a variation from this asset's authored defaults, including assets read from disk.
    package func cookHumanoid(_ edit: (inout HumanoidProportions) -> Void) throws -> Cooked {
        var proportions = HumanoidProportions()
        for binding in HumanoidProportions.controls {
            let matching = graph.interface.filter { $0.name == binding.name }
            guard matching.count == 1, case .float(let value) = matching[0].value else {
                throw ProcGraph.EditError("\(name) needs one float control named \(binding.name)")
            }
            proportions[keyPath: binding.field] = value
        }
        guard let output = graph.outputNode else { throw ProcGraph.EditError("\(name) has no output") }
        let upstream = graph.upstream(of: output)
        let bodies = graph.nodes.indices.filter { graph.nodes[$0].kind == .robotbody && upstream.contains(graph.nodes[$0].id) }
        // Read authored side defaults from the body actually contributing to the output.
        // Bilateral-only recipes can still use their existing eleven controls on other graphs.
        if bodies.count == 1 {
            let body = graph.applying([:]).nodes[bodies[0]]
            for side in RobotLimbSide.allCases {
                for part in RobotLimbPart.allCases {
                    let key = part.parameter(on: side)
                    if case .float(let value)? = body.params[key], value != 0 {
                        proportions.limbOverrides[key] = value
                    }
                }
            }
        }
        let authored = proportions.limbOverrides
        edit(&proportions)
        try proportions.validate()
        var values: [String: ProcParam] = [:]
        for binding in HumanoidProportions.controls {
            values[binding.name] = .float(proportions[keyPath: binding.field])
        }
        var asset = self
        var edited = proportions.editedLimbFields
        // Assigning an entire proportions value in the closure also replaces its previous overrides.
        for key in Set(authored.keys).union(proportions.limbOverrides.keys) where authored[key] != proportions.limbOverrides[key] {
            edited.insert(key)
        }
        if !edited.isEmpty {
            guard bodies.count == 1 else {
                throw ProcGraph.EditError("\(name) needs a single upstream Robot Body to edit one side")
            }
            let index = bodies[0]
            let body = graph.nodes[index]
            // Promoted controls are applied again by cook. Disconnect just the edited targets
            // on this asset copy; other targets of the same controls still receive their values.
            for k in asset.graph.interface.indices {
                asset.graph.interface[k].targets.removeAll { target in
                    guard edited.contains(target.param), let targetNode = graph.node(named: target.node) else { return false }
                    return targetNode.path.isEmpty && targetNode.node.id == body.id
                }
            }
            for key in edited {
                asset.graph.nodes[index].params[key] = proportions.limbOverrides[key].map(ProcParam.float)
                asset.graph.nodes[index].expressions[key] = nil
                asset.graph.nodes[index].curves[key] = nil
            }
        }
        return try asset.cook(values).get()
    }
}
