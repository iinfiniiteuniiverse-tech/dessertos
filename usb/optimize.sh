#!/system/bin/sh
# DESSERT System, Performance, RAM and CPU Optimization
# Configured for PC hardware running Project Dessert x86
#   optimize.sh               dessert_optimize (dessert.rc), once after boot_completed
#   optimize.sh cpu MODE      only dessert_cpu_power MODE (dessert.rc runs "cpu balanced" at boot_completed)
#   optimize.sh touchpad      only dessert_touchpad_defaults (dessert.rc, when user 10's storage is unlocked)
#   optimize.sh battery-apps  only dessert_battery_apps (tests)
#   optimize.sh oem-appcast   only dessert_oem_and_appcast (tests)

# --- battery state of Chrome and the Google app (tested by tools/test_battery_apps.sh) ---
# gbOS86 issue 147: Settings shows both as "Unrestricted" on a fresh install. Neither is on Google's sysconfig power-save
# allowlists, so the cause is not known yet: dessert_battery_apps logs one "dessert-battery:" line per app to the kernel log
# (kmsg.log): its deviceidle allowlist entries (system / system-excidle / user) and RUN_ANY_IN_BACKGROUND for user 10.
# BATTERY_OPTIMIZE_GOOGLE=1 in dessert.cfg (ro.dessert.battery_optimize_google=1) also takes them off the deviceidle allowlist
# ("Optimized"); off by default: Chrome's web notifications and downloads and the Google app's assistant run in the background.
# DEVICEIDLE= (a command printing "dumpsys deviceidle whitelist") and KMSG= are only for tests.
DESSERT_BATTERY_APPS="com.android.chrome com.google.android.googlequicksearchbox"
dessert_battery_apps() {
    _bl=$(${DEVICEIDLE:-dumpsys deviceidle whitelist} 2>/dev/null)
    for _bp in $DESSERT_BATTERY_APPS; do
        _be=$(echo "$_bl" | awk -F, -v p="$_bp" '$2 == p { printf "%s%s", s, $1; s = "+" }')
        _br=$(cmd appops get --user 10 "$_bp" RUN_ANY_IN_BACKGROUND 2>/dev/null | head -n 1)
        _ba=
        if [ "$(getprop ro.dessert.battery_optimize_google)" = 1 ]; then
            case "+$_be+" in
                *+user+*) dumpsys deviceidle whitelist "-$_bp" >/dev/null 2>&1 && _ba="$_ba removed-user" ;;
            esac
            case "+$_be+" in
                *+system+*|*+system-excidle+*) dumpsys deviceidle sys-whitelist "-$_bp" >/dev/null 2>&1 && _ba="$_ba removed-system" ;;
            esac
            [ -n "$_be" ] || _ba=" not-allowlisted(nothing-to-do)"
        fi
        echo "dessert-battery: $_bp allowlist=${_be:-none} appops=[${_br:-?}]${_ba:+ action:$_ba}" >> "${KMSG:-/dev/kmsg}" 2>/dev/null
    done
}

