#!/system/bin/sh
# ==========================================================
#  gpu.sh - GPU 限频（K70U / MT6989 / Mali-G720）
#  优化：快速解锁路径（未锁定时零写入）、移除阻塞式 sleep 1
# ==========================================================
MODDIR=${0%/*}
export K70U_ROOT=$(dirname "$MODDIR")
. "$MODDIR/common.sh"

GPUV2_DIR=/proc/gpufreqv2
GPUV1_DIR=/proc/gpufreq
GED_UPBOUND=/sys/module/ged/parameters/gpu_cust_upbound_freq
GUI=$RUNDIR/gpu.state

gpu_devfreq_dir() {
  for d in /sys/class/devfreq/*; do
    [ -d "$d" ] || continue
    IFS= read -r n < "$d/name" 2>/dev/null || n=''
    case "${d##*/} $n" in
      *[Gg][Pp][Uu]*|*[Mm][Aa][Ll][Ii]*) printf '%s' "$d"; return 0 ;;
    esac
  done
  return 1
}

gpu_opp_mhz() {
  d=$(gpu_devfreq_dir)
  if [ -n "$d" ] && [ -f "$d/available_frequencies" ]; then
    out=$(tr ' ' '\n' < "$d/available_frequencies" 2>/dev/null | grep -E '^[0-9]+$' | \
      while read -r h; do
        case "$h" in *[!0-9]*) continue ;; esac
        if [ "$h" -gt 10000000 ]; then printf '%s\n' $((h / 1000000)); elif [ "$h" -gt 10000 ]; then printf '%s\n' $((h / 1000)); else printf '%s\n' "$h"; fi
      done | sort -n | uniq)
    [ -n "$out" ] && { printf '%s\n' "$out"; return 0; }
  fi
  for f in "$GPUV2_DIR/gpu_avail_opp_table" "$GPUV2_DIR/gpu_working_opp_table" \
           "$GPUV2_DIR/gpufreq_status" "$GPUV1_DIR/gpufreq_opp_dump"; do
    [ -f "$f" ] || continue
    out=$(grep -oE '[0-9]+[[:space:]]*MHz' "$f" 2>/dev/null | sed 's/[^0-9]//g' | sort -n | uniq)
    [ -n "$out" ] && { printf '%s\n' "$out"; return 0; }
    out=$(grep -oE '[0-9]{6,7}[[:space:]]*(kHz|KHz|khz)' "$f" 2>/dev/null | sed 's/[^0-9]//g' | \
      while read -r k; do printf '%s\n' $((k / 1000)); done | sort -n | uniq)
    [ -n "$out" ] && { printf '%s\n' "$out"; return 0; }
  done
  return 1
}

gpu_cur_mhz() {
  f="$GPUV2_DIR/gpufreq_status"
  if [ -f "$f" ]; then
    v=$(grep -m1 'GPU.*OPP' "$f" 2>/dev/null | grep -oE 'Freq:[[:space:]]*[0-9]+' | grep -oE '[0-9]+')
    [ -n "$v" ] && { printf '%s' $((v / 1000)); return 0; }
  fi
  d=$(gpu_devfreq_dir)
  if [ -n "$d" ] && [ -r "$d/cur_freq" ]; then
    IFS= read -r h < "$d/cur_freq" 2>/dev/null || h=''
    h=${h%%$'\r'*}
    case "$h" in
      ''|*[!0-9]*) ;;
      *) if [ "$h" -gt 10000000 ]; then printf '%s' $((h / 1000000)); elif [ "$h" -gt 10000 ]; then printf '%s' $((h / 1000)); else printf '%s' "$h"; fi; return 0 ;;
    esac
  fi
  return 1
}

snap_mhz() {
  want=$1
  tbl=$2
  printf '%s\n' "$tbl" | awk -v w="$want" '
    BEGIN { best = ""; low = "" }
    {
      v = $1 + 0
      if (low == "" || v < low) low = v
      if (v <= w + 0 && (best == "" || v > best)) best = v
    }
    END {
      if (best != "") print best
      else if (low != "") print low
    }'
}

