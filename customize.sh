#!/system/bin/sh
# K70U SmartGov - 安装钩子（KernelSU / Magisk installer 加载）

RUNDIR=/data/adb/k70u_smartgov

ui_print "------------------------------------------"
ui_print " K70U 智能省电流畅调度  v2.0.14"
ui_print " 适配: rothko / MT6989 / 天玑 9300+"
ui_print "------------------------------------------"

DEV=$(getprop ro.product.device 2>/dev/null)
VDEV=$(getprop ro.product.vendor.device 2>/dev/null)
MODEL=$(getprop ro.product.model 2>/dev/null)
PLAT=$(getprop ro.board.platform 2>/dev/null)
API=$(getprop ro.build.version.sdk 2>/dev/null)

HIT=0
HAY=$(printf '%s' "$DEV $VDEV $MODEL $PLAT" | tr 'A-Z' 'a-z')
case "$HAY" in
  *rothko*|*2407frk8ec*|*"k70 ultra"*|*"14t pro"*|*mt6989*) HIT=1 ;;
esac

if [ "$HIT" = "1" ]; then
  ui_print " 机型检测: 通过"
else
  ui_print " ! 未能识别为 K70 至尊版"
  ui_print "   device=$DEV model=$MODEL platform=$PLAT"
  ui_print " ! 模块仍会安装，但运行脚本将自动跳过所有改动"
  ui_print "   （不会写入任何内核节点，安全）"
fi

# ---- 冲突检测（来自 Soc智能限频 的安全机制）----
for _d in /data/adb/modules/*/ /data/adb/modules_update/*/; do
  [ -f "$_d/module.prop" ] || continue
  _id=$(grep -m1 '^id=' "$_d/module.prop" 2>/dev/null | cut -d= -f2)
  case "$_id" in k70u_smartgov|soc_freqcap) continue ;; esac
  case "$_id" in
    *freq*|*cap*|*governor*|*sched*|*scene*|*zencore*)
      if [ ! -f "$_d/disable" ] && [ ! -f "$_d/remove" ]; then
        ui_print "  ⚠ 检测到同类模块: $_id"
        ui_print "  同时改 CPU/uclamp/cpuset 可能冲突"
        case "$_id" in
          *zencore*) ui_print "  ZenCore 请在 WebUI 关闭「后台 CPU 限流」，保留冻结即可" ;;
          *) ui_print "  建议先卸载其中一个" ;;
        esac
      fi
      ;;
  esac
done
ui_print " Android API: ${API:-unknown} / KernelSU: ${KSU_VER:-unknown}"

# 运行数据放模块目录外，升级不丢用户配置，并自动补全新增配置项
mkdir -p "$RUNDIR/log" 2>/dev/null
if [ ! -f "$RUNDIR/config.cfg" ]; then
  cp "$MODPATH/config.cfg" "$RUNDIR/config.cfg" 2>/dev/null
  ui_print " 已生成配置: $RUNDIR/config.cfg"
