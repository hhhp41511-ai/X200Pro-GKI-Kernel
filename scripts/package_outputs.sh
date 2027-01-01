#!/usr/bin/env bash
# Post-process compiled Image (KPM patch_linux) and package BOTH AnyKernel3.zip AND flashable boot.img!
set -euo pipefail

REPO_ROOT="${GITHUB_WORKSPACE}"
KERNEL_ROOT="${REPO_ROOT}/kernel"
DIST_DIR="${REPO_ROOT}/dist"
mkdir -p "${DIST_DIR}"

ENABLE_KPM="${ENABLE_KPM:-false}"
STOCK_BOOT_URL="${STOCK_BOOT_URL:-}"
ACK_RELEASE_MONTH="${ACK_RELEASE_MONTH:-2025-06}"
KERNEL_FULL_VER="${KERNEL_FULL_VER:-6.6.89}"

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

RAW_IMAGE="${KERNEL_ROOT}/bazel-bin/common/kernel_aarch64/Image"
if [[ ! -f "${RAW_IMAGE}" ]]; then
  RAW_IMAGE="$(find -L "${KERNEL_ROOT}/bazel-bin/common" -maxdepth 4 -name Image -type f 2>/dev/null | head -n1 || true)"
fi
[[ -f "${RAW_IMAGE}" ]] || { echo "::error::Compiled kernel Image not found!"; exit 1; }

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT
cp -L "${RAW_IMAGE}" "${WORK_DIR}/Image"
RAW_IMAGE_SIZE="$(stat -c%s "${WORK_DIR}/Image")"

# ==============================================================================
# 1. Optional SukiSU KPM (KernelPatch) Post-Processing via kptools-linux + kpimg
#    (NEVER use the broken 0.14.0 patch_linux wrapper, which embeds a dummy 1-byte kpimg.)
# ==============================================================================
echo "::group::1. KPM KernelPatch Injection (ENABLE_KPM=${ENABLE_KPM})"
KPM_PATCHED="false"
if [[ "${ENABLE_KPM}" == "true" ]]; then
  cd "${WORK_DIR}"
  KP_REL_BASE="https://github.com/SukiSU-Ultra/SukiSU_KernelPatch_patch/releases/download/0.14.0"
  retry curl -fsSL -o kptools-linux "${KP_REL_BASE}/kptools-linux"
  retry curl -fsSL -o kpimg "${KP_REL_BASE}/kpimg"
  KPIMG_SZ="$(stat -c%s kpimg)"
  if [[ "${KPIMG_SZ}" -lt 65536 ]]; then
    echo "::error::Downloaded kpimg is too small (${KPIMG_SZ} bytes < 65536); refusing to patch!"
    exit 1
  fi
  chmod +x kptools-linux
  ./kptools-linux -p -s 123 -i Image -k kpimg -o oImage 2>&1 | tee kpm_patch.log
  if grep -qE 'kpimg version:[[:space:]]*0$' kpm_patch.log; then
    echo "::error::kptools-linux reported 'kpimg version: 0'; refusing invalid KPM patch!"
    exit 1
  fi
  if [[ ! -s "${WORK_DIR}/oImage" ]]; then
    echo "::error::kptools-linux did not produce a valid oImage!"
    exit 1
  fi
  mv -f "${WORK_DIR}/oImage" "${WORK_DIR}/Image"
  KPM_PATCHED="true"
  echo "[+] KPM kpimg (${KPIMG_SZ} bytes) successfully embedded into Image ($(stat -c%s "${WORK_DIR}/Image") bytes)."
else
  echo "[-] KPM disabled; keeping unpatched native Image (${RAW_IMAGE_SIZE} bytes)."
fi
echo "::endgroup::"

# ==============================================================================
# 1b. Unconditional Binary ARM64 Kernel Image Integrity Gate
# ==============================================================================
echo "::group::1b. Verify ARM64 Kernel Image Integrity"
VERIFY_ARGS=(
  "${WORK_DIR}/Image"
  --expect-kmi "${KERNEL_FULL_VER}-${ANDROID_VERSION:-android15}-${KMI_GEN:-8}-"
  --expect-4k
)
if [[ "${KPM_PATCHED}" == "true" ]]; then
  VERIFY_ARGS+=(--kpm-patched --raw-size "${RAW_IMAGE_SIZE}")
fi
python3 "${REPO_ROOT}/scripts/verify_kernel_image.py" "${VERIFY_ARGS[@]}"
echo "::endgroup::"

TAG_SUFFIX="${KERNEL_FULL_VER}-android15-${ACK_RELEASE_MONTH}"
[[ "${ENABLE_SUSFS:-true}" == "true" ]] && TAG_SUFFIX="${TAG_SUFFIX}-SUSFS"
[[ "${ENABLE_BBG:-true}" == "true" ]] && TAG_SUFFIX="${TAG_SUFFIX}-BBG"
[[ "${ENABLE_NOMOUNT:-true}" == "true" ]] && TAG_SUFFIX="${TAG_SUFFIX}-NoMount"
[[ "${KPM_PATCHED}" == "true" ]] && TAG_SUFFIX="${TAG_SUFFIX}-KPM"

