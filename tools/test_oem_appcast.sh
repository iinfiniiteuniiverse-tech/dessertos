#!/bin/sh
# usb/optimize.sh dessert_oem_and_appcast (non-ASUS OEM bloat and App Cast UI entries: HIDE_APPCAST, DISABLE_PHONEHUB)
# with stub getprop/pm/am. Prints OEM_APPCAST_TEST_PASS.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
FAILS=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL: $1"; FAILS=$((FAILS + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

mkdir -p "$T/bin"
cat > "$T/bin/getprop" <<'S'
#!/bin/sh
case "$1" in
  ro.dessert.hide_appcast) cat "$STUB/hide_appcast" 2>/dev/null ;;
  ro.dessert.disable_phonehub) cat "$STUB/disable_phonehub" 2>/dev/null ;;
esac
S
cat > "$T/bin/pm" <<'S'
#!/bin/sh
echo "pm $*" >> "$STUB/calls"
S
cat > "$T/bin/am" <<'S'
#!/bin/sh
echo "am $*" >> "$STUB/calls"
S
chmod +x "$T/bin/"*

run() {
  : > "$T/calls"
  STUB=$T PATH=$T/bin:$PATH DMI_VENDOR_FILE="$T/vendor" sh "$ROOT/usb/optimize.sh" oem-appcast
}

# 1. Non-ASUS vendor, default props
printf 'Generic PC\n' > "$T/vendor"
rm -f "$T/hide_appcast" "$T/disable_phonehub"
run
check "non-ASUS: disables MyASUS for user 0 and 10" "grep -qx 'pm disable-user --user 0 com.asus.chromebook.myasus' '$T/calls' && grep -qx 'pm disable-user --user 10 com.asus.chromebook.myasus' '$T/calls'"
check "non-ASUS: disables repairgetinfo for user 0 and 10" "grep -qx 'pm disable-user --user 0 com.asus.chromebook.repairgetinfo' '$T/calls' && grep -qx 'pm disable-user --user 10 com.asus.chromebook.repairgetinfo' '$T/calls'"
check "default: hides all 3 App Cast activities for user 10" "grep -qx 'pm disable --user 10 com.google.ambient.streaming/.multidevicesync.appcast.receiver.launcher.RemoteAppsLauncherActivity' '$T/calls' && grep -qx 'pm disable --user 10 com.google.ambient.streaming/.multidevicesync.appcast.receiver.launcher.AppCastTrampolineActivity' '$T/calls' && grep -qx 'pm disable --user 10 com.google.ambient.streaming/.multidevicesync.appcast.receiver.RemoteAppListActivity' '$T/calls'"
check "default: keeps com.google.ambient.streaming package enabled" "! grep -q 'pm disable-user.*com.google.ambient.streaming' '$T/calls'"

# 2. ASUS vendor, default props
printf 'ASUSTeK COMPUTER INC.\n' > "$T/vendor"
run
check "ASUS vendor: leaves MyASUS and repairgetinfo untouched" "! grep -q 'com.asus.chromebook' '$T/calls'"
check "ASUS vendor: still hides App Cast activities" "grep -qx 'pm disable --user 10 com.google.ambient.streaming/.multidevicesync.appcast.receiver.launcher.RemoteAppsLauncherActivity' '$T/calls'"

# 3. Missing/empty DMI vendor file
rm -f "$T/vendor"
run
check "missing DMI vendor: leaves ASUS packages untouched" "! grep -q 'com.asus.chromebook' '$T/calls'"
: > "$T/vendor"
run
check "empty DMI vendor: leaves ASUS packages untouched" "! grep -q 'com.asus.chromebook' '$T/calls'"

# 4. HIDE_APPCAST=0 keeps App Cast UI entries
printf 'Generic PC\n' > "$T/vendor"
echo 0 > "$T/hide_appcast"
run
check "HIDE_APPCAST=0: does not disable App Cast activities" "! grep -q 'com.google.ambient.streaming' '$T/calls'"

# 5. DISABLE_PHONEHUB=1 disables com.google.ambient.streaming completely
rm -f "$T/hide_appcast"
echo 1 > "$T/disable_phonehub"
run
check "DISABLE_PHONEHUB=1: force-stops and disables com.google.ambient.streaming for user 0 and 10" "grep -qx 'am force-stop com.google.ambient.streaming' '$T/calls' && grep -qx 'pm disable-user --user 0 com.google.ambient.streaming' '$T/calls' && grep -qx 'pm disable-user --user 10 com.google.ambient.streaming' '$T/calls'"
check "DISABLE_PHONEHUB=1: skips individual component disable" "! grep -q '^pm disable --user 10 ' '$T/calls'"

# 6. Static wiring checks
check "optimize.sh invokes dessert_oem_and_appcast at boot" "grep -qx 'dessert_oem_and_appcast' '$ROOT/usb/optimize.sh'"
check "hook.sh passes ro.dessert.hide_appcast=0 and ro.dessert.disable_phonehub=1" "grep -q 'ro.dessert.hide_appcast=0' '$ROOT/usb/hook.sh' && grep -q 'ro.dessert.disable_phonehub=1' '$ROOT/usb/hook.sh'"
check "dessert.cfg documents HIDE_APPCAST=1 and DISABLE_PHONEHUB=0" "grep -q '^#HIDE_APPCAST=1' '$ROOT/usb/dessert.cfg' && grep -q '^#DISABLE_PHONEHUB=0' '$ROOT/usb/dessert.cfg'"

[ "$FAILS" = 0 ] && { echo OEM_APPCAST_TEST_PASS; exit 0; }
echo "$FAILS FAILED"; exit 1
