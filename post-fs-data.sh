#!/system/bin/sh
# BLOCKING stage — 保持最小化：只做 bootloop 回滚计数，不写任何内核节点。
# 内核节点由 service.sh / 守护进程在 late_start 之后再写。
MODDIR=${0%/*}
RUNDIR=/data/adb/k70u_smartgov
mkdir -p "$RUNDIR/log" 2>/dev/null

# 仅当上次实际修改过内核节点（存在 backup.tsv）时才做回滚计数，避免临时 Root 误触发停用
[ -f "$RUNDIR/backup.tsv" ] || exit 0

CNT=$RUNDIR/boot_count
n=0
[ -f "$CNT" ] && n=$(cat "$CNT" 2>/dev/null)
case "$n" in
  ''|*[!0-9]*) n=0 ;;
esac
n=$((n + 1))
echo "$n" > "$CNT" 2>/dev/null

# service.sh 在 late_start 成功时清零。连续 5 次未进入 late_start 才自动停用。
if [ "$n" -ge 5 ]; then
  echo "[$(date '+%m-%d %H:%M:%S')] [guard] 连续 5 次未进入 late_start，自动停用并还原内核参数" >> "$RUNDIR/log/module.log" 2>/dev/null
  touch "$MODDIR/disable" 2>/dev/null
  touch "$RUNDIR/disabled" 2>/dev/null
  # 此阶段 framework 未就绪（不能用 settings），只还原内核节点；
  # settings.bak 保留，开机后 ctl.sh restore 可补还原。
  if [ -f "$RUNDIR/backup.tsv" ]; then
    while IFS='|' read -r node val; do
      [ -n "$node" ] && [ -f "$node" ] || continue
      case "$node" in
        */input_suspend) printf '0\n' > "$node" 2>/dev/null ;;
        */charging_enabled|*/en_power_path) printf '1\n' > "$node" 2>/dev/null ;;
        *) printf '%s\n' "$val" > "$node" 2>/dev/null ;;
      esac
    done < "$RUNDIR/backup.tsv"
  fi
  # v2.0.12：保存只读现场快照，便于事后定位（不写任何内核节点）
  {
    echo "=== guard 触发 $(date '+%m-%d %H:%M:%S') boot_count=$n ==="
    echo "--- uptime ---"; cat /proc/uptime 2>/dev/null
    echo "--- dmesg tail ---"; dmesg 2>/dev/null | tail -n 60
    echo "--- ppm hard_userlimit ---"; cat /proc/ppm/policy/hard_userlimit_max_cpu_freq 2>/dev/null
    echo "--- cpufreq ---"
    for _gp in /sys/devices/system/cpu/cpufreq/policy*; do
      [ -d "$_gp" ] || continue
      printf '%s max=%s hw=%s gov=%s\n' "${_gp##*/}" \
        "$(cat "$_gp/scaling_max_freq" 2>/dev/null)" \
        "$(cat "$_gp/cpuinfo_max_freq" 2>/dev/null)" \
        "$(cat "$_gp/scaling_governor" 2>/dev/null)"
    done
    echo "--- module dir ---"; ls -la "$MODDIR" 2>/dev/null
    echo "--- recent module.log ---"; tail -n 40 "$RUNDIR/log/module.log" 2>/dev/null
  } > "$RUNDIR/log/guard-snapshot.log" 2>&1
  echo 0 > "$CNT" 2>/dev/null
fi
exit 0
