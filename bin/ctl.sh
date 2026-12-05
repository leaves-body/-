#!/system/bin/sh
# ==========================================================
#  ctl.sh - 控制入口（CLI / Action 按钮 / WebUI）
#  用法: ctl.sh <command> [args]
# ==========================================================
MODDIR=${0%/*}
export K70U_ROOT=$(dirname "$MODDIR")
. "$MODDIR/common.sh"

TUNE="$MODDIR/tune.sh"
SCENED="$MODDIR/scened.sh"
GPUSH="$MODDIR/gpu.sh"
CMD=${1:-status}
ARG=${2:-}

field() {
  sed -n "s/^$1=//p" "$SCENE" 2>/dev/null | head -n 1
}

gpu_brief() {
  is_on "$(cfg_get GPU_CTRL 1)" || { printf '已关闭'; return 0; }
  if [ -f "$RUNDIR/gpu.state" ]; then
    m=$(sed -n 's/^gpu_max=//p' "$RUNDIR/gpu.state" 2>/dev/null | head -n 1)
    b=$(sed -n 's/^backend=//p' "$RUNDIR/gpu.state" 2>/dev/null | head -n 1)
    if [ -n "$m" ]; then printf '上限 %sMHz / %s' "$m" "$b"; return 0; fi
  fi
  printf '未锁定'
}

cur_profile() {
  p=$(head -n 1 "$STATE" 2>/dev/null | tr -d '\r')
  [ -z "$p" ] && p=balanced
  printf '%s' "$p"
}

daemon_running() {
  [ -f "$PIDF" ] || return 1
  pid=$(head -n 1 "$PIDF" 2>/dev/null | tr -d '\r')
  [ -z "$pid" ] && return 1
  kill -0 "$pid" 2>/dev/null || return 1
  printf '%s' "$pid"
  return 0
}

daemon_start() {
  [ -f "$RUNDIR/disabled" ] && return 0
  is_on "$(cfg_get SCENE_ENABLE 1)" || return 0
  if daemon_running >/dev/null 2>&1; then return 0; fi
  [ -f "$SCENED" ] || return 1
  if command -v nohup >/dev/null 2>&1; then
    nohup sh "$SCENED" </dev/null >/dev/null 2>&1 &
  else
    sh "$SCENED" </dev/null >/dev/null 2>&1 &
  fi
  sleep 1
  log info "守护进程已拉起"
}

daemon_stop() {
  for _p in /proc/[0-9]*; do
    _pid=${_p##*/}
    [ "$_pid" = "$$" ] && continue
    [ -r "$_p/cmdline" ] || continue
    if tr '\0' ' ' < "$_p/cmdline" 2>/dev/null | grep -q 'scened\.sh'; then
      kill "$_pid" 2>/dev/null
    fi
  done
  rm -f "$PIDF" 2>/dev/null
  rmdir "$RUNDIR/scened.lock" 2>/dev/null
  log info "守护进程已停止"
}

REFRESH_STAMP=$RUNDIR/refresh.stamp
apply_refresh() {
  p=$1
  is_on "$(cfg_get REFRESH_ENABLE 0)" || return 0
  [ -f "$RUNDIR/disabled" ] && return 0
  [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] || return 0

  prev=$(head -n 1 "$REFRESH_STAMP" 2>/dev/null | tr -d '\r')
  [ "$prev" = "$p" ] && return 0

  hz=$(num "$(cfg_get REFRESH_POWERSAVE_HZ 90)")
  [ "$hz" -le 0 ] && hz=90
  [ "$hz" -gt 144 ] && hz=144

  for k in user_refresh_rate miui_refresh_rate; do
    key="secure:$k"
    orig=''
    [ -f "$SBAK" ] && orig=$(awk -F'|' -v p="$key" '$1==p {v=$2} END {printf "%s", v}' "$SBAK" 2>/dev/null)
    if [ -z "$orig" ]; then
      prevv=$(settings get secure "$k" 2>/dev/null)
      [ -z "$prevv" ] && prevv=null
      printf '%s|%s\n' "$key" "$prevv" >> "$SBAK" 2>/dev/null
      orig=$prevv
    fi
    if [ "$p" = "powersave" ]; then
      [ "$orig" != "$hz" ] && settings put secure "$k" "$hz" >/dev/null 2>&1
    else
      if [ "$orig" = "null" ]; then
        settings delete secure "$k" >/dev/null 2>&1
      else
        settings put secure "$k" "$orig" >/dev/null 2>&1
      fi
    fi
  done
  printf '%s' "$p" > "$REFRESH_STAMP" 2>/dev/null
}