opp_index_of() {
  val=$1
  tbl=$2
  printf '%s\n' "$tbl" | awk -v v="$val" '
    { if ($1 + 0 == v + 0) { print NR - 1; exit } }'
}

# A: devfreq max_freq（直接回读，无需 sleep 1 阻塞）
gpu_lock_devfreq() {
  target_mhz=$1
  d=$(gpu_devfreq_dir)
  [ -n "$d" ] || return 1
  [ -f "$d/max_freq" ] || return 1
  hz=$((target_mhz * 1000000))
  IFS= read -r cur < "$d/max_freq" 2>/dev/null || cur=''
  cur=${cur%%$'\r'*}
  if [ "$cur" = "$hz" ]; then
    printf '%s' "devfreq:${d##*/}"
    return 0
  fi
  w "$d/max_freq" "$hz" || return 1
  IFS= read -r cur < "$d/max_freq" 2>/dev/null || cur=''
  cur=${cur%%$'\r'*}
  [ "$cur" = "$hz" ] && { printf '%s' "devfreq:${d##*/}"; return 0; }
  return 1
}

# B: MTK GED gpu_cust_upbound_freq (kHz)
gpu_lock_ged() {
  target_mhz=$1
  [ -f "$GED_UPBOUND" ] || return 1
  khz=$((target_mhz * 1000))
  w "$GED_UPBOUND" "$khz" || return 1
  IFS= read -r got < "$GED_UPBOUND" 2>/dev/null || got=''
  got=${got%%$'\r'*}
  [ "$got" = "$khz" ] && { printf '%s' "ged"; return 0; }
  return 1
}

# C: gpufreqv2/fix_target_opp_index
gpu_lock_v2() {
  target_mhz=$1
  tbl=$2
  f="$GPUV2_DIR/fix_target_opp_index"
  [ -f "$f" ] || return 1
  asc=$(opp_index_of "$target_mhz" "$tbl")
  [ -z "$asc" ] && return 1
  n=$(printf '%s\n' "$tbl" | wc -l)
  desc=$((n - 1 - asc))
  for idx in "$desc" "$asc"; do
    cur=$(head -n 1 "$f" 2>/dev/null | grep -oE '[0-9]+/[0-9]+')
    if [ "$cur" = "$idx/$idx" ]; then
      printf '%s' "v2:$idx"; return 0
    fi
    w "$f" "$idx/$idx" || continue
    got=$(head -n 1 "$f" 2>/dev/null | grep -oE '[0-9]+/[0-9]+')
    [ "$got" = "$idx/$idx" ] && { printf '%s' "v2:$idx"; return 0; }
  done
  return 1
}

# D: gpufreqv2/fix_target_freq
gpu_lock_v2_freq() {
  target_mhz=$1
  f="$GPUV2_DIR/fix_target_freq"
  [ -f "$f" ] || return 1
  w "$f" "$target_mhz" || return 1
  # 与其他后端保持一致：必须回读确认，不能仅凭写命令未报错就宣称生效。
  IFS= read -r got < "$f" 2>/dev/null || got=''
  got=${got%%$'\r'*}
  case "$got" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$got" = "$target_mhz" ] || return 1
  printf '%s' "v2freq"
  return 0
}

# E: 老 MTK /proc/gpufreq/gpufreq_opp_freq（kHz）
gpu_lock_v1() {
  target_mhz=$1
  f="$GPUV1_DIR/gpufreq_opp_freq"
  [ -f "$f" ] || return 1
  w "$f" "$((target_mhz * 1000))" || return 1
  printf '%s' "v1khz"
  return 0
}

