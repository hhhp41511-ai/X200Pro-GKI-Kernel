#!/usr/bin/env bash
# Apply vivo X200 Pro (PD2405 / MT6991) custom GKI 2.0 features onto pure AOSP android15-6.6.
# Preserves Google GKI KMI ABI CRCs so vivo & MediaTek closed-source .ko drivers load with 0 drift.
set -euo pipefail

REPO_ROOT="${GITHUB_WORKSPACE}"
KERNEL_ROOT="${REPO_ROOT}/kernel"
COMMON_DIR="${KERNEL_ROOT}/common"
FRAG_NAME="x200pro_defconfig.fragment"
FRAG_PATH="${COMMON_DIR}/${FRAG_NAME}"

ENABLE_SUSFS="${ENABLE_SUSFS:-true}"
ENABLE_BBG="${ENABLE_BBG:-true}"
BBG_COMMIT="${BBG_COMMIT:-48d9fdea643bcb41d204541400e9d8656b97a54f}"
ENABLE_UNICODE_FIX="${ENABLE_UNICODE_FIX:-true}"
# Disabled by default on vivo X200 Pro: fp_dispatch_event.ko owns Netlink protocol 29.
ENABLE_NOMOUNT="${ENABLE_NOMOUNT:-false}"
ENABLE_KPM="${ENABLE_KPM:-false}"
ZRAM_MODE="${ZRAM_MODE:-disabled}"
ENABLE_SCHED_OPT="${ENABLE_SCHED_OPT:-true}"
ENABLE_NET_OPT="${ENABLE_NET_OPT:-true}"
CUSTOM_LOCALVERSION="${CUSTOM_LOCALVERSION:--X200Pro-Nova-4k}"
SUKISU_COMMIT="${SUKISU_COMMIT:-4bec532dd447e2852aa8932afa768255350c103a}"
SUSFS_COMMIT="${SUSFS_COMMIT:-}"

retry() {
  local n=0
  until [[ "${n}" -ge 5 ]]; do
    "$@" && return 0
    n=$((n+1))
    echo "[!] retry ${n}/5 failed for: $*" >&2
    sleep 5
  done
  return 1
}

append_frag() {
  local src="$1" label="$2"
  (
    cd "${COMMON_DIR}"
    python3 "${REPO_ROOT}/scripts/append_fragment.py" "${src}" \
      --dest "${FRAG_NAME}" --label "${label}"
  )
}

: > "${FRAG_PATH}"

# ==============================================================================
# 0. Base GKI Build Fixes (GLIBC >= 2.38, EROFS LZ4 +65 margin, Unicode fix)
# ==============================================================================
echo "::group::0. Base GKI Fixes & Baseline Fragment"
cd "${COMMON_DIR}"

GLIBC_VERSION="$(ldd --version 2>/dev/null | head -n 1 | awk '{print $NF}')"
if [[ "$(printf '%s\n' "2.38" "${GLIBC_VERSION}" | sort -V | head -n 1)" == "2.38" ]]; then
  if grep -q '\$(Q)\$(MAKE) -C \$(SUBCMD_SRC) OUTPUT=\$(abspath \$(dir \$@))\/ \$(abspath \$@)' tools/bpf/resolve_btfids/Makefile; then
    sed -i '/\$(Q)\$(MAKE) -C \$(SUBCMD_SRC) OUTPUT=\$(abspath \$(dir \$@))\/ \$(abspath \$@)/s//$(Q)$(MAKE) -C $(SUBCMD_SRC) EXTRA_CFLAGS="$(CFLAGS)" OUTPUT=$(abspath $(dir $@))\/ $(abspath $@)/' tools/bpf/resolve_btfids/Makefile
    echo "[+] Applied GLIBC >= 2.38 EXTRA_CFLAGS fix to tools/bpf/resolve_btfids/Makefile"
  fi
fi

python3 "${REPO_ROOT}/scripts/patch_erofs_lz4_margin.py" "${COMMON_DIR}"

