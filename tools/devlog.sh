#!/bin/bash
# ACShadows iPad 日志快路径。
#
# 背景（2026-11-04 实测）：
#   - devicectl copy from 拉 guest-load.log（3.15MB）只要 0.17s —— 传输不是瓶颈。
#   - 真正慢的是两处：
#     1) idevicesyslog 不带过滤 = 洪水（10s 产出 12,582 行 / 1.83MB，相关行只有 0.33%），
#        且会一直流式挂住。
#     2) guest-load.log 是累积式（14+ 轮历史、47k 行），每次全量重读重grep，
#        本轮增量其实只有 ~3.6k 行。
#   - NSLog 走 idevicesyslog 时内容被 <private> 脱敏，syslog 只适合看进程存活/jetsam，
#     真正的内容日志永远是 guest-load.log（fprintf，不脱敏）。
#
# 用法：
#   tools/devlog.sh pull [-k 关键词]     拉取 guest-load.log + alloc-audit.log，
#                                        只输出「本轮启动」（最后一个 START 之后），
#                                        -k 再按关键词过滤（如 forge/crash/patch）
#   tools/devlog.sh tail [N]             本轮日志尾部 N 行（默认 30）
#   tools/devlog.sh syslog [秒] [-k 词]  限时采集 idevicesyslog（默认 10s），
#                                        默认过滤 ACShadows/jetsam/scimitar
#   tools/devlog.sh alive                进程存活 + cpu 时间 + 本轮尾部快照
#   tools/devlog.sh full [-k 关键词]     全量输出（不分轮次，排障用）
#
# 产物固定落在 /tmp/aclog/，避免污染仓库。

set -euo pipefail

UDID="${AC_DEVICE_UDID:-YOUR_DEVICE_UDID}"
BUNDLE="dev.acshadows.ios"
OUT="/tmp/aclog"
mkdir -p "$OUT"

die() { echo "devlog: $*" >&2; exit 1; }

# 公共关键词集：我们关心的核心信号行。pull/tail/syslog 不带 -k 时用它。
DEFAULT_KEYS='TRACE_OPEN|OPEN_REDIRECT|CRASH|MARKER|START|PREFLIGHT|forge|patch| Jetsam|Exception'

pull_files() {
    xcrun devicectl device copy from --device "$UDID" \
        --domain-type appDataContainer --domain-identifier "$BUNDLE" \
        --source Documents/guest-load.log --destination "$OUT/guest-load.log" \
        >/dev/null 2>&1 || die "拉取 guest-load.log 失败（设备锁屏/断连？）"
    xcrun devicectl device copy from --device "$UDID" \
        --domain-type appDataContainer --domain-identifier "$BUNDLE" \
        --source Documents/alloc-audit.log --destination "$OUT/alloc-audit.log" \
        >/dev/null 2>&1 || true   # 分配审计可能不存在
}

# 从最后一个 ^START 切到文件尾 = 本轮启动的增量。
current_run() {
    local last
    last=$(grep -n '^START' "$1" | tail -1 | cut -d: -f1)
    if [ -n "$last" ]; then
        sed -n "${last},\$p" "$1"
    else
        cat "$1"
    fi
}

filter() {
    local keys="$1"
    if [ -n "$keys" ]; then grep -E -i "$keys" || true; else cat; fi
}

cmd="$1"; shift || true
case "$cmd" in
pull|full)
    keys=""
    while getopts "k:" o; do case "$o" in k) keys="$OPTARG";; esac; done
    t0=$(python3 -c 'import time;print(time.time())')
    pull_files
    t1=$(python3 -c 'import time;print(time.time())')
    echo "# 拉取耗时 $(python3 -c "print(f'{$t1-$t0:.2f}s')")，全量 $(wc -l < $OUT/guest-load.log) 行，alloc-audit $(wc -l < $OUT/alloc-audit.log 2>/dev/null || echo 0) 行" >&2
    if [ "$cmd" = pull ]; then
        current_run "$OUT/guest-load.log" | filter "$keys"
    else
        filter "$keys" < "$OUT/guest-load.log"
    fi
    ;;
tail)
    n="${1:-30}"; shift $(( $# > 0 ? 1 : 0 )) || true
    keys=""
    while getopts "k:" o; do case "$o" in k) keys="$OPTARG";; esac; done
    pull_files
    current_run "$OUT/guest-load.log" | filter "$keys" | tail -n "$n"
    ;;
syslog)
    secs=10; args=()
    while [ $# -gt 0 ]; do
        case "$1" in
            [0-9]*) secs="$1"; shift;;
            -k) keys="$2"; shift 2;;
            *) shift;;
        esac
    done
    keys="${keys:-ACShadows\[|jetsam|JetsamEvent|scimitar}"
    /usr/bin/timeout "$secs" /opt/homebrew/bin/idevicesyslog -u "$UDID" --no-colors 2>/dev/null \
        | grep --line-buffered -E "$keys" || true
    ;;
alive)
    echo "== 进程 =="
    xcrun devicectl device info processes --device "$UDID" 2>/dev/null \
        | grep -i 'acshadows' || echo "(未找到 ACShadows 进程)"
    pull_files
    echo "== 本轮尾部 =="
    current_run "$OUT/guest-load.log" | tail -n 12
    ;;
*)
    die "未知子命令 $cmd（pull/tail/syslog/alive/full）"
    ;;
esac