GAME_FPS_STAMP=$RUNDIR/gamefps.stamp
restore_setting_key() {
  _ns=$1; _k=$2; _key="${_ns}:${_k}"
  [ -f "$SBAK" ] || return 0
  _orig=$(awk -F'|' -v p="$_key" '$1==p {v=$2} END {printf "%s", v}' "$SBAK" 2>/dev/null)
  [ -n "$_orig" ] || return 0
  if [ "$_orig" = "null" ]; then
    settings delete "$_ns" "$_k" >/dev/null 2>&1
  else
    settings put "$_ns" "$_k" "$_orig" >/dev/null 2>&1
  fi
}

# 从 SurfaceFlinger 探测目标刷新率对应的 0-based config index（与 Scene 锁 120Hz 原理一致）
sf_find_mode_idx() {
  _want=$1
  dmps SurfaceFlinger 2>/dev/null | awk -v hz="$_want" '
    /^[[:space:]]*[0-9]+:/ && /fps/ {
      idx = $1; sub(/:.*/, "", idx)
      if (match($0, /[0-9]+(\.[0-9]+)?[[:space:]]*fps/)) {
        s = substr($0, RSTART, RLENGTH)
        sub(/[[:space:]]*fps/, "", s)
        f = int(s + 0.5)
        if (f == hz + 0) { print idx; exit }
      }
    }'
}

# ---------- 性能档围栏（v2.0.13 引入，v2.0.14 保留） ----------
# PowerKeeper 会在游戏场景压 CPU 上限（实测 CPU 仅 69°C 也把 X4 压到 600MHz）并暗切 60Hz，
# 我方「只收紧不放宽」原则全盘让位，导致游戏锁 60 帧、Scene 强制 120 也被拉回。
# 对策：温度安全区（<THERMAL_GUARD_C）内顶回 CPU 上限并重申显示刷新率；
# 温度越线立即停手还原，交还 OEM 温控（真热保护不变）。不再使用旧版 SF 1035 硬锁
# （行号与模式配置号不一致，曾把 60Hz 当 120Hz 锁死）。
perf_unfence() {
  prev_gf=$(head -n 1 "$GAME_FPS_STAMP" 2>/dev/null | tr -d '\r\n')
  if [ "$prev_gf" = "performance" ] || [ -f "$RUNDIR/sf.locked" ]; then
    if [ -f "$RUNDIR/sf.locked" ]; then
      service call SurfaceFlinger 1035 i32 -1 >/dev/null 2>&1
      rm -f "$RUNDIR/sf.locked" 2>/dev/null
    fi
    restore_setting_key system min_refresh_rate
    restore_setting_key system peak_refresh_rate
    restore_setting_key system POWER_PERFORMANCE_MODE_OPEN
    restore_setting_key secure user_refresh_rate
    restore_setting_key secure miui_refresh_rate
    rm -f "$GAME_FPS_STAMP" 2>/dev/null
  fi
  if [ -f "$RUNDIR/joyose.suppressed" ]; then
    cmd appops set com.xiaomi.joyose RUN_IN_BACKGROUND allow >/dev/null 2>&1
    cmd appops set com.xiaomi.joyose RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1
    rm -f "$RUNDIR/joyose.suppressed" 2>/dev/null
  fi
}

