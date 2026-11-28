#!/usr/bin/env bash
# MLX's Metal library: SwiftPM on the command line doesn't compile MLX's shaders, so this compiles them into the
# mlx.metallib MLX looks for next to its binary, when it is missing or older than a shader.
#
#   Tools/mlx-metallib.sh <scratch-path> <config>      e.g. .build-dev debug, or .build release
set -euo pipefail

scratch=${1:?usage: mlx-metallib.sh <scratch-path> <config>}
config=${2:?usage: mlx-metallib.sh <scratch-path> <config>}
kernels="$scratch/checkouts/mlx-swift/Source/Cmlx/mlx-generated/metal"
library="$scratch/$config/mlx.metallib"

[[ -d $kernels ]] || exit 0
mkdir -p "$scratch/$config"
if [[ ! -f $library || -n $(find "$kernels" -name '*.metal' -newer "$library" -print -quit) ]]; then
  # (The files that #include the rest: each kernel's. Headers end in .h.)
  xcrun -sdk macosx metal -std=metal3.1 -O2 -w -I "$kernels/.." -o "$library" $(find "$kernels" -name '*.metal') >&2
fi
