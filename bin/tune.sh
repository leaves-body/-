#!/system/bin/sh
# ==========================================================
#  tune.sh <balanced|powersave|performance|boot>
#  退出封顶时恢复首次写入前快照，避免无条件写硬件最大值覆盖 OEM 当前有效限制。
# ==========================================================
MODDIR=${0%/*}
export K70U_ROOT=$(dirname "$MODDIR")
. "$MODDIR/common.sh"

P=$1
case "$P" in
  balanced|powersave|performance|game_sustain|boot) ;;
  *) P=balanced ;;
esac
[ "$P" = "boot" ] && P=balanced

[ -f "$RUNDIR/disabled" ] && { printf '模块已停用，未写入任何参数\n'; exit 0; }
if ! device_ok; then
  log warn "机型不匹配，跳过全部调参（安全降级）"
  printf '机型不匹配：未写入任何参数\n'
  exit 0
fi

# ---- 簇发现：按 cpuinfo_max_freq 排序 -> EFF(小) BIG(中) PRI(大) ----
CPUBASE=/sys/devices/system/cpu/cpufreq
PLIST=$RUNDIR/policies.tmp
: > "$PLIST" 2>/dev/null
for p in "$CPUBASE"/policy[0-9]*; do
  [ -d "$p" ] || continue
  IFS= read -r f < "$p/cpuinfo_max_freq" 2>/dev/null || continue
  f=${f%%$'\r'*}
  case "$f" in ''|*[!0-9]*) continue ;; esac
  printf '%s %s\n' "$f" "$p" >> "$PLIST"
done
sort -n "$PLIST" > "$PLIST.s" 2>/dev/null && mv -f "$PLIST.s" "$PLIST"

EFF=$(sed -n '1p' "$PLIST" 2>/dev/null | awk '{print $2}')
BIG=$(sed -n '2p' "$PLIST" 2>/dev/null | awk '{print $2}')
PRI=$(tail -n 1 "$PLIST" 2>/dev/null | awk '{print $2}')
[ -z "$BIG" ] && BIG=$EFF
[ -z "$EFF" ] && { log warn "未找到 cpufreq policy，跳过"; exit 0; }

if ! is_on "$(cfg_get PPM_LOCK 1)" && [ -s "$RUNDIR/ppm.saved" ]; then
  ppm_restore
fi

freq_list() {
  tr ' ' '\n' < "$1" 2>/dev/null | grep -E '^[0-9]+$' | sort -n | uniq
}

# cap_pct：按百分比封顶，向下吸附到实际频点（来自 Soc智能限频 的精确算法）
#   pct=100 -> 解除封顶还原原值；pct<100 -> 吸附频点后只降不升
cap_pct() {
  p=$1; pct=$2
  [ "$pct" -ge 100 ] && { release_cap "$p"; return 0; }
  [ "$pct" -le 0 ] && return 0
  IFS= read -r hwmax < "$p/cpuinfo_max_freq" 2>/dev/null || return 0
  hwmax=${hwmax%%$'\r'*}
  case "$hwmax" in ''|*[!0-9]*) return 0 ;; esac
  target=$((hwmax * pct / 100))
  af=$p/scaling_available_frequencies
  if [ -f "$af" ]; then
    best=0
    for f in $(freq_list "$af"); do
      [ "$f" -le "$target" ] && [ "$f" -gt "$best" ] && best=$f
    done
    [ "$best" -gt 0 ] && target=$best
  fi
  IFS= read -r cur < "$p/scaling_max_freq" 2>/dev/null || return 0
  cur=${cur%%$'\r'*}
  case "$cur" in ''|*[!0-9]*) return 0 ;; esac
  [ "$target" -gt "$hwmax" ] && target=$hwmax
  _mkey="cpu.${p##*/}"
  _mine=$(mine_get "$_mkey")
  if [ "$cur" = "$target" ]; then
    # v2.0.14：当前值已等于我方目标时补记 mine，防止重启/重刷后丢失记账导致性能档跳过解锁
    mine_set "$_mkey" "$target"
    return 0
  fi
  # v2.0.12/v2.0.14 让位：当前上限低于我方目标 → 原厂温控/其他模块施加了更严格限制，
  # 只收紧、不放宽，返回 2 通知调用方不得将此低频写入 PPM 硬锁。
  if [ "$cur" -gt 0 ] && [ "$cur" -lt "$target" ]; then
    if [ -n "$_mine" ]; then
      warn_always "CPU 让位: ${p##*/} 当前 $((cur / 1000))MHz < 我方 $((_mine / 1000))MHz，保持原厂限制"
    else
      warn_always "CPU 让位: ${p##*/} 当前 $((cur / 1000))MHz 已低于目标 $((target / 1000))MHz，非我方限制，不放宽"
    fi
    return 2
  fi
  if w "$p/scaling_max_freq" "$target"; then
    mine_set "$_mkey" "$target"
    return 0
  fi
  return 1
}

