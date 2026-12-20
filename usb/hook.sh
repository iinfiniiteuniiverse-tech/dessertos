# dessert pre-Android hook: sourced by stage0 just before switch_root (Android root at /new,
# helpers log/fail/shell and $G=/dessert/dessert available). Edit freely, no kernel rebuild needed.

# /dev/null must be the character device (1,3). Kernel #46's stage0 runs `echo ... > /proc/sys/kernel/printk 2>/dev/null` on the empty /dev
# tmpfs BEFORE its `mknod /dev/null`: the redirect creates /dev/null as a REGULAR FILE and the mknod then fails with "File exists".
# Android inherits that file: everything written to "/dev/null" piles up in it, and fds on it have moving offsets. zygote_next audits
# every fd of each SpawnSubspecies child against what it saved at start (including the file offset of fds 0-2), rejects them, and the
# child dies with "Reinitialization" / EBADF: Chrome's sandboxed processes and WebView renderers never start, system_server's
# single process-start thread then stalls, and every app freezes (HANDOFF.md 2026-11-16). Our own logs showed it all along: every AVC
# on /dev/null in the Vostro 3400 bundle has tclass=file (a character device is chr_file) and tcontext tmpfs, not null_device.
# Found by itakosu55 (fork branch fix-zygote-next-dev-null). stage0_init.sh now creates the nodes first, but that needs a kernel
# rebuild; this repairs it on every kernel. New node first, renamed over the file: if mknod fails, the old /dev/null stays.
if [ ! -c /dev/null ]; then
  rm -f /dev/.dessert-null
  if mknod -m 666 /dev/.dessert-null c 1 3 && mv -f /dev/.dessert-null /dev/null && [ -c /dev/null ]; then
    log "hook: /dev/null was a regular file (stage0 bug), recreated as the character device"
  else
    rm -f /dev/.dessert-null
    log "hook: /dev/null is not a character device and could not be recreated"
  fi
fi

# Updater lab test (branch lab/updater-test only, never on main): the published test update changes this number
log "hook: Project Dessert x86 lab marker 91"

# Reset one-shot MODE=live back to MODE=ask so subsequent boots prompt the user
if [ -f "$G/dessert.cfg" ] && grep -q '^MODE=live' "$G/dessert.cfg" 2>/dev/null; then
  sed -i 's/^MODE=live/MODE=ask/' "$G/dessert.cfg" 2>/dev/null || true
  sync 2>/dev/null || true
fi

# --- device name --- (tools/test_device_name.sh runs this part)
# Device name (DEVICE_MODEL in dessert.cfg): "Model" and "Device name" in Settings > About, and the name other devices see.
# auto (the default, also when dessert.cfg has no DEVICE_MODEL line) = this PC's maker and model from the firmware (DMI), e.g.
# "Dell Latitude 7320 Detachable"; empty (DEVICE_MODEL=) = Google's own ("ASUS Googlebook 14"); anything else = that name.
# Resolved here, before dessert.rc is written: its dessert_devname service and the build.prop rewrite use the result.
dessert_dmi() { tr -d '\000\r' < "${DESSERT_DMI_DIR:-/sys/class/dmi/id}/$1" 2>/dev/null | tr '\n\t' '  ' | sed -e 's/  */ /g' -e 's/^ //; s/ $//'; }
dessert_dmi_junk() { case "$1" in ''|None|'Default string'|'System Product Name'|'System Version'|'System manufacturer'|'To be filled by O.E.M.'|O.E.M.|'All Series') return 0;; esac; return 1; }
dessert_name_clean() { # keeps letters, digits, space and ._+-; at most 40 characters, cut at a word
  printf '%s\n' "$1" | tr -c 'A-Za-z0-9 ._+\n-' ' ' | sed -e 's/  */ /g' -e 's/^[^A-Za-z0-9]*//' -e 's/ *$//' \
    | awk '{ if (length($0) > 40) { s = substr($0, 1, 41); if (!sub(/ [^ ]*$/, "", s)) s = substr($0, 1, 40); $0 = s } print }'
}
dessert_device_model() { # prints "Maker Model" from DMI, or nothing
  _vend=$(dessert_dmi sys_vendor); _prod=$(dessert_dmi product_name); _ver=$(dessert_dmi product_version)
  dessert_dmi_junk "$_vend" && _vend=
  case "$_vend" in
    Dell*) _vend=Dell ;;
    LENOVO|Lenovo*) _vend=Lenovo ;;
    HP|Hewlett-Packard*|'HP '*) _vend=HP ;;
    ASUSTeK*|ASUS*) _vend=ASUS ;;
    Acer*) _vend=Acer ;;
    'Microsoft Corporation') _vend=Microsoft ;;
    'Samsung Electronics'*|SAMSUNG*) _vend=Samsung ;;
    'Micro-Star International'*) _vend=MSI ;;
    *) _vend=$(printf '%s\n' "$_vend" | sed -E 's/,? *(Inc\.?|Corporation|Corp\.?|Co\., *Ltd\.?|Ltd\.?|GmbH|LLC)$//') ;;
  esac
  # Lenovo keeps the machine type (e.g. 20XW0026GE) in product_name and the name people know in product_version.
  [ "$_vend" = Lenovo ] && ! dessert_dmi_junk "$_ver" && _prod=$_ver
  dessert_dmi_junk "$_prod" && return 0
  case "$_prod" in "$_vend"*) _m=$_prod ;; *) _m="$_vend $_prod" ;; esac   # "HP EliteBook 840 G7" names its maker already
  # The app's pattern for this field (and dessert.rc's quoting): letters, digits, space and ._+-, at most 40 characters.
  dessert_name_clean "$_m"
}
[ -n "${DEVICE_MODEL+x}" ] || DEVICE_MODEL=auto
if [ "$DEVICE_MODEL" = auto ]; then
  DEVICE_MODEL=$(dessert_device_model)
  log "hook: device name: ${DEVICE_MODEL:-Google's own (the firmware names no model)} (DEVICE_MODEL=auto)"
else
  # A hand-edited dessert.cfg may hold characters dessert.rc cannot quote: keep what the app allows.
  DEVICE_MODEL=$(dessert_name_clean "$DEVICE_MODEL")
  log "hook: device name: ${DEVICE_MODEL:-Google's own (DEVICE_MODEL is empty)}"
fi
# --- end device name ---

# The dessert FAT volume (the stick, or the NVMe install's DESSERTSYS): report the previous shutdown and run a read-only fsck.fat when it was not
# clean (fat-check.txt), and start the watcher that remounts it read-only at init's last shutdown step, so the next boot finds it clean.
# usb/stick_fat.sh; dessert.cfg FAT_FSCK=auto|1|0, FAT_CLEAR_DIRTY=1|0, FAT_REPAIR_LOGS=1|0, FAT_SHUTDOWN_RO=1|0, FAT_SHUTDOWN_SYSRQ=1|0. Reports: fat-check.txt,
# fat-shutdown.txt (armed now; failures appended at shutdown).
if [ -f $G/stick_fat.sh ] && . $G/stick_fat.sh; then
  dessert_fat_boot_check "$DEV" /dessert "$L"
  dessert_fat_start_shutdown_watch "$DEV" /dessert "$L"
else
  log "hook: fat: dessert/stick_fat.sh missing: no FAT check, no read-only remount at shutdown"
fi

# /data checkpoint while a system update is tried (usb/data_checkpoint.sh, dessert.cfg DATA_CHECKPOINT): first settle a checkpoint an earlier
# start left on DESSERT_DATA (undo it after a rollback or a failed try, else keep it), which must come before stage0's fsck of DESSERT_DATA
# (after this hook); then, on a tried start, wrap stage0's /data mount so /data runs on a dm-bow device until sysupdate.sh boot-ok.
if [ "$FROM" = nvme ] && [ -f $G/data_checkpoint.sh ] && . $G/data_checkpoint.sh; then
  dessert_dcp_settle
  dessert_dcp_arm
fi

# Library patches. patched/MANIFEST (written by tools/port_build.py) has one line per patch: kind, the path in the Android root
# (/new/...), the sha256 of the exact original the patch was made from, and the patched file (relative to dessert/). A patch is
# bound only over a file with that hash, so a new Google build never gets a stale patch: the line says "NOT patched" and shows
# the hash it found, which is what tools/port_build.sh needs to regenerate the patch. kind "early" = also bound by early_patch.sh
# before the first dmctl (then already mounted here), "apex" lines belong to apex_patch.sh.
dessert_bind_patches() {
  gp_ok=0; gp_bad=0
  if [ ! -f $G/patched/MANIFEST ]; then
    log "hook: PATCH-STATUS patched/MANIFEST missing: no library patches (SHA-NI/AVX-VNNI code will be emulated, very slow)"
    return 0
  fi
  while read -r gp_kind gp_target gp_want gp_file gp_rest; do
    case $gp_kind in early|bind) ;; *) continue;; esac
    if grep -q " $gp_target " /proc/mounts; then
      log "hook: $gp_target already patched (early_patch.sh)"; gp_ok=$((gp_ok+1))
    elif [ ! -f $G/$gp_file ]; then
      log "hook: $gp_target NOT patched (missing $gp_file)"; gp_bad=$((gp_bad+1))
    elif [ ! -f $gp_target ]; then
      log "hook: $gp_target NOT patched (not in this Google build)"; gp_bad=$((gp_bad+1))
    else
      gp_have=$(sha256sum $gp_target | cut -d' ' -f1)
      if [ "$gp_have" != "$gp_want" ]; then
        log "hook: $gp_target NOT patched (original is $gp_have, patch was made for $gp_want: run tools/port_build.sh)"; gp_bad=$((gp_bad+1))
      elif mount --bind $G/$gp_file $gp_target; then
        log "hook: patched $gp_target ($gp_file) active"; gp_ok=$((gp_ok+1))
      else
        log "hook: $gp_target NOT patched (bind mount failed)"; gp_bad=$((gp_bad+1))
      fi
    fi
  done < $G/patched/MANIFEST
  log "hook: PATCH-STATUS $gp_ok applied, $gp_bad not applied"
}
# Google's userspace needs AVX2: the dynamic linker and bionic libc (__linker_init: vxorps/vmovups ymm, vpbroadcastb)
# use AVX2 instructions, and the kernel's emulator only covers the newer extensions (GFNI, VNNI, SHA-NI, ...),
# not baseline AVX/AVX2. A CPU without AVX2 (Celeron/Pentium/Atom, or 2nd/3rd Gen Sandy/Ivy Bridge) kills init
# with SIGILL (exitcode=0x00000004), leading to a kernel panic. Say so on screen instead.
# REQUIRE_AVX=0 in dessert.cfg boots anyway.
if [ "${REQUIRE_AVX:-1}" != 0 ]; then
  if ! grep -qw avx2 ${CPUINFO:-/proc/cpuinfo}; then
    log "CPU: $(grep -m1 'model name' ${CPUINFO:-/proc/cpuinfo})"
    if ! grep -qw avx ${CPUINFO:-/proc/cpuinfo}; then
      fail "this CPU has no AVX, so Google's init cannot run on it (not fixable by drivers). Power off, or type exit to try anyway (REQUIRE_AVX=0 in dessert.cfg skips this check)."
    else
      fail "this CPU lacks AVX2 instruction support (Sandy/Ivy Bridge 2nd/3rd Gen). Google's userspace executes AVX2 (vpbroadcastb) in init/linker64, requiring Intel 4th Gen Haswell / 6th Gen Skylake+ or AMD Zen. Power off, or type exit to try anyway (REQUIRE_AVX=0 in dessert.cfg skips this check)."
    fi
  fi
  # tzcnt and lzcnt (BMI1, ABM) are encoded as rep bsf / rep bsr: a CPU without them runs the old instruction, with a wrong
  # result and no SIGILL (NORD-LABS/gbos-tremont). Every real AVX2 CPU has both; a VM with a hand-picked CPU model may not.
  grep -qw avx2 ${CPUINFO:-/proc/cpuinfo} && for _cpu_f in bmi1 abm; do
    grep -qw "$_cpu_f" ${CPUINFO:-/proc/cpuinfo} || fail "this CPU (or VM CPU model) reports AVX2 but no $_cpu_f: Google's code would silently compute wrong results (tzcnt/lzcnt run as bsf/bsr). Use a full CPU model (QEMU: -cpu host or Haswell or newer), or type exit to try anyway (REQUIRE_AVX=0 in dessert.cfg skips this check)."
  done
fi

# zram is a module here (=m in Google's config too); mmd_setup aborts without /sys/block/zram0.
modprobe zram && log "hook: zram loaded" || log "hook: modprobe zram FAILED"

# Speakup synth probing without serial hardware causes kernel panic on modern platforms: disable synth probe
[ -e /sys/accessibility/speakup/synth ] && echo "none" > /sys/accessibility/speakup/synth 2>/dev/null

# Generic hardware bring-up (Project Dessert x86 for any Intel gen6+ laptop): usb/hwdetect.sh binds the full module tree from
# dessert/modules, coldplugs every device by modalias (Wi-Fi, Bluetooth, audio, input, hotkeys, backlight, ...),
# with firmware from dessert/firmware, and writes hwdetect.txt. Falls back to the original Latitude 5300 sequence
# (below) when a stick has no dessert/modules.
FWP=/sys/module/firmware_class/parameters/path
if [ "$HWDETECT" != 0 ] && [ -f $G/hwdetect.sh ] && [ -d $G/modules/lib/modules ]; then
  . $G/hwdetect.sh
  dessert_hwdetect 15
  dessert_volkeys_load
  dessert_lid_guard_load
  dessert_wwan_load
  # zram (Android's mmd_setup aborts without it, see "zram setup failed" in crash.txt) must be loadable: when it is not in the
  # initramfs the early modprobe above fails, and the module tree from the stick is mounted only now.
  grep -q '^zram ' /proc/modules || { modprobe zram && log "hook: zram loaded (after hwdetect)" || log "hook: modprobe zram FAILED (after hwdetect)"; }
  # Late firmware requests (after switch_root) see the stick as /postinstall.
  echo -n /postinstall/dessert/firmware > $FWP
else
  # Wi-Fi: CNVi 9560/9462 (8086:9df0) needs iwlwifi-9000-pu-b0-jf-b0-46.ucode (linux-firmware), which
  # Google's vendor image doesn't carry. Point the firmware loader at the stick, load the driver, and
  # wait for the firmware so it isn't requested after switch_root (where /dessert no longer exists).
  # Afterwards point it at the same folder as seen from Android (/postinstall = the stick).
  FWP=/sys/module/firmware_class/parameters/path
  if [ -f $G/firmware/iwlwifi-9000-pu-b0-jf-b0-46.ucode ]; then
    echo -n $G/firmware > $FWP
    modprobe iwlmvm && log "hook: iwlmvm loaded" || log "hook: modprobe iwlmvm FAILED"
    i=0; while [ $i -lt 15 ] && ! dmesg | grep -q 'iwlwifi.*loaded firmware version'; do sleep 1; i=$((i+1)); done
    log "hook: wifi after ${i}s: $(dmesg | grep -m1 -o 'iwlwifi.*loaded firmware version.*') ifaces: $(ls /sys/class/net | tr '\n' ' ')"
    echo -n /postinstall/dessert/firmware > $FWP
  fi

  # Bluetooth: the 9560's Bluetooth is a USB device (8087:0aaa) and needs btusb, which Google's kernel
  # (PCIe Bluetooth) doesn't build. dessert/kmod/ has btusb/btintel/btrtl from our tree; bluetooth and btbcm
  # are in the initramfs. Firmware: intel/ibt-17-16-1.sfi/.ddc in dessert/firmware.
  if [ -f $G/kmod/btusb.ko ]; then
    [ -f $G/firmware/intel/ibt-17-16-1.sfi ] || log "hook: Bluetooth firmware intel/ibt-17-16-1.sfi missing"
    # btintel loads the firmware during probe, i.e. right now: the loader must look on this volume
    # ($G), not at /postinstall, which only exists after switch_root.
    echo -n $G/firmware > $FWP
    modprobe bluetooth && modprobe btbcm && insmod $G/kmod/btintel.ko && insmod $G/kmod/btrtl.ko \
      && insmod $G/kmod/btusb.ko && log "hook: btusb loaded ($(ls /sys/class/bluetooth 2>/dev/null | tr '\n' ' '))" \
      || log "hook: btusb load FAILED: $(dmesg | grep -iE 'btusb|btintel|bluetooth' | tail -2 | tr '\n' ' ')"
    i=0; while [ $i -lt 20 ] && ! dmesg | grep -qE 'hci0: (Firmware loaded|Failed to load Intel firmware)'; do sleep 1; i=$((i+1)); done
    log "hook: bluetooth: $(dmesg | grep -oE 'hci0: (Firmware loaded in [0-9]+ usecs|Failed to load Intel firmware[^)]*\)|Found device firmware: [^ ]+)' | tr '\n' ' ')"
    echo -n /postinstall/dessert/firmware > $FWP
  fi
fi

# Optional compressed swap in RAM (zram). Off by default: Google's mmd (which would set up 24 GB zram plus disk writeback) is
# removed below, so zram0 exists but nothing swaps on it. ZRAM in dessert.cfg: 0/empty off, 1 = half the RAM, N% of the RAM
# (1-200), or a size like 4G / 2048M. ZRAM_ALGO: lz4 (default, fastest), zstd (smaller), lzo-rle (kernel default).
# Set up here, before Android starts; swap is kernel-wide, so it stays on after switch_root. No writeback to any disk.
# dessert_zram_bytes CFG MEMTOTAL_KB: prints the zram size in bytes, nothing when off or invalid (exit 1 when invalid).
dessert_zram_bytes() {
  case "$1" in
    ''|0|off|no) return 0;;
    1|on|yes) echo $(( $2 * 1024 / 2 ));;
    *%) _zp=${1%\%}; case "$_zp" in ''|*[!0-9]*) return 1;; esac
        [ "$_zp" -ge 1 ] && [ "$_zp" -le 200 ] || return 1; echo $(( $2 * 1024 * _zp / 100 ));;
    *[Gg]) _zp=${1%?}; case "$_zp" in ''|*[!0-9]*) return 1;; esac; [ "$_zp" -ge 1 ] || return 1; echo $(( _zp * 1073741824 ));;
    *[Mm]) _zp=${1%?}; case "$_zp" in ''|*[!0-9]*) return 1;; esac; [ "$_zp" -ge 64 ] || return 1; echo $(( _zp * 1048576 ));;
    *) return 1;;
  esac
}
dessert_zram_setup() {
  _zb=$(dessert_zram_bytes "$ZRAM" "$(sed -n 's/^MemTotal: *\([0-9]*\) kB/\1/p' /proc/meminfo)") \
    || { log "hook: ZRAM: invalid ZRAM=$ZRAM in dessert.cfg (use 0, 1, 50% or 4G): zram swap off"; return 1; }
  [ -n "$_zb" ] || return 0
  _zs=/sys/block/zram0
  [ -e $_zs/disksize ] || modprobe zram 2>/dev/null
  [ -e $_zs/disksize ] && [ -b /dev/zram0 ] || { log "hook: ZRAM: no zram0 device (zram module missing?): zram swap off"; return 1; }
  _za=${ZRAM_ALGO:-lz4}
  if grep -qw "$_za" $_zs/comp_algorithm 2>/dev/null; then echo "$_za" > $_zs/comp_algorithm 2>/dev/null
  else log "hook: ZRAM: algorithm $_za not offered ($(cat $_zs/comp_algorithm 2>/dev/null)), kernel default kept"; fi
  if echo "$_zb" > $_zs/disksize && mkswap /dev/zram0 >/dev/null 2>&1 && swapon /dev/zram0; then
    log "hook: ZRAM: swap on /dev/zram0, $(( _zb / 1048576 )) MiB, $(sed -n 's/.*\[\(.*\)\].*/\1/p' $_zs/comp_algorithm) (ZRAM=$ZRAM)"
  else
    log "hook: ZRAM: setup FAILED (disksize $_zb, ZRAM=$ZRAM): zram swap off"; return 1
  fi
}
dessert_zram_setup

# The HID-IIO sensor HAL runs as system and writes these attributes when activating or batching.
# The stock ueventd rules cover an unprefixed sampling_frequency, but HID exposes the prefixed names.
dessert_sensor_ueventd() {
  _sensor_ueventd_root=${NEWROOT:-/new}
  _sensor_ueventd_rc=$_sensor_ueventd_root/vendor/etc/ueventd.rc
  _sensor_ueventd_dir=$_sensor_ueventd_root/vendor/etc/ueventd
  _sensor_ueventd_tmp=${UEVENTD_TMP:-/tmp/dessert-sensor-ueventd}
  if [ ! -f "$_sensor_ueventd_rc" ]; then
    log "hook: IIO permissions NOT fixed (missing $_sensor_ueventd_rc)"
    return 1
  fi
  if [ ! -d "$_sensor_ueventd_dir" ] || ! grep -Eq '^[[:space:]]*import[[:space:]]+/vendor/etc/ueventd([[:space:]]|$)' "$_sensor_ueventd_rc"; then
    log "hook: IIO permissions NOT fixed (vendor ueventd directory not imported)"
    return 1
  fi
  if ! mkdir -p "$_sensor_ueventd_tmp" ||
     ! cp -a "$_sensor_ueventd_dir/." "$_sensor_ueventd_tmp/"; then
    log "hook: IIO permissions NOT fixed (cannot stage vendor ueventd directory)"
    return 1
  fi
  if ! printf '%s\n' \
    '/sys/bus/iio/devices/iio:device* in_accel_sampling_frequency 0660 system system' \
    '/sys/bus/iio/devices/iio:device* in_anglvel_sampling_frequency 0660 system system' \
    '/sys/bus/iio/devices/iio:device* in_magn_sampling_frequency 0660 system system' \
    > "$_sensor_ueventd_tmp/ueventd.dessert-sensors.rc"; then
    log "hook: IIO permissions NOT fixed (cannot stage sampling-frequency rules)"
    return 1
  fi
  if ! mount -t tmpfs -o mode=0755,nosuid,nodev tmpfs "$_sensor_ueventd_dir"; then
    log "hook: IIO permissions NOT fixed (cannot mount vendor ueventd overlay)"
    return 1
  fi
  if ! cp -a "$_sensor_ueventd_tmp/." "$_sensor_ueventd_dir/"; then
    log "hook: IIO permissions NOT fixed (cannot populate vendor ueventd overlay)"
    umount "$_sensor_ueventd_dir" || log "hook: ERROR: cannot restore vendor ueventd directory"
    return 1
  fi
  log "hook: IIO accel/gyro sampling-frequency ueventd rules installed"
}

dessert_enable_latitude7320_sensors() {
  DESSERT_SENSOR_HAL_SELECTED=0
  DESSERT_SENSOR_ROTATION_POLICY_SELECTED=0
  _sensor_root=${NEWROOT:-/new}
  _sensor_sysfs=${SYSFS:-/sys}
  _sensor_hal_name=android.hardware.sensors@2.1-trogdor-subhal.so
  _sensor_hal_path=/vendor/lib64/$_sensor_hal_name
  # Signed static RRO (config_supportAutoRotation=true) from usb/display/, built by tools/build_rotation_policy_overlay.sh.
  # A stick's older dessert/sensors/ copy is the unsigned aapt2 build Android never registered and is not used.
  _sensor_policy_name=dessert-latitude7320-rotation-policy.apk
  _sensor_policy_source=$G/display/$_sensor_policy_name
  _sensor_policy_target=$_sensor_root/vendor/overlay/$_sensor_policy_name
  _sensor_vendor=$_sensor_root/vendor
  _sensor_hals=$_sensor_vendor/etc/sensors/hals.conf
  _sensor_source=$G/sensors/$_sensor_hal_name

  if [ "${SENSOR_HAL:-0}" != 1 ]; then
    log "hook: experimental Latitude 7320 Sensors HAL disabled (SENSOR_HAL=0)"
    return 0
  fi
  if [ ! -f "$G/sensor_vendor_overlay.sh" ]; then
    log "hook: experimental Latitude 7320 Sensors HAL unavailable (missing vendor overlay helper)"
    return 0
  fi
  . "$G/sensor_vendor_overlay.sh"
  if ! dessert_sensor_hal_device "$_sensor_sysfs"; then
    log "hook: Sensors HAL not selected ($DESSERT_SENSOR_HAL_REASON)"
    return 0
  fi
  log "hook: Sensors HAL candidate: $DESSERT_SENSOR_HAL_REASON"
  if [ ! -s "$_sensor_source" ]; then
    log "hook: experimental Latitude 7320 Sensors HAL unavailable (missing $_sensor_source)"
    return 0
  fi
  if [ ! -s "$_sensor_policy_source" ]; then
    log "hook: experimental Latitude 7320 Sensors HAL not selected (missing display policy overlay $_sensor_policy_source)"
    return 0
  fi
  if [ ! -d "$_sensor_vendor/lib64" ] || [ ! -f "$_sensor_hals" ] ||
     ! grep -Fq '/vendor/lib64/android.hardware.sensors@2.1-Desktop-IIO-Subhal.so' "$_sensor_hals"; then
    log "hook: experimental Latitude 7320 Sensors HAL not selected (unexpected vendor HAL layout)"
    return 0
  fi
  if grep -Fqx "$_sensor_hal_path" "$_sensor_hals"; then
    if [ -s "$_sensor_vendor/lib64/$_sensor_hal_name" ] && [ -s "$_sensor_policy_target" ]; then
      DESSERT_SENSOR_HAL_SELECTED=1
      DESSERT_SENSOR_ROTATION_POLICY_SELECTED=1
      dessert_sensor_axes "$_sensor_vendor"
      dessert_sensor_features "$_sensor_vendor" "$_sensor_sysfs"
      log "hook: experimental Latitude 7320 Sensors HAL and rotation policy already selected"
      return 0
    fi
    log "hook: experimental Latitude 7320 Sensors HAL config exists without its library or rotation policy"
    return 1
  fi

  if ! dessert_prepare_sensor_vendor_overlay; then
    return 1
  fi
  if ! cp "$_sensor_source" "$_sensor_vendor/lib64/$_sensor_hal_name" ||
     ! chmod 0644 "$_sensor_vendor/lib64/$_sensor_hal_name"; then
    log "hook: experimental Latitude 7320 Sensors HAL not selected (cannot stage library)"
    return 1
  fi
  if ! mkdir -p "$_sensor_vendor/overlay" ||
     ! cp "$_sensor_policy_source" "$_sensor_policy_target" ||
     ! chmod 0644 "$_sensor_policy_target"; then
    rm -f "$_sensor_vendor/lib64/$_sensor_hal_name" "$_sensor_policy_target"
    log "hook: experimental Latitude 7320 Sensors HAL not selected (cannot stage display policy overlay)"
    return 1
  fi
  if [ -n "$(tail -c 1 "$_sensor_hals" 2>/dev/null)" ] &&
     ! printf '\n' >> "$_sensor_hals"; then
    rm -f "$_sensor_vendor/lib64/$_sensor_hal_name" "$_sensor_policy_target"
    log "hook: experimental Latitude 7320 Sensors HAL library staged but not selected (cannot update hals.conf)"
    return 1
  fi
  if ! printf '%s\n' "$_sensor_hal_path" >> "$_sensor_hals"; then
    rm -f "$_sensor_vendor/lib64/$_sensor_hal_name" "$_sensor_policy_target"
    log "hook: experimental Latitude 7320 Sensors HAL library staged but not selected (cannot update hals.conf)"
    return 1
  fi
  DESSERT_SENSOR_HAL_SELECTED=1
  DESSERT_SENSOR_ROTATION_POLICY_SELECTED=1
  dessert_sensor_axes "$_sensor_vendor"
  dessert_sensor_features "$_sensor_vendor" "$_sensor_sysfs"
  log "hook: experimental Latitude 7320 Sensors HAL and auto-rotation resource overlay selected; range and axis mapping remain provisional"
}

# SENSOR_AXES in dessert.cfg (e.g. "y,-x,-z"; default "-x,-y,-z", the Latitude 7320's): Android's X, Y, Z from the HID
# accelerometer's axes, for a convertible whose screen rotates the wrong way. Read by the sensor HAL from the vendor overlay.
dessert_sensor_axes() {
  _sa_file=$1/etc/sensors/dessert-accel-axes
  if [ -z "${SENSOR_AXES:-}" ]; then rm -f "$_sa_file" 2>/dev/null; return 0; fi
  case "$SENSOR_AXES" in *[!xyz,\ +-]*) log "hook: SENSOR_AXES=$SENSOR_AXES ignored (use e.g. y,-x,-z)"; return 0 ;; esac
  if printf '%s\n' "$SENSOR_AXES" > "$_sa_file" && chmod 0644 "$_sa_file"; then
    log "hook: accelerometer axes from SENSOR_AXES: $SENSOR_AXES"
  else
    log "hook: SENSOR_AXES NOT applied (cannot write $_sa_file)"
  fi
}
# Google's image declares no sensor features, so PackageManager reports no accelerometer: Settings hides the Auto-rotate
# toggle (RotationPolicy needs android.hardware.sensor.accelerometer and config_supportAutoRotation), Digital Wellbeing
# logs "Device does not support android.hardware.sensor.accelerometer", and Play filters apps that need one. Where the
# sensor HAL is selected, declares the accelerometer (the HAL is only picked for a convertible with a HID sensor hub)
# and the gyroscope, light sensor and compass when their IIO device (gyro_3d, als, magn_3d) is there, in the vendor overlay's
# etc/permissions/dessert-sensors.xml. SENSOR_FEATURES=0 in dessert.cfg leaves them undeclared.
# $1 = vendor (writable overlay), $2 = sysfs.
dessert_sensor_features() {
  _sf_file=$1/etc/permissions/dessert-sensors.xml
  if [ "${SENSOR_FEATURES:-1}" = 0 ]; then
    rm -f "$_sf_file" 2>/dev/null; log "hook: sensor features not declared (SENSOR_FEATURES=0)"; return 0
  fi
  _sf_list=android.hardware.sensor.accelerometer
  for _sf_n in "${2:-/sys}"/bus/iio/devices/*/name; do
    case "$(cat "$_sf_n" 2>/dev/null)" in
      gyro_3d|cros-ec-gyro) case " $_sf_list " in *" android.hardware.sensor.gyroscope "*) ;; *) _sf_list="$_sf_list android.hardware.sensor.gyroscope" ;; esac ;;
      als) case " $_sf_list " in *" android.hardware.sensor.light "*) ;; *) _sf_list="$_sf_list android.hardware.sensor.light" ;; esac ;;
      magn_3d) case " $_sf_list " in *" android.hardware.sensor.compass "*) ;; *) _sf_list="$_sf_list android.hardware.sensor.compass" ;; esac ;;
    esac
  done
  if { mkdir -p "$1/etc/permissions" &&
       { echo '<?xml version="1.0" encoding="utf-8"?>'; echo '<permissions>'
         for _sf_f in $_sf_list; do echo "    <feature name=\"$_sf_f\" />"; done
         echo '</permissions>'; } > "$_sf_file.part" &&
       chmod 0644 "$_sf_file.part" && mv -f "$_sf_file.part" "$_sf_file"; }; then
    log "hook: sensor features declared ($_sf_list)"
  else
    rm -f "$_sf_file.part"; log "hook: sensor features NOT declared (cannot write $_sf_file)"
  fi
}
dessert_enable_latitude7320_sensors

# Chromebook convertibles (MrChromebox firmware; gbOS86 #168, Galaxy Chromebook 2): the ChromeOS EC's accelerometers, gyro and lid
# angle appear as cros-ec-* IIO devices (kernel #89), which Google's own Desktop IIO sub-HAL already reads. Android still has
# config_supportAutoRotation=false and no sensor features, so this stages the same signed rotation RRO as the HID path and declares
# the features. In laptop position Android keeps the user's rotation; it rotates in tablet mode (TBMC tablet switch). SENSOR_HAL=0
# in dessert.cfg turns it off with the rest of the sensor work.
dessert_enable_cros_ec_rotation() {
  [ "${DESSERT_SENSOR_HAL_SELECTED:-0}" = 1 ] && return 0
  [ "${SENSOR_HAL:-1}" = 0 ] && return 0
  [ -f "$G/sensor_vendor_overlay.sh" ] || return 0
  command -v dessert_cros_ec_convertible >/dev/null 2>&1 || . "$G/sensor_vendor_overlay.sh"
  _cer_sys=${SYSFS:-/sys}
  if ! dessert_cros_ec_convertible "$_cer_sys"; then
    [ -n "$DESSERT_CROS_EC_REASON" ] && log "hook: ChromeOS EC auto-rotation not enabled ($DESSERT_CROS_EC_REASON)"
    return 0
  fi
  _cer_vendor=${NEWROOT:-/new}/vendor
  _cer_name=dessert-latitude7320-rotation-policy.apk
  _cer_src=$G/display/$_cer_name
  _cer_dst=$_cer_vendor/overlay/$_cer_name
  if [ ! -s "$_cer_src" ]; then
    log "hook: ChromeOS EC auto-rotation unavailable (missing $_cer_src)"; return 0
  fi
  dessert_prepare_sensor_vendor_overlay cros || { log "hook: ChromeOS EC auto-rotation not enabled (no writable vendor overlay)"; return 1; }
  if mkdir -p "$_cer_vendor/overlay" && cp "$_cer_src" "$_cer_dst" && chmod 0644 "$_cer_dst"; then
    DESSERT_SENSOR_ROTATION_POLICY_SELECTED=1
    dessert_sensor_features "$_cer_vendor" "$_cer_sys"
    log "hook: ChromeOS EC auto-rotation enabled ($DESSERT_CROS_EC_REASON)"
  else
    rm -f "$_cer_dst"; log "hook: ChromeOS EC auto-rotation not enabled (cannot stage $_cer_dst)"; return 1
  fi
}
dessert_enable_cros_ec_rotation

# Adaptive brightness on the Latitude 7320 (needs the sensor HAL above for its "als" light sensor, and its writable
# vendor overlay). framework-res and Google's Lapis vendor overlay set config_automatic_brightness_available=false,
# so Android opened no light sensor (boot-13: mLightSensor=null, every BrightnessEvent lux=-1.0). Adds a signed
# static overlay that sets the flag to true (usb/display/dessert-latitude7320-brightness.apk, tools/build_brightness_overlay.sh)
# and a display config with the lux curve for the built-in panel (display port 0; Google ships ports 1-10 only).
# Google's own display_port_0.xml, should a build add one, is left alone. ADAPTIVE_BRIGHTNESS=0 in dessert.cfg skips both.
# The Settings toggle (screen_brightness_mode) keeps the user's choice; Google's desktop default is on.
dessert_enable_latitude7320_brightness() {
  DESSERT_BRIGHTNESS_SELECTED=0
  _br_vendor=${NEWROOT:-/new}/vendor
  _br_apk=dessert-latitude7320-brightness.apk
  _br_apk_src=$G/display/$_br_apk
  _br_apk_dst=$_br_vendor/overlay/$_br_apk
  _br_ddc_src=$G/display/latitude7320_display_port_0.xml
  _br_ddc_dst=$_br_vendor/etc/displayconfig/display_port_0.xml
  if [ "${ADAPTIVE_BRIGHTNESS:-1}" = 0 ]; then
    log "hook: Latitude 7320 adaptive brightness disabled (ADAPTIVE_BRIGHTNESS=0)"
    return 0
  fi
  [ "${DESSERT_SENSOR_HAL_SELECTED:-0}" = 1 ] || return 0   # no HID sensor HAL: nothing to do
  # Other convertibles get the sensor HAL too: only those whose sensor hub has a light sensor ("als") get the toggle.
  _br_als=0
  for _br_n in ${SYSFS:-/sys}/bus/iio/devices/*/name; do [ "$(cat "$_br_n" 2>/dev/null)" = als ] && { _br_als=1; break; }; done
  if [ $_br_als = 0 ]; then log "hook: adaptive brightness not enabled (no HID light sensor)"; return 0; fi
  if [ ! -s "$_br_apk_src" ] || [ ! -s "$_br_ddc_src" ]; then
    log "hook: Latitude 7320 adaptive brightness unavailable (missing $_br_apk_src or $_br_ddc_src)"
    return 0
  fi
  if ! cmp -s "$_br_apk_src" "$_br_apk_dst" &&
     { ! mkdir -p "$_br_vendor/overlay" || ! cp "$_br_apk_src" "$_br_apk_dst.part" ||
       ! chmod 0644 "$_br_apk_dst.part" || ! mv -f "$_br_apk_dst.part" "$_br_apk_dst"; }; then
    rm -f "$_br_apk_dst.part"
    log "hook: Latitude 7320 adaptive brightness NOT enabled (cannot stage $_br_apk in /vendor/overlay)"
    return 1
  fi
  DESSERT_BRIGHTNESS_SELECTED=1
  if [ -e "$_br_ddc_dst" ] && ! cmp -s "$_br_ddc_src" "$_br_ddc_dst"; then
    log "hook: Latitude 7320 adaptive brightness enabled; Google's own display_port_0.xml kept (its curve applies)"
    return 0
  fi
  if ! cmp -s "$_br_ddc_src" "$_br_ddc_dst" &&
     { ! cp "$_br_ddc_src" "$_br_ddc_dst.part" || ! chmod 0644 "$_br_ddc_dst.part" ||
       ! mv -f "$_br_ddc_dst.part" "$_br_ddc_dst"; }; then
    rm -f "$_br_ddc_dst.part"
    log "hook: Latitude 7320 adaptive brightness enabled with Google's desktop curve (cannot stage display_port_0.xml)"
    return 0
  fi
  log "hook: Latitude 7320 adaptive brightness enabled (overlay $_br_apk, panel curve display_port_0.xml)"
}
dessert_enable_latitude7320_brightness

