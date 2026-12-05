#!/system/bin/sh
# ==========================================================
#  common.sh - 公共函数库（被 source，不直接执行）
#  优化：全程优先使用 shell 内建 read / case，大幅减少 fork 开销
# ==========================================================
: "${K70U_ROOT:=/data/adb/modules/k70u_smartgov}"

RUNDIR=/data/adb/k70u_smartgov
CFG=$RUNDIR/config.cfg
APPCFG=$RUNDIR/app_profiles.cfg
BAK=$RUNDIR/backup.tsv
SBAK=$RUNDIR/settings.bak
LOG=$RUNDIR/log/module.log
SLOG=$RUNDIR/log/scene.log
STATE=$RUNDIR/state
SCENE=$RUNDIR/scene
PIDF=$RUNDIR/scened.pid
mkdir -p "$RUNDIR/log" 2>/dev/null
[ -f "$CFG" ] || cp "$K70U_ROOT/config.cfg" "$CFG" 2>/dev/null
[ -f "$APPCFG" ] || printf '# K70U SmartGov 分应用档位配置 (包名=performance|balanced|powersave)\n' > "$APPCFG" 2>/dev/null

# 内建快速读首行（零 fork）
read1() {
  [ -r "$1" ] || return 1
  IFS= read -r _r1 < "$1" 2>/dev/null || [ -n "$_r1" ] || return 1
  _r1=${_r1%%$'\r'*}
  printf '%s' "$_r1"
}

# ---------- config ----------
cfg_load() {
  [ -f "$CFG" ] || return 1
  while IFS= read -r _line || [ -n "$_line" ]; do
    _line=${_line%%$'\r'*}
    case "$_line" in
      ''|'#'*) continue ;;
      *=*)
        _k=${_line%%=*}
        _k=$(printf '%s' "$_k" | tr -d ' \t')
        case "$_k" in
          [A-Z]*)
            case "$_k" in
              *[!A-Z0-9_]*) continue ;;
            esac
            _v=${_line#*=}
            export "$_k=$_v"
            ;;
        esac
        ;;
    esac
  done < "$CFG"
  return 0
}
cfg_load

cfg_get() {
  eval "v=\${$1:-}"
  if [ -n "$v" ]; then printf '%s' "$v"; else printf '%s' "$2"; fi
}

cfg_set() {
  k=$1
  raw=${2-}
  case "$k" in
    PROFILE|SCENE_ENABLE|NIGHT_ENABLE|NIGHT_START|NIGHT_END|LOW_BATTERY|CHARGE_PROFILE|SCREEN_OFF_POWERSAVE|SCREEN_OFF_MAINT|GAME_BOOST|GAME_STICKY_S|GAME_PKGS|THERMAL_GUARD_C|HARD_THERMAL_C|HARD_THERMAL_GAME_C|HARD_THERMAL_ALL_C|CHG_THERMAL_C|BAL_PCT_BIG|BAL_PCT_MID|BAL_PCT_LITTLE|POW_PCT_BIG|POW_PCT_MID|POW_PCT_LITTLE|CPU_FLOOR_MHZ|PPM_LOCK|POWERSAVE_UP_RATE_US|GAME_UNLOCK_120|GAME_SUPPRESS_JOYOSE|GAME_REFRESH_HZ|PERF_LOCK_HZ|REFRESH_ENABLE|REFRESH_POWERSAVE_HZ|ANIM_SCALE|SCAN_TWEAK|LOG_ENABLE|POLL_SCREEN_ON|POLL_SCREEN_OFF|CPUSET_SYSBG|REAPPLY_TICKS|GAME_SUSTAIN_ENABLE|GAME_SUSTAIN_BIG_PCT|GAME_SUSTAIN_MID_PCT|GAME_SUSTAIN_LITTLE_PCT|GAME_SUSTAIN_GPU_PCT|GPU_CTRL|GPU_POWERSAVE_PCT|GPU_BALANCED_PCT|GPU_GAME_MAX_MHZ) ;;
    *) log warn "拒绝未知配置键: $k"; return 1 ;;
  esac
  # 配置值不允许换行、等号、Shell 元字符或空白，避免写入损坏/命令注入。
  case "$raw" in *[!A-Za-z0-9_.,:/+-]*) log warn "拒绝非法配置值: $k"; return 1 ;; esac
  v=$raw
  [ -n "$v" ] || { log warn "拒绝空配置值: $k"; return 1; }

  mkdir -p "$RUNDIR" 2>/dev/null || return 1
  lock="$RUNDIR/config.lock"
  tries=0
  while ! mkdir "$lock" 2>/dev/null; do
    tries=$((tries + 1))
    [ "$tries" -ge 30 ] && { log warn "配置写入锁超时: $k"; return 1; }
    sleep 0.1
  done
  tmp="$CFG.tmp.$$"
  cleanup_cfg_lock() { rm -f "$tmp" 2>/dev/null; rmdir "$lock" 2>/dev/null; }

  if [ ! -f "$CFG" ]; then
    { printf '# K70U SmartGov config\n'; printf '%s=%s\n' "$k" "$v"; } > "$tmp" || { cleanup_cfg_lock; return 1; }
  else
    : > "$tmp" || { cleanup_cfg_lock; return 1; }
    awk -v k="$k" -v v="$v" '
      BEGIN { done=0 }
      /^[[:space:]]*#/ || /^[[:space:]]*$/ { print; next }
      {
        pos=index($0,"=")
        if (pos > 0 && substr($0,1,pos-1)==k) {
          if (!done) { print k "=" v; done=1 }
          next
        }
        print
      }
      END { if (!done) print k "=" v }
    ' "$CFG" > "$tmp" || { cleanup_cfg_lock; return 1; }
  fi

  chmod 0644 "$tmp" 2>/dev/null || { cleanup_cfg_lock; return 1; }
  mv -f "$tmp" "$CFG" || { cleanup_cfg_lock; return 1; }
  grep -Fqx "$k=$v" "$CFG" || { cleanup_cfg_lock; return 1; }
  cleanup_cfg_lock
  eval "export $k=\"\$v\"" 2>/dev/null || return 1
  log info "配置已写入: $k=$v"
  return 0
}

