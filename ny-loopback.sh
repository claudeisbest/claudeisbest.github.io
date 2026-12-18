#!/usr/bin/env bash
# ny-loopback.sh v5 — nyanpass 出口实例回环切换（带菜单）
#
# 适用场景：入口和出口在同一台机器上（同机双开），且这个出口不被
# 其他机器上的入口共用。脚本会自动找出所有出口实例（start.sh 里
# 带 -o 参数的 rel_nodeclient）。
#
# 菜单：
#   1 修改  给出口加上 --connect-host 127.0.0.1 和
#           BIND_INBOUND="127.0.0.1,::1"（双栈回环，IPv6 入口可用），
#           出口入站端口只绑回环。不指定 --tls-port，端口保持随机，
#           面板会自动同步给入口。
#   3 修改（共享出口）  --connect-host 改成本机公网 IPv6：本机入口拨
#           自己的公网 IPv6 走 lo 本地投递（不出网卡，等效回环），
#           其他机器的入口走 IPv6 公网连进来。出口被其他机器共用时用这个，
#           前提是其他入口都有 IPv6。同时摘掉回环 BIND_INBOUND。
#   2 恢复  还原到修改前的配置（优先用最早一次 .bak-* 备份（修改前的原始配置）；
#           没有备份时手动摘掉回环参数），恢复走公网的默认方式。
#   0 退出
#
# 用法：
#   curl -fLs https://claudeisbest.github.io/ny-loopback.sh | bash
#   直接修改：curl -fLs https://claudeisbest.github.io/ny-loopback.sh | bash -s -- 1
#   直接恢复：curl -fLs https://claudeisbest.github.io/ny-loopback.sh | bash -s -- 2
#   共享出口：curl -fLs https://claudeisbest.github.io/ny-loopback.sh | bash -s -- 3
#   预览修改：curl -fLs https://claudeisbest.github.io/ny-loopback.sh | bash -s -- --dry-run
#
# 特性：幂等（已是目标状态的实例跳过、不重启）；修改和恢复前都自动
# 备份；重启失败自动回滚。注意：重启出口的瞬间隧道会断一下，已有
# 连接需要重连，挑低峰期跑。

set -u

OPT_ROOT="${NY_OPT_ROOT:-/opt}"
TS="$(date +%Y%m%d%H%M%S)"
ACTION=""
DRY_RUN=0

case "${1:-}" in
  1|--apply|apply)     ACTION="apply" ;;
  2|--restore|restore) ACTION="restore" ;;
  3|--ipv6|ipv6)       ACTION="ipv6" ;;
  --dry-run)           ACTION="apply"; DRY_RUN=1 ;;
  "")                  ACTION="" ;;
  *) echo "用法: $0 [1=修改|2=恢复|3=共享出口IPv6|--dry-run]" >&2; exit 2 ;;
esac

log()  { printf '%s\n' "$*"; }
warn() { printf '警告: %s\n' "$*" >&2; }

if [ "$(id -u)" -ne 0 ] && [ -z "${NY_OPT_ROOT:-}" ]; then
  warn "请用 root 运行"
  exit 1
fi
command -v python3 >/dev/null 2>&1 || { warn "需要 python3"; exit 1; }

# ---- 菜单（curl | bash 时 stdin 是管道，菜单从终端读）----
if [ -z "$ACTION" ]; then
  if [ ! -r /dev/tty ]; then
    warn "没有可用终端，无法显示菜单；请直接指定动作: bash -s -- 1（修改）、2（恢复）或 3（共享出口IPv6）"
    exit 1
  fi
  printf '\nnyanpass 出口回环切换\n'
  printf '  1  修改（走 127.0.0.1 回环）\n'
  printf '  2  恢复（还原修改前配置，走公网）\n'
  printf '  3  修改-共享出口（connect-host 公网IPv6，本机走lo，其他机器走IPv6）\n'
  printf '  0  退出\n'
  printf '请选择 [1/2/3/0]: '
  read -r choice </dev/tty || choice=""
  case "$choice" in
    1) ACTION="apply" ;;
    2) ACTION="restore" ;;
    3) ACTION="ipv6" ;;
    0|"") log "已退出，未做任何修改。"; exit 0 ;;
    *) warn "无效选择: $choice"; exit 2 ;;
  esac