gpu_release() {
  [ -f "$GUI" ] || return 0
  ok=0
  # 满血上限 = OPP 表最高频（MHz）
  tbl=$(gpu_opp_mhz)
  top=''
  [ -n "$tbl" ] && top=$(printf '%s\n' "$tbl" | tail -n 1)
  case "$top" in ''|*[!0-9]*) top='' ;; esac
  if [ -f "$GPUV2_DIR/fix_target_opp_index" ]; then
    printf '%s\n' "-1/-1" > "$GPUV2_DIR/fix_target_opp_index" 2>/dev/null && ok=1
  fi
  for f in "$GPUV2_DIR/fix_target_freq" "$GPUV1_DIR/gpufreq_opp_freq"; do
    [ -f "$f" ] || continue
    printf '%s\n' "-1" > "$f" 2>/dev/null && ok=1
    log gpu "release $f"
  done
  if [ -f "$GED_UPBOUND" ]; then
    if [ -n "$top" ]; then
      w "$GED_UPBOUND" $((top * 1000)) 2>/dev/null && ok=1
    else
      rw "$GED_UPBOUND" 2>/dev/null && ok=1
    fi
  fi
  d=$(gpu_devfreq_dir)
  if [ -n "$d" ] && [ -f "$d/max_freq" ]; then
    # v2.0.13 修复：解除锁定 = 写 OPP 表最高频（真·满血），绝不能 rw 还原陈旧备份。
    # 备份常抓到 572MHz 之类的开机默认值——性能档一进游戏就把 GPU 压到半血，
    # 比均衡档还低，游戏只能锁 60 帧（实测教训）。
    if [ -n "$top" ]; then
      w "$d/max_freq" $((top * 1000000)) 2>/dev/null && ok=1
    else
      rw "$d/max_freq" 2>/dev/null && ok=1
    fi
  fi
  rm -f "$GUI" 2>/dev/null
  [ "$ok" = "1" ] && printf 'GPU 锁定已解除，满血 %sMHz，交回内核调度\n' "${top:-原值}"
  return 0
}

gpu_apply_max() {
  want=$(num "$1")
  [ "$want" -le 0 ] && { gpu_release; return 0; }
  tbl=$(gpu_opp_mhz)
  if [ -z "$tbl" ]; then
    log warn "GPU: 探测不到 OPP 表，未写入"
    printf 'GPU: 探测不到可用频率表，未写入任何参数\n'
    return 1
  fi
  pick=$(snap_mhz "$want" "$tbl")
  case "$pick" in ''|*[!0-9]*) return 1 ;; esac
  for fn in gpu_lock_devfreq gpu_lock_ged gpu_lock_v2 gpu_lock_v2_freq gpu_lock_v1; do
    res=$($fn "$pick" "$tbl")
    if [ -n "$res" ]; then
      printf 'gpu_max=%s\nbackend=%s\nrequested=%s\nupdated=%s\n' \
        "$pick" "$res" "$want" "$(date '+%m-%d %H:%M:%S')" > "$GUI" 2>/dev/null
      log profile "GPU 上限 ${pick}MHz（请求 ${want}，后端 ${res}）"
      printf 'GPU 上限: %s MHz（请求 %s，后端 %s）\n' "$pick" "$want" "$res"
      return 0
    fi
  done
  printf 'GPU: 所有后端均写入失败，未生效\n'
  return 1
}

pct_to_mhz() {
  pct=$(num "$1")
  [ "$pct" -lt 0 ] && pct=0
  [ "$pct" -gt 100 ] && pct=100
  tbl=$(gpu_opp_mhz)
  [ -z "$tbl" ] && return 1
  n=$(printf '%s\n' "$tbl" | wc -l)
  [ "$n" -lt 1 ] && return 1
  idx=$(( (pct * (n - 1) + 50) / 100 ))
  [ "$idx" -lt 0 ] && idx=0
  [ "$idx" -gt $((n - 1)) ] && idx=$((n - 1))
  printf '%s\n' "$tbl" | sed -n "$((idx + 1))p"
}