# ---------- logging（轮转）----------
# v2.0.12：安全事件（让位/拒绝/跳过）始终落盘，不依赖 LOG_ENABLE 开关
warn_always() {
  printf '%s [guard] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOG" 2>/dev/null
  sz=$(wc -c < "$LOG" 2>/dev/null)
  case "$sz" in ''|*[!0-9]*) sz=0 ;; esac
  if [ "$sz" -gt 262144 ]; then
    tail -n 400 "$LOG" > "$LOG.tmp" 2>/dev/null && mv -f "$LOG.tmp" "$LOG"
  fi
}

# v2.0.12：我方写入记录（用于判断「当前值是否被他人压低」）
# key 形如 cpu.policy0；值存 kHz 整数
_mine_file() {
  _mk=$(printf '%s' "$1" | tr '/.' '__')
  printf '%s/mine.%s' "$RUNDIR" "$_mk"
}
mine_get() {
  _mf=$(_mine_file "$1")
  [ -f "$_mf" ] || return 1
  IFS= read -r _mv < "$_mf" 2>/dev/null || return 1
  _mv=${_mv%%$'\r'*}
  case "$_mv" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$_mv"
}
mine_set() {
  _mf=$(_mine_file "$1")
  case "$2" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$2" > "$_mf" 2>/dev/null
}
mine_del() {
  rm -f "$(_mine_file "$1")" 2>/dev/null
}

log() {
  [ "${LOG_ENABLE:-0}" = "1" ] || return 0
  tag=$1
  shift
  printf '%s [%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$tag" "$*" >> "$LOG" 2>/dev/null
  sz=$(wc -c < "$LOG" 2>/dev/null)
  case "$sz" in ''|*[!0-9]*) sz=0 ;; esac
  if [ "$sz" -gt 262144 ]; then
    tail -n 400 "$LOG" > "$LOG.tmp" 2>/dev/null && mv -f "$LOG.tmp" "$LOG"
  fi
}

slog() {
  [ "${LOG_ENABLE:-0}" = "1" ] || return 0
  printf '%s %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$SLOG" 2>/dev/null
  sz=$(wc -c < "$SLOG" 2>/dev/null)
  case "$sz" in ''|*[!0-9]*) sz=0 ;; esac
  if [ "$sz" -gt 131072 ]; then
    tail -n 200 "$SLOG" > "$SLOG.tmp" 2>/dev/null && mv -f "$SLOG.tmp" "$SLOG"
  fi
}