else
  added=0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      ''|'#'*) continue ;;
      *=*)
        k=${line%%=*}
        if ! grep -q "^${k}=" "$RUNDIR/config.cfg" 2>/dev/null; then
          printf '%s\n' "$line" >> "$RUNDIR/config.cfg"
          added=$((added + 1))
        fi
        ;;
    esac
  done < "$MODPATH/config.cfg"
  if [ "$added" -gt 0 ]; then
    ui_print " 保留已有配置（已补入 ${added} 项新增默认参数）"
  else
    ui_print " 保留已有配置（配置已最新，无需新增参数）"
  fi
  # 温控阈值迁移：旧版默认值 -> v2.0.3 与「满血充电」等充电模块协同值
  # （升级保留旧配置时会把旧阈值带过来，导致修复失效，必须显式迁移）
  for _kv in "CHG_THERMAL_C=42:46" "HARD_THERMAL_C=80:85" "HARD_THERMAL_GAME_C=86:90" "THERMAL_GUARD_C=72:78"; do
    _k=${_kv%%=*}; _pair=${_kv#*=}; _old=${_pair%%:*}; _new=${_pair##*:}
    _cur=$(grep -m1 "^${_k}=" "$RUNDIR/config.cfg" 2>/dev/null | cut -d= -f2 | tr -d '\r')
    if [ "$_cur" = "$_old" ]; then
      grep -v "^${_k}=" "$RUNDIR/config.cfg" > "$RUNDIR/config.cfg.tmp" 2>/dev/null
      printf '%s=%s\n' "$_k" "$_new" >> "$RUNDIR/config.cfg.tmp"
      mv -f "$RUNDIR/config.cfg.tmp" "$RUNDIR/config.cfg"
      ui_print " 温控阈值迁移: ${_k} ${_old} -> ${_new}"
    fi
  done
  if ! grep -q '^HARD_THERMAL_ALL_C=' "$RUNDIR/config.cfg" 2>/dev/null; then
    printf 'HARD_THERMAL_ALL_C=100\n' >> "$RUNDIR/config.cfg"
    ui_print " 新增全量传感器安全兜底 HARD_THERMAL_ALL_C=100"
  fi
  # v2.0.6 均衡档功耗迁移：旧默认值封顶太松（日常实测 5.2W），显式迁移收紧
  # v2.0.7 回调：v2.0.6 又太狠打字卡，迁移 v2.0.6 的值到流畅/省电平衡点
  for _kv in "BAL_PCT_BIG=68:60" "BAL_PCT_MID=72:65" "BAL_PCT_LITTLE=100:92" \
             "BAL_PCT_BIG=50:60" "BAL_PCT_MID=55:65" "BAL_PCT_LITTLE=85:92"; do
    _k=${_kv%%=*}; _pair=${_kv#*=}; _old=${_pair%%:*}; _new=${_pair##*:}
    _cur=$(grep -m1 "^${_k}=" "$RUNDIR/config.cfg" 2>/dev/null | cut -d= -f2 | tr -d '\r')
    if [ "$_cur" = "$_old" ]; then
      grep -v "^${_k}=" "$RUNDIR/config.cfg" > "$RUNDIR/config.cfg.tmp" 2>/dev/null
      printf '%s=%s\n' "$_k" "$_new" >> "$RUNDIR/config.cfg.tmp"
      mv -f "$RUNDIR/config.cfg.tmp" "$RUNDIR/config.cfg"
      ui_print " 均衡档封顶迁移: ${_k} ${_old} -> ${_new}"
    fi
  done
  if ! grep -q '^GPU_BALANCED_PCT=' "$RUNDIR/config.cfg" 2>/dev/null; then
    printf 'GPU_BALANCED_PCT=85\n' >> "$RUNDIR/config.cfg"
    ui_print " 新增均衡档 GPU 限频 GPU_BALANCED_PCT=85"
  fi
  # v2.0.7: 75% 导致键盘弹字掉帧，迁移到 85%
  _cur=$(grep -m1 '^GPU_BALANCED_PCT=' "$RUNDIR/config.cfg" 2>/dev/null | cut -d= -f2 | tr -d '\r')
  if [ "$_cur" = "75" ]; then
    sed -i 's/^GPU_BALANCED_PCT=75$/GPU_BALANCED_PCT=85/' "$RUNDIR/config.cfg" 2>/dev/null
    ui_print " 均衡档 GPU 限频迁移: 75 -> 85"
  fi
  # GAME_PKGS 升级合并：把新版默认游戏包（如无畏契约 com.tencent.tmgp.codev）补进现有列表
  newpk=$(grep -m1 '^GAME_PKGS=' "$MODPATH/config.cfg" 2>/dev/null | cut -d= -f2- | tr -d '\r')
  curpk=$(grep -m1 '^GAME_PKGS=' "$RUNDIR/config.cfg" 2>/dev/null | cut -d= -f2- | tr -d '\r')
  if [ -n "$newpk" ]; then
    merged="$curpk"
    addn=0
    oldIFS=$IFS
    IFS=','
    for gp in $newpk; do
      gp=$(printf '%s' "$gp" | tr -d ' \r')
      [ -z "$gp" ] && continue
      case ",$merged," in
        *",$gp,"*) ;;
        *) merged="${merged:+$merged,}$gp"; addn=$((addn + 1)) ;;
      esac
    done
    IFS=$oldIFS
    if [ "$addn" -gt 0 ]; then
      grep -v '^GAME_PKGS=' "$RUNDIR/config.cfg" > "$RUNDIR/config.cfg.tmp" 2>/dev/null
      printf 'GAME_PKGS=%s\n' "$merged" >> "$RUNDIR/config.cfg.tmp"
      mv -f "$RUNDIR/config.cfg.tmp" "$RUNDIR/config.cfg"
      ui_print " 游戏识别列表已合并新版 ${addn} 个包（含无畏契约）"
    fi
  fi
  # v2.0.3 迁移：旧默认 POWERSAVE_UP_RATE_US=8000 拖慢升频导致掉帧，改为 0（不限速）
  if grep -q '^POWERSAVE_UP_RATE_US=8000' "$RUNDIR/config.cfg" 2>/dev/null; then
    grep -v '^POWERSAVE_UP_RATE_US=' "$RUNDIR/config.cfg" > "$RUNDIR/config.cfg.tmp" 2>/dev/null
    printf 'POWERSAVE_UP_RATE_US=0\n' >> "$RUNDIR/config.cfg.tmp"
    mv -f "$RUNDIR/config.cfg.tmp" "$RUNDIR/config.cfg"
    ui_print " 升频限速已迁移 8000 -> 0（减少掉帧）"
  fi
