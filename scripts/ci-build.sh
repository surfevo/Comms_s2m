#!/bin/bash
# The CI build, runnable locally too: the public Source2Mod SDK (its include
# set and its spcomp, fetched from the latest Source2Mod release), AMBuild,
# the plugin in build/package/cs2/addons/source2mod/plugins/.
#
# A .smx is bytecode, the same on Linux and Windows: one build serves both.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SDK_DIR="${SDK_DIR:-/tmp/s2m-sdk}"

if [ -z "${SOURCE2MOD_SDK:-}" ]; then
  echo "=== Cloning the Source2Mod SDK ==="
  rm -rf "$SDK_DIR"
  # The scripting side needs neither s2sdk nor the manifests; SdkPlugin.ambuild
  # only checks for the KHook headers when it is evaluated, so that one
  # submodule is all that comes along.
  git clone --depth 1 https://github.com/Source2Mod/source2mod-sdk.git "$SDK_DIR"
  git -C "$SDK_DIR" submodule update --init --depth 1 vendor/khook
  export SOURCE2MOD_SDK="$SDK_DIR"
fi
echo "=== SOURCE2MOD_SDK=$SOURCE2MOD_SDK ==="

if [ ! -d "$ROOT/../CustomhudManager_s2m" ]; then
  echo "=== Cloning CustomhudManager_s2m for customhudmanager.inc ==="
  git clone --depth 1 https://github.com/surfevo/CustomhudManager_s2m.git "$ROOT/../CustomhudManager_s2m"
fi
cd "$ROOT"
export GITHUB_SHA_SHORT="$(git rev-parse --short HEAD)"
rm -rf build
mkdir build
cd build
python3 ../configure.py
ambuild

ls -la package/cs2/addons/source2mod/plugins/