# ---------- 机型守卫 ----------
device_ok() {
  hay="$(getprop ro.product.device 2>/dev/null) $(getprop ro.product.vendor.device 2>/dev/null) $(getprop ro.product.model 2>/dev/null) $(getprop ro.board.platform 2>/dev/null) $(getprop ro.hardware 2>/dev/null)"
  case "$hay" in
    *[Rr][Oo][Tt][Hh][Kk][Oo]*|*2407[Ff][Rr][Kk]8[Ee][Cc]*|*[Mm][Tt]6989*|*[Kk]70*[Uu][Ll][Tt][Rr][Aa]*|*14[Tt]*[Pp][Rr][Oo]*) return 0 ;;
  esac
  return 1
}

# ---------- 写入白名单：仅允许写入受支持的内核节点（P0 加固）----------
node_allowed() {
  _na=$1
  # 必须绝对路径且不含 ..
  case "$_na" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$_na" in
    *..*) return 1 ;;
  esac
  case "$_na" in
    /sys/devices/system/cpu/*) return 0 ;;
    /sys/devices/system/cpufreq/*) return 0 ;;
    /sys/block/*) return 0 ;;
    /sys/class/power_supply/*) return 0 ;;
    /sys/class/thermal/*) return 0 ;;
    /sys/class/devfreq/*) return 0 ;;
    /sys/kernel/*) return 0 ;;
    /sys/module/*) return 0 ;;
    /sys/power/*) return 0 ;;
    /proc/ppm/*) return 0 ;;
    /proc/cpufreq/*) return 0 ;;
    /proc/sys/kernel/*) return 0 ;;
    /proc/sys/net/*) return 0 ;;
    /proc/sys/vm/*) return 0 ;;
    /dev/cpuset/*) return 0 ;;
    /dev/cpuctl/*) return 0 ;;
    /dev/stune/*) return 0 ;;
    /dev/blkio/*) return 0 ;;
    /dev/memcg/*) return 0 ;;
  esac
  return 1
}

# ---------- sysfs / procfs 写入（写前备份原值，零 awk 热路径）----------
node_orig() {
  [ -f "$BAK" ] || return 1
  awk -F'|' -v p="$1" '$1==p {sub(/^[^|]*\|/, ""); printf "%s", $0; exit}' "$BAK" 2>/dev/null
}

node_backup() {
  _bn=$1
  [ -f "$_bn" ] || return 1
  if [ -f "$BAK" ] && awk -F'|' -v p="$_bn" '$1==p {f=1; exit} END{exit !f}' "$BAK" 2>/dev/null; then
    return 0
  fi
  IFS= read -r _bv < "$_bn" 2>/dev/null || return 0
  _bv=${_bv%%$'\r'*}
  [ -n "$_bv" ] || return 0
  printf '%s|%s\n' "$_bn" "$_bv" >> "$BAK" 2>/dev/null
}

node_backup_force() {
  _fn=$1
  _fv=$2
  if [ ! -f "$BAK" ]; then
    printf '%s|%s\n' "$_fn" "$_fv" >> "$BAK" 2>/dev/null
    return 0
  fi
  if awk -F'|' -v p="$_fn" '$1==p {f=1; exit} END{exit !f}' "$BAK" 2>/dev/null; then
    awk -F'|' -v p="$_fn" -v nv="$_fv" 'BEGIN{OFS="|"} $1==p{$2=nv} {print}' "$BAK" > "$BAK.tmp" 2>/dev/null \
      && mv -f "$BAK.tmp" "$BAK" 2>/dev/null
  else
    printf '%s|%s\n' "$_fn" "$_fv" >> "$BAK" 2>/dev/null
  fi
  return 0
}

w() {
  _wn=$1
  shift
  _wv="$*"
  node_allowed "$_wn" || { log warn "拒绝写入白名单外节点: $_wn"; return 1; }
  [ -f "$_wn" ] || return 1
  IFS= read -r _wcur < "$_wn" 2>/dev/null || _wcur=''
  _wcur=${_wcur%%$'\r'*}
  [ "$_wcur" = "$_wv" ] && return 0
  node_backup "$_wn"
  printf '%s\n' "$_wv" > "$_wn" 2>/dev/null || return 1
  log set "$_wn = $_wv"
  return 0
}

rw() {
  _rn=$1
  node_allowed "$_rn" || return 1
  [ -f "$BAK" ] || return 1
  _rorig=$(node_orig "$_rn")
  [ -n "$_rorig" ] || return 1
  IFS= read -r _rcur < "$_rn" 2>/dev/null || _rcur=''
  _rcur=${_rcur%%$'\r'*}
  [ "$_rcur" = "$_rorig" ] && return 0
  printf '%s\n' "$_rorig" > "$_rn" 2>/dev/null || return 1
  log restore "$_rn = $_rorig"
  return 0
}

# ---------- Android settings（写前备份）----------
setg() {
  ns=$1
  k=$2
  v=$3
  key="$ns:$k"
  old=''
  [ -f "$SBAK" ] && old=$(awk -F'|' -v p="$key" '$1==p {v=$2} END {printf "%s", v}' "$SBAK" 2>/dev/null)
  if [ -z "$old" ]; then
    prev=$(settings get "$ns" "$k" 2>/dev/null)
    [ -z "$prev" ] && prev=null
    printf '%s|%s\n' "$key" "$prev" >> "$SBAK" 2>/dev/null
    old="$prev"
  fi
  [ "$old" = "$v" ] && return 0
  settings put "$ns" "$k" "$v" >/dev/null 2>&1 || return 1
  log setting "$key = $v"
  return 0
}

getg() {
  settings get "$1" "$2" 2>/dev/null | head -n 1
}

restore_settings() {
  [ -f "$SBAK" ] || return 0
  while IFS='|' read -r key v; do
    [ -n "$key" ] || continue
    ns=${key%%:*}
    k=${key#*:}
    if [ "$v" = "null" ]; then
      settings delete "$ns" "$k" >/dev/null 2>&1
    else
      settings put "$ns" "$k" "$v" >/dev/null 2>&1
    fi
  done < "$SBAK"
  rm -f "$SBAK" 2>/dev/null
  if [ -f "$RUNDIR/sf.locked" ]; then
    service call SurfaceFlinger 1035 i32 -1 >/dev/null 2>&1
    rm -f "$RUNDIR/sf.locked" 2>/dev/null
  fi
  if [ -f "$RUNDIR/joyose.suppressed" ]; then
    cmd appops set com.xiaomi.joyose RUN_IN_BACKGROUND allow >/dev/null 2>&1
    cmd appops set com.xiaomi.joyose RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1
    rm -f "$RUNDIR/joyose.suppressed" 2>/dev/null
  fi
  log info "settings 已还原"
}

restore_all() {
  # v2.0.14 修复：必须先解除 PPM 硬锁再还原 scaling_max_freq，否则高频写入会被 PPM 截断
  ppm_restore
  if [ -f "$BAK" ]; then
    while IFS='|' read -r n v; do
      [ -n "$n" ] && [ -f "$n" ] || continue
      case "$n" in
        */input_suspend)
          # 充电节点永远还原为「允许充电」，绝不能把备份里的 1（断充）写回去
          printf '0\n' > "$n" 2>/dev/null
          ;;
        */charging_enabled|*/en_power_path)
          printf '1\n' > "$n" 2>/dev/null
          ;;
        */scaling_max_freq)
          _hwf="${n%/*}/cpuinfo_max_freq"
          _hwv=''
          [ -r "$_hwf" ] && IFS= read -r _hwv < "$_hwf" 2>/dev/null
          _hwv=${_hwv%%$'\r'*}
          case "$_hwv" in
            ''|*[!0-9]*) printf '%s\n' "$v" > "$n" 2>/dev/null ;;
            *) printf '%s\n' "$_hwv" > "$n" 2>/dev/null ;;
          esac
          ;;
        *)
          printf '%s\n' "$v" > "$n" 2>/dev/null
          ;;
      esac
    done < "$BAK"
    rm -f "$BAK" 2>/dev/null
  fi
  rm -f "$RUNDIR"/mine.* "$RUNDIR/bypass.state" 2>/dev/null
  restore_settings
  log info "全部内核节点与系统设置已还原"
}