gpu_apply_profile() {
  p=$1
  is_on "$(cfg_get GPU_CTRL 1)" || return 0
  case "$p" in
    game_sustain)
      pct=$(num "$(cfg_get GAME_SUSTAIN_GPU_PCT 90)")
      if [ "$pct" -le 0 ] || [ "$pct" -ge 100 ]; then gpu_release; return $?; fi
      m=$(pct_to_mhz "$pct")
      case "$m" in ''|*[!0-9]*) gpu_release; return $? ;; esac
      gpu_apply_max "$m"; return $?
      ;;
    performance)
      g=$(num "$(cfg_get GPU_GAME_MAX_MHZ 0)")
      if [ "$g" -gt 0 ]; then gpu_apply_max "$g"; return $?; else gpu_release; return $?; fi
      ;;
    balanced)
      pct=$(num "$(cfg_get GPU_BALANCED_PCT 85)")
      if [ "$pct" -le 0 ] || [ "$pct" -ge 100 ]; then gpu_release; return $?; fi
      m=$(pct_to_mhz "$pct")
      case "$m" in ''|*[!0-9]*) gpu_release; return $? ;; esac
      gpu_apply_max "$m"; return $?
      ;;
    powersave)
      pct=$(num "$(cfg_get GPU_POWERSAVE_PCT 55)")
      if [ "$pct" -le 0 ] || [ "$pct" -ge 100 ]; then gpu_release; return $?; fi
      m=$(pct_to_mhz "$pct")
      case "$m" in ''|*[!0-9]*) gpu_release; return $? ;; esac
      gpu_apply_max "$m"; return $?
      ;;
    *)
      gpu_release; return $?
      ;;
  esac
}

do_status() {
  printf '===== GPU 限频 =====\n'
  d=$(gpu_devfreq_dir)
  printf 'devfreq 目录 : %s\n' "${d:-未探测到}"
  [ -n "$d" ] && printf 'governor      : %s\n' "$(head -n 1 "$d/governor" 2>/dev/null | tr -d '\r')"
  [ -f "$GED_UPBOUND" ] && printf 'GED 上限节点  : %s kHz\n' "$(head -n 1 "$GED_UPBOUND" 2>/dev/null | tr -d '\r')"
  printf '当前频率      : %s MHz\n' "$(gpu_cur_mhz 2>/dev/null || printf '读取失败')"
  printf '可用频率(MHz) : '
  tbl=$(gpu_opp_mhz)
  if [ -n "$tbl" ]; then
    printf '%s\n' "$tbl" | tr '\n' ' '
    printf '\n档数          : %s\n' "$(printf '%s\n' "$tbl" | wc -l)"
  else
    printf '未探测到\n'
  fi
  printf '控制开关      : GPU_CTRL=%s | 省电档: %s%% | 游戏上限: %s MHz\n' \
    "$(cfg_get GPU_CTRL 1)" "$(cfg_get GPU_POWERSAVE_PCT 55)" "$(cfg_get GPU_GAME_MAX_MHZ 0)"
  if [ -f "$GUI" ]; then
    printf -- '--- 最近一次落锁 ---\n'
    cat "$GUI" 2>/dev/null
  else
    printf '当前状态      : 未锁定\n'
  fi
  printf '===================\n'
}

CMD=${1:-status}
case "$CMD" in

  ref)
    # v2.0.12：动态参考频率（最大可用档），供遥测算百分比，替代硬编码 1300
    _rmx=0
    for _rf in $(gpu_opp_mhz 2>/dev/null); do
      case "$_rf" in ''|*[!0-9]*) continue ;; esac
      [ "$_rf" -gt "$_rmx" ] && _rmx=$_rf
    done
    printf '%s\n' "$_rmx"
    ;;
  status)  do_status ;;
  set)     gpu_apply_max "$2" ;;
  pct)
    p_val=$(num "$2")
    if [ "$p_val" -le 0 ] || [ "$p_val" -ge 100 ]; then
      printf 'manual\n' > "$GUI" 2>/dev/null
      gpu_release
    else
      m=$(pct_to_mhz "$p_val")
      case "$m" in ''|*[!0-9]*) printf 'GPU: 百分比换算失败\n' ;; *) gpu_apply_max "$m" ;; esac
    fi
    ;;
  apply)   gpu_apply_profile "$2" ;;
  release)
    # 手动 release 强制清理所有节点
    printf 'manual\n' > "$GUI" 2>/dev/null
    gpu_release
    ;;
  *)
    printf 'GPU 限频\n'
    printf '  gpu.sh status          查看后端与 OPP 表\n'
    printf '  gpu.sh set <MHz>       锁定上限（自动吸附最近档）\n'
    printf '  gpu.sh pct <0-100>     按百分比取档\n'
    printf '  gpu.sh apply <profile> 按场景档位应用\n'
    printf '  gpu.sh release         解除全部锁定\n'
    ;;
esac
exit 0
