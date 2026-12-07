#!/usr/bin/env bash
# cloudcli-multi 服务管理：后台启动、停止、重启、状态、日志、更新。运维说明见 mydocs/08-运维部署维护.md。
# 全局命令 ~/.local/bin/cloudcli-multi 是指向本文件的软链接；源码目录由软链接解析得到，改源码后 update 即可生效。
#
#   cloudcli-multi start [--auto] | stop [--force] | restart | status | logs [-f] [行数] | update [--check] | run
#   cloudcli-multi check [参数]       隔离检查；服务运行中会先暂停、检查完自动恢复
#   cloudcli-multi backups | restore <备份名> | help      其余命令原样交给 gateway/bin.mjs
#   start 同时拉起保活进程：网关退出或持续无响应时自动重启；stop 先停保活再停网关
set -euo pipefail

if [ -n "${CLOUDCLI_APP_ROOT:-}" ] && [ -f "$CLOUDCLI_APP_ROOT/gateway/bin.mjs" ]; then
  APP_ROOT="$CLOUDCLI_APP_ROOT"
else
  APP_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../.." && pwd)"
fi
unset CLOUDCLI_APP_ROOT
[ -f "$APP_ROOT/gateway/bin.mjs" ] || { echo "[service] APP_ROOT 无效: ${APP_ROOT:-<empty>}" >&2; exit 1; }
SELF="${CLOUDCLI_SELF_OVERRIDE:-$APP_ROOT/gateway/scripts/service.sh}"
unset CLOUDCLI_SELF_OVERRIDE
ENV_FILE="${CLOUDCLI_MULTI_ENV:-$HOME/.config/cloudcli-multi/env}"
if [ -f "$ENV_FILE" ]; then set -a; . "$ENV_FILE"; set +a; fi

# 固定使用 Node 22（node_modules 中的原生模块按 Node 22 编译），优先常见路径避免额外 fork
NODE_BIN="${CLOUDCLI_MULTI_NODE:-$HOME/.local/share/cloudcli-multi/node/bin/node}"
if [ ! -x "$NODE_BIN" ]; then
  for _cand in /usr/bin/node /usr/local/bin/node; do
    if [ -x "$_cand" ]; then NODE_BIN="$_cand"; break; fi
  done
  [ -x "$NODE_BIN" ] || NODE_BIN="$(type -P node || true)"
fi
unset _cand
[ -n "$NODE_BIN" ] && [ -x "$NODE_BIN" ] || { echo "[service] 未找到可执行 node" >&2; exit 1; }
export PATH="${NODE_BIN%/*}:$PATH"

DATA="${CLOUDCLI_MULTI_HOME:-$HOME/.cloudcli-multi}"; DATA="${DATA/#\~/$HOME}"
PORT="${CLOUDCLI_MULTI_PORT:-3001}"
LOCK="$DATA/run/gateway.lock"
SUP_PID="$DATA/run/supervisor.pid"
SUP_LOCK="$DATA/run/supervise.lock"
START_LOCK="$DATA/run/start.lock"
LOG="$DATA/gateway.log"
BIN=("$NODE_BIN" "$APP_ROOT/gateway/bin.mjs")

now_iso() {
  if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 2) )); then
    printf -v "$1" '%(%Y-%m-%dT%H:%M:%S%z)T' -1
  else
    printf -v "$1" '%s' "$(date -Is)"
  fi
}

now_sec() {
  if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 2) )); then
    printf -v "$1" '%(%s)T' -1
  else
    printf -v "$1" '%s' "$(date +%s)"
  fi
}

