#!/usr/bin/env bash
# cloudcli-multi 资源限制（root 运行）。方案说明见 mydocs/09-资源限制方案.md。
#   sudo bash gateway/scripts/cgroup.sh install    一次性：装到 /usr/local/sbin/cloudcli-cgroup，允许运行用户免密执行它，并建好 cgroup
#   sudo -n /usr/local/sbin/cloudcli-cgroup <pid>  建好/刷新 cgroup，把 pid 移进 cloudcli/ctl（service.sh start 自动调用）
#   sudo /usr/local/sbin/cloudcli-cgroup apply     只建好/刷新 cgroup；改了 /etc/cloudcli-cgroup.conf 后执行
#   sudo /usr/local/sbin/cloudcli-cgroup off       应急：所有上限放开、heavy 不再排队，立即生效，不挪进程、不用重启
#   sudo /usr/local/sbin/cloudcli-cgroup on        恢复上限，立即生效
#   /usr/local/sbin/cloudcli-cgroup status         查看各组上限与用量（不需要 root）
#
#   /sys/fs/cgroup/cloudcli   CloudCLI 全部进程：只看到 CPU 0-7（nproc=8），合计 ≤30G 内存、≤7168 线程（容器本身 32G / 8192）
#   ├── ctl    保活 + 网关                    CPU 最优先；≥512M 受保护、≤2G、≤512 线程
#   ├── app    账号子进程、Claude/Codex、终端   CPU 次优先；6G 受保护、≤12G、≤2560 线程
#   └── heavy  经 heavy 排队的重任务            CPU 让路且平均 ≤6 核；13G 起降速、≤16G、不用 swap、≤4096 线程；默认一次只跑 1 个
# 三个子组的内存上限之和等于总上限，所以重任务 OOM 只会发生在 heavy 里，波及不到网关和会话。
# 上限文件归 root；运行用户只拿到四个 cgroup.procs 的写权限，只能在子组之间挪自己的进程。
set -euo pipefail

OWNER=vscode
CPUSET=0-7
TOTAL_MEM_MAX=30G;  TOTAL_PIDS_MAX=7168
CTL_MEM_MIN=512M;   CTL_MEM_MAX=2G;    CTL_PIDS_MAX=512
APP_MEM_LOW=6G;     APP_MEM_MAX=12G;   APP_PIDS_MAX=2560
HEAVY_CPUS=6;       HEAVY_MEM_HIGH=13G; HEAVY_MEM_MAX=16G; HEAVY_PIDS_MAX=4096
HEAVY_SLOTS=1       # heavy 同时运行几个（heavy 脚本自己读这一行）
CONF=/etc/cloudcli-cgroup.conf
# 只认 root 所有、别人写不了的配置文件，它会以 root 身份执行
if [ -f "$CONF" ] && [ "$(stat -c %u "$CONF")" = 0 ] && [ -z "$(find "$CONF" -perm /022)" ]; then . "$CONF"; fi

CG=/sys/fs/cgroup/cloudcli
DST=/usr/local/sbin/cloudcli-cgroup
OFF_FLAG=/etc/cloudcli-cgroup.off

status() {
  local g f
  [ -d "$CG" ] || { echo "未启用（$CG 不存在）"; return 0; }
  [ ! -e "$OFF_FLAG" ] || echo "*** 已 off：上限放开、heavy 不排队 ***"
  echo "可见 CPU $(cat "$CG/cpuset.cpus.effective")"
  for g in "" ctl app heavy; do
    f="$CG${g:+/$g}"
    printf '%-6s 内存 %6s / %-6s 线程 %5s / %-5s oom_kill %s\n' "${g:-total}" \
      "$(numfmt --to=iec < "$f/memory.current")" "$(cat "$f/memory.max")" \
      "$(cat "$f/pids.current")" "$(cat "$f/pids.max")" "$(awk '$1=="oom_kill"{print $2}' "$f/memory.events")"
  done
}
[ "${1:-}" = status ] && { status; exit 0; }
[ "$(id -u)" = 0 ] || { echo "需要 root：sudo $0 $*" >&2; exit 1; }

w() { echo "$2" > "$CG/$1"; }

