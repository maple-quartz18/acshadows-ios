#!/bin/zsh
# 编译注入库（macOS 侧）。产物 libac_inject.dylib 在脚本同目录。
set -euo pipefail
cd "$(dirname "$0")"

clang -dynamiclib -fobjc-arc \
    -framework Foundation -framework AppKit -framework WebKit \
    -framework GameController -framework Metal -framework MetalFX \
    -framework QuartzCore -framework SystemConfiguration -framework Network \
    -o libac_inject.dylib src/ac_inject.m

codesign --force --sign - --timestamp=none libac_inject.dylib
echo "已生成 $(pwd)/libac_inject.dylib"
