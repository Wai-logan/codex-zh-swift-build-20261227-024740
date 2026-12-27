#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

clear
echo "Codex-ZH macOS 3.1.1"
echo "正在编译 Apple Silicon 与 Intel 两个版本…"
echo

if bash "$ROOT/swift-src/build.sh"; then
  echo
  echo "编译完成，正在打开 DMG 所在文件夹。"
  open "$ROOT/dist/swift"
else
  echo
  echo "编译失败。请截图此窗口发给维护者。"
  read -r -p "按回车键关闭…" _
  exit 1
fi
