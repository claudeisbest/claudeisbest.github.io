#!/usr/bin/env bash
# ny-127.sh — 简单版：只把 nyanpass 出口实例改成 --connect-host 127.0.0.1
#
# 自动找出 /opt 下所有出口实例（start.sh 里带 -o 的 rel_nodeclient），
# 给它加上 --connect-host 127.0.0.1（已有别的 connect-host 值则替换），
# 备份 start.sh 后重启出口服务。不动 env.sh，不指定 --tls-port（端口随机，
# 面板自动同步）。已是 127 的实例跳过、不重启。
#
# 用法：curl -fLs https://claudeisbest.github.io/ny-127.sh | bash
#   默认弹菜单：1 修改（--connect-host 127.0.0.1） 2 恢复默认 0 退出
# 跳过菜单：... | bash -s -- 1   或   ... | bash -s -- 2
# 预览：... | bash -s -- --dry-run
#
# 注意：入口和出口同机、且出口不被其他机器入口共用时才能用 127。

set -u
OPT_ROOT="${NY_OPT_ROOT:-/opt}"
DRY_RUN=0; MODE=""
for a in "$@"; do
  case "$a" in
    --dry-run) DRY_RUN=1 ;;
    1) MODE=set ;;
    2|restore|--restore) MODE=restore ;;
    *) echo "未知参数: $a（可用: 1 / 2 / --dry-run）" >&2; exit 1 ;;
  esac
done
if [ -z "$MODE" ]; then
  if [ -r /dev/tty ]; then
    echo "ny-127 菜单："
    echo "  1  修改（--connect-host 127.0.0.1）"
    echo "  2  恢复默认（删掉 connect-host，出口上报公网 IP）"
    echo "  0  退出"
    printf "请输入 1 或 2: "
    read -r choice < /dev/tty || choice=""
    case "$choice" in
      1) MODE=set ;;
      2) MODE=restore ;;
      0|"") echo "已退出，未做任何修改"; exit 0 ;;
      *) echo "输入无效: $choice" >&2; exit 1 ;;
    esac
  else
    MODE=set
  fi
fi
TS="$(date +%Y%m%d%H%M%S)"

[ "$(id -u)" -eq 0 ] || [ -n "${NY_OPT_ROOT:-}" ] || { echo "请用 root 运行" >&2; exit 1; }
command -v python3 >/dev/null || { echo "需要 python3" >&2; exit 1; }

mapfile -t DIRS < <(
  for d in "$OPT_ROOT"/*/; do
    f="${d}start.sh"
    [ -f "$f" ] && grep -q 'rel_nodeclient' "$f" && grep -Eq '(^|[[:space:]])-o([[:space:]]|$)' "$f" && printf '%s\n' "${d%/}"
  done
)
[ "${#DIRS[@]}" -gt 0 ] || { echo "没找到出口实例（带 -o 的 rel_nodeclient）" >&2; exit 1; }
echo "找到 ${#DIRS[@]} 个出口实例: ${DIRS[*]}"
[ "$DRY_RUN" -eq 1 ] && echo "（dry-run，只预览不修改）"

edit() {  # $1=目录 $2=1预览/0实改，输出 changed/unchanged
  python3 - "$1" "$2" "$MODE" <<'PYEOF'
import re, sys, pathlib
d = pathlib.Path(sys.argv[1]); dry = sys.argv[2] == "1"; mode = sys.argv[3]; changed = False
start = d / "start.sh"
lines = start.read_text().splitlines(keepends=True)
for i, line in enumerate(lines):
    if "rel_nodeclient" not in line or line.lstrip().startswith("#"):
        continue
    if mode == "restore":
        if "--connect-host" in line:
            lines[i] = re.sub(r"\s*--connect-host[= ]\S+", "", line)
            changed = True
    elif re.search(r"--connect-host[= ]127\.0\.0\.1(\s|$)", line):
        pass
    elif "--connect-host" in line:
        lines[i] = re.sub(r"--connect-host([= ])\S+", r"--connect-host\g<1>127.0.0.1", line)
        changed = True
    else:
        stripped = line.rstrip("\n"); suffix = ""
        m = re.search(r"(\s*&\s*)$", stripped)
        if m:
            suffix = m.group(1); stripped = stripped[:m.start()]
        lines[i] = stripped.rstrip() + " --connect-host 127.0.0.1" + suffix + "\n"
        changed = True
    break
if changed and not dry:
    start.write_text("".join(lines))
print("changed" if changed else "unchanged")
PYEOF
}

fail=0
for dir in "${DIRS[@]}"; do
  name="$(basename "$dir")"
  if [ "$(edit "$dir" 1)" = "unchanged" ]; then
    [ "$MODE" = restore ] && echo "[$name] 本来就没有 connect-host，已是默认，跳过" || echo "[$name] 已经是 --connect-host 127.0.0.1，跳过"; continue
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    [ "$MODE" = restore ] && echo "[$name] 将删掉 connect-host 恢复默认并重启服务 $name" || echo "[$name] 将加 --connect-host 127.0.0.1 并重启服务 $name"; continue
  fi
  cp -a "$dir/start.sh" "$dir/start.sh.bak-$TS"
  edit "$dir" 0 >/dev/null
  if ! bash -n "$dir/start.sh"; then
    echo "[$name] 语法检查失败，回滚" >&2
    cp -a "$dir/start.sh.bak-$TS" "$dir/start.sh"; fail=1; continue
  fi
  echo "[$name] 已改（备份 start.sh.bak-$TS），重启服务 $name"
  if [ -n "${NY_NO_RESTART:-}" ]; then
    echo "[$name] NY_NO_RESTART 已设置，跳过重启"; continue
  fi
  if systemctl restart "$name" && sleep 2 && systemctl is-active --quiet "$name"; then
    echo "[$name] 重启成功"
  else
    echo "[$name] 重启失败，回滚并再重启" >&2
    cp -a "$dir/start.sh.bak-$TS" "$dir/start.sh"
    systemctl restart "$name" || true
    fail=1
  fi
done
if [ "$fail" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
  [ "$MODE" = restore ] && echo "完成。已恢复默认，出口上报公网 IP，入口从面板同步自动重连。" || echo "完成。入口不用改，会从面板同步到 127.0.0.1 自动重连。"
fi
exit "$fail"
