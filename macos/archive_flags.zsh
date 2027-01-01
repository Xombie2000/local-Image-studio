# Build dependencies: brew install libarchive libpng webp
# Link macOS libarchive and static codecs so installed builds require no Homebrew runtime.
prefix="${LIS_BREW_PREFIX:-/opt/homebrew}/opt"
archive_dir="${${(%):-%x}:A:h}"
archive_flags=(
  -import-objc-header "$archive_dir/ArchiveCodecs.h"
  -Xcc "-I$prefix/libarchive/include" -Xcc "-I$prefix/libpng/include" -Xcc "-I$prefix/webp/include"
  -larchive -lz "$prefix/libpng/lib/libpng.a" "$prefix/webp/lib/libwebp.a" "$prefix/webp/lib/libsharpyuv.a"
  "$archive_dir/ProjectArchive.swift"
)
