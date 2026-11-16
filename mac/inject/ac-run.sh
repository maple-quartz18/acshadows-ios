#!/bin/zsh
# AC 注入启动器：不动 .app、不重签游戏，只 Ad-hoc 签注入库并通过 LaunchServices 启动。
set -euo pipefail

APP="${AC_APP:-/Volumes/LexarSSD/Applications/Assassin's Creed Shadows.app}"
EXE="$APP/Contents/MacOS/scimitar"
HERE="$(cd "$(dirname "$0")" && pwd)"

if [[ $# -lt 1 ]]; then
    LIB="$HERE/libac_inject.dylib"
else
    LIB="$1"; shift
fi

# 1) SIP 必须关闭，否则 DYLD_* 会被剥离
if ! csrutil status | grep -q "disabled"; then
    echo "✗ SIP 未关闭，DYLD_INSERT_LIBRARIES 不会生效"
    exit 1
fi

# 2) 目标必须是 adhoc 且无 hardened runtime，否则需要重新签名 app
SIGINFO=$(codesign -dvv "$EXE" 2>&1 || true)
if grep -q "runtime" <<<"$SIGINFO"; then
    echo "✗ 检测到 hardened runtime，需重签 app 或注入 disable-library-validation"
    exit 1
fi

# 3) 注入库必须 Ad-hoc 签名（arm64 上 dlopen 未签名 dylib 会失败）
codesign --force --sign - --timestamp=none "$LIB"
codesign --verify --strict "$LIB"

# 4) 环境变量只对新进程生效，旧实例必须先退出
if pgrep -x scimitar >/dev/null; then
    echo "✗ 游戏正在运行，先退出再启动"
    exit 1
fi

# 5) 走 LaunchServices 启动，保留 Game Mode；--env 逐个透传，stderr 落盘
LOG="${AC_LOG:-/tmp/ac-run.log}"
ARGS=(--env "DYLD_INSERT_LIBRARIES=$LIB" --stderr "$LOG")
for kv in "$@"; do
    ARGS+=(--env "$kv")
done
# 5.1) 通用透传：shell 里的 AC_* 变量（除本脚本自己消费的）原样带给游戏进程。
# 否则 `AC_TEXSTATS=1 ./ac-run.sh` 这类写法静默失效——dylib 里 getenv 拿不到。
for name in ${(k)parameters}; do
    [[ "$name" == AC_* ]] || continue
    case "$name" in
        AC_APP|AC_LOG|AC_GAME_ARGS|AC_LOGIN_USER|AC_LOGIN_PASS|AC_WEBCLEAN|AC_OFFLINE)
            continue ;;
    esac
    ARGS+=(--env "$name=${(P)name}")
done
# 登录助手参数：open 启动不会继承当前 shell 环境，必须显式透传
for name in AC_LOGIN_USER AC_LOGIN_PASS; do
    value="${(P)name:-}"
    [[ -n "$value" ]] && ARGS+=(--env "$name=$value")
done
# AC_GAME_ARGS 透传给游戏引擎的命令行开关（如 nostartupvideo fixeddt）
if [[ -n "${AC_GAME_ARGS:-}" ]]; then
    ARGS+=(--args ${=AC_GAME_ARGS})
fi
# 清掉上次残留、已被 launchd 收养的 WebKit XPC（否则第二次启动 webview 起不来 → 登录框黑屏）
if [[ "${AC_WEBCLEAN:-0}" = "1" ]]; then
    ps -o pid=,ppid=,command= -ax | awk '/com\.apple\.WebKit\./ && $2==1 {print $1}' | xargs -r kill -9 2>/dev/null
    echo "已清理残留 WebKit XPC"
fi
echo "日志: $LOG"

# 6) AC_OFFLINE=1：dylib 内伪造"无网络"（可达性=不可达 + 拦截 connect），
#    仍然走 LaunchServices 启动，保证 arm64 注入库能正常加载
if [[ "${AC_OFFLINE:-0}" = "1" ]]; then
    ARGS+=(--env "AC_OFFLINE=1")
    echo "离线模式：dylib 伪造不可达网络"
fi

exec open -a "$APP" "${ARGS[@]}"