fi
chmod 0644 "$RUNDIR/config.cfg" 2>/dev/null
# v2.0.13: disable legacy forced game refresh-rate takeover (caused OEM refresh policy conflicts).
_cur=$(grep -m1 '^GAME_UNLOCK_120=' "$RUNDIR/config.cfg" 2>/dev/null | cut -d= -f2 | tr -d '\r')
if [ "$_cur" = "1" ]; then
  grep -v '^GAME_UNLOCK_120=' "$RUNDIR/config.cfg" > "$RUNDIR/config.cfg.tmp" 2>/dev/null && \
    printf 'GAME_UNLOCK_120=0\n' >> "$RUNDIR/config.cfg.tmp" && \
    mv -f "$RUNDIR/config.cfg.tmp" "$RUNDIR/config.cfg"
  ui_print " 已关闭旧「自动锁 120Hz」开关（修游戏锁 60 帧，帧率交还系统管理）"
fi
# v2.0.13 补丁: 清除旧版「自动锁 120Hz」残留在系统设置里的强制值。
# 仅清理旧版脚本写入的强制项与临时锁；不动用户自己在显示设置里选的
# user_refresh_rate / miui_refresh_rate / peak_refresh_rate。
service call SurfaceFlinger 1035 i32 -1 </dev/null >/dev/null 2>&1
cmd appops set com.xiaomi.joyose RUN_IN_BACKGROUND allow </dev/null >/dev/null 2>&1
cmd appops set com.xiaomi.joyose RUN_ANY_IN_BACKGROUND allow </dev/null >/dev/null 2>&1
_rf_fixed=0
# 若 settings.bak 仍保存了旧版覆盖前的刷新率原值，先还原再移除备份记录
if [ -f "$RUNDIR/settings.bak" ]; then
  for _rk in "system:peak_refresh_rate" "secure:user_refresh_rate" "secure:miui_refresh_rate"; do
    _orig=$(awk -F'|' -v p="$_rk" '$1==p {v=$2} END {printf "%s", v}' "$RUNDIR/settings.bak" 2>/dev/null)
    if [ -n "$_orig" ]; then
      _ns=${_rk%%:*}; _k=${_rk#*:}
      if [ "$_orig" = "null" ]; then
        settings delete "$_ns" "$_k" </dev/null >/dev/null 2>&1
      else
        settings put "$_ns" "$_k" "$_orig" </dev/null >/dev/null 2>&1
      fi
      _rf_fixed=1
    fi
  done
  grep -vE '^(system:(min_refresh_rate|peak_refresh_rate|POWER_PERFORMANCE_MODE_OPEN)|secure:(user_refresh_rate|miui_refresh_rate))\|' \
    "$RUNDIR/settings.bak" > "$RUNDIR/settings.bak.tmp" 2>/dev/null \
    && mv -f "$RUNDIR/settings.bak.tmp" "$RUNDIR/settings.bak"
fi
for _rk in "system:min_refresh_rate" "system:POWER_PERFORMANCE_MODE_OPEN"; do
  _ns=${_rk%%:*}; _k=${_rk#*:}
  _cur=$(settings get "$_ns" "$_k" 2>/dev/null | tr -d '\r')
  if [ -n "$_cur" ] && [ "$_cur" != "null" ]; then
    settings delete "$_ns" "$_k" </dev/null >/dev/null 2>&1
    _rf_fixed=1
  fi
done
# 若 peak_refresh_rate 残留 60/60.0，一并清除交还系统高刷管理
_prr=$(settings get system peak_refresh_rate 2>/dev/null | tr -d '\r')
case "$_prr" in
  60|60.0|60.00*)
    settings delete system peak_refresh_rate </dev/null >/dev/null 2>&1
    _rf_fixed=1
    ;;
esac
rm -f "$RUNDIR/sf.locked" "$RUNDIR/joyose.suppressed" "$RUNDIR/gamefps.stamp" "$RUNDIR/refresh.stamp" 2>/dev/null
[ "$_rf_fixed" = "1" ] && ui_print " 已清除旧版残留的刷新率强制设置（交还系统默认管理）"
[ -f "$RUNDIR/app_profiles.cfg" ] || printf '# K70U SmartGov 分应用档位配置 (包名=performance|balanced|powersave)\n' > "$RUNDIR/app_profiles.cfg" 2>/dev/null
chmod 0644 "$RUNDIR/app_profiles.cfg" 2>/dev/null
# v2.0.14 修复：立即解救被旧版 PPM 顺序 Bug / 污染快照锁死的 CPU 三簇频率（如 1600/1500/600MHz）
_cpu_unlocked=0
if [ -f /proc/ppm/policy/hard_userlimit_max_cpu_freq ]; then
  for _cidx in 0 1 2; do
    printf '%s -1\n' "$_cidx" > /proc/ppm/policy/hard_userlimit_max_cpu_freq 2>/dev/null
  done
  _cpu_unlocked=1
fi
for _cp in /sys/devices/system/cpu/cpufreq/policy[0-9]*; do
  [ -d "$_cp" ] || continue
  _hw=$(cat "$_cp/cpuinfo_max_freq" 2>/dev/null | tr -d '\r')
  _sc=$(cat "$_cp/scaling_max_freq" 2>/dev/null | tr -d '\r')
  case "$_hw:$_sc" in *[!0-9:]*) continue ;; esac
  if [ -n "$_hw" ] && [ -n "$_sc" ] && [ "$_sc" -lt "$_hw" ]; then
    printf '%s\n' "$_hw" > "$_cp/scaling_max_freq" 2>/dev/null && _cpu_unlocked=1
  fi