# ---------- 小工具 ----------
num() {
  case "$1" in
    ''|*[!0-9-]*) printf '0' ;;
    *) printf '%s' "$1" ;;
  esac
}

dec_int() {
  s=$(printf '%s' "$1" | tr -cd '0-9')
  s=${s#"${s%%[!0]*}"}
  printf '%s' "${s:-0}"
}

is_on() {
  case "$1" in
    1|true|yes|on) return 0 ;;
    *) return 1 ;;
  esac
}

battery_cap() {
  for f in /sys/class/power_supply/battery/capacity /sys/class/power_supply/bms/capacity; do
    if [ -r "$f" ] && IFS= read -r v < "$f" 2>/dev/null; then
      printf '%s' "${v%%$'\r'*}"
      return 0
    fi
  done
  printf '100'
}

battery_status() {
  for f in /sys/class/power_supply/battery/status /sys/class/power_supply/bms/status; do
    if [ -r "$f" ] && IFS= read -r v < "$f" 2>/dev/null; then
      printf '%s' "${v%%$'\r'*}"
      return 0
    fi
  done
  printf 'Unknown'
}

batt_temp_c() {
  for f in /sys/class/power_supply/battery/temp /sys/class/power_supply/bms/temp; do
    [ -r "$f" ] || continue
    IFS= read -r t < "$f" 2>/dev/null || continue
    t=${t%%$'\r'*}
    case "$t" in ''|*[!0-9-]*) continue ;; esac
    [ "$t" -gt 100 ] && t=$((t / 10))
    printf '%s' "$t"
    return 0
  done
  printf '0'
}

