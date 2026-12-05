#!/system/bin/sh
# K70U SmartGov - Action 按钮（KernelSU / Magisk 管理器点「操作」触发）
MODDIR=${0%/*}
CTL="$MODDIR/bin/ctl.sh"

if [ -f "$CTL" ]; then
  sh "$CTL" cycle
else
  echo "ctl.sh 不存在"
fi