done
rm -f "$RUNDIR"/mine.* "$RUNDIR/ppm.saved" 2>/dev/null
if [ -f "$RUNDIR/backup.tsv" ]; then
  grep -vE '/scaling_max_freq\|' "$RUNDIR/backup.tsv" > "$RUNDIR/backup.tsv.tmp" 2>/dev/null \
    && mv -f "$RUNDIR/backup.tsv.tmp" "$RUNDIR/backup.tsv"
fi
[ "$_cpu_unlocked" = "1" ] && ui_print " 已解除旧版残留的 CPU/PPM 锁频状态（恢复三簇满血上限）"
# 彻底移除旁路供电并自动解救可能被旧版卡住的充电节点
for _cf in /sys/class/power_supply/battery/input_suspend; do
  if [ -f "$_cf" ] && [ "$(cat "$_cf" 2>/dev/null | tr -d '\r')" = "1" ]; then
    printf '0\n' > "$_cf" 2>/dev/null
    ui_print " 已恢复被暂停的充电节点: $_cf"
  fi
done
for _cf in /sys/class/power_supply/battery/charging_enabled /proc/mtk_battery_cmd/en_power_path; do
  if [ -f "$_cf" ] && [ "$(cat "$_cf" 2>/dev/null | tr -d '\r')" = "0" ]; then
    printf '1\n' > "$_cf" 2>/dev/null
    ui_print " 已恢复被关闭的充电节点: $_cf"
  fi