# --- cpu power (tested by tools/test_power.sh) ---
# hook.sh puts every CPU at governor/EPP "performance" while Android boots, and dessert.rc kept the first four CPUs there for the
# whole session: intel_pstate's "performance" policy raises the HWP minimum to the maximum (battery, heat). Ported from
# itakosu55/gbos-x86-dynabook cba560b (confirmed on their hardware). At boot_completed Google's powertool sets its own default
# (governor powersave + EPP balance_performance) and the power HAL changes it later.
#   balanced     dessert.rc, at boot_completed, before powertool (system rc actions run before vendor ones), so powertool has the last
#                word as on Google's own machines. Undoes only the boot-time "performance": EPP drivers (intel_pstate,
#                amd-pstate-epp) get governor powersave + EPP balance_performance; the others (acpi-cpufreq, intel_cpufreq,
#                passive amd-pstate) get schedutil (or ondemand), because "powersave" pins them at their lowest frequency.
#   guard        after powertool, hardware GPU: only that last case, in case powertool picked "powersave" on such a driver.
#   performance  after powertool: software rendering (the CPU draws every frame) or CPU_PERFORMANCE=1 in dessert.cfg
#                (hook.sh sets ro.dessert.cpu_performance=1 for both).
# Writes one summary line to the kernel log (kmsg.log). CPUFREQ= and KMSG= are only for tests.
dessert_cpu_power() {
    _n=0; _all=
    for _p in "${CPUFREQ:-/sys/devices/system/cpu/cpufreq}"/policy*; do
        [ -f "$_p/scaling_governor" ] || continue
        _n=$((_n + 1))
        _gov=$(cat "$_p/scaling_governor" 2>/dev/null)
        if [ "$1" = performance ]; then
            echo performance > "$_p/scaling_governor" 2>/dev/null
            [ -f "$_p/energy_performance_preference" ] && echo performance > "$_p/energy_performance_preference" 2>/dev/null
        elif [ -f "$_p/energy_performance_preference" ]; then
            if [ "$1" = balanced ]; then
                # The governor first: intel_pstate refuses any other EPP (EBUSY) while the policy is "performance".
                [ "$_gov" = performance ] && echo powersave > "$_p/scaling_governor" 2>/dev/null
                [ "$(cat "$_p/energy_performance_preference" 2>/dev/null)" = performance ] \
                    && echo balance_performance > "$_p/energy_performance_preference" 2>/dev/null
            fi
        else
            case "$1:$_gov" in
                balanced:performance|balanced:powersave|guard:powersave)
                    for _g in schedutil ondemand; do
                        grep -qw "$_g" "$_p/scaling_available_governors" 2>/dev/null \
                            && { echo "$_g" > "$_p/scaling_governor" 2>/dev/null; break; }
                    done;;
            esac
        fi
        _epp=-; [ -f "$_p/energy_performance_preference" ] && _epp=$(cat "$_p/energy_performance_preference" 2>/dev/null)
        _all="$_all
