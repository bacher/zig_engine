#!/bin/bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
zig_bin="${ZIG_BIN:-zig}"
case "$("$zig_bin" version)" in
    0.17.*) ;;
    *) echo 'Use Zig 0.17.x (or set ZIG_BIN to its executable).' >&2; exit 1 ;;
esac

# Explicit revisions keep the temporary fixes and transitive GPU types aligned.
# Update these pins intentionally after testing; do not replace them with main.
"$zig_bin" fetch --save=zglfw https://github.com/zig-gamedev/zglfw/archive/09da5a3e4b4a7837a3b68a709786c3dd96f92005.tar.gz
"$zig_bin" fetch --save=zgpu https://github.com/bacher/zgpu/archive/61fb7c2a894dbc2a285512c1b0d40deabec4827b.tar.gz
"$zig_bin" fetch --save=zgui https://github.com/bacher/zgui/archive/4e5cfcac3bf57d848dc7432868b085d9f649c64b.tar.gz
"$zig_bin" fetch --save=zmath https://github.com/zig-gamedev/zmath/archive/43250209495cfb8a1a8d56c2977c563139c6eafe.tar.gz
"$zig_bin" fetch --save=zstbi https://github.com/zig-gamedev/zstbi/archive/6b9bea1fd13eb7c8299f23605b4c6b04fccd9aa7.tar.gz
"$zig_bin" fetch --save=translate_c 'git+https://codeberg.org/ziglang/translate-c#cfac21f3199b2b02ce3fd7db652aa456421fe4ab'
(
    cd gltf_loader
    "$zig_bin" fetch --save=zstbi https://github.com/zig-gamedev/zstbi/archive/6b9bea1fd13eb7c8299f23605b4c6b04fccd9aa7.tar.gz
)
# dawn_aarch64_macos remains pinned to the binary required by zgpu.
# gltf_loader remains a local path dependency until its repository is ported.