gov_dir() {
  _p=$1
  IFS= read -r _g < "$_p/scaling_governor" 2>/dev/null || _g=''
  _g=${_g%%$'\r'*}
  for _d in "$_p/$_g" "$_p/sugov_ext" "$_p/schedutil" "$_p/sched_pixel"; do
    [ -n "$_d" ] && [ -d "$_d" ] && { printf '%s' "$_d"; return 0; }
  done
  return 1
}

# release_cap：解除本模块施加的封顶（恢复到硬件上限 cpuinfo_max_freq，不再写回陈旧 backup.tsv）
# 参数: $1=policy路径  $2=1 表示刚才清除了本模块施加的 PPM 锁（允许放行恢复）
release_cap() {
  _p=$1
  _force_ppm=${2:-0}
  _rkey="cpu.${_p##*/}"
  IFS= read -r _rcur < "$_p/scaling_max_freq" 2>/dev/null || _rcur=''
  _rcur=${_rcur%%$'\r'*}
  IFS= read -r _rhw < "$_p/cpuinfo_max_freq" 2>/dev/null || _rhw=''
  _rhw=${_rhw%%$'\r'*}
  _rmine=$(mine_get "$_rkey")
  if [ -n "$_rmine" ] && [ -n "$_rcur" ]; then
    case "$_rcur" in *[!0-9]*) ;; *)
      if [ "$_rcur" -gt 0 ] && [ "$_rcur" -lt "$_rmine" ]; then
        warn_always "放宽让位: ${_p##*/} 当前 $((_rcur / 1000))MHz 低于我方记录，原厂限制优先"
        mine_del "$_rkey"
        return 0
      fi
      ;;
    esac
  elif [ -z "$_rmine" ] && [ "$_force_ppm" != "1" ] && [ -n "$_rcur" ]; then
    # 无我方记录且未清除我方 PPM 锁 → 非本模块设置，不解除
    case "$_rcur:$_rhw" in *[!0-9:]*) ;; *)
      if [ -n "$_rhw" ] && [ "$_rcur" -gt 0 ] && [ "$_rcur" -lt "$_rhw" ]; then
        warn_always "放宽跳过: ${_p##*/} 存在非我方限制 $((_rcur / 1000))MHz，保持不动"
        return 0
      fi
      ;;
    esac
  fi
  # v2.0.14 修复：确认是本模块限频后直接释放至 cpuinfo_max_freq（与 gpu.sh 满血释放同源）。
  # 旧版恢复 backup.tsv 若抓到开机/温控/旧版残血值（如 1600/1500/600MHz），切性能档反而压死 CPU。
  # 若原厂温控在 userspace 施加了更低上限，上方 _rcur < _rmine 已让位；内核态温控由 FREQ_QOS 独立保障。
  case "$_rhw" in ''|*[!0-9]*) mine_del "$_rkey"; return 0 ;; esac
  w "$_p/scaling_max_freq" "$_rhw"
  mine_del "$_rkey"
  return 0
}

# 兼容旧接口
uncap_freq() { release_cap "$1"; }