$(cat "$_p/scaling_driver" 2>/dev/null) $(cat "$_p/scaling_governor" 2>/dev/null)/$_epp"
    done
    # One "driver governor/EPP" per distinct setting (all policies alike: one), e.g. "intel_pstate powersave/balance_performance".
    _all=$(echo "$_all" | sed '/^$/d' | sort -u | tr '\n' ',' | sed 's/,$//; s/,/, /g')
    echo "dessert-cpu: $1: $_n cpufreq policies: ${_all:-none}" > "${KMSG:-/dev/kmsg}" 2>/dev/null
}
# --- end cpu power ---
# --- power mode (tested by tools/test_power.sh) ---
# The laptop's own power/fan modes (the kernel's platform profile: dell-pc on Dell, thinkpad_acpi, hp-wmi, asus-wmi...), as
# Windows' vendor tools switch them. Google's power HAL sends Battery Saver and its boosts to an Intel "SoC slider" (property
# vendor.powerhal.socslider, run by powertool), which Tiger Lake and older have not: nothing changed on those laptops.
# POWER_MODE in dessert.cfg (hook.sh: ro.dessert.power_mode):
#   auto (default)  follow Battery Saver: quiet while it is on (the slider at "low-power" or "balanced 4/5 ..."), then back to the
#                   profile the laptop had before. Boosts ("performance", app launches) are ignored. Nothing else is touched.
#   quiet | cool | balanced | performance   that profile all the time, after powertool's boot-time default.
#   off             never touch it.
# Each mode falls back along a list when the laptop lacks it. EPP follows (balance_power, balance_performance, performance),
# except with CPU_PERFORMANCE=1. Logs one "dessert-power:" line to the kernel log. PPSYS=, CPUFREQ=, KMSG=, SLIDER= are for tests.
# The profile is read and written only when something has to change: on Dell every access is a firmware call (SMM), and 2 of about 100
# stopped a Latitude 7400 completely for 18 s (2026-12-18). sys.dessert.pp_done says what this boot has already applied.
dessert_pp_dir() { # the platform profile to drive: a dell-pc one, else the first that is not the SoC slider (Google's), else the legacy file
    _pd=
    for _c in "${PPSYS:-/sys}"/class/platform-profile/platform-profile-*; do
        [ -f "$_c/profile" ] || continue
        _cn=$(cat "$_c/name" 2>/dev/null)
        [ "$_cn" = dell-pc ] && { echo "$_c"; return 0; }
        case "$_cn" in *[Ss]lider*|*[Ss][Oo][Cc]*) ;; *) [ -z "$_pd" ] && _pd=$_c ;; esac
    done
    if [ -n "$_pd" ]; then echo "$_pd"; elif [ -f "${PPSYS:-/sys}/firmware/acpi/platform_profile" ]; then echo legacy; fi
}
dessert_pp_get() { if [ "$1" = legacy ]; then cat "${PPSYS:-/sys}/firmware/acpi/platform_profile" 2>/dev/null; else cat "$1/profile" 2>/dev/null; fi; }
dessert_pp_choices() { if [ "$1" = legacy ]; then cat "${PPSYS:-/sys}/firmware/acpi/platform_profile_choices" 2>/dev/null; else cat "$1/choices" 2>/dev/null; fi; }
dessert_pp_set() { if [ "$1" = legacy ]; then echo "$2" > "${PPSYS:-/sys}/firmware/acpi/platform_profile"; else echo "$2" > "$1/profile"; fi; } 2>/dev/null
dessert_pp_mark() { # $1 = what this boot has applied. Not before powertool's boot-time default (vendor.powertool.init=1 starts this again): it can still overwrite it
    [ "$(getprop vendor.powertool.init)" = 1 ] && setprop sys.dessert.pp_done "$1"
} 2>/dev/null
dessert_power_mode() { # $1 = POWER_MODE (default: ro.dessert.power_mode, else auto)
    _pm=${1:-$(getprop ro.dessert.power_mode 2>/dev/null)}; _pm=${_pm:-auto}
    [ "$_pm" = off ] && return 0
    _sl=; _done=$(getprop sys.dessert.pp_done 2>/dev/null)
    if [ "$_pm" = auto ]; then   # nothing to do for a boost, outside Battery Saver, or when Battery Saver is already applied
        _sl=${SLIDER-$(getprop vendor.powerhal.socslider 2>/dev/null)}
        case "$_sl" in
            low-power|"balanced 4"*|"balanced 5"*) [ "$_done" = low ] && return 0 ;;
            performance) return 0 ;;
            *) [ "$(getprop persist.sys.dessert.pp_low 2>/dev/null)" = 1 ] || return 0 ;;
        esac
    elif [ "$_done" = "$_pm" ]; then return 0   # a fixed mode: once per boot
    fi
    _pp=$(dessert_pp_dir)
    [ -n "$_pp" ] || { echo "dessert-power: $_pm: no platform profile on this laptop" > "${KMSG:-/dev/kmsg}" 2>/dev/null; dessert_pp_mark "$_pm"; return 0; }
    _now=$(dessert_pp_get "$_pp"); _ch=" $(dessert_pp_choices "$_pp") "
    _want=$_pm
    if [ "$_pm" = auto ]; then
        # The firmware keeps its profile across restarts: persist.sys.dessert.pp_low=1 says the current one is ours (Battery
        # Saver), and persist.sys.dessert.pp_normal is the one to go back to, even after a shutdown during Battery Saver.
        _low=$(getprop persist.sys.dessert.pp_low 2>/dev/null); _norm=$(getprop persist.sys.dessert.pp_normal 2>/dev/null)
        case "$_sl" in
            low-power|"balanced 4"*|"balanced 5"*)
                [ "$_low" = 1 ] && [ "$_now" = "$(getprop persist.sys.dessert.pp_set 2>/dev/null)" ] && { dessert_pp_mark low; return 0; }   # already done
                [ "$_low" = 1 ] || { setprop persist.sys.dessert.pp_normal "$_now"; setprop persist.sys.dessert.pp_low 1; } 2>/dev/null
                _want=quiet ;;
            *)  if [ "$_low" = 1 ] && [ -n "$_norm" ]; then _want=$_norm; setprop persist.sys.dessert.pp_low 0 2>/dev/null
                else return 0; fi ;;   # not in Battery Saver and nothing to undo: the laptop's own profile stays, EPP stays Google's
        esac
    fi
    case "$_want" in
        quiet) _try="quiet low-power cool balanced" ;;
        cool) _try="cool quiet low-power balanced" ;;
        performance) _try="performance balanced-performance balanced" ;;
        balanced) _try="balanced" ;;
        *) _try=$_want ;;
    esac
    _to=
    for _t in $_try; do case "$_ch" in *" $_t "*) _to=$_t; break ;; esac; done
    if [ -z "$_to" ]; then
        echo "dessert-power: $_pm: none of '$_try' in '$(echo $_ch)', $_now kept" > "${KMSG:-/dev/kmsg}" 2>/dev/null; dessert_pp_mark "$_pm"; return 0
    fi
    [ "$_to" = "$_now" ] || dessert_pp_set "$_pp" "$_to"
    if [ "$_pm" = auto ]; then
        setprop persist.sys.dessert.pp_set "$_to" 2>/dev/null
        case "$_sl" in low-power|"balanced 4"*|"balanced 5"*) dessert_pp_mark low ;; *) dessert_pp_mark normal ;; esac
    else
        dessert_pp_mark "$_pm"
    fi
    _epp=
    if [ "$(getprop ro.dessert.cpu_performance 2>/dev/null)" != 1 ]; then
        case "$_to" in quiet|low-power|cool) _epp=balance_power ;; performance|balanced-performance) _epp=performance ;; *) _epp=balance_performance ;; esac
        for _p in "${CPUFREQ:-/sys/devices/system/cpu/cpufreq}"/policy*; do
            [ -f "$_p/energy_performance_preference" ] && echo "$_epp" > "$_p/energy_performance_preference" 2>/dev/null
        done
    fi
    _nm=legacy; [ "$_pp" = legacy ] || _nm=$(cat "$_pp/name" 2>/dev/null)
    echo "dessert-power: $_pm${_sl:+ (slider '$_sl')}: $_nm $_now -> $(dessert_pp_get "$_pp")${_epp:+, EPP $_epp} (choices: $(echo $_ch))" > "${KMSG:-/dev/kmsg}" 2>/dev/null
}
# Google's powertool writes its "SoC slider" to platform-profile-0, whatever that is: on laptops without Intel's slider it is the
# laptop's own profile (dell-pc, hp-wmi...), so every app launch switched it to performance and back. hook.sh sends the slider here
# instead; powertool runs only when platform-profile-0 really is the slider. POWERTOOL= is for tests.
dessert_soc_slider() { # the slider value, as in vendor.powerhal.socslider
    case "$(cat "${PPSYS:-/sys}/class/platform-profile/platform-profile-0/name" 2>/dev/null)" in
        *[Ss]lider*) "${POWERTOOL:-/vendor/bin/powertool}" set-soc-slider "$@" ;;
        *)  [ "$(getprop sys.dessert.no_slider 2>/dev/null)" = 1 ] && return 0
            setprop sys.dessert.no_slider 1 2>/dev/null
            echo "dessert-power: no Intel SoC slider here: powertool kept off the laptop's own profile" > "${KMSG:-/dev/kmsg}" 2>/dev/null ;;
    esac
}
# --- end power mode ---
# --- touchpad defaults (tested by tools/test_touchpad_defaults.sh) ---
# Two touchpad settings Android leaves off are what laptop users expect: tap dragging (tap, then tap and hold to drag) and a
# click in the bottom-right corner as a right click. Turned on for every user, only while the setting was never set ("null"),
# so a choice made in Settings > Touchpad always stays. Idea from Project Churro (features/touchpad-generic); our own code.
# TOUCHPAD_DEFAULTS=0 in dessert.cfg (hook.sh: ro.dessert.touchpad_defaults=0) leaves Google's defaults. KMSG= is only for tests.
dessert_touchpad_defaults() {
    [ "$(getprop ro.dessert.touchpad_defaults)" = 0 ] && return 0
    _set=
    for _u in $(pm list users 2>/dev/null | sed -n 's/.*UserInfo{\([0-9]*\):.*/\1/p'); do
        for _k in touchpad_tap_dragging touchpad_right_click_zone; do
            [ "$(settings get --user "$_u" system "$_k" 2>/dev/null)" = null ] || continue
            settings put --user "$_u" system "$_k" 1 2>/dev/null && _set="$_set $_u:$_k"
        done
    done
    echo "dessert-touchpad: defaults set:${_set:- none (already set)}" > "${KMSG:-/dev/kmsg}" 2>/dev/null
}
# --- end touchpad defaults ---
# --- radio keys (tested by tools/test_pctool.sh) ---
# A laptop's airplane, Wi-Fi and Bluetooth keys, from dessert-pctool (hook.sh, RADIO_KEYS): the switches Quick Settings uses, so Android's
# state and the radios stay the same. From CapivaOS's wifi/pc-radios.sh (Apache-2.0).
dessert_radio_on() { # wifi_on and bluetooth_on are 1, or 2 for on in airplane mode, while they are on
    case "$(settings get global "$1" 2>/dev/null)" in 1|2) return 0 ;; esac
    return 1
}
dessert_radio_key() { # rfkill | wlan | bluetooth | switch-off | switch-on (a radio slider)
    [ "$(getprop sys.boot_completed)" = 1 ] || return 0
    case "$1" in
        rfkill) if [ "$(cmd connectivity airplane-mode)" = enabled ]; then cmd connectivity airplane-mode disable; else cmd connectivity airplane-mode enable; fi ;;
        switch-off) cmd connectivity airplane-mode enable ;;
        switch-on) cmd connectivity airplane-mode disable ;;
        wlan) if dessert_radio_on wifi_on; then cmd wifi set-wifi-enabled disabled; else cmd wifi set-wifi-enabled enabled; fi ;;
        bluetooth) if dessert_radio_on bluetooth_on; then cmd bluetooth_manager disable; else cmd bluetooth_manager enable; fi ;;
    esac
}
# --- end radio keys ---
if [ "$1" = radio ]; then
    dessert_radio_key "$2"
    exit 0