done
rm -f "$RUNDIR/bypass.state" 2>/dev/null
if [ -f "$RUNDIR/backup.tsv" ]; then
  grep -vE 'input_suspend\||charging_enabled\||en_power_path\|' "$RUNDIR/backup.tsv" > "$RUNDIR/backup.tsv.tmp" 2>/dev/null \
    && mv -f "$RUNDIR/backup.tsv.tmp" "$RUNDIR/backup.tsv"
fi
if [ -f "$RUNDIR/config.cfg" ]; then
  grep -vE '^BYPASS_(CHG|MIN_BATT|MAX_BATT)=' "$RUNDIR/config.cfg" > "$RUNDIR/config.cfg.tmp" 2>/dev/null \
    && mv -f "$RUNDIR/config.cfg.tmp" "$RUNDIR/config.cfg"
fi
# 先记录现场：有没有停用标记 / 旧守护，决定后面要不要播报（避免无中生有）
_had_disabled=0
_had_daemon=0
if [ -f "$RUNDIR/disabled" ] || [ -f "$MODPATH/disable" ] || \
   [ -f "/data/adb/modules/k70u_smartgov/disable" ] || [ -f "/data/adb/modules_update/k70u_smartgov/disable" ]; then
  _had_disabled=1
fi
[ -f "$RUNDIR/scened.pid" ] && _had_daemon=1
echo 0 > "$RUNDIR/boot_count" 2>/dev/null
rm -f "$RUNDIR/disabled" "$RUNDIR/scened.pid" "$MODPATH/disable" "/data/adb/modules/k70u_smartgov/disable" 2>/dev/null
rmdir "$RUNDIR/scened.lock" 2>/dev/null

# 安装器默认 0644，给脚本补执行权限
for f in "$MODPATH"/bin/*.sh "$MODPATH"/action.sh "$MODPATH"/uninstall.sh \
         "$MODPATH"/post-fs-data.sh "$MODPATH"/service.sh \
         "$MODPATH"/boot-completed.sh "$MODPATH"/customize.sh; do
  [ -f "$f" ] && chmod 0755 "$f" 2>/dev/null
done
[ -f "$MODPATH/system.prop" ] && chmod 0644 "$MODPATH/system.prop"
[ -f "$MODPATH/config.cfg" ] && chmod 0644 "$MODPATH/config.cfg"

ui_print " "
ui_print " 默认档位: auto（按 时间/电量/充电/屏幕/温度/分应用 自动切换）"
ui_print " 配置文件: $RUNDIR/config.cfg"
ui_print " 管理命令: su -c 'sh /data/adb/modules/k70u_smartgov/bin/ctl.sh status'"
ui_print " 管理器内点 Action 循环切档，WebUI 支持实时遥测与分应用策略"
ui_print " 重要提醒: 请勿与 Scene 等调度工具同时开启频率控制（双路径会打架）"
# 若当前已开机（如临时 Root 覆盖刷入），立即清理旧游离守护并拉起新版生效
if [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ]; then
  sh "$MODPATH/bin/ctl.sh" daemon-stop >/dev/null 2>&1
  sh "$MODPATH/bin/gpu.sh" release >/dev/null 2>&1
  sh "$MODPATH/bin/ctl.sh" enable >/dev/null 2>&1
  if [ "$_had_daemon" = "1" ]; then
    ui_print " 已清理旧守护并拉起新版（当前已开机，配置与守护即时生效）"
  else
    ui_print " 已即时拉起守护（当前已开机，无需等待下次开机）"
  fi
fi
# v2.0.11 安装兜底：清除 guard 自动停用残留（缺失 service.sh 导致 boot_count 永不清零误停用）
rm -f "$RUNDIR/disabled" 2>/dev/null
rm -f "$MODPATH/disable" /data/adb/modules/k70u_smartgov/disable /data/adb/modules_update/k70u_smartgov/disable 2>/dev/null
echo 0 > "$RUNDIR/boot_count" 2>/dev/null
[ "$_had_disabled" = "1" ] && ui_print " 已清除停用标记（guard 误停用恢复）"

ui_print " 建议重启一次让新版脚本完整接管；所有改动可一键还原"
ui_print "------------------------------------------"
