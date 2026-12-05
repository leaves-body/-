#!/system/bin/sh
# ==========================================================
#  scened.sh - 场景引擎（轻量守护进程）
#  判定依据：时段 / 屏幕 / 电量 / 充电 / 温度(CPU+电池) / 分应用策略 / 前台游戏
#  档位优先级：
#    锁定档 > 绝对温度兜底 > 游戏/性能应用(粘滞) > CPU/电池温度保护 >
#    分应用(省电/均衡) > 充电 > 低电量 > 息屏/夜间 > 均衡
# ==========================================================
MODDIR=${0%/*}
export K70U_ROOT=$(dirname "$MODDIR")
. "$MODDIR/common.sh"
CTL="$MODDIR/ctl.sh"

# --- 严格原子单实例（杜绝多守护并发打架）---
LOCKD=$RUNDIR/scened.lock
if ! mkdir "$LOCKD" 2>/dev/null; then
  old=$(head -n 1 "$PIDF" 2>/dev/null | tr -d '\r')
  if [ -n "$old" ] && kill -0 "$old" 2>/dev/null && \
     [ -r "/proc/$old/cmdline" ] && tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null | grep -q 'scened\.sh'; then
    exit 0
  fi
  rmdir "$LOCKD" 2>/dev/null
  mkdir "$LOCKD" 2>/dev/null || exit 0
fi
echo $$ > "$PIDF" 2>/dev/null
trap 'rm -f "$PIDF" 2>/dev/null; rmdir "$LOCKD" 2>/dev/null; exit 0' TERM INT HUP EXIT

# --- 等 framework（late_start 拉起）---
i=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ "$i" -lt 90 ]; do
  sleep 2
  i=$((i + 1))
done
if [ "$i" -gt 0 ]; then sleep 15; else sleep 3; fi
slog "守护启动 pid=$$"

# 前台应用：优先 LSP 实时通道（Xposed FgHook 直写文件，毫秒级、零 dumpsys），
# 文件过期(>300s)或不存在时回退 dumpsys 轮询（v2.0.8 路径不变，完全向后兼容）
LSP_FG=/data/system/smartgov_fg

# 读 LSP 前台文件（格式: 包名|毫秒时间戳）。
# 有效性口径 = 本次开机以来写入（ts >= 开机时刻）：
# 模块停用/卸载/重启后残留的旧文件自动失效，安全回退 dumpsys，绝不会拿陈旧包名误判。
lsp_fg() {
  [ -r "$LSP_FG" ] || return 1
  _line=$(cat "$LSP_FG" 2>/dev/null | tr -d '\r\n')
  _p=${_line%%|*}
  _ts=${_line##*|}
  case "$_p" in ''|*[!A-Za-z0-9._]*) return 1 ;; esac
  case "$_ts" in ''|*[!0-9]*) return 1 ;; esac
  _now=$(date +%s 2>/dev/null)
  case "$_now" in ''|*[!0-9]*) return 1 ;; esac
  _up=$(cut -d. -f1 /proc/uptime 2>/dev/null)
  case "$_up" in ''|*[!0-9]*) _up=0 ;; esac
  [ $((_ts / 1000)) -ge $((_now - _up)) ] || return 1
  printf '%s' "$_p"
}

fg_pkg() {
  # 1) LSP 实时通道：FgHook 在 activityResumed 时直写，免 binder/dumpsys
  p=$(lsp_fg 2>/dev/null) || p=''
  [ -n "$p" ] && { printf '%s' "$p"; return 0; }
  # 2) 优先 mFocusedApp 再退回 mCurrentFocus，防止游戏侧边栏/悬浮窗抢焦点
  p=$(dmps window displays \
    | grep -E 'mFocusedApp' \
    | grep -oE '[A-Za-z][A-Za-z0-9._]*/[A-Za-z0-9._]+' \
    | head -n 1 | cut -d/ -f1)
  [ -n "$p" ] && { printf '%s' "$p"; return 0; }
  p=$(dmps window displays \
    | grep -E 'mCurrentFocus' \
    | grep -oE '[A-Za-z][A-Za-z0-9._]*/[A-Za-z0-9._]+' \
    | head -n 1 | cut -d/ -f1)
  [ -n "$p" ] && { printf '%s' "$p"; return 0; }
  p=$(dmps window \
    | grep -E 'mCurrentFocus|mFocusedApp' \
    | grep -oE '[A-Za-z][A-Za-z0-9._]*/[A-Za-z0-9._]+' \
    | head -n 1 | cut -d/ -f1)
  [ -n "$p" ] && { printf '%s' "$p"; return 0; }
  dmps activity activities \
    | grep -E 'topResumedActivity|mResumedActivity' \
    | grep -oE '[A-Za-z][A-Za-z0-9._]*/[A-Za-z0-9._]+' \
    | head -n 1 | cut -d/ -f1
}