# Settings > System > Software update > "Project Dessert x86 updates": a static overlay of Google's Settings (usb/display/
# dessert-updater-settings.apk, tools/build_settings_updater_overlay.sh) turns on the "additional system update" entry Settings
# keeps for device makers and points it at the Dessert Toolbox. Only with the updater installed; SETTINGS_UPDATER=0 skips it.
# /vendor/overlay is writable when the Latitude sensor step overlaid /vendor (above); otherwise a tmpfs takes its place with
# Google's overlays bound back in (as /vendor/apex below). Runs after the sensor step: its overlayfs would hide this tmpfs.
dessert_settings_updater_entry() {
  _su_dir=${NEWROOT:-/new}/vendor/overlay
  _su_apk=dessert-updater-settings.apk
  _su_src=$G/display/$_su_apk
  [ "${SETTINGS_UPDATER:-1}" = 0 ] && { log "hook: Settings updater entry disabled (SETTINGS_UPDATER=0)"; return 0; }
  [ -s "$G/dessert86-updater.apk" ] && [ -s "$_su_src" ] || return 0
  cmp -s "$_su_src" "$_su_dir/$_su_apk" && { log "hook: Settings updater entry in place"; return 0; }
  if ! { cp "$_su_src" "$_su_dir/$_su_apk.part" 2>/dev/null && mv -f "$_su_dir/$_su_apk.part" "$_su_dir/$_su_apk"; }; then
    rm -f "$_su_dir/$_su_apk.part" 2>/dev/null
    if ! { mkdir -p /tmp/vovl && mount --bind "$_su_dir" /tmp/vovl && mount -t tmpfs -o mode=0755 tmpfs "$_su_dir"; }; then
      log "hook: Settings updater entry NOT added (cannot make /vendor/overlay writable)"; return 1
    fi
    for _su_f in /tmp/vovl/*; do
      [ -f "$_su_f" ] || continue
      touch "$_su_dir/${_su_f##*/}" && mount --bind "$_su_f" "$_su_dir/${_su_f##*/}" \
        || log "hook: Settings updater entry: could not keep Google's overlay ${_su_f##*/}"
    done
    cp "$_su_src" "$_su_dir/$_su_apk" || { log "hook: Settings updater entry NOT added (copy failed)"; return 1; }
  fi
  chmod 0644 "$_su_dir/$_su_apk"
  log "hook: Settings updater entry added (Settings > System > Software update > Project Dessert x86 updates; $_su_apk in /vendor/overlay)"
}
dessert_settings_updater_entry

# Lock-screen clock faces: Google's SystemUI loads a plugin on a user build only when its package is in
# config_pluginAllowlist, and Google's build lists only com.android.systemui, so every clock face the picker offers
# (/system_ext/priv-app/SystemUIClocks-*) was refused ("Plugin cannot be loaded in production", boot 68) and the lock
# screen kept the default clock. A static overlay of SystemUI (usb/display/dessert-systemui-clocks.apk,
# tools/build_systemui_clocks_overlay.sh) adds the 7 clock packages. LOCKSCREEN_CLOCKS=0 skips it. Same /vendor/overlay
# staging as dessert_settings_updater_entry, after it: that step may already have made the folder a writable tmpfs.
dessert_systemui_clocks_overlay() {
  _sc_dir=${NEWROOT:-/new}/vendor/overlay
  _sc_apk=dessert-systemui-clocks.apk
  _sc_src=$G/display/$_sc_apk
  [ "${LOCKSCREEN_CLOCKS:-1}" = 0 ] && { log "hook: lock-screen clock faces left to Google (LOCKSCREEN_CLOCKS=0)"; return 0; }
  [ -s "$_sc_src" ] || return 0
  cmp -s "$_sc_src" "$_sc_dir/$_sc_apk" && { log "hook: lock-screen clock overlay in place"; return 0; }
  if ! { cp "$_sc_src" "$_sc_dir/$_sc_apk.part" 2>/dev/null && mv -f "$_sc_dir/$_sc_apk.part" "$_sc_dir/$_sc_apk"; }; then
    rm -f "$_sc_dir/$_sc_apk.part" 2>/dev/null
    if ! { mkdir -p /tmp/vovl && mount --bind "$_sc_dir" /tmp/vovl && mount -t tmpfs -o mode=0755 tmpfs "$_sc_dir"; }; then
      log "hook: lock-screen clock faces NOT allowed (cannot make /vendor/overlay writable)"; return 1
    fi
    for _sc_f in /tmp/vovl/*; do
      [ -f "$_sc_f" ] || continue
      touch "$_sc_dir/${_sc_f##*/}" && mount --bind "$_sc_f" "$_sc_dir/${_sc_f##*/}" \
        || log "hook: lock-screen clock overlay: could not keep the overlay ${_sc_f##*/}"
    done
    cp "$_sc_src" "$_sc_dir/$_sc_apk" || { log "hook: lock-screen clock faces NOT allowed (copy failed)"; return 1; }
  fi
  chmod 0644 "$_sc_dir/$_sc_apk"
  log "hook: lock-screen clock faces allowed ($_sc_apk in /vendor/overlay)"
}
dessert_systemui_clocks_overlay

# Brightness floor (every panel): Google's desktop overlay lets the slider go down to 1 of 255, and its lights HAL writes
# brightness * max_brightness / 255 to the backlight, so the slider's bottom is 0 (panel off, gbOS86 issue 148) wherever
# max_brightness is under 255, and a near-black 0.4% elsewhere. A static overlay of framework-res (usb/display/
# dessert-brightness-floor.apk, tools/build_brightness_floor_overlay.sh) sets config_screenBrightnessSettingMinimumFloat=0.02
# (2.4% of max): Android prefers the float to Google's integer, so it wins over the product overlay. Screen-off still writes 0.
# BRIGHTNESS_FLOOR=0 skips it. Same /vendor/overlay staging as the steps above.
dessert_brightness_floor_overlay() {
  _bf_dir=${NEWROOT:-/new}/vendor/overlay
  _bf_apk=dessert-brightness-floor.apk
  _bf_src=$G/display/$_bf_apk
  [ "${BRIGHTNESS_FLOOR:-1}" = 0 ] && { log "hook: brightness floor left to Google (BRIGHTNESS_FLOOR=0)"; return 0; }
  [ -s "$_bf_src" ] || return 0
  cmp -s "$_bf_src" "$_bf_dir/$_bf_apk" && { log "hook: brightness floor overlay in place"; return 0; }
  if ! { cp "$_bf_src" "$_bf_dir/$_bf_apk.part" 2>/dev/null && mv -f "$_bf_dir/$_bf_apk.part" "$_bf_dir/$_bf_apk"; }; then
    rm -f "$_bf_dir/$_bf_apk.part" 2>/dev/null
    if ! { mkdir -p /tmp/vovl && mount --bind "$_bf_dir" /tmp/vovl && mount -t tmpfs -o mode=0755 tmpfs "$_bf_dir"; }; then
      log "hook: brightness floor NOT set (cannot make /vendor/overlay writable)"; return 1
    fi
    for _bf_f in /tmp/vovl/*; do
      [ -f "$_bf_f" ] || continue
      touch "$_bf_dir/${_bf_f##*/}" && mount --bind "$_bf_f" "$_bf_dir/${_bf_f##*/}" \
        || log "hook: brightness floor overlay: could not keep the overlay ${_bf_f##*/}"
    done
    cp "$_bf_src" "$_bf_dir/$_bf_apk" || { log "hook: brightness floor NOT set (copy failed)"; return 1; }
  fi
  chmod 0644 "$_bf_dir/$_bf_apk"
  log "hook: brightness floor set: slider minimum 2.4% of max_brightness ($_bf_apk in /vendor/overlay)"
}
dessert_brightness_floor_overlay

# Private Space and app cloning (tested by tools/test_user_types_overlay.sh): Google's desktop overlay
# (/product/overlay/FrameworkDesktopOverlay.apk, priority 200) sets config_user_types with the private and clone profile types
# enabled="0" ("Private Space not allowed for user UserHandle{10}"). usb/display/dessert-user-types.apk (framework-overlay/
# user-types, tools/build_user_types_overlay.sh) is the same file with both enabled. It must sit in /product/overlay with a
# higher priority (201): product overlays win over vendor ones. /product is read-only, so a tmpfs takes /product/overlay's
# place with Google's files and folders bound back in. Zygote reads static framework overlays at start, after this.
# USER_PROFILES=0 in dessert.cfg = Google's setting (both off).
dessert_user_types_overlay() {
  _ut_dir=${NEWROOT:-/new}/product/overlay
  _ut_apk=dessert-user-types.apk
  _ut_src=$G/display/$_ut_apk
  _ut_keep=${DESSERT_UT_KEEP:-/tmp/povl}
  [ "${USER_PROFILES:-1}" = 0 ] && { log "hook: Private Space and app cloning left off (USER_PROFILES=0)"; return 0; }
  [ -s "$_ut_src" ] && [ -d "$_ut_dir" ] || return 0
  cmp -s "$_ut_src" "$_ut_dir/$_ut_apk" && { log "hook: Private Space and app cloning overlay in place"; return 0; }
  if ! { cp "$_ut_src" "$_ut_dir/$_ut_apk.part" 2>/dev/null && mv -f "$_ut_dir/$_ut_apk.part" "$_ut_dir/$_ut_apk"; }; then
    rm -f "$_ut_dir/$_ut_apk.part" 2>/dev/null
    if ! { mkdir -p "$_ut_keep" && mount --bind "$_ut_dir" "$_ut_keep" && mount -t tmpfs -o mode=0755 tmpfs "$_ut_dir"; }; then
      log "hook: Private Space and app cloning NOT enabled (cannot make /product/overlay writable)"; return 1
    fi
    _ut_lost=0
    for _ut_f in "$_ut_keep"/*; do
      [ -e "$_ut_f" ] || continue
      if [ -d "$_ut_f" ]; then
        mkdir "$_ut_dir/${_ut_f##*/}" && mount --bind "$_ut_f" "$_ut_dir/${_ut_f##*/}" || _ut_lost=$((_ut_lost + 1))
      else
        touch "$_ut_dir/${_ut_f##*/}" && mount --bind "$_ut_f" "$_ut_dir/${_ut_f##*/}" || _ut_lost=$((_ut_lost + 1))
      fi
    done
    if [ "$_ut_lost" != 0 ]; then
      # Google's own overlays must all be there (FrameworkDesktopOverlay holds the whole desktop configuration): undo.
      umount -l "$_ut_dir" 2>/dev/null
      log "hook: Private Space and app cloning NOT enabled ($_ut_lost of Google's product overlays could not be kept; /product/overlay restored)"
      return 1
    fi
    cp "$_ut_src" "$_ut_dir/$_ut_apk" || { umount -l "$_ut_dir" 2>/dev/null; log "hook: Private Space and app cloning NOT enabled (copy failed)"; return 1; }
  fi
  chmod 0644 "$_ut_dir/$_ut_apk"
  log "hook: Private Space and app cloning enabled ($_ut_apk in /product/overlay, priority 201 over Google's 200)"
}
dessert_user_types_overlay

# Input devices Android should never open (dessert.cfg IGNORE_INPUT_DEVICES="name, name", exact names from
# /proc/bus/input/devices). A wireless mouse's receiver often has a full keyboard interface ("2.4G Receiver" 3554:fc06
# on the Latitude 7320 owner's mouse): Gboard then stays in its physical-keyboard mode and shows no on-screen keyboard,
# whatever show_ime_with_hard_keyboard says (boots 28 and 32, 2026-11-27). Google's /vendor/etc/excluded-input-devices.xml
# (InputManagerService reads it at start; Google lists "Power Button") gets a copy with the names added, bind-mounted
# from /dev (initramfs /tmp is gone after switch_root).
dessert_ignore_input_devices() {
  [ -n "${IGNORE_INPUT_DEVICES:-}" ] || return 0
  _ii_dst=${NEWROOT:-/new}/vendor/etc/excluded-input-devices.xml
  _ii_dir=${DESSERT_INPUT_IGNORE_DIR:-/dev/.dessert-input}
  if [ ! -f "$_ii_dst" ] || ! grep -q '</devices>' "$_ii_dst"; then
    log "hook: IGNORE_INPUT_DEVICES NOT applied (no $_ii_dst with <devices>)"; return 0
  fi
  mkdir -p "$_ii_dir" || { log "hook: IGNORE_INPUT_DEVICES NOT applied (cannot create $_ii_dir)"; return 0; }
  _ii_new=$_ii_dir/excluded-input-devices.xml
  _ii_list=
  printf '%s\n' "$IGNORE_INPUT_DEVICES" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$' > "$_ii_dir/names"
  while IFS= read -r _ii_n; do
    _ii_list="$_ii_list${_ii_list:+, }\"$(printf '%s' "$_ii_n" | sed 's/"/\\"/g')\""
  done < "$_ii_dir/names"
  sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g; s/.*/    <device name="&"\/>/' "$_ii_dir/names" > "$_ii_dir/entries"
  awk -v f="$_ii_dir/entries" '/<\/devices>/ && !done { while ((getline l < f) > 0) print l; done = 1 } { print }' "$_ii_dst" > "$_ii_new"
  chmod 0644 "$_ii_new"
  if mount --bind "$_ii_new" "$_ii_dst"; then
    log "hook: input devices ignored by Android: $_ii_list"
  else
    log "hook: IGNORE_INPUT_DEVICES NOT applied (bind mount failed)"
  fi
}
dessert_ignore_input_devices

dessert_sensor_ueventd

# Google's vendor modules are built for Google's kernel and cannot be loaded by the Project Dessert x86 kernel.
# Use a tmpfs mounted directly over the vendor directory: a bind source in initramfs /tmp is removed
# by switch_root, allowing ueventd to see the incompatible modules again.
. $G/mask_vendor_modules.sh
dessert_mask_vendor_modules || true

dessert_configure_boot_debug() {
  DESSERT_LOGCAT_START=
  DESSERT_DEBUG_DIAGNOSTIC_START=
  DESSERT_DRM_DEBUG_STOP=
  # Tags left out of the logcat files (filterspecs, so logd and the crash buffer still have them): pixel-thermal logs every sensor
  # read at INFO (10,085 lines, 13% of boot 19's logcat), and keystore2 logs the same RKP/TEE failures (no Trusty here) at ERROR
  # (940 lines). LOGCAT_FULL=1 in dessert.cfg keeps both.
  DESSERT_LOGCAT_FILTER=' pixel-thermal:W keystore2:F'
  [ "${LOGCAT_FULL:-0}" = 1 ] && DESSERT_LOGCAT_FILTER=
  if [ "${DEBUG_LOGS:-0}" = 1 ]; then
    DESSERT_LOGCAT_START='    start dessert_logcat
    start dessert_logcat_boot'
    DESSERT_DEBUG_DIAGNOSTIC_START='    start dessert_audiodiag
    start dessert_displaydiag
    start dessert_aidiag'
    DESSERT_DRM_DEBUG_STOP='    write /sys/module/drm/parameters/debug 0'
  fi
}

# App Cast (phone app streaming) attestation capture, default off. APPCAST_DEBUG=1 in dessert.cfg starts
# dessert_appcast_log (its own filterspec, so DESSERT_LOGCAT_FILTER's keystore2:F does not suppress it) and
# raises the multidevice/attestation tags to VERBOSE, so the certificate-chain failure lands in
# logs/boot-$N/appcast.txt. See docs/superpowers/specs/2026-12-03-appcast-attestation-design.md.
dessert_configure_appcast_debug() {
  DESSERT_APPCAST_START=
  DESSERT_APPCAST_PROPS=
  if [ "${APPCAST_DEBUG:-0}" = 1 ]; then
    DESSERT_APPCAST_START='    start dessert_appcast_log'
    DESSERT_APPCAST_PROPS='    setprop persist.log.tag.MultideviceSync VERBOSE
    setprop persist.log.tag.Phenotype VERBOSE
    setprop persist.log.tag.keystore2 VERBOSE
    setprop persist.log.tag.RemoteProvisioning VERBOSE
    setprop persist.log.tag.IRPC VERBOSE'
  fi
}

# Camera debugging (CAMERA_DEBUG=1, the Toolbox's "Camera debugging" switch; docs/camera-debugging.md), default off: the camera's part of
# the log from the start of the boot (camera-logcat.txt) and usb/camera_debug.sh once Android is up. The log levels are not persist.*
# properties, so they are gone at the next start.
dessert_configure_camera_debug() {
  DESSERT_CAMDEBUG_LOG=
  DESSERT_CAMDEBUG_PROPS=
  DESSERT_CAMDEBUG_START=
  # tags seen on the Latitude 7320 (libcamera) and in Google's USB camera HAL
  DESSERT_CAMDEBUG_TAGS='CameraService:V CameraService_proxy:V CameraProviderManager:V CameraLatencyHistogram:V CameraManagerGlobal:V CameraDevice-JV-0:V CameraX:V Camera3-Device:V AidlCamera3-Device:V Camera2ClientBase:V CameraHardwareInterface:V cameraserver:V CXCP:V camera_hal_usb:V desktop_usb_camera_hal:V camera_hal_adapter_AidlCameraProvider:V camera_hal_adapter_AidlCameraDevice:V camera_hal_adapter_AidlCameraDeviceSession:V camera_hal_adapter_AidlCameraService:V desktop_camera_effect_ffi:V ipu6hal_feeder:V .desktop.camera:V libcamera:I'
  if [ "${CAMERA_DEBUG:-0}" = 1 ] && [ -f "$G/camera_debug.sh" ]; then
    DESSERT_CAMDEBUG_LOG='    start dessert_camera_logcat'
    DESSERT_CAMDEBUG_PROPS='    setprop log.tag.CameraX DEBUG
    setprop log.tag.CameraManagerGlobal DEBUG
    setprop log.tag.CameraService DEBUG
    setprop log.tag.CameraProviderManager DEBUG
    setprop log.tag.Camera3-Device DEBUG'
    DESSERT_CAMDEBUG_START='    start dessert_camera_debug'
    log "hook: camera debugging on (camera-debug.txt, camera-logcat.txt, camera-session-N.txt)"
  fi
}

# Google's init.lapis.rc writes its own laptop's CPU power limits on every boot ("on init": PL1 25 W and
# PL2 55 W to intel-rapl:0 and intel-rapl-mmio:0, plus a TCC offset). Dessert never runs on a Lapis: on the
# Latitude 7320 (a 7-15 W i7-1180G7) those writes landed after the RAPL drivers loaded (boot-8), and on
# 45 W laptops they would lower the limit. Copy the file without those writes so the firmware's own
# limits stay in force. $1 = source rc, $2 = filtered copy.
dessert_filter_lapis_power_limits() {
  grep -v -E '^[[:space:]]*write[[:space:]]+/sys/(class/powercap/[^[:space:]]+/constraint_[0-9]+_(power_limit_uw|time_window_us)|devices/[^[:space:]]+/tcc_offset_degree_celsius)[[:space:]]' "$1" > "$2"
}

# Monitoring-only thermal config for the Dell Latitude 7320 Detachable (usb/thermal/): the Pixel thermal
# HAL otherwise uses Google's Lapis profile, whose zones (TSR0-TSR4) do not exist here. $1 = new root,
# $2 = config file, $3 = DMI product name (tests). Installs over both paths the HAL may read.
dessert_latitude_thermal_config() {
  _tc_root=$1; _tc_cfg=$2; _tc_product=$3
  [ "$_tc_product" = "Latitude 7320 Detachable" ] || return 1
  [ -s "$_tc_cfg" ] || { log "hook: Latitude thermal config missing ($_tc_cfg)"; return 1; }
  _tc_done=0
  for _tc_dst in "$_tc_root/vendor/etc/thermal/lapis/thermal_info_config.json" "$_tc_root/vendor/etc/thermal_info_config.json"; do
    [ -f "$_tc_dst" ] && mount --bind "$_tc_cfg" "$_tc_dst" && _tc_done=$((_tc_done + 1))
  done
  [ "$_tc_done" -gt 0 ] && log "hook: Latitude 7320 thermal config installed ($_tc_done path(s))"
}

