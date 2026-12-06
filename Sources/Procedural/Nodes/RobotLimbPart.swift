import Foundation

enum RobotLimbSide: String, CaseIterable {
    case left, right

    var jointPrefix: String { rawValue.capitalized }
}

/// Each setting belongs to a joint on one side of the rest skeleton. Hands and feet also
/// size the finger and toe joints below them.
enum RobotLimbPart: String, CaseIterable {
    case shoulderWidth = "shoulder_width"
    case upperArmLength = "upper_arm_length"
    case forearmLength = "forearm_length"
    case handSize = "hand_size"
    case thighLength = "thigh_length"
    case shinLength = "shin_length"
    case footSize = "foot_size"

    func parameter(on side: RobotLimbSide) -> String { side.rawValue + "_" + rawValue }

    var joint: String {
        switch self {
        case .shoulderWidth: return "Shoulder"
        case .upperArmLength: return "Arm"
        case .forearmLength: return "ForeArm"
        case .handSize: return "Hand"
        case .thighLength: return "UpLeg"
        case .shinLength: return "Leg"
        case .footSize: return "Foot"
        }
    }

    var group: String {
        switch self {
        case .shoulderWidth: return "shoulders"
        case .upperArmLength: return "upper_arms"
        case .forearmLength: return "forearms"
        case .handSize: return "hands"
        case .thighLength: return "thighs"
        case .shinLength: return "shins"
        case .footSize: return "feet"
        }
    }

    func apply(_ value: Float, to scale: inout SIMD3<Float>) {
        switch self {
        case .shoulderWidth, .upperArmLength, .forearmLength: scale.x = value
        case .thighLength, .shinLength: scale.y = value
        case .handSize, .footSize: scale = SIMD3(repeating: value)
        }
    }

    static let parameters: [ProcParamSpec] = RobotLimbSide.allCases.flatMap { side in
        allCases.map { part in
            let title = part.rawValue.replacingOccurrences(of: "_", with: " ").capitalized
            var spec = ProcParamSpec.float(part.parameter(on: side), title, 0, 0...2, folder: side.rawValue.capitalized + " Limb")
            spec.help = "A positive multiplier of the rest proportion. Zero uses the incoming joint scale."
            return spec
        }
    }
}
