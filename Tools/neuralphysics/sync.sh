#!/bin/zsh
# Moves N0's fixtures, datasets and runs between ~/MetalRendererNeuralPhysics and the Volume `neural-physics`.
#   sync.sh fixtures          upload fixtures/ to /fixtures
#   sync.sh data <dataset>    upload episodes/, contacts/, constants/ and index.json to /data/<dataset>
#   sync.sh worlds            upload worlds/ (NeuralPhysicsTrainer export-worlds) to /worlds
#   sync.sh get <run>         download /runs/<run> to runs/<run>-cloud (the same as modal_app.py::fetch)
set -euo pipefail

VOLUME=neural-physics
ROOT=~/MetalRendererNeuralPhysics
HERE=${0:A:h}   # (taken here: inside a function $0 is the function's name)

usage() { print -u2 "usage: sync.sh fixtures | worlds | data <dataset> | get <run>"; exit 2 }

MODAL_PYTHON=${MODAL_PYTHON:-~/.local/share/uv/tools/modal/bin/python}   # (the modal CLI's own Python, which has the SDK)

put() {  # put <local path> <remote path>: in chunks, each committed; files already there at the same size are skipped
  [[ -e $1 ]] || { print -u2 "missing: $1"; exit 1 }
  $MODAL_PYTHON $HERE/upload.py --volume $VOLUME $1 $2
}

(( $# >= 1 )) || usage
case $1 in
  fixtures)
    put $ROOT/fixtures /fixtures ;;
  worlds)
    put $ROOT/worlds /worlds ;;
  data)
    (( $# == 2 )) || usage
    d=$ROOT/datasets/$2
    [[ -d $d ]] || { print -u2 "no dataset: $d"; exit 1 }
    for part in episodes contacts constants index.json; do   # never contacts-probe/ (19 GB, unused)
      put $d/$part /data/$2/$part
    done ;;
  get)
    (( $# == 2 )) || usage
    mkdir -p $ROOT/runs
    modal volume get --force $VOLUME /runs/$2 $ROOT/runs/$2-cloud ;;
  *) usage ;;
esac