# 分应用策略查询：先查 app_profiles.cfg，再查 GAME_PKGS / game_pkgs.txt
app_rule() {
  pkg=$1
  [ -z "$pkg" ] && return 1
  if [ -f "$APPCFG" ]; then
    r=$(awk -F'=' -v p="$pkg" '$1==p {v=$2} END {print v}' "$APPCFG" 2>/dev/null | tr -d '\r ')
    case "$r" in
      performance|balanced|powersave) printf '%s' "$r"; return 0 ;;
    esac
  fi
  if is_on "$(cfg_get GAME_BOOST 1)"; then
    list=$(cfg_get GAME_PKGS '')
    if [ -f "$RUNDIR/game_pkgs.txt" ]; then
      extra=$(tr '\n' ',' < "$RUNDIR/game_pkgs.txt" | tr -d '\r')
      list="$list,$extra"
    fi
    case ",$list," in
      *",$pkg,"*) printf 'performance'; return 0 ;;
    esac
  fi
  return 1
}

is_charging() {
  case "$1" in
    Charging|charging|Full|full|"Not charging") return 0 ;;
    *) return 1 ;;
  esac
}

# decide 直接写全局 TARGET
decide() {
  TARGET=balanced
  REASON=auto
  locked=$(cfg_get PROFILE auto)
  locked_target=''
  case "$locked" in
    balanced|powersave|performance) locked_target=$locked ;;
  esac

  # 1a) 真安全兜底（全量传感器 100°C，防烧，无回差）——正常永远打不到，
  #     PA/充电IC 误报（80-90°C）不再能触发降档
  allh=$(num "$(cfg_get HARD_THERMAL_ALL_C 100)")
  if [ "$allh" -gt 0 ] && [ "$t_hard" -ge "$allh" ]; then TARGET=powersave; REASON=hotall; return 0; fi

  # 1b) CPU 口径硬温控（带 3°C 回差防抖）
  #     根因修复（v2.0.2）：旧版拿 t_hard（全量传感器，含 5G modem PA/充电IC）跟 80°C 比——
  #     PA 在 5G 下常年 80°C+，导致亮屏后每 tick 被拍回省电（切不回均衡）、
  #     卡省电档任务拖长平均功耗反升。现在只看 CPU/SoC/GPU 口径（t_cpu）。
  #     游戏中放宽到 HARD_THERMAL_GAME_C + 退出后 60s 宽限（防阈值跳变误触发）
  hard=$(num "$(cfg_get HARD_THERMAL_C 85)")
  if [ "$game_hold" -gt 0 ]; then
    gh_cool=4
    gh=$(num "$(cfg_get HARD_THERMAL_GAME_C 90)")
    [ "$gh" -gt 0 ] && hard=$gh
  elif [ "${gh_cool:-0}" -gt 0 ]; then
    gh_cool=$((gh_cool - 1))
    gh=$(num "$(cfg_get HARD_THERMAL_GAME_C 90)")
    [ "$gh" -gt 0 ] && hard=$gh
  fi
  if [ "$hard" -gt 0 ]; then
    if [ "$t_cpu" -ge "$hard" ]; then
      hard_hot=1
    elif [ "$t_cpu" -le $((hard - 3)) ]; then
      hard_hot=0
    fi
    if [ "${hard_hot:-0}" = "1" ]; then TARGET=powersave; REASON=hot; return 0; fi
  else
    hard_hot=0
  fi

  # 2) 充电电池温控必须先于游戏分支：边充边玩也不能绕过电池保护。
  cth=$(num "$(cfg_get CHG_THERMAL_C 46)")
  if [ "$cth" -gt 0 ] && is_charging "$chg"; then
    if [ "$t_batt" -ge "$cth" ]; then
      chg_hot=1
    elif [ "$t_batt" -le $((cth - 2)) ]; then
      chg_hot=0
    fi
    if [ "${chg_hot:-0}" = "1" ]; then TARGET=powersave; REASON=chgheat; return 0; fi
  else
    chg_hot=0
  fi

  # 手动锁档也不能绕过温度保护；硬温控与充电电池保护已在上方优先执行。
  if [ -n "$locked_target" ]; then
    guard=$(num "$(cfg_get THERMAL_GUARD_C 78)")
    if [ "$guard" -gt 0 ] && [ "$t_cpu" -ge "$guard" ] && [ "$locked_target" != "powersave" ]; then
      TARGET=powersave; REASON=heat_locked; return 0
    fi
    TARGET=$locked_target; REASON=locked; return 0
  fi

  # 3) 游戏/性能应用：普通温度阈值触发温和 game_sustain，而不是骤降到 powersave。
  #    仍由上面的硬温控与原厂 Thermal HAL 保留最终安全控制权。
  is_game=0
  [ "$scr" = "on" ] && { [ "$fg_rule" = "performance" ] || [ "$game_hold" -gt 0 ]; } && is_game=1
  guard=$(num "$(cfg_get THERMAL_GUARD_C 78)")
  if [ "$guard" -gt 0 ]; then
    if [ "$t_cpu" -ge "$guard" ]; then guard_hot=1
    elif [ "$t_cpu" -le $((guard - 4)) ]; then guard_hot=0
    fi
  else
    guard_hot=0
  fi
  if [ "$is_game" = "1" ]; then
    if [ "${guard_hot:-0}" = "1" ] && is_on "$(cfg_get GAME_SUSTAIN_ENABLE 1)"; then
      TARGET=game_sustain; REASON=game_thermal; return 0
    fi
    TARGET=performance; REASON=game; return 0
  fi
  if [ "${guard_hot:-0}" = "1" ]; then TARGET=powersave; REASON=heat; return 0; fi

  # 4) 分应用显式策略（省电/均衡）
  if [ "$scr" = "on" ] && [ -n "$fg_rule" ]; then
    case "$fg_rule" in
      powersave|balanced) TARGET=$fg_rule; REASON=app; return 0 ;;
    esac
  fi

  # 5) 充电
  if is_charging "$chg"; then
    cp=$(cfg_get CHARGE_PROFILE balanced)
    case "$cp" in
      balanced|powersave|performance) TARGET=$cp ;;
      *) TARGET=balanced ;;
    esac
    REASON=charge
    return 0
  fi

  # 6) 低电量（带 3% 回差：≤阈值进省电，≥阈值+3 恢复，防止临界电量反复切档）
  low=$(num "$(cfg_get LOW_BATTERY 20)")
  if [ "$low" -gt 0 ]; then
    if [ "$cap" -le "$low" ]; then
      low_hit=1
    elif [ "$cap" -ge $((low + 3)) ]; then
      low_hit=0
    fi
    if [ "${low_hit:-0}" = "1" ]; then TARGET=powersave; REASON=lowbatt; return 0; fi
  else
    low_hit=0
  fi

  # 7) 息屏 / 夜间
  if [ "$scr" = "off" ] && is_on "$(cfg_get SCREEN_OFF_POWERSAVE 1)"; then
    TARGET=powersave; REASON=screen; return 0
  fi
  if is_on "$(cfg_get NIGHT_ENABLE 1)" && in_night_window; then
    TARGET=powersave; REASON=night; return 0
  fi
  TARGET=balanced
  REASON=normal
}