if [[ "${ENABLE_UNICODE_FIX}" == "true" ]]; then
  UNI_PATCH="${REPO_ROOT}/patches/perf/unicode_bypass_fix_6.1+.patch"
  test -f "${UNI_PATCH}" || { echo "::error::Missing ${UNI_PATCH}"; exit 1; }
  if patch -p1 -F3 --forward --dry-run < "${UNI_PATCH}" >/dev/null 2>&1; then
    patch -p1 -F3 --forward < "${UNI_PATCH}"
    echo "[+] Applied unicode_bypass_fix_6.1+.patch"
  elif patch -p1 -F3 --reverse --dry-run < "${UNI_PATCH}" >/dev/null 2>&1; then
    echo "[i] unicode_bypass_fix_6.1+.patch already applied"
  else
    echo "::error::unicode_bypass_fix_6.1+.patch failed to apply to fs/unicode/utf8-norm.c"
    exit 1
  fi
  grep -qF 'if (*LEAF_STR(leaf) == '\''\0'\'')' fs/unicode/utf8-norm.c || {
    echo "::error::Unicode zero-width decomposition guard missing from fs/unicode/utf8-norm.c"
    exit 1
  }
  echo "[+] Verified Unicode zero-width character fix in fs/unicode/utf8-norm.c"
  [[ -n "${GITHUB_ENV:-}" ]] && echo "UNICODE_FIX_APPLIED=true" >> "${GITHUB_ENV}"
else
  echo "[-] Unicode zero-width character fix disabled by workflow input."
  [[ -n "${GITHUB_ENV:-}" ]] && echo "UNICODE_FIX_APPLIED=false" >> "${GITHUB_ENV}"
fi

append_frag "${REPO_ROOT}/configs/base.fragment" "base"
echo "::endgroup::"

# ==============================================================================
# 1. Root Core: SukiSU-Ultra (builtin branch -> native com.sukisu.nova + KPM)
# ==============================================================================
echo "::group::1. Integrate SukiSU-Nova / SukiSU-Ultra (builtin)"
cd "${KERNEL_ROOT}"
rm -rf SukiSU-Ultra common/drivers/kernelsu

retry git clone --no-checkout https://github.com/SukiSU-Ultra/SukiSU-Ultra.git SukiSU-Ultra
retry git -C SukiSU-Ultra fetch --depth=1 origin "${SUKISU_COMMIT}"
git -C SukiSU-Ultra checkout --detach "${SUKISU_COMMIT}"
git -C SukiSU-Ultra fetch --unshallow --tags origin 2>/dev/null || true

ACTUAL_KSU_SHA="$(git -C SukiSU-Ultra rev-parse HEAD)"
KSU_COUNT="$(git -C SukiSU-Ultra rev-list --count HEAD 2>/dev/null || echo 5200)"
KSU_VER="$((30000 + KSU_COUNT - 4001))"
if [[ "${KSU_VER}" -lt 30000 ]]; then
  KSU_VER="$((30000 + KSU_COUNT))"
fi
KSU_TAG="$(git -C SukiSU-Ultra describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || echo 3.2.0)"
KSU_FULL="v${KSU_TAG}-${ACTUAL_KSU_SHA:0:8}-Nova@SukiSU"

# Trim trusted manager certificates strictly to SukiSU's official signing key (0x35c / 947ae944...)
python3 "${REPO_ROOT}/scripts/trim_sukisu_managers.py" "${KERNEL_ROOT}/SukiSU-Ultra"

# Make SukiSU version deterministic for Kleaf hermetic sandbox (no curl/git unshallow inside Bazel!)
KSU_MK="${KERNEL_ROOT}/SukiSU-Ultra/kernel/Makefile"
if [[ -f "${KSU_MK}" ]]; then
  sed -i '/fetch --unshallow/d' "${KSU_MK}"
  sed -i "s|^KSU_GITHUB_VER.*|KSU_GITHUB_VER := ${KSU_TAG}|" "${KSU_MK}"
  sed -i "s|^GITHUB_COMMITS.*|GITHUB_COMMITS :=|" "${KSU_MK}"
  sed -i "s|^KSU_VERSION[[:space:]]*:=.*|KSU_VERSION := ${KSU_VER}|" "${KSU_MK}"
  sed -i "s|^KSU_VERSION_FULL[[:space:]]*:=.*|KSU_VERSION_FULL := ${KSU_FULL}|" "${KSU_MK}"
fi