fi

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
if [ "$ACTION" = "ipv6" ]; then
  log "共享出口模式：connect-host 用本机公网 IPv6，其他入口需有 IPv6。"
else
  log "前提确认：入口和出口同机，且出口不被其他机器的入口共用。"
fi
[ "$DRY_RUN" -eq 1 ] && log "（dry-run 模式，只预览不修改）"

# 修改：确保 --connect-host 127.0.0.1 + BIND_INBOUND 回环。输出 changed/unchanged
edit_apply() {
  python3 - "$1" "$2" <<'PYEOF'
import re, sys, pathlib
d = pathlib.Path(sys.argv[1]); dry = sys.argv[2] == "1"; changed = False
start = d / "start.sh"
lines = start.read_text().splitlines(keepends=True)
for i, line in enumerate(lines):
    if "rel_nodeclient" not in line or line.lstrip().startswith("#"):
        continue
    if re.search(r"--connect-host[= ]127\.0\.0\.1(\s|$)", line):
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
new_start = "".join(lines)
env = d / "env.sh"
env_text = env.read_text() if env.exists() else ""
if re.search(r'^\s*export\s+BIND_INBOUND="?127\.0\.0\.1,::1"?\s*$', env_text, re.M):
    new_env = env_text
elif re.search(r"^\s*(export\s+)?BIND_INBOUND=", env_text, re.M):
    new_env = re.sub(r"^\s*(export\s+)?BIND_INBOUND=.*$",
                     'export BIND_INBOUND="127.0.0.1,::1"', env_text, flags=re.M)
    changed = True
else:
    new_env = env_text
    if new_env and not new_env.endswith("\n"):
        new_env += "\n"
    new_env += 'export BIND_INBOUND="127.0.0.1,::1"\n'
    changed = True
if changed and not dry:
    start.write_text(new_start); env.write_text(new_env)
print("changed" if changed else "unchanged")
PYEOF
}

# 恢复（无备份时的手动摘除）：去掉 --connect-host 127.0.0.1 和回环 BIND 行
edit_restore() {
  python3 - "$1" "$2" <<'PYEOF'
import re, sys, pathlib
d = pathlib.Path(sys.argv[1]); dry = sys.argv[2] == "1"; changed = False
start = d / "start.sh"
text = start.read_text()
new_text = re.sub(r"\s--connect-host[= ]\S+", "", text)
if new_text != text:
    changed = True
env = d / "env.sh"
env_text = env.read_text() if env.exists() else ""
new_env = re.sub(r'^\s*export\s+BIND_INBOUND="?(127\.0\.0\.1,::1|127\.0\.0\.1)"?\s*\n?', "", env_text, flags=re.M)
if new_env != env_text:
    changed = True
if changed and not dry:
    start.write_text(new_text)
    if new_env.strip():
        env.write_text(new_env)
    elif env.exists():
        env.write_text("")  # 保留空 env.sh，避免 start.sh source 报错
print("changed" if changed else "unchanged")
PYEOF
}

# 共享出口：--connect-host 改成本机公网 IPv6，摘掉回环 BIND。输出 changed/unchanged
detect_v6() {
  if [ -n "${NY_FAKE_V6:-}" ]; then printf '%s' "$NY_FAKE_V6"; return; fi
  ip -6 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1
}
edit_ipv6() {
  python3 - "$1" "$2" "$3" <<'PYEOF'
import re, sys, pathlib
d = pathlib.Path(sys.argv[1]); dry = sys.argv[2] == "1"; v6 = sys.argv[3]; changed = False
start = d / "start.sh"
lines = start.read_text().splitlines(keepends=True)
for i, line in enumerate(lines):
    if "rel_nodeclient" not in line or line.lstrip().startswith("#"):
        continue
    if re.search(r"--connect-host[= ]" + re.escape(v6) + r"(\s|$)", line):
        pass
    elif "--connect-host" in line:
        lines[i] = re.sub(r"--connect-host([= ])\S+", r"--connect-host\g<1>" + v6, line)
        changed = True
    else:
        stripped = line.rstrip("\n"); suffix = ""
        m = re.search(r"(\s*&\s*)$", stripped)
        if m:
            suffix = m.group(1); stripped = stripped[:m.start()]
        lines[i] = stripped.rstrip() + " --connect-host " + v6 + suffix + "\n"
        changed = True
    break
new_start = "".join(lines)
env = d / "env.sh"
env_text = env.read_text() if env.exists() else ""
new_env = re.sub(r'^\s*export\s+BIND_INBOUND="?(127\.0\.0\.1,::1|127\.0\.0\.1)"?\s*\n?', "", env_text, flags=re.M)
if new_env != env_text:
    changed = True
if changed and not dry:
    start.write_text(new_start)
    if new_env.strip():
        env.write_text(new_env)
    elif env.exists():
        env.write_text("")  # 保留空 env.sh，避免 start.sh source 报错
print("changed" if changed else "unchanged")
PYEOF
}