# --- thermal HAL config (tested by tools/test_power.sh) ---
# Every other machine: the Pixel thermal HAL reads Google's Lapis profile (zones TSR0-TSR4, which do not exist here) or an empty
# default, so Android knows no temperature at all. Give it the CPU package sensor when the kernel has one (x86_pkg_temp_thermal,
# loaded by hwdetect.sh's long-modalias match: a thermal zone of type x86_pkg_temp). Report only: every threshold is NAN, so Android
# never throttles or powers off because of it (Intel CPUs run at 95-100 C under load by design); the CPU's own thermal control stays
# in charge. Nothing without the zone: the HAL rejects a config whose sensor it cannot find. Ported from itakosu55/gbos-x86-dynabook
# cba560b. THERMAL= is only for tests.
dessert_thermal_config() {
  for _tz in "${THERMAL:-/sys/class/thermal}"/thermal_zone*; do
    [ "$(cat "$_tz/type" 2>/dev/null)" = x86_pkg_temp ] || continue
    cat <<'JSON'
{
    "Comment": "Project Dessert x86 (usb/hook.sh): CPU package temperature from x86_pkg_temp_thermal, reported only (no thresholds)",
    "Sensors": [
        {
            "Name": "x86_pkg_temp",
            "Type": "CPU",
            "HotThreshold": ["NAN", "NAN", "NAN", "NAN", "NAN", "NAN", "NAN"],
            "Multiplier": 0.001,
            "Monitor": false
        }
    ]
}
JSON
    return 0
  done
  return 1
}
# --- end thermal HAL config ---
# $1 = new root. THERMAL_CONFIG=0 in dessert.cfg keeps Google's files. Same two paths as dessert_latitude_thermal_config.
# (THERMAL_HAL is the other switch: 1 replaces Google's thermal HAL itself, dessert_thermal_hal_select.)
dessert_generic_thermal_config() {
  [ "${THERMAL_CONFIG:-1}" = 0 ] && { log "hook: thermal HAL: Google's config kept (THERMAL_CONFIG=0)"; return 0; }
  if ! dessert_thermal_config > /tmp/thermal_info_config.json; then
    log "hook: thermal HAL: no x86_pkg_temp thermal zone (zones: $(cat /sys/class/thermal/thermal_zone*/type 2>/dev/null | tr '\n' ' ')), Google's config kept"
    return 0
  fi
  _gt_done=0
  for _gt_dst in "$1/vendor/etc/thermal/lapis/thermal_info_config.json" "$1/vendor/etc/thermal_info_config.json"; do
    [ -f "$_gt_dst" ] && mount --bind /tmp/thermal_info_config.json "$_gt_dst" && _gt_done=$((_gt_done + 1))
  done
  log "hook: thermal HAL: CPU package sensor x86_pkg_temp, report only ($_gt_done path(s))"
}
# Open thermal HAL (thermal/ in the repo, usb/dessert_thermal_hal on the stick), on unless THERMAL_HAL=0 in dessert.cfg (a laptop's own
# dessert.cfg is never updated, so an install older than the key gets the default too). Google's Pixel
# thermal HAL reads zones that don't exist on a PC and retried thousands of times per boot (HANDOFF.md 2026-12-03). The open
# one answers from /sys/class/thermal and stays quiet when there is nothing to read. Both register android.hardware.thermal.
# IThermal/default, so Google's service is switched off by emptying its .rc (dessert_thermal_hal_hide_google). Not a bind over
# the binary: that .rc service has no seclabel and a stick file has no domain transition, so ours gets an explicit one, as soft_gk does.
# dessert_thermal_hal_select sets DESSERT_THERMAL_HAL_RC (the dessert.rc service block) and leaves it empty when Google's HAL stays.
dessert_thermal_hal_select() {
  DESSERT_THERMAL_HAL_RC=
  [ "${THERMAL_HAL:-1}" = 0 ] && { log "hook: thermal HAL: Google's (THERMAL_HAL=0)"; return 0; }
  if [ ! -x "$G/dessert_thermal_hal" ]; then
    log "hook: THERMAL_HAL=1 but dessert/dessert_thermal_hal is missing or not executable: Google's thermal HAL stays"
    return 0
  fi
  DESSERT_THERMAL_HAL_RC="# Open thermal HAL (thermal/thermal_hal.cpp) in place of Google's vendor.thermal-hal (hidden below).
service dessert_thermal_hal /postinstall/dessert/dessert_thermal_hal
    class hal
    user system
    group system
    priority -10
    seclabel u:r:hal_thermal_default:s0
    interface aidl android.hardware.thermal.IThermal/default"
  log "hook: thermal HAL: open dessert_thermal_hal selected (THERMAL_HAL=${THERMAL_HAL:-unset, default 1})"
}
# $1 = new root. Empties Google's thermal-service rc (its service and the property trigger that starts it). Its name
# follows the HAL binary: android.hardware.thermal-service.pixel.rc up to build 16833189, .desktop.rc since 17068098 (the
# old fixed name missed it: both HALs registered IThermal/default and Google's, started last, won; boot 72). Any name.
dessert_thermal_hal_hide_google() {
  [ -n "${DESSERT_THERMAL_HAL_RC:-}" ] || return 0
  : > /tmp/empty.rc
  _th_found=0
  for _th_rc in "$1"/vendor/etc/init/android.hardware.thermal-service.*.rc; do
    [ -f "$_th_rc" ] || continue
    _th_found=1; _th_name=${_th_rc##*/}
    if mount --bind /tmp/empty.rc "$_th_rc"; then
      log "hook: thermal HAL: Google's ${_th_name%.rc} not started"
    else
      log "hook: thermal HAL: cannot hide Google's $_th_name, both HALs will try to register IThermal/default"
    fi
  done
  [ "$_th_found" = 1 ] || log "hook: thermal HAL: no Google thermal-service rc found (vendor/etc/init/android.hardware.thermal-service.*.rc); if Google's HAL starts, both register IThermal/default"
}

# --- gps service (tested by tools/test_gps.sh and modem/qemu_test.sh) ---
# GPS from the built-in WWAN modem (Dell DW5821e) through modem/ (CapivaOS pc-modemd and GNSS HAL, Apache-2.0). Google's image has
# no GNSS HAL, and its features.xml marks the GPS feature unavailable ("AL is not designed to have GPS support by default").
# Only where dessert_wwan_load (hwdetect.sh) loaded the drivers for a modem (DESSERT_WWAN_MODEM) and GPS is not 0 (dessert.cfg):
#   dessert_gps_select     sets DESSERT_GPS_RC, the dessert.rc block: dessert_modemd (root daemon that owns the modem, starts its GNSS
#                       engine, forwards NMEA on /dev/socket/pc_modemd) and dessert_gnss (the HAL, IGnss/default version 6)
#   dessert_gps_mounts R   declares the HAL in R/vendor/etc/vintf/manifest (tmpfs copy + dessert-gnss.xml: servicemanager refuses an
#                       undeclared one) and turns android.hardware.location.gps on in R/system/etc/permissions/features.xml
# Mobile data stays off (persist.sys.pc.modem.enabled false): CapivaOS gives Android the network with a platform-signed app.
DESSERT_GNSS_VINTF='<manifest version="1.0" type="device">
    <hal format="aidl">
        <name>android.hardware.gnss</name>
        <version>6</version>
        <fqname>IGnss/default</fqname>
    </hal>
</manifest>'
dessert_gps_select() {
  DESSERT_GPS_RC=
  [ "${GPS:-auto}" = 0 ] && { log "hook: gps: off (GPS=0)"; return 0; }
  [ -n "${DESSERT_WWAN_MODEM:-}" ] || return 0
  if [ ! -x "$G/modem/dessert_modemd" ] || [ ! -x "$G/modem/dessert_gnss" ]; then
    log "hook: gps: modem $DESSERT_WWAN_MODEM, but dessert/modem/dessert_modemd or dessert_gnss is missing: no GPS"; return 0
  fi
  DESSERT_GPS_RC="# GPS from the WWAN modem (modem/: CapivaOS pc-modemd and GNSS HAL). Mobile data off: nothing gives Android the network.
on post-fs-data
    setprop persist.sys.pc.modem.enabled false
service dessert_modemd /postinstall/dessert/modem/dessert_modemd
    class late_start
    user root
    group root system
    socket pc_modemd stream 0660 root system
    seclabel u:r:shell:s0
service dessert_gnss /postinstall/dessert/modem/dessert_gnss
    class hal
    user system
    group system
    seclabel u:r:hal_gnss_default:s0
    interface aidl android.hardware.gnss.IGnss/default"
  log "hook: gps: modem $DESSERT_WWAN_MODEM: dessert_modemd and the GNSS HAL queued (logcat tags pc-modemd, pc-gnss)"
}
# $1 = new root, $2 = staging folder (default /tmp/dessert-vintf). Returns 1 when the HAL could not be declared.
dessert_gps_mounts() {
  [ -n "${DESSERT_GPS_RC:-}" ] || return 0
  _gv=$1/vendor/etc/vintf/manifest; _gs=${2:-/tmp/dessert-vintf}
  if ! { rm -rf "$_gs" && mkdir -p "$_gs" && cp -a "$_gv/." "$_gs/" && echo "$DESSERT_GNSS_VINTF" > "$_gs/dessert-gnss.xml"; }; then
    log "hook: gps: GNSS HAL NOT declared (cannot stage $_gv)"; return 1
  fi
  mount -t tmpfs -o mode=0755 tmpfs "$_gv" || { log "hook: gps: GNSS HAL NOT declared (tmpfs over $_gv failed)"; return 1; }
  cp -a "$_gs/." "$_gv/" && chmod 0644 "$_gv/dessert-gnss.xml" || { umount "$_gv"; log "hook: gps: GNSS HAL NOT declared (copy failed)"; return 1; }
  _gf=$1/system/etc/permissions/features.xml; _gt=$_gs.features.xml
  if grep -q '<unavailable-feature name="android.hardware.location.gps" */>' "$_gf" 2>/dev/null; then
    sed 's|<unavailable-feature name="android.hardware.location.gps" */>|<feature name="android.hardware.location.gps" />|' "$_gf" > "$_gt" \
      && chmod 0644 "$_gt" && mount --bind "$_gt" "$_gf" && _gfm="GPS feature on" || _gfm="GPS feature NOT turned on"
  elif grep -q '<feature name="android.hardware.location.gps"' "$_gf" 2>/dev/null; then _gfm="GPS feature already on"
  else
    sed 's|</permissions>|    <feature name="android.hardware.location.gps" />\n</permissions>|' "$_gf" > "$_gt" \
      && chmod 0644 "$_gt" && mount --bind "$_gt" "$_gf" && _gfm="GPS feature added" || _gfm="GPS feature NOT added"
  fi
  log "hook: gps: IGnss/default version 6 declared (vendor vintf dessert-gnss.xml), $_gfm"
}
# --- end gps service ---
# Dessert Linux (Linux containers, dessert-linuxd) and Dessert Linux apps were removed on 2026-12-18: Google's own Linux
# development environment (Settings > Labs) covers them. apps_install.sh uninstalls the two apps where it installed them.

dessert_configure_kvm_trace() {
  DESSERT_KVM_TRACE_SETUP=
  DESSERT_KVM_TRACE_ON=
  DESSERT_KVM_TRACE_STOP=
  if [ "${KVM_TRACE:-0}" = 1 ]; then
    DESSERT_KVM_TRACE_SETUP='    write /sys/kernel/tracing/buffer_size_kb 8192
    write /sys/kernel/tracing/events/kvm/kvm_inj_exception/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_emulate_insn/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_userspace_exit/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_exit/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_pio/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_mmio/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_hypercall/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_fast_mmio/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_inj_virq/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_pic_set_irq/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_ioapic_set_irq/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_msi_set_irq/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_set_irq/enable 1
    write /sys/kernel/tracing/events/kvm/kvm_apic_accept_irq/enable 1'
    DESSERT_KVM_TRACE_ON='    write /sys/kernel/tracing/tracing_on 1'
    DESSERT_KVM_TRACE_STOP='    write /sys/kernel/tracing/tracing_on 0'
  fi
}

# --- software rendering for GPUs Google's image has no driver for (AMD) -- dessert_gpu_* functions ---
# Google's image renders through ANGLE -> Vulkan, and its only Vulkan driver is Intel's ANV (/vendor/lib64/hw/vulkan.intel.so);
# buffers come from minigbm (gralloc, /vendor/lib64/libminigbm_gralloc.so), which has no amdgpu backend. On a laptop whose GPU
# is not Intel's, "software GPU" mode swaps in (a) SwiftShader, a CPU Vulkan driver, over vulkan.intel.so (ro.hardware.vulkan=intel
# keeps working, no prop change) and (b) a gralloc whose generic linear-buffer backend answers to DRM driver "amdgpu" and which
# lets the CPU driver lock any buffer (tools/patch_gralloc_amdgpu.py; likewise libgbm.so, tools/patch_libgbm_amdgpu.py).
# GPU_SOFTWARE in dessert.cfg: auto (default: only when no Intel GPU is present and another GPU driver is bound, or Intel Gen <= 8
# which lacks Vulkan support in Google's image), 1 (force, even on Intel), 0 (never). SYSFS= and NEWROOT= are only for tools/test_gpu_select.sh.
DESSERT_GRALLOC_SHA=d48536951fd0e9643e71a5c8843e90833ce3e212e182782185470e2fbbfad673
DESSERT_LIBGBM_SHA=64a0f2537a5917822cb3f538dc74229e7ccf4ca45a30265bb97f742678ba294e
# vulkan.intel.so is replaced whole (nothing of it is reused), so every Google build's copy is listed: 16833189, 17068098.
# tools/port_build.py checks these three against a new build (FAIL when the new copy is not listed).
DESSERT_VKINTEL_SHA="5c687450523ea9ed9e8d4d9cc98ef4fef6c8d592d46db4bf425ad571dc6f7c73 1fd3a1230c4bbd3815d958d305548b7dd2d74f6ad84e7dfa6f96819352dfa5b3"
# "cardN driver" per DRM card (connectors like card0-eDP-1 are skipped); driver "none" = no driver bound.
dessert_gpu_cards() {
  for c in ${SYSFS:-/sys}/class/drm/card*; do
    [ -e "$c" ] || continue
    case ${c##*/} in card*-*) continue;; esac
    d=$(readlink $c/device/driver 2>/dev/null); d=${d##*/}
    echo "${c##*/} ${d:-none}"
  done
}
# A driver that really drives a GPU, as opposed to the firmware framebuffer (simpledrm) or the virtual test driver (vkms).
dessert_gpu_real() { case "$1" in none|simpledrm|simple-framebuffer|efifb|vesafb|vkms) return 1;; esac; return 0; }
# PCI display controllers (class 0x03xxxx) by vendor: "yes" when one is Intel's.
dessert_gpu_intel_pci() {
  for d in ${SYSFS:-/sys}/bus/pci/devices/*; do
    [ -e "$d/class" ] || continue
    case "$(cat $d/class)" in 0x03*) [ "$(cat $d/vendor)" = 0x8086 ] && return 0;; esac
  done
  return 1
}
# Checks if an Intel GPU has native Vulkan hardware support in Google's image (Gen 9 Skylake+).
# Older Intel GPUs (Gen 8 Broadwell, Haswell, Valleyview, Cherryview, Ivy Bridge, Sandy Bridge)
# are rejected by Google's vulkan.intel.so (devinfo->ver < 9) and must fall back to SwiftShader.
dessert_gpu_intel_has_vulkan() {
  [ "${1:-}" = xe ] && return 0

  # Check kernel dmesg for integrated display version (< 9 is Gen 8 or older)
  _ver=$(dmesg 2>/dev/null | grep -m1 -o 'integrated display version [0-9]*' | awk '{print $4}')
  if [ -n "$_ver" ] && [ "$_ver" -lt 9 ] 2>/dev/null; then return 1; fi
  if dmesg 2>/dev/null | grep -qiE 'Found (broadwell|haswell|ivybridge|sandybridge|valleyview|cherryview)'; then return 1; fi

  # Check PCI device IDs of Intel display controllers (legacy Gen <= 8)
  for _d in ${SYSFS:-/sys}/bus/pci/devices/*; do
    [ -e "$_d/class" ] || continue
    case "$(cat "$_d/class" 2>/dev/null)" in 0x03*)
      [ "$(cat "$_d/vendor" 2>/dev/null)" = 0x8086 ] || continue
      _dev=$(cat "$_d/device" 2>/dev/null | tr '[A-Z]' '[a-z]')
      case "$_dev" in
        0x16*) return 1;; # Broadwell Gen 8
        0x04*|0x0a*|0x0c*|0x0d*) return 1;; # Haswell Gen 7.5
        0x0f*|0x22*) return 1;; # Valleyview / Cherryview
        0x015*|0x016*) return 1;; # Ivy Bridge Gen 7
        0x010*|0x011*|0x012*) return 1;; # Sandy Bridge Gen 6
      esac
      ;;
    esac
  done
  return 0
}
# Sets GPU_SW=1 (software rendering wanted) or 0 and logs why. $1 = seconds to wait for a non-Intel driver to bind.
dessert_gpu_decide() {
  GPU_SW=0
  case "${GPU_SOFTWARE:-auto}" in
    0) log "hook: software rendering: off (GPU_SOFTWARE=0)"; return 0;;
    1) GPU_SW=1; log "hook: software rendering: on (GPU_SOFTWARE=1, forced)"; return 0;;
  esac
  w=0; real=; intel=
  while :; do
    real=; intel=
    for e in $(dessert_gpu_cards | tr ' ' ','); do
      drv=${e#*,}
      case "$drv" in i915|xe) intel=$drv;; *) dessert_gpu_real "$drv" && real="$real ${e%%,*}:$drv";; esac
    done
    # Intel (bound, or at least present on the PCI bus): check if supported by image Vulkan driver (Gen 9+)
    if [ -n "$intel" ]; then
      if dessert_gpu_intel_has_vulkan "$intel"; then
        log "hook: software rendering: off (auto; Intel GPU driver $intel bound, Gen 9+ hardware Vulkan supported)"
        return 0
      else
        GPU_SW=1
        log "hook: software rendering: on (auto; Intel GPU driver $intel bound, but Gen <= 8 lacks Vulkan in image; hasvk or SwiftShader)"
        return 0
      fi
    fi
    if dessert_gpu_intel_pci; then
      if dessert_gpu_intel_has_vulkan ""; then
        log "hook: software rendering: off (auto; Intel display controller present)"
        return 0
      else
        GPU_SW=1
        log "hook: software rendering: on (auto; Intel display controller present, but Gen <= 8 lacks Vulkan in image; using SwiftShader)"
        return 0
      fi
    fi
    [ -n "$real" ] && break
    [ $w -ge ${1:-0} ] && break
    sleep 1; w=$((w+1))
  done
  if [ -n "$real" ]; then
    GPU_SW=1; log "hook: software rendering: on (auto; no Intel GPU, DRM:$real, after ${w}s)"
  else
    log "hook: software rendering: off (auto; no DRM GPU driver bound after ${w}s; cards: $(dessert_gpu_cards | tr '\n' ';'))"
  fi
}
# Bind patched/$2 over $3 when it exists and $3 is the exact original ($4 = its sha256). $1 = what it is, for the log.
dessert_gpu_bind() {
  _gt=${GPU_BIND_TAG:-software rendering}
  if [ ! -f "$G/patched/$2" ]; then log "hook: $_gt: dessert/patched/$2 missing ($1 not replaced; stick too old?)"; return 1; fi
  case " $4 " in *" $(sha256sum "$3" | cut -d' ' -f1) "*) ;; *) false;; esac || { log "hook: $_gt: $1 NOT replaced (unexpected original, new Google build?)"; return 1; }
  mount --bind "$G/patched/$2" "$3" && log "hook: $_gt: $1 replaced" || { log "hook: $_gt: $1 bind FAILED"; return 1; }
}
# radv, hasvk or swiftshader: which Vulkan driver to use (GPU_VULKAN=radv|hasvk|swiftshader forces one). auto = RADV when the stick has
# it and amdgpu is bound; hasvk (Mesa's Vulkan driver for Intel Gen 7/7.5/8: Haswell, Broadwell; tools/radv-android/build.sh with
# VK=intel_hasvk) when the stick has it and i915 drives an Intel GPU older than Gen 9; otherwise SwiftShader.
dessert_gpu_vulkan() {
  case "${GPU_VULKAN:-auto}" in
    swiftshader|radv|hasvk) echo "$GPU_VULKAN"; return 0;;
  esac
  if [ -f "$G/patched/vulkan.radv.so" ] && dessert_gpu_cards | grep -q ' amdgpu$'; then echo radv
  elif [ -f "$G/patched/vulkan.hasvk.so" ] && dessert_gpu_cards | grep -q ' i915$' && ! dessert_gpu_intel_has_vulkan i915; then echo hasvk
  else echo swiftshader; fi
}
# (a) gralloc: minigbm gets a backend for DRM driver "amdgpu" (linear dumb buffers); libgbm (camera/codec HALs) likewise.
# (b) SwiftShader over the Intel Vulkan driver. Without (a) or (b) nothing can draw, so any failure there cancels the prop changes.
dessert_gpu_enable() {
  V=${NEWROOT:-/new}/vendor
  dessert_gpu_bind "gralloc (libminigbm_gralloc, amdgpu backend)" libminigbm_gralloc.amdgpu.so $V/lib64/libminigbm_gralloc.so $DESSERT_GRALLOC_SHA || GPU_SW=0
  dessert_gpu_bind "libgbm (amdgpu backend)" libgbm.amdgpu.so $V/lib64/libgbm.so $DESSERT_LIBGBM_SHA
  # RADV or hasvk (Mesa, real GPU; see dessert_gpu_vulkan) when chosen and bindable; otherwise SwiftShader. GPU_VK says which one draws
  # (the CPU stays on Google's power default unless it is SwiftShader; only SwiftShader counts as software rendering for the UI:
  # ro.dessert.software_rendering below, optimize.sh turns the animations off only then; issue 53).
  # GPU_VULKAN in dessert.cfg: auto (default), radv, hasvk, swiftshader.
  GPU_VK=none
  case "$(dessert_gpu_vulkan)" in
    radv) dessert_gpu_bind "Vulkan driver (RADV, AMD GPU)" vulkan.radv.so $V/lib64/hw/vulkan.intel.so "$DESSERT_VKINTEL_SHA" && GPU_VK=radv;;
    hasvk) dessert_gpu_bind "Vulkan driver (hasvk, Intel Gen 7.5/8 GPU)" vulkan.hasvk.so $V/lib64/hw/vulkan.intel.so "$DESSERT_VKINTEL_SHA" && GPU_VK=hasvk;;
  esac
  if [ $GPU_VK = none ]; then
    dessert_gpu_bind "Vulkan driver (SwiftShader, CPU)" vulkan.swiftshader.so $V/lib64/hw/vulkan.intel.so "$DESSERT_VKINTEL_SHA" && GPU_VK=swiftshader || GPU_SW=0
  fi
}
# vulkan or gl: what apps (HWUI) and SurfaceFlinger (RenderEngine) draw with when GPU_SW=1. Skia on Vulkan needs 2 queues in the
# graphics family: SwiftShader and older RADV builds have 1, and every app then aborts ("queueCount < kRequestedQueueCount"), so
# those stay on Skia-GL through ANGLE. tools/radv-android/patch_mesa.py gives RADV 2 queues and the marker string checked here
# (idea from alesimula/project-churro and fukayatti/gbos-x86-port, both on Skia-Vulkan on Ryzen APUs). GPU_UI=gl|vulkan in
# dessert.cfg forces one (auto = vulkan only on a marked RADV). $1 = GPU_VK, $2 = the bound Vulkan driver file.
dessert_gpu_ui() {
  case "${GPU_UI:-auto}" in gl|vulkan) echo "$GPU_UI"; return 0;; esac
  if [ "$1" = radv ] && grep -a -q 'DESSERT_RADV_GFX_QUEUES=2' "$2" 2>/dev/null; then echo vulkan; else echo gl; fi
}
# Arrow Lake-H graphics (8086:7d51) on xe (hwdetect.sh, dessert_arl_opts): Google's Vulkan driver supports them, its minigbm refuses the PCI
# id. The libraries with the id added (tools/patch_minigbm_arl.py) go over Google's, and the composer stays off overlay planes and the
# colour pipeline (app windows turned black under the mouse pointer). gbOS86 issue 174, LG Gram Pro 16. Sets GPU_ARL=1 when it applies.
dessert_arl_gralloc() {
  GPU_ARL=0
  [ "${GPU_SW:-0}" = 1 ] && return 0
  dessert_gpu_cards | grep -q ' xe$' || return 0
  for d in ${SYSFS:-/sys}/bus/pci/devices/*; do
    [ "$(cat $d/vendor 2>/dev/null):$(cat $d/device 2>/dev/null)" = 0x8086:0x7d51 ] || continue
    GPU_ARL=1; break
  done
  [ $GPU_ARL = 1 ] || return 0
  V=${NEWROOT:-/new}/vendor; GPU_BIND_TAG="Arrow Lake graphics"
  dessert_gpu_bind "gralloc (libminigbm_gralloc with 8086:7d51)" libminigbm_gralloc.arl.so $V/lib64/libminigbm_gralloc.so $DESSERT_GRALLOC_SHA || GPU_ARL=0
  dessert_gpu_bind "libgbm (with 8086:7d51)" libgbm.arl.so $V/lib64/libgbm.so $DESSERT_LIBGBM_SHA
  GPU_BIND_TAG=
}
# --- end software rendering ---

# Let the DRM driver (amdgpu probes for several seconds and loads ~20 firmware files) finish before deciding.
dessert_gpu_decide ${GPU_WAIT:-25}
[ "$GPU_SW" = 1 ] && dessert_gpu_enable
dessert_arl_gralloc
GPU_UI_IS=gl
if [ "$GPU_SW" = 1 ]; then
  GPU_UI_IS=$(dessert_gpu_ui "${GPU_VK:-none}" "$G/patched/vulkan.$GPU_VK.so")
  log "hook: UI drawing: Skia on $([ "$GPU_UI_IS" = vulkan ] && echo Vulkan || echo GL) (Vulkan driver ${GPU_VK:-none}, GPU_UI=${GPU_UI:-auto})"
fi
# CPU governor/EPP after boot (dessert_cpu_power in optimize.sh, CPURC below): "performance" only when the CPU draws every frame or
# CPU_PERFORMANCE=1 in dessert.cfg; otherwise Google's powertool default. ro.dessert.cpu_performance=1 (vendor build.prop) tells optimize.sh.
CPUPERF=0
# (hasvk: the Intel GPU draws, so Google's default stays)
if { [ "$GPU_SW" = 1 ] && [ "${GPU_VK:-}" != hasvk ]; } || [ "${CPU_PERFORMANCE:-0}" = 1 ]; then CPUPERF=1; fi
log "hook: CPU after boot: $([ $CPUPERF = 1 ] && echo "performance (software rendering=${GPU_SW:-0}, CPU_PERFORMANCE=${CPU_PERFORMANCE:-0})" || echo "Google's powertool default")"

# Set up DRM device nodes cleanly before switch_root
dessert_drm_setup() {
  mkdir -p -m 0755 /dev/dri
  for _c in /sys/class/drm/card[0-9]* /sys/class/drm/renderD[0-9]*; do
    [ -f "$_c/dev" ] || continue
    _name=${_c##*/}
    _dev=$(cat "$_c/dev")
    [ -c "/dev/dri/$_name" ] || mknod -m 0666 "/dev/dri/$_name" c ${_dev%:*} ${_dev#*:}
  done
  _prim=
  for _s in /sys/class/drm/card*-*/status; do
    [ -f "$_s" ] || continue
    if grep -q '^connected' "$_s" 2>/dev/null; then
      _prim=${_s%/status}; _prim=${_prim##*/}; _prim=${_prim%%-*}; break
    fi
  done
  if [ -z "$_prim" ]; then
    for _c in /sys/class/drm/card[0-9]*; do
      case ${_c##*/} in card*-*) continue;; esac
      _drv=$(readlink "$_c/device/driver" 2>/dev/null); _drv=${_drv##*/}
      case "$_drv" in i915|xe|amdgpu|nouveau|radeon) _prim=${_c##*/}; break;; esac
    done
  fi
  if [ -n "$_prim" ] && [ "$_prim" != "card0" ] && [ -f "/sys/class/drm/$_prim/dev" ]; then
    _pdev=$(cat "/sys/class/drm/$_prim/dev")
    rm -f /dev/dri/card0
    mknod -m 0666 /dev/dri/card0 c ${_pdev%:*} ${_pdev#*:}
    log "hook: primary display on $_prim ($_pdev), mapped to /dev/dri/card0"
  fi
  chmod 0666 /dev/dri/* 2>/dev/null || true
}
dessert_drm_setup

# Full CPU speed while Android boots, on every machine. Only for the boot: at boot_completed dessert.rc hands the CPUs back to Google's
# powertool (optimize.sh cpu balanced, see dessert_cpu_power there), except in software rendering or with CPU_PERFORMANCE=1 in dessert.cfg.
for _g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
  echo performance > "$_g" 2>/dev/null || true
done
for _e in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
  echo performance > "$_e" 2>/dev/null || true
done

# --- power button ---
# POWER_BUTTON in dessert.cfg: what a short press of the power button does while the screen is on. Google's desktop policy
# (config_shortPressOnPowerBehavior=6 in /product/overlay/FrameworkDesktopOverlay.apk) locks on the first press and turns the
# screen off only on the second (Latitude 7320 boot 11, 2026-12-02). PhoneWindowManager reads Settings.Global
# power_button_short_press before that resource, so no overlay is needed: 1 = go to sleep at once.
#   sleep  screen off on the first press          lock  Google's behaviour (the setting is removed)
#   auto   (default) sleep on the Latitude 7320 Detachable (a tablet: one press should turn it off), Google's elsewhere (untouched)
# Prints the settings command for the dessert_powerbtn service, or nothing.
dessert_power_button_cmd() { # $1 = POWER_BUTTON, $2 = sysfs root (tests)
  _pb=$1
  if [ "$_pb" = auto ]; then
    [ "$(cat "${2:-/sys}/class/dmi/id/product_name" 2>/dev/null)" = "Latitude 7320 Detachable" ] && _pb=sleep || return 0
  fi
  case "$_pb" in
    sleep) echo "settings put global power_button_short_press 1" ;;
    lock) echo "settings delete global power_button_short_press" ;;
    *) log "hook: POWER_BUTTON=$_pb ignored (auto, sleep or lock)" ;;
  esac
}
# --- end power button ---

# --- charge limit ---
# CHARGE_LIMIT in dessert.cfg (idea from mateusseiboth/android_device_pc_x86_64, power/ChargeLimit.cpp): stop charging at N % (50-100)
# through the kernel's charge_control_end_threshold (dell-laptop, thinkpad_acpi, asus-wmi, huawei-wmi, lg-laptop, system76, msi-ec...),
# starting again 5 % lower where the firmware has a start threshold. Google's charge-control HAL is disabled here, so nothing else sets
# it. Dell: the thresholds only count in its "Custom" charge mode, so that mode is selected; 100 selects "Standard" again. The firmware
# keeps the values (Windows sees them too); unset = leave the firmware alone. Log: stage0-dmesg.txt "hook: charge limit".
dessert_charge_limit_apply() { # $1 = limit, $2 = power_supply dir; prints how many batteries took it
  _cl_n=0
  for _cl_b in "$2"/*; do
    [ "$(cat "$_cl_b/type" 2>/dev/null)" = Battery ] || continue
    [ -e "$_cl_b/charge_control_end_threshold" ] || continue
    _cl_t=$_cl_b/charge_types
    if [ "$1" = 100 ]; then
      grep -qw Standard "$_cl_t" 2>/dev/null && echo Standard > "$_cl_t" 2>/dev/null
      echo 100 > "$_cl_b/charge_control_end_threshold" 2>/dev/null
    else
      # Start, end, start again: each firmware wants start below end, and the order that works depends on the old values.
      _cl_s=$_cl_b/charge_control_start_threshold
      [ -e "$_cl_s" ] && echo $(($1 - 5)) > "$_cl_s" 2>/dev/null
      echo "$1" > "$_cl_b/charge_control_end_threshold" 2>/dev/null
      [ -e "$_cl_s" ] && echo $(($1 - 5)) > "$_cl_s" 2>/dev/null
      grep -qw Custom "$_cl_t" 2>/dev/null && echo Custom > "$_cl_t" 2>/dev/null
    fi
    log "hook: charge limit ${_cl_b##*/}: end $(cat "$_cl_b/charge_control_end_threshold" 2>/dev/null)%, start $(cat "$_cl_b/charge_control_start_threshold" 2>/dev/null || echo -)%, mode $(cat "$_cl_t" 2>/dev/null || echo -) (CHARGE_LIMIT=$1)"
    _cl_n=$((_cl_n + 1))
  done
  echo $_cl_n
}
dessert_charge_limit() { # $1 = CHARGE_LIMIT, $2 = power_supply dir (tests), $3 = seconds to wait for the vendor driver
  _cl_ps=${2:-/sys/class/power_supply}
  [ -n "$1" ] || return 0
  case "$1" in *[!0-9]*) log "hook: charge limit: CHARGE_LIMIT=$1 ignored (a number from 50 to 100)"; return 0;; esac
  if [ "$1" -lt 50 ] || [ "$1" -gt 100 ]; then log "hook: charge limit: CHARGE_LIMIT=$1 ignored (a number from 50 to 100)"; return 0; fi
  [ "$(dessert_charge_limit_apply "$1" "$_cl_ps")" -gt 0 ] && return 0
  # The vendor driver (dell_laptop, thinkpad_acpi...) adds the threshold when it binds; coldplug may still be loading it.
  (
    _cl_w=${3:-20}
    while [ "$_cl_w" -gt 0 ]; do
      sleep 1; _cl_w=$((_cl_w - 1))
      [ "$(dessert_charge_limit_apply "$1" "$_cl_ps")" -gt 0 ] && exit 0
    done
    log "hook: charge limit: no battery with charge_control_end_threshold (this laptop's driver has no charge limit)"
  ) &
}
# --- end charge limit ---
dessert_charge_limit "${CHARGE_LIMIT:-}"

dessert_configure_boot_debug
dessert_configure_appcast_debug
dessert_configure_camera_debug
dessert_configure_kvm_trace
if [ "${DEBUG_LOGS:-0}" = 1 ]; then
  # KMS-only diagnostics during initial modesets; disabled again at boot_completed.
  echo 0x04 > /sys/module/drm/parameters/debug 2>/dev/null && log "hook: drm.debug=0x04 (KMS) until boot_completed"
else
  log "hook: verbose diagnostics disabled (DEBUG_LOGS=0)"
fi

# Fake ChromeOS boot disk for the boot HAL: misc + vbmeta_a/vbmeta_b with cgpt slot attributes. It runs on a RAM copy (8 MB): a read-write
# loop on the file itself kept it open for writing all boot, so the read-only remount at shutdown (stick_fat.sh) always failed with EBUSY
# and the volume stayed dirty (HANDOFF.md 2026-11-18). The boot HAL's writes are not kept, as on a freshly written stick.
# BOOTDISK_RAM=0 loops the file on the volume (the shutdown watcher then detaches it before the remount).
if [ -f $G/bootdisk.img ]; then
  _bdi=$G/bootdisk.img
  [ "${BOOTDISK_RAM:-1}" != 0 ] && mkdir -p /tmp && cp $G/bootdisk.img /tmp/bootdisk.img 2>/dev/null && _bdi=/tmp/bootdisk.img
  # The partitions appear within milliseconds; a fixed "sleep 1" cost a full second every boot (NVMe boot 30). At most 2 s.
  losetup -P /dev/loop6 $_bdi
  _w=0; while [ ! -e /sys/class/block/loop6p3 ] && [ $_w -lt 40 ]; do sleep 0.05; _w=$((_w+1)); done
  mdev -s
  mknod -m 600 /dev/block/loop6 b 7 6 2>/dev/null
  i=1
  for n in misc vbmeta_a vbmeta_b; do
    [ -e /dev/block/loop6p$i ] || mknod -m 600 /dev/block/loop6p$i b $(tr : ' ' < /sys/class/block/loop6p$i/dev)
    ln -sf /dev/block/loop6p$i /dev/block/by-name/$n
    i=$((i+1))
  done
  for b in boot_a boot_b vendor_boot_a vendor_boot_b init_boot_a init_boot_b; do
    ln -sf /dev/block/loop6p1 /dev/block/by-name/$b
  done
  log "hook: bootdisk on loop6 ($_bdi): $(ls /sys/class/block | grep loop6p | tr '\n' ' ')"
fi

# SKIP_SETUP in dessert.cfg: 1 (the default) masks the SetupWizard APK directories so Android skips initial setup and launches Desktop directly
# (no Google account is added, so features that need one, such as phone pairing, stay off); 0 runs Google's
# SetupWizard. The masking was made unconditional in 9ab314c, which left SKIP_SETUP=0 without any effect; restored here.
# A dessert.cfg without the line keeps the old behaviour (skip), and dessert.cfg ships SKIP_SETUP=1.
if [ "${SKIP_SETUP:-1}" != 0 ]; then
  mkdir -p /tmp/empty_suw
  for suw_dir in /new/product/priv-app/*SetupWizard* /new/system_ext/priv-app/*SetupWizard* /new/product/priv-app/*setupwizard* /new/system_ext/priv-app/*setupwizard*; do
    if [ -d "$suw_dir" ]; then
      mount --bind /tmp/empty_suw "$suw_dir" && log "hook: masked $suw_dir with empty dir"
    fi
  done
else
  log "hook: SKIP_SETUP=0, Google's SetupWizard runs"
fi

# BLOCK_OTA in dessert.cfg (default 1): the OTA payload hosts resolve to nothing. A system update can never be installed here (no A/B
# partitions), and the SetupWizard's "System update" step otherwise loops on the download (issue 24). The check-in host
# (android.googleapis.com) is not touched, so sign-in and Play Services keep working. Bionic reads /system/etc/hosts, so a copy with
# the extra lines is bind-mounted over it. BLOCK_OTA=0 leaves the hosts file alone. Host list: Google's Android Enterprise network
# requirements (ota.googlezip.net and the ota-cacheN caches). On Google build 16833189 Play services' SystemUpdate found a package on
# ota.googlezip.net and retried it (payload metadata only; update_engine refused it), 8 times in a 2-minute boot (7320, 2026-12-04).
if [ "${BLOCK_OTA:-1}" != 0 ] && [ -f /new/system/etc/hosts ]; then
  { cat /new/system/etc/hosts
    for _h in ota.googlezip.net ota-cache1.googlezip.net ota-cache2.googlezip.net ota-cache3.googlezip.net; do
      echo "0.0.0.0 $_h"; echo ":: $_h"
    done; } > /tmp/dessert_hosts
  chmod 644 /tmp/dessert_hosts
  mount --bind /tmp/dessert_hosts /new/system/etc/hosts && log "hook: OTA hosts blocked (BLOCK_OTA=0 in dessert.cfg to allow)" || log "hook: OTA hosts block failed"
fi

# BLOCK_OTA also hides the offer itself. Google's SetupWizard (SetupWizardPrebuilt, OtaCheckTask / CompatCheckinAndUpdate; class keg
# in build 16833189) shows its "System update" step when the first human user has both Gservices values update_url and
# update_required_setup from check-in, and the downgrade-OTA check needs the same two. The hosts block above only stops the
# download, so the wizard still asked (Latitude 5300, 2026-11-30). GoogleServicesFramework's GservicesProvider keeps a local
# "override" table that wins over check-in (update URI .../override; a null value deletes an override): an empty value for both
# makes the wizard log "OtaCheckTask finished: No OTA update available or required" and go on. Play services' own SystemUpdate
# reads the same keys. Written by a root service at boot_completed (root passes the provider's WRITE_GSERVICES check), retried
# while GSF starts, and kept in GSF's database. BLOCK_OTA=0 deletes the two overrides again. Log: logs/boot-N/gservices-ota.txt.
if [ "${BLOCK_OTA:-1}" != 0 ]; then DESSERT_GSERVICES_OTA_BIND="update_url:s: --bind update_required_setup:s:"
else DESSERT_GSERVICES_OTA_BIND="update_url:n: --bind update_required_setup:n:"; fi

# Fake crossystem (no ChromeOS firmware on this laptop)
[ -f $G/crossystem ] && mount --bind $G/crossystem /new/vendor/bin/crossystem && log "hook: crossystem faked"

# Tablet mode (usb/tablet_mode.sh, log logs/boot-N/tablet-mode.txt): on-screen keyboard while the keyboard is folded away or
# detached (TABLET_KEYBOARD=ime|unbind|0), on the Latitude 7320 Detachable and on any convertible, detachable or tablet: DMI
# chassis type 30/31/32, or an input device with SW_TABLET_MODE (thinkpad_acpi "ThinkPad Extra Buttons" on the ThinkPad X380
# Yoga, intel_hid/intel_vbtn switches). The EC keyboard stays an input device in tablet mode, so Android would hide the
# on-screen keyboard (Googlebook's own DesktopDeviceStateProvider also reacts to SW_TABLET_MODE). On a tablet/detachable without a
# switch (Panasonic FZ-G2) tablet_mode.sh takes "no keyboard attached besides the EC's i8042 one" as tablet mode. TABLET_POINTER=unbind|0: detach
# the PS/2 touchpad/TrackPoint (psmouse) in tablet mode, which Android leaves on, pointer included (default unbind on a DMI
# convertible, 0 on a notebook found only through its switch; never without a touchscreen).
# TABLET_EXT_KEYBOARD=desktop|0: desktop mode while the cover is off and a USB/Bluetooth keyboard is typed on.
# With the Latitude rotation trial selected it also keeps fixed-to-user-rotation disabled through Google's
# LaptopController resets. TABLET_MODE=0 turns the helper off.
# ROTATION_OVERRIDE=1 additionally sets config.override_forced_orient (read only by DisplayRotation.configure in
# services.jar: "default" then stops meaning fixed on a PC, for every display, external monitors included).
dessert_tablet_capable() { # $1 = sysfs root; prints why, returns 1 on a plain laptop or desktop
  if [ "$(cat "$1/class/dmi/id/sys_vendor" 2>/dev/null)" = "Dell Inc." ] &&
     [ "$(cat "$1/class/dmi/id/product_name" 2>/dev/null)" = "Latitude 7320 Detachable" ]; then
    echo "Latitude 7320 Detachable"; return 0
  fi
  if [ "$(cat "$1/class/dmi/id/sys_vendor" 2>/dev/null)" = "Microsoft Corporation" ] &&
     [ "$(cat "$1/class/dmi/id/product_name" 2>/dev/null)" = "Surface Pro 8" ]; then
    echo "Surface Pro 8"; return 0
  fi
  _tc=$(cat "$1/class/dmi/id/chassis_type" 2>/dev/null)
  case "$_tc" in 30|31|32) echo "chassis type $_tc"; return 0 ;; esac
  # capabilities/sw is a hex bitmap (words separated by spaces); SW_TABLET_MODE is bit 1 of the last word.
  for _tf in "$1"/class/input/input*/capabilities/sw; do
    [ -f "$_tf" ] || continue
    _tw=$(cat "$_tf" 2>/dev/null); _tw=${_tw##* }
    case "$_tw" in *[2367abefABEF]) echo "SW_TABLET_MODE on $(cat "${_tf%/capabilities/sw}/name" 2>/dev/null)"; return 0 ;; esac
  done
  return 1
}
dessert_tablet_mode_config() {
  DESSERT_TABLET_MODE_START=
  DESSERT_TABLET_MODE_SERVICE=
  DESSERT_ROTATION_OVERRIDE_PROP=
  _tm_sys=${SYSFS:-/sys}
  _tm_why=$(dessert_tablet_capable "$_tm_sys") || return 0
  if [ "${TABLET_MODE:-1}" = 0 ]; then
    log "hook: tablet mode helper disabled (TABLET_MODE=0)"
    return 0
  fi
  if [ ! -f "$G/tablet_mode.sh" ]; then
    log "hook: tablet mode helper missing ($G/tablet_mode.sh)"
    return 0
  fi
  case "${TABLET_KEYBOARD:-ime}" in
    ime|unbind|0) _tm_kbd=${TABLET_KEYBOARD:-ime} ;;
    *) log "hook: TABLET_KEYBOARD=$TABLET_KEYBOARD unknown, using ime"; _tm_kbd=ime ;;
  esac
  # Default: detach the PS/2 touchpad only on a machine that is a convertible by DMI (or the Latitude). A plain notebook found
  # only through its SW_TABLET_MODE switch may have firmware that reports tablet mode by mistake; there it stays on unless
  # TABLET_POINTER=unbind is set. tablet_mode.sh also never detaches it without a touchscreen.
  case "$_tm_why" in SW_TABLET_MODE*) _tm_ptr_def=0 ;; *) _tm_ptr_def=unbind ;; esac
  case "${TABLET_POINTER:-}" in
    unbind|0) _tm_ptr=$TABLET_POINTER ;;
    "") _tm_ptr=$_tm_ptr_def ;;
    *) log "hook: TABLET_POINTER=$TABLET_POINTER unknown, using $_tm_ptr_def"; _tm_ptr=$_tm_ptr_def ;;
  esac
  case "${TABLET_EXT_KEYBOARD:-desktop}" in
    desktop|0) _tm_ext=${TABLET_EXT_KEYBOARD:-desktop} ;;
    *) log "hook: TABLET_EXT_KEYBOARD=$TABLET_EXT_KEYBOARD unknown, using desktop"; _tm_ext=desktop ;;
  esac
  _tm_rot=0
  [ "${DESSERT_SENSOR_ROTATION_POLICY_SELECTED:-0}" = 1 ] && _tm_rot=1
  if [ "$_tm_rot" = 1 ] && [ "${ROTATION_OVERRIDE:-0}" = 1 ]; then
    DESSERT_ROTATION_OVERRIDE_PROP="    setprop config.override_forced_orient true"
  fi
  DESSERT_TABLET_MODE_START="    start dessert_tablet_mode"
  DESSERT_TABLET_MODE_SERVICE="service dessert_tablet_mode /system/bin/sh /postinstall/dessert/tablet_mode.sh /postinstall/dessert/logs/boot-$N/tablet-mode.txt $_tm_rot $_tm_kbd $_tm_ptr $_tm_ext
    user root
    group root input
    seclabel u:r:shell:s0
    oneshot
    disabled"
  log "hook: tablet mode helper queued ($_tm_why; rotation=$_tm_rot keyboard=$_tm_kbd pointer=$_tm_ptr external_keyboard=$_tm_ext override_forced_orient=${ROTATION_OVERRIDE:-0})"
}