fi
if [ "$1" = touchpad ]; then
    dessert_touchpad_defaults
    exit 0
fi
if [ "$1" = slider ]; then
    shift
    dessert_soc_slider "$@"
    exit 0
fi
if [ "$1" = mode ]; then
    dessert_power_mode "$2"
    exit 0
fi
# --- non-ASUS OEM bloat & non-working App Cast entries (tested by tools/test_oem_appcast.sh) ---
# Google's lapis image targets an ASUS Googlebook, so MyASUS and AsusRepairGetInfoStub appear on every non-ASUS laptop.
# App Cast ("Cast your phone's apps") cannot pass CDM hardware attestation on non-Google hardware (HANDOFF.md 2026-12-03),
# so hide its taskbar/launcher entries by default (HIDE_APPCAST=0 keeps them) while leaving com.google.ambient.streaming
# enabled for Phone Hub notifications and phone status. DISABLE_PHONEHUB=1 disables com.google.ambient.streaming altogether.
DESSERT_ASUS_BLOAT="com.asus.chromebook.myasus com.asus.chromebook.repairgetinfo"
DESSERT_APPCAST_COMPONENTS="
com.google.ambient.streaming/.multidevicesync.appcast.receiver.launcher.RemoteAppsLauncherActivity
com.google.ambient.streaming/.multidevicesync.appcast.receiver.launcher.AppCastTrampolineActivity
com.google.ambient.streaming/.multidevicesync.appcast.receiver.RemoteAppListActivity
"
dessert_oem_and_appcast() {
    _dv=${DMI_VENDOR:-$(cat "${DMI_VENDOR_FILE:-/sys/class/dmi/id/sys_vendor}" 2>/dev/null)}
    if [ -n "$_dv" ]; then
        case "$_dv" in
            *[Aa][Ss][Uu][Ss]*) ;;
            *)
                for _op in $DESSERT_ASUS_BLOAT; do
                    am force-stop "$_op" 2>/dev/null
                    pm disable-user --user 0 "$_op" 2>/dev/null
                    pm disable-user --user 10 "$_op" 2>/dev/null
                done
                ;;
        esac
    fi
    if [ "$(getprop ro.dessert.disable_phonehub)" = 1 ]; then
        am force-stop com.google.ambient.streaming 2>/dev/null
        pm disable-user --user 0 com.google.ambient.streaming 2>/dev/null
        pm disable-user --user 10 com.google.ambient.streaming 2>/dev/null
    elif [ "$(getprop ro.dessert.hide_appcast)" != 0 ]; then
        for _ac in $DESSERT_APPCAST_COMPONENTS; do
            pm disable --user 10 "$_ac" 2>/dev/null
        done
    fi
}

