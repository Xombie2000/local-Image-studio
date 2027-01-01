#!/bin/zsh
set -euo pipefail
SOURCE_ROOT="${0:A:h:h}"
TEST_ROOT="$(mktemp -d /private/tmp/lis-native-backend.XXXXXX)"
trap 'rm -rf "$TEST_ROOT"' EXIT
PYTHON="${LIS_MFLUX_PYTHON:-$HOME/.local/share/uv/tools/mflux/bin/python}"
SWIFTC="${LIS_SWIFTC:-/usr/bin/swiftc}"
source "$SOURCE_ROOT/macos/archive_flags.zsh"
"$SWIFTC" "${archive_flags[@]}" -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macos13.0" \
  -module-cache-path "$TEST_ROOT/cache" -lsqlite3 \
  "$SOURCE_ROOT/macos/Localization.swift" "$SOURCE_ROOT/macos/Models.swift" \
  "$SOURCE_ROOT/macos/NativeLibrary.swift" "$SOURCE_ROOT/macos/NativePromptService.swift" \
  "$SOURCE_ROOT/tests/NativeBackendTests.swift" -o "$TEST_ROOT/NativeBackendTests"
"$TEST_ROOT/NativeBackendTests" "$TEST_ROOT"
export LIS_APP_SUPPORT="$TEST_ROOT/Support" LIS_GENERATIONS_DIR="$TEST_ROOT/Pictures" LIS_TEST_MODE=1
"$PYTHON" "$SOURCE_ROOT/tests/archive_interop.py" "$TEST_ROOT/NativeBackendTests" "$TEST_ROOT"
export LIS_APP_SUPPORT="$TEST_ROOT/legacy/Support" LIS_GENERATIONS_DIR="$TEST_ROOT/legacy/Pictures"
"$PYTHON" - "$SOURCE_ROOT" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import backend as legacy
legacy.ensure_directories()
legacy.initialize_database()
with legacy.database() as db:
    db.execute("""INSERT INTO generations (id,image_path,prompt,model_id,model_label,seed,width,height,steps,
                  generation_time,seconds_per_image,steps_per_second,created_at)
                  VALUES ('legacy','missing.png','雪','test','test',1,2,2,1,1,1,1,'now')""")
PY
"$TEST_ROOT/NativeBackendTests" "$TEST_ROOT/legacy" legacy
"$PYTHON" - <<'PY'
from pathlib import Path
import sqlite3, os
support = Path(os.environ["LIS_APP_SUPPORT"])
db = sqlite3.connect(next((support / "Backups").glob("*.sqlite3")))
assert db.execute("SELECT prompt FROM generations").fetchone()[0] == "雪"
assert "original_prompt" not in {row[1] for row in db.execute("PRAGMA table_info(generations)")}
db.close()
PY