# pid 文件里的进程号在重启后可能被复用（甚至是别的进程里的线程，kill -0 也会成功），
# Linux 下用纯 bash 内建读取 /proc/<pid>/{status,cmdline}（零 fork，杜绝满额下子 shell fork 失败误判），
# 核对 Tgid==Pid（排除线程号）、排除 Z 僵尸态并核对命令行；非 Linux 回退 ps -p。
# 内部局部变量统一以 _rop_ 为前缀，避免与调用方传入的变量名在动态作用域中冲突。
read_owned_pid() {
  local _rop_out="$1" _rop_file="$2" _rop_needle="$3" _rop_p=""
  printf -v "$_rop_out" ''
  [ -r "$_rop_file" ] || return 1
  { IFS=$' \t\r\n' read -r _rop_p < "$_rop_file" || [ -n "$_rop_p" ]; } 2>/dev/null || return 1
  [[ "$_rop_p" =~ ^[0-9]+$ ]] || return 1
  if [ -d /proc ]; then
    [ -r "/proc/$_rop_p/status" ] && [ -r "/proc/$_rop_p/cmdline" ] || return 1
    local _rop_k="" _rop_v="" _rop_tgid="" _rop_state=""
    {
      while IFS=$':\t ' read -r _rop_k _rop_v _; do
        case "$_rop_k" in
          State) _rop_state="$_rop_v" ;;
          Tgid)  _rop_tgid="$_rop_v"; break ;;
        esac
      done < "/proc/$_rop_p/status"
    } 2>/dev/null || return 1
    [[ "$_rop_tgid" == "$_rop_p" && "$_rop_state" != "Z" ]] || return 1
    local _rop_arg="" _rop_cmd=""
    {
      while IFS= read -r -d '' _rop_arg; do
        _rop_cmd+="${_rop_cmd:+ }$_rop_arg"
      done < "/proc/$_rop_p/cmdline"
    } 2>/dev/null || return 1
    [[ -n "$_rop_arg" ]] && _rop_cmd+="${_rop_cmd:+ }$_rop_arg"
    [[ "$_rop_cmd" == *"$_rop_needle"* ]] || return 1
  else
    local _rop_args=""
    _rop_args="$(ps -p "$_rop_p" -o args= 2>/dev/null || true)"
    [[ "$_rop_args" == *"$_rop_needle"* ]] || return 1
  fi
  printf -v "$_rop_out" '%s' "$_rop_p"
  return 0
}
pid_var() { read_owned_pid "$1" "$LOCK" "gateway/bin.mjs"; }
sup_pid_var() { read_owned_pid "$1" "$SUP_PID" "service.sh supervise"; }
pid() { local _p=""; pid_var _p && printf '%s\n' "$_p"; }
sup_pid() { local _p=""; sup_pid_var _p && printf '%s\n' "$_p"; }

sup_lock_held() {
  [ -e "$SUP_LOCK" ] || return 1
  local _rc=0
  exec 7>> "$SUP_LOCK"
  if flock -n 7; then
    _rc=1
  fi
  exec 7>&-
  return "$_rc"
}

# 纯 bash /dev/tcp 健康检查（零 fork；未建管理员时 login 会 302 到 setup）
healthy() {
  local _proto="" _code="" _rest="" _rc=1
  if { exec 7<>"/dev/tcp/127.0.0.1/$PORT"; } 2>/dev/null; then
    if printf 'GET /__gw/login HTTP/1.0\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n' >&7 2>/dev/null \
       && IFS=' ' read -r -t 3 _proto _code _rest <&7; then
      [[ "$_code" == "200" || "$_code" == "302" ]] && _rc=0
    fi
    { exec 7>&-; } 2>/dev/null || true
  fi
  return "$_rc"
}

launch() {
  # 日志超过 10 MB 时轮转一份
  if [ -f "$LOG" ]; then
    local _sz=0
    _sz="$(stat -c %s "$LOG" 2>/dev/null || stat -f %z "$LOG" 2>/dev/null || echo 0)"
    if (( ${_sz:-0} > 10485760 )); then mv -f "$LOG" "$LOG.1"; fi
  fi
  local _ts="" _nv=""
  now_iso _ts
  _nv="$("$NODE_BIN" -v 2>/dev/null || echo unknown)"
  printf '[service] %s start (%s, %s)\n' "$_ts" "$_nv" "$APP_ROOT" >> "$LOG"
  # 用分号代替 && 并在子 shell 内关闭锁 FD 8/9，避免留下等待 node 的 bash 子进程或让网关继承锁
  (exec 8>&- 9>&-; cd "$APP_ROOT" || exit 1; nohup setsid "${BIN[@]}" start >> "$LOG" 2>&1 < /dev/null &)
}