apply() {
  mkdir -p "$CG"
  echo "+cpu +cpuset +memory +pids" > "$CG/cgroup.subtree_control"
  mkdir -p "$CG/ctl" "$CG/app" "$CG/heavy"
  w cpuset.cpus "$CPUSET"
  w memory.max "$TOTAL_MEM_MAX";  w pids.max "$TOTAL_PIDS_MAX"
  w ctl/cpu.weight 1000;  w ctl/memory.min "$CTL_MEM_MIN";  w ctl/memory.max "$CTL_MEM_MAX";  w ctl/pids.max "$CTL_PIDS_MAX"
  w app/cpu.weight 400;   w app/memory.low "$APP_MEM_LOW";  w app/memory.max "$APP_MEM_MAX";  w app/pids.max "$APP_PIDS_MAX"
  w heavy/cpu.weight 20;  w heavy/cpu.max "$(( HEAVY_CPUS * 100000 )) 100000"
  w heavy/memory.high "$HEAVY_MEM_HIGH";  w heavy/memory.max "$HEAVY_MEM_MAX";  w heavy/memory.swap.max 0;  w heavy/pids.max "$HEAVY_PIDS_MAX"
  chown "$OWNER" "$CG/cgroup.procs" "$CG"/{ctl,app,heavy}/cgroup.procs
  [ "$(cat "$CG/cpuset.cpus.effective")" = "$CPUSET" ] || echo "警告：可见 CPU 实际为 $(cat "$CG/cpuset.cpus.effective")" >&2
}

# off 只放开上限，不挪进程也不删目录：在线、可重复执行，on 之后原样恢复
relax() {
  local g f
  for g in "" ctl app heavy; do
    f="${g:+$g/}"
    [ -d "$CG/$g" ] || continue
    for kv in "memory.high max" "memory.max max" "memory.swap.max max" "pids.max max" "cpu.max max" "memory.min 0" "memory.low 0" "cpu.weight 100" "cpuset.cpus "; do
      [ ! -f "$CG/$f${kv%% *}" ] || w "$f${kv%% *}" "${kv#* }" || echo "放开失败: $CG/$f${kv%% *}" >&2
    done
  done
}

join() {
  [[ $1 =~ ^[0-9]+$ ]] || { echo "进程号无效: $1" >&2; exit 2; }
  # 经 sudo 调用时只允许挪调用者自己的进程
  if [ -n "${SUDO_UID:-}" ] && [ "$(stat -c %u "/proc/$1")" != "$SUDO_UID" ]; then echo "不是你的进程: $1" >&2; exit 3; fi
  echo "$1" > "$CG/ctl/cgroup.procs"
}

exec 8> /run/cloudcli-cgroup.lock; flock 8   # apply/off/on/join 串行
case "${1:-}" in
  install)
    # 装到 root 所有的位置再放进 sudoers：源码目录归运行用户，直接授权它等于送出 root
    [ "$(readlink -f "$0")" != "$DST" ] || { echo "请从源码目录执行 install" >&2; exit 2; }
    install -m 0755 -o root -g root "$(readlink -f "$0")" "$DST"
    tmp="$(mktemp /etc/sudoers.d/.cloudcli-cgroup.XXXXXX)"
    echo "$OWNER ALL=(root) NOPASSWD: $DST" > "$tmp"; chmod 0440 "$tmp"
    visudo -cqf "$tmp" && mv -f "$tmp" /etc/sudoers.d/cloudcli-cgroup || { rm -f "$tmp"; exit 1; }
    rm -f "$OFF_FLAG"; apply
    echo "已安装 $DST；执行 cloudcli-multi restart 后生效" ;;
  apply) if [ -e "$OFF_FLAG" ]; then echo "当前为 off，先执行 on" >&2; exit 4; fi; apply; status ;;
  off) touch "$OFF_FLAG"; relax; status ;;
  on) rm -f "$OFF_FLAG"; apply; status ;;
  ''|-h|--help) sed -n '2,8p' "$0" ;;
  *)
    # 启动入组：off 时不重新加上限，但照样入组（子树存在时），on 后无需重启
    if [ ! -e "$OFF_FLAG" ]; then apply; elif [ ! -d "$CG/ctl" ]; then exit 0; fi
    join "$1" ;;
esac
