#!/usr/bin/env bash
# 一键跑全部测试。用法：
#   scripts/test.sh          单测 + 全部集成
#   scripts/test.sh unit     只跑单测
#   scripts/test.sh python   只跑名字里带 python 的集成
set -uo pipefail
cd "$(dirname "$0")/.."
mode="${1:-all}"
fail=0

run() {
	echo "== $*"
	"$@" || fail=1
}

if [ "$mode" = "all" ] || [ "$mode" = "unit" ]; then
	run luajit tests/run.lua
fi

if [ "$mode" != "unit" ]; then
	for f in tests/integration_*.lua; do
		[ -e "$f" ] || continue
		case "$mode" in
		all) ;;
		*) case "$f" in *"$mode"*) ;; *) continue ;; esac ;;
		esac
		rtp=".,examples/adapters"
		echo "== nvim -l $f"
		nvim --headless -u NONE --cmd "set rtp+=$rtp" --cmd "let g:dap_core_no_persist=1" -l "$f" || fail=1
	done
fi

if [ "$fail" -ne 0 ]; then
	echo "FAILED"
	exit 1
fi
echo "OK"
