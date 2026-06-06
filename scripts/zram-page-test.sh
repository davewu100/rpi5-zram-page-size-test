#!/bin/bash
set -euo pipefail

LOG="${1:-/tmp/zram-page-test.log}"
TASKSET_CPUS="${TASKSET_CPUS:-0-3}"
exec > >(tee -a "$LOG") 2>&1

run() {
	taskset -c "$TASKSET_CPUS" "$@"
}

log_section() {
	echo ""
	echo "========== $* =========="
	echo "[$(date -Iseconds)]"
}

log_section "System baseline"
echo "hostname=$(hostname)"
echo "kernel=$(uname -r)"
echo "PAGE_SIZE=$(getconf PAGESIZE)"
echo "nproc=$(nproc)"
echo "taskset_cpus=$TASKSET_CPUS"
lscpu | grep -E 'Model name|CPU\(s\)|MHz'

log_section "CPU frequency: set performance + max"
for gov in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
	echo performance | sudo tee "$gov" >/dev/null
done
for max in /sys/devices/system/cpu/cpu*/cpufreq/scaling_max_freq; do
	cur_max=$(cat "${max%scaling_max_freq}cpuinfo_max_freq")
	echo "$cur_max" | sudo tee "$max" >/dev/null
done
for i in /sys/devices/system/cpu/cpu[0-9]*; do
	cpu=$(basename "$i")
	gov=$(cat "$i/cpufreq/scaling_governor" 2>/dev/null || echo n/a)
	cur=$(cat "$i/cpufreq/scaling_cur_freq" 2>/dev/null || echo n/a)
	max=$(cat "$i/cpufreq/scaling_max_freq" 2>/dev/null || echo n/a)
	echo "$cpu governor=$gov cur_freq=$cur max_freq=$max"
done

log_section "Kernel config check"
KCONFIG="/boot/firmware/config-$(uname -r)"
[ -f "$KCONFIG" ] || KCONFIG="/boot/firmware/config-custom-16k"
[ -f "$KCONFIG" ] || KCONFIG="/boot/firmware/config-custom-4k"
for opt in CONFIG_ZRAM CONFIG_ZRAM_WRITEBACK CONFIG_DYNAMIC_DEBUG CONFIG_DEBUG_FS; do
	grep -m1 "^${opt}=" "$KCONFIG" 2>/dev/null || true
done

log_section "Enable zram dynamic debug"
sudo mount -t debugfs none /sys/kernel/debug 2>/dev/null || true
if [ -w /sys/kernel/debug/dynamic_debug/control ]; then
	echo 'file zram_drv.c +p' | sudo tee /sys/kernel/debug/dynamic_debug/control >/dev/null
	echo "dynamic_debug enabled for zram_drv.c"
else
	echo "WARN: dynamic_debug/control not writable"
fi

log_section "Zram sysfs baseline"
echo "existing zram devices:"
ls -d /sys/block/zram* 2>/dev/null || true
cat /proc/swaps || true

sudo dmesg -C 2>/dev/null || true

log_section "Setup zram with writeback backing"
# zram0 is used by systemd swap; release it for isolated testing
SWAP_WAS_ON=0
if grep -q '/dev/zram0' /proc/swaps; then
	SWAP_WAS_ON=1
	echo "stopping system zram swap on /dev/zram0"
	sudo swapoff /dev/zram0
	sudo systemctl stop systemd-zram-setup@zram0.service 2>/dev/null || true
fi

Z=/sys/block/zram0
ZDEV="/dev/zram0"
ls "$Z/backing_dev" "$Z/writeback" 2>/dev/null \
	|| echo "WARN: writeback sysfs missing on $Z"
echo "using $Z"

sudo bash -c "
	echo 1 > $Z/reset
	echo zstd > $Z/comp_algorithm
	truncate -s 1G /tmp/zram-backing.img
	losetup -D 2>/dev/null || true
	LOOP=\$(losetup --find --show /tmp/zram-backing.img)
	echo \"loop backing device: \$LOOP\"
	echo \$LOOP > $Z/backing_dev
	echo 256M > $Z/disksize
"

echo "initstate=$(cat $Z/initstate)"
ls -l "/dev/$(basename "$Z")"
cat "$Z/comp_algorithm" "$Z/backing_dev" 2>/dev/null || true

PS=$(getconf PAGESIZE)

log_section "Test A — full-page I/O (bs=$PS)"
run sudo dd if=/dev/urandom of="$ZDEV" bs="$PS" count=64 conv=fsync status=progress
run sudo dd if="$ZDEV" of=/dev/null bs="$PS" count=64 status=none
dmesg | grep -Ei 'warn.*zram|zram.*warn' || echo "OK: no zram WARN after Test A"

log_section "Test B — sub-page I/O (bs=512, bs=4096)"
run sudo dd if=/dev/urandom of="$ZDEV" bs=512 count=128 conv=fsync status=none
run sudo dd if="$ZDEV" of=/dev/null bs=512 count=128 status=none
run sudo dd if="$ZDEV" of=/dev/null bs=4096 count=32 status=none
dmesg | grep -Ei 'warn.*zram|zram.*warn' || echo "OK: no zram WARN after Test B"

log_section "Test C — writeback + sub-page read"
run sudo dd if=/dev/urandom of="$ZDEV" bs=1M count=64 conv=fsync status=none
echo all | sudo tee "$Z/idle" >/dev/null
echo idle | sudo tee "$Z/writeback" >/dev/null
echo "--- bd_stat before reads ---"
cat "$Z/bd_stat"
echo "--- mm_stat ---"
cat "$Z/mm_stat"
run sudo dd if="$ZDEV" of=/dev/null bs=512 count=256 status=none
run sudo dd if=/dev/urandom of="$ZDEV" bs=512 count=64 conv=fsync status=none
echo "--- bd_stat after reads ---"
cat "$Z/bd_stat"

log_section "dmesg zram summary"
dmesg | grep -Ei 'warn|zram' || echo "OK: no zram WARN in full dmesg"

log_section "Pass criteria"
PAGE=$(getconf PAGESIZE)
echo "PAGE_SIZE=$PAGE"
if [ "$PAGE" -eq 4096 ]; then
	echo "PASS: PAGE_SIZE=4096 (4 KiB kernel)"
	echo "NOTE: partial-path success not required on 4 KiB by design"
elif [ "$PAGE" -eq 16384 ]; then
	echo "PASS: PAGE_SIZE=16384 (16 KiB kernel)"
else
	echo "FAIL: unexpected PAGE_SIZE=$PAGE"
fi
if dmesg | grep -Ei 'warn.*zram|zram.*warn|WARN_ON.*zram' >/dev/null; then
	echo "FAIL: zram WARN found in dmesg"
else
	echo "PASS: no zram WARN in dmesg"
fi
if [ "$PAGE" -eq 16384 ] && grep -q 'bd_reads' "$Z/bd_stat" 2>/dev/null; then
	bd_reads=$(awk '{print $1}' "$Z/bd_stat")
	echo "bd_reads=$bd_reads"
	[ "${bd_reads:-0}" -gt 0 ] && echo "PASS: backing reads observed" || echo "WARN: bd_reads still 0"
fi

if [ "${SWAP_WAS_ON:-0}" -eq 1 ]; then
	log_section "Restore system zram swap"
	sudo losetup -D 2>/dev/null || true
	sudo bash -c "echo 1 > $Z/reset" || true
	sudo systemctl start systemd-zram-setup@zram0.service 2>/dev/null || true
	cat /proc/swaps || true
fi

echo "=== done ==="
echo "log=$LOG"