# Desktop PCs (issue 105): Google's desktop framework (DesktopDeviceStatePolicy in desktop-services.jar) takes the lid state from
# InputManager's SW_LID. With no input device that has the switch, the state is unknown, and InputManager reports that as closed
# ("DesktopDeviceStateProvider: Receive updated lidOpen: false"). With a monitor connected Android then treats the PC as a laptop
# folded shut and turns off the composer's display 0 (the first connected monitor, reported as "Built-in Screen"): one monitor
# stays black, and after a hot-plug the next one takes its place. A uinput device that has SW_LID, created by Android's own
# uinput command (/system/bin/uinput) at "on boot", before system_server asks, reports the lid open (a new switch reads 0 = open).
# VIRTUAL_LID=auto (default: only without a built-in panel connector (eDP, LVDS, DSI), or on a desktop by its DMI chassis type, and
# without a lid switch), 1 always, 0 never. The chassis type covers all-in-ones and mini PCs whose firmware announces an eDP connector
# (gbOS86 PR 142).
# The device description goes to /dev/dessert-virtual-lid.json (stage0's /dev moves into Android); log logs/boot-N/virtual-lid.txt.
dessert_virtual_lid_config() {
  DESSERT_VIRTUAL_LID_START=
  DESSERT_VIRTUAL_LID_SERVICE=
  _vl_sys=${SYSFS:-/sys}
  _vl_input=${DESSERT_INPUT_DEVICES:-/proc/bus/input/devices}
  _vl_json=${DESSERT_VIRTUAL_LID_JSON:-/dev/dessert-virtual-lid.json}
  case "${VIRTUAL_LID:-auto}" in
    0) log "hook: virtual lid off (VIRTUAL_LID=0)"; return 0 ;;
    1) _vl_why="VIRTUAL_LID=1" ;;
    auto)
      # SMBIOS: 3-7 desktops and towers, 13 all-in-one, 15/16 space-saving and lunch box, 17/23/24 servers, 35 mini PC, 36 stick PC.
      _vl_type=$(cat "$_vl_sys/class/dmi/id/chassis_type" 2>/dev/null) || _vl_type=
      case "$_vl_type" in 3|4|5|6|7|13|15|16|17|23|24|35|36) _vl_desk=1 ;; *) _vl_desk=0 ;; esac
      _vl_conn=0; _vl_why="no built-in panel connector, no lid switch"
      for _vl_c in "$_vl_sys"/class/drm/card*-*; do
        [ -e "$_vl_c" ] || continue
        case "${_vl_c##*/}" in
          card*-eDP-*|card*-LVDS-*|card*-DSI-*)
            [ $_vl_desk = 1 ] || return 0
            _vl_conn=$((_vl_conn + 1)); _vl_why="desktop chassis (type $_vl_type), no lid switch" ;;
          card*-Writeback-*) ;;
          *) _vl_conn=$((_vl_conn + 1)) ;;
        esac
      done
      if [ "$_vl_conn" = 0 ]; then
        log "hook: virtual lid: no display connectors found, skipped"
        return 0
      fi
      # "B: SW=" is a hex bitmap; SW_LID is bit 0, so an odd last digit means the device has a lid switch.
      if grep -q -i '^B: SW=.*[13579bdf]$' "$_vl_input" 2>/dev/null; then
        return 0
      fi ;;
    *) log "hook: VIRTUAL_LID='$VIRTUAL_LID' ignored (auto, 1 or 0)"; return 0 ;;
  esac
  if [ ! -f "${DESSERT_NEW_ROOT:-/new}/system/bin/uinput" ]; then
    log "hook: virtual lid: /system/bin/uinput missing, skipped"
    return 0
  fi
  # EV_SW = 5, SW_LID = 0 (numbers rather than labels; the command accepts both).
  if ! echo '{"id":1,"command":"register","name":"dessert virtual lid","vid":6353,"pid":1,"bus":"host","configuration":[{"type":"UI_SET_EVBIT","data":[5]},{"type":"UI_SET_SWBIT","data":[0]}]}' > "$_vl_json"; then
    log "hook: virtual lid: cannot write $_vl_json, skipped"
    return 0
  fi
  chmod 0644 "$_vl_json" 2>/dev/null
  DESSERT_VIRTUAL_LID_START="    start dessert_virtual_lid"
  # The pipe stays open (sleep), so uinput keeps the device until shutdown.
  DESSERT_VIRTUAL_LID_SERVICE="service dessert_virtual_lid /system/bin/sh -c \"(cat /dev/dessert-virtual-lid.json; exec sleep 2147483647) | /system/bin/uinput - > /postinstall/dessert/logs/boot-$N/virtual-lid.txt 2>&1\"
    user root
    group root input
    seclabel u:r:shell:s0
    disabled"
  log "hook: virtual lid switch (open) queued: $_vl_why"
}

# --- pctool (tools/pctool/dessert_pctool.c; tested by tools/test_pctool.sh) ---
# Fn keys: laptop keys the kernel does not know (brightness, microphone mute, display switch...) get their names from systemd's keyboard
# database, as on Linux desktops. In stage0, so Android already finds them when it opens the keyboard. The 7320 Detachable is left as it
# is (its keys work; dessert-volkeys.ko) unless FN_KEYS=force. FN_KEYS=0 turns it off everywhere.
dessert_fn_keys() {
  _fk=$G/installer/bin/dessert-pctool
  case "${FN_KEYS:-1}" in
    0) log "hook: Fn keys: database off (FN_KEYS=0)"; return 0 ;;
    force) ;;
    *) [ "$(cat "${SYSFS:-/sys}/class/dmi/id/product_name" 2>/dev/null)" = "Latitude 7320 Detachable" ] && return 0 ;;
  esac
  [ -x "$_fk" ] && [ -f "$G/installer/hwdb/60-keyboard.hwdb" ] || { log "hook: Fn keys: dessert-pctool or its database is missing"; return 0; }
  "$_fk" keymap "$G/installer/hwdb/60-keyboard.hwdb" 2>&1 | while read -r _fl; do log "hook: Fn keys: $_fl"; done
}
# In Android (log logs/boot-N/pctool.txt): airplane, Wi-Fi and Bluetooth keys switch Android's own setting (RADIO_KEYS=0: off), and
# PANEL_POWER_SAVING=1 turns on amdgpu's panel power saving on battery.
dessert_pctool_config() {
  DESSERT_PCTOOL_START=
  DESSERT_PCTOOL_SERVICE=
  _pt=
  [ "${RADIO_KEYS:-1}" = 0 ] || _pt="$_pt radio"
  [ "${PANEL_POWER_SAVING:-0}" = 1 ] && _pt="$_pt panel"
  [ -n "$_pt" ] || return 0
  [ -x "$G/installer/bin/dessert-pctool" ] || { log "hook: radio keys: dessert/installer/bin/dessert-pctool is missing"; return 0; }
  DESSERT_PCTOOL_START="    start dessert_pctool"
  DESSERT_PCTOOL_SERVICE="service dessert_pctool /system/bin/sh -c \"exec /postinstall/dessert/installer/bin/dessert-pctool daemon /postinstall/dessert/optimize.sh$_pt > /postinstall/dessert/logs/boot-$N/pctool.txt 2>&1\"
    user root
    group root input
    seclabel u:r:shell:s0
    disabled"
  log "hook: pctool:$_pt"
}
# --- end pctool ---

# System updater (usb/sysupdate.sh, docs/system-update.md). Two optional parts of dessert.rc:
#  - while an update is being tried (dessert/update/state says phase=trying): mark that Android was reached (stage0 then never rolls a new
#    Google build back on its own, /data may be upgraded) and, a minute after boot_completed, record the boot as good (update/boot-ok).
#  - when dessert/dessert86-updater.apk is on the volume: install the app at boot_completed, and the root service the app talks to. The app
#    sets sys.dessert86.sysupdate; the service reads the request from the app's private folder (sysupdate.sh request). Explicit seclabel
#    (init refuses a service without one); no "$" in these lines (init would read it as a property).
dessert_sysupdate_rc() {
  DESSERT_SYSUPDATE_RC=; DESSERT_SYSUPDATE_START=
  [ -f "$G/sysupdate.sh" ] || return 0
  if [ -f "$G/update/state" ] && grep -qx 'phase=trying' "$G/update/state" 2>/dev/null; then
    sed -n 's/^set=//p' "$G/update/state" > "$G/update/android-started" 2>/dev/null; sync
    DESSERT_SYSUPDATE_RC="service dessert_sysupdate_ok /postinstall/busybox sh /postinstall/dessert/sysupdate.sh boot-ok /postinstall/dessert
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled
"
    DESSERT_SYSUPDATE_START="    start dessert_sysupdate_ok"
    log "hook: sysupdate: trying set $(sed -n 's/^seq=//p' "$G/update/state") (try $(sed -n 's/^tries=//p' "$G/update/state")); boot-ok service queued"
  fi
  if [ -f "$G/dessert86-updater.apk" ]; then
    DESSERT_SYSUPDATE_RC="$DESSERT_SYSUPDATE_RC
service dessert_updater_install /postinstall/busybox sh /postinstall/dessert/sysupdate.sh install-app /postinstall/dessert $N
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

service dessert_sysupdate_req /postinstall/busybox sh /postinstall/dessert/sysupdate.sh request
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

on property:sys.dessert86.sysupdate=*
    start dessert_sysupdate_req
"
    DESSERT_SYSUPDATE_START="$DESSERT_SYSUPDATE_START
    start dessert_updater_install"
    log "hook: sysupdate: updater app service queued (dessert86-updater.apk)"
  fi
}

# Qualcomm ath11k_pci (e.g. QCA6390 on Dell XPS 13 9310): Google's wpa_supplicant config forces aggressive
# roaming (android_force_roaming_enabled=1) and periodic bgscan, while Android's ClientModeImpl and s2idle
# resume re-enable 802.11 power save and PCIe ASPM L1 substates, causing DISASSOC_LOW_ACK, 4WAY_HANDSHAKE_TIMEOUT,
# and htt event stalls. Tune only when ath11k_pci is loaded.
dessert_ath11k_wifi_tuning() {
  _aw_root=${NEWROOT:-/new}
  _aw_pm=${DESSERT_PROC_MODULES:-/proc/modules}
  _aw_tmp=${DESSERT_TMP:-/tmp}
  _aw_pci=${DESSERT_SYS_PCI:-/sys/bus/pci}/drivers/ath11k_pci
  DESSERT_ATH11K_PS_RC=
  grep -q '^ath11k_pci ' "$_aw_pm" 2>/dev/null || return 0
  for _aw_d in "$_aw_pci"/*; do
    [ -d "$_aw_d/link" ] || continue
    echo on > "$_aw_d/power/control" 2>/dev/null || true
    for _aw_l in l1_aspm l1_1_aspm l1_2_aspm l1_1_pcipm l1_2_pcipm; do
      [ -w "$_aw_d/link/$_aw_l" ] && echo 0 > "$_aw_d/link/$_aw_l" 2>/dev/null || true
    done
    log "hook: ath11k_pci: disabled PCIe ASPM L1 substates and runtime PM on ${_aw_d##*/}"
  done
  _aw_conf=$_aw_root/vendor/etc/wifi/wpa_supplicant.conf
  if [ -f "$_aw_conf" ]; then
    sed -e 's/^android_force_roaming_enabled=1$/android_force_roaming_enabled=0/' \
        -e 's/^bgscan_enabled=1$/bgscan_enabled=0/' "$_aw_conf" > "$_aw_tmp/wpa_supplicant.conf" \
      && mount --bind "$_aw_tmp/wpa_supplicant.conf" "$_aw_conf" \
      && log "hook: ath11k_pci: disabled forced roaming and bgscan in wpa_supplicant.conf"
  fi
  _aw_ovl=$_aw_root/vendor/etc/wifi/wpa_supplicant_overlay.conf
  if [ -f "$_aw_ovl" ]; then
    grep -v '^bgscan=' "$_aw_ovl" > "$_aw_tmp/wpa_supplicant_overlay.conf" \
      && mount --bind "$_aw_tmp/wpa_supplicant_overlay.conf" "$_aw_ovl" \
      && log "hook: ath11k_pci: removed bgscan from wpa_supplicant_overlay.conf"
  fi
  _aw_reg=
  case "${WIFI_COUNTRY:-}" in
    [A-Z][A-Z]) _aw_reg="/vendor/bin/iw reg set $WIFI_COUNTRY; " ;;
  esac
  _aw_cmd="/system/bin/sh -c \"${_aw_reg}/vendor/bin/iw dev wlan0 set power_save off 2>/dev/null; while true; do sleep 15; /vendor/bin/iw dev wlan0 get power_save 2>/dev/null | grep -q 'Power save: on' && /vendor/bin/iw dev wlan0 set power_save off 2>/dev/null; done\""
  DESSERT_ATH11K_PS_RC="service dessert_ath11k_ps $_aw_cmd
    user root
    group root net_admin
    seclabel u:r:shell:s0
    disabled

on property:init.svc.wpa_supplicant=running
    start dessert_ath11k_ps

on property:init.svc.wpa_supplicant_mainline=running
    start dessert_ath11k_ps

on property:sys.boot_completed=1
    exec_background - root root -- /system/bin/settings put global wifi_scan_always_enabled 0"
}

# Bundled third-party APKs (dessert/apps/*.apk, usb/apps_install.sh): install them with pm at boot_completed when the
# folder holds any apk. Root init service (explicit seclabel; init refuses a service without one), oneshot/disabled,
# started from the on property:sys.boot_completed=1 block below. No "$" in these .rc lines (init reads it as a property).
dessert_apps_rc() {
  DESSERT_APPS_RC=; DESSERT_APPS_START=
  [ -f "$G/apps_install.sh" ] || return 0
  set -- "$G/apps"/*.apk
  [ -e "$1" ] || return 0
  DESSERT_APPS_RC="service dessert_apps_install /postinstall/busybox sh /postinstall/dessert/apps_install.sh /postinstall/dessert $N
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled
"
  DESSERT_APPS_START="    start dessert_apps_install"
  log "hook: bundled apps install service queued ($(ls "$G/apps"/*.apk 2>/dev/null | wc -l | tr -d ' ') apk)"
}

# Logcat to the stick: expose the USB volume inside Android at /postinstall, and overlay
# /system/etc/init with a copy plus dessert.rc (a logcat service writing to this boot's log dir).
# "vid:pid" (lower-case hex, as in Android's IDC file names) of every touchpad that is not on USB, from /proc/bus/input/devices.
# INPUTS= is only for tests.
dessert_touchpads() {
  awk -v RS= -F'\n' '{
    bus = ""; v = ""; p = ""; name = ""
    for (i = 1; i <= NF; i++) {
      if ($i ~ /^I: /) { n = split($i, a, " "); for (j = 1; j <= n; j++) {
        if (a[j] ~ /^Bus=/) bus = substr(a[j], 5); if (a[j] ~ /^Vendor=/) v = substr(a[j], 8); if (a[j] ~ /^Product=/) p = substr(a[j], 9) } }
      if ($i ~ /^N: Name=/) name = tolower($i)
    }
    if (name ~ /touchpad|trackpad/ && bus != "0003" && v != "" && p != "") print tolower(v) ":" tolower(p)
  }' ${INPUTS:-/proc/bus/input/devices} 2>/dev/null | sort -u
}

# USB match-on-chip fingerprint sensors dessert_fp drives: Goodix 27c6:6384 and 27c6:6f94 (MagicBook 14 2026, same protocol),
# FocalTech 2808:a99a and 2808:6553 (Galaxy Book4) (focaltech.h); Validity/Synaptics 9x 138a:0090/0092/0097/009d, 06cb:009a (validity.h, ThinkPad T470-era; 0092 = HP);
# Synaptics Prometheus 06cb:00c4 runs dessert_fp_syna (synaptics.h); Goodix 27c6:533c (XPS 13 9310, host-side matching)
# runs dessert_fp_533c (fingerprint/gm168sec, Milan matcher).
# USBDEVS is for regression tests.
dessert_goodix_fp() {
  for d in ${USBDEVS:-/sys/bus/usb/devices}/*; do
    _gfp="$(cat "$d/idVendor" 2>/dev/null):$(cat "$d/idProduct" 2>/dev/null)"
    case "$_gfp" in
      27c6:6384|27c6:6f94|27c6:533c|2808:a99a|2808:6553|06cb:00c4|138a:0090|138a:0092|138a:0097|138a:009d|06cb:009a) echo "$_gfp"; return ;;
    esac
  done
}

# Android must not be able to change the dessert volume. stage0_init.sh mounts it umask=000 (every file and directory 0777) and SELinux is
# permissive, while Android runs root code from it: dessert_fp, soft_gk, the diag scripts, apex_patch.sh, and hook.sh and dessert.cfg on the next
# boot. So any app could get root. vfat permissions belong to the superblock and a vfat remount ignores uid/gid/umask (HANDOFF.md 2026-11-18),
# so they can only change in stage0_init.sh (a kernel rebuild). Here, per mount, Android gets:
#   /postinstall              the volume, read-only, nosuid, nodev (a bind remount: stage0's /dessert, which the FAT shutdown watcher and the
#                             kmsg copier use, stays writable). exec stays: dessert_fp, soft_gk and the camera tools run from it.
#   /postinstall/dessert/logs    a 64 KB tmpfs, mode 0700 root: without CAP_DAC_OVERRIDE (apps, system_server) nothing can look inside.
#   .../logs/boot-N           this boot's log directory ($L), read-write, nosuid, nodev, noexec. Every writer in Android is a root service.
# Root keeps full access to the rest in a mount namespace of its own (apps never see it writable):
#   unshare -m sh -c 'mount -o remount,bind,rw /postinstall && ...'        (audio/audio-profile.sh does this)
# POSTINSTALL_RW=1 in dessert.cfg keeps the old world-writable /postinstall (debug only: any app can then get root).
# PI = Android's /postinstall (/new/postinstall), LOGDIR = $L, N = boot number. Sets DESSERT_LOGS_PRIVATE=1 when only root can reach logs/boot-N.
# Lines start with "POSTINSTALL:" in stage0-dmesg.txt; "POSTINSTALL-RW" means apps can write something.
# The system updater's way to write the volume from Android (usb/sysupdate.sh su_stick_rw: stage, cancel, boot-ok): /dev/dessert-rw/stick,
# stage0's /dessert read-write (nosuid, nodev, noexec) inside /dev/dessert-rw, a 0700 root directory on /dev's tmpfs: apps and system_server
# (no CAP_DAC_OVERRIDE) cannot go in. The bind's own root is the FAT's umask=000 root directory, so the 0700 directory must stay above
# it, never be the mount point. /dev moves into Android with its mounts (as /dev/dessert-system-log). Without it sysupdate.sh falls back
# to a mount namespace of its own. DESSERT_DEV and DESSERT_VOL are only for tests.
dessert_root_rw() {
  _rd=${DESSERT_DEV:-/dev}/dessert-rw
  if { [ -d "$_rd" ] || mkdir -m 0700 "$_rd"; } && chown 0:0 "$_rd" && chmod 0700 "$_rd" && { [ -d "$_rd/stick" ] || mkdir "$_rd/stick"; } &&
     mount --bind "${DESSERT_VOL:-/dessert}" "$_rd/stick"; then
    mount -o remount,bind,nosuid,nodev,noexec "$_rd/stick" 2>/dev/null || log "hook: POSTINSTALL: /dev/dessert-rw/stick stays suid/dev/exec (remount failed)"
    log "hook: POSTINSTALL: the system updater writes the volume through /dev/dessert-rw/stick (root only)"
    return 0
  fi
  log "hook: POSTINSTALL: /dev/dessert-rw/stick FAILED: the system updater falls back to a mount namespace of its own"
  return 1
}

dessert_postinstall_lockdown() { # PI LOGDIR N
  DESSERT_LOGS_PRIVATE=0
  if [ "${POSTINSTALL_RW:-0}" = 1 ]; then
    log "hook: POSTINSTALL-RW: /postinstall left writable for every app (POSTINSTALL_RW=1 in dessert.cfg; any app can get root; debug only)"
    return 0
  fi
  if ! mount -o remount,bind,ro,nosuid,nodev "$1"; then
    log "hook: POSTINSTALL-RW: read-only remount of /postinstall FAILED: every app can write dessert/ (and get root)"
    return 1
  fi
  dessert_root_rw
  _pl=$1/dessert/logs/boot-$3
  if mount -t tmpfs -o mode=0700,size=64k,nosuid,nodev,noexec dessert-logs "$1/dessert/logs"; then
    if mkdir -m 0700 "$_pl" && mount --bind "$2" "$_pl"; then
      DESSERT_LOGS_PRIVATE=1
      mount -o remount,bind,nosuid,nodev,noexec "$_pl" || log "hook: POSTINSTALL: logs/boot-$3 stays exec (noexec remount failed)"
      log "hook: POSTINSTALL: /postinstall read-only for Android; logs/boot-$3 writable by root only"
      return 0
    fi
    umount "$1/dessert/logs" 2>/dev/null
  fi
  # No root-only gateway: this boot's log directory directly (on the FAT's logs/boot-N); apps can write log files, nothing else.
  if mount --bind "$2" "$_pl"; then
    mount -o remount,bind,nosuid,nodev,noexec "$_pl" 2>/dev/null
    log "hook: POSTINSTALL-RW: /postinstall read-only, but the root-only logs gateway FAILED: apps can write logs/boot-$3"
    return 0
  fi
  log "hook: POSTINSTALL: /postinstall read-only, logs/boot-$3 bind FAILED: no logcat or diag logs from Android this boot"
  return 1
}

# Log file for a service that runs as uid system (dessert_fp appends fingerprint.txt itself; it is the only non-root writer). logs/boot-N is
# root-only (above), and vfat has no per-file owner, so the service gets that one file through /dev/dessert-system-log (mode 0500, owner
# system: it can open the file, O_CREAT included, but not create others): a bind of $L/NAME. Only system and root can reach it, nothing
# else of the volume is writable for them, and the lines still land
# in logs/boot-N/NAME. /dev moves into Android with its mounts (stage0's mount --move). Prints the path to give the service: the logs path
# itself when the logs are not root-only (POSTINSTALL_RW=1 or a fallback) or when the bind fails (then the service logs to logcat only).
# DESSERT_DEV is only for tests.
dessert_system_log() { # NAME
  _sd=${DESSERT_DEV:-/dev}/dessert-system-log
  if [ "${DESSERT_LOGS_PRIVATE:-0}" = 1 ]; then
    if { [ -d "$_sd" ] || mkdir -m 0700 "$_sd"; } && : >> "$L/$1" && : >> "$_sd/$1" && mount --bind "$L/$1" "$_sd/$1" &&
       chmod 0500 "$_sd" && chown 1000:1000 "$_sd"; then
      mount -o remount,bind,nosuid,nodev,noexec "$_sd/$1" 2>/dev/null
      log "hook: POSTINSTALL: logs/boot-$N/$1 writable by system through /dev/dessert-system-log/$1"
      echo "/dev/dessert-system-log/$1"
      return 0
    fi
    log "hook: POSTINSTALL: /dev/dessert-system-log/$1 bind FAILED: that service's file log stays empty (logcat only)"
  fi
  echo "/postinstall/dessert/logs/boot-$N/$1"
}

if mount --bind /dessert /new/postinstall; then
  dessert_postinstall_lockdown /new/postinstall "$L" "$N"
  mkdir -p /tmp/sysinit && cp -a /new/system/etc/init/. /tmp/sysinit/
if [ -f /tmp/sysinit/gscutil.rc ]; then
  rm -f /tmp/sysinit/gscutil.rc && log "hook: gscutil disabled (no Google GSC; avoids /dev/tpm0 wait)"
fi
  rm -f /tmp/sysinit/gscd.rc   # gscd needs Google's security chip (/dev/tpm0); it only crash-loops here
  rm -f /tmp/sysinit/timberslide.rc # timberslide needs ChromeOS EC (/dev/cros_ec); crash-loops on generic PCs
  # check_tpm_clear asks Google's security chip (gscutil/gscd, removed above) whether the TPM was cleared: it always fails here
  # ("HostGscdBusBinderInterfaceUnavailable", exit 76) after 5 s, every boot (Latitude 7320 boot 51), and the TPM is Windows' anyway.
  rm -f /tmp/sysinit/check_tpm_clear.rc
  rm -f /tmp/sysinit/udsattestation.rc # udsattestation needs Titan C security chip; loops on generic PCs
  rm -f /tmp/sysinit/mmd.rc            # disable mmd & 24GB zram/8GB disk swap on pendrive
  # RESOLUTION in dessert.cfg: logical display size (e.g. 2400x1350) that SurfaceFlinger renders at and the
  # display hardware scales to the 1920x1080 panel, so everything looks smaller with stock density.
  case "$RESOLUTION" in [0-9]*x[0-9]*) WMSIZE=$RESOLUTION;; *) WMSIZE=reset;; esac
  # Touchpad flicks: Android's touchpad gesture engine holds motion back for Change_Timeout (200 ms) after touchdown, so a quick flick
  # (40-160 ms) never moves the cursor (Dell Inspiron 14 Plus 7440, Goodix 27C6:0D53, issue 17). Android reads a per-device IDC file
  # from /data/system/devices/idc/Vendor_<vid>_Product_<pid>.idc: one is written for every non-USB touchpad found now, at post-fs-data.
  # TOUCHPAD_FLICK=0 in dessert.cfg turns it off.
  # The Trusty security VM never answers here (software KeyMint/Gatekeeper replace it) but spins one CPU core at 100%: stopped once
  # booted. TRUSTY_VM=1 in dessert.cfg keeps it running (for debugging).
  if [ "${TRUSTY_VM:-0}" = 1 ]; then TRUSTYSTOP="# dessert: Trusty VM kept (TRUSTY_VM=1)"; else TRUSTYSTOP="stop trusty_security_protected_vm_launcher"; fi
  # dessert_skip_setup marks setup as done (user_setup_complete, device_provisioned, ro.setupwizard.mode=DISABLED): only with SKIP_SETUP=1.
  if [ "${SKIP_SETUP:-1}" != 0 ]; then SKIPSETUP_START="    start dessert_skip_setup"; else SKIPSETUP_START="    # dessert: SetupWizard runs (SKIP_SETUP=0)"; fi
  # CPU governor/EPP after boot (dessert_cpu_power in optimize.sh): with a hardware GPU, undo the boot-time "performance" at
  # boot_completed. exec, so it is done before powertool's own boot_completed exec (vendor rc), which then sets Google's default.
  # Software rendering or CPU_PERFORMANCE=1: kept at "performance" (optimize.sh re-applies it after powertool).
  if [ "${CPUPERF:-0}" = 1 ]; then CPURC="# dessert: CPU kept at performance (software rendering or CPU_PERFORMANCE=1), see optimize.sh"
  else CPURC="exec u:r:shell:s0 root root -- /system/bin/sh /postinstall/dessert/optimize.sh cpu balanced"; fi
  # The Surface sleep guard is a daemon and must not be restarted on other laptops. The Latitude camera bridge is opt-in.
  if grep -qi 'Surface' /sys/class/dmi/id/product_name 2>/dev/null; then
    SURFACESTART="start dessert_camera
    start dessert_sleep_guard"
  elif grep -qx 'Latitude 7320 Detachable' /sys/class/dmi/id/product_name 2>/dev/null &&
       [ "${CAMERA_BRIDGE:-0}" = 1 ]; then
    SURFACESTART="start dessert_camera"
  else
    SURFACESTART="# dessert: no DMI-approved camera bridge or Surface sleep guard"
  fi
  # IPU3 cameras (Skylake/Kaby Lake CIO2 8086:9d32; gbOS86 PR #45, Latitude 5290 2-in-1): the sensors give raw Bayer, so
  # device/ipu3-webcam debayers and feeds v4l2loopback for Android's USB camera HAL. It replaces the Surface camera bridge there.
  # The autorotate daemon (device/dessert-autorotate) only on the Latitude 5290 2-in-1, where it was tested.
  CAMSTART="# dessert: no IPU3 camera receiver"; AUTOROTATESTART="# dessert: no autorotate daemon"; TABLETDIAGSTART=
  for d in ${DESSERT_PCI:-/sys/bus/pci/devices}/*; do
    [ "$(cat $d/vendor 2>/dev/null):$(cat $d/device 2>/dev/null)" = 0x8086:0x9d32 ] || continue
    if [ "${CAMERA:-1}" != 0 ] && [ -x "$G/device/ipu3-webcam" ]; then
      CAMSTART="start dessert_ipu3cam"
      SURFACESTART=$(printf '%s\n' "$SURFACESTART" | sed '/^ *start dessert_camera$/d')
      log "hook: IPU3 CIO2 found (${d##*/}): camera bridge dessert_ipu3cam queued"
    fi
    break
  done
  if [ "$(cat ${DESSERT_DMI:-/sys/class/dmi/id}/sys_vendor 2>/dev/null)" = "Dell Inc." ] &&
     [ "$(cat ${DESSERT_DMI:-/sys/class/dmi/id}/product_name 2>/dev/null)" = "Latitude 5290 2-in-1" ] &&
     [ "${AUTOROTATE:-tablet}" != 0 ] && [ -x "$G/device/dessert-autorotate" ]; then
    AUTOROTATESTART="start dessert_autorotate"
  fi
  case "$CAMSTART$AUTOROTATESTART" in *start*) TABLETDIAGSTART="start dessert_tabletdiag" ;; esac
  # IPTSD creates a virtual device with INPUT_PROP_DIRECT. Give Android an explicit built-in touchscreen
  # IDC before InputReader starts; init's copy builtin rejects files sourced from the stick's vfat mount.
  DESSERT_IPTS_IDC_START=
  if grep -q 'Name="IPTS 1B96:0979 Touchscreen"' /proc/bus/input/devices 2>/dev/null; then
    DESSERT_IPTS_IDC_START="    start dessert_surface_laptop1_touch_idc"
    log "hook: Surface Laptop 1 IPTS touchscreen detected; Android touchscreen IDC queued"
  fi
  IDCRC=
  KLRC=
  if dessert_keyboard_wake_wanted && grep -q 'N: Name="AT Translated Set 2 keyboard"' /proc/bus/input/devices 2>/dev/null; then
    if dessert_keyboard_wake_kl /new/system/usr/keylayout/Generic.kl $L/AT_Translated_Set_2_keyboard.kl; then
      KLRC="    mkdir /data/system 0775 system system
    mkdir /data/system/devices 0775 system system
    mkdir /data/system/devices/keylayout 0775 system system
    copy /postinstall/dessert/logs/boot-$N/AT_Translated_Set_2_keyboard.kl /data/system/devices/keylayout/AT_Translated_Set_2_keyboard.kl
    chown system system /data/system/devices/keylayout/AT_Translated_Set_2_keyboard.kl
    chmod 0644 /data/system/devices/keylayout/AT_Translated_Set_2_keyboard.kl"
      log "hook: keyboard wake: a key of the built-in keyboard wakes Android from sleep (KEYBOARD_WAKE=${KEYBOARD_WAKE:-auto})"
    else
      log "hook: keyboard wake NOT set (cannot write the key layout from Generic.kl)"
    fi
  elif [ "${KEYBOARD_WAKE:-auto}" != 0 ]; then
    log "hook: keyboard wake off (KEYBOARD_WAKE=${KEYBOARD_WAKE:-auto}, chassis_type $(cat /sys/class/dmi/id/chassis_type 2>/dev/null), or no AT keyboard)"
  fi
  if [ "${KEYBOARD_WAKE:-auto}" = 0 ] || [ -z "$KLRC" ]; then
    KLRC="    rm /data/system/devices/keylayout/AT_Translated_Set_2_keyboard.kl"
  fi
  if [ "${TOUCHPAD_FLICK:-1}" != 0 ]; then
    for tp in $(dessert_touchpads); do
      IDCN=Vendor_${tp%:*}_Product_${tp#*:}.idc
      printf 'device.internal = 1\ntouch.deviceType = touchPad\ngestureProp.Drumroll_Suppression_Enable = 0\ngestureProp.Change_Timeout = 0.02\n' > $L/$IDCN \
        && IDCRC="$IDCRC
    copy /postinstall/dessert/logs/boot-$N/$IDCN /data/system/devices/idc/$IDCN
    chown system system /data/system/devices/idc/$IDCN
    chmod 0644 /data/system/devices/idc/$IDCN" && log "hook: touchpad $tp: IDC with Change_Timeout=0.02 queued"
    done
    if [ -f $G/surface/Vendor_045e_Product_0c9f.idc ]; then
      IDCRC="$IDCRC
    copy /postinstall/dessert/surface/Vendor_045e_Product_0c9f.idc /data/system/devices/idc/Vendor_045e_Product_0c9f.idc
    chown system system /data/system/devices/idc/Vendor_045e_Product_0c9f.idc
    chmod 0644 /data/system/devices/idc/Vendor_045e_Product_0c9f.idc" && log "hook: Surface precision touchpad IDC queued"
    fi
    [ -n "$IDCRC" ] && IDCRC="    mkdir /data/system 0775 system system
    mkdir /data/system/devices 0775 system system
    mkdir /data/system/devices/idc 0775 system system$IDCRC"
  fi
  # Google's power HAL (libperfmgr) writes the GPU interrupt's CPU affinity through /dev/power/irq-by-name/xe, a link that
  # vendor's set_power_symlinks makes only for the xe driver. On i915 every write failed (1,374 "Failed to write to node" in
  # boot-5's logcat, 2026-11-22) and the media-playback IRQ hint never applied. Point the same name at i915's interrupt; the IRQ
  # number is the same kernel's after switch_root, so it is resolved here and the .rc line needs no shell.
  DESSERT_GPU_IRQ_LINK=
  if [ "${GPU_IRQ_LINK:-1}" = 1 ] && ! ls -d ${DESSERT_PROC_IRQ:-/proc/irq}/*/xe >/dev/null 2>&1; then
    for _gi in ${DESSERT_PROC_IRQ:-/proc/irq}/*/i915; do
      [ -e "$_gi" ] || break
      _gi=${_gi%/i915}; _gi=/proc/irq/${_gi##*/}
      DESSERT_GPU_IRQ_LINK="on property:init.svc.vendor.set_power_symlinks=stopped
    symlink $_gi /dev/power/irq-by-name/xe"
      log "hook: power HAL: /dev/power/irq-by-name/xe -> $_gi (i915's interrupt; vendor only links xe)"
      break
    done
  fi
  DESSERT_SENSOR_TRIAL_START=
  DESSERT_TABLET_MODE_START=
  DESSERT_TABLET_MODE_SERVICE=
  DESSERT_ROTATION_OVERRIDE_PROP=
  DESSERT_VIRTUAL_LID_START=
  DESSERT_VIRTUAL_LID_SERVICE=
  DESSERT_PCTOOL_START=
  DESSERT_PCTOOL_SERVICE=
  DESSERT_CAMERA_CAPTURE_START=
  DESSERT_CAMERA_CAPTURE_SENSOR=${CAMERA_CAPTURE_SENSOR:-ov5675}
  if [ "${CAMERA_CAPTURE_PROBE:-0}" = 1 ] && [ "${FROM:-}" = stick ] &&
     { [ "$DESSERT_CAMERA_CAPTURE_SENSOR" = ov5675 ] || [ "$DESSERT_CAMERA_CAPTURE_SENSOR" = ov8856 ]; }; then
    DESSERT_CAMERA_CAPTURE_START="    start dessert_camera_capture"
  fi
  if [ "${DESSERT_SENSOR_HAL_SELECTED:-0}" = 1 ] && [ -f "$G/sensor_trial_diag.sh" ]; then
    DESSERT_SENSOR_TRIAL_START="    start dessert_sensor_trial"
  fi
  # usb/sleepdiag.sh, log logs/boot-N/sleep.txt: what holds the system awake after a screen-off. Default = DEBUG_LOGS
  # (a diagnostic stick), SLEEP_DIAG=1 forces it on, SLEEP_DIAG=0 off.
  DESSERT_SLEEPDIAG_START=
  if [ "${SLEEP_DIAG:-${DEBUG_LOGS:-0}}" = 1 ] && [ -f "$G/sleepdiag.sh" ]; then
    DESSERT_SLEEPDIAG_START="    start dessert_sleepdiag"
    log "hook: sleep diagnostics queued (sleep.txt)"
  fi
  # usb/lockscreen_diag.sh, log logs/boot-N/lockscreen.txt: the lock-screen clock setting per user, the clock plugins and
  # SystemUI's clock state, at the start and after each change for 30 min. LOCKSCREEN_DIAG=0 = off.
  DESSERT_LOCKSCREEN_DIAG_START=
  if [ "${LOCKSCREEN_DIAG:-1}" != 0 ] && [ -f "$G/lockscreen_diag.sh" ]; then
    DESSERT_LOCKSCREEN_DIAG_START="    start dessert_lockscreen_diag"
    log "hook: lock-screen diagnostics queued (lockscreen.txt)"
  fi
  # usb/smartspace_rebind.sh, log logs/boot-N/smartspace.txt: once the person's user is current, restart user 0's SystemUI
  # once so the lock screen's Smartspace (weather) connects for that user, not headless user 0: only while the lock
  # screen is up (never right after an unlock: it would bring the lock screen back). SMARTSPACE_REBIND=0 = off.
  DESSERT_SMARTSPACE_REBIND_START=
  if [ "${SMARTSPACE_REBIND:-1}" != 0 ] && [ -f "$G/smartspace_rebind.sh" ]; then
    DESSERT_SMARTSPACE_REBIND_START="    start dessert_smartspace_rebind"
    log "hook: lock-screen weather rebind queued (smartspace.txt)"
  fi
  # Button key log (dessert_keylog in hwdetect.sh, logs/boot-N/keys.txt): button devices and power/volume/mute keys only. KEY_LOG=0 = off.
  DESSERT_KEYLOG_START=
  if [ "${KEY_LOG:-1}" != 0 ] && [ -f "$G/hwdetect.sh" ]; then
    DESSERT_KEYLOG_START="    start dessert_keylog"
  fi
  # Pen log (dessert_penlog in hwdetect.sh, logs/boot-N/pen.txt): one line per pen stroke, only where a pen device exists. PEN_LOG=0 = off.
  DESSERT_PENLOG_START=
  if [ "${PEN_LOG:-1}" != 0 ] && [ -f "$G/hwdetect.sh" ]; then
    DESSERT_PENLOG_START="    start dessert_penlog"
  fi
  DESSERT_POWERBTN_CMD=$(dessert_power_button_cmd "${POWER_BUTTON:-auto}")
  DESSERT_POWERBTN_START=
  if [ -n "$DESSERT_POWERBTN_CMD" ]; then
    DESSERT_POWERBTN_START="    start dessert_powerbtn"
    log "hook: power button: $DESSERT_POWERBTN_CMD (POWER_BUTTON=${POWER_BUTTON:-auto})"
  fi
  # usb/system_flags.sh, log logs/boot-N/system-flags.txt: the "System flags" options (hidden Android switches). It also takes a value away
  # again when its option is no longer set, so it runs at every start. Only letters and digits reach dessert.rc.
  DESSERT_FLAGS_ARGS= DESSERT_FLAGS_EARLY= DESSERT_FLAGS_LATE=
  if [ -f "$G/system_flags.sh" ]; then
    for _sf in "UI_BLUR=${UI_BLUR:-}" "WINDOW_CORNERS=${WINDOW_CORNERS:-}" "WINDOW_SHADOWS=${WINDOW_SHADOWS:-}" "WINDOW_LIMIT=${WINDOW_LIMIT:-}" \
        "DESK_LIMIT=${DESK_LIMIT:-}" "CLIPBOARD_CLEAR=${CLIPBOARD_CLEAR:-}"; do
      DESSERT_FLAGS_ARGS="$DESSERT_FLAGS_ARGS ${_sf%%=*}=$(printf %s "${_sf#*=}" | tr -cd 'A-Za-z0-9')"
    done
    DESSERT_FLAGS_EARLY="    start dessert_flags_early"
    DESSERT_FLAGS_LATE="    start dessert_flags_late"
    log "hook: system flags:$DESSERT_FLAGS_ARGS"
  fi
  # usb/phonehub_fix.sh + phonehub-tool.jar, log logs/boot-N/phonehub-fix.txt: Phone Hub flags/settings in /data. PHONEHUB_FIX=0 = off.
  DESSERT_PHONEHUB_START=
  if [ "${PHONEHUB_FIX:-1}" != 0 ] && [ -f "$G/phonehub_fix.sh" ] && [ -f "$G/phonehub-tool.jar" ]; then
    DESSERT_PHONEHUB_START="    start dessert_phonehub_fix"
    log "hook: phone hub settings service queued (phonehub-fix.txt)"
  fi
  dessert_tablet_mode_config
  dessert_virtual_lid_config
  dessert_fn_keys
  dessert_pctool_config
  dessert_sysupdate_rc
  dessert_thermal_hal_select
  dessert_gps_select
  dessert_ath11k_wifi_tuning
  dessert_apps_rc
  FPRC=
  if [ "${FINGERPRINT:-1}" != 0 ]; then
    FPDEV=$(dessert_goodix_fp)
    # Synaptics Prometheus speaks its own protocol: the same HAL built with synaptics.h (fingerprint/build.sh).
    FPBIN=dessert_fp
    case "$FPDEV" in 06cb:00c4) FPBIN=dessert_fp_syna ;; 27c6:533c) FPBIN=dessert_fp_533c ;; esac
    if [ -x "$G/$FPBIN" ]; then
      if [ -n "$FPDEV" ]; then
        # --no-dessert-install lets a live boot delete old-style (DSRT-<id>-...) sensor templates of earlier
        # live boots. Only when neither stage0 ($SYS) nor findfs now sees a DESSERTSYS install: an install
        # may still use such a template, and a disk that was slow to appear must not count as "none".
        # --installed: this boot is the NVMe install (stage0 FROM=nvme), the only boot that gets a
        # persistent /data, so the HAL may delete old-style templates of a /data that no longer exists.
        FPARGS=
        if [ "${FROM:-}" = nvme ]; then
          FPARGS=" --installed"
        elif [ -z "${SYS:-}" ] && [ -z "$(findfs LABEL=DESSERTSYS 2>/dev/null)" ]; then
          FPARGS=" --no-dessert-install"
        fi
        [ "${FINGERPRINT_REPLACE_FOREIGN:-0}" = 1 ] && FPARGS="$FPARGS --replace-foreign"
        FPLOG=$(dessert_system_log fingerprint.txt)
        case "$FPDEV" in
          138a:*|06cb:009a)
            # Validity 9x derives its pre-TLS key from DMI product_name + product_serial; product_serial is root-only,
            # so hand both to dessert_fp (uid system) in a file only it can read (validity.h VALIDITY_DMI_FILE).
            _fp_dmi=${DESSERT_DMI:-/sys/class/dmi/id}
            _fp_prod=$(cat "$_fp_dmi/product_name" 2>/dev/null || true)
            _fp_ser=$(cat "$_fp_dmi/product_serial" 2>/dev/null || true)
            if [ -n "$_fp_prod" ] && [ -n "$_fp_ser" ]; then
              ( umask 077; printf '%s\n%s\n' "$_fp_prod" "$_fp_ser" > "${DESSERT_DEV:-/dev}/dessert-fp-dmi" ) 2>/dev/null &&
                chown 1000:1000 "${DESSERT_DEV:-/dev}/dessert-fp-dmi" 2>/dev/null &&
                chmod 0400 "${DESSERT_DEV:-/dev}/dessert-fp-dmi" 2>/dev/null || true
            fi
            ;;
        esac
        FPRC="# Experimental match-on-chip fingerprint HAL for the exact USB sensor $FPDEV.