wait_healthy() {
  local _i _n="${1:-60}"
  for (( _i = 0; _i < _n; _i++ )); do
    healthy && return 0
    (( ${stopping:-0} )) && return 1
    sleep 0.5 8>&- 9>&- || true
  done
  return 1
}

# 保活循环：每 10 秒检查一次。网关进程不在就重新拉起（连续快速失败时退避，最长 5 分钟）；
# 进程在但连续 6 次（约 1 分钟）健康检查失败，视为卡死，结束后重启。
supervise() {
  mkdir -p "$DATA/run"
  exec 8> "$SUP_LOCK"
  if ! flock -n 8; then
    local _ts=""
    now_iso _ts
    printf '[supervisor] %s 已有保活在运行，退出 (pid %s)\n' "$_ts" "$$" >> "$LOG"
    exit 0
  fi
  local stopping=0 fails=0 backoff=5 started_at=0 now=0 p=""
  trap 'stopping=1; [ -n "${nap:-}" ] && kill "$nap" 2>/dev/null; true' TERM INT
  printf '%s\n' "$$" > "$SUP_PID"
  say() { local _t=""; now_iso _t; printf '[supervisor] %s %s\n' "$_t" "$*" >> "$LOG"; }
  say "保活启动 (pid $$)"
  nap_for() { sleep "$1" 8>&- 9>&- & nap=$!; wait "$nap" 2>/dev/null || true; nap=; }
  while (( ! stopping )); do
    if ! pid_var p; then
      if healthy; then
        say "告警：未读到有效 gateway.lock，但 127.0.0.1:$PORT 健康检查通过，跳过重拉避免双网关撞锁"
        fails=0
      else
        now_sec now
        if (( started_at && now - started_at < 60 )); then
          backoff=$(( backoff * 2 > 300 ? 300 : backoff * 2 ))
        else
          backoff=5
        fi
        (( started_at )) && say "网关已退出，${backoff} 秒后重启"
        (( started_at )) && nap_for "$backoff"
        (( stopping )) && break
        launch; now_sec started_at; fails=0
        wait_healthy 120 || say "网关 60 秒内未通过健康检查"
      fi
    elif healthy; then
      fails=0
    elif (( ++fails >= 6 )); then
      say "网关 (pid $p) 连续 $fails 次无响应，结束后重启"
      kill -TERM "$p" 2>/dev/null || true
      local _k
      for (( _k = 0; _k < 60; _k++ )); do kill -0 "$p" 2>/dev/null || break; sleep 0.5 8>&- 9>&- || true; done
      kill -KILL "$p" 2>/dev/null || true
      fails=0; started_at=0
      continue
    fi
    nap_for 10
  done
  local _cur=""
  if [ -r "$SUP_PID" ]; then { IFS=$' \t\r\n' read -r _cur < "$SUP_PID" || true; } 2>/dev/null; fi
  [ "$_cur" = "$$" ] && rm -f "$SUP_PID"
  say "保活停止"
}

# 资源限制（mydocs/09）：当前进程进 cloudcli/ctl，之后拉起的保活、网关都继承；网关再把账号子进程放进 cloudcli/app。
# 从 heavy 任务里执行 restart 时，不把排队身份（锁 fd、标记、OOM 优先级）带给网关。没安装或已 off 时照常启动。
cg_join() {
  [ "${CLOUDCLI_CGROUP_SKIP:-0}" = "1" ] && return 0
  unset HEAVY_SLOT; exec 197>&-; { echo 0 > /proc/self/oom_score_adj; } 2>/dev/null || true
  local _cg=""
  if [ -r /proc/self/cgroup ]; then { IFS=$'\r\n' read -r _cg < /proc/self/cgroup || true; } 2>/dev/null; fi
  [ "$_cg" = "0::/cloudcli/ctl" ] && return 0
  { echo $$ > /sys/fs/cgroup/cloudcli/ctl/cgroup.procs; } 2>/dev/null && return 0
  [ -x /usr/local/sbin/cloudcli-cgroup ] && sudo -n /usr/local/sbin/cloudcli-cgroup $$ >> "$LOG" 2>&1 && return 0
  local _ts=""
  now_iso _ts
  printf '[service] %s 未进入 cloudcli/ctl，仍在 %s\n' "$_ts" "${_cg#0::}" >> "$LOG"
}