perf_fence() {
  [ -f "$RUNDIR/disabled" ] && return 0
  [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] || return 0
  _pf_t=$(cpu_temp_c)
  _pf_g=$(num "$(cfg_get THERMAL_GUARD_C 78)")
  if [ -n "$_pf_t" ] && [ "$_pf_t" -ge "$_pf_g" ]; then
    perf_unfence
    return 1
  fi
  # 1) CPU：被外力压低则顶回硬件最高频（可测试重定向 CPUF_ROOT）
  for _pf_p in "${CPUF_ROOT:-/sys/devices/system/cpu/cpufreq}"/policy[0-9]*; do
    [ -d "$_pf_p" ] || continue
    IFS= read -r _pf_h < "$_pf_p/cpuinfo_max_freq" 2>/dev/null || continue
    _pf_h=${_pf_h%%$'\r'*}
    case "$_pf_h" in ''|*[!0-9]*) continue ;; esac
    IFS= read -r _pf_c < "$_pf_p/scaling_max_freq" 2>/dev/null || continue
    _pf_c=${_pf_c%%$'\r'*}
    case "$_pf_c" in ''|*[!0-9]*) continue ;; esac
    if [ "$_pf_c" -gt 0 ] && [ "$_pf_c" -lt "$_pf_h" ]; then
      if w "$_pf_p/scaling_max_freq" "$_pf_h"; then
        mine_set "cpu.${_pf_p##*/}" "$_pf_h"
        warn_always "围栏反击: ${_pf_p##*/} $((_pf_c / 1000))MHz -> $((_pf_h / 1000))MHz（PowerKeeper 压频，温度 ${_pf_t}C 安全区）"
      fi
    fi
  done
  # 2) PPM 硬限一并解除，并同步清理 ppm.* 记账（与 tune.sh v2.0.14 记账方案一致）
  if is_on "$(cfg_get PPM_LOCK 1)"; then
    ppm_clear_max 0
    ppm_clear_max 1
    ppm_clear_max 2
    mine_del "ppm.0" 2>/dev/null
    mine_del "ppm.1" 2>/dev/null
    mine_del "ppm.2" 2>/dev/null
  fi
  # 3) 显示：重申刷新率（当前值不同才写，备份一次原值供退出还原）
  _pf_hz=$(num "$(cfg_get PERF_LOCK_HZ 120)")
  if [ "$_pf_hz" -ge 60 ] && [ "$_pf_hz" -le 165 ]; then
    for _pf_k in "system:min_refresh_rate" "system:peak_refresh_rate" "secure:user_refresh_rate" "secure:miui_refresh_rate"; do
      _pf_ns=${_pf_k%%:*}
      _pf_key=${_pf_k#*:}
      _pf_cur=$(settings get "$_pf_ns" "$_pf_key" 2>/dev/null | tr -d '\r')
      if [ "$_pf_cur" != "$_pf_hz" ]; then
        _pf_old=''
        [ -f "$SBAK" ] && _pf_old=$(awk -F'|' -v p="$_pf_k" '$1==p {v=$2} END {printf "%s", v}' "$SBAK" 2>/dev/null)
        if [ -z "$_pf_old" ]; then
          [ -z "$_pf_cur" ] && _pf_cur=null
          printf '%s|%s\n' "$_pf_k" "$_pf_cur" >> "$SBAK" 2>/dev/null
        fi
        settings put "$_pf_ns" "$_pf_key" "$_pf_hz" >/dev/null 2>&1
        log set "$_pf_key -> ${_pf_hz}Hz（重申）"
      fi
    done
    printf 'performance' > "$GAME_FPS_STAMP" 2>/dev/null
  fi
  return 0
}

apply_game_120() {
  p=$1
  [ -f "$RUNDIR/disabled" ] && return 0
  [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] || return 0
  if [ "$p" = "performance" ]; then
    perf_fence
  else
    perf_unfence
  fi
  return 0
}

do_settings() {
  [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] || { printf 'framework 未就绪，跳过\n'; return 0; }
  a=$(cfg_get ANIM_SCALE 0)
  if [ "$a" != "0" ]; then
    for k in window_animation_scale transition_animation_scale animator_duration_scale; do
      setg global "$k" "$a"
    done
  fi
  if is_on "$(cfg_get SCAN_TWEAK 1)"; then
    for k in wifi_scan_always_enabled ble_scan_always_available; do
      [ "$(getg global "$k")" = "1" ] && setg global "$k" 0
    done
  fi
  printf '系统设置已应用（动画缩放 / 后台扫描）\n'
}

json_esc() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\r\n'
}