service dessert_fp /postinstall/dessert/$FPBIN$FPARGS --log $FPLOG
    class hal
    user system
    group system usb
    seclabel u:r:hal_fingerprint_default:s0
    interface aidl android.hardware.biometrics.fingerprint.IFingerprint/default
    disabled
    oneshot
on post-fs-data
    mkdir /data/vendor/crosfp 0770 system system
    mkdir /data/vendor/crosfp/dessert_fp 0770 system system
    start dessert_fp"
        # usb/ror_clear.sh, log logs/boot-N/ror.txt: undoes Play services' resume-on-reboot request of every boot, which
        # otherwise makes the second unlock of a boot password-only (no fingerprint).
        if [ -f "$G/ror_clear.sh" ]; then
          FPRC="$FPRC
service dessert_ror_clear /system/bin/sh /postinstall/dessert/ror_clear.sh /postinstall/dessert/logs/boot-$N/ror.txt
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled
on property:sys.boot_completed=1
    start dessert_ror_clear"
        fi
        log "hook: fingerprint: starting $FPBIN for $FPDEV${FPARGS:+ ($FPARGS)}"
      else
        log "hook: fingerprint: no supported sensor (Goodix 27c6:6384/6f94, FocalTech 2808:a99a/6553, Synaptics 06cb:00c4, Goodix 533c, Validity 9x); CrosFP left as-is"
      fi
    else
      log "hook: fingerprint: $FPBIN binary missing; CrosFP left as-is"
    fi
  fi
  # Debug backchannel, off by default: with RUN_SH_BACKCHANNEL=1 in dessert.cfg, a dessert/run.sh put on the volume (from another computer) is
  # moved into this boot's log directory now, and dessert_sync runs logs/boot-N/run.sh as root (output in logs/boot-N/run.log, then deletes it).
  # Only while that directory is reachable by root alone (dessert_postinstall_lockdown above): any other writer of it would get root within 5 s.
  # Only for debugging a laptop with no shell or adb; remove the line afterwards.
  DESSERT_RUN_SH=
  if [ "${RUN_SH_BACKCHANNEL:-0}" = 1 ] && [ "${DESSERT_LOGS_PRIVATE:-0}" = 1 ]; then
    DESSERT_RUN_SH="if [ -f /postinstall/dessert/logs/boot-$N/run.sh ]; then sh /postinstall/dessert/logs/boot-$N/run.sh > /postinstall/dessert/logs/boot-$N/run.log 2>&1; rm -f /postinstall/dessert/logs/boot-$N/run.sh; fi; "
    if [ -f $G/run.sh ]; then mv -f $G/run.sh $L/run.sh || log "hook: RUN_SH_BACKCHANNEL=1: cannot move dessert/run.sh into logs/boot-$N"; fi
    log "hook: RUN_SH_BACKCHANNEL=1: dessert_sync runs dessert/logs/boot-$N/run.sh as root (debug only)"
  elif [ "${RUN_SH_BACKCHANNEL:-0}" = 1 ]; then
    log "hook: RUN_SH_BACKCHANNEL=1 ignored: logs/boot-$N is not root-only this boot (see the POSTINSTALL lines)"
  elif [ -f $G/run.sh ]; then
    log "hook: dessert/run.sh present but ignored (RUN_SH_BACKCHANNEL is not 1 in dessert.cfg)"
  fi
  cat > /tmp/sysinit/dessert.rc <<RC
# Rotate at 1 MB: on this stick, data written past ~4 MB of a file that stays open never reaches
# the FAT cluster chain before power-off (fsck: "size ... should at most be 4046848"). Rotating
# closes each file; logcat.txt is newest, then logcat.txt.1, .2, ...
# Rotate at 1 MB, keep last 10 files to reduce USB flash drive write wear and I/O latency
service dessert_logcat /system/bin/logcat -b all -v threadtime -r 1024 -n 10 -f /postinstall/dessert/logs/boot-$N/logcat.txt$DESSERT_LOGCAT_FILTER
    user root
    group root log
    seclabel u:r:shell:s0

# The first 10 minutes on their own: logcat.txt's 11 MB ring covered only the last 5.8 h of a 6.9 h boot (boot 19), so the start,
# where most failures are, was gone. 41 files of 1 MB is room for well over 10 minutes; timeout then stops it for the rest of the boot.
service dessert_logcat_boot /system/bin/timeout 600 /system/bin/logcat -b all -v threadtime -r 1024 -n 40 -f /postinstall/dessert/logs/boot-$N/logcat-boot.txt$DESSERT_LOGCAT_FILTER
    user root
    group root log
    seclabel u:r:shell:s0
    oneshot

# Crash buffer only (FATAL EXCEPTION / native crashes): small, so it survives a hard power-off.
service dessert_crashlog /system/bin/logcat -b crash -v threadtime -f /postinstall/dessert/logs/boot-$N/crash.txt
    user root
    group root log
    seclabel u:r:shell:s0

# Camera debugging (started only when CAMERA_DEBUG=1, see dessert_configure_camera_debug). libcamera at INFO: its debug level is hundreds of
# lines a second and would push everything else out; camera_debug.sh keeps the newest of those per camera session. Everything else from WARN.
service dessert_camera_logcat /system/bin/logcat -b all -v threadtime -r 1024 -n 6 -f /postinstall/dessert/logs/boot-$N/camera-logcat.txt $DESSERT_CAMDEBUG_TAGS *:W
    user root
    group root log
    seclabel u:r:shell:s0
    disabled

service dessert_camera_debug /system/bin/sh /postinstall/dessert/camera_debug.sh /postinstall/dessert/logs/boot-$N/
    user root
    group root log camera
    seclabel u:r:shell:s0
    oneshot
    disabled

# App Cast attestation capture (started only when APPCAST_DEBUG=1, see dessert_configure_appcast_debug).
# Own filterspec: the key tags at VERBOSE plus everything else at INFO (so the streaming app and the
# phone-side verdict still show), independent of DESSERT_LOGCAT_FILTER which drops keystore2 to :F.
service dessert_appcast_log /system/bin/logcat -b all -v threadtime -r 1024 -n 20 -f /postinstall/dessert/logs/boot-$N/appcast.txt MultideviceSync:V Phenotype:V keystore2:V RemoteProvisioning:V IRPC:V *:I
    user root
    group root log
    seclabel u:r:shell:s0

# The laptop is usually powered off by hand, so flush the logs to the stick every 5 s.
# DESSERT_RUN_SH is empty unless RUN_SH_BACKCHANNEL=1 (see above). hook.sh expands it here, so init never sees a property reference.
service dessert_sync /system/bin/sh -c "while true; do sleep 5; ${DESSERT_RUN_SH}sync; done"
    user root
    group root
    seclabel u:r:shell:s0

# Sound diagnostics, 60 s after boot: ALSA cards/PCMs/codec (incl. control names) and audioserver state.
service dessert_audiodiag /system/bin/sh -c "sleep 60; cd /proc/asound; ( head -n 3000 cards pcm devices card*/id card*/codec*; ls -l /dev/snd; grep '^N: Name' /proc/bus/input/devices; dumpsys media.audio_flinger; dumpsys media.audio_policy ) > /postinstall/dessert/logs/boot-$N/audio.txt 2>&1; sh /postinstall/dessert/audio/mixdiag.sh $N"
    user root
    group root audio
    seclabel u:r:shell:s0
    oneshot

# Sensors diagnostics, 60 s after boot: active HAL config, IIO values/access labels, service and framework enumeration.
service dessert_sensordiag /system/bin/sh /postinstall/dessert/sensordiag.sh /postinstall/dessert/logs/boot-$N/sensors.txt
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

service dessert_sleepdiag /system/bin/sh /postinstall/dessert/sleepdiag.sh /postinstall/dessert/logs/boot-$N/sleep.txt
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

service dessert_lockscreen_diag /system/bin/sh /postinstall/dessert/lockscreen_diag.sh /postinstall/dessert/logs/boot-$N/lockscreen.txt
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

service dessert_smartspace_rebind /system/bin/sh /postinstall/dessert/smartspace_rebind.sh /postinstall/dessert/logs/boot-$N/smartspace.txt
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Phone Hub flags and settings in Android's /data (usb/phonehub_fix.sh), polls up to 30 min for a signed-in user.
service dessert_phonehub_fix /system/bin/sh /postinstall/dessert/phonehub_fix.sh /postinstall/dessert /postinstall/dessert/logs/boot-$N/phonehub-fix.txt
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

service dessert_sensor_trial /system/bin/sh /postinstall/dessert/sensor_trial_diag.sh /postinstall/dessert/logs/boot-$N/sensor-trial.txt
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

$DESSERT_TABLET_MODE_SERVICE

$DESSERT_VIRTUAL_LID_SERVICE

$DESSERT_PCTOOL_SERVICE

$DESSERT_SYSUPDATE_RC

$DESSERT_APPS_RC

# Gservices overrides for the SetupWizard's OTA step (BLOCK_OTA, see above): retried while GoogleServicesFramework starts.
service dessert_gservices_ota /system/bin/sh -c "for t in 1 2 3 4 5 6 7 8 9 10 11 12; do date; content update --uri content://com.google.android.gsf.gservices/override --bind $DESSERT_GSERVICES_OTA_BIND && echo ok && break; sleep 10; done > /postinstall/dessert/logs/boot-$N/gservices-ota.txt 2>&1"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Capture camera probe state as soon as Android finishes booting.
service dessert_cameradiag /system/bin/sh -c ". /postinstall/dessert/hwdetect.sh; ( date; dessert_report_camera_bus_devices; dessert_report_camera_sensors; dessert_report_camera_media_graph; dessert_report_camera_debug ) > /postinstall/dessert/logs/boot-$N/camera.txt 2>&1"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

service dessert_camera_capture /system/bin/sh /postinstall/dessert/installer/bin/camera-capture-diag.sh /postinstall/dessert/logs/boot-$N/camera-capture.txt $DESSERT_CAMERA_CAPTURE_SENSOR
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# DRM card0 is configured directly in stage0_init before Android init starts.
on early-init
    # /dev/input, /dev/dri and /dev/snd were made by stage0's mdev before Android, so they carry tmpfs instead of their policy
    # labels (input_device, gpu_device, audio_device): boot-5 (2026-11-22) logged denials for touchpad-inhibitor, the composer,
    # surfaceflinger and system_server on them, hidden only by permissive mode.
    restorecon_recursive /dev/input
    restorecon_recursive /dev/dri
    restorecon_recursive /dev/snd
    setprop sys.dessert_dri_fixed 1
$DESSERT_ROTATION_OVERRIDE_PROP
on property:sys.dessert_dri_fixed=1
    restart vendor.drm-widevine-hal
$DESSERT_GPU_IRQ_LINK

on post-fs-data
$IDCRC
$KLRC
$DESSERT_IPTS_IDC_START
on boot
    setprop persist.zygote.zygote_next.start_on_boot false
    start dessert_nativezygote
$DESSERT_VIRTUAL_LID_START
$DESSERT_FLAGS_EARLY
on property:sys.boot_completed=1
    # marker for the automatic error reports (sysupdate.sh errors): a boot without it never finished
    write /postinstall/dessert/logs/boot-$N/boot-completed 1
$DESSERT_DRM_DEBUG_STOP
$DESSERT_KVM_TRACE_STOP
    # Speakup synth hardware probe causes kernel panic if unassigned
    write /sys/accessibility/speakup/synth none
    # CPU governor/EPP back to Google's powertool (hardware GPU), see CPURC in hook.sh.
    $CPURC
    $TRUSTYSTOP
$SKIPSETUP_START
    start dessert_optimize
    start dessert_powerdiag
    start dessert_sensordiag
$DESSERT_SLEEPDIAG_START
$DESSERT_LOCKSCREEN_DIAG_START
$DESSERT_SMARTSPACE_REBIND_START
$DESSERT_KEYLOG_START
$DESSERT_PENLOG_START
$DESSERT_POWERBTN_START
$DESSERT_FLAGS_LATE
$DESSERT_TABLET_MODE_START
$DESSERT_PCTOOL_START
$DESSERT_SYSUPDATE_START
$DESSERT_APPS_START
    start dessert_gservices_ota
$DESSERT_PHONEHUB_START
$DESSERT_SENSOR_TRIAL_START
    start dessert_cameradiag
$DESSERT_CAMERA_CAPTURE_START
$DESSERT_CAMDEBUG_START
    start dessert_devname
    start dessert_talkback
    start dessert_refresh
    start dessert_wifi_resume
    start dessert_rotation_tile
    start dessert_iptsd
    $SURFACESTART
    $CAMSTART
    $AUTOROTATESTART
    $TABLETDIAGSTART
    start dessert_wmsize
$DESSERT_DEBUG_DIAGNOSTIC_START
    start dessert_ksu

# update_engine runs normally to satisfy GMS binder without crashing

# Skip SetupWizard completely and launch desktop (animations/blur are handled by optimize.sh, software rendering only)
service dessert_skip_setup /system/bin/sh -c "sleep 1; settings put --user 0 secure user_setup_complete 1; settings put --user 10 secure user_setup_complete 1; settings put secure user_setup_complete 1; settings put global device_provisioned 1; settings put global setup_wizard_has_run 1; settings put global force_resizable_activities 1; settings put global enable_freeform_support 1; settings put global ota_disable_automatic_update 1; settings put global auto_system_update 0; setprop ro.setupwizard.mode DISABLED; am start --user 10 -a android.intent.action.MAIN -c android.intent.category.HOME 2>/dev/null; am start -n com.google.android.apps.nexuslauncher/.NexusLauncherActivity -a android.intent.action.MAIN -c android.intent.category.HOME 2>/dev/null"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot

# DESSERT System, Gaming and RAM Optimization Service
# Laptop power/fan mode (optimize.sh mode, dessert_power_mode): POWER_MODE in dessert.cfg. After powertool's boot-time default, and each time
# Google's power HAL moves its SoC slider (Battery Saver on/off, boosts): the script reads the slider itself.
service dessert_powermode /system/bin/sh /postinstall/dessert/optimize.sh mode
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

on property:vendor.powertool.init=1
    start dessert_powermode

on property:vendor.powerhal.socslider=*
    start dessert_powermode

service dessert_optimize /system/bin/sh /postinstall/dessert/optimize.sh
    user root
    group root
    seclabel u:r:shell:s0
    oneshot

# Touchpad desktop defaults (optimize.sh touchpad): again once the first real user's storage is unlocked, for a user made after boot.
service dessert_touchpad /system/bin/sh /postinstall/dessert/optimize.sh touchpad
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled
on property:sys.user.10.ce_available=true
    start dessert_touchpad

# Android 17 zygote_next (Native Framework Prototype): its subspecies children die in "Reinitialization" here, so isolated app processes
# (Chrome GPU/sandboxed, WebView) never start: blank app windows. usb/native_zygote.sh keeps the framework flag off and logs zygote_next's
# open fds to logs/boot-N/native-zygote.txt. The script runs for the whole boot (it re-applies the flag every minute), so it is oneshot.
service dessert_nativezygote /system/bin/sh /postinstall/dessert/native_zygote.sh $N
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# AI diagnostics (Magic Pointer / AICore): usb/aidiag.sh writes logs/boot-N/ai-1.txt (90 s) and ai-2.txt (4 min).
# The dessert_aidns_* services run one ping per app uid so aidiag can compare DNS as AICore (10107) with
# as.oss (10118), the Private Compute Services app that does reach Google.
service dessert_aidiag /system/bin/sh /postinstall/dessert/aidiag.sh $N
    user root
    group root
    seclabel u:r:shell:s0
    oneshot

service dessert_aidns_10107 /system/bin/sh -c "(ping -c 1 -W 5 www.google.com; ping -c 2 -W 5 ondevicesafety-pa.googleapis.com) > /dev/aidns_10107.txt 2>&1"
    user 10107
    group inet
    seclabel u:r:shell:s0
    oneshot
    disabled

service dessert_aidns_10118 /system/bin/sh -c "(ping -c 1 -W 5 www.google.com; ping -c 2 -W 5 ondevicesafety-pa.googleapis.com) > /dev/aidns_10118.txt 2>&1"
    user 10118
    group inet
    seclabel u:r:shell:s0
    oneshot
    disabled

service dessert_aidns_10119 /system/bin/sh -c "(ping -c 1 -W 5 www.google.com; ping -c 2 -W 5 ondevicesafety-pa.googleapis.com) > /dev/aidns_10119.txt 2>&1"
    user 10119
    group inet
    seclabel u:r:shell:s0
    oneshot
    disabled

service dessert_aidns_2000 /system/bin/sh -c "(ping -c 1 -W 5 www.google.com; ping -c 2 -W 5 ondevicesafety-pa.googleapis.com) > /dev/aidns_2000.txt 2>&1"
    user 2000
    group inet
    seclabel u:r:shell:s0
    oneshot
    disabled