start() {
  local auto=0
  [ "${1:-}" = "--auto" ] && auto=1
  mkdir -p "$DATA/run"; chmod 700 "$DATA"

  # ① 锁外、进 cgroup 前快速路径（纯内建零 fork）：保活与网关都存活则直接返回
  local p="" s=""
  if pid_var p && sup_pid_var s; then
    (( auto )) || echo "已在运行 (pid $p, 端口 $PORT)，保活 pid $s"
    return 0
  fi

  # ② 仍在调用方原 cgroup 内取启动锁（绝不把排队进程放进 /cloudcli/ctl）：
  #    --auto 使用非阻塞锁，已有启动在进行时立即退出，彻底消灭排队；手动最多等 30 秒
  exec 9> "$START_LOCK"
  if (( auto )); then
    flock -n 9 || { exec 9>&- 2>/dev/null || true; return 0; }
  else
    flock -w 30 9 || { exec 9>&- 2>/dev/null || true; echo "等待启动锁超时 ($START_LOCK)" >&2; exit 1; }
  fi

  # ③ 拿到锁后二次复判（结合 supervise.lock 权威确认保活是否存活）
  local was_running=0 need_sup=1
  if pid_var p; then was_running=1; fi
  if sup_lock_held; then
    need_sup=0
    sup_pid_var s || true
  fi
  if (( was_running && ! need_sup )); then
    (( auto )) || echo "已在运行 (pid $p, 端口 $PORT)，保活 pid ${s:-运行中}"
    exec 9>&- 2>/dev/null || true
    return 0
  fi

  # ④ 确认确实需要拉起保活或网关时，才进入 /cloudcli/ctl
  (( was_running )) || [ -f "$APP_ROOT/dist/index.html" ] || { exec 9>&- 2>/dev/null || true; echo "缺少构建产物 dist/，先运行: cloudcli-multi update"; exit 1; }
  cg_join
  if (( need_sup )); then
    (exec 8>&- 9>&-; cd "$APP_ROOT" || exit 1; CLOUDCLI_APP_ROOT="$APP_ROOT" CLOUDCLI_SELF_OVERRIDE="$SELF" nohup setsid bash "$SELF" supervise >> "$LOG" 2>&1 < /dev/null &)
    local _i
    for (( _i = 0; _i < 30; _i++ )); do
      if sup_pid_var s && sup_lock_held; then break; fi
      sleep 0.1 9>&- || true
    done
  fi
  if (( was_running )); then
    (( auto )) || echo "已在运行 (pid $p, 端口 $PORT)，保活 pid ${s:-启动中}"
    exec 9>&- 2>/dev/null || true
    return 0
  fi
  # 保活进程负责拉起网关，这里只等健康检查
  if wait_healthy 60; then
    pid_var p || true; sup_pid_var s || true
    (( auto )) || echo "已启动 (pid $p, http://127.0.0.1:$PORT)，保活 pid $s"
    exec 9>&- 2>/dev/null || true
    return 0
  fi
  exec 9>&- 2>/dev/null || true
  echo "启动失败或超时，最近日志："; tail -n 20 "$LOG"; exit 1
}