if [ "$1" = battery-apps ]; then
    dessert_battery_apps
    exit 0
fi
if [ "$1" = oem-appcast ]; then
    dessert_oem_and_appcast
    exit 0
fi
if [ "$1" = cpu ]; then
    dessert_cpu_power "${2:-balanced}"
    exit 0
fi

sleep 4

# CPU governor/EPP: see dessert_cpu_power above. powertool's boot-time exec sets vendor.powertool.init=1 when it is done; wait for it
# (at most 15 s more) so that this is applied after it, not overwritten by it.
_w=0
while [ "$(getprop vendor.powertool.init)" != 1 ] && [ $_w -lt 15 ]; do sleep 1; _w=$((_w + 1)); done
if [ "$(getprop ro.dessert.cpu_performance)" = 1 ]; then
    dessert_cpu_power performance
else
    dessert_cpu_power guard
fi
dessert_touchpad_defaults
dessert_battery_apps

# ==============================================================================
# 1. LOGGING
# ==============================================================================
# Left out on purpose (2026-11-25, first time this script is shipped; it had never run on hardware): forcing the
# performance governor/EPP on every machine (battery, heat; now only in software rendering, dessert_cpu_power above), USB autosuspend off, rewriting every cpuset to all CPUs, and
# "stop touchpad-inhibitor" (hook.sh: it must keep running, it inhibits the touchpad when the keyboard is folded).
# Suppress drmhwc 60 FPS gamma log spam that causes SurfaceFlinger frame pacing jitter
setprop log.tag.drmhwc WARN
setprop persist.log.tag.drmhwc WARN