# KernelSU (the kernel part is built into the kernel, kernel/kernelsu/apply.sh): the userspace
# side is the daemon the kernel starts (/data/adb/ksud) and the manager app, which the kernel
# only accepts with the official signing certificate. Both come from the stick (dessert/ksu/).
# Started twice: at post-fs-data (ksud, before the kernel's init.rc runs it) and after
# boot_completed (the manager app; pm needs the framework).
service dessert_ksu /system/bin/sh /postinstall/dessert/ksu/install.sh $N ${KSU_MANAGER:-1}
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Logical display size (RESOLUTION in dessert.cfg); "reset" = native 1920x1080.
service dessert_wmsize /system/bin/wm size $WMSIZE
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Display diagnostics, 70 s after boot (washed-out colours): DRM atomic state (CTM, gamma, Broadcast RGB,
# colour pipeline), i915 pipe/dither/bpc info, panel EDID, and SurfaceFlinger/colour-mode settings.
# CPU power and temperature, 90 s after boot: cpufreq driver/governor/EPP per policy (dessert_cpu_power in optimize.sh, then Google's
# powertool), the thermal zones and their temperatures (millidegrees C), the dessert-cpu kernel log lines, the thermal/power properties
# and what Android's thermal HAL reports. No shell variables here: init reads $ in an .rc line as a property.
service dessert_powerdiag /system/bin/sh -c "sleep 90; ( grep . /sys/devices/system/cpu/intel_pstate/status /sys/devices/system/cpu/intel_pstate/no_turbo /sys/devices/system/cpu/cpufreq/policy*/scaling_driver /sys/devices/system/cpu/cpufreq/policy*/scaling_governor /sys/devices/system/cpu/cpufreq/policy*/energy_performance_preference /sys/devices/system/cpu/cpufreq/policy*/scaling_cur_freq /sys/class/thermal/thermal_zone*/type /sys/class/thermal/thermal_zone*/temp /sys/class/platform-profile/*/name /sys/class/platform-profile/*/choices /sys/class/platform-profile/*/profile /sys/firmware/acpi/platform_profile*; dmesg | grep -E 'dessert-cpu|dessert-power|x86_pkg_temp'; getprop | grep -E 'thermal|powertool|powerhal|dessert'; dumpsys thermalservice ) > /postinstall/dessert/logs/boot-$N/power.txt 2>&1"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

service dessert_displaydiag /system/bin/sh -c "sleep 70; ( mount -t debugfs debugfs /sys/kernel/debug; head -n 20000 /sys/kernel/debug/dri/*/state /sys/kernel/debug/dri/*/i915_display_info /sys/kernel/debug/dri/*/i915_display_capabilities /sys/kernel/debug/dri/*/eDP-1/*; echo EDID; od -A x -t x1 /sys/class/drm/card*-eDP-1/edid; dumpsys SurfaceFlinger; dumpsys color_display; dumpsys display; settings list secure; settings list system ) > /postinstall/dessert/logs/boot-$N/display.txt 2>&1"
    user root
    group root graphics
    seclabel u:r:shell:s0
    oneshot

# Touchpad gestures on the Surface Laptop 7: iptsd (a fork) turns the touchpad's raw frames into a multitouch uinput device.
# The script exits at once without surface/iptsd on the stick and when the machine has no such touchpad; oneshot so init does not restart it.
service dessert_iptsd /system/bin/sh /postinstall/dessert/surface/iptsd-run.sh $N
    user root
    group root input
    seclabel u:r:shell:s0
    oneshot
    disabled

# The IPTSD uinput device uses the source HID vendor/product (1B96:0979). Create its
# Android IDC at post-fs-data, before InputReader enumerates the virtual direct-touch device.
service dessert_surface_laptop1_touch_idc /system/bin/sh -c "mkdir -p /data/system/devices/idc && echo 'device.internal = 1' > /data/system/devices/idc/Vendor_1b96_Product_0979.idc && echo 'touch.deviceType = touchScreen' >> /data/system/devices/idc/Vendor_1b96_Product_0979.idc && echo 'touch.orientationAware = 1' >> /data/system/devices/idc/Vendor_1b96_Product_0979.idc && chown system:system /data/system/devices/idc/Vendor_1b96_Product_0979.idc && chmod 0644 /data/system/devices/idc/Vendor_1b96_Product_0979.idc"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Surface Laptop 7 IPU7 webcam bridge daemon
service dessert_camera /system/bin/sh /postinstall/dessert/surface/surface-camera.sh $N
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# IPU3 camera bridge (Latitude 5290 2-in-1 and other Skylake/Kaby Lake IPU3 laptops), autorotate (5290 only), their diagnostics
service dessert_ipu3cam /system/bin/sh /postinstall/dessert/device/ipu3-camera.sh $N
    user root
    group root camera
    seclabel u:r:shell:s0
    oneshot
    disabled

service dessert_autorotate /system/bin/sh /postinstall/dessert/device/autorotate.sh $N
    user root
    group root input
    seclabel u:r:shell:s0
    oneshot
    disabled

service dessert_tabletdiag /system/bin/sh -c "sleep 75; sh /postinstall/dessert/device/diag.sh $N"
    user root
    group root input camera
    seclabel u:r:shell:s0
    oneshot
    disabled

# Surface Laptop 7 lid and sleep guard daemon
service dessert_sleep_guard /system/bin/sh /postinstall/dessert/surface/sleep-guard.sh
    user root
    group root
    seclabel u:r:shell:s0
    disabled

# 120 Hz built-in panels: "Smooth display" on once per /data (usb/display_refresh.sh, logs/boot-N/refresh.txt). PEAK_REFRESH=0 skips it.
service dessert_refresh /system/bin/sh -c "[ '$PEAK_REFRESH' = 0 ] && exit 0; sh /postinstall/dessert/display_refresh.sh /postinstall/dessert/logs/boot-$N/refresh.txt"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Wi-Fi slow after sleep with Intel's Wi-Fi 7 driver: reconnect once after a resume (usb/wifi_resume.sh, logs/boot-N/wifi-resume.txt).
service dessert_wifi_resume /system/bin/sh /postinstall/dessert/wifi_resume.sh /postinstall/dessert/logs/boot-$N/wifi-resume.txt ${WIFI_RESUME:-auto}
    user root
    group root net_admin
    seclabel u:r:shell:s0
    oneshot
    disabled

# No accelerometer: take the Auto-rotate tile out of Quick Settings, once per user (usb/rotation_tile.sh). ROTATION_TILE=1 keeps it.
service dessert_rotation_tile /system/bin/sh -c "[ '$ROTATION_TILE' = 1 ] && exit 0; sh /postinstall/dessert/rotation_tile.sh /postinstall/dessert/logs/boot-$N/rotation-tile.txt"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# ACCESSIBILITY=talkback in dessert.cfg: switch Google's TalkBack screen reader on (users 0 and 10, as dessert_skip_setup) so a blind user gets speech
# from the first desktop on, without having to find the setting. Done once per /data (marker file), so turning TalkBack off in Settings
# sticks; in live mode /data is tmpfs, so it is switched on every boot. No shell variables here: init reads $ in an .rc line as a property.
service dessert_talkback /system/bin/sh -c "[ '$ACCESSIBILITY' = talkback ] || exit 0; [ -e /data/local/tmp/.dessert_talkback ] && exit 0; sleep 3; settings put --user 0 secure enabled_accessibility_services com.google.android.marvin.talkback/com.google.android.marvin.talkback.TalkBackService; settings put --user 0 secure accessibility_enabled 1; settings put --user 10 secure enabled_accessibility_services com.google.android.marvin.talkback/com.google.android.marvin.talkback.TalkBackService; settings put --user 10 secure accessibility_enabled 1; touch /data/local/tmp/.dessert_talkback"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Button key log, logs/boot-N/keys.txt (dessert_keylog in hwdetect.sh): events of the button devices and the power/volume/mute keys
# of any device, never other keys. Stops after 600 lines.
service dessert_keylog /system/bin/sh -c ". /postinstall/dessert/hwdetect.sh; dessert_keylog /postinstall/dessert/logs/boot-$N/keys.txt"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Pen log, logs/boot-N/pen.txt (dessert_penlog in hwdetect.sh): the pen's axis ranges, then one summary line per stroke.
service dessert_penlog /system/bin/sh -c ". /postinstall/dessert/hwdetect.sh; dessert_penlog /postinstall/dessert/logs/boot-$N/pen.txt"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Power button short press (POWER_BUTTON in dessert.cfg, dessert_power_button_cmd): Settings.Global power_button_short_press.
service dessert_powerbtn /system/bin/sh -c "sleep 5; $DESSERT_POWERBTN_CMD"
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Toolbox > Settings > System flags (usb/system_flags.sh): properties before SystemUI starts, the clipboard once the system is up.
service dessert_flags_early /system/bin/sh /postinstall/dessert/system_flags.sh early /postinstall/dessert/logs/boot-$N/system-flags.txt$DESSERT_FLAGS_ARGS
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled
service dessert_flags_late /system/bin/sh /postinstall/dessert/system_flags.sh late /postinstall/dessert/logs/boot-$N/system-flags.txt$DESSERT_FLAGS_ARGS
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# "Device name" in Settings (Settings.Global.device_name): follows DEVICE_MODEL (resolved at the top of hook.sh) unless it was
# renamed in Android's Settings (usb/device_name.sh).
service dessert_devname /system/bin/sh /postinstall/dessert/device_name.sh "$DEVICE_MODEL" "$(sed -n 's/^ro.product.vendor.model=//p' /new/vendor/build.prop 2>/dev/null | tail -n 1 | tr -cd 'A-Za-z0-9 ._+-')" /data/local/tmp/dessert-device-name /postinstall/dessert/logs/boot-$N/device-name.txt
    user root
    group root
    seclabel u:r:shell:s0
    oneshot
    disabled

# Software Gatekeeper (gatekeeper/soft_gk.c) in place of the Trusty one, which never answers.
service dessert_soft_gk /postinstall/dessert/soft_gk
    class hal
    user system
    group system
    seclabel u:r:hal_gatekeeper_default:s0
    interface aidl android.hardware.gatekeeper.IGatekeeper/default

$DESSERT_THERMAL_HAL_RC

$DESSERT_GPS_RC

$FPRC

$DESSERT_ATH11K_PS_RC

# Trusty security VM (KeyMint/Gatekeeper TEE) as a plain KVM VM: no pKVM on this laptop.
# vendor/build.prop's protected_vm.supported=1 is hidden (see below), so the launcher falls back
# to a non-protected VM; servicemanager starts it on demand for the KeyMint accessors.
on early-init
    setprop ro.boot.hypervisor.vm.supported 1
    # libcutils only uses memfd for apps targeting SDK >= 37; older ones (SetupWizard) go to
    # /dev/ashmem, which needs the Rust ashmem driver. Force memfd (kernel/ashmem_shim answers
    # the ashmem ioctls on memfd).
    setprop sys.use_memfd true
    # Google's product/etc/build.prop sets remote_provisioning.{tee,strongbox}.rkp_only=1: keystore2 then fails every key
    # generation with an attestation challenge ("Trying to get IRPC name" / HARDWARE_TYPE_UNAVAILABLE: the RKP HAL is hidden
    # with Trusty). With 0 it falls back to the KeyMint's own attestation key (km_compat's software one): attested keys
    # generate, with a software-rooted chain that remote verifiers (e.g. the phone side of phone mirroring) still reject.
    setprop remote_provisioning.tee.rkp_only 0
    setprop remote_provisioning.strongbox.rkp_only 0
$DESSERT_APPCAST_PROPS
$DESSERT_CAMDEBUG_PROPS
on init && property:trusty.security_vm.enabled=1
    setprop desktop.security_vm.vm_image /system_ext/etc/vm/trusty_vm/desktop_trusty_ext_boot_signed.elf
    setprop trusty.security_vm.vm_cid 200
    setprop trusty.security_vm.nonsecure_vm_ready 1
    setprop ro.hardware.trusty_ipc_dev.gatekeeper VSOCK:200:0
    setprop storageproxyd_system.trusty_ipc_dev VSOCK:200:0

# Start Trusty before clients can connect. KVM tracing is separately opt-in because it is noisy.
on early-fs
$DESSERT_KVM_TRACE_SETUP
    # Boot the Trusty VM before any KeyMint/StrongBox client connects (vsock startup race).
    start trusty_security_protected_vm_launcher
$DESSERT_KVM_TRACE_ON

on post-fs
$DESSERT_LOGCAT_START
    start dessert_sync
    start dessert_crashlog
on post-fs-data
$DESSERT_LOGCAT_START
$DESSERT_APPCAST_START
$DESSERT_CAMDEBUG_LOG
    start dessert_sync
    start dessert_crashlog
    # KernelSU: the daemon has to be in /data/adb before the kernel's own init.rc runs it.
    start dessert_ksu
RC
  # Conscrypt (and identical) APEX libcrypto: the APEX is signed, so patch a copy and bind it over the
  # original once apexd has activated every APEX (init.rc's "wait_for_prop apexd.status activated" is in
  # on post-fs-data, before zygote-start). See apex_patch.sh.
  if [ -f $G/apex_patch.sh ] && [ "$(grep -c '^    wait_for_prop apexd.status activated$' /tmp/sysinit/hw/init.rc)" = 1 ]; then
    sed -i 's#^    wait_for_prop apexd.status activated$#&\n    exec u:r:shell:s0 root root -- /system/bin/sh /postinstall/dessert/apex_patch.sh#' /tmp/sysinit/hw/init.rc \
      && log "hook: init.rc runs apex_patch.sh after APEX activation"
  else
    log "hook: apex_patch NOT installed (script missing or init.rc anchor not unique)"
  fi
  mount -t tmpfs -o mode=0755 tmpfs /new/system/etc/init && cp -a /tmp/sysinit/. /new/system/etc/init/ \
    && log "hook: logcat -> dessert/logs/boot-$N/logcat.txt ($(ls /new/system/etc/init | wc -l) rc files)" \
    || log "hook: init overlay FAILED"
else
  log "hook: bind /dessert -> /postinstall FAILED"
fi

# vendor/build.prop overrides. Hide protected_vm.supported=1 (no pKVM here). DENSITY in dessert.cfg
# optionally replaces ro.sf.lcd_density (stock 260); unset keeps stock. To make things smaller without
# touching density, use RESOLUTION instead (dessert_wmsize in dessert.rc above).
# The Latitude's LG LP133WF6 is an sRGB panel, not wide-gamut/HDR like Google's: with these true,
# SurfaceFlinger offers DISPLAY_BT2020 and drm_hwcomposer tags eDP as BT.2020 (pale colours; the
# kernel side is fixed in i915_edp_colorspace.sh). Declare it sRGB-only.
# Auto-detect optimal UI density from connected screen if unset or auto
if [ "$DENSITY" = "auto" ] || [ -z "$DENSITY" ]; then
  DENSITY=
  for _s in /sys/class/drm/card*-*/status; do
    [ -f "$_s" ] || continue
    if grep -q '^connected$' "$_s" 2>/dev/null; then
      _d=$(dirname "$_s")
      if [ -f "$_d/modes" ] && [ -s "$_d/modes" ]; then
        _res=$(head -n1 "$_d/modes" 2>/dev/null | tr -d '\r\n')
        if [ -n "$_res" ]; then
          _w=$(echo "$_res" | cut -d'x' -f1)
          _h=$(echo "$_res" | cut -d'x' -f2)
          if [ "$_w" -le 1366 ]; then
            DENSITY=140
          elif [ "$_w" -le 1600 ]; then
            DENSITY=160
          elif [ "$_w" -le 1920 ]; then
            [ "$_h" -ge 1200 ] && DENSITY=180 || DENSITY=160
          elif [ "$_w" -le 2560 ]; then
            DENSITY=220
          elif [ "$_w" -le 2880 ]; then
            DENSITY=240
          else
            DENSITY=320
          fi
          log "hook: auto-detected resolution ${_res}, calculated density: $DENSITY"
          break
        fi
      fi
    fi
  done
fi
case "$DENSITY" in ''|*[!0-9]*) DENSITY=;; esac

# DEVICE_SERIAL (dessert.cfg, opt-in): ro.serialno / ro.boot.serialno, which are otherwise unknown here. auto = the laptop's DMI serial.
# Only letters and digits are kept. The serial itself is never logged (logs go into reports).
if [ "${DEVICE_SERIAL:-}" = "auto" ]; then
  DEVICE_SERIAL=$(cat /sys/class/dmi/id/product_serial 2>/dev/null)
  DEVICE_SERIAL=$(printf '%s' "$DEVICE_SERIAL" | tr -cd 'A-Za-z0-9')
  case "$DEVICE_SERIAL" in
    None|Defaultstring|DefaultString|SystemSerialNumber|TobefilledbyOEM|ToBeFilledByOEM|0|00000000) DEVICE_SERIAL="" ;;
  esac
  command -v log >/dev/null 2>&1 && { [ -n "$DEVICE_SERIAL" ] && log "hook: DEVICE_SERIAL=auto: DMI serial used (${#DEVICE_SERIAL} chars)" || log "hook: DEVICE_SERIAL=auto: no usable DMI serial"; }
else
  DEVICE_SERIAL=$(printf '%s' "${DEVICE_SERIAL:-}" | tr -cd 'A-Za-z0-9')
fi
DROP='^ro.boot.hypervisor.protected_vm.supported=|^ro.surface_flinger.has_wide_color_display=|^ro.surface_flinger.has_HDR_display='
[ "$GPU_SW" = 1 ] && DROP="$DROP|^ro.surface_flinger.supports_background_blur=|^persist.sys.sf.disable_blurs=|^ro.launcher.blur.appLaunch=|^ro.vendor.hwc.use_overlay_planes=|^vendor.hwc.drm.use_overlay_planes=|^vendor.hwc.drm.scale_with_gpu=|^vendor.hwc.drm.enable_color_pipeline=|^ro.hwui.use_vulkan=|^ro.surface_flinger.default_composition_pixel_format=|^debug.renderengine.backend=|^debug.renderengine.graphite=|^debug.renderengine.graphite_desktop_optin=|^debug.renderengine.vulkan=|^ro.hwui.render_ahead=|^ro.surface_flinger.max_frame_buffer_acquired_buffers=|^debug.sf.enable_gl_backpressure="   # blur on the CPU is far too slow
# drm_hwcomposer logs at VERBOSE on every frame on i915 ("Missing optional LOG_GAMMA_LUT property, falling back to
# GAMMA_LUT": 5,745 lines in two minutes on the Latitude 7320, the largest logcat source). WARN keeps its real warnings,
# which is what debugging the colour pipeline needs; DRMHWC_VERBOSE=1 in dessert.cfg keeps the vendor level.
[ "${DRMHWC_VERBOSE:-0}" != 1 ] && DROP="$DROP|^log.tag.drmhwc=|^persist.log.tag.drmhwc="
[ -n "$DENSITY" ] && DROP="$DROP|^ro.sf.lcd_density="
# --- night light (i915) ---
# Night Light on i915 when the GPU draws (with GPU_SW=1 the block below already sets the colour pipeline off). Our kernel makes
# the pipe ignore gamma and CTM (i915_ignore_gamma.sh) and gives planes a Bypass-only COLOR_PIPELINE (i915_color_pipeline.sh),
# so Android's colour transform only reaches the screen when SurfaceFlinger draws it into the frame on the GPU. Google's vendor
# build.prop asks for the xe colour pipeline (enable_color_pipeline=true: drm_hwcomposer then tries hardware colour management,
# "Failed to commit pset ret=-22", Night Light glitches) and forces colour mode 13 (BT.2020) on an sRGB panel; and it lets
# fullscreen video go on an NV12 overlay plane that the transform never touches (the video loses the tint). Fix from
# VigneshVijayK/gbos86-nightlight-fix v2.0 (MIT, tested on an Infinix XL422 with our kernel #64). NIGHTLIGHT_FIX=0 in dessert.cfg
# keeps Google's values; HWC_OVERLAYS=1 keeps overlay planes (less GPU work for video, but no Night Light over it).
# Sets NL_I915=1 when it applies. Tested by tools/test_night_light.sh.
dessert_night_light_drop() {
  NL_I915=0; NL_OVERLAYS=0
  [ "${GPU_SW:-0}" = 1 ] && return 0
  dessert_gpu_cards 2>/dev/null | grep -q ' i915$' || return 0
  [ "${NIGHTLIGHT_FIX:-1}" = 0 ] && { log "hook: night light: Google's colour pipeline values kept (NIGHTLIGHT_FIX=0)"; return 0; }
  NL_I915=1
  DROP="$DROP|^vendor.hwc.drm.enable_color_pipeline=|^vendor.hwc.drm.force_color_mode="
  if [ "${HWC_OVERLAYS:-0}" = 1 ]; then NL_OVERLAYS=1; else DROP="$DROP|^ro.vendor.hwc.use_overlay_planes="; fi
  log "hook: night light: i915 colour pipeline off, colour mode not forced, overlay planes $([ $NL_OVERLAYS = 1 ] && echo 'kept (HWC_OVERLAYS=1: no tint over video)' || echo 'off (video drawn by the GPU, tinted)')"
}
dessert_night_light_props() {
  [ "$NL_I915" = 1 ] || return 0
  echo "vendor.hwc.drm.enable_color_pipeline=false"
  [ "$NL_OVERLAYS" = 1 ] || echo "ro.vendor.hwc.use_overlay_planes=false"
}
# --- end night light ---
dessert_night_light_drop
[ "${GPU_ARL:-0}" = 1 ] && DROP="$DROP|^ro.vendor.hwc.use_overlay_planes=|^vendor.hwc.drm.use_overlay_planes=|^vendor.hwc.drm.enable_color_pipeline="
[ -n "$DEVICE_MODEL" ] && DROP="$DROP|^ro.product.model=|^ro.product.vendor.model=|^ro.product.marketname=|^ro.product.vendor.marketname="
[ -n "$DEVICE_SERIAL" ] && DROP="$DROP|^ro.serialno=|^ro.boot.serialno="
# Monitors (issue 105, a desktop with 2x DP + HDMI and no eDP): Google's drm_hwcomposer reads
# vendor.hwc.drm.internal_display_names (connectors it treats as the built-in, primary screen) and
# vendor.hwc.drm.enable_external_displays; the vendor build.prop sets neither. DISPLAY_PRIMARY=DP-1 (DRM connector names,
# comma-separated, as in hwdetect.txt without "card1-") and DISPLAY_EXTERNAL=1|0 pass them on. Unset: Google's defaults.
HWC_PRIMARY=; HWC_EXTERNAL=
case "${DISPLAY_PRIMARY:-}" in
  '') ;;
  *[!A-Za-z0-9,_-]*) log "hook: DISPLAY_PRIMARY='$DISPLAY_PRIMARY' ignored (connector names such as DP-1 or HDMI-A-1, comma-separated)" ;;
  *) HWC_PRIMARY=$DISPLAY_PRIMARY; DROP="$DROP|^vendor.hwc.drm.internal_display_names="
     log "hook: vendor.hwc.drm.internal_display_names=$HWC_PRIMARY (DISPLAY_PRIMARY)" ;;
esac
case "${DISPLAY_EXTERNAL:-}" in
  '') ;;
  1) HWC_EXTERNAL=true; DROP="$DROP|^vendor.hwc.drm.enable_external_displays=" ;;
  0) HWC_EXTERNAL=false; DROP="$DROP|^vendor.hwc.drm.enable_external_displays=" ;;
  *) log "hook: DISPLAY_EXTERNAL='$DISPLAY_EXTERNAL' ignored (1 or 0)" ;;
esac
[ -n "$HWC_EXTERNAL" ] && log "hook: vendor.hwc.drm.enable_external_displays=$HWC_EXTERNAL (DISPLAY_EXTERNAL)"
{ grep -v -E "$DROP" /new/vendor/build.prop
  [ -n "$HWC_PRIMARY" ] && echo "vendor.hwc.drm.internal_display_names=$HWC_PRIMARY"
  [ -n "$HWC_EXTERNAL" ] && echo "vendor.hwc.drm.enable_external_displays=$HWC_EXTERNAL"
  echo "ro.surface_flinger.has_wide_color_display=false"
  echo "ro.surface_flinger.has_HDR_display=false"
  dessert_night_light_props
  [ "${GPU_ARL:-0}" = 1 ] && printf '%s\n' ro.vendor.hwc.use_overlay_planes=true vendor.hwc.drm.use_overlay_planes=0 vendor.hwc.drm.enable_color_pipeline=false
  if [ "${DRMHWC_VERBOSE:-0}" != 1 ]; then
    echo "log.tag.drmhwc=WARN"
    echo "persist.log.tag.drmhwc=WARN"
  fi
  # touchpad-inhibitor polls once a second for the detachable keyboard's touchpad and logs 3 lines each time it is absent
  # (2,142 of boot-5's logcat lines, 2026-11-22, pushing real logs out of the rotated files). It must keep running: it is what
  # inhibits the touchpad when the keyboard is attached and folded. ERROR keeps its real failures.
  echo "log.tag.touchpad-inhibitor=ERROR"
  # Google's Wi-Fi HAL logs two DEBUG lines for every nl80211 event ("responseHandler called", "event len = N"): about 6,000
  # lines per boot on the Latitude 7320 (NVMe boot 16), the largest logcat source, pushing the early boot out of the rotated
  # files. INFO keeps its warnings and errors; LOGCAT_FULL=1 in dessert.cfg keeps the vendor level.
  [ "${LOGCAT_FULL:-0}" = 1 ] || echo "log.tag.android.hardware.wifi-service=INFO"
  # Read by optimize.sh (dessert_cpu_power): keep the CPU at "performance" after boot.
  if [ "${CPUPERF:-0}" = 1 ]; then echo "ro.dessert.cpu_performance=1"; fi
  # Read by optimize.sh (dessert_touchpad_defaults): TOUCHPAD_DEFAULTS=0 keeps Google's touchpad defaults.
  [ "${TOUCHPAD_DEFAULTS:-1}" = 0 ] && echo "ro.dessert.touchpad_defaults=0"
  # Read by optimize.sh (dessert_battery_apps): BATTERY_OPTIMIZE_GOOGLE=1 takes Chrome and the Google app off the battery allowlist.
  [ "${BATTERY_OPTIMIZE_GOOGLE:-0}" = 1 ] && echo "ro.dessert.battery_optimize_google=1"
  # Read by optimize.sh (dessert_oem_and_appcast): HIDE_APPCAST=0 keeps App Cast UI entries; DISABLE_PHONEHUB=1 disables com.google.ambient.streaming.
  [ "${HIDE_APPCAST:-1}" = 0 ] && echo "ro.dessert.hide_appcast=0"
  [ "${DISABLE_PHONEHUB:-0}" = 1 ] && echo "ro.dessert.disable_phonehub=1"
  case "${POWER_MODE:-auto}" in auto|off|quiet|cool|balanced|performance) echo "ro.dessert.power_mode=${POWER_MODE:-auto}" ;; *) echo "ro.dessert.power_mode=auto" ;; esac
  if [ "$GPU_SW" = 1 ]; then
    echo "ro.surface_flinger.supports_background_blur=0"
    # Read by optimize.sh: animations and window blur are only switched off while the CPU composites (hardware GPUs keep Google's defaults).
    # Not with RADV: GPU_SW=1 also covers amdgpu with a hardware Vulkan driver (gralloc, HWC props), and setting this there zeroed the
    # animation scales on every boot (issue 53, Ryzen AI 7 350 / Radeon 860M). Not with hasvk either (the Intel GPU draws).
    case "$GPU_VK" in radv|hasvk) ;; *) echo "ro.dessert.software_rendering=1";; esac
    echo "persist.sys.sf.disable_blurs=1"
    echo "ro.launcher.blur.appLaunch=0"
    # Hardware cursor & overlay planes:
    # Intel KMS (i915/xe) has a dedicated hardware cursor plane (plane[44], format AR24).
    # DO NOT disable overlay/cursor planes on Intel: disabling them forces drm_hwcomposer to
    # composite the cursor in software via SwiftShader on CPU, pinning all cores at 100% and
    # causing 3-4s mouse lag and ANRs. Non-Intel software rendering (e.g. AMD without overlay caps)
    # stays on the primary plane.
    is_intel_drm=0
    if dessert_gpu_cards 2>/dev/null | grep -qE " (i915|xe)$"; then
      is_intel_drm=1
    fi
    if [ "$is_intel_drm" = 1 ]; then
      echo "ro.vendor.hwc.use_overlay_planes=true"
      echo "vendor.hwc.drm.use_overlay_planes=0"
    else
      echo "ro.vendor.hwc.use_overlay_planes=false"
      echo "vendor.hwc.drm.use_overlay_planes=0"
      echo "vendor.hwc.drm.scale_with_gpu=1"
    fi
    # Google's vendor build.prop has vendor.hwc.drm.enable_color_pipeline=true: drm_hwcomposer then sets the DRM COLOR_PIPELINE client
    # cap and rejects every plane without a COLOR_PIPELINE property ("Plane[N] does not support COLOR_PIPELINE. Rejecting", then
    # "Primary plane for CRTC not found", "No pipelines available. Creating null-display for headless mode": SurfaceFlinger draws into
    # nothing, black screen). amdgpu's planes (kernel 6.18) have none. Seen on a Ryzen 3 3350U, logcat boot-6.
    echo "vendor.hwc.drm.enable_color_pipeline=false"
    # Apps (HWUI) otherwise draw with Vulkan directly and abort at start-up on a driver with one queue per family:
    # "Assertion failed: queueProps[i].queueFamilyProperties.queueCount < kRequestedQueueCount" (SIGABRT in RenderThread of setupwizard,
    # systemui, launcher, 300+ times; SwiftShader reports queueCount=1, RADV too). OpenGL ES through ANGLE (-> the same Vulkan driver) is
    # what SurfaceFlinger already uses successfully here. Seen on the Ryzen 3 3350U, second logs. A RADV with 2 graphics queues
    # (GPU_UI_IS=vulkan, dessert_gpu_ui) runs both on Skia-Vulkan instead, as Google's stack does on Intel.
    if [ "${GPU_UI_IS:-gl}" = vulkan ]; then echo "ro.hwui.use_vulkan=true"; else echo "ro.hwui.use_vulkan=false"; fi
    # Default composition pixel format: PixelFormat::RGBX_8888 (2). Intel Gen <= 8 (Broadwell, Haswell, Ivybridge)
    # primary display planes do NOT support DRM_FORMAT_ABGR8888 (AB24 / HAL_PIXEL_FORMAT_RGBA_8888), which causes
    # drmModeAddFB2 to fail with -EINVAL (-22), producing "drmhwc: could not create drm fb -22" and "SurfaceFlinger:
    # present failed for display: BAD_DISPLAY (2)" on every frame. RGBX_8888 maps to DRM_FORMAT_XBGR8888 (XB24),
    # which is natively supported on all Intel display generations, AMD, and CPU rendering.
    echo "ro.surface_flinger.default_composition_pixel_format=2"
    # RenderEngine Skia backend:
    # Google defaults to Graphite over Vulkan on desktop (debug.renderengine.graphite_desktop_optin=true).
    # Graphite compiles Vulkan pipelines asynchronously at runtime, which saturates SwiftShader on CPU.
    # Fall back to Ganesh (SkiaGL) via ANGLE: much lighter and 3-5x faster on 2-core / 4-thread CPUs.
    # With GPU_UI_IS=vulkan (a real AMD GPU, RADV with 2 queues): RenderEngine on Vulkan with Google's backend defaults, as on Intel.
    if [ "${GPU_UI_IS:-gl}" = vulkan ]; then
      echo "debug.renderengine.vulkan=true"
    else
      echo "debug.renderengine.backend=skiaglthreaded"
      echo "debug.renderengine.graphite=false"
      echo "debug.renderengine.graphite_desktop_optin=false"
      echo "debug.renderengine.vulkan=false"
    fi
    # Reduce frame queue latency: render immediately without 2-frame buffering
    echo "ro.hwui.render_ahead=0"
    echo "ro.surface_flinger.max_frame_buffer_acquired_buffers=2"
    echo "debug.sf.enable_gl_backpressure=0"
    echo "debug.sf.rounded_corner_opaque_optimization=true"
  fi
  if [ -n "$DENSITY" ]; then echo "ro.sf.lcd_density=$DENSITY"; fi
  if [ -n "$DEVICE_MODEL" ]; then
    echo "ro.product.model=$DEVICE_MODEL"
    echo "ro.product.vendor.model=$DEVICE_MODEL"
    echo "ro.product.marketname=$DEVICE_MODEL"
    echo "ro.product.vendor.marketname=$DEVICE_MODEL"
  fi
  if [ -n "$DEVICE_SERIAL" ]; then
    echo "ro.serialno=$DEVICE_SERIAL"
    echo "ro.boot.serialno=$DEVICE_SERIAL"
  fi
  case "${WIFI_COUNTRY:-}" in
    [A-Z][A-Z]) echo "ro.boot.wificountrycode=$WIFI_COUNTRY" ;;
  esac
} > /tmp/vendor.build.prop && mount --bind /tmp/vendor.build.prop /new/vendor/build.prop \
  && log "hook: vendor build.prop: protected_vm.supported hidden, sRGB-only display, lcd_density=${DENSITY:-stock}, software GPU props=${GPU_SW:-0}"
# Keyboard wake (tested by tools/test_keyboard_wake.sh): the kernel already resumes from s2idle on a key of the built-in i8042
# keyboard (i8042 enables its wakeup when s2idle is the default), but Android's InputReader gives keys of an internal keyboard
# no wake flag (only external keyboards wake), so the laptop went straight back to sleep (gbOS86 issue 148, HP Dragonfly).
# A key layout named after the device, AT_Translated_Set_2_keyboard.kl in /data/system/devices/keylayout (searched by name
# before Generic.kl), is Google's Generic.kl with WAKE on every key except media, volume, power, sleep and brightness keys.
# KEYBOARD_WAKE=auto (default): on for laptops and desktops, off for convertibles, detachables and tablets (DMI chassis_type
# 30-32: the keyboard may be folded behind the screen); 1 always; 0 never. The touchpad is left as Google set it (it does
# not wake, "to prevent aggressive wake").
dessert_keyboard_wake_kl() { # GENERIC_KL OUT_KL
  awk '
    $1 == "key" && $2 != "usage" && NF >= 3 {
      if ($3 ~ /^(VOLUME_|MEDIA_|MUTE$|POWER$|SLEEP$|SOFT_SLEEP$|WAKEUP$|BRIGHTNESS_|CAMERA$|CALL$|ENDCALL$|HEADSETHOOK$)/) { print; next }
      w = 0; for (i = 4; i <= NF; i++) if ($i == "WAKE") w = 1
      if (w) print; else print $0 " WAKE"
      next
    }
    { print }' "$1" > "$2" && grep -q ' WAKE$' "$2"
}
dessert_keyboard_wake_wanted() { # [SYSFS_ROOT]: 0 when KEYBOARD_WAKE (auto) says no
  case "${KEYBOARD_WAKE:-auto}" in
    1) return 0 ;;
    0) return 1 ;;
  esac
  case "$(cat "${1:-/sys}/class/dmi/id/chassis_type" 2>/dev/null)" in
    30|31|32) return 1 ;;
  esac
  return 0
}

# powertool's SoC slider (tested by tools/test_power.sh): its rc runs powertool at every slider move, and powertool writes
# platform-profile-0, which without Intel's slider is the laptop's own firmware profile (see dessert_soc_slider in optimize.sh).
dessert_powertool_rc() { # SRC_RC OUT_RC: the rc with that one action sent through optimize.sh
  sed 's#^\( *exec_background\) .*/vendor/bin/powertool set-soc-slider \(\${vendor\.powerhal\.socslider}\) *$#\1 u:r:shell:s0 root root -- /system/bin/sh /postinstall/dessert/optimize.sh slider \2#' "$1" > "$2" 2>/dev/null
  grep -q 'optimize\.sh slider' "$2" && ! grep -q 'powertool set-soc-slider' "$2"
}
_ptrc=/new/vendor/etc/init/powertool.rc
if [ -f "$_ptrc" ]; then
  if dessert_powertool_rc "$_ptrc" /tmp/powertool.rc && mount --bind /tmp/powertool.rc "$_ptrc"; then
    log "hook: powertool: SoC slider moves go through optimize.sh (only Intel's slider is driven)"
  else
    log "hook: powertool: rc kept (its SoC slider action was not found, or the bind failed)"
  fi
fi