# 实时遥测 JSON（供 WebUI 使用，不依赖中文正则解析）
do_telemetry() {
  enabled=1
  [ -f "$RUNDIR/disabled" ] && enabled=0
  pid=$(daemon_running 2>/dev/null || printf '')
  lock=$(cfg_get PROFILE auto)
  prof=$(cur_profile)
  scr=$(screen_state)
  cap=$(battery_cap)
  chg=$(battery_status)
  tr_out=$(temp_report)
  t_cpu=$(num "${tr_out%% *}")
  t_hard=$(num "${tr_out##* }")
  t_batt=$(num "$(batt_temp_c)")
  pmw=$(num "$(batt_power_mw)")
  fg=''
  if [ -r /data/system/smartgov_fg ]; then
    IFS= read -r _fl < /data/system/smartgov_fg 2>/dev/null || _fl=''
    _fp=${_fl%%|*}
    case "$_fp" in ''|*[!A-Za-z0-9._]*) ;; *) fg=$_fp ;; esac
  fi
  [ -z "$fg" ] && fg=$(field foreground)
  [ -z "$fg" ] && fg=none
  fgsrc=$(field fgsrc); [ -z "$fgsrc" ] && fgsrc=poll
  night=$(field night); [ -z "$night" ] && night=0
  hold=$(num "$(field game_hold)")
  gpu_b=$(gpu_brief)

  # 读取三簇实时频率
  clusters_json='['
  first_c=1
  for p in /sys/devices/system/cpu/cpufreq/policy[0-9]*; do
    [ -d "$p" ] || continue
    IFS= read -r cf < "$p/scaling_cur_freq" 2>/dev/null || cf=0; cf=${cf%%$'\r'*}
    IFS= read -r sf < "$p/scaling_max_freq" 2>/dev/null || sf=0; sf=${sf%%$'\r'*}
    IFS= read -r mf < "$p/cpuinfo_max_freq" 2>/dev/null || mf=0; mf=${mf%%$'\r'*}
    IFS= read -r gov < "$p/scaling_governor" 2>/dev/null || gov=''; gov=${gov%%$'\r'*}
    IFS= read -r cs < "$p/affected_cpus" 2>/dev/null || cs=''; cs=${cs%%$'\r'*}
    [ "$first_c" = "1" ] && first_c=0 || clusters_json="$clusters_json,"
    clusters_json="$clusters_json{\"id\":\"${p##*/}\",\"cpus\":\"$(json_esc "$cs")\",\"cur\":$(num "$cf"),\"scale_max\":$(num "$sf"),\"hw_max\":$(num "$mf"),\"gov\":\"$(json_esc "$gov")\"}"
  done
  clusters_json="$clusters_json]"

  # GPU 实时频率（直接读 sysfs/procfs，不触发 gpu.sh OPP 全表解析）
  gpu_cur=0
  if [ -r /proc/gpufreqv2/gpufreq_status ]; then
    gc=$(grep -m1 'GPU.*OPP' /proc/gpufreqv2/gpufreq_status 2>/dev/null | grep -oE 'Freq:[[:space:]]*[0-9]+' | grep -oE '[0-9]+')
    [ -n "$gc" ] && gpu_cur=$((gc / 1000))
  fi
  # v2.0.14：动态参考频率（失败退回 1300，避免遥测百分比失真）
  gpu_ref=0
  [ -f "$GPUSH" ] && gpu_ref=$(num "$(sh "$GPUSH" ref 2>/dev/null | head -n 1)")
  [ "$gpu_ref" -le 0 ] && gpu_ref=1300
  if [ "$gpu_cur" -eq 0 ]; then
    for gd in /sys/class/devfreq/*; do
      [ -r "$gd/cur_freq" ] || continue
      case "${gd##*/}" in
        *[Gg][Pp][Uu]*|*[Mm][Aa][Ll][Ii]*)
          IFS= read -r gh < "$gd/cur_freq" 2>/dev/null || gh=''
          gh=${gh%%$'\r'*}
          case "$gh" in ''|*[!0-9]*) ;; *) if [ "$gh" -gt 10000000 ]; then gpu_cur=$((gh / 1000000)); elif [ "$gh" -gt 10000 ]; then gpu_cur=$((gh / 1000)); else gpu_cur=$gh; fi; break ;; esac
          ;;
      esac
    done
  fi
  gpu_max_lock=0
  [ -f "$RUNDIR/gpu.state" ] && gpu_max_lock=$(num "$(sed -n 's/^gpu_max=//p' "$RUNDIR/gpu.state" 2>/dev/null | head -n 1)")

  bak_n=0
  [ -f "$BAK" ] && bak_n=$(wc -l < "$BAK" 2>/dev/null)

  printf '{'
  _mv=$(sed -n 's/^version=v\{0,1\}//p' "$K70U_ROOT/module.prop" 2>/dev/null | head -n 1)
  [ -z "$_mv" ] && _mv=2.0.14
  printf '"version":"%s",' "$_mv"
  printf '"enabled":%s,' "$enabled"
  printf '"profile":"%s",' "$(json_esc "$prof")"
  printf '"locked":"%s",' "$(json_esc "$lock")"
  printf '"daemon_pid":"%s",' "$(json_esc "$pid")"
  printf '"screen":"%s",' "$(json_esc "$scr")"
  printf '"battery":%s,' "$(num "$cap")"
  printf '"charging":"%s",' "$(json_esc "$chg")"
  printf '"power_mw":%s,' "$pmw"
  printf '"temp_cpu":%s,' "$t_cpu"
  printf '"temp_hard":%s,' "$t_hard"
  printf '"temp_batt":%s,' "$t_batt"
  printf '"foreground":"%s",' "$(json_esc "$fg")"
  printf '"fgsrc":"%s",' "$(json_esc "$fgsrc")"
  printf '"night":%s,' "$(num "$night")"
  printf '"game_hold":%s,' "$hold"
  printf '"reason":"%s",' "$(json_esc "$(field reason)")"
  printf '"smartgov_thermal_state":"%s",' "$(json_esc "$(field smartgov_thermal_state)")"
  printf '"gpu_brief":"%s",' "$(json_esc "$gpu_b")"
  printf '"gpu_cur":%s,' "$gpu_cur"
  printf '"gpu_ref":%s,' "$gpu_ref"
  printf '"gpu_lock":%s,' "$gpu_max_lock"
  printf '"backup_count":%s,' "$(num "$bak_n")"
  printf '"clusters":%s' "$clusters_json"
  printf '}\n'
}

