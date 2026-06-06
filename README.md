# rpi5-zram-page-size-test

Validation of zram `PAGE_SIZE` compile-time checks on **Raspberry Pi 5** (BCM2712), comparing **4 KiB** and **16 KiB** ARM64 kernels.

## Patch Under Test

The kernel change replaces runtime `ZRAM_PARTIAL_IO` logic with compile-time `PAGE_SIZE` checks in `drivers/block/zram/zram_drv.c`:

- **`is_partial_io()`** — on 4 KiB kernels always returns `false`; on larger page sizes returns `true` when `bvec->bv_len != PAGE_SIZE`.
- **`read_from_bdev()` sync path** (`parent == NULL`) — `WARN_ON_ONCE(PAGE_SIZE == 4096)`; allowed only on non-4 KiB builds.
- Optional bring-up: `pr_debug_ratelimited()` on partial I/O and sync backing reads (`CONFIG_DYNAMIC_DEBUG=y`).

## Test Environment

| Item | Value |
|------|-------|
| Board | Raspberry Pi 5 (BCM2712) |
| OS | Raspberry Pi OS Lite, 64-bit |
| Build host | Ubuntu 24.04, `aarch64-linux-gnu-gcc` |
| Kernel tree | Raspberry Pi `rpi-6.12.y` |
| CPU governor | `performance` (2400 MHz on all 4 cores) |
| CPU affinity | `taskset -c 0-3` for all `dd` workloads |

## Results Summary

| Kernel | `uname -r` | `PAGE_SIZE` | Test A (full-page) | Test B (sub-page) | Test C (writeback) | zram WARN |
|--------|------------|-------------|--------------------|--------------------|---------------------|-----------|
| **16 KiB** | `6.12.92-v8-16k+` | 16384 | PASS | PASS | PASS (`bd_reads=100`) | None |
| **4 KiB** | `6.12.92-v8-4k+` | 4096 | PASS | PASS (regression) | PASS (`bd_reads=161`) | None |

### Pass Criteria

**16 KiB kernel (required):**

- `getconf PAGESIZE` = `16384`
- Full-page, sub-page, and writeback-backed reads all succeed
- `bd_stat` shows backing reads after Test C
- No zram `WARNING` in `dmesg`

**4 KiB kernel (required):**

- `getconf PAGESIZE` = `4096`
- Test A succeeds; Tests B/C are regression checks
- Partial-path success is **not** required by design (`is_partial_io()` always false)
- No `WARN_ON_ONCE(PAGE_SIZE == 4096)` in `dmesg`

## Repository Layout

```text
scripts/zram-page-test.sh   # Automated test script
logs/16k/                   # 16 KiB kernel run logs
logs/4k/                    # 4 KiB kernel run logs
```

## Running the Test

On the Pi (after booting the target kernel):

```bash
scp scripts/zram-page-test.sh pi@pi5.local:/tmp/
ssh pi@pi5.local 'chmod +x /tmp/zram-page-test.sh && sudo /tmp/zram-page-test.sh /tmp/zram-test.log'
```

The script:

1. Sets CPU governor to `performance` and max frequency
2. Binds I/O with `taskset -c 0-3`
3. Temporarily releases system zram swap on `/dev/zram0`
4. Configures zram with writeback backing via a **loop block device**
5. Runs Tests A/B/C from the validation matrix
6. Prints pass/fail criteria and restores swap when possible

## Important Notes

### Backing device must be a block device

This kernel's `backing_dev_store()` accepts **block devices only** (`S_ISBLK`). A plain file path will fail. The test script uses:

```bash
truncate -s 1G /tmp/zram-backing.img
losetup --find --show /tmp/zram-backing.img   # e.g. /dev/loop0
echo /dev/loop0 > /sys/block/zram0/backing_dev
```

### Writeback sysfs command

Use `echo idle > /sys/block/zram0/writeback`, not `type=idle`.

### Pi 5 kernel image

Deploy the built `Image` to `/boot/firmware/kernel_2712.img` (not `kernel8.img`).

### Kernel config highlights

```
CONFIG_ZRAM=y
CONFIG_ZRAM_WRITEBACK=y
CONFIG_DYNAMIC_DEBUG=y
CONFIG_DEBUG_FS=y
CONFIG_ARM64_16K_PAGES=y   # or CONFIG_ARM64_4K_PAGES=y
```

## Build Quick Reference

```bash
export ARCH=arm64
export CROSS_COMPILE=aarch64-linux-gnu-

# 16 KiB
./scripts/config --file .config --disable ARM64_4K_PAGES --enable ARM64_16K_PAGES
make olddefconfig && make -j"$(nproc)" Image modules

# 4 KiB
./scripts/config --file .config --enable ARM64_4K_PAGES --disable ARM64_16K_PAGES
make olddefconfig && make -j"$(nproc)" Image modules
```

## References

- [Raspberry Pi kernel](https://github.com/raspberrypi/linux) (`rpi-6.12.y`)
- zram driver: `drivers/block/zram/zram_drv.c`
- Pi 5 device tree: `arch/arm64/boot/dts/broadcom/bcm2712-rpi-5-b.dtb`

## Author

[davewu100](https://github.com/davewu100)