# Keyboard backlight (tested by tools/test_kbd_backlight.sh): Google's IDC for the built-in keyboard points Android's keyboard
# backlight at the Chromebook EC's LED (/sys/devices/platform/GOOG0002:00/leds/chromeos::kbd_backlight). Elsewhere that path does
# not exist, so Android could never set the backlight and logged "EventHub: Can not write to file" on every key press (Latitude
# 7320, NVMe boot 14: 650 times in two minutes). dessert_kbd_backlight_idc writes a copy that points at this laptop's own
# *::kbd_backlight LED (dell::kbd_backlight here), with brightness steps that land on each of its levels: Android's levels are
# 0-255 and EventHub scales them by the LED's max_brightness (Dell: 2 levels), so Google's 0..54 would all round to off.
dessert_kbd_backlight_idc() { # SRC_IDC OUT_IDC [SYSFS_ROOT]: prints "LED_DIR MAX" when it wrote OUT_IDC
  _ks=${3:-}
  _kn=$(sed -n 's/^device\.additionalSysfsLedsNode *= *//p' "$1" 2>/dev/null | head -n 1)
  [ -n "$_kn" ] || return 1
  [ -d "$_ks$_kn" ] && return 1                       # Google's LED exists (a real Googlebook): keep its file
  for _kl in "$_ks"/sys/class/leds/*::kbd_backlight; do
    [ -e "$_kl" ] || continue
    _kd=$(readlink -f "$_kl") || continue
    _kd=${_kd#"$_ks"}
    _km=$(cat "$_kl/max_brightness" 2>/dev/null)
    case $_km in ''|*[!0-9]*|0) continue;; esac
    _kv=0; _ki=1
    while [ "$_ki" -le "$_km" ] && [ "$_ki" -le 20 ]; do
      _kv="$_kv,$(( (255 * _ki + _km - 1) / _km ))"; _ki=$((_ki + 1))
    done
    sed -e "s#^device\.additionalSysfsLedsNode *=.*#device.additionalSysfsLedsNode = $_kd#" \
        -e "s#^keyboard\.backlight\.brightnessLevels *=.*#keyboard.backlight.brightnessLevels = $_kv#" "$1" > "$2" || return 1
    echo "$_kd $_km"
    return 0
  done
  return 1
}
# The LED's brightness file is root 0644, but EventHub writes it from system_server (uid system): every write failed with
# "EventHub: Can not write to file, error: Permission denied" (7320, NVMe boot 16: 305 times; SELinux was permissive, so it is
# the file mode). Hand it to system:system 0664, as Google's init does for the Chromebook EC's LED. sysfs keeps the owner
# across switch_root, and ueventd has no rule for this LED that would reset it.
dessert_kbd_backlight_owner() { # LED_DIR [SYSFS_ROOT]
  _kf=${2:-}$1/brightness
  [ -f "$_kf" ] || return 1
  chown 1000:1000 "$_kf" && chmod 0664 "$_kf"
}
# Dell and ThinkPad firmware switches the light itself (Fn+F10, Fn+Space) and dims it when idle. Android is not told: it writes its own
# level again at every key press or touch, so the light went off at once (Latitude 7400, 2026-12-18), and each write is a firmware
# call. There the laptop keeps its light, as under Windows. The 7320 Detachable stays with Android, where it was tested.
# Every other laptop: Android only with a light sensor that the selected sensor HAL gives it. Without one it writes 0 at each key press
# (gbOS86 PR 175, issues 152, 156, 166: Vivobook X1502ZA, XPS 13 9365). A Chromebook's light (chromeos::) has no keys of its own in the
# firmware, so it always stays with Android.
dessert_kbd_light_owner() { # [SYSFS_ROOT]: laptop or android. KBD_LIGHT in dessert.cfg: auto (default) | laptop | android
  case ${KBD_LIGHT:-auto} in laptop|android) echo "$KBD_LIGHT"; return 0;; esac
  [ "$(cat "${1:-}/sys/class/dmi/id/product_name" 2>/dev/null)" = "Latitude 7320 Detachable" ] && { echo android; return 0; }
  [ -e "${1:-}/sys/class/leds/chromeos::kbd_backlight" ] && { echo android; return 0; }
  for _kl in "${1:-}/sys/class/leds/dell::kbd_backlight" "${1:-}/sys/class/leds/tpacpi::kbd_backlight"; do
    [ -e "$_kl" ] && { echo laptop; return 0; }
  done
  if [ "${DESSERT_SENSOR_HAL_SELECTED:-0}" = 1 ]; then
    for _kl in "${1:-}"/sys/bus/iio/devices/*/name; do [ "$(cat "$_kl" 2>/dev/null)" = als ] && { echo android; return 0; }; done
  fi
  for _kl in "${1:-}"/sys/class/leds/*::kbd_backlight; do
    [ -e "$_kl" ] && { echo laptop; return 0; }
  done
  echo android
}
dessert_kbd_light_off_idc() { # SRC_IDC OUT_IDC: the keyboard without a backlight for Android
  sed -e '/^device\.additionalSysfsLedsNode *=/d' -e '/^keyboard\.backlight\.brightnessLevels *=/d' "$1" > "$2"
}
_kbi=/new/vendor/usr/idc/AT_Translated_Set_2_keyboard.idc
if [ -f "$_kbi" ] && [ "$(dessert_kbd_light_owner)" = laptop ]; then
  dessert_kbd_light_off_idc "$_kbi" /tmp/AT_Translated_Set_2_keyboard.idc && mount --bind /tmp/AT_Translated_Set_2_keyboard.idc "$_kbi" \
    && log "hook: keyboard backlight: the laptop's own (KBD_LIGHT=${KBD_LIGHT:-auto}); Android does not touch it" \
    || log "hook: keyboard backlight: bind of the keyboard IDC FAILED"
elif [ -f "$_kbi" ]; then
  if _kbl=$(dessert_kbd_backlight_idc "$_kbi" /tmp/AT_Translated_Set_2_keyboard.idc); then
    mount --bind /tmp/AT_Translated_Set_2_keyboard.idc "$_kbi" \
      && log "hook: keyboard backlight: Android now drives ${_kbl% *} (max_brightness ${_kbl##* }) instead of the Chromebook EC's LED" \
      || log "hook: keyboard backlight: bind of the keyboard IDC FAILED"
    dessert_kbd_backlight_owner "${_kbl% *}" \
      && log "hook: keyboard backlight: ${_kbl% *}/brightness is now system:system 0664" \
      || log "hook: keyboard backlight: could not hand ${_kbl% *}/brightness to system (Android cannot set it)"
  else
    log "hook: keyboard backlight: Google's IDC kept (its LED exists, or no *::kbd_backlight LED: $(ls /sys/class/leds 2>/dev/null | tr '\n' ' '))"
  fi
fi
# --- native bridge (ARM apps) ---
# Google's image runs ARM-only apps through a native bridge and has two: Intel's Houdini (libhoudini.so, the image's
# default) and Google's Berberis (libndk_translation.so, activated by berberis_arm_or_arm64.rc). On AMD CPUs Houdini fails
# to initialize (0x00010002), breaking every arm64-only app such as SettingsIntelligence (Settings search), so auto picks
# Berberis there. NATIVE_BRIDGE in dessert.cfg: auto (default), houdini, ndk or berberis (try the other one when an ARM app fails;
# Houdini's freezes in some arm64 games on Intel are fixed by libnb below; Berberis remains the other choice).
dessert_native_bridge_pick() {
  case "${NATIVE_BRIDGE:-auto}" in
    houdini|libhoudini.so) echo houdini;;
    ndk|berberis|libndk_translation.so) echo ndk;;   # berberis: the name main's first version of this option used
    *) if grep -q 'AuthenticAMD' "${CPUINFO:-/proc/cpuinfo}" 2>/dev/null; then echo ndk; else echo houdini; fi;;
  esac
}
# libnb (tools/libnb, SGNight/libnb, Apache-2.0): a shim that ART loads as the bridge. It loads Google's unmodified
# libhoudini.so, fixes 7 bytes of it in memory (each checked first, so another Houdini build is left alone) and forwards
# every call: 3 bytes end Houdini's workspace deadlock (ARM64 games freeze with "App isn't responding" or never draw a frame),
# 4 skip its GenuineIntel checks (inert on Intel; on AMD they let Houdini start at all). LIBNB=0 in dessert.cfg = plain Houdini.
# ART loads the bridge by name from the system linker namespace, so libnb.so goes into /system_ext/lib64 (an overlay; one on
# /system/lib64 would hide the libraries bound there by early_patch.sh). Its tmpfs is under /dev, which stage0 carries into
# the new root (a source in initramfs /tmp is deleted by switch_root). $1 = /new.
dessert_libnb_stage() {
  [ "${LIBNB:-1}" = 0 ] && { log "hook: native bridge: libnb off (LIBNB=0 in dessert.cfg), Houdini runs unpatched"; return 1; }
  [ -s "${G:-/dessert}/libnb.so" ] || { log "hook: native bridge: libnb.so missing in dessert/, Houdini runs unpatched"; return 1; }
  [ -d "$1/system_ext/lib64" ] || { log "hook: native bridge: no /system_ext/lib64 for libnb.so, Houdini runs unpatched"; return 1; }
  _ln_tmp=${LIBNB_TMP:-/dev/.dessert-libnb}
  if ! { mkdir -p "$_ln_tmp" && mount -t tmpfs -o size=4m,mode=0755 tmpfs "$_ln_tmp"; }; then
    log "hook: native bridge: cannot make $_ln_tmp, Houdini runs unpatched"; return 1
  fi
  if ! { cp "$G/libnb.so" "$_ln_tmp/libnb.so" && chmod 0644 "$_ln_tmp/libnb.so" &&
         mount -t overlay overlay -o "lowerdir=$_ln_tmp:$1/system_ext/lib64" "$1/system_ext/lib64"; }; then
    umount "$_ln_tmp" 2>/dev/null; log "hook: native bridge: libnb overlay on /system_ext/lib64 failed, Houdini runs unpatched"; return 1
  fi
  # Arm64 executables (binfmt_misc -> /system/bin/houdini64): Google's init.houdini.rc registers them on the property value
  # libhoudini.so, which no longer matches. /system/etc/init is the tmpfs copy made above, so its trigger is renamed in place.
  # houdini64 links libhoudini.so itself, so that path keeps running Houdini unpatched (games use the app path above).
  _ln_rc=$1/system/etc/init/init.houdini.rc
  if [ -f "$_ln_rc" ] && grep -q '^on property:ro\.dalvik\.vm\.native\.bridge=libhoudini\.so$' "$_ln_rc"; then
    sed 's/^on property:ro\.dalvik\.vm\.native\.bridge=libhoudini\.so$/on property:ro.dalvik.vm.native.bridge=libnb.so/' "$_ln_rc" > "$_ln_tmp/rc" \
      && cat "$_ln_tmp/rc" 2>/dev/null > "$_ln_rc" || log "hook: native bridge: init.houdini.rc not writable, ARM64 executables (not apps) will not run"
    rm -f "$_ln_tmp/rc"
  fi
  log "hook: native bridge: libnb.so $(sha256sum "$G/libnb.so" | cut -c1-12) staged in /system_ext/lib64 (logcat tag libnb shows the 7 patch checks)"
  return 0
}
# Optional: another Berberis. dessert/berberis17.tar.gz (the user's own copy of the files from Google's Android 17 emulator image; they are
# Google's, so never in this repo or an update; layout in docs/arm-translation.md) replaces the image's one while Berberis is the bridge.
# From gbOS86 PR #172 (fixed ARM64 game crashes on an ASUS ExpertBook P1403CVA; not tried by us). All or nothing: an incomplete bundle or a
# failed mount leaves the image's Berberis. $1 = /new. The tmpfs is under /dev for the same reason as libnb's.
#
# $1 = cpuinfo template, $2 = /sys/.../cpu/present ("0-3,6"). Prints the first CPU's block once per CPU of this machine.
dessert_berberis_cpuinfo() {
  awk -v list="$(cat "$2" 2>/dev/null)" '
    /^processor[ \t]*:/ { if (seen++) exit; next }
    seen && NF { body = body $0 "\n" }
    END {
      if (body == "" || list !~ /^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$/) exit 1
      n = split(list, r, ",")
      for (i = 1; i <= n; i++) { m = split(r[i], e, "-"); for (c = e[1] + 0; c <= e[m] + 0; c++) printf "processor\t: %d\n%s\n", c, body }
    }' "$1"
}
dessert_berberis_stage() {
  _bb_tar=${G:-/dessert}/berberis17.tar.gz
  [ -s "$_bb_tar" ] || return 1
  _bb_tmp=${BERBERIS_TMP:-/dev/.dessert-berberis}; _bb_done=
  _bb_no() {
    for _bb_m in $_bb_done; do umount "$_bb_m" 2>/dev/null; done
    log "hook: native bridge: berberis17.tar.gz NOT used ($1), the image's own Berberis stays"; return 1
  }
  if ! { mkdir -p "$_bb_tmp" && mount -t tmpfs -o size=768m,mode=0755 tmpfs "$_bb_tmp"; }; then _bb_no "cannot make $_bb_tmp"; return 1; fi
  _bb_done=$_bb_tmp
  tar -xzf "$_bb_tar" -C "$_bb_tmp" 2>/dev/null || { _bb_no "cannot unpack it"; return 1; }
  _bb_run=ndk_translation_program_runner_binfmt_misc_arm64
  for _bb_f in lib64/libndk_translation.so lib64/libberberis_exec_region.so lib64_arm64/libc.so bin_arm64/app_process64 bin_arm64/linker64 bin/$_bb_run etc/cpuinfo.arm64.txt; do
    [ -f "$_bb_tmp/$_bb_f" ] && [ ! -L "$_bb_tmp/$_bb_f" ] && [ -s "$_bb_tmp/$_bb_f" ] || { _bb_no "$_bb_f is missing in it"; return 1; }
  done
  for _bb_f in lib64/libndk_translation.so lib64/libberberis_exec_region.so lib64/berberis/arm64 bin/$_bb_run etc/berberis/cpuinfo.arm64.txt build.prop; do
    [ -e "$1/system/$_bb_f" ] || { _bb_no "this Google build has no /system/$_bb_f"; return 1; }
  done
  # /system/bin gets a read-only overlay: the program runner, berberis/arm64/ and arm64/ (which the image does not have)
  _bb_bin=$_bb_tmp/system_bin
  if ! { mkdir -p "$_bb_bin/berberis/arm64" "$_bb_bin/arm64" &&
         cp "$_bb_tmp/bin_arm64/app_process64" "$_bb_tmp/bin_arm64/linker64" "$_bb_bin/berberis/arm64/" &&
         cp "$_bb_tmp/bin_arm64/app_process64" "$_bb_tmp/bin_arm64/linker64" "$_bb_bin/arm64/" && cp "$_bb_tmp/bin/$_bb_run" "$_bb_bin/" &&
         chmod -R a+rX,go-w "$_bb_tmp/lib64" "$_bb_tmp/lib64_arm64" "$_bb_bin" && chmod 0755 "$_bb_bin/$_bb_run" "$_bb_bin"/arm64/* "$_bb_bin"/berberis/arm64/* &&
         dessert_berberis_cpuinfo "$_bb_tmp/etc/cpuinfo.arm64.txt" "${SYSFS:-/sys}/devices/system/cpu/present" > "$_bb_tmp/cpuinfo" &&
         { cat "$1/system/build.prop" && printf '\nro.berberis.flags=accurate-sigsegv\nberberis.mode=heavy-optimize\n'; } > "$_bb_tmp/build.prop" &&
         chmod 0644 "$_bb_tmp/cpuinfo" "$_bb_tmp/build.prop"; }; then _bb_no "cannot prepare its files"; return 1; fi
  for _bb_f in lib64/libndk_translation.so:lib64/libndk_translation.so lib64/libberberis_exec_region.so:lib64/libberberis_exec_region.so \
               lib64_arm64:lib64/berberis/arm64 cpuinfo:etc/berberis/cpuinfo.arm64.txt build.prop:build.prop; do
    mount --bind "$_bb_tmp/${_bb_f%%:*}" "$1/system/${_bb_f#*:}" || { _bb_no "cannot mount ${_bb_f#*:}"; return 1; }
    _bb_done="$1/system/${_bb_f#*:} $_bb_done"
  done
  mount -t overlay overlay -o "lowerdir=$_bb_bin:$1/system/bin" "$1/system/bin" || { _bb_no "overlay on /system/bin failed"; return 1; }
  log "hook: native bridge: Berberis from dessert/berberis17.tar.gz $(sha256sum "$_bb_tar" | cut -c1-12) in place ($(grep -c '^processor' "$_bb_tmp/cpuinfo") CPUs)"
  return 0
}
# $1 = root of the mounted Android partitions (/new). Rewrites ro.dalvik.vm.native.bridge in the prop files that name another
# bridge (bind-mounted copies; the erofs images are untouched).
dessert_native_bridge_apply() {
  _nb_want=$(dessert_native_bridge_pick)
  case "$_nb_want" in ndk) _nb_lib=libndk_translation.so;; *) _nb_lib=libhoudini.so;; esac
  if [ ! -f "$1/system/lib64/$_nb_lib" ] && [ ! -f "$1/vendor/lib64/$_nb_lib" ]; then
    log "hook: native bridge: $_nb_lib not in this image, left as it is (NATIVE_BRIDGE=${NATIVE_BRIDGE:-auto})"
    return 1
  fi
  [ "$_nb_lib" = libhoudini.so ] && dessert_libnb_stage "$1" && _nb_lib=libnb.so
  [ "$_nb_lib" = libndk_translation.so ] && dessert_berberis_stage "$1"
  _nb_i=0
  for _nb_f in "$1/system/build.prop" "$1/system/etc/prop.default" "$1/system_ext/etc/build.prop" "$1/product/etc/build.prop" "$1/vendor/default.prop" "$1/vendor/build.prop" "$1/odm/etc/build.prop"; do
    [ -f "$_nb_f" ] && grep -Eq '^ro\.dalvik\.vm\.native\.bridge=(libhoudini|libndk_translation|libnb)\.so$' "$_nb_f" 2>/dev/null || continue
    grep -q "^ro\.dalvik\.vm\.native\.bridge=$_nb_lib\$" "$_nb_f" && continue
    _nb_i=$((_nb_i + 1))
    sed -E "s/^ro\.dalvik\.vm\.native\.bridge=(libhoudini|libndk_translation|libnb)\.so$/ro.dalvik.vm.native.bridge=$_nb_lib/" "$_nb_f" > "${TMPDIR:-/tmp}/nb_prop_${_nb_i}.prop" \
      && mount --bind "${TMPDIR:-/tmp}/nb_prop_${_nb_i}.prop" "$_nb_f" \
      && log "hook: native bridge: switched to $_nb_lib in ${_nb_f#$1} (NATIVE_BRIDGE=${NATIVE_BRIDGE:-auto})"
  done
  [ "$_nb_i" = 0 ] && log "hook: native bridge: $_nb_lib (already named in the prop files; NATIVE_BRIDGE=${NATIVE_BRIDGE:-auto})"
  return 0
}
# --- end native bridge ---
dessert_native_bridge_apply /new
# --- grow data (tested by tools/test_grow_data.sh) ---
# A persistent (looper) stick written with Rufus/Etcher/dd keeps the image's DESSERT_DATA size, so most of a bigger stick is unused.
# Before stage0 mounts /data (hook.sh runs first), grow DESSERT_DATA to the end of the disk and resize its ext4 (offline).
# Only on a USB disk (never the internal NVMe/eMMC/SATA), only when DESSERT_DATA is the last partition and at least 1 GiB is free
# after it. /data here is plain ext4 (stage0 mounts it, no metadata encryption), so this also works after the first start.
# Idea from Project Churro (tools/grow-data.sh, run by hand there); our own code. DATA_GROW=0 in dessert.cfg turns it off.
# Tools: sfdisk, partx, e2fsck, resize2fs from dessert/installer (tools/fetch_installer_tools.sh). DESSERT_SYSFS_ROOT=, X= are for tests.
dessert_grow_data() {
  [ "${DATA_GROW:-auto}" = 0 ] && return 0
  _gs=${DESSERT_SYSFS_ROOT:-/sys}
  _gx=${X:-$G/installer/lib/ld-musl-x86_64.so.1 --library-path $G/installer/lib $G/installer/bin}
  _gd=$(basename "$(readlink -f "$_gs/class/block/$(basename "$DEV")/.." 2>/dev/null)" 2>/dev/null)
  [ -n "$_gd" ] && [ -e "$_gs/class/block/$_gd/size" ] || return 0
  case "$(readlink -f "$_gs/class/block/$_gd" 2>/dev/null)" in */usb*) ;; *) return 0;; esac
  _gp=; _gend=0
  for _q in "$_gs"/class/block/"$_gd"/*/partition; do
    [ -e "$_q" ] || continue; _q=${_q%/partition}
    _e=$(( $(cat "$_q/start") + $(cat "$_q/size") ))
    [ "$_e" -gt "$_gend" ] && _gend=$_e
    grep -qx "PARTNAME=DESSERT_DATA" "$_q/uevent" 2>/dev/null && { _gp=${_q##*/}; _gpe=$_e; _gn=$(cat "$_q/partition"); }
  done
  [ -n "$_gp" ] || return 0
  [ "$_gpe" = "$_gend" ] || { log "grow data: DESSERT_DATA ($_gp) is not the last partition on $_gd, left as it is"; return 0; }
  # free 512-byte sectors after it, less the 33 of the backup GPT
  _gfree=$(( $(cat "$_gs/class/block/$_gd/size") - _gend - 33 ))
  [ "$_gfree" -ge 2097152 ] || return 0
  for _t in sfdisk partx e2fsck resize2fs; do
    [ -n "${X:-}" ] || [ -x "$G/installer/bin/$_t" ] || { log "grow data: $_gd has $((_gfree / 2048)) MiB free after DESSERT_DATA but dessert/installer/bin/$_t is missing"; return 1; }
  done
  log "grow data: $_gp on USB disk $_gd: $((_gfree / 2048)) MiB free after it, growing"
  # the image's backup GPT sits where the image ended: move it to the disk's end first, then grow partition N to the end
  $_gx/sfdisk --relocate gpt-bak-std "/dev/$_gd" >> $L/grow-data.txt 2>&1
  echo ", +" | $_gx/sfdisk --no-reread --no-tell-kernel -N "$_gn" "/dev/$_gd" >> $L/grow-data.txt 2>&1 \
    || { log "grow data: sfdisk FAILED (grow-data.txt), $_gp left as it was"; return 1; }
  $_gx/partx -u -n "$_gn" "/dev/$_gd" >> $L/grow-data.txt 2>&1 || log "grow data: partx -u FAILED (the kernel sees the old size until a restart)"
  $_gx/e2fsck -f -p "/dev/$_gp" >> $L/grow-data.txt 2>&1
  _grc=$?
  [ "$_grc" -le 1 ] || { log "grow data: e2fsck rc=$_grc, ext4 not resized (grow-data.txt)"; return 1; }
  if $_gx/resize2fs "/dev/$_gp" >> $L/grow-data.txt 2>&1; then
    log "grow data: $_gp now $(( $(cat "$_gs/class/block/$_gp/size" 2>/dev/null || echo 0) / 2048 )) MiB, ext4 resized"
  else
    log "grow data: resize2fs FAILED (grow-data.txt): the partition is bigger, the ext4 is not; the next start tries again"
    return 1
  fi
}
# --- end grow data ---
[ "${FROM:-}" = nvme ] && dessert_grow_data
# On non-Intel GPUs (GPU_SW=1, e.g. amdgpu), Intel VA-API (iHD_drv_video.so) cannot open the
# DRM render node and libdesktop_camera_common panics with Option::unwrap() on None in
# HardwareJpegDecoderVaapi. Disable hardware JPEG decoding so the USB camera HAL falls back
# to software MJPEG decoding (mjpg_to_nv12).
if [ "$GPU_SW" = 1 ] && [ -f /new/vendor/etc/camera/internal_usb_camera_info.txtpb ]; then
  sed 's/^use_hardware_jpeg_decoder: true$/use_hardware_jpeg_decoder: false/' /new/vendor/etc/camera/internal_usb_camera_info.txtpb > /tmp/internal_usb_camera_info.txtpb \
    && mount --bind /tmp/internal_usb_camera_info.txtpb /new/vendor/etc/camera/internal_usb_camera_info.txtpb \
    && log "hook: USB camera: disabled VA-API hardware JPEG decoder (non-Intel GPU)"
fi
# --- built-in webcam as front camera (tested by tools/test_webcam_front.sh) ---
# Google's USB camera HAL takes facing and lens data from internal_usb_camera_info.txtpb by USB id. It lists the 10 webcams of Google's own
# laptops; every other webcam becomes LENS_FACING_EXTERNAL (read from the HAL's code, build 17068098), and apps that ask for a front camera
# find none. So add an entry for this laptop's built-in webcam (idea: kesali/googlebook-os-builder, MSI Modern 15 B7M; our own code).
# The HAL allows one camera per facing (a second one is refused, whichever comes first stays) and uses only MJPG and YUYV, so nothing is
# added when a listed webcam or one of our camera bridges is the front camera already, or when it is not clear which camera that is.
# WEBCAM_FRONT=0 in dessert.cfg skips it. SYSFS= is for the test.
#
# $1 = a USB device's sysfs folder. Prints "WIDTH HEIGHT FUNCTIONS": the largest MJPG/YUYV frame, and how many of its cameras (a Windows
# Hello module has colour and infrared under one USB id) offer MJPG or YUYV.
dessert_uvc_frames() {
  od -An -v -tu1 "$1/descriptors" 2>/dev/null | awk '
    { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
    END {
      for (o = 0; o + 2 < n && b[o] >= 3; o += b[o]) {
        if (o + b[o] > n) break
        if (b[o+1] == 4) { video = (b[o+5] == 14); stream = (video && b[o+6] == 2); if (video && b[o+6] == 1 && b[o+3] == 0) f++; ok = 0; continue }
        if (b[o+1] != 36 || !stream) continue
        if (b[o+2] == 6) ok = 1                                                                             # VS_FORMAT_MJPEG
        else if (b[o+2] == 4) ok = (b[o+5] == 89 && b[o+6] == 85 && b[o+7] == 89 && b[o+8] == 50)            # VS_FORMAT_UNCOMPRESSED: YUY2
        else if (b[o+2] == 16) ok = 0                                                                       # frame based (H.264)
        else if ((b[o+2] == 5 || b[o+2] == 7) && ok) {
          fw = b[o+5] + 256 * b[o+6]; fh = b[o+7] + 256 * b[o+8]; use[f] = 1
          if (fw * fh > w * h) { w = fw; h = fh }
        }
      }
      for (i in use) c++
      print w + 0, h + 0, c + 0
    }'
}
# $1 = Google's table. Prints "VID:PID WIDTH HEIGHT NAME" of the webcam to add, or "- REASON".
dessert_webcam_pick() {
  _wp_sys=${SYSFS:-/sys}; _wp_fixed=; _wp_maybe=; _wp_skip=
  case "$(cat "$_wp_sys/class/dmi/id/product_name" 2>/dev/null)" in
    "Latitude 7320 Detachable"|*Surface*) echo "- this model's front camera comes from a camera bridge"; return;;
  esac
  for _wp_d in "$_wp_sys"/bus/pci/devices/*; do
    [ "$(cat "$_wp_d/vendor" 2>/dev/null):$(cat "$_wp_d/device" 2>/dev/null)" = 0x8086:0x9d32 ] && { echo "- this laptop's cameras come from the IPU3 camera bridge"; return; }
  done
  # no "fixed"/"removable" from the firmware (removable = unknown): only on a portable or all-in-one, and only on the laptop's own ports
  case "$(cat "$_wp_sys/class/dmi/id/chassis_type" 2>/dev/null)" in 8|9|10|11|13|14|30|31|32) _wp_portable=1;; *) _wp_portable=0;; esac
  for _wp_d in "$_wp_sys"/bus/usb/devices/*; do
    cat "$_wp_d"/*:*/bInterfaceClass 2>/dev/null | grep -qi '^0e' || continue
    _wp_id=$(cat "$_wp_d/idVendor" 2>/dev/null):$(cat "$_wp_d/idProduct" 2>/dev/null)
    case "$_wp_id" in [0-9a-f][0-9a-f][0-9a-f][0-9a-f]:[0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;; *) continue;; esac
    grep -q "^ *key: *\"$_wp_id\"" "$1" && { echo "- $_wp_id is in Google's table"; return; }
    _wp_name=$(cat "$_wp_d/product" 2>/dev/null | tr -cd 'A-Za-z0-9 ._-' | cut -c1-40)
    case "$(cat "$_wp_d/removable" 2>/dev/null)" in
      fixed) _wp_tier=fixed;;
      removable) _wp_skip="$_wp_skip $_wp_id plugged in;"; continue;;
      *) case "$_wp_portable${_wp_d##*/}" in 0*|*.*) _wp_skip="$_wp_skip $_wp_id not known to be built in;"; continue;; esac; _wp_tier=maybe;;
    esac
    set -- "$1" $(dessert_uvc_frames "$_wp_d")
    # under 640x480: an infrared camera, or nothing the HAL can use
    if [ "$2" -lt 640 ] || [ "$3" -lt 480 ]; then _wp_skip="$_wp_skip $_wp_id no usable picture ($2x$3);"; continue; fi
    if [ "$4" -gt 1 ]; then _wp_skip="$_wp_skip $_wp_id has $4 cameras under one USB id;"; continue; fi
    case "$_wp_name" in *[Rr]ear*|*REAR*|*[Ww]orld*) _wp_skip="$_wp_skip $_wp_id is a rear camera;"; continue;; esac
    if [ $_wp_tier = fixed ]; then _wp_fixed="$_wp_fixed$_wp_id $2 $3 $_wp_name
"; else _wp_maybe="$_wp_maybe$_wp_id $2 $3 $_wp_name
"; fi
  done
  [ -n "$_wp_fixed" ] || _wp_fixed=$_wp_maybe
  # infrared (Windows Hello) cameras with their own USB id are small: when any camera is 1280 wide or more, only those count
  printf '%s' "$_wp_fixed" | awk -v skip="$_wp_skip" '
    { line[NR] = $0; wide[NR] = ($2 >= 1280); w += wide[NR]; if (tolower($0) ~ /front/) { fr = $0; nf++ } }
    END {
      for (i = 1; i <= NR; i++) if (!w || wide[i]) { last = line[i]; c++; split(line[i], a, " "); ids = ids " " a[1] }
      if (c == 1) print last
      else if (c > 1 && nf == 1) print fr
      else if (c > 1) print "- cannot tell which is the front camera:" ids
      else print "- " (skip == "" ? "no built-in USB webcam" : "left as it is:" skip)
    }'
}
# $1 = VID:PID, $2 $3 = largest frame, $4 = name. One table entry; the lens data is a typical laptop webcam (about 73 degrees wide).
dessert_webcam_entry() {
  awk -v id="$1" -v w="$2" -v h="$3" -v name="$4" 'BEGIN {
    printf "camera_modules {\n  key: \"%s\" # Dessert: built-in webcam of this laptop (%s)\n  value {\n", id, name
    printf "    lens_info {\n      available_focal_lengths: 1.83\n      minimum_focus_distance: 0.30\n      optimal_focus_distance: 0.5\n      available_apertures: 2.0\n    }\n"
    printf "    sensor_info {\n      physical_size {\n        width: 2.7\n        height: %.4f\n      }\n", 2.7 * h / w
    printf "      pixel_array_size {\n        width: %d\n        height: %d\n      }\n", w, h
    printf "      active_array {\n        left: 0\n        top: 0\n        right: %d\n        bottom: %d\n      }\n    }\n", w, h
    printf "    facing: FACING_FRONT\n  }\n}\n" }'
}
dessert_webcam_front() {
  _wf_t=${NEWROOT:-/new}/vendor/etc/camera/internal_usb_camera_info.txtpb
  [ "${WEBCAM_FRONT:-1}" = 0 ] && { log "hook: webcam: left to Google's table (WEBCAM_FRONT=0)"; return 0; }
  [ -f "$_wf_t" ] || return 0
  _wf_p=$(dessert_webcam_pick "$_wf_t")
  case "$_wf_p" in "- "*|"") log "hook: webcam: nothing added to Google's table: ${_wf_p#- }"; return 0;; esac
  _wf_c=${TMPDIR:-/tmp}/webcam_front.txtpb
  set -- $_wf_p; _wf_id=$1; _wf_w=$2; _wf_h=$3; shift 3
  if { cat "$_wf_t" && echo && dessert_webcam_entry "$_wf_id" "$_wf_w" "$_wf_h" "$*"; } > "$_wf_c" && chmod 0644 "$_wf_c" && mount --bind "$_wf_c" "$_wf_t"; then
    log "hook: webcam: $_wf_id ($*, ${_wf_w}x$_wf_h) is the front camera now (it was not in Google's table)"
  else
    log "hook: webcam: $_wf_id ($*) NOT added to Google's table, Android will call it external"
  fi
}
# --- end built-in webcam as front camera ---
dessert_webcam_front
# Vulkan stream manipulators (VcEffects, StreamAdapter, CropRotate) fail on non-Intel Vulkan
# (RADV/SwiftShader reporting Vulkan 1.1) because vulkano requires Vulkan 1.2 or
# khr_image_format_list for ext_image_drm_format_modifier, aborting camera open (-38).
# Disable stream_manipulators when GPU_SW=1 for direct USB camera passthrough.
if [ "$GPU_SW" = 1 ] && [ -f /new/vendor/etc/camera/effect_config_usb.json ]; then
  cat > /tmp/effect_config_usb.json << 'EOF'
{
    "stream_manipulators": []
}
EOF
  mount --bind /tmp/effect_config_usb.json /new/vendor/etc/camera/effect_config_usb.json \
    && log "hook: USB camera: disabled Vulkan stream_manipulators in effect_config_usb.json (non-Intel GPU)"
fi
# --- camera effects accelerator (tested by tools/test_firmware_lockdown.sh) ---
# Google's video-call effects (background blur, portrait relight, face retouch: VcEffects) run their LiteRT models on the NPU
# ("*_litert_accelerator": "Npu"), which only Googlebooks (Intel Meteor Lake and newer, /dev/accel) have; the Latitude 7320's
# camera HAL loads exactly that config (boot 51). Without an NPU the compile fails, SetEffect stalls and the camera HAL aborts on
# every open while an effect stays on (alesimula/project-churro, Lenovo LOQ 15AHP9). Without an NPU, use LiteRT's CPU path (the
# face detector's already). $1 = config file, $2 = output; returns 1 when nothing names the NPU.
dessert_effects_on_cpu() {
  grep -q '_litert_accelerator": *"Npu"' "$1" 2>/dev/null || return 1
  sed -E 's/(_litert_accelerator": *)"Npu"/\1"Cpu"/g' "$1" > "$2"
}
# Google's effect library picks its config by camera type: effect_config_usb.json for the USB HAL, effect_config_mipi.json for
# the legacy-wrapper (libcamera) provider, which our built-in cameras use with CAMERA_LIBCAMERA. Google's image ships only the USB
# one, so the libcamera cameras got no effects at all (provider.rs "Config file not found", stream_manipulators: [], NVMe boot 16:
# blur FULL set, nothing done). Add a MIPI config that is a copy of the effective USB one (CPU and GPU_SW rewrites included):
# tmpfs over the read-only folder, everything copied back. $1 = camera config folder, $2 = staging folder.
# Returns 1 when there is nothing to do, 2 on failure (the folder is left as it was).
dessert_effects_mipi() {
  [ -f "$1/effect_config_usb.json" ] && [ ! -e "$1/effect_config_mipi.json" ] || return 1
  rm -rf "$2" && mkdir -p "$2" && cp -a "$1/." "$2/" && cp "$2/effect_config_usb.json" "$2/effect_config_mipi.json" || return 2
  mount -t tmpfs -o mode=0755 tmpfs "$1" || return 2
  cp -a "$2/." "$1/" || { umount "$1"; return 2; }
}
# --- end camera effects accelerator ---
if ls /dev/accel/accel* >/dev/null 2>&1; then
  log "hook: camera effects: NPU present ($(ls /dev/accel | tr '\n' ' ')), Google's accelerator kept"
else
  for _ec in /new/vendor/etc/camera/effect_config*.json; do
    [ -f "$_ec" ] || continue
    _eo=/tmp/${_ec##*/}.cpu
    dessert_effects_on_cpu "$_ec" "$_eo" && mount --bind "$_eo" "$_ec" \
      && log "hook: camera effects: ${_ec##*/} on the CPU (no NPU): $(grep -c '"Cpu"' "$_eo") models"
  done
fi
dessert_effects_mipi /new/vendor/etc/camera /tmp/vcam; case $? in
  0) log "hook: camera effects: effect_config_mipi.json added for the libcamera cameras ($(ls /new/vendor/etc/camera | wc -l) entries)" ;;
  2) log "hook: camera effects: effect_config_mipi.json NOT added (copy or mount failed)" ;;
esac
# Only one Trusty VM may own CID 200: drop the plain launcher's auto-start so the on-demand
# (accessor-registering) launcher runs it, falling back to non-protected by itself.
R=/new/system_ext/etc/init/desktop-trusty_security_vm_launcher.rc
sed 's/^    start trusty_security_vm_launcher$/    # dessert: plain launcher disabled/' $R > /tmp/vm_launcher.rc \
  && mount --bind /tmp/vm_launcher.rc $R \
  && log "hook: plain trusty launcher disabled ($(grep -c 'dessert: plain launcher disabled' $R) triggers)"
# Software KeyMint: Trusty's TEE KeyMint needs Google's security chip for its root of trust and
# hangs without it. Hide the Trusty KeyMint/RKP/SecureClock declarations so keystore2 uses
# km_compat, and use a libkm_compat patched to serve its software KeyMint for every security level.
# All library patches (this one, libz, libcrypto) are bound here from patched/MANIFEST: see dessert_bind_patches above.
dessert_bind_patches
[ -f $G/system_ext_manifest.xml ] && mount --bind $G/system_ext_manifest.xml /new/system_ext/etc/vintf/manifest.xml \
  && log "hook: Trusty KeyMint VINTF declarations hidden"
# StrongBox KeyMint (vendor APEX) needs the security chip too, and keystore2 aborts boot when a
# declared KeyMint won't accept module info. Overlay /vendor/apex without that one APEX.
mkdir -p /tmp/vapex && mount --bind /new/vendor/apex /tmp/vapex \
  && mount -t tmpfs -o mode=0755 tmpfs /new/vendor/apex && for f in /tmp/vapex/*; do
    n=${f##*/}; case $n in com.android.hardware.keymint.strongbox.desktop.apex) continue;; esac
    touch /new/vendor/apex/$n && mount --bind $f /new/vendor/apex/$n
  done && log "hook: vendor apex without strongbox: $(ls /new/vendor/apex | tr '\n' ' ')"
