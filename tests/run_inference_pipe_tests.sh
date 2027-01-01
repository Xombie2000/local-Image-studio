#!/bin/zsh
set -euo pipefail
SOURCE_ROOT="${0:A:h:h}"
TEST_ROOT="$(mktemp -d /private/tmp/lis-pipe.XXXXXX)"
trap 'rm -rf "$TEST_ROOT"' EXIT
export LIS_APP_SUPPORT="$TEST_ROOT/Support" LIS_GENERATIONS_DIR="$TEST_ROOT/Pictures" LIS_TEST_MODE=1
export HF_HUB_CACHE="$TEST_ROOT/hf-cache" PYTHONDONTWRITEBYTECODE=1
model="$HF_HUB_CACHE/models--black-forest-labs--FLUX.2-klein-4B"
mkdir -p "$model/refs"
echo revision >"$model/refs/main"
for component in transformer text_encoder vae; do
  mkdir -p "$model/snapshots/revision/$component"
  touch "$model/snapshots/revision/$component/config.json"
done
resources="$TEST_ROOT"
cp "$SOURCE_ROOT/tests/fixture_worker.py" "$TEST_ROOT/mflux_worker.py"
upscale="$HF_HUB_CACHE/models--numz--SeedVR2_comfyUI"
mkdir -p "$upscale/refs" "$upscale/snapshots/revision"
echo revision >"$upscale/refs/main"
touch "$upscale/snapshots/revision/"{seedvr2_ema_7b_fp16,ema_vae_fp16}.safetensors
if [[ "${LIS_PIPE_LIVE_KREA:-0}" == 1 ]]; then
  resources="$SOURCE_ROOT"
  unset HF_HUB_CACHE LIS_TEST_MODE
fi
"${LIS_SWIFTC:-/usr/bin/swiftc}" -swift-version 5 "$SOURCE_ROOT/macos/VideoSupervisor.swift" -o "$TEST_ROOT/VideoSupervisor"
source "$SOURCE_ROOT/macos/archive_flags.zsh"
"${LIS_SWIFTC:-/usr/bin/swiftc}" "${archive_flags[@]}" -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macos13.0" \
  -module-cache-path "$TEST_ROOT/cache" -lsqlite3 -framework AppKit \
  "$SOURCE_ROOT/macos/Localization.swift" "$SOURCE_ROOT/macos/Models.swift" \
  "$SOURCE_ROOT/macos/NativePromptService.swift" "$SOURCE_ROOT/macos/NativeLibrary.swift" "$SOURCE_ROOT/macos/BackendController.swift" "$SOURCE_ROOT/macos/VideoJobs.swift" \
  "$SOURCE_ROOT/tests/InferencePipeTests.swift" -o "$TEST_ROOT/PipeTests"
ffmpeg="${LIS_LTX_ROOT:-$HOME/LTX25-MLX}/.venv/bin/ffmpeg"
if [[ -x "$ffmpeg" && "$resources" == "$TEST_ROOT" ]]; then
  "$ffmpeg" -nostdin -v error -f lavfi -i "color=c=blue:size=320x256:rate=24" -t 1 "$TEST_ROOT/sample.mp4"
fi
"$TEST_ROOT/PipeTests" "$resources"