# ---- 1. CPU：分簇 rate limit（仅省电档）+ 软性频率封顶 ----
apply_pol() {
  p=$1
  role=$2
  # 百分比封顶（天玑9300+ 全大核实测调校，来自 Soc 能效曲线数据）
  # v2.0.7 流畅度回调：v2.0.6 封顶太狠（BIG 55%/PRI 50%），打字键盘都卡——
  # 输入弹字、自动补全都是突发负载，1.5GHz 吃不住。回调到中间值：
  # 比 v2.0.5 省电（仍收 8-35%），比 v2.0.6 流畅（多留 300-500MHz 余量）。
  case "$P:$role" in
    game_sustain:eff)   PCT=$(num "$(cfg_get GAME_SUSTAIN_LITTLE_PCT 100)") ;;
    game_sustain:big)   PCT=$(num "$(cfg_get GAME_SUSTAIN_MID_PCT 90)") ;;
    game_sustain:prime) PCT=$(num "$(cfg_get GAME_SUSTAIN_BIG_PCT 85)") ;;
    balanced:eff)     PCT=$(num "$(cfg_get BAL_PCT_LITTLE 92)") ;;
    balanced:big)     PCT=$(num "$(cfg_get BAL_PCT_MID 65)") ;;
    balanced:prime)   PCT=$(num "$(cfg_get BAL_PCT_BIG 60)") ;;
    powersave:eff)    PCT=$(num "$(cfg_get POW_PCT_LITTLE 92)") ;;
    powersave:big)    PCT=$(num "$(cfg_get POW_PCT_MID 55)") ;;
    powersave:prime)  PCT=$(num "$(cfg_get POW_PCT_BIG 50)") ;;
    *)                PCT=100 ;;
  esac

  d=$(gov_dir "$p")
  if [ -n "$d" ]; then
    up=$d/up_rate_limit_us
    down=$d/down_rate_limit_us
    if [ "$P" = "powersave" ]; then
      target=$(num "$(cfg_get POWERSAVE_UP_RATE_US 0)")
      if [ "$target" -gt 0 ] && [ -f "$up" ]; then
        node_backup "$up"
        IFS= read -r cur_up < "$up" 2>/dev/null || cur_up=''
        cur_up=${cur_up%%$'\r'*}
        if [ "$cur_up" != "$target" ]; then
          printf '%s\n' "$target" > "$up" 2>/dev/null
          IFS= read -r got < "$up" 2>/dev/null || got=''
          got=${got%%$'\r'*}
          if [ "$got" != "$target" ]; then
            log warn "rate limit 回读不符(写 $target 读 $got)，还原原值"
            rw "$up"
          else
            log set "$up = $target"
          fi
        fi
      elif [ -f "$up" ]; then
        # 0 = 不限速升频：还原备份值，清除旧版 8000us 限速残留（限速拖慢升频反而掉帧更耗电）
        rw "$up"
      fi
    else
      [ -f "$up" ] && rw "$up"
    fi
    [ -f "$down" ] && rw "$down"
    [ -f "$d/rate_limit_us" ] && rw "$d/rate_limit_us"
  fi

  case "$role" in
    eff)   cidx=0 ;;
    big)   cidx=1 ;;
    prime) cidx=2 ;;
    *)     cidx=0 ;;
  esac

  if [ "$PCT" -lt 100 ]; then
    if cap_pct "$p" "$PCT"; then
      # v2.0.14 修复：仅在 cap_pct 实际施加了我方限频时才叠加 PPM 第二道锁，
      # 且写入我方记录值 _pm，绝不把让位看到的原厂瞬时低频（如 600MHz）焊死进 PPM！
      if is_on "$(cfg_get PPM_LOCK 1)"; then
        _pm=$(mine_get "cpu.${p##*/}")
        case "$_pm" in ''|*[!0-9]*) ;; *)
          ppm_backup
          ppm_set_max "$cidx" "$_pm"
          mine_set "ppm.$cidx" "$_pm"
          ;;
        esac
      fi
    else
      # cap_pct 让位或未写入：若之前我方在该簇加过 PPM 锁，主动解除以免阻挡原厂恢复
      if is_on "$(cfg_get PPM_LOCK 1)" && mine_get "ppm.$cidx" >/dev/null 2>&1; then
        ppm_clear_max "$cidx"
        mine_del "ppm.$cidx"
      fi
    fi
  else
    # v2.0.14 修复：必须先解除 MTK PPM 硬锁，再恢复 scaling_max_freq！
    # 旧版顺序相反，导致写入的高频被 PPM 截断且 mine 被删，性能档永久锁死在旧限频值。
    _had_ppm=0
    if is_on "$(cfg_get PPM_LOCK 1)"; then
      mine_get "ppm.$cidx" >/dev/null 2>&1 && _had_ppm=1
      ppm_clear_max "$cidx"
      mine_del "ppm.$cidx"
    fi
    release_cap "$p" "$_had_ppm"
  fi
}

apply_pol "$EFF" eff
[ "$BIG" != "$EFF" ] && apply_pol "$BIG" big
[ "$PRI" != "$BIG" ] && [ "$PRI" != "$EFF" ] && apply_pol "$PRI" prime

