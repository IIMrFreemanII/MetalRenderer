#!/bin/zsh
# Moves N0's fixtures, datasets and runs between ~/MetalRendererNeuralPhysics and the Volume `neural-physics`.
#   sync.sh fixtures          upload fixtures/ to /fixtures
#   sync.sh data <dataset>    upload episodes/, contacts/, constants/ and index.json to /data/<dataset>
#   sync.sh get <run>         download /runs/<run> to runs/<run>-cloud (the same as modal_app.py::fetch)
set -euo pipefail

VOLUME=neural-physics
ROOT=~/MetalRendererNeuralPhysics

usage() { print -u2 "usage: sync.sh fixtures | data <dataset> | get <run>"; exit 2 }

put() {  # put <local path> <remote path>: prints the size, then uploads
  [[ -e $1 ]] || { print -u2 "missing: $1"; exit 1 }
  print "upload $1 ($(du -sh $1 | cut -f1)) -> $VOLUME:$2"
  modal volume put --force $VOLUME $1 $2
}

(( $# >= 1 )) || usage
case $1 in
  fixtures)
    put $ROOT/fixtures /fixtures ;;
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
