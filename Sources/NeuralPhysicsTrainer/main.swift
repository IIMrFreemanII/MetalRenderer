import Foundation
import MLX
import NeuralPhysics

let arguments = Array(CommandLine.arguments.dropFirst())

switch arguments.first {
case "selftest":
    let value = NeuralPhysics.selfTest()
    print("selftest: \(value) (expected 262144.0) on \(Device.defaultDevice())")
    exit(value == 262144 ? 0 : 1)
case "generate":
    exit(generate(Array(arguments.dropFirst())))
case "check":
    exit(check(Array(arguments.dropFirst())))
default:
    print("""
    usage: NeuralPhysicsTrainer <command>
      selftest   check that MLX and its Metal library work
      generate <name> --episodes N [--first-seed S] [--far] [--root DIR]
                 record N piles (600 steps each) into ~/MetalRendererNeuralPhysics/datasets/<name>; resumes
      check <name> [--replays K] [--root DIR]
                 rebuild K episodes from their seeds, compare the bits with the files, print stats
      train      not yet
      eval       not yet
      rollout    not yet
      export     not yet
    """)
    exit(arguments.isEmpty ? 0 : 2)
}