# ==============================================================================
# 2. DISABLE WINDOW BLURS & STREAMLINE ANIMATIONS
# ==============================================================================
# Only while the CPU composites (hook.sh sets ro.dessert.software_rendering=1 then). With a hardware GPU the animations and blur stay at
# Google's defaults: forcing them off on every boot (builds from 2026-11-04) made the UI look broken and overrode the user's settings.
if [ "$(getprop ro.dessert.software_rendering)" = 1 ]; then
    settings put global disable_window_blurs 1 2>/dev/null
    cmd window disable-blur 1 2>/dev/null
    setprop persist.sys.sf.disable_blurs 1 2>/dev/null
    settings put global window_animation_scale 0 2>/dev/null
    settings put global transition_animation_scale 0 2>/dev/null
    settings put global animator_duration_scale 0 2>/dev/null
elif [ "$(getprop persist.dessert.anim_restored)" != 1 ]; then
    # One-time repair for installs that already got the values above written into /data by the 2026-11-04 builds.
    settings put global disable_window_blurs 0 2>/dev/null
    cmd window disable-blur 0 2>/dev/null
    setprop persist.sys.sf.disable_blurs 0 2>/dev/null
    settings put global window_animation_scale 1 2>/dev/null
    settings put global transition_animation_scale 1 2>/dev/null
    settings put global animator_duration_scale 1 2>/dev/null
    setprop persist.dessert.anim_restored 1 2>/dev/null