ln -s "../../SukiSU-Ultra/kernel" "${COMMON_DIR}/drivers/kernelsu"
grep -q 'obj-$(CONFIG_KSU) += kernelsu/' "${COMMON_DIR}/drivers/Makefile" || \
  printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "${COMMON_DIR}/drivers/Makefile"
grep -q 'source "drivers/kernelsu/Kconfig"' "${COMMON_DIR}/drivers/Kconfig" || \
  sed -i '/endmenu/i source "drivers/kernelsu/Kconfig"' "${COMMON_DIR}/drivers/Kconfig"

append_frag "${REPO_ROOT}/configs/sukisu.fragment" "sukisu"
if [[ "${ENABLE_KPM}" == "true" ]]; then
  printf 'CONFIG_KPM=y\n' | (cd "${COMMON_DIR}" && python3 "${REPO_ROOT}/scripts/append_fragment.py" - --dest "${FRAG_NAME}" --label "kpm-on")
else
  printf '# CONFIG_KPM is not set\n' | (cd "${COMMON_DIR}" && python3 "${REPO_ROOT}/scripts/append_fragment.py" - --dest "${FRAG_NAME}" --label "kpm-off")
fi

echo "[+] SukiSU integrated: version=${KSU_VER} (${KSU_FULL}), KPM=${ENABLE_KPM}"
[[ -n "${GITHUB_ENV:-}" ]] && {
  echo "KSU_VER=${KSU_VER}"
  echo "KSU_FULL=${KSU_FULL}"
  echo "KSU_COMMIT_USED=${ACTUAL_KSU_SHA}"
} >> "${GITHUB_ENV}"
echo "::endgroup::"

