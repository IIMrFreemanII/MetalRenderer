import Foundation
import MLX
import NeuralPhysics

let arguments = Array(CommandLine.arguments.dropFirst())

switch arguments.first {
case "selftest":
    let value = NeuralPhysics.selfTest()
    print("selftest: \(value) (expected 262144.0) on \(Device.defaultDevice())")
    exit(value == 262144 ? 0 : 1)
default:
    print("""
    usage: NeuralPhysicsTrainer <command>
      selftest   check that MLX and its Metal library work
      generate   not yet
      train      not yet
      eval       not yet
      rollout    not yet
      export     not yet
    """)
    exit(arguments.isEmpty ? 0 : 2)
}
