#!/usr/bin/env bash
# usage: test/make_stations.sh <simplicial commit> <out dir> : the stations the tests run, as .pst packages, into
# <out dir>: the parity fixtures' stations (simplicial's engine/bench/stations, as its scripts/parity_run.py --stations
# names them: QA's MotorMSDLumped and MotorMSDPID, MotorMSD, Parity, Blocks) and simplicial's test station
# (engine/tests/module-station, a linear tank), each module built by simplicial's scripts/build_station_module.sh with
# its pinned toolchain and packed by scripts/package_station.py, as Simplicial packs a station; with the bench's flows,
# its digests (identity.txt), the parity runs (fixtures.txt: parity_run.py --fixtures) and parity_compare.py, as
# simplicial's six-platform proof (W5, simplicial#257) has them. Needs git, CMake, Ninja, curl and Python 3.
# Niced, two jobs (JOBS).
set -euo pipefail
[ $# -eq 2 ] || { sed -n 2,9p "$0" >&2; exit 2; }
commit=$1
mkdir -p "$2"
out=$(cd "$2" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git init -q "$work/simplicial"
git -C "$work/simplicial" fetch -q --depth 1 https://github.com/paperboatlab/simplicial "$commit"
git -C "$work/simplicial" checkout -q FETCH_HEAD
s=$work/simplicial
stations=$(python3 -I "$s/scripts/parity_run.py" --stations)
for name in $stations; do cp -r "$s/engine/bench/stations/$name" "$work/$name"; done
cp -r "$s/engine/tests/module-station" "$work/Tank"
# the test station has no manifest of its own (its tests drive the module directly): one to pack it with
cat > "$work/Tank/station.toml" <<'TOML'
[station]
format = 0
name = "tank"
version = "0.1.0"
engine = ">=0.1"
language = "cpp"
TOML
# the run core once, as the WebAssembly SDK (paperboat's build image carries it), each module against it: the same
# bytes as from the engine's sources (simplicial's scripts/test_wasm_sdk.sh)
BUILD_DIR="$work/sdk-build" "$s/scripts/build_wasm_sdk.sh" "$work/sdk"
for name in $stations Tank; do
  PAPERBOAT_SDK=$work/sdk "$s/scripts/build_station_module.sh" "$work/$name" >/dev/null
  python3 -I "$s/scripts/package_station.py" pack "$work/$name" --out "$out/$name.pst" >/dev/null
done
cp "$s"/engine/bench/flows/*.psf "$s/engine/bench/identity.txt" "$s/scripts/parity_compare.py" "$out/"
python3 -I "$s/scripts/parity_run.py" --fixtures > "$out/fixtures.txt"
echo "$commit" > "$out/SIMPLICIAL_COMMIT"
ls -l "$out"