do_status() {
  dev="$(getprop ro.product.model 2>/dev/null) / $(getprop ro.product.device 2>/dev/null) / $(getprop ro.board.platform 2>/dev/null)"
  enabled=启用
  [ -f "$RUNDIR/disabled" ] && enabled=停用
  pid=$(daemon_running) || pid='未运行'
  n=0
  [ -f "$BAK" ] && n=$(wc -l < "$BAK" 2>/dev/null)
  lock=$(cfg_get PROFILE auto)
  case "$lock" in
    auto) locknote='自动（场景引擎判定）' ;;
    *)    locknote="已锁定 $lock —— 游戏自动切档在此状态下不生效" ;;
  esac
  printf '==========================================\n'
  _mv=$(sed -n 's/^version=v\{0,1\}//p' "$K70U_ROOT/module.prop" 2>/dev/null | head -n 1)
  [ -z "$_mv" ] && _mv=2.0.14
  printf ' K70U 智能省电流畅调度  v%s\n' "$_mv"
  printf '==========================================\n'
  printf ' 机型      : %s\n' "$dev"
  printf ' 模块状态  : %s\n' "$enabled"
  printf ' 当前档位  : %s\n' "$(cur_profile)"
  printf ' 配置档位  : %s\n' "$locknote"
  printf ' 场景守护  : %s\n' "$pid"
  printf ' 屏幕/电量 : %s / %s%% (%s)\n' "$(field screen)" "$(field battery)" "$(field charging)"
  printf ' 温度/前台 : CPU %s°C / 电池 %s°C / %s\n' "$(field temp)" "$(field temp_batt)" "$(field foreground)"
  printf ' 夜间/游戏 : %s / %s（保持 %ss）\n' "$(field night)" "$(field game)" "$(field game_hold)"
  printf ' GPU 控制  : %s\n' "$(gpu_brief)"
  printf ' 已备份节点: %s 项（可一键还原）\n' "$n"
  printf ' 日志      : %s\n' "$LOG"
  printf '==========================================\n'
}

do_doctor() {
  printf '===== K70U 模块自检（只读，不改任何参数）=====\n'
  printf '机型: %s\n' "$(getprop ro.product.model 2>/dev/null)"
  printf '设备: %s / vendor:%s\n' "$(getprop ro.product.device 2>/dev/null)" "$(getprop ro.product.vendor.device 2>/dev/null)"
  printf '平台: %s / 硬件:%s / API:%s\n' "$(getprop ro.board.platform 2>/dev/null)" "$(getprop ro.hardware 2>/dev/null)" "$(getprop ro.build.version.sdk 2>/dev/null)"
  printf '内核: %s\n' "$(uname -r 2>/dev/null)"

  printf '\n--- CPU 簇 / governor ---\n'
  for p in /sys/devices/system/cpu/cpufreq/policy[0-9]*; do
    [ -d "$p" ] || continue
    g=$(head -n 1 "$p/scaling_governor" 2>/dev/null | tr -d '\r')
    mx=$(head -n 1 "$p/cpuinfo_max_freq" 2>/dev/null | tr -d '\r')
    smx=$(head -n 1 "$p/scaling_max_freq" 2>/dev/null | tr -d '\r')
    cur=$(head -n 1 "$p/scaling_cur_freq" 2>/dev/null | tr -d '\r')
    cs=$(head -n 1 "$p/affected_cpus" 2>/dev/null | tr -d '\r')
    printf '%s  gov=%s  cur=%s  scale_max=%s  hw_max=%s  cpus=%s\n' "${p##*/}" "$g" "$cur" "$smx" "$mx" "$cs"
    for d in "$p/$g" "$p/sugov_ext" "$p/schedutil" "$p/sched_pixel"; do
      [ -d "$d" ] || continue
      printf '        tunables: %s  up=%s down=%s\n' "${d}" \
        "$(head -n 1 "$d/up_rate_limit_us" 2>/dev/null | tr -d '\r')" \
        "$(head -n 1 "$d/down_rate_limit_us" 2>/dev/null | tr -d '\r')"
      break
    done
  done

  printf '\n--- cgroup uclamp / cpuset ---\n'
  for base in /dev/cpuctl /dev/cpuctl_ksu; do
    [ -d "$base" ] || continue
    for g in top-app foreground background system-background; do
      d=$base/$g
      [ -d "$d" ] || continue
      printf '%s/%s  min=%s max=%s latency=%s\n' "$base" "$g" \
        "$(head -n 1 "$d/cpu.uclamp.min" 2>/dev/null | tr -d '\r')" \
        "$(head -n 1 "$d/cpu.uclamp.max" 2>/dev/null | tr -d '\r')" \
        "$(head -n 1 "$d/cpu.uclamp.latency_sensitive" 2>/dev/null | tr -d '\r')"
    done
  done
  f=/dev/cpuset/system-background/cpus
  if [ -f "$f" ]; then
    cur=$(head -n 1 "$f" 2>/dev/null | tr -d ' \r')
    printf '/dev/cpuset/system-background/cpus = %s（期望 0-6，收窄会导致下拉卡）\n' "$cur"
  fi

  printf '\n--- 温度与电源 ---\n'
  tr_out=$(temp_report)
  printf 'CPU 口径: %s°C | 全量最高: %s°C | 电池: %s°C | 功率: %s mW\n' \
    "${tr_out%% *}" "${tr_out##* }" "$(batt_temp_c)" "$(batt_power_mw)"

  printf '\n--- GPU ---\n'
  [ -f "$GPUSH" ] && sh "$GPUSH" status

  printf '\n--- PPM 硬锁 ---\n'
  if [ -r /proc/ppm/policy/hard_userlimit_max_cpu_freq ]; then
    cat /proc/ppm/policy/hard_userlimit_max_cpu_freq 2>/dev/null
  else
    printf 'n/a\n'
  fi

  printf '\n--- 刷新率设置 ---\n'
  printf 'user_refresh_rate = %s\n' "$(getg secure user_refresh_rate)"
  printf 'miui_refresh_rate = %s\n' "$(getg secure miui_refresh_rate)"
  printf 'peak_refresh_rate = %s\n' "$(getg system peak_refresh_rate)"
  printf 'min_refresh_rate  = %s\n' "$(getg system min_refresh_rate)"
  printf 'POWER_PERFORMANCE_MODE_OPEN = %s\n' "$(getg system POWER_PERFORMANCE_MODE_OPEN)"
  printf '\n===== 自检结束 =====\n'
}

