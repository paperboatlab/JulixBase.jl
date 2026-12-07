#!/usr/bin/env bash
# usage: test/make_stations.sh <simplicial commit> <out dir> : the stations the tests run, as .pst packages, into
# <out dir>: QA's MotorMSDLumped and MotorMSDPID (simplicial's engine/bench/stations) and simplicial's test station
# (engine/tests/module-station, a linear tank), each module built by simplicial's scripts/build_station_module.sh with
# its pinned toolchain and packed by scripts/package_station.py, as Simplicial packs a station; with the bench's flows
# (pid-position.psf, modelica-pid.psf) and its digests (identity.txt). Needs git, CMake, Ninja, curl and Python 3.
# Niced, two jobs (JOBS).
set -euo pipefail
[ $# -eq 2 ] || { sed -n 2,6p "$0" >&2; exit 2; }
commit=$1
mkdir -p "$2"
out=$(cd "$2" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git init -q "$work/simplicial"
git -C "$work/simplicial" fetch -q --depth 1 https://github.com/paperboatlab/simplicial "$commit"
git -C "$work/simplicial" checkout -q FETCH_HEAD
s=$work/simplicial
for name in MotorMSDLumped MotorMSDPID; do cp -r "$s/engine/bench/stations/$name" "$work/$name"; done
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
for name in MotorMSDLumped MotorMSDPID Tank; do
  "$s/scripts/build_station_module.sh" "$work/$name" >/dev/null
  python3 -I "$s/scripts/package_station.py" pack "$work/$name" --out "$out/$name.pst" >/dev/null
done
cp "$s/engine/bench/flows/pid-position.psf" "$s/engine/bench/flows/modelica-pid.psf" "$s/engine/bench/identity.txt" "$out/"
echo "$commit" > "$out/SIMPLICIAL_COMMIT"
ls -l "$out"
