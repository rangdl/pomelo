#!/usr/bin/env bash
# Pomelo 版本号 bump：同步改写 pubspec.yaml 的 `version: x.y.z+build`。
#
# 用法:
#   tool/bump.sh <patch|minor|major>        # 升版本号，构建号 +1
#   tool/bump.sh build                      # 只升构建号，版本号不变
#   tool/bump.sh 0.2.0                      # 直接指定版本号，构建号 +1
#
# 输出: 新的 "x.y.z+build" 到 stdout（便于脚本捕获），日志走 stderr。
set -euo pipefail

cd "$(dirname "$0")/.."
PUBSPEC=pubspec.yaml

[ -f "$PUBSPEC" ] || { echo "找不到 $PUBSPEC" >&2; exit 1; }

current=$(grep -E '^version:[[:space:]]' "$PUBSPEC" | head -1 | sed -E 's/^version:[[:space:]]*//' | tr -d '\r')
# 拆成 0.1.20 与 21；没有构建号时按 0 处理。
base=${current%%+*}
build=${current#*+}
[ "$build" = "$current" ] && build=0
[ -z "$base" ] && { echo "无法解析当前版本号: $current" >&2; exit 1; }

IFS=. read -r major minor patch <<<"$base"
major=${major:-0}; minor=${minor:-0}; patch=${patch:-0}
for part in "$major" "$minor" "$patch" "$build"; do
  case "$part" in ''|*[!0-9]*) echo "版本号含非数字段: $current" >&2; exit 1 ;; esac
done

arg=${1:-}
case "$arg" in
  major) major=$((major + 1)); minor=0; patch=0 ;;
  minor) minor=$((minor + 1)); patch=0 ;;
  patch) patch=$((patch + 1)) ;;
  build) : ;;                       # 版本号不动，只升构建号
  '')   echo "用法: tool/bump.sh <patch|minor|major|build|x.y.z>" >&2; exit 2 ;;
  *)
    # 直接指定 x.y.z
    if [[ "$arg" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      IFS=. read -r major minor patch <<<"$arg"
    else
      echo "无法识别的参数: $arg" >&2; exit 2
    fi
    ;;
esac

build=$((build + 1))
next="${major}.${minor}.${patch}+${build}"

# 用行内替换保留文件其余内容与换行风格。
python3 - "$PUBSPEC" "$current" "$next" <<'PY'
import re, sys
path, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path, 'rb') as f:
    raw = f.read()
text = raw.decode('utf-8')
pattern = re.compile(r'^(version:[ \t]*)' + re.escape(old), re.M)
updated, count = pattern.subn(lambda m: m.group(1) + new, text, count=1)
if count != 1:
    sys.exit(f'未能在 {path} 中定位 version: {old}')
with open(path, 'wb') as f:
    f.write(updated.encode('utf-8'))
PY

echo "$current -> $next" >&2
echo "$next"