# A720 硬下限保护（来自 Soc 实测数据：0.641W 极省，绝不压破 1400MHz）
# v2.0.5 修复：必须在 apply_pol 之后执行——旧版放在前面会被 cap_pct 写入的
# 更低值覆盖，地板形同虚设（改 POW_PCT_LITTLE<70 必触发）
FLOOR=$(num "$(cfg_get CPU_FLOOR_MHZ 1400)")
if [ "$FLOOR" -gt 0 ] && [ "$P" != "performance" ] && [ -d "$EFF" ]; then
  IFS= read -r mx < "$EFF/scaling_max_freq" 2>/dev/null || mx=0
  mx=${mx%%$'\r'*}
  case "$mx" in ''|*[!0-9]*) mx=0 ;; esac
  if [ "$mx" -gt 0 ] && [ "$mx" -lt $((FLOOR * 1000)) ]; then
    # v2.0.12：地板属于「抬高」，若该值是原厂温控压下来的（非我方地板），不顶掉
    _fmine=$(mine_get "floor.${EFF##*/}")
    if [ -z "$_fmine" ] || [ "$mx" -lt "$_fmine" ]; then
      warn_always "A720 地板让位: ${EFF##*/} 当前 $((mx / 1000))MHz 低于地板 ${FLOOR}MHz，原厂限制优先"
    else
      # 先同步 PPM 再抬高 scaling_max_freq，防止被旧 PPM 值截断
      if is_on "$(cfg_get PPM_LOCK 1)"; then
        ppm_set_max 0 "$((FLOOR * 1000))"
        mine_set "ppm.0" "$((FLOOR * 1000))"
      fi
      w "$EFF/scaling_max_freq" "$((FLOOR * 1000))"
      mine_set "floor.${EFF##*/}" "$((FLOOR * 1000))"
      mine_set "cpu.${EFF##*/}" "$((FLOOR * 1000))"
      log set "A720 floor: ${EFF##*/} -> ${FLOOR}MHz"
    fi
  fi
fi

# ---- 2. Scheduler / cgroup ----
case "$P" in
  # uclamp 分级控功耗（v2.0.7 流畅度回调）：
  #   system-background 限 SBMAX 防系统服务满血跑
  #   background 限 BMAX 防后台霸占大核
  #   top-app 用 TMIN/LAT=1 保 UI 响应 + race-to-idle
  #   v2.0.7: TMIN 10->28——打字键盘卡的主因，uclamp.min=10 让调度器
  #   觉得前台"不需要性能"，弹字/补全都拿不到足够算力。28 保证输入秒响应。
  # v2.0.14 修复：GKI 6.1 cpu.uclamp.max 为 0-100 百分比标度或 max，旧版写 500 会 EINVAL 失败，
  # 导致性能档 background/system-background 残留省电档 80 限流。
  game_sustain) TMIN=48; BMAX=60;  BOOST=5;  LAT=1; SBMAX=80 ;;
  balanced)     TMIN=28; BMAX=50;  BOOST=0;  LAT=1; SBMAX=75 ;;
  powersave)    TMIN=0;  BMAX=35;  BOOST=0;  LAT=0; SBMAX=55 ;;
  performance)  TMIN=64; BMAX=max; BOOST=15; LAT=1; SBMAX=max ;;
esac

for base in /dev/cpuctl /dev/cpuctl_ksu; do
  [ -d "$base" ] || continue
  for g in top-app foreground background system-background; do
    d=$base/$g
    [ -d "$d" ] || continue
    case "$g" in
      top-app)
        [ -f "$d/cpu.uclamp.max" ] && w "$d/cpu.uclamp.max" max
        [ -f "$d/cpu.uclamp.min" ] && w "$d/cpu.uclamp.min" "$TMIN"
        [ -f "$d/cpu.uclamp.latency_sensitive" ] && w "$d/cpu.uclamp.latency_sensitive" "$LAT"
        ;;
      foreground)
        [ -f "$d/cpu.uclamp.max" ] && w "$d/cpu.uclamp.max" max
        ;;
      background)
        [ -f "$d/cpu.uclamp.min" ] && w "$d/cpu.uclamp.min" 0
        [ -f "$d/cpu.uclamp.max" ] && w "$d/cpu.uclamp.max" "$BMAX"
        ;;
      system-background)
        [ -f "$d/cpu.uclamp.max" ] && w "$d/cpu.uclamp.max" "$SBMAX"
        [ -f "$d/cpu.uclamp.min" ] && w "$d/cpu.uclamp.min" 0
        ;;
    esac
  done
done

