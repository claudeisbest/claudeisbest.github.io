#!/usr/bin/env bash
# ny-loopback.sh — 把 nyanpass 出口实例改成走本机回环
#
# 适用场景：入口和出口在同一台机器上（同机双开），且这个出口不被
# 其他机器上的入口共用。脚本会自动找出所有出口实例（start.sh 里
# 带 -o 参数的 rel_nodeclient），给它们加上：
#   --connect-host 127.0.0.1        入口改拨回环，不再绕公网 IP
#   BIND_INBOUND="127.0.0.1"        出口入站端口只绑回环，不对公网开放
# 不指定 --tls-port，端口保持随机，面板会自动同步给入口。
#
# 用法：
#   curl -fLs https://claudeisbest.github.io/ny-loopback.sh | bash
#   预览不修改：curl -fLs https://claudeisbest.github.io/ny-loopback.sh | bash -s -- --dry-run
#
# 特性：幂等（已改好的实例跳过、不重启）；改前自动备份
# start.sh / env.sh（.bak-时间戳）；重启失败自动回滚并再重启。
# 注意：重启出口的瞬间隧道会断一下，已有连接需要重连，挑低峰期跑。

set -u

OPT_ROOT="${NY_OPT_ROOT:-/opt}"
DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1
TS="$(date +%Y%m%d%H%M%S)"

log()  { printf '%s\n' "$*"; }
warn() { printf '警告: %s\n' "$*" >&2; }

if [ "$(id -u)" -ne 0 ] && [ -z "${NY_OPT_ROOT:-}" ]; then
  warn "请用 root 运行"
  exit 1
fi
command -v python3 >/dev/null 2>&1 || { warn "需要 python3"; exit 1; }