fi

# ==============================================================================
# 3. SWAP: left alone. Google's zram swap and vm sysctls stay; turning zram off would mean more lmkd kills on 8 GB.
# ==============================================================================

# ==============================================================================
# 4. OPTIMIZE HEADLESS USER 0 (Frees 2.5 - 3.0 GB of RAM)
# User 0 is headless (system only); User 10 is the interactive human user.
# Disable duplicate client apps & Google services in User 0 ONLY.
# User 10 remains 100% untouched so the user can run all apps normally.
# NOT TalkBack: dessert_talkback (ACCESSIBILITY=talkback) turns it on in user 0 too.
# NOT com.android.vending: Play Store in user 10 binds its MultiUserCoordinatorService in user 0 before every download, and with
# the user-0 copy disabled every update and "system services" update stayed "Pending" (HANDOFF.md 2026-11-17).
# ==============================================================================
# Installs that ran this script from 2026-11-04 on keep the user-0 disable in /data, so undo it (no-op when already enabled).
pm enable --user 0 com.android.vending >/dev/null 2>&1
USER0_BLOAT="
com.google.android.apps.messaging
com.google.android.apps.photos
com.google.android.youtube
com.google.android.keep
com.google.android.apps.recorder
com.google.android.apps.bard
com.google.android.retaildemo
com.google.android.federatedcompute
com.google.android.ondevicepersonalization.services
com.google.android.aicore
com.google.android.googlequicksearchbox
com.android.chrome
"
for pkg in $USER0_BLOAT; do
    am force-stop --user 0 "$pkg" 2>/dev/null
    pm disable-user --user 0 "$pkg" 2>/dev/null
done

# ==============================================================================
# 5. DISABLE GLOBAL SYSTEM BLOATWARE & TELEMETRY (For All Users)
# Things that serve zero purpose on a laptop PC (retail demo, telemetry trackers)
# ==============================================================================
GLOBAL_BLOAT="
com.google.android.retaildemo
com.google.android.federatedcompute
com.google.android.ondevicepersonalization.services
com.google.android.snapshotservice
com.android.simappdialog
com.android.emergency
com.android.eyedropper
"
for pkg in $GLOBAL_BLOAT; do
    am force-stop "$pkg" 2>/dev/null
    pm disable-user --user 10 "$pkg" 2>/dev/null
done

# ==============================================================================
# 6. SUPPORT USER BACKGROUND PROCESSES & MULTITASKING (User 10)
# ==============================================================================
setprop persist.sys.max_cached_processes 64
setprop ro.sys.fw.bg_apps_limit 64
setprop sys.use_fifo_ui 1

dessert_oem_and_appcast
if [ "$(getprop ro.dessert.disable_phonehub)" != 1 ]; then
    pm grant --user 10 com.google.ambient.streaming android.permission.ACCESS_LOCAL_NETWORK 2>/dev/null
fi

sync
