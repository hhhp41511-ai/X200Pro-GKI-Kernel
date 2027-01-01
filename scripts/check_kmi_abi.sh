#!/usr/bin/env bash
# Verify built kernel .config, fragment integrity, CUBIC cellular safety default, and KMI ABI symbol CRCs.
set -euo pipefail

REPO_ROOT="${GITHUB_WORKSPACE}"
KERNEL_ROOT="${REPO_ROOT}/kernel"
REPORT_DIR="${REPO_ROOT}/build-reports"
STRICT_ABI_GATE="${STRICT_ABI_GATE:-true}"

mkdir -p "${REPORT_DIR}"

# 1. Locate & extract built .config
CONFIG_FILE=""
for candidate in \
  "${KERNEL_ROOT}/bazel-bin/common/kernel_aarch64_config/out_dir/.config" \
  "/home/runner/out/.config"; do
  if [[ -f "${candidate}" ]]; then
    CONFIG_FILE="${candidate}"
    break
  fi
done
if [[ -z "${CONFIG_FILE}" ]]; then
  CONFIG_FILE="$(find -L "${KERNEL_ROOT}/bazel-bin/common" -maxdepth 4 -name .config -type f 2>/dev/null | head -n1 || true)"
fi

if [[ -z "${CONFIG_FILE}" || ! -f "${CONFIG_FILE}" ]]; then
  echo "::error::Could not locate built .config under bazel-bin/common"
  exit 1
fi

cp "${CONFIG_FILE}" "${REPO_ROOT}/built.config"
echo "[+] Extracted built.config ($(grep -c '^CONFIG_' "${REPO_ROOT}/built.config") active CONFIG_ entries)"

# 2. Verify 4K page size & core safety invariants for vivo X200 Pro
grep -qx 'CONFIG_ARM64_4K_PAGES=y' "${CONFIG_FILE}" || {
  echo "::error::vivo X200 Pro requires 4K pages (CONFIG_ARM64_4K_PAGES=y)!"
  exit 1
}
grep -qx 'CONFIG_KSU=y' "${CONFIG_FILE}" || {
  echo "::error::CONFIG_KSU=y missing from final built.config!"
  exit 1
}
if grep -qx 'CONFIG_MODULE_SIG_PROTECT=y' "${CONFIG_FILE}"; then
  echo "::error::CONFIG_MODULE_SIG_PROTECT=y blocks stock /system_dlkm/lib/modules/bluetooth.ko (-EACCES) and breaks MT6653 Wi-Fi/BT!"
  exit 1
fi
echo "[+] Verified CONFIG_MODULE_SIG_PROTECT is disabled (stock /system_dlkm GKI modules allowed)."
if grep -qx 'CONFIG_LRU_GEN_ENABLED=y' "${CONFIG_FILE}"; then
  echo "::error::CONFIG_LRU_GEN_ENABLED=y conflicts with vivo X200 Pro zcache/NoMerge (causes NR_ACTIVE_ANON corruption and OOM storm)!"
  exit 1
fi
echo "[+] Verified CONFIG_LRU_GEN_ENABLED is disabled (MGLRU off by default for vivo zcache compatibility)."
if [[ "${ZRAM_MODE:-disabled}" == "disabled" ]]; then
  grep -qx 'CONFIG_ZRAM=m' "${CONFIG_FILE}" || {
    echo "::error::Expected stock CONFIG_ZRAM=m when ZRAM_MODE=disabled!"
    exit 1
  }
  grep -qx 'CONFIG_ZSMALLOC=m' "${CONFIG_FILE}" || {
    echo "::error::Expected stock CONFIG_ZSMALLOC=m when ZRAM_MODE=disabled!"
    exit 1
  }
  echo "[+] Verified stock GKI ZRAM module strategy (CONFIG_ZRAM=m, CONFIG_ZSMALLOC=m)."
fi
if [[ "${ENABLE_BBG:-true}" == "true" ]]; then
  grep -qx 'CONFIG_BBG=y' "${CONFIG_FILE}" || {
    echo "::error::CONFIG_BBG=y missing from final built.config!"
    exit 1
  }
  grep -qE '^CONFIG_LSM=".*baseband_guard.*"' "${CONFIG_FILE}" || {
    echo "::error::baseband_guard missing from CONFIG_LSM in final built.config!"
    grep '^CONFIG_LSM=' "${CONFIG_FILE}" || true
    exit 1
  }
  echo "[+] Verified Baseband Guard LSM enabled in built.config (CONFIG_BBG=y + CONFIG_LSM)."
fi
if [[ "${ENABLE_NOMOUNT:-false}" == "true" ]]; then
  grep -qx 'CONFIG_NOMOUNT=y' "${CONFIG_FILE}" || {
    echo "::error::CONFIG_NOMOUNT=y missing from final built.config!"
    exit 1
  }
  echo "[+] Verified NoMount hookless engine enabled in built.config (CONFIG_NOMOUNT=y)."