do_apps() {
  sub=${ARG:-list}
  pkg=$3
  mode=$4
  case "$sub" in
    list)
      [ -f "$APPCFG" ] && grep -vE '^[[:space:]]*(#|$)' "$APPCFG" 2>/dev/null
      ;;
    pkgs)
      pm list packages -3 2>/dev/null | sed 's/^package://' | sort
      ;;
    set)
      [ -z "$pkg" ] && { printf '用法: ctl.sh apps set <pkg> <performance|balanced|powersave>\n'; return 1; }
      printf '%s' "$pkg" | grep -qE '^[A-Za-z0-9._-]+$' || { printf '无效包名: %s\n' "$pkg"; return 1; }
      case "$mode" in
        performance|balanced|powersave) ;;
        *) printf '无效档位: %s\n' "$mode"; return 1 ;;
      esac
      [ -f "$APPCFG" ] || printf '# K70U SmartGov 分应用档位\n' > "$APPCFG"
      awk -F'=' -v p="$pkg" '$1!=p {print}' "$APPCFG" > "$APPCFG.tmp" 2>/dev/null && mv -f "$APPCFG.tmp" "$APPCFG"
      printf '%s=%s\n' "$pkg" "$mode" >> "$APPCFG"
      chmod 0644 "$APPCFG" 2>/dev/null
      printf '%s=%s 已保存\n' "$pkg" "$mode"
      ;;
    del)
      [ -z "$pkg" ] && return 1
      printf '%s' "$pkg" | grep -qE '^[A-Za-z0-9._-]+$' || return 1
      [ -f "$APPCFG" ] || return 0
      awk -F'=' -v p="$pkg" '$1!=p {print}' "$APPCFG" > "$APPCFG.tmp" 2>/dev/null && mv -f "$APPCFG.tmp" "$APPCFG"
      printf '已移除 %s 的独立策略\n' "$pkg"
      ;;
  esac
}

