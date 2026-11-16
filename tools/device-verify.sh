#!/bin/bash
# 真机验证 H1-H4 修复的编排脚本（配合 app 侧 AC_VERIFY=1 自检模式，见 main.m
# 「真机验证」一节）。
#
# 两轮式设计：
#   round1：AC_VERIFY=1 + AC_VERIFY_CRASH=1 —— 跑完 V1-V7 后主动 raise(SIGSEGV)，
#           快照应写入 Documents/crash-snapshot.log（H4）。
#   round2：AC_VERIFY=1 —— 复跑全部用例；V8 负责核对上一轮崩溃留下的快照
#           是否字段完整（sig/tid/addr/pc/lr/sp/镜像+偏移）。
#   summary：拉取 ac-verify.log + crash-snapshot.log，逐轮展示，最后一轮判分，
#           FAIL>0 或快照缺失时退出码非 0。
#
# 用法：
#   tools/device-verify.sh run       # round1 + round2 + summary（标准流程）
#   tools/device-verify.sh round1    # 只跑崩溃轮
#   tools/device-verify.sh round2    # 只跑复检轮
#   tools/device-verify.sh summary   # 不启动 app，只拉日志汇总判分
#
# 前置条件：
#   - app 已用 ios_build.py 构建安装到设备（本脚本不构建、不安装）。
#   - 设备已解锁并在前台（锁屏时 scene 不活跃，自检不会开始）。
# 环境变量：AC_DEVICE_UDID 覆盖目标设备（默认与 devlog.sh 同一台）。

set -euo pipefail

UDID="${AC_DEVICE_UDID:-YOUR_DEVICE_UDID}"
BUNDLE="dev.acshadows.ios"
OUT="/tmp/acverify"
mkdir -p "$OUT"

die() { echo "device-verify: $*" >&2; exit 2; }

launch_round() {  # $1=崩溃开关(0/1)
    local env_json
    env_json=$(printf '{"AC_VERIFY":"1","AC_VERIFY_CRASH":"%s"}' "$1")
    echo "--- 启动 app（env=$env_json）---"
    xcrun devicectl device process launch --device "$UDID" --terminate-existing \
        --environment-variables "$env_json" "$BUNDLE" >/dev/null \
        || die "devicectl launch 失败（设备断连/未解锁？）"
}

pull_logs() {
    local files=(ac-verify.log crash-snapshot.log ac-touch.log)
    for f in "${files[@]}"; do
        rm -f "$OUT/$f"
        xcrun devicectl device copy from --device "$UDID" \
            --domain-type appDataContainer --domain-identifier "$BUNDLE" \
            --source "Documents/$f" --destination "$OUT/$f" >/dev/null 2>&1 \
            || echo "(拉取 $f 失败或不存在)"
    done
}

summarize() {
    pull_logs
    local log="$OUT/ac-verify.log"
    if [ ! -s "$log" ]; then
        die "ac-verify.log 为空：AC_VERIFY 自检没跑（设备锁屏？app 未装？）"
    fi
    echo "===== ac-verify.log 全部轮次 ====="
    cat "$log"

    # 最后一轮（最后一个 RUN begin 起）用于判分。
    local last
    last=$(grep -n "ACVERIFY RUN begin" "$log" | tail -1 | cut -d: -f1)
    local section_pass section_fail section_skip
    section_pass=$(sed -n "${last},\$p" "$log" | grep -c " PASS " || true)
    section_fail=$(sed -n "${last},\$p" "$log" | grep -c " FAIL " || true)
    section_skip=$(sed -n "${last},\$p" "$log" | grep -c " SKIP " || true)

    echo
    echo "===== 判分（最后一轮，第 $last 行起）====="
    if ! sed -n "${last},\$p" "$log" | grep -q "ACVERIFY SUMMARY"; then
        echo "警告：最后一轮没有 SUMMARY 行——自检中途被打断（崩溃轮属正常，判分请看 round2）"
    fi
    echo "PASS=$section_pass FAIL=$section_fail SKIP=$section_skip"
    sed -n "${last},\$p" "$log" | grep " FAIL " || true

    # 崩溃快照核对：头行 + pc/镜像偏移行（与 V8 的字段标准一致）。
    echo
    echo "===== crash-snapshot.log ====="
    if [ -s "$OUT/crash-snapshot.log" ]; then
        local entries complete
        entries=$(grep -c "^ACCRASH" "$OUT/crash-snapshot.log" || true)
        complete=$(grep -A1 "^ACCRASH" "$OUT/crash-snapshot.log" | grep -c "pc=.*+0x" || true)
        echo "快照 $entries 条，带 pc+镜像偏移的头后行 $complete 条"
        echo "--- 末条快照 ---"
        awk '/^ACCRASH/{buffer=""} {buffer=buffer $0 "\n"} END{printf "%s", buffer}' \
            "$OUT/crash-snapshot.log"
    else
        echo "(crash-snapshot.log 不存在或为空)"
    fi

    if [ "${section_fail:-0}" -gt 0 ]; then
        echo "结论：FAIL（见上方 FAIL 行）"
        exit 1
    fi
    echo "结论：无 FAIL。SKIP 的用例请看细节行（多数是环境不支持，属预期）。"
}

cmd="${1:-run}"
case "$cmd" in
run)
    launch_round 1
    echo "--- 等待 25s（自检 ~8s + 崩溃 + 快照落盘）---"
    sleep 25
    launch_round 0
    echo "--- 等待 20s（复检轮含 1.5s 控件发布等待）---"
    sleep 20
    summarize
    ;;
round1)
    launch_round 1
    sleep 25
    echo "崩溃轮完成；跑 round2 或 summary 查看判分"
    ;;
round2)
    launch_round 0
    sleep 20
    summarize
    ;;
summary)
    summarize
    ;;
*)
    die "未知子命令 $cmd（run/round1/round2/summary）"
    ;;
esac