cp "${WORK_DIR}/Image" "${DIST_DIR}/Image"
xz -T0 -9 -c "${WORK_DIR}/Image" > "${DIST_DIR}/Image_${TAG_SUFFIX}.xz"

# ==============================================================================
# 2. Package Flashable AnyKernel3 ZIP (A/B Slot Safe for vivo X200 Pro)
# ==============================================================================
echo "::group::2. Package AnyKernel3 Flashable ZIP"
AK3_DIR="${WORK_DIR}/AnyKernel3"
retry git clone --depth=1 -b gki-2.0 https://github.com/WildKernels/AnyKernel3.git "${AK3_DIR}"

cp "${WORK_DIR}/Image" "${AK3_DIR}/Image"
if [[ -f "${AK3_DIR}/anykernel.sh" ]]; then
  sed -i 's/kernel\.string=.*/kernel.string=vivo X200 Pro GKI Custom Kernel (SukiSU-Nova \/ SUSFS \/ NoMount)/' "${AK3_DIR}/anykernel.sh" || true
  sed -i 's/do\.devicecheck=.*/do.devicecheck=0/' "${AK3_DIR}/anykernel.sh" || true
fi

AK3_NAME="AnyKernel3_X200Pro_${TAG_SUFFIX}.zip"
(
  cd "${AK3_DIR}"
  zip -r9 "${DIST_DIR}/${AK3_NAME}" ./* -x "*.git*" -x "README.md"
)
echo "[+] Created ${DIST_DIR}/${AK3_NAME} ($(numfmt --to=iec-i --suffix=B "$(stat -c%s "${DIST_DIR}/${AK3_NAME}")"))"
echo "::endgroup::"

# ==============================================================================
# 3. Package Flashable Full boot.img (via official magiskboot)
# ==============================================================================
echo "::group::3. Repack Full Flashable boot.img (Header v4 GKI 2.0)"
MB_DIR="${WORK_DIR}/magiskboot_work"
mkdir -p "${MB_DIR}"
cd "${MB_DIR}"

# Extract Linux x86_64 magiskboot binary from official Magisk v30.7 release APK
retry curl -fsSL -o magisk.apk "https://github.com/topjohnwu/Magisk/releases/download/v30.7/Magisk-v30.7.apk"
unzip -p magisk.apk "lib/x86_64/libmagiskboot.so" > "${MB_DIR}/magiskboot"
chmod +x "${MB_DIR}/magiskboot"
rm -f magisk.apk

BOOT_SOURCE="unknown"
BASE_BOOT="${MB_DIR}/base_boot.img"

extract_downloaded_boot() {
  local src="$1" out="$2"
  case "${src}" in
    *.xz)  xz -dc "${src}" > "${out}" ;;
    *.gz)  gzip -dc "${src}" > "${out}" ;;
    *.zip)
      local uz="${MB_DIR}/uz"
      mkdir -p "${uz}"
      unzip -o "${src}" -d "${uz}" >/dev/null
      local picked=""
      for cand in "${uz}/boot-6.6.img" "${uz}/boot.img" "${uz}/boot-6.6-lz4.img" "${uz}/boot-6.6-gz.img"; do
        if [[ -f "${cand}" ]]; then picked="${cand}"; break; fi
      done
      [[ -z "${picked}" ]] && picked="$(find "${uz}" -name 'boot*.img' -type f | head -n1 || true)"
      [[ -n "${picked}" && -f "${picked}" ]] || return 1
      cp "${picked}" "${out}"
      ;;
    *) cp "${src}" "${out}" ;;
  esac
}

# Priority 1: User-supplied stock_boot_url
if [[ -n "${STOCK_BOOT_URL}" ]]; then
  echo "[*] Downloading user-supplied stock boot image from: ${STOCK_BOOT_URL}"
  DL_FILE="${MB_DIR}/user_boot_dl"
  case "${STOCK_BOOT_URL}" in
    *.xz) DL_FILE="${DL_FILE}.xz" ;;
    *.gz) DL_FILE="${DL_FILE}.gz" ;;
    *.zip) DL_FILE="${DL_FILE}.zip" ;;
    *) DL_FILE="${DL_FILE}.img" ;;
  esac
  retry curl -fsSL -L -o "${DL_FILE}" "${STOCK_BOOT_URL}"
  extract_downloaded_boot "${DL_FILE}" "${BASE_BOOT}"
  BOOT_SOURCE="user_stock_url"
fi

# Priority 2: Committed stock/boot.img(.xz/.gz) in repository
if [[ ! -s "${BASE_BOOT}" ]]; then
  for local_cand in \
    "${REPO_ROOT}/stock/boot.img" \
    "${REPO_ROOT}/stock/boot.img.xz" \
    "${REPO_ROOT}/stock/boot.img.gz"; do
    if [[ -f "${local_cand}" ]]; then
      echo "[*] Using repository stock boot image: ${local_cand}"
      extract_downloaded_boot "${local_cand}" "${BASE_BOOT}"
      BOOT_SOURCE="repo_stock_dir"
      break
    fi
  done
fi

# Priority 3: Official Google GKI certified boot-6.6.img for matching android15-6.6 release
if [[ ! -s "${BASE_BOOT}" ]]; then
  CANDIDATE_TAGS=()
  [[ -n "${LATEST_TAG:-}" ]] && CANDIDATE_TAGS+=("${LATEST_TAG}")
  for r in r5 r4 r3 r2 r1; do
    CANDIDATE_TAGS+=("android15-6.6-${ACK_RELEASE_MONTH}_${r}")
  done
  CANDIDATE_TAGS+=("android15-6.6-2025-06_r2" "android15-6.6-2025-06_r1")

  for gtag in "${CANDIDATE_TAGS[@]}"; do
    GURL="https://dl.google.com/android/gki/gki-certified-boot-${gtag}.zip"
    if curl -fsSL --retry 2 --max-time 120 -o "${MB_DIR}/gki_boot.zip" "${GURL}" 2>/dev/null; then
      if extract_downloaded_boot "${MB_DIR}/gki_boot.zip" "${BASE_BOOT}" && [[ -s "${BASE_BOOT}" ]]; then
        BOOT_SOURCE="google_gki_certified (${gtag})"
        echo "[+] Downloaded official Google GKI base boot image: ${gtag}"
        break
      fi
    fi
  done
fi

BOOT_IMG_NAME="boot_X200Pro_${TAG_SUFFIX}.img"

if [[ -s "${BASE_BOOT}" ]]; then
  mkdir -p "${MB_DIR}/repack"
  cp "${BASE_BOOT}" "${MB_DIR}/repack/boot.img"
  (
    cd "${MB_DIR}/repack"
    "${MB_DIR}/magiskboot" unpack boot.img
    cp -f "${WORK_DIR}/Image" kernel
    "${MB_DIR}/magiskboot" repack boot.img "${DIST_DIR}/${BOOT_IMG_NAME}"
  )
  echo "[+] Repacked ${BOOT_IMG_NAME} via magiskboot (base: ${BOOT_SOURCE})"
else
  # Priority 4 fallback: build clean GKI v4 boot.img via AOSP mkbootimg.py
  MKBOOTIMG="$(find "${KERNEL_ROOT}" -name mkbootimg.py -type f | head -n1 || true)"
  if [[ -z "${MKBOOTIMG}" ]]; then
    echo "::error::Neither base boot.img nor mkbootimg.py available to build boot.img!"
    exit 1
  fi
  python3 "${MKBOOTIMG}" \
    --header_version 4 \
    --kernel "${WORK_DIR}/Image" \
    --os_version 15.0.0 \
    --os_patch_level "${ACK_RELEASE_MONTH}" \
    --output "${DIST_DIR}/${BOOT_IMG_NAME}"
  BOOT_SOURCE="aosp_mkbootimg_v4"
  echo "[+] Built GKI v4 ${BOOT_IMG_NAME} via mkbootimg.py"
fi

xz -T0 -9 -c "${DIST_DIR}/${BOOT_IMG_NAME}" > "${DIST_DIR}/${BOOT_IMG_NAME}.xz"
rm -f "${DIST_DIR}/Image"

cp "${REPO_ROOT}/built.config" "${DIST_DIR}/built_${TAG_SUFFIX}.config"
if [[ -f "${REPO_ROOT}/build-reports/abi-gate.txt" ]]; then
  cp "${REPO_ROOT}/build-reports/abi-gate.txt" "${DIST_DIR}/abi-gate_${TAG_SUFFIX}.txt"
fi

(
  cd "${DIST_DIR}"
  sha256sum ./* > SHA256SUMS.txt
)

echo "=== SHA256 Checksums ==="
cat "${DIST_DIR}/SHA256SUMS.txt"
echo "::endgroup::"

if [[ -n "${GITHUB_ENV:-}" ]]; then
  {
    echo "AK3_NAME=${AK3_NAME}"
    echo "BOOT_IMG_NAME=${BOOT_IMG_NAME}"
    echo "BOOT_SOURCE=${BOOT_SOURCE}"
    echo "KPM_PATCHED=${KPM_PATCHED}"
    echo "TAG_SUFFIX=${TAG_SUFFIX}"
  } >> "${GITHUB_ENV}"
fi