batt_power_mw() {
  u=0; i=0
  for f in /sys/class/power_supply/battery/voltage_now /sys/class/power_supply/bms/voltage_now; do
    [ -r "$f" ] && IFS= read -r u < "$f" 2>/dev/null && break
  done
  for f in /sys/class/power_supply/battery/current_now /sys/class/power_supply/bms/current_now; do
    [ -r "$f" ] && IFS= read -r i < "$f" 2>/dev/null && break
  done
  u=${u%%$'\r'*}; i=${i%%$'\r'*}
  case "$u" in ''|*[!0-9-]*) u=0 ;; esac
  case "$i" in ''|*[!0-9-]*) i=0 ;; esac
  [ "$u" -gt 10000 ] && u=$((u / 1000))
  [ "$i" -lt 0 ] && i=$((-i))
  [ "$i" -gt 10000 ] && i=$((i / 1000))
  printf '%s' $(( (u * i) / 1000 ))
}


bypass_set() {
  want=$1
  n=$(bypass_node) || return 1
  case "$n" in
    */input_suspend)
      if [ "$want" = "on" ]; then
        w "$n" 1 && printf 'on|%s\n' "$n" > "$BYPASS_STATE" 2>/dev/null
      else
        # 恢复充电：显式写 0（input_suspend=0 即恢复充电）。
        # 绝不能用 rw 从备份还原——备份可能记录到旁路开启时的 1，还原会重新断充。
        w "$n" 0
        rm -f "$BYPASS_STATE" 2>/dev/null
      fi
      ;;
    */charging_enabled|*/en_power_path)
      if [ "$want" = "on" ]; then
        w "$n" 0 && printf 'on|%s\n' "$n" > "$BYPASS_STATE" 2>/dev/null
      else
        # 恢复充电：显式写 1（charging_enabled/en_power_path=1 即允许充电）
        w "$n" 1
        rm -f "$BYPASS_STATE" 2>/dev/null
      fi
      ;;
  esac
}

bypass_active() {
  [ -f "$BYPASS_STATE" ] && return 0
  return 1
}

# ===== PPM 第二道锁（MTK /proc/ppm，厂商调度顶不穿）=====
PPM_MAX=/proc/ppm/policy/hard_userlimit_max_cpu_freq
PPM_MIN=/proc/ppm/policy/hard_userlimit_min_cpu_freq
PPM_EN=/proc/ppm/enabled

ppm_set_max() {
  # $1=policy_id $2=freq_khz
  [ -f "$PPM_MAX" ] || return 0
  printf '%s %s\n' "$1" "$2" > "$PPM_MAX" 2>/dev/null
}

ppm_clear_max() {
  [ -f "$PPM_MAX" ] || return 0
  # 写 -1 表示不限制（MTK PPM 通用语义）
  printf '%s %s\n' "$1" -1 > "$PPM_MAX" 2>/dev/null
}