find_service() {
  local name; name="$(basename "$1")"
  if systemctl cat "${name}.service" >/dev/null 2>&1; then
    printf '%s' "$name"; return
  fi
  local unit
  unit="$(grep -rl "$1/start.sh" /etc/systemd/system/*.service 2>/dev/null | head -1)"
  [ -n "$unit" ] && basename "$unit" .service
}

# 重启服务并验证；$1=实例名 $2=服务名。成功返回 0
restart_service() {
  local name="$1" svc="$2"
  if [ -n "${NY_NO_RESTART:-}" ]; then
    log "[$name] NY_NO_RESTART 已设置，跳过重启"
    return 0
  fi
  if systemctl restart "$svc" && sleep 2 && systemctl is-active --quiet "$svc"; then
    log "[$name] 服务 $svc 重启成功"
    local pid
    pid="$(systemctl show -p MainPID --value "$svc")"
    if [ -n "$pid" ] && [ "$pid" != "0" ] && command -v ss >/dev/null 2>&1; then
      log "[$name] 当前监听:"
      ss -lntup 2>/dev/null | grep "pid=$pid," | sed 's/^/    /' || true
    fi
    return 0
  fi
  return 1
}

fail=0
for dir in "${EXIT_DIRS[@]}"; do
  name="$(basename "$dir")"
  svc="$(find_service "$dir")"

  if [ "$ACTION" = "apply" ] || [ "$ACTION" = "ipv6" ]; then
    if [ "$ACTION" = "ipv6" ]; then
      v6="$(detect_v6)"
      if [ -z "$v6" ]; then
        warn "[$name] 没检测到本机公网 IPv6，未做修改"; fail=1; continue
      fi
      result="$(edit_ipv6 "$dir" 1 "$v6")"
      if [ "$result" = "unchanged" ]; then
        log "[$name] 已经是公网 IPv6 配置（$v6），跳过（不重启）"; continue
      fi
      log "[$name] 将把 --connect-host 改为本机公网 IPv6 $v6 并摘掉回环 BIND，然后重启服务 ${svc:-?}"
    else
      result="$(edit_apply "$dir" 1)"
      if [ "$result" = "unchanged" ]; then
        log "[$name] 已经是回环配置，跳过（不重启）"; continue
      fi
      if [ "$DRY_RUN" -eq 1 ]; then
        log "[$name] 将修改 start.sh（加 --connect-host 127.0.0.1）和 env.sh（BIND_INBOUND 回环），然后重启服务 ${svc:-?}"
        continue
      fi
    fi
    if [ -z "$svc" ] && [ -z "${NY_NO_RESTART:-}" ]; then
      warn "[$name] 找不到对应的 systemd 服务，未做修改，请手动处理"; fail=1; continue
    fi
    cp -a "$dir/start.sh" "$dir/start.sh.bak-$TS"
    if [ -f "$dir/env.sh" ]; then
      cp -a "$dir/env.sh" "$dir/env.sh.bak-$TS"; env_existed=1
    else
      env_existed=0
    fi
    if [ "$ACTION" = "ipv6" ]; then edit_ipv6 "$dir" 0 "$v6" >/dev/null; else edit_apply "$dir" 0 >/dev/null; fi
    if ! bash -n "$dir/start.sh" || { [ -f "$dir/env.sh" ] && ! bash -n "$dir/env.sh"; }; then
      warn "[$name] 脚本语法检查失败，自动回滚"
      cp -a "$dir/start.sh.bak-$TS" "$dir/start.sh"
      if [ "$env_existed" -eq 1 ]; then cp -a "$dir/env.sh.bak-$TS" "$dir/env.sh"; else rm -f "$dir/env.sh"; fi
      fail=1; continue
    fi
    log "[$name] 配置已改（备份后缀 .bak-$TS），重启服务 ${svc:-跳过}"
    if ! restart_service "$name" "$svc"; then
      warn "[$name] 服务 $svc 重启失败，自动回滚并再重启"
      cp -a "$dir/start.sh.bak-$TS" "$dir/start.sh"
      if [ "$env_existed" -eq 1 ]; then cp -a "$dir/env.sh.bak-$TS" "$dir/env.sh"; else rm -f "$dir/env.sh"; fi
      systemctl restart "$svc" || true
      warn "[$name] 已回滚，查看日志: journalctl -u $svc -n 50 --no-pager"
      fail=1
    fi

  else  # restore
    # 优先用最早一次修改备份（原始配置，避免多次修改后恢复到中间状态）
    latest_start_bak="$(ls -tr "$dir"/start.sh.bak-* 2>/dev/null | head -1)"
    latest_env_bak="$(ls -tr "$dir"/env.sh.bak-* 2>/dev/null | head -1)"
    manual_result="$(edit_restore "$dir" 1)"
    # 已恢复判定：当前文件与最近备份一致，或根本没有回环参数可摘
    already=0
    if [ -n "$latest_start_bak" ] && cmp -s "$dir/start.sh" "$latest_start_bak"; then
      if [ -n "$latest_env_bak" ]; then
        cmp -s "$dir/env.sh" "$latest_env_bak" && already=1
      elif [ "$manual_result" = "unchanged" ]; then
        already=1
      fi
    elif [ -z "$latest_start_bak" ] && [ "$manual_result" = "unchanged" ]; then
      already=1
    fi
    if [ "$already" -eq 1 ]; then
      log "[$name] 已经是恢复状态，跳过（不重启）"; continue
    fi
    if [ -z "$svc" ] && [ -z "${NY_NO_RESTART:-}" ]; then
      warn "[$name] 找不到对应的 systemd 服务，未做恢复，请手动处理"; fail=1; continue
    fi
    # 恢复前先备份当前（回环）版本，后缀用 .pre-restore- 避免和 .bak- 混淆
    cp -a "$dir/start.sh" "$dir/start.sh.pre-restore-$TS"
    [ -f "$dir/env.sh" ] && cp -a "$dir/env.sh" "$dir/env.sh.pre-restore-$TS"
    if [ -n "$latest_start_bak" ]; then
      cp -a "$latest_start_bak" "$dir/start.sh"
      if [ -n "$latest_env_bak" ]; then
        cp -a "$latest_env_bak" "$dir/env.sh"
      else
        # 修改前没有 env.sh：摘掉回环 BIND 行，空了就删文件
        edit_restore "$dir" 0 >/dev/null
      fi
      log "[$name] 已从备份恢复: $(basename "$latest_start_bak")"
    else
      edit_restore "$dir" 0 >/dev/null
      log "[$name] 没有备份，已手动摘掉回环参数"
    fi
    if ! bash -n "$dir/start.sh" || { [ -f "$dir/env.sh" ] && ! bash -n "$dir/env.sh"; }; then
      warn "[$name] 恢复后语法检查失败，回滚到恢复前版本"
      cp -a "$dir/start.sh.pre-restore-$TS" "$dir/start.sh"
      [ -f "$dir/env.sh.pre-restore-$TS" ] && cp -a "$dir/env.sh.pre-restore-$TS" "$dir/env.sh"
      fail=1; continue
    fi
    log "[$name] 恢复完成，重启服务 ${svc:-跳过}"
    if ! restart_service "$name" "$svc"; then
      warn "[$name] 服务 $svc 重启失败，查看日志: journalctl -u $svc -n 50 --no-pager"
      fail=1
    fi
  fi
done

if [ "$fail" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
  if [ "$ACTION" = "apply" ]; then
    log "完成。入口不用改，会从面板同步到 127.0.0.1 的新地址自动重连。"
  elif [ "$ACTION" = "ipv6" ]; then
    log "完成。本机入口拨公网 IPv6 走 lo 本地投递，其他机器入口走 IPv6 公网，都会从面板同步新地址自动重连。"
  else
    log "完成。已恢复走公网的默认方式，入口会从面板同步到公网地址自动重连。"
  fi
  log "去面板确认出口在线、规则诊断通即可。"
fi
exit "$fail"