fi
if [[ "${ENABLE_NET_OPT:-true}" == "true" ]]; then
  grep -qx 'CONFIG_DEFAULT_TCP_CONG="cubic"' "${CONFIG_FILE}" || {
    echo "::error::Default TCP congestion control drifted away from cubic! Refusing to break MTK cellular."
    grep 'DEFAULT_TCP_CONG\|DEFAULT_BBR\|DEFAULT_CUBIC' "${CONFIG_FILE}" || true
    exit 1
  }
  if grep -qx 'CONFIG_TCP_CONG_BIC=y' "${CONFIG_FILE}"; then
    echo "::error::CONFIG_TCP_CONG_BIC=y lets vivo /vendor/etc/init/networksetting.rc switch TCP CC from cubic to bic!"
    exit 1
  fi
  echo "[+] Verified cellular safety invariant: CONFIG_DEFAULT_TCP_CONG=\"cubic\" (BBR/BBRv3 available on demand)."
fi

# 3. Verify every requested fragment entry landed in built.config
FRAGMENT="${KERNEL_ROOT}/common/x200pro_defconfig.fragment"
python3 "${REPO_ROOT}/scripts/verify_fragment.py" "${FRAGMENT}" --config "${CONFIG_FILE}" \
  | tee "${REPORT_DIR}/fragment-check.txt"

# 4. Compare Module.symvers CRCs against stock GKI abi_gki_aarch64.stg
SYMVERS="${KERNEL_ROOT}/bazel-bin/common/kernel_aarch64/Module.symvers"
if [[ ! -s "${SYMVERS}" ]]; then
  SYMVERS="$(find -L "${KERNEL_ROOT}/bazel-bin/common" -maxdepth 4 -name Module.symvers -type f -size +0 2>/dev/null | head -n1 || true)"
fi
STG="$(find -L "${KERNEL_ROOT}/common" -maxdepth 4 -name 'abi_gki_aarch64.stg' -type f -size +0 2>/dev/null | head -n1 || true)"

if [[ -z "${SYMVERS}" || ! -f "${SYMVERS}" ]]; then
  echo "::error::Module.symvers not found; cannot run KMI ABI gate."
  exit 1
fi

if [[ -n "${STG}" && -f "${STG}" ]]; then
  awk -F'\t' 'NF>=2 && $1 ~ /^0x/ {print $2"\t"$1}' "${SYMVERS}" | LC_ALL=C sort -u > /tmp/ours.tsv
  awk '
    /^elf_symbol \{/ {insym=1; nm=""; crc=""; next}
    insym && /^[[:space:]]*name:[[:space:]]*"/ {nm=$0; sub(/.*name:[[:space:]]*"/, "", nm); sub(/".*/, "", nm); next}
    insym && /^[[:space:]]*crc:[[:space:]]*0x/ {crc=$2; next}
    insym && /^\}/ {if (nm != "" && crc != "") print nm"\t"crc; insym=0; next}
  ' "${STG}" | LC_ALL=C sort -u > /tmp/stock.tsv

  for f in /tmp/ours.tsv /tmp/stock.tsv; do
    perl -F'\t' -lane 'printf "%s\t0x%08x\n", $F[0], hex($F[1]) if @F >= 2' "${f}" \
      | LC_ALL=C sort -u > "${f}.norm" && mv "${f}.norm" "${f}"
  done

  LC_ALL=C join -t $'\t' -1 1 -2 1 /tmp/ours.tsv /tmp/stock.tsv > /tmp/joined.tsv
  COMPARED="$(wc -l < /tmp/joined.tsv)"
  awk -F'\t' '$2!=$3' /tmp/joined.tsv > /tmp/drift.tsv
  DRIFTED="$(wc -l < /tmp/drift.tsv)"

  {
    echo "KMI ABI Gate Report - vivo X200 Pro (android15-6.6)"
    echo "Stock ABI oracle: ${STG}"
    echo "Symbols compared: ${COMPARED}"
    echo "Drifted CRCs:     ${DRIFTED}"
    if [[ "${DRIFTED}" -gt 0 ]]; then
      echo ""
      echo "Drifting symbols:"
      awk -F'\t' '{printf "  %-44s ours=%s  stock=%s\n", $1, $2, $3}' /tmp/drift.tsv
    fi
  } | tee "${REPORT_DIR}/abi-gate.txt"

  if [[ "${DRIFTED}" -gt 0 ]]; then
    if [[ "${STRICT_ABI_GATE}" == "true" ]]; then
      echo "::error::KMI ABI gate FAILED: ${DRIFTED} exported symbol CRC(s) drifted from stock GKI!"
      exit 1
    else
      echo "::warning::KMI ABI drift (${DRIFTED} symbols), continuing because strict_abi_gate=false."
    fi
  else
    echo "[+] KMI ABI Gate PASSED: ${COMPARED} symbols verified, 0 CRC drift!"
  fi
else
  echo "::warning::abi_gki_aarch64.stg not found in tree; skipping CRC comparison."
fi

if [[ -n "${GITHUB_ENV:-}" ]]; then
  echo "ABI_COMPARED=${COMPARED:-0}" >> "${GITHUB_ENV}"
  echo "ABI_DRIFTED=${DRIFTED:-0}" >> "${GITHUB_ENV}"
fi