# v2.0.12：从节点文本解析出「簇号 频率」数字对，兼容三种常见读格式：
#   ① [0] freq: 2000000      ② cluster 0: 2000000      ③ 0 2000000
# 只存数字对，避免把可读描述文本原样写回导致写入失败。
ppm_parse_line() {
  # $1=原始行  → 输出 "idx freq"（无法解析则无输出）
  _pl=$1
  _pl=${_pl%%$'\r'*}
  case "$_pl" in ''|*[!0-9A-Za-z:\[\].\ -]*) return 1 ;; esac
  # 提取簇号：优先 [N] / cluster N / 行首 N
  _pidx=''
  case "$_pl" in
    *\[*\]*)
      _pt=${_pl#*[}; _pt=${_pt%%]*}
      case "$_pt" in ''|*[!0-9]*) _pidx='' ;; *) _pidx=$_pt ;; esac
      ;;
  esac
  if [ -z "$_pidx" ]; then
    case "$_pl" in
      *[Cc]luster*)
        _pt=${_pl#*[Cc]luster}
        _pt=${_pt# }
        _pt=${_pt%%[!0-9]*}
        case "$_pt" in ''|*[!0-9]*) _pidx='' ;; *) _pidx=$_pt ;; esac
        ;;
    esac
  fi
  # ③ 纯数字格式：行首第一个数字即簇号（"0 2000000"）
  if [ -z "$_pidx" ]; then
    _pt=${_pl%%[!0-9]*}
    case "$_pt" in ''|*[!0-9]*) _pidx='' ;; *) _pidx=$_pt ;; esac
  fi
  # 提取频率：取本行最后一个 >=4 位或 -1 的数字（跳过簇号与单位噪声）
  _pfreq=''
  for _ptok in $_pl; do
    _ptok=${_ptok#[:,]}
    _ptok=${_ptok%,}
    _ptok=${_ptok%%:*}; _ptok=${_ptok##*:}
    case "$_ptok" in
      -1) _pfreq=-1 ;;
      *[!0-9]*) ;;
      *)
        if [ "${#_ptok}" -ge 4 ]; then
          # 频率通常 >= 100000kHz；若为 5~7 位原样保留
          _pfreq=$_ptok
        fi
        ;;
    esac
  done
  [ -n "$_pidx" ] || return 1
  [ -n "$_pfreq" ] || return 1
  case "$_pidx" in *[!0-9]*) return 1 ;; esac
  printf '%s %s\n' "$_pidx" "$_pfreq"
  return 0
}

ppm_backup() {
  [ -f "$PPM_MAX" ] || return 0
  [ -f "$RUNDIR/ppm.saved" ] && return 0
  # v2.0.12：存解析后的数字对（见 ppm_parse_line）
  : > "$RUNDIR/ppm.saved" 2>/dev/null
  while IFS= read -r _pb_line || [ -n "$_pb_line" ]; do
    _pb_pair=$(ppm_parse_line "$_pb_line") || continue
    printf '%s\n' "$_pb_pair" >> "$RUNDIR/ppm.saved" 2>/dev/null
  done < "$PPM_MAX" 2>/dev/null
}

ppm_restore() {
  # v2.0.12：按备份的数字对逐簇还原原厂/其他模块设置的上限；
  # 仅当备份缺失或一行都解析不出时才退回「解除本模块三簇上限」。
  if [ -f "$PPM_MAX" ] && [ -s "$RUNDIR/ppm.saved" ]; then
    _pr_n=0
    while IFS= read -r _pr_line || [ -n "$_pr_line" ]; do
      _pr_idx=${_pr_line%% *}
      _pr_val=${_pr_line#* }
      _pr_val=${_pr_val%% *}
      case "$_pr_idx" in ''|*[!0-9]*) continue ;; esac
      case "$_pr_val" in ''|*[!0-9-]*) continue ;; esac
      printf '%s %s\n' "$_pr_idx" "$_pr_val" > "$PPM_MAX" 2>/dev/null
      _pr_n=$((_pr_n + 1))
    done < "$RUNDIR/ppm.saved"
    [ "$_pr_n" -gt 0 ] && { rm -f "$RUNDIR/ppm.saved" 2>/dev/null; return 0; }
  fi
  # 无有效备份：只解除本模块可能设置的三簇上限（-1 = 不限制）
  if [ -f "$PPM_MAX" ]; then
    for _idx in 0 1 2; do printf '%s -1\n' "$_idx" > "$PPM_MAX" 2>/dev/null; done
  fi
  rm -f "$RUNDIR/ppm.saved" 2>/dev/null
}

