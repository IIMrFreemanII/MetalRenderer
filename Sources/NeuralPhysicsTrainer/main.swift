import Foundation
import MLX
import NeuralPhysics

// (Line by line, also into a file or a pipe: a run's progress is watched as it goes.)
setvbuf(stdout, nil, _IOLBF, 0)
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
case "prepare":
    exit(prepare(Array(arguments.dropFirst())))
case "train":
    exit(train(Array(arguments.dropFirst())))
case "eval":
    exit(evaluate(Array(arguments.dropFirst())))
case "finetune":
    exit(finetune(Array(arguments.dropFirst())))
case "rest":
    exit(rest(Array(arguments.dropFirst())))
case "export":
    exit(export(Array(arguments.dropFirst())))
case "spec":
    exit(printSpec(Array(arguments.dropFirst())))
case "bench-stepper":
    exit(benchStepper(Array(arguments.dropFirst())))
case "bench-curve":
    exit(benchCurve(Array(arguments.dropFirst())))
case "explosions":
    exit(explosionCheck(Array(arguments.dropFirst())))
case "export-fixtures":
    exit(exportFixtures(Array(arguments.dropFirst())))
case "export-worlds":
    exit(exportWorlds(Array(arguments.dropFirst())))
case "bench-network":
    exit(benchNetwork(Array(arguments.dropFirst())))
case "bench-loader":
    exit(benchLoader(Array(arguments.dropFirst())))
case "stats":
    exit(stats(Array(arguments.dropFirst())))
default:
    print("""
    usage: NeuralPhysicsTrainer <command>
      selftest   check that MLX and its Metal library work
      generate <name> --episodes N [--first-seed S] [--far] [--root DIR]
                 record N piles (600 steps each) into ~/MetalRendererNeuralPhysics/datasets/<name>; resumes
      check <name> [--replays K] [--root DIR]
                 rebuild K episodes from their seeds, compare the bits with the files, print stats
      prepare <dataset> [--root DIR] [--split train|val|test] [--contacts narrow|probe]
                 find each episode's contacts again, write contacts/<seed>.safetensors (contacts-probe/ for probe; resumes)
      train <run> --data <dataset> --model gnn|mlp [--steps N] [--graphs N] [--lr R] [--lr-end R]
            [--noise-linear V] [--noise-angular V] [--width W] [--rounds R] [--edge-width W] [--layers L]
            [--val-every N] [--checkpoint-every N] [--seed S] [--contacts narrow|probe] [--root DIR] [--runs-root DIR] [--from RUN]
                 one-step training into ~/MetalRendererNeuralPhysics/runs/<run>; --steps is the total, --from goes on
      eval <run> [--step S] [--precision P] [--data <dataset>] [--episodes N] [--batch G] [--runs-root DIR] [--root DIR]
                 roll the test and far episodes out with the run's network; report.md and eval.json in the run
      finetune <run> --from <run> [flags]
                 rollout fine-tuning (pushforward) from a one-step run
      rest <run>|solver [--episodes N] [--split test|val|train] [--steps N] [--step S] [--precision P]
                 the rest test: settled piles woken in place, stepped 3 s; nothing should move
      explosions <run> [--nudges K] [--module] [--precision P] [--set usual|far] [--batch G] [--step S]
                 each test and far pile rolled out from row 0 K times (nudged 0.1 mm): how many explode
      export-fixtures [--to DIR]
                 what the cloud's Python reads, into ~/MetalRendererNeuralPhysics/fixtures: specs as JSON, the shapes'
                 samples, the meshes' grids and meshes, recorded contacts, graphs with the app's network's outputs
      export-worlds [--fixtures] [--dataset NAME [--split test|train|val|all] [--limit N]] [--trace STEPS] [--to DIR]
                 the engine CPU solver's exact world tables (bodies, statics, shapes, SDF nodes, volumes, params) and its
                 first STEPS steps stage by stage, one file per pile, into ~/MetalRendererNeuralPhysics/worlds
      bench-curve [--counts 256,512,...] [--steps N] [--from S] [--weights PATH] [--cpu] [--module] [--precision P]
                 the stepper's and the solver's ms per step by body count (tiled piles); writes ~/MetalRendererNeuralPhysics/bench-curve.md
      bench-network [--counts 256,1024,...] [--runs N] [--at STEP] [--weights PATH]
                 the GNN's forward alone: training's module, the stepper's GNNInference (and float16), and between solver steps
      export <run> [--step S] [--to PATH] [--runs-root DIR]
                 the run's checkpoint as the app's network, Assets/NeuralPhysics/pile.safetensors (Git LFS)
    """)
    exit(arguments.isEmpty ? 0 : 2)
}
