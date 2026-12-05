#!/system/bin/sh
# K70U SmartGov - BOOT_COMPLETED 钩子：开机完成后补齐应用（部分节点开机期写入会被还原）
MODDIR=${0%/*}
RUNDIR=/data/adb/k70u_smartgov
CTL="$MODDIR/bin/ctl.sh"

echo 0 > "$RUNDIR/boot_count" 2>/dev/null

if [ -f "$MODDIR/disable" ]; then
  rm -f "$MODDIR/disable" "$RUNDIR/disabled" 2>/dev/null
  echo "[$(date '+%m-%d %H:%M:%S')] [boot-completed] guard 停用残留已自动恢复" >> "$RUNDIR/log/module.log" 2>/dev/null
fi

if [ -f "$CTL" ] && [ ! -f "$RUNDIR/disabled" ]; then
  sh "$CTL" refresh >/dev/null 2>&1
  sh "$CTL" daemon-start >/dev/null 2>&1
fi

exit 0