case "$CMD" in
  status)     do_status ;;
  telemetry)  do_telemetry ;;
  doctor)     do_doctor ;;

  gpu)
    shift
    [ -f "$GPUSH" ] || { printf 'gpu.sh 不存在\n'; exit 0; }
    if [ $# -eq 0 ]; then sh "$GPUSH" status; else sh "$GPUSH" "$@"; fi
    ;;

  apps)
    do_apps "$@"
    ;;

  apply)
    [ -f "$RUNDIR/disabled" ] && { printf '模块已停用\n'; exit 0; }
    case "$ARG" in
      auto|boot|'') p=balanced ;;
      *) p=$ARG ;;
    esac
    sh "$TUNE" "$p"
    apply_game_120 "$p"
    apply_refresh "$p"
    ;;

  refresh)
    sh "$TUNE" "$(cur_profile)" >/dev/null 2>&1
    printf '已重新应用当前档位\n'
    ;;

  fence)
    # 性能档围栏：守护每周期调用，顶回 PowerKeeper 压频 + 重申显示刷新率
    perf_fence
    ;;

  settings)
    do_settings
    ;;

  auto|balanced|powersave|performance)
    cfg_set PROFILE "$CMD"
    sh "$TUNE" "$CMD"
    apply_game_120 "$CMD"
    apply_refresh "$CMD"
    printf '配置档位已锁定为: %s\n' "$CMD"
    [ "$CMD" != "auto" ] && printf '注意: 锁定档位后「前台游戏/分应用自动切档」不再生效，需要自动请切回 auto\n'
    ;;

  cycle)
    p=$(cfg_get PROFILE auto)
    case "$p" in
      auto)        nxt=powersave ;;
      powersave)   nxt=balanced ;;
      balanced)    nxt=performance ;;
      performance) nxt=auto ;;
      *)           nxt=auto ;;
    esac
    cfg_set PROFILE "$nxt"
    if [ "$nxt" = "auto" ]; then
      sh "$TUNE" balanced
      apply_game_120 balanced
      apply_refresh balanced
      printf '已切回: auto（场景自动，守护进程会按需调档）\n'
    else
      sh "$TUNE" "$nxt"
      apply_game_120 "$nxt"
      apply_refresh "$nxt"
      printf '已切换档位: %s\n' "$nxt"
    fi
    printf '说明: auto -> powersave -> balanced -> performance -> auto\n'
    printf '当前配置: PROFILE=%s\n' "$nxt"
    ;;

  set)
    key=$ARG
    val=$3
    if [ -z "$key" ] || [ -z "$val" ]; then
      printf '用法: ctl.sh set KEY VALUE\n'
    else
      if cfg_set "$key" "$val"; then
        printf 'OK %s=%s\n' "$key" "$val"
      else
        printf 'ERROR 配置写入失败: %s\n' "$key" >&2
        exit 1
      fi
    fi
    ;;

  config)
    cat "$CFG" 2>/dev/null
    ;;

  reload)
    daemon_stop || exit 1
    sleep 1
    if daemon_start; then
      printf 'OK 配置已重载，场景守护已重启\n'
    else
      printf 'ERROR 场景守护启动失败\n' >&2
      exit 1
    fi
    ;;

  daemon-start)
    daemon_start
    printf '守护进程: %s\n' "$(daemon_running || printf '未启动')"
    ;;

  daemon-stop)
    daemon_stop
    printf '守护进程已停止\n'
    ;;

  daemon-restart)
    daemon_stop
    sleep 1
    daemon_start
    printf '守护进程已重启\n'
    ;;

  restore)
    daemon_stop
    restore_all
    rm -f "$REFRESH_STAMP" "$RUNDIR/gpu.state" 2>/dev/null
    printf '已还原全部内核节点与系统设置\n'
    ;;

  disable)
    daemon_stop
    restore_all
    rm -f "$REFRESH_STAMP" "$RUNDIR/gpu.state" 2>/dev/null
    touch "$RUNDIR/disabled" 2>/dev/null
    printf '模块已停用并还原（不会自动写回；用 enable 恢复）\n'
    ;;

  enable)
    rm -f "$RUNDIR/disabled" "$K70U_ROOT/disable" "$REFRESH_STAMP" 2>/dev/null
    sh "$TUNE" balanced >/dev/null 2>&1
    apply_game_120 balanced
    apply_refresh balanced
    daemon_start
    printf '模块已启用\n'
    ;;

  dumplog)
    # 一键导出诊断日志：日志+状态+配置+温度+频率+进程 打包成单文件，方便发给作者分析
    out=/sdcard/Download/K70U-SmartGov-诊断-$(date +%Y%m%d-%H%M%S).log
    if ! mkdir -p /sdcard/Download 2>/dev/null || ! touch "$out" 2>/dev/null; then
      out=/data/local/tmp/K70U-SmartGov-诊断-$(date +%Y%m%d-%H%M%S).log
    fi
    {
      echo "==================== K70U SmartGov 诊断日志 ===================="
      echo "导出时间: $(date '+%Y-%m-%d %H:%M:%S')  开机: $(cat /proc/uptime 2>/dev/null | cut -d' ' -f1)s"
      echo "----------------------- module.prop -----------------------"
      cat "$K70U_ROOT/module.prop" 2>/dev/null
      echo
      echo "----------------------- 当前状态 -----------------------"
      do_status 2>/dev/null
      echo
      echo "----------------------- 配置 config.cfg -----------------------"
      cat "$RUNDIR/config.cfg" 2>/dev/null
      echo
      echo "----------------------- 分应用策略 -----------------------"
      cat "$APPCFG" 2>/dev/null
      echo "----------------------- 温度传感器（全量，排查隐藏高温） -----------------------"
      for z in /sys/class/thermal/thermal_zone*; do
        [ -r "$z/temp" ] || continue
        printf '%-28s %s\n' "$(cat "$z/type" 2>/dev/null)" "$(cat "$z/temp" 2>/dev/null)"
      done 2>/dev/null
      echo
      echo "----------------------- CPU 频率/governor -----------------------"
      for p in /sys/devices/system/cpu/cpufreq/policy*; do
        [ -d "$p" ] || continue
        printf '%s cur=%s min=%s max=%s gov=%s\n' "${p##*/}" \
          "$(cat "$p/scaling_cur_freq" 2>/dev/null)" \
          "$(cat "$p/scaling_min_freq" 2>/dev/null)" \
          "$(cat "$p/scaling_max_freq" 2>/dev/null)" \
          "$(cat "$p/scaling_governor" 2>/dev/null)"
      done 2>/dev/null
      echo
      echo "----------------------- uclamp / PPM（限频来源定位） -----------------------"
      for cg in /dev/cpuctl/*/cpu.uclamp.max; do
        [ -f "$cg" ] || continue
        d=$(dirname "$cg")
        echo "${d}: max=$(cat "$cg" 2>/dev/null) min=$(cat "$d/cpu.uclamp.min" 2>/dev/null)"
      done 2>/dev/null
      echo "PPM max: $(cat /proc/ppm/policy/hard_userlimit_max_cpu_freq 2>/dev/null || echo n/a)"
      echo
      echo "----------------------- 内存/Swap（排查交换抖动） -----------------------"
      grep -E 'MemTotal|MemFree|MemAvailable|SwapTotal|SwapFree|Cached|Dirty' /proc/meminfo 2>/dev/null
      echo
      echo "----------------------- CPU 占用 TOP15 -----------------------"
      top -b -n 1 -o %CPU -s 15 2>/dev/null | head -25 || ps -A -o PID,PCPU,NAME 2>/dev/null | sort -k2 -rn | head -16
      echo
      echo "----------------------- 电池 -----------------------"
      cat /sys/class/power_supply/battery/capacity /sys/class/power_supply/battery/status /sys/class/power_supply/battery/temp 2>/dev/null
      echo
      echo "==================== 模块日志（近200条） ===================="
      tail -n 200 "$LOG" 2>/dev/null
      echo
      echo "==================== 场景日志（近200条） ===================="
      tail -n 200 "$SLOG" 2>/dev/null
    } > "$out" 2>&1
    chmod 644 "$out" 2>/dev/null
    printf '已导出: %s\n' "$out"
    ;;

  log)
    case "$ARG" in
      scene) tail -n 60 "$SLOG" 2>/dev/null ;;
      *)     tail -n 60 "$LOG" 2>/dev/null ;;
    esac
    ;;

  *)
    printf 'K70U 智能省电流畅调度 v2.0.14\n'
    printf '用法: ctl.sh <command>\n'
    printf '  status              查看完整状态\n'
    printf '  telemetry           输出 JSON 实时遥测\n'
    printf '  doctor              自检：打印本机实际节点/governor/温度口径\n'
    printf '  gpu [set <MHz>|pct <0-100>|release|status]  GPU 限频\n'
    printf '  apps [list|pkgs|set <pkg> <mode>|del <pkg>] 分应用策略\n'
    printf '  cycle               循环切换档位（Action 按钮调用）\n'
    printf '  auto|balanced|powersave|performance   锁定档位\n'
    printf '  apply <profile>     应用档位（不修改配置）\n'
    printf '  set KEY VALUE       修改配置项\n'
    printf '  config              打印当前配置\n'
    printf '  settings            应用动画/扫描设置\n'
    printf '  reload              重载配置并重启守护\n'
    printf '  daemon-start|daemon-stop|daemon-restart\n'
    printf '  restore             还原全部改动\n'
    printf '  enable|disable      启用/停用模块\n'
    printf '  log [scene|module]  查看日志\n'
    printf '  dumplog             导出诊断日志到 /sdcard/Download（发给作者分析）\n'
    ;;
esac
exit 0