GSTICK=120
REAP=20

tick=0
last=''
game_hold=0
fg=''
fg_rule=''
t_cpu=0
t_hard=0
t_batt=0
chg_hot=0
guard_hot=0
low_hit=0
scr_last=''
hard_hot=0
REASON=auto
force_reapply=0
last_maint=0

while :; do
  [ -f "$RUNDIR/disabled" ] && {
    slog "模块停用，守护退出"
    rm -f "$PIDF"
    exit 0
  }

  # 每轮重读配置：WebUI/ctl.sh 改配置后立即生效，不再残留旧的 BYPASS_CHG 等值
  cfg_load
  GSTICK=$(num "$(cfg_get GAME_STICKY_S 120)")
  [ "$GSTICK" -lt 0 ] && GSTICK=0
  REAP=$(num "$(cfg_get REAPPLY_TICKS 20)")
  [ "$REAP" -lt 4 ] && REAP=20

  scr=$(screen_state)
  cap=$(num "$(battery_cap)")
  chg=$(battery_status)

  # 亮屏瞬间 = 新会话：重置温度/电量闩锁，防止昨晚闩住的省电档被陈旧值带进白天
  if [ "$scr" = "on" ] && [ "$scr_last" != "on" ]; then
    guard_hot=0; low_hit=0; chg_hot=0; hard_hot=0
    force_reapply=1
    slog "屏幕点亮，重置温度/电量闩锁"
  fi
  scr_last=$scr

  # 温度：每 tick 单次遍历采样（<5ms）。绝不能只在亮屏采——
  # 否则息屏期间 t_cpu 冻结在睡前高温旧值，早晨被闩锁卡死在省电档（v1.1.3 根因修复）
  tr_out=$(temp_report)
  t_cpu=$(num "${tr_out%% *}")
  temp_trend=stable
  if [ "${prev_cpu:-0}" -gt 0 ] && [ "$t_cpu" -gt 0 ]; then
    if [ "$t_cpu" -ge $((prev_cpu + 2)) ]; then temp_trend=rising
    elif [ "$t_cpu" -le $((prev_cpu - 2)) ]; then temp_trend=falling
    fi
  fi
  [ "$t_cpu" -gt 0 ] && prev_cpu=$t_cpu
  t_hard=$(num "${tr_out##* }")
  t_batt=$(num "$(batt_temp_c)")

  # 前台应用与分应用策略
  if [ "$scr" = "on" ]; then
    # 两级识别：LSP 毫秒级通道优先，拿不到再走 dumpsys（fgsrc 供遥测/管理器显示）
    fg=$(lsp_fg 2>/dev/null) || fg=''
    if [ -n "$fg" ]; then
      fgsrc=lsp
    else
      fg=$(fg_pkg)
      fgsrc=poll
    fi
    fg_rule=$(app_rule "$fg" 2>/dev/null)
    if [ "$fg_rule" = "performance" ]; then
      if [ "$game_hold" -le 0 ]; then slog "识别到性能/游戏前台: $fg"; fi
      game_hold=$GSTICK
    fi
  else
    fg=''
    fg_rule=''
    fgsrc=off
  fi

  decide
  target=$TARGET

  # 息屏轻量 Doze 维护（可选，冷却 7200s）
  if [ "$scr" = "off" ] && is_on "$(cfg_get SCREEN_OFF_MAINT 0)" && ! is_charging "$chg"; then
    now_s=$(date +%s 2>/dev/null)
    case "$now_s" in ''|*[!0-9]*) now_s=0 ;; esac
    if [ "$now_s" -gt 0 ] && [ $((now_s - last_maint)) -ge 7200 ]; then
      last_maint=$now_s
      sync 2>/dev/null
      dumpsys deviceidle step >/dev/null 2>&1
      slog "息屏轻量维护已执行"
    fi
  fi

  night=0
  in_night_window && night=1
  game=0
  [ "$game_hold" -gt 0 ] && game=1

  if [ "$scr" = "on" ] || [ $((tick % 2)) -eq 0 ] || [ "$target" != "$last" ]; then
    {
      printf 'profile=%s\n' "$target"
      printf 'screen=%s\n' "$scr"
      printf 'battery=%s\n' "$cap"
      printf 'charging=%s\n' "$chg"
      printf 'temp=%s\n' "$t_cpu"
      printf 'temp_hard=%s\n' "$t_hard"
      printf 'temp_batt=%s\n' "$t_batt"
      printf 'foreground=%s\n' "${fg:-none}"
      printf 'fgsrc=%s\n' "${fgsrc:-poll}"
      printf 'fg_rule=%s\n' "${fg_rule:-none}"
      printf 'night=%s\n' "$night"
      printf 'game=%s\n' "$game"
      printf 'game_hold=%s\n' "$game_hold"
      printf 'locked=%s\n' "$(cfg_get PROFILE auto)"
      printf 'reason=%s\n' "${REASON:-auto}"
      case "$REASON" in hot|hotall|heat|heat_locked|chgheat) _thstate=protection ;; game_thermal) _thstate=game_sustain ;; *) _thstate=normal ;; esac
      printf 'smartgov_thermal_state=%s\n' "$_thstate"
      printf 'temp_trend=%s\n' "$temp_trend"
      printf 'updated=%s\n' "$(date '+%m-%d %H:%M:%S')"
    } > "$SCENE.tmp" 2>/dev/null && mv -f "$SCENE.tmp" "$SCENE"
  fi

  if [ "$target" != "$last" ]; then
    slog "切档 ${last:-init} -> $target($REASON) | screen=$scr batt=${cap}% chg=$chg cpu=${t_cpu}C hardT=${t_hard}C battT=${t_batt}C fg=${fg:-none} hold=$game_hold"
    if sh "$CTL" apply "$target" >/dev/null 2>&1; then last=$target; fi
    force_reapply=0
  elif [ "$last" != "" ] && [ "$force_reapply" = "1" ]; then
    # 亮屏瞬间强制重刷一次：清理息屏期被系统覆盖的写入，代替息屏时的定期重刷
    sh "$CTL" apply "$target" >/dev/null 2>&1
    force_reapply=0
    slog "亮屏重刷参数 $target"
  elif [ "$last" != "" ] && [ "$scr" = "on" ] && [ $((tick % REAP)) -eq 0 ]; then
    sh "$CTL" apply "$target" >/dev/null 2>&1
  fi

  # v2.0.13 补丁：性能档围栏——每周期顶回 PowerKeeper 压频/暗切 60Hz（温度越线自动停手）
  if [ "$target" = "performance" ] && [ "$last" = "performance" ] && [ "$scr" = "on" ]; then
    sh "$CTL" fence >/dev/null 2>&1
  fi

  slept=0
  if [ "$scr" = "on" ]; then
    iv=$(num "$(cfg_get POLL_SCREEN_ON 15)")
    [ "$iv" -lt 5 ] && iv=15
    sleep "$iv"
    slept=$iv
  else
    iv=$(num "$(cfg_get POLL_SCREEN_OFF 120)")
    [ "$iv" -lt 30 ] && iv=120
    # 息屏分片睡眠：每 10s 醒一次看屏幕，屏幕一亮立即重判定（消除早晨最长 2 分钟切档延迟）
    left=$iv
    while [ "$left" -gt 0 ]; do
      step=$left
      [ "$step" -gt 10 ] && step=10
      sleep "$step"
      left=$((left - step))
      slept=$((slept + step))
      [ "$(screen_state)" = "on" ] && break
    done
  fi

  [ "$game_hold" -gt 0 ] && game_hold=$((game_hold - slept))
  [ "$game_hold" -lt 0 ] && game_hold=0
  tick=$((tick + 1))
done