stop() {
  local s="" p="" _i
  if sup_pid_var s; then
    kill -TERM "$s" 2>/dev/null || true
    for (( _i = 0; _i < 20; _i++ )); do kill -0 "$s" 2>/dev/null || break; sleep 0.5 || true; done
  fi
  if sup_lock_held; then
    if [ "${1:-}" = "--force" ] && [ -n "$s" ]; then
      kill -KILL "$s" 2>/dev/null || true
      sleep 0.2 || true
    fi
    if sup_lock_held; then
      echo "仍有保活进程持有 $SUP_LOCK，请先检查 ps -ef | grep 'service.sh supervise'" >&2
      exit 1
    fi
  fi
  if ! pid_var p; then echo "未运行"; return 0; fi
  kill -TERM "$p"   # 网关收到 SIGTERM 会先停掉所有账号子进程再退出
  for (( _i = 0; _i < 60; _i++ )); do kill -0 "$p" 2>/dev/null || { echo "已停止"; return 0; }; sleep 0.5 || true; done
  if [ "${1:-}" = "--force" ]; then
    kill -KILL "$p"; echo "已强制停止（遗留的账号子进程会在下次启动时自动清理）"
  else
    echo "30 秒内未退出 (pid $p)；保活已停，确认无误后可用: cloudcli-multi stop --force"; exit 1
  fi
}

status() {
  local p="" s=""
  if pid_var p; then
    echo "运行中  pid $p  已运行 $(ps -o etime= -p "$p" | tr -d ' ')  http://127.0.0.1:$PORT  $(healthy && echo 健康 || echo 无响应)"
  else
    echo "未运行"
  fi
  if sup_pid_var s; then echo "保活    pid $s  已运行 $(ps -o etime= -p "$s" | tr -d ' ')"; else echo "保活    未运行"; fi
  echo "源码 $APP_ROOT ($(git -C "$APP_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null)@$(git -C "$APP_ROOT" rev-parse --short HEAD 2>/dev/null))  Node $("$NODE_BIN" -v)  数据 $DATA"
  local f
  for f in "$DATA"/run/*.json; do
    [ -e "$f" ] || continue
    "$NODE_BIN" -e 'const r=require(process.argv[1]);let a=false;try{process.kill(r.pid,0);a=true}catch{};console.log(`  账号 ${require("path").basename(process.argv[1],".json").padEnd(16)} pid ${r.pid}  端口 ${r.port}  ${a?"运行中":"已退出"}`)' "$f"
  done
}

# 检查脚本要求真实数据目录在检查期间不被改动（UPG-09），运行中的账号子进程会写 auth.db，
# 所以服务在运行时先停掉，检查结束（无论成败）再恢复。
check() {
  local was_running=0 status=0 _unused=""
  if pid_var _unused; then
    was_running=1
    echo "== 检查期间暂停服务（约 3～5 分钟），结束后自动恢复"
    stop
  fi
  (cd "$APP_ROOT" && "${BIN[@]}" check "$@") || status=$?
  if (( was_running )); then echo "== 恢复服务"; start; fi
  return "$status"
}

update() {
  cd "$APP_ROOT"
  # 依赖有变化（package-lock.json 比 node_modules 新）时才重装
  if [ package-lock.json -nt node_modules/.package-lock.json ]; then echo "== npm ci"; npm ci; fi
  echo "== 构建"; npm run build:multi   # 构建失败会在这里退出，正在运行的服务不受影响
  echo "== 重启"; stop
  if [ "${1:-}" = "--check" ]; then echo "== 检查（服务已停，不会改动真实数据）"; "${BIN[@]}" check || { echo "检查未全部通过，仍启动服务；详情见上方输出"; }; fi
  start
}

case "${1:-help}" in
  start) start "${2:-}" ;;
  stop) stop "${2:-}" ;;
  restart) stop; start ;;
  status) status ;;
  logs) if [ "${2:-}" = "-f" ]; then tail -n "${3:-100}" -f "$LOG"; else tail -n "${2:-100}" "$LOG"; fi ;;
  update) update "${2:-}" ;;
  check) shift; check "$@" ;;
  supervise) supervise; exit 0 ;;   # 内部命令，由 start 在后台拉起；显式 exit，长驻期间源码被改也不会读到新内容
  run) cg_join; cd "$APP_ROOT"; exec "${BIN[@]}" start ;;   # 前台运行，调试用
  help|-h|--help)
    sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; echo; "${BIN[@]}" help ;;
  *) cd "$APP_ROOT"; exec "${BIN[@]}" "$@" ;;
esac
