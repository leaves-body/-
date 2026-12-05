#!/system/bin/sh
# K70U SmartGov - late_start 启动脚本（v2.0.11 补回，缺失会导致 guard 误判自动停用）
MODDIR=${0%/*}
RUNDIR=/data/adb/k70u_smartgov
CTL="$MODDIR/bin/ctl.sh"
mkdir -p "$RUNDIR/log" 2>/dev/null

# 1) 已进入 late_start → 清 guard 计数（post-fs-data 的 boot_count 不再累计）
echo 0 > "$RUNDIR/boot_count" 2>/dev/null

# 2) 自愈：guard 自动停用会同时写 $MODDIR/disable + $RUNDIR/disabled
#    （手动 ctl.sh disable 只写 $RUNDIR/disabled，不在此强制恢复，尊重用户选择）
if [ -f "$MODDIR/disable" ]; then
  rm -f "$MODDIR/disable" "$RUNDIR/disabled" 2>/dev/null
  echo "[$(date '+%m-%d %H:%M:%S')] [service] 检测到 guard 停用残留，已自动恢复" >> "$RUNDIR/log/module.log" 2>/dev/null
fi

# 3) 拉起调度：应用档位 + 守护进程
if [ -f "$CTL" ] && [ ! -f "$RUNDIR/disabled" ]; then
  sh "$CTL" apply boot >/dev/null 2>&1
fi

exit 0