# ==============================================================================
# 2. SUSFS Stealth Subsystem (gitlab.com/simonpunk/susfs4ksu)
# ==============================================================================
echo "::group::2. SUSFS Integration (ENABLE_SUSFS=${ENABLE_SUSFS})"
if [[ "${ENABLE_SUSFS}" == "true" ]]; then
  cd "${REPO_ROOT}"
  rm -rf susfs4ksu
  retry git clone https://gitlab.com/simonpunk/susfs4ksu.git -b "gki-android15-6.6" susfs4ksu
  if [[ -n "${SUSFS_COMMIT}" ]]; then
    git -C susfs4ksu checkout --detach "${SUSFS_COMMIT}"
  fi
  SUSFS_SHA="$(git -C susfs4ksu rev-parse HEAD)"

  cp susfs4ksu/kernel_patches/fs/* "${COMMON_DIR}/fs/"
  cp susfs4ksu/kernel_patches/include/linux/* "${COMMON_DIR}/include/linux/"
  cp susfs4ksu/kernel_patches/50_add_susfs_in_gki-android15-6.6.patch "${COMMON_DIR}/"

  cd "${COMMON_DIR}"
  python3 "${REPO_ROOT}/scripts/susfs_guard_priority_helpers.py" fs/susfs.c

  if [[ "${SUBLEVEL:-89}" -le 92 ]]; then
    if ! grep -qxF '#include <linux/dma-buf.h>' fs/proc/base.c; then
      sed -i '/^#include <linux\/cpufreq_times.h>$/a #include <linux/dma-buf.h>' fs/proc/base.c
    fi
  fi
  if [[ "${SUBLEVEL:-89}" -le 57 ]]; then
    if ! grep -qxF '#include <linux/zswap.h>' mm/memory.c; then
      sed -i '/^#include <linux\/sched\/sysctl.h>$/a #include <linux/zswap.h>' mm/memory.c
    fi
  fi

  python3 "${REPO_ROOT}/scripts/susfs_restore_context.py" \
    "50_add_susfs_in_gki-android15-6.6.patch" "${COMMON_DIR}"

  patch -p1 < 50_add_susfs_in_gki-android15-6.6.patch
  rm -f 50_add_susfs_in_gki-android15-6.6.patch

  REJS="$(find . -name '*.rej' || true)"
  if [[ -n "${REJS}" ]]; then
    echo "::error::SUSFS left unexpected patch rejects: ${REJS}"
    exit 1
  fi

  python3 "${REPO_ROOT}/scripts/susfs_fdinfo_fanotify_arity.py" "${COMMON_DIR}"
  python3 "${REPO_ROOT}/scripts/susfs_fix_stealth_leaks.py" "${COMMON_DIR}"

  if grep -q 'VMA_PAD_START(' fs/proc/task_mmu.c && \
     ! grep -qE '#include <linux/pgsize_migration(_inline)?\.h>|define VMA_PAD_START' fs/proc/task_mmu.c; then
    sed -i '1a #ifndef VMA_PAD_START\n#define VMA_PAD_START(vma) ((vma)->vm_end)\n#endif' fs/proc/task_mmu.c
  fi

  SUSFS_VER="$(grep '#define SUSFS_VERSION' include/linux/susfs.h | awk -F'"' '{print $2}')"
  append_frag "${REPO_ROOT}/configs/susfs.fragment" "susfs"
  echo "[+] SUSFS ${SUSFS_VER} (${SUSFS_SHA:0:12}) applied cleanly."
  [[ -n "${GITHUB_ENV:-}" ]] && {
    echo "SUSFS_VER=${SUSFS_VER}"
    echo "SUSFS_COMMIT_USED=${SUSFS_SHA}"
  } >> "${GITHUB_ENV}"
else
  printf '# CONFIG_KSU_SUSFS is not set\n' | (cd "${COMMON_DIR}" && python3 "${REPO_ROOT}/scripts/append_fragment.py" - --dest "${FRAG_NAME}" --label "susfs-off")
  echo "[-] SUSFS disabled by workflow input."
fi

# Fix 6.6+ clang -Wpointer-bool-conversion in SukiSU selinux_hide.c regardless of SUSFS toggle
while IFS= read -r -d '' f; do
  if grep -q "extern void security_dump_masked_av_fn" "${f}"; then
    sed -i 's/if (security_dump_masked_av_fn)/if (\&security_dump_masked_av_fn != NULL)/g' "${f}"
    sed -i 's/if (context_struct_compute_av_fn)/if (\&context_struct_compute_av_fn != NULL)/g' "${f}"
  elif grep -q "if (security_dump_masked_av_fn)" "${f}"; then
    sed -i 's/if (security_dump_masked_av_fn)/if (security_dump_masked_av_fn != NULL)/g' "${f}"
    sed -i 's/if (context_struct_compute_av_fn)/if (context_struct_compute_av_fn != NULL)/g' "${f}"
  fi
done < <(find "${KERNEL_ROOT}/SukiSU-Ultra" -name selinux_hide.c -print0 2>/dev/null || true)
echo "::endgroup::"

# ==============================================================================
# 2b. Baseband Guard (BBG LSM: protects MTK nvram/nvdata/protect1/protect2)
# ==============================================================================
echo "::group::2b. Baseband Guard (ENABLE_BBG=${ENABLE_BBG})"
if [[ "${ENABLE_BBG}" == "true" ]]; then
  cd "${KERNEL_ROOT}"
  rm -rf Baseband-guard
  retry git clone https://github.com/vc-teahouse/Baseband-guard.git Baseband-guard
  git -C Baseband-guard checkout --detach "${BBG_COMMIT}"
  bash Baseband-guard/setup.sh "${BBG_COMMIT}" || echo "[!] BBG setup.sh exited $?; verifying wiring..."

  test -e "${COMMON_DIR}/security/baseband-guard/Kconfig" || {
    echo "::error::BBG Kconfig missing after setup.sh"
    exit 1
  }
  grep -q 'baseband-guard' "${COMMON_DIR}/security/Makefile" || {
    echo "::error::BBG missing from security/Makefile"
    exit 1
  }
  grep -q 'baseband-guard' "${COMMON_DIR}/security/Kconfig" || {
    echo "::error::BBG missing from security/Kconfig"
    exit 1
  }

  sed -i '/^config LSM$/,/^help$/{ /^[[:space:]]*default/ { /baseband_guard/! s/selinux/selinux,baseband_guard/ } }' "${COMMON_DIR}/security/Kconfig"
  grep -q 'baseband_guard' "${COMMON_DIR}/security/Kconfig" || {
    echo "::error::baseband_guard missing from config LSM"
    exit 1
  }

  append_frag "${REPO_ROOT}/configs/bbg.fragment" "bbg"
  echo "[+] Baseband Guard (${BBG_COMMIT:0:12}) wired into security/baseband-guard and config LSM."
  [[ -n "${GITHUB_ENV:-}" ]] && echo "BBG_COMMIT_USED=${BBG_COMMIT:0:12}" >> "${GITHUB_ENV}"
else
  echo "[-] Baseband Guard disabled by workflow input."
  [[ -n "${GITHUB_ENV:-}" ]] && echo "BBG_COMMIT_USED=off" >> "${GITHUB_ENV}"
fi
echo "::endgroup::"

# ==============================================================================
# 3. NoMount Hookless VFS Redirection & Cloaking (CONFIG_NOMOUNT=y)
# ==============================================================================
echo "::group::3. NoMount Hookless Engine (ENABLE_NOMOUNT=${ENABLE_NOMOUNT})"
if [[ "${ENABLE_NOMOUNT}" == "true" ]]; then
  python3 "${REPO_ROOT}/scripts/integrate_nomount_hookless.py" \
    "${COMMON_DIR}" "${REPO_ROOT}/patches/nomount"
  append_frag "${REPO_ROOT}/configs/nomount.fragment" "nomount"
  echo "[+] NoMount hookless VFS subsystem integrated."
else
  echo "[-] NoMount disabled by workflow input."
fi
echo "::endgroup::"

# ==============================================================================
# 4. ZRAM Enhanced Algorithms (optional; disabled = stock GKI/vivo ZRAM+zcache, MGLRU off)
# ==============================================================================
echo "::group::4. ZRAM Optimization (ZRAM_MODE=${ZRAM_MODE})"
cd "${COMMON_DIR}"
if [[ "${ZRAM_MODE}" == "builtin_lz4kd" ]]; then
  if patch -p1 -F3 --forward --dry-run < "${REPO_ROOT}/patches/zram/0001-lz4-Update-to-version-1.9.4.patch" >/dev/null 2>&1; then
    patch -p1 -F3 --forward < "${REPO_ROOT}/patches/zram/0001-lz4-Update-to-version-1.9.4.patch"
    echo "[+] Upgraded in-kernel LZ4 implementation to v1.9.4"
  else
    echo "[i] LZ4 1.9.4 patch skipped (already merged or diverged on this sublevel)"
  fi

  cp -r "${REPO_ROOT}/patches/zram/lz4k/crypto/"* "${COMMON_DIR}/crypto/"
  cp -r "${REPO_ROOT}/patches/zram/lz4k/include/"* "${COMMON_DIR}/include/"
  cp -r "${REPO_ROOT}/patches/zram/lz4k/lib/"* "${COMMON_DIR}/lib/"

  patch -p1 --ignore-whitespace -F3 --forward < "${REPO_ROOT}/patches/zram/lz4kd.patch"
  find . -name '*.orig' -delete
  if find . -name '*.rej' -print -quit | grep -q .; then
    echo "::error::ZRAM lz4kd.patch left rejects:"
    find . -name '*.rej' -exec head -n 60 {} +
    exit 1
  fi

  # Remove zram.ko and zsmalloc.ko from Kleaf module_outs because they are now built-in (=y)
  sed -i '/"drivers\/block\/zram\/zram\.ko",/d' "${COMMON_DIR}/modules.bzl"
  sed -i '/"mm\/zsmalloc\.ko",/d' "${COMMON_DIR}/modules.bzl"

  append_frag "${REPO_ROOT}/configs/zram_builtin.fragment" "zram-builtin-lz4kd"
  echo "[+] Built-in ZRAM enabled (default: lz4kd; available: lzo lzo-rle lz4 lz4hc lz4k lz4kd deflate 842 zstd; MGLRU disabled)"
elif [[ "${ZRAM_MODE}" == "module_compatible" ]]; then
  append_frag "${REPO_ROOT}/configs/zram_module.fragment" "zram-module-compat"
  echo "[+] GKI module-compatible ZRAM mode enabled (extra Crypto backends; MGLRU disabled)"
else
  echo "[-] Stock GKI/vivo ZRAM+zcache strategy kept (ZRAM_MODE=${ZRAM_MODE}, MGLRU disabled)."
fi
echo "::endgroup::"

# ==============================================================================
# 5. Scheduler & Smoothness (Zero-KMI-Drift BORE + ADIOS I/O + Perf Patches)
# ==============================================================================
echo "::group::5. Scheduler & Performance (ENABLE_SCHED_OPT=${ENABLE_SCHED_OPT})"
cd "${COMMON_DIR}"
if [[ "${ENABLE_SCHED_OPT}" == "true" ]]; then
  # 5a. BORE Scheduler (zero KMI CRC drift on android15-6.6)
  sed -i 's/750000ULL/700000ULL/g; s/0\.75 msec/0.70 msec/g' kernel/sched/fair.c
  patch -p1 --ignore-whitespace -F3 < "${REPO_ROOT}/patches/sched/bore_6.6.patch"
  find . -name '*.orig' -delete
  if find . -name '*.rej' -print -quit | grep -q .; then
    echo "::error::BORE patch rejected hunks on android15-6.6"
    find . -name '*.rej' -exec cat {} +
    exit 1
  fi

  if grep -q 'u64 slice = normalized_sysctl_sched_base_slice;' kernel/sched/fair.c; then
    sed -i -E 's/^([[:space:]]*)u64 slice = normalized_sysctl_sched_base_slice;/\1u64 slice = sysctl_sched_base_slice;/' kernel/sched/fair.c
  fi

  if ! awk '/util_est_dequeue\(&rq->cfs, p\);/{getline; if ($0 ~ /^#ifdef CONFIG_SCHED_BORE/) f=1} END{exit !f}' kernel/sched/fair.c; then
    awk '
      /util_est_dequeue\(&rq->cfs, p\);/ && !ins {
        print
        print "#ifdef CONFIG_SCHED_BORE"
        print "\tif (task_sleep) {"
        print "\t\tcfs_rq = cfs_rq_of(se);"
        print "\t\tif (cfs_rq->curr == se)"
        print "\t\t\tupdate_curr(cfs_rq);"
        print "\t\trestart_burst(se);"
        print "\t}"
        print "#endif // CONFIG_SCHED_BORE"
        ins=1; next
      }
      {print}' kernel/sched/fair.c > kernel/sched/fair.c.new && mv kernel/sched/fair.c.new kernel/sched/fair.c
  fi

  if ! grep -q 'sched_bore_init();' kernel/sched/core.c; then
    awk '
      /^[[:space:]]*wait_bit_init\(\);/ && !ins {
        print "#ifdef CONFIG_SCHED_BORE"
        print "\tsched_bore_init();"
        print "#endif // CONFIG_SCHED_BORE"
        print ""
        ins=1
      }
      {print}' kernel/sched/core.c > kernel/sched/core.c.new && mv kernel/sched/core.c.new kernel/sched/core.c
  fi

  python3 "${REPO_ROOT}/scripts/verify_bore_66.py" "${COMMON_DIR}"
  echo "[+] BORE CPU Scheduler applied and all 17 hook sites + KABI slots verified."

  # 5b. ADIOS UFS 4.0 Block I/O Scheduler (zero KMI CRC drift)
  patch -p1 --ignore-whitespace -F3 < "${REPO_ROOT}/patches/sched/adios_ioscheduler_6.6.patch"
  find . -name '*.orig' -delete
  if find . -name '*.rej' -print -quit | grep -q .; then
    echo "::error::ADIOS I/O scheduler patch left rejects"
    find . -name '*.rej' -exec cat {} +
    exit 1
  fi
  test -f block/adios.c || { echo "::error::block/adios.c missing after ADIOS patch"; exit 1; }
  echo "[+] ADIOS Block I/O Scheduler applied."

  # 5c. KMI-safe VM, F2FS, Wakeup & Low-Latency micro-optimizations
  PERF_LIST=(
    optimized_mem_operations.patch
    clear_page_16bytes_align.patch
    mem_opt_prefetch.patch
    reduce_cache_pressure.patch
    minimise_wakeup_time.patch
    disable_cache_hot_buddy.patch
    int_sqrt.patch
    reduce_gc_thread_sleep_time.patch
    f2fs_reduce_congestion.patch
    f2fs_enlarge_min_fsync_blocks.patch
    increase_ext4_default_commit_age.patch
    increase_sk_mem_packets.patch
    reduce_freeze_timeout.patch
    silence_irq_cpu_logspam.patch
    silence_system_logspam.patch
  )
  for p in "${PERF_LIST[@]}"; do
    pf="${REPO_ROOT}/patches/perf/${p}"
    if [[ "${p}" == "clear_page_16bytes_align.patch" ]]; then
      if sed -e 's/SYM_FUNC_START_PI(clear_page)/SYM_FUNC_START_PI(__pi_clear_page)/' "${pf}" | patch -p1 -F3 --forward --dry-run >/dev/null 2>&1; then
        sed -e 's/SYM_FUNC_START_PI(clear_page)/SYM_FUNC_START_PI(__pi_clear_page)/' "${pf}" | patch -p1 -F3 --forward
        echo "  [+] applied ${p} (__pi_clear_page)"
      fi
    elif patch -p1 -F3 --forward --dry-run < "${pf}" >/dev/null 2>&1; then
      patch -p1 -F3 --forward < "${pf}"
      echo "  [+] applied ${p}"
    else
      echo "  [i] skipped ${p} (already upstreamed or context shifted)"
    fi
  done

  if grep -q "^void pm_system_wakeup(void)" drivers/base/power/wakeup.c; then
    if sed -n '/^void pm_system_wakeup(void)/,/^}/p' drivers/base/power/wakeup.c | grep -q 'suspend_abort_fs_sync();'; then
      sed -i '/^void pm_system_wakeup(void)/,/^}/{ /suspend_abort_fs_sync();/d }' drivers/base/power/wakeup.c
    fi
  fi
  if patch -p1 -F3 --forward --dry-run < "${REPO_ROOT}/patches/perf/avoid_extra_s2idle_wake_attempts.patch" >/dev/null 2>&1; then
    patch -p1 -F3 --forward < "${REPO_ROOT}/patches/perf/avoid_extra_s2idle_wake_attempts.patch"
    echo "  [+] applied avoid_extra_s2idle_wake_attempts.patch"
  fi
  find . -name '*.orig' -delete

  append_frag "${REPO_ROOT}/configs/sched.fragment" "sched-bore-adios"
else
  echo "[-] Scheduler & performance patches skipped."
fi
echo "::endgroup::"

# ==============================================================================
# 6. Networking Stack (BBRv3 + BBR + FQ/CAKE + IP_SET + WireGuard, Default CUBIC!)
# ==============================================================================
echo "::group::6. Networking Stack (ENABLE_NET_OPT=${ENABLE_NET_OPT})"
cd "${COMMON_DIR}"
if [[ "${ENABLE_NET_OPT}" == "true" ]]; then
  BBR3_BASE="${REPO_ROOT}/patches/bbrv3/0001-net-tcp-backport-BBRv3-to-android15-6.6.patch"
  BBR3_OWN="${REPO_ROOT}/patches/bbrv3/0003-net-tcp-bbr3-own-the-private-ctx-per-socket-5.10-6.6.patch"

  if patch -p1 -F0 --forward --dry-run < "${BBR3_BASE}" >/dev/null 2>&1; then
    patch -p1 -F0 --forward < "${BBR3_BASE}"
  else
    patch -p1 --ignore-whitespace -F3 --forward < "${BBR3_BASE}"
  fi
  patch -p1 --ignore-whitespace -F3 --forward < "${BBR3_OWN}"

  if patch -p1 -F3 --forward --dry-run < "${REPO_ROOT}/patches/bbrv3/IPv6_NAT_FIX.patch" >/dev/null 2>&1; then
    patch -p1 -F3 --forward < "${REPO_ROOT}/patches/bbrv3/IPv6_NAT_FIX.patch"
  fi
  find . -name '*.orig' -delete
  if find . -name '*.rej' -print -quit | grep -q .; then
    echo "::error::Networking / BBRv3 patches left rejects"
    find . -name '*.rej' -exec cat {} +
    exit 1
  fi

  append_frag "${REPO_ROOT}/configs/net_cubic_bbr3.fragment" "net-cubic-bbr3"
  echo "[+] BBRv3 + BBR + FQ/CAKE + WireGuard + IP_SET integrated (Default TCP CC strictly locked to CUBIC)."
else
  echo "[-] Networking patches skipped."
fi
echo "::endgroup::"

# ==============================================================================
# 7. Prune Defconfig Fragment, Remove GKI Protected Exports, Preserve KMI -8
# ==============================================================================
echo "::group::7. Finalize Kleaf Config, Protected Exports & KMI Localversion"
cd "${COMMON_DIR}"

# Prune any symbol not declared in this sublevel's Kconfig tree so Kleaf fragment check never trips
python3 "${REPO_ROOT}/scripts/append_fragment.py" --prune --dest "${FRAG_NAME}"
echo "=== Final ${FRAG_NAME} ($(wc -l < "${FRAG_NAME}") symbols) ==="
cat "${FRAG_NAME}"

# Ensure BUILD.bazel exports our custom defconfig fragment target
if ! grep -q "${FRAG_NAME}" BUILD.bazel; then
  printf '\nexports_files(["%s"])\n' "${FRAG_NAME}" >> BUILD.bazel
fi

# Remove ABI protected exports so vivo's stock /system_dlkm & /vendor_dlkm modules never fail with -EACCES
rm -rf android/abi_gki_protected_exports_*
perl -pi -e 's/^\s*"protected_exports_list"\s*:\s*"android\/abi_gki_protected_exports_aarch64",\s*$//;' BUILD.bazel
perl -pi -e 's/^\s*protected_module_names_list\s*=\s*":[A-Za-z0-9_]*_protected_module_names",\s*$//;' BUILD.bazel
sed -i 's/^protected_modules = \[.*\]/protected_modules = []/' modules.bzl
if grep -q 'def get_gki_protected_modules_list' modules.bzl; then
  python3 - modules.bzl <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
s = re.sub(
    r"def get_gki_protected_modules_list\([^\)]*\):\n(?:    .*\n)+",
    "def get_gki_protected_modules_list(arch = None):\n    return []\n",
    s,
    count=1,
)
p.write_text(s, encoding="utf-8")
PY
fi

# Preserve mandatory KMI generation (-8 on android15-6.6) so vivo/MTK vendor .ko vermagic matches
KMI_GEN="$(grep -h '^KMI_GENERATION=' build.config.common build.config.constants 2>/dev/null | head -n 1 | cut -d= -f2 || echo 8)"
[[ -z "${KMI_GEN}" ]] && KMI_GEN="8"
LOCAL_TAG="${CUSTOM_LOCALVERSION}"
if [[ -n "${LOCAL_TAG}" && "${LOCAL_TAG}" != *-4k ]]; then
  LOCAL_TAG="${LOCAL_TAG}-4k"
fi
if [[ -n "${LOCAL_TAG}" ]]; then
  if grep -q 'scm_version}"' scripts/setlocalversion; then
    sed -i '$d' scripts/setlocalversion
    echo "echo \"${KERNEL_VERSION}.${SUBLEVEL}-${ANDROID_VERSION}-${KMI_GEN}${LOCAL_TAG}\"" >> scripts/setlocalversion
  else
    sed -i '$d' scripts/setlocalversion
    echo "echo \"${LOCAL_TAG}\"" >> scripts/setlocalversion
  fi
  chmod +x scripts/setlocalversion
fi
[[ -n "${GITHUB_ENV:-}" ]] && echo "KMI_GEN=${KMI_GEN}" >> "${GITHUB_ENV}"

# Clean -dirty / -maybe-dirty stamps and commit inside common/ for clean Kleaf SCM stamp
sed -i "/stable_scmversion_cmd/s/-maybe-dirty//g" "${KERNEL_ROOT}/build/kernel/kleaf/impl/stamp.bzl" 2>/dev/null || true
sed -i 's/-dirty//' scripts/setlocalversion

if [[ -f build.config.gki.aarch64 ]] && ! grep -q 'no longer used by the GKI to build' build.config.gki.aarch64; then
  printf '\nexport SOURCE_DATE_EPOCH=%q\nexport KBUILD_BUILD_TIMESTAMP=%q\n' \
    "${SOURCE_DATE_EPOCH:-0}" "${KBUILD_BUILD_TIMESTAMP:-@0}" >> build.config.gki.aarch64
fi

git add -A
git commit -q -m "X200Pro: integrate SukiSU-Nova, SUSFS, BBG, UnicodeFix, NoMount, LZ4KD, BORE, ADIOS, BBRv3"
echo "[+] Kleaf tree finalized cleanly (KMI generation: -${KMI_GEN})."
echo "::endgroup::"