# ===== 冲突检测：安装时查其他限频/调度模块 =====
check_conflicts() {
  for d in /data/adb/modules/*/ /data/adb/modules_update/*/; do
    [ -f "$d/module.prop" ] || continue
    id=$(grep -m1 '^id=' "$d/module.prop" 2>/dev/null | cut -d= -f2)
    case "$id" in
      k70u_smartgov|soc_freqcap) continue ;;
      *freq*|*cap*|*governor*|*sched*|*thermal*|*power*|*scene*|*fpsgo*)
        [ -f "$d/disable" ] || [ -f "$d/remove" ] && continue
        printf '%s' "$id"
        return 0
        ;;
    esac
  done
  return 1
}

# dumpsys 带 5s 超时：防止 binder 卡死拖住守护进程（自动切档失灵隐患）
dmps() {
  if command -v timeout >/dev/null 2>&1; then
    timeout 5 dumpsys "$@" 2>/dev/null
  else
    dumpsys "$@" 2>/dev/null
  fi
}

screen_state() {
  # 任一背光节点 > 0 即亮屏（不再被单个 0 值节点骗到）；
  # 全部为 0 时用 dumpsys power 的 mWakefulness 二次确认——
  # OLED/HyperOS 背光节点存在瞬时误报 0，直接判息屏会锁死省电档、跳过游戏识别
  saw_zero=0
  for f in /sys/class/backlight/panel0-backlight/brightness \
           /sys/class/backlight/panel0-backlight/actual_brightness \
           /sys/class/leds/lcd-backlight/brightness \
           /sys/class/backlight/*/brightness \
           /sys/class/leds/*backlight*/brightness; do
    [ -r "$f" ] || continue
    IFS= read -r b < "$f" 2>/dev/null || continue
    b=${b%%$'\r'*}
    case "$b" in
      ''|*[!0-9]*) continue ;;
      0) saw_zero=1 ;;
      *) printf 'on'; return 0 ;;
    esac
  done
  s=$(dmps power | grep -m1 'mWakefulness=')
  case "$s" in
    *Awake*) printf 'on' ;;
    *Asleep*|*Dozing*) printf 'off' ;;
    *) [ "$saw_zero" = "1" ] && printf 'off' || printf 'on' ;;
  esac
}

# ---- 零 fork 温度采集（单次遍历 50+ thermal_zone 仅需 <5ms）----
temp_zone_match() {
  case "$1" in
    *[Cc][Pp][Uu]*|*[Ss][Oo][Cc]*|*[Aa][Pp]_[Tt][Hh][Ee][Rr][Mm]*|*[Aa][Pp]-[Tt][Jj]*|*[Mm][Tt][Kk][Tt][Ss]*|*[Gg][Pp][Uu]*|*[Xx][Pp][Uu]*) return 0 ;;
  esac
  return 1
}

temp_report() {
  cm=0
  am=0
  for z in /sys/class/thermal/thermal_zone*; do
    [ -r "$z/temp" ] || continue
    IFS= read -r t < "$z/temp" 2>/dev/null || continue
    t=${t%%$'\r'*}
    case "$t" in ''|*[!0-9-]*) continue ;; esac
    [ "$t" -gt 1000 ] && t=$((t / 1000))
    [ "$t" -lt 0 ] && continue
    [ "$t" -gt 200 ] && continue
    [ "$t" -gt "$am" ] && am=$t
    [ -r "$z/type" ] && IFS= read -r ty < "$z/type" 2>/dev/null || ty=''
    temp_zone_match "$ty" || continue
    [ "$t" -gt "$cm" ] && cm=$t
  done
  [ "$cm" -le 0 ] && cm=$am
  printf '%s %s' "$cm" "$am"
}

cpu_temp_c() {
  r=$(temp_report)
  printf '%s' "${r%% *}"
}

max_temp_c() {
  r=$(temp_report)
  printf '%s' "${r##* }"
}

hhmm() {
  dec_int "$(date '+%H%M')"
}

in_night_window() {
  s=$(dec_int "$(cfg_get NIGHT_START 2330)")
  e=$(dec_int "$(cfg_get NIGHT_END 0700)")
  now=$(hhmm)
  [ "$s" -eq "$e" ] && return 1
  if [ "$s" -gt "$e" ]; then
    [ "$now" -ge "$s" ] || [ "$now" -lt "$e" ]
  else
    [ "$now" -ge "$s" ] && [ "$now" -lt "$e" ]
  fi
}