for base in /dev/stune /dev/stune_ksu; do
  [ -d "$base" ] || continue
  for g in top-app foreground background; do
    d=$base/$g
    [ -d "$d" ] || continue
    [ -f "$d/schedtune.boost" ] && w "$d/schedtune.boost" "$BOOST"
    [ -f "$d/schedtune.prefer_idle" ] && w "$d/schedtune.prefer_idle" 0
  done
done

apply_cpuset() {
  IFS= read -r eff_cpus < "$EFF/related_cpus" 2>/dev/null || eff_cpus=''
  eff_cpus=${eff_cpus%%$'\r'*}
  [ -z "$eff_cpus" ] && { IFS= read -r eff_cpus < "$EFF/affected_cpus" 2>/dev/null || eff_cpus=''; eff_cpus=${eff_cpus%%$'\r'*}; }
  printf '%s' "$eff_cpus" | grep -qE '^[0-9 -]+$' || return 0
  [ -z "$eff_cpus" ] && return 0
  set -- $eff_cpus
  first=$1; last=$1; cnt=0
  for c in "$@"; do last=$c; cnt=$((cnt + 1)); done
  if [ "$cnt" -eq 1 ]; then range="$first"; else range="$first-$last"; fi

  for g in background system-background restricted; do
    f=/dev/cpuset/$g/cpus
    [ -f "$f" ] || continue
    case "$g" in
      background)
        if [ "$P" = "performance" ] || [ "$P" = "game_sustain" ]; then rw "$f"; else w "$f" "$range"; fi
        ;;
      system-background)
        dflt=$(cfg_get CPUSET_SYSBG "0-6")
        IFS= read -r cur < "$f" 2>/dev/null || cur=''
        cur=$(printf '%s' "$cur" | tr -d ' \r')
        if [ "$P" = "performance" ] || [ "$P" = "game_sustain" ]; then
          rw "$f"
        elif [ "$cur" != "$dflt" ]; then
          node_backup_force "$f" "$dflt"
          w "$f" "$dflt"
        else
          [ "$(node_orig "$f")" = "$dflt" ] || node_backup_force "$f" "$dflt"
        fi
        ;;
      *)
        rw "$f"
        ;;
    esac
  done
}
apply_cpuset

# ---- 3. Memory / writeback ----
case "$P" in
  game_sustain) SW=100; DWB=1500; DE=3000; VFS=100; RA=128 ;;
  balanced)    SW=100; DWB=1500; DE=3000; VFS=100; RA=128 ;;
  powersave)   SW=80;  DWB=3000; DE=6000; VFS=120; RA=64 ;;
  performance) SW=100; DWB=500;  DE=1500; VFS=80;  RA=256 ;;
esac
w /proc/sys/vm/swappiness "$SW"
w /proc/sys/vm/dirty_writeback_centisecs "$DWB"
w /proc/sys/vm/dirty_expire_centisecs "$DE"
w /proc/sys/vm/vfs_cache_pressure "$VFS"

# ---- 4. Storage / network ----
for q in /sys/block/*/queue; do
  b=${q%/queue}
  b=${b##*/}
  case "$b" in loop*|ram*|zram*|dm-*) continue ;; esac
  [ -f "$q/add_random" ] && w "$q/add_random" 0
  [ -f "$q/read_ahead_kb" ] && w "$q/read_ahead_kb" "$RA"
done
w /proc/sys/net/ipv4/tcp_moderate_rcvbuf 1
if [ "$P" = "powersave" ]; then
  w /proc/sys/net/ipv4/tcp_rmem "4096 65536 2097152"
  w /proc/sys/net/ipv4/tcp_wmem "4096 16384 1048576"
else
  w /proc/sys/net/ipv4/tcp_rmem "4096 87380 6291456"
  w /proc/sys/net/ipv4/tcp_wmem "4096 65536 4194304"
fi

# ---- 5. GPU：仅省电档限频，均衡/性能档快速解除 ----
GPUSH="$MODDIR/gpu.sh"
if [ -f "$GPUSH" ]; then
  if ! sh "$GPUSH" apply "$P" >/dev/null 2>&1; then
    log warn "GPU 档位应用失败: profile=$P；未将失败误报为成功"
  fi
fi

printf '%s\n' "$P" > "$STATE" 2>/dev/null
log profile "applied $P (eff=$EFF big=$BIG prime=$PRI)"
printf '已应用档位: %s | 簇: %s / %s / %s\n' "$P" "${EFF##*/}" "${BIG##*/}" "${PRI##*/}"
exit 0