# Weaver is Trusty/GSC-backed and only starts with protected_vm.supported=1 (hidden above), but
# its VINTF declaration stays, so LockSettingsService waits on it forever and the Watchdog kills
# system_server ("System process not responding"). Undeclared, LSS goes without Weaver.
W=/new/vendor/etc/vintf/manifest/android.hardware.weaver-service.android-desktop.xml
[ -f $W ] && echo '<manifest version="9.0" type="device"/>' > /tmp/weaver.xml \
  && mount --bind /tmp/weaver.xml $W && log "hook: Weaver VINTF declaration hidden"
# Secretkeeper is Trusty-backed too (VSOCK:200) and never answers. virtualizationservice waits for it
# in allocateInstanceId, so the Linux Terminal's VM never starts. Undeclared, AVF goes without it.
SK=/new/vendor/etc/vintf/manifest/android.hardware.security.secretkeeper.trusty.xml
[ -f $SK ] && echo '<manifest version="9.0" type="device"/>' > /tmp/secretkeeper.xml \
  && mount --bind /tmp/secretkeeper.xml $SK && : > /tmp/empty.rc \
  && mount --bind /tmp/empty.rc /new/vendor/etc/init/android.hardware.security.secretkeeper.trusty.desktop.rc \
  && log "hook: Secretkeeper VINTF declaration hidden"
# Leave com.google.android.snapshot.xml (ISnapshot, IAqueduct) and com.android.desktop.video_chat.xml (IVideoChatManager)
# alone: system_server implements all three (desktop-services.jar: SnapshotSystemService, DesktopVideoChatManager) and
# servicemanager refuses to register an undeclared VINTF service. Hiding them (2026-11-17 to 11-22) made system_server's
# publish fail ("VINTF declaration error", BOOT FAILURE starting DesktopVideoChatManager), so dras and
# storage_metrics_service waited for them for the whole uptime, and the camera HAL's video-chat client lost its manager.
# Their "Waited one second" lines until system_server is up (~70 s after the HALs start) are expected.
LR=/new/vendor/etc/init/init.lapis.rc
if [ "${KEEP_LAPIS_POWER_LIMITS:-0}" != 1 ] && [ -f "$LR" ] && dessert_filter_lapis_power_limits "$LR" /tmp/init.lapis.rc &&
   ! cmp -s "$LR" /tmp/init.lapis.rc && mount --bind /tmp/init.lapis.rc "$LR"; then
  log "hook: Lapis CPU power-limit writes removed from init.lapis.rc (firmware limits kept)"
fi
dessert_latitude_thermal_config /new "$G/thermal/latitude7320_thermal_info_config.json" \
  "$(cat /sys/class/dmi/id/product_name 2>/dev/null)" || dessert_generic_thermal_config /new
dessert_thermal_hal_hide_google /new
dessert_gps_mounts /new
# Gatekeeper is Trusty-backed (VSOCK:200) and enroll never returns, so setting a lock-screen
# password hangs LockSettingsService (and every Settings screen waiting on it). Keep the VINTF
# declaration but don't start the Trusty service: dessert_soft_gk (dessert.rc above) registers
# IGatekeeper/default instead. Without soft_gk on the stick, hide the declaration so enroll fails fast.
GK=/new/vendor/etc/vintf/manifest/android.hardware.gatekeeper-service.trusty.xml
: > /tmp/empty.rc && mount --bind /tmp/empty.rc /new/vendor/etc/init/android.hardware.gatekeeper-service.trusty.rc
if [ -x $G/soft_gk ]; then
  log "hook: Trusty Gatekeeper replaced by software Gatekeeper (soft_gk)"
else
  echo '<manifest version="9.0" type="device"/>' > /tmp/gatekeeper.xml && mount --bind /tmp/gatekeeper.xml $GK \
    && log "hook: Trusty Gatekeeper hidden, no soft_gk (no lock-screen password)"
fi
# Vold's generic USB rule must not see the DESSERT stick: its fsck_msdos can "repair" the FAT while
# stage0 has it mounted. Hide only that disk's sysfs block node before Android coldplugs devices;
# this leaves other USB disks visible to vold. If we cannot identify and hide the boot disk,
# fail closed by removing the generic rule.
dessert_hide_boot_usb_from_vold() {
  gh_dev=${1:-}
  [ -n "$gh_dev" ] || return 0
  gh_name=${gh_dev##*/}
  gh_sys=$(readlink -f "/sys/class/block/$gh_name" 2>/dev/null) || {
    log "hook: cannot resolve DESSERT stick block device $gh_dev; keeping vold USB rule disabled"
    return 1
  }
  [ -d "$gh_sys" ] || {
    log "hook: DESSERT stick sysfs path missing for $gh_dev; keeping vold USB rule disabled"
    return 1
  }
  [ -f "$gh_sys/partition" ] && gh_sys=${gh_sys%/*}
  case $gh_sys in
    */usb*) ;;
    *)
      log "hook: DESSERT stick is not on a USB sysfs path ($gh_sys); keeping vold USB rule disabled"
      return 1
      ;;
  esac
  [ -d "$gh_sys" ] || {
    log "hook: DESSERT stick parent disk sysfs path missing ($gh_sys); keeping vold USB rule disabled"
    return 1
  }
  mkdir -p /dev/dessert-vold-exclude || {
    log "hook: cannot create vold exclusion mount source; keeping vold USB rule disabled"
    return 1
  }
  if mount --bind /dev/dessert-vold-exclude "$gh_sys"; then
    log "hook: DESSERT stick block device hidden from Android vold ($gh_sys)"
    return 0
  fi
  log "hook: cannot hide DESSERT stick block device from vold; keeping vold USB rule disabled"
  return 1
}
# The disk vold must not see: the DESSERT stick, or else the mounted volume itself when it is on USB. The persistent stick is
# labelled DESSERTSYS like an NVMe install, so STICK is empty there and, before this, vold kept its USB rule for it: after unlock
# it found public:8,2 and its fsck_msdos rewrote the FAT under the mounted volume. Chains of files written that boot became
# "free" clusters, reused by later files (boot-13: every logcat file "cluster chain length is 0", kmsg.log ending in another
# file's data; HANDOFF.md 2026-11-24). An internal (non-USB) volume prints nothing: vold's USB rule never matches it.
dessert_vold_boot_disk() { # STICK DEV
  if [ -n "${1:-}" ]; then echo "$1"; return 0; fi
  [ -n "${2:-}" ] || return 0
  gv_sys=$(readlink -f "/sys/class/block/${2##*/}" 2>/dev/null) || return 0
  case $gv_sys in */usb*) echo "$2";; esac
  return 0
}
# $1 = fstab, $2 = 1 keeps vold's USB rule (the DESSERT stick is hidden from it), $3 = 1 when the machine has a built-in eMMC disk.
# Google's fstab also gives vold a second NVMe drive (nvme[1-9]: a Googlebook's expansion slot) and every MMC host (SD slot and
# eMMC). On a PC those are internal disks (Windows, data), which vold would mount read-write or offer to format: the NVMe rule always
# goes, the MMC one when an eMMC disk is present (SD card readers keep working on other machines). Idea from alesimula/project-churro.
dessert_stage0_fstab_overlay() {
  _fo_mmc='/^[^#]*mmc_host[^[:space:]]*[[:space:]].*voldmanaged=/d'
  [ "${3:-0}" = 1 ] || _fo_mmc='/^#dessert-never-matches#/d'
  if [ "${2:-0}" = 1 ]; then
    sed \
      -e '/^[^#]*\/nvme\/nvme\[1-9\][^[:space:]]*[[:space:]].*voldmanaged=/d' \
      -e "$_fo_mmc" \
      -e 's#^/dev/block/by-name/userdata[[:space:]][[:space:]]*#LABEL=dessert-data-mounted-by-stage0 #' "$1"
  else
    sed \
      -e '/voldmanaged=usb/d' \
      -e '/^[^#]*\/nvme\/nvme\[1-9\][^[:space:]]*[[:space:]].*voldmanaged=/d' \
      -e "$_fo_mmc" \
      -e 's#^/dev/block/by-name/userdata[[:space:]][[:space:]]*#LABEL=dessert-data-mounted-by-stage0 #' "$1"
  fi
}
# 1 when a built-in eMMC disk is present (an MMC card of type "MMC"; SD cards say "SD"). SYS= is only for tests.
dessert_has_emmc() {
  for _he in "${SYS:-/sys}"/bus/mmc/devices/*/type; do
    [ "$(cat "$_he" 2>/dev/null)" = MMC ] && { echo 1; return 0; }
  done
  echo 0
}
F=/new/vendor/etc/fstab.android-desktop
VOLD_USB_OK=0
VOLD_BOOT_DISK=$(dessert_vold_boot_disk "${STICK:-}" "${DEV:-}")
if dessert_hide_boot_usb_from_vold "$VOLD_BOOT_DISK"; then VOLD_USB_OK=1; fi
FSTAB_OVERLAY_OK=0
DESSERT_EMMC=$(dessert_has_emmc)
if dessert_stage0_fstab_overlay "$F" "$VOLD_USB_OK" "$DESSERT_EMMC" > /tmp/fstab.android-desktop; then
  log "hook: vold: second-NVMe rule removed$([ "$DESSERT_EMMC" = 1 ] && echo ', MMC rule removed (built-in eMMC disk present)' || echo ', MMC/SD rule kept (no eMMC disk)')"
  if grep -q '^LABEL=dessert-data-mounted-by-stage0 /data ' /tmp/fstab.android-desktop; then
    log "hook: duplicate userdata wait skipped (stage0 already mounted /data)"
  else
    log "hook: userdata wait skip NOT applied (fstab entry changed)"
  fi
  if mount --bind /tmp/fstab.android-desktop "$F"; then
    FSTAB_OVERLAY_OK=1
    if [ "$VOLD_USB_OK" = 1 ] && grep -q 'voldmanaged=usb' /tmp/fstab.android-desktop; then
      if [ -n "$VOLD_BOOT_DISK" ]; then
        log "hook: boot disk $VOLD_BOOT_DISK excluded from vold; vold USB rule retained for external storage"
      else
        log "hook: no DESSERT USB stick to exclude; vold USB rule retained"
      fi
    else
      log "hook: vold USB rule removed from fstab (DESSERT stick exclusion unavailable)"
    fi
  else
    log "hook: fstab overlay FAILED"
  fi
else
  log "hook: fstab overlay generation FAILED"
fi
if [ "$VOLD_USB_OK" != 1 ] && [ "$FSTAB_OVERLAY_OK" != 1 ]; then
  log "FATAL: neither DESSERT USB masking nor fstab exclusion succeeded; stopping before Android"
  while :; do shell "USB storage safety could not be established; power off or reboot"; done
fi
# Audio: the audio HAL (dras) needs a config whose <soundcard> equals the ALSA card id. Google ships only its SOF
# SoundWire card; dessert/audio/dessert-hda-pch is the legacy-HDA one (card id PCH, true for nearly every Intel PCH HDA
# laptop). For any other main card (SOF: sof-hda-dsp, sof-rt5682, ...) a copy is generated with that card's id and
# name and the PCM numbers / mic / jack devices read from /proc/asound and /proc/bus/input/devices (usb/audio/gen_config.sh,
# tools/test_audio_config.sh); the mixer controls are still a best-effort guess (they differ per codec).
# --- audio card selection (tested by tools/test_audio_config.sh) ---
# The main sound card = the first one with a codec that is not HDMI/DisplayPort audio. A laptop with a GPU registers the GPU's
# HDMI/DP audio as card 0 (AMD: "HD-Audio Generic" id Generic, codec "ATI R6xx HDMI"; NVIDIA: "HDA NVidia"), so the name is no
# guide. Cards without HDA codec files (SoundWire/ASoC) fall back to the first card whose name is not HDMI/GPU audio.
# ASOUND= is only for the test.
dessert_audio_card() {
  _as=${ASOUND:-/proc/asound}
  for _n in $(sed -n 's/^ *\([0-9][0-9]*\) \[.*/\1/p' $_as/cards 2>/dev/null); do
    if cat $_as/card$_n/codec#* 2>/dev/null | grep '^Codec:' | grep -q -v -i -E 'hdmi|displayport'; then
      grep "^ *$_n \[" $_as/cards; return 0
    fi
  done
  grep '\[' $_as/cards 2>/dev/null | grep -v -i -E 'hdmi|nvidia|HDA ATI|radeon' | head -n 1
}
# --- end audio card selection ---
# --- speaker profile (tested by tools/test_audio_config.sh) ---
# SPEAKER_PROFILE in dessert.cfg: speaker EQ + 3-band compressor that Google's audio HAL (dras) runs from <card dir>/dsp.ini
# (ChromeOS CRAS format; profiles in usb/audio/dsp, the Latitude's written by tools/gen_speaker_dsp.py). Windows does the same
# with Waves/Realtek effects; Google's Dolby needs DSP firmware our topologies lack.
#   auto (default)  balanced on the Latitude 7320 Detachable; elsewhere whatever is there (Surface: audio-profile.sh's choice)
#   flat            no dsp.ini          balanced | bass | vocal   that profile, where the laptop has one
# $1 = SPEAKER_PROFILE, $2 = $G/audio, $3 = the card's config dir, $4 = DMI product name. Prints one line for the log.
dessert_speaker_dsp() {
  case "$4" in
    "Latitude 7320 Detachable") _sp_pre=latitude_7320_; _sp_def=balanced ;;
    *"Surface Laptop"*"7th Edition"*) _sp_pre=dsp_; _sp_def=keep ;;
    *) _sp_pre=; _sp_def=keep ;;
  esac
  _sp=${1:-auto}; [ "$_sp" = auto ] && _sp=$_sp_def
  case "$_sp" in
    keep) [ -f "$3/dsp.ini" ] && echo "speaker profile: dsp.ini kept"; return 0 ;;
    flat) rm -f "$3/dsp.ini"; echo "speaker profile flat (no dsp.ini)"; return 0 ;;
    balanced|bass|vocal) ;;
    *) echo "speaker profile '$_sp' unknown (auto, flat, balanced, bass, vocal): nothing changed"; return 0 ;;
  esac
  [ -n "$_sp_pre" ] || { echo "speaker profile $_sp: none for this laptop, nothing changed"; return 0; }
  [ -f "$2/dsp/$_sp_pre$_sp.ini" ] || { echo "speaker profile $_sp: $2/dsp/$_sp_pre$_sp.ini missing, nothing changed"; return 0; }
  cp "$2/dsp/$_sp_pre$_sp.ini" "$3/dsp.ini" && chmod 0644 "$3/dsp.ini" && echo "speaker profile $_sp ($_sp_pre$_sp.ini)"
}
# --- end speaker profile ---
A=/new/vendor/etc/audio
AC=dessert-hda-pch
if [ -f $G/audio/dessert-hda-pch/audio_config.xml ]; then
  CARD=$(dessert_audio_card)
  CID=$(echo "$CARD" | sed -n 's/^ *[0-9]* \[\([^] ]*\) *\].*/\1/p'); CNAME=$(echo "$CARD" | sed -n 's/.* - //p')
  # Free the first id by leaving the GPU HDMI audio unbound, then re-probe the internal card.
  case "$CID" in *[!A-Za-z0-9]*)
    CNO=$(echo "$CARD" | sed -n 's/^ *\([0-9][0-9]*\) \[.*/\1/p')
    BCNO=
    for _cn in $(sed -n 's/^ *\([0-9][0-9]*\) \[.*/\1/p' /proc/asound/cards); do
      [ "$_cn" = "$CNO" ] && continue
      if grep -h '^Codec:' /proc/asound/card$_cn/codec#* 2>/dev/null | grep -qiE 'HDMI|DisplayPort'; then BCNO=$_cn; break; fi
    done
    D=/sys/bus/pci/drivers/snd_hda_intel
    MDEV=$(readlink -f /sys/class/sound/card$CNO/device 2>/dev/null); MDEV=${MDEV##*/}
    BDEV=$(readlink -f /sys/class/sound/card$BCNO/device 2>/dev/null); BDEV=${BDEV##*/}
    if [ -n "$BCNO" ] && [ -d $D/$MDEV ] && [ -d $D/$BDEV ] \
       && echo "$BDEV" > $D/unbind && echo "$MDEV" > $D/unbind && echo "$MDEV" > $D/bind; then
      CARD=
      _try=0
      while [ -z "$CARD" ] && [ "$_try" -lt 20 ]; do
        CARD=$(dessert_audio_card)
        [ -n "$CARD" ] || sleep 0.1
        _try=$((_try + 1))
      done
      CID=$(echo "$CARD" | sed -n 's/^ *[0-9]* \[\([^] ]*\) *\].*/\1/p'); CNAME=$(echo "$CARD" | sed -n 's/.* - //p')
      if [ -n "$CID" ]; then
        # Stage0 has no hotplug mdev daemon, so rebuild /dev/snd from the post-reprobe sysfs devices.
        mkdir -p /dev/snd
        rm -f /dev/snd/*
        _snd_ok=1
        for _snd in /sys/class/sound/*; do
          [ -r "$_snd/dev" ] || continue
          _snd_name=${_snd##*/}
          case "$_snd_name" in card[0-9]*) continue;; esac
          _snd_dev=$(cat "$_snd/dev")
          _snd_major=${_snd_dev%:*}; _snd_minor=${_snd_dev#*:}
          case "$_snd_major:$_snd_minor" in *[!0-9:]*|:*) _snd_ok=0; continue;; esac
          mknod -m 0660 "/dev/snd/$_snd_name" c "$_snd_major" "$_snd_minor" || _snd_ok=0
        done
        [ "$_snd_ok" = 1 ] || log "hook: failed to recreate some /dev/snd nodes from sysfs"
        log "hook: HDMI audio left unbound; internal audio card is '$CARD'"
      else
        log "hook: internal audio card did not register after HDMI audio unbind and re-probe"
      fi
    else
      [ -n "$MDEV" ] && [ -d "$D/$MDEV" ] || { [ -n "$MDEV" ] && echo "$MDEV" > $D/bind; }
      log "hook: could not re-probe internal audio card; HDMI audio may be unavailable"
    fi;;
  esac
  if [ -z "$CID" ]; then
    log "hook: no ALSA card; leaving vendor audio configuration untouched"
  else
  mkdir -p /tmp/dessert-audio
  if [ -n "$CID" ] && [ "$CID" != PCH ]; then
    AC=dessert-gen
    # gen_config.sh also remaps PCM numbers, the internal mic (SOF: the DMIC PCM) and the jack input devices to what this card has
    if [ -f $G/audio/gen_config.sh ] && AMSG=$(sh $G/audio/gen_config.sh $G/audio/dessert-hda-pch $G/audio/audio_default.xml /tmp/dessert-audio $AC "$CID" "$CNAME" 2>&1); then
      log "hook: audio $AMSG"
      cat /tmp/dessert-audio/$AC/audio_config.xml > $L/audio_config.generated.xml 2>/dev/null
    else
      log "hook: audio gen_config.sh missing or failed (${AMSG:-no output}), plain card id/name substitution"
      rm -rf /tmp/dessert-audio/$AC; cp -r $G/audio/dessert-hda-pch /tmp/dessert-audio/$AC
      sed -i "s/HDA Intel PCH/$CNAME/g; s/PCH/$CID/g" /tmp/dessert-audio/$AC/*.xml
      sed "s/<soundcard>PCH/<soundcard>$CID/; s#dessert-hda-pch#$AC#" $G/audio/audio_default.xml > /tmp/dessert-audio/audio_default.xml
    fi
    # Machine-specific mixer routes: the HDA template's controls do not exist on SoundWire cards. Keyed by DMI as well as the card id,
    # because other SoundWire laptops also have the card id sofsoundwire.
    if [ "$CID" = sofsoundwire ] && [ -f $G/audio/mixer_paths_surface_laptop_7.xml ] \
       && grep -qi 'Surface Laptop.*7th Edition' /sys/class/dmi/id/product_name 2>/dev/null; then
      cp $G/audio/mixer_paths_surface_laptop_7.xml /tmp/dessert-audio/$AC/mixer_paths.xml \
        && log "hook: audio mixer_paths for the Surface Laptop 7 (RT1320/RT721) installed"
      if [ -f $G/audio/audio_config_surface_laptop_7.xml ]; then
        cp $G/audio/audio_config_surface_laptop_7.xml /tmp/dessert-audio/$AC/audio_config.xml \
          && log "hook: audio audio_config for the Surface Laptop 7 installed"
      fi
    fi
    if [ "$CID" = sofsoundwire ] && [ -f $G/audio/mixer_paths_latitude_7320.xml ] \
       && grep -qi 'Latitude 7320 Detachable' /sys/class/dmi/id/product_name 2>/dev/null \
       && grep -qi '0TNW0H' /sys/class/dmi/id/board_name 2>/dev/null; then
      cp $G/audio/mixer_paths_latitude_7320.xml /tmp/dessert-audio/$AC/mixer_paths.xml \
        && log "hook: audio mixer_paths for Dell Latitude 7320 Detachable (RT1316) installed"
      if [ -f $G/audio/audio_config_latitude_7320.xml ]; then
        cp $G/audio/audio_config_latitude_7320.xml /tmp/dessert-audio/$AC/audio_config.xml \
          && log "hook: audio audio_config for Dell Latitude 7320 Detachable (RT711/RT714) installed"
      fi
    fi
    # Cirrus CS42L43 SoundWire codec (Lenovo Yoga Slim 7 14ILL10 and other Lunar/Meteor Lake machines): its muxes start at None, so
    # nothing is heard until they are routed. With "sidecar" CS35L56 amps (spi-cs35l56-left/right on the codec's SPI bus) the speaker
    # goes out on the codec's ASP to the amps; without them the codec drives the speaker itself.
    if [ "$CID" = sofsoundwire ] && [ -n "$(readlink /sys/bus/soundwire/devices/sdw:*:01fa:4243:*/driver 2>/dev/null)" ]; then
      if [ -e /sys/bus/spi/devices/spi-cs35l56-left ]; then CSMP=mixer_paths_sdw_cs42l43_bridge.xml; else CSMP=mixer_paths_sdw_cs42l43.xml; fi
      [ -f $G/audio/$CSMP ] && cp $G/audio/$CSMP /tmp/dessert-audio/$AC/mixer_paths.xml \
        && log "hook: audio mixer_paths for the CS42L43 installed ($CSMP)"
    fi
    SPMSG=$(dessert_speaker_dsp "${SPEAKER_PROFILE:-auto}" $G/audio /tmp/dessert-audio/$AC "$(cat /sys/class/dmi/id/product_name 2>/dev/null)")
    [ -n "$SPMSG" ] && log "hook: audio $SPMSG"
    # ASRC lives in /tmp of the initramfs, which switch_root deletes: a bind mount of it is empty in Android (dras: "Failed to read
    # /vendor/etc/audio/dessert-gen/audio_config.xml"), so the files are copied into the tmpfs over /vendor/etc/audio below.
    ASRC=/tmp/dessert-audio/$AC; ADEF=/tmp/dessert-audio/audio_default.xml
  else
    ASRC=$G/audio/dessert-hda-pch; ADEF=$G/audio/audio_default.xml
    # The template's Master volume 87 is the usual Realtek maximum. A codec with another step count (ALC298: 127, issues 31/32)
    # gets a copy with its own maxima (usb/audio/volmax.sh); the shipped files stay as they are.
    CNO=$(echo "$CARD" | sed -n 's/^ *\([0-9][0-9]*\) \[.*/\1/p')
    if [ -n "$CNO" ] && [ -f $G/audio/volmax.sh ] && rm -rf /tmp/dessert-audio/$AC && cp -r $ASRC /tmp/dessert-audio/$AC; then
      VMSG=$(sh $G/audio/volmax.sh /proc/asound/card$CNO /tmp/dessert-audio/$AC/mixer_paths.xml) && ASRC=/tmp/dessert-audio/$AC
      log "hook: audio $VMSG"
    fi
    # The template's jack device "HDA Intel PCH Headphone Mic" is the Latitude 5300's combo jack. A board with separate jacks
    # (desktop OptiPlex 3020: "Front Headphone", "Front Mic"; issue 88) has no such device, and dras then gives no sound at all.
    # jacks.sh names the devices this card has (usb/audio/jacks.sh, the same choice gen_config.sh makes for other cards).
    if [ -f $G/audio/jacks.sh ]; then
      [ "$ASRC" = /tmp/dessert-audio/$AC ] || { rm -rf /tmp/dessert-audio/$AC && cp -r $ASRC /tmp/dessert-audio/$AC && ASRC=/tmp/dessert-audio/$AC; }
      [ "$ASRC" = /tmp/dessert-audio/$AC ] && JMSG=$(sh $G/audio/jacks.sh $ASRC/audio_config.xml "$CNAME") && log "hook: audio $JMSG"
    fi
  fi
  mkdir -p /tmp/vaudio && mount --bind $A /tmp/vaudio && mount -t tmpfs -o mode=0755 tmpfs $A \
    && for f in /tmp/vaudio/*; do n=${f##*/}; { [ -d $f ] && mkdir -p $A/$n || touch $A/$n; } && mount --bind $f $A/$n; done \
    && mkdir -p $A/$AC && cp -r $ASRC/. $A/$AC/ \
    && mount --bind $ADEF /new/vendor/etc/data/hal_configs/audio_default.xml \
    && log "hook: audio config $AC (card id ${CID:-none}, name ${CNAME:-none}) active"
  fi
fi
# apgetty (UART shell) has no UART configured here and crash-loops
: > /tmp/empty.rc && mount --bind /tmp/empty.rc /new/system_ext/etc/init/apgetty.rc && log "hook: apgetty disabled"
mount --bind /tmp/empty.rc /new/vendor/etc/init/hal_desktop_charge_control_default.rc 2>/dev/null && log "hook: charge_control disabled"
mount --bind /tmp/empty.rc /new/vendor/etc/init/suspend_notification_service.rc 2>/dev/null && log "hook: suspend_notification disabled"
mount --bind /tmp/empty.rc /new/vendor/etc/init/suspend_diagnostics.rc 2>/dev/null && log "hook: suspend_diagnostics disabled"
# --- pstore release (tested by tools/test_firmware_lockdown.sh) ---
# efi_pstore keeps every oops/panic record in the firmware's EFI variable store (NVRAM) until someone deletes it; nothing did,
# so records piled up across crashes, and a full NVRAM upsets some firmware (no boot entries saved, settings lost). stage0 copies
# them to logs/boot-N/pstore-prev; once each one is there with the same size, delete it from /sys/fs/pstore (= from NVRAM).
# A record that was not copied stays. $1 = pstore dir, $2 = copy dir. Prints "kept deleted".
dessert_pstore_release() {
  _pr_k=0; _pr_d=0
  for _pr_f in "$1"/*; do
    [ -f "$_pr_f" ] || continue
    if [ -f "$2/${_pr_f##*/}" ] && [ "$(wc -c < "$_pr_f")" = "$(wc -c < "$2/${_pr_f##*/}")" ] && rm -f "$_pr_f" 2>/dev/null \
       && [ ! -e "$_pr_f" ]; then _pr_d=$((_pr_d + 1)); else _pr_k=$((_pr_k + 1)); fi
  done
  echo "$_pr_k $_pr_d"
}
# --- end pstore release ---
if grep -q ' /sys/fs/pstore pstore ' /proc/mounts 2>/dev/null; then
  read -r _pr_kept _pr_del <<EOF
$(dessert_pstore_release /sys/fs/pstore "$L/pstore-prev")
EOF
  [ "$_pr_kept$_pr_del" = 00 ] || log "hook: pstore: $_pr_del crash record(s) copied to pstore-prev and deleted from EFI NVRAM, $_pr_kept kept"
fi
# --- suspend watchdog (tested by tools/test_firmware_lockdown.sh) ---
# The kernel has CONFIG_DPM_WATCHDOG (warning at 60 s, panic at 120 s; 10/25 s up to kernel #90) but not DPM_WATCHDOG_ENABLED, so it never fired. On, a
# driver that hangs in suspend or resume gets a stack trace in dmesg at 60 s and a panic at 120 s; efi_pstore keeps the panic,
# and the next boot copies it to logs/boot-N/pstore-prev, which names the driver. Before, such a hang was a silent freeze
# (boot 41, 2026-12-05, after a wake). With panic=0 the laptop still stays frozen after the panic: hold the power button.
# Idea from CapivaOS (android_device_pc_x86_64 aa10d53). SUSPEND_WATCHDOG=0 in dessert.cfg = off.
# $1 = the parameter file, $2 = SUSPEND_WATCHDOG. Prints what the kernel reports afterwards (Y/N), or "missing".
dessert_suspend_watchdog() {
  [ -e "$1" ] || { echo missing; return 0; }
  if [ "$2" = 0 ]; then echo N > "$1" 2>/dev/null; else echo Y > "$1" 2>/dev/null; fi
  cat "$1" 2>/dev/null
}
# --- end suspend watchdog ---
log "hook: suspend watchdog: $(dessert_suspend_watchdog /sys/module/pm/parameters/dpm_watchdog_enabled "${SUSPEND_WATCHDOG:-1}")"
# --- ctrl-alt-del (tested by tools/test_firmware_lockdown.sh) ---
# SAFETY: our kernel has a VT (fbcon, speakup), and the VT keyboard handler turns Ctrl+Alt+Del into kernel_restart() at once: no
# Android shutdown, no sync, so /data, the logs on the FAT stick and DESSERTSYS can be left half-written. Googlebook kernels have no
# VT, so Google's userspace never had to block it. Shown on kernel #78 in QEMU (2026-12-17: "reboot: Restarting system" 2 s after the
# key). With kernel.ctrl-alt-del = 0 the kernel only sends SIGINT to PID 1, which Android's init ignores. Idea from
# alesimula/project-churro (kmod/patches/6.18/vt-no-ctrl-alt-del.patch); a sysctl here instead, so no kernel rebuild.
# CAD_REBOOT=1 in dessert.cfg keeps the instant reboot. $1 = the sysctl file, $2 = CAD_REBOOT. Prints the value afterwards, or "missing".
dessert_cad_off() {
  [ -e "$1" ] || { echo missing; return 0; }
  if [ "$2" = 1 ]; then echo 1 > "$1" 2>/dev/null; else echo 0 > "$1" 2>/dev/null; fi
  cat "$1" 2>/dev/null
}
# --- end ctrl-alt-del ---
log "hook: Ctrl+Alt+Del instant reboot: $(dessert_cad_off /proc/sys/kernel/ctrl-alt-del "${CAD_REBOOT:-0}") (0 = off)"
# --- firmware lockdown (tested by tools/test_firmware_lockdown.sh) ---
# SAFETY: Googlebooks update their own firmware from Android without asking. fwupd starts at every boot ("on boot": the fwupd-binder
# daemon plus fwupd_blocking_update) with the public LVFS remote enabled and ApprovalRequired=false: on a PC it can match and flash
# the BIOS (UEFI capsule), NVMe SSD, dock and USB-hub firmware (Dell publishes Latitude firmware there). The 7320's boot 51 ran
# fwupdmgr every boot, and the VPD executor ran flashrom against the laptop's SPI flash (it failed only because this kernel has no
# /dev/mem and no SPI-flash driver). futility-executor is the coreboot updater HAL. Idea from alesimula/project-churro
# (features/firmware-lockdown), deliberately without a switch to turn it back on. Kept: the VPD executor service itself
# (system_server's DesktopRepairModeService waits for it and the watchdog would kill system_server); with vpd/flashrom unusable
# every call fails, which system_server already catches. Every tool is bound to /dev/null: exec fails with EACCES.
# $1 = new root. Prints one line per thing done.
dessert_firmware_lockdown() {
  _fl_n=0
  for _fl_rc in fwupd futility-executor fwtool; do
    [ -f "$1/vendor/etc/init/$_fl_rc.rc" ] && mount --bind /tmp/empty.rc "$1/vendor/etc/init/$_fl_rc.rc" \
      && echo "service $_fl_rc.rc hidden"
  done
  _fl_x=$1/vendor/etc/vintf/manifest/vendor.google.desktop.futility-executor.xml
  [ -f "$_fl_x" ] && echo '<manifest version="9.0" type="device"/>' > /tmp/futility-executor.xml \
    && mount --bind /tmp/futility-executor.xml "$_fl_x" && echo "futility-executor VINTF declaration hidden"
  for _fl_b in flashrom futility vpd fwtool elogtool fwupdmgr fwupd-binder fwupd_blocking_update fw-updater-wrapper; do
    [ -f "$1/vendor/bin/$_fl_b" ] && mount --bind /dev/null "$1/vendor/bin/$_fl_b" && _fl_n=$((_fl_n + 1))
  done
  echo "$_fl_n firmware tools made unusable"
}
# --- end firmware lockdown ---
: > /tmp/empty.rc
dessert_firmware_lockdown /new | while read -r _fl_l; do log "hook: firmware lockdown: $_fl_l"; done
log "hook: kvm: $(ls /sys/class/misc | grep -E 'kvm|vhost' | tr '\n' ' ')"

# KVM trace -> kvmtrace.txt is opt-in; it can write tens of megabytes while Trusty starts.
if [ "${KVM_TRACE:-0}" = 1 ]; then
  T=/tmp/tracing; mkdir -p "$T"
  if mount -t tracefs tracefs "$T"; then
    E=$T/events/kvm
    echo 8192 > "$T/buffer_size_kb"
    for ev in kvm_inj_exception kvm_emulate_insn kvm_userspace_exit kvm_exit kvm_pio kvm_mmio kvm_hypercall kvm_fast_mmio kvm_inj_virq kvm_pic_set_irq kvm_ioapic_set_irq kvm_msi_set_irq kvm_set_irq kvm_apic_accept_irq; do
      [ -d "$E/$ev" ] && echo 1 > "$E/$ev/enable"
    done
    ( exec 4<"$T/trace_pipe"; /dessert/busybox dd bs=4096 count=8000 iflag=fullblock <&4 >> "$L/kvmtrace.txt" 2>/dev/null ) &
    log "hook: kvm tracing (all exits) -> kvmtrace.txt"
  else
    log "hook: tracefs mount FAILED"
  fi
else
  log "hook: KVM tracing disabled (KVM_TRACE=0)"
fi