# 找出出口实例目录：start.sh 里有 rel_nodeclient 且带 -o 参数
mapfile -t EXIT_DIRS < <(
  for d in "$OPT_ROOT"/*/; do
    f="${d}start.sh"
    [ -f "$f" ] || continue
    grep -q 'rel_nodeclient' "$f" || continue
    grep -Eq '(^|[[:space:]])-o([[:space:]]|$)' "$f" || continue
    printf '%s\n' "${d%/}"
  done
)

if [ "${#EXIT_DIRS[@]}" -eq 0 ]; then
  warn "在 $OPT_ROOT 下没找到出口实例（带 -o 的 rel_nodeclient）"
  warn "如果入口出口不在同一台机器，不要用这个脚本，改用 VPC 私网 IP"
  exit 1
fi

log "找到 ${#EXIT_DIRS[@]} 个出口实例: ${EXIT_DIRS[*]}"
log "前提确认：入口和出口同机，且出口不被其他机器的入口共用。"
[ "$DRY_RUN" -eq 1 ] && log "（dry-run 模式，只预览不修改）"

# 用 python 精确编辑 start.sh 和 env.sh，输出 changed / unchanged
edit_files() {
  python3 - "$1" "$2" <<'PYEOF'
import re, sys, pathlib

d = pathlib.Path(sys.argv[1])
dry = sys.argv[2] == "1"
changed = False

# ---- start.sh: 确保 --connect-host 127.0.0.1 ----
start = d / "start.sh"
text = start.read_text()
lines = text.splitlines(keepends=True)
for i, line in enumerate(lines):
    if "rel_nodeclient" not in line or line.lstrip().startswith("#"):
        continue
    if re.search(r"--connect-host[= ]127\.0\.0\.1(\s|$)", line):
        pass  # 已是回环
    elif "--connect-host" in line:
        lines[i] = re.sub(r"--connect-host([= ])\S+", r"--connect-host\g<1>127.0.0.1", line)
        changed = True
    else:
        stripped = line.rstrip("\n")
        suffix = ""
        m = re.search(r"(\s*&\s*)$", stripped)
        if m:
            suffix = m.group(1)
            stripped = stripped[: m.start()]
        lines[i] = stripped.rstrip() + " --connect-host 127.0.0.1" + suffix + "\n"
        changed = True
    break
new_start = "".join(lines)

# ---- env.sh: 确保 BIND_INBOUND="127.0.0.1" ----
env = d / "env.sh"
env_text = env.read_text() if env.exists() else ""
if re.search(r'^\s*export\s+BIND_INBOUND="?127\.0\.0\.1"?\s*$', env_text, re.M):
    new_env = env_text
elif re.search(r"^\s*(export\s+)?BIND_INBOUND=", env_text, re.M):
    new_env = re.sub(r"^\s*(export\s+)?BIND_INBOUND=.*$",
                     'export BIND_INBOUND="127.0.0.1"', env_text, flags=re.M)
    changed = True
else:
    new_env = env_text
    if new_env and not new_env.endswith("\n"):
        new_env += "\n"
    new_env += 'export BIND_INBOUND="127.0.0.1"\n'
    changed = True

if changed and not dry:
    start.write_text(new_start)
    env.write_text(new_env)
print("changed" if changed else "unchanged")
PYEOF
}

find_service() {
  # $1 = 实例目录；输出 systemd 服务名，找不到输出空
  local name
  name="$(basename "$1")"
  if systemctl cat "${name}.service" >/dev/null 2>&1; then
    printf '%s' "$name"; return
  fi
  local unit
  unit="$(grep -rl "$1/start.sh" /etc/systemd/system/*.service 2>/dev/null | head -1)"
  [ -n "$unit" ] && basename "$unit" .service
}

fail=0
for dir in "${EXIT_DIRS[@]}"; do
  name="$(basename "$dir")"
  svc="$(find_service "$dir")"

  # 先用 dry 模式探一遍是否需要改，避免无谓备份和重启
  result="$(edit_files "$dir" 1)"
  if [ "$result" = "unchanged" ]; then
    log "[$name] 已经是回环配置，跳过（不重启）"
    continue
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    log "[$name] 将修改 start.sh（加 --connect-host 127.0.0.1）和 env.sh（BIND_INBOUND 回环），然后重启服务 ${svc:-?}"
    continue
  fi
  if [ -z "$svc" ] && [ -z "${NY_NO_RESTART:-}" ]; then
    warn "[$name] 找不到对应的 systemd 服务，未做修改，请手动处理"
    fail=1
    continue
  fi

  # 备份改前版本，env.sh 原本不存在时记个标记方便回滚
  cp -a "$dir/start.sh" "$dir/start.sh.bak-$TS"
  if [ -f "$dir/env.sh" ]; then
    cp -a "$dir/env.sh" "$dir/env.sh.bak-$TS"
    env_existed=1
  else
    env_existed=0
  fi
  rollback() {
    cp -a "$dir/start.sh.bak-$TS" "$dir/start.sh"
    if [ "$env_existed" -eq 1 ]; then
      cp -a "$dir/env.sh.bak-$TS" "$dir/env.sh"
    else
      rm -f "$dir/env.sh"
    fi
  }

  edit_files "$dir" 0 >/dev/null
  if ! bash -n "$dir/start.sh" || ! bash -n "$dir/env.sh"; then
    warn "[$name] 脚本语法检查失败，自动回滚"
    rollback
    fail=1
    continue
  fi
  log "[$name] 配置已改（备份后缀 .bak-$TS），重启服务 ${svc:-跳过}"
  if [ -n "${NY_NO_RESTART:-}" ]; then
    log "[$name] NY_NO_RESTART 已设置，跳过重启"
    continue
  fi
  if systemctl restart "$svc" && sleep 2 && systemctl is-active --quiet "$svc"; then
    log "[$name] 服务 $svc 重启成功"
    # 验证监听只在回环上（随机端口，不指定 tls-port）
    pid="$(systemctl show -p MainPID --value "$svc")"
    if [ -n "$pid" ] && [ "$pid" != "0" ] && command -v ss >/dev/null 2>&1; then
      log "[$name] 当前监听:"
      ss -lntup 2>/dev/null | grep "pid=$pid," | sed 's/^/    /' || true
    fi
  else
    warn "[$name] 服务 $svc 重启失败，自动回滚并再重启"
    rollback
    systemctl restart "$svc" || true
    warn "[$name] 已回滚到改前配置，查看日志: journalctl -u $svc -n 50 --no-pager"
    fail=1
  fi
done

if [ "$fail" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
  log "完成。入口不用改，会从面板同步到 127.0.0.1 的新地址自动重连。"
  log "去面板确认出口在线、规则诊断通即可。回滚：恢复 start.sh.bak-* 并删掉 env.sh 里的 BIND_INBOUND 行，再重启出口。"
fi
exit "$fail"
