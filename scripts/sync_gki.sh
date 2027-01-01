#!/usr/bin/env bash
# Sync pure Google AOSP GKI android15-6.6 kernel tree for vivo X200 Pro (MT6991).
set -euo pipefail

ACK_RELEASE_MONTH="${ACK_RELEASE_MONTH:-2025-06}"
ANDROID_VERSION="android15"
KERNEL_VERSION="6.6"
VERSION="${ANDROID_VERSION}-${KERNEL_VERSION}"
FORMATTED_BRANCH="${ANDROID_VERSION}-${KERNEL_VERSION}-${ACK_RELEASE_MONTH}"
COMMON_URL="https://android.googlesource.com/kernel/common"

KERNEL_ROOT="${GITHUB_WORKSPACE}/kernel"
mkdir -p "${KERNEL_ROOT}"
cd "${KERNEL_ROOT}"

latest_branch_tag() {
  git ls-remote --tags "${COMMON_URL}" "refs/tags/${FORMATTED_BRANCH}_r*" 2>/dev/null \
    | awk '{print $2}' | grep -v '\^{}$' | sed 's|refs/tags/||' \
    | awk -F'_r' '{print $NF+0, $0}' | sort -k1,1n | tail -n 1 | cut -d' ' -f2-
}

TAG_PIN=""
init_repo() {
  repo init -u https://android.googlesource.com/kernel/manifest \
    -b "common-${FORMATTED_BRANCH}" --depth=1 < /dev/null || return 1

  REMOTE_BRANCH="$(git ls-remote "${COMMON_URL}" "${FORMATTED_BRANCH}" || true)"
  DEFAULT_MANIFEST_PATH=".repo/manifests/default.xml"
  if grep -q "deprecated" <<< "${REMOTE_BRANCH}"; then
    sed -i "s/\"${FORMATTED_BRANCH}\"/\"deprecated\/${FORMATTED_BRANCH}\"/g" "${DEFAULT_MANIFEST_PATH}"
    echo "[!] Branch ${FORMATTED_BRANCH} moved under deprecated/ upstream; manifest adjusted."
  fi

  TAG_PIN=""
  if [[ "${FORMATTED_BRANCH}" != *-lts ]]; then
    if [[ -n "${PD2405_GKI_TAG:-}" ]]; then
      LATEST_TAG="${PD2405_GKI_TAG}"
    else
      LATEST_TAG="$(latest_branch_tag || true)"
    fi
    if [[ -n "${LATEST_TAG}" ]]; then
      echo "[*] Pinning common to refs/tags/${LATEST_TAG}"
      sed -i "/path=\"common\"/ s|revision=\"[^\"]*\"|revision=\"refs/tags/${LATEST_TAG}\"|" "${DEFAULT_MANIFEST_PATH}"
      TAG_PIN="${LATEST_TAG}"
    else
      echo "::warning::No _rNN tag found for ${FORMATTED_BRANCH}; tracking branch tip."
    fi
  fi
}

export GIT_CONFIG_COUNT=2
export GIT_CONFIG_KEY_0=http.lowSpeedLimit
export GIT_CONFIG_VALUE_0=1024
export GIT_CONFIG_KEY_1=http.lowSpeedTime
export GIT_CONFIG_VALUE_1=60

MAX_RETRIES=5
SYNC_TIMEOUTS=("30m" "20m" "20m" "20m" "20m")
RETRY_DELAYS=(15 30 60 120 240)
attempt=1

while [[ ${attempt} -le ${MAX_RETRIES} ]]; do
  SYNC_TIMEOUT="${SYNC_TIMEOUTS[$((attempt-1))]}"
  echo "[*] Sync attempt ${attempt}/${MAX_RETRIES} for common-${FORMATTED_BRANCH} (timeout ${SYNC_TIMEOUT})..."
  if init_repo; then
    SYNC_TAG_FLAGS="--no-tags"
    [[ -n "${TAG_PIN}" ]] && SYNC_TAG_FLAGS=""
    if timeout "${SYNC_TIMEOUT}" repo sync -c --current-branch --no-clone-bundle \
         ${SYNC_TAG_FLAGS} --jobs-checkout="$(nproc)" -j16; then
      echo "[+] repo sync succeeded on attempt ${attempt}."
      break
    fi
  fi
  if [[ ${attempt} -lt ${MAX_RETRIES} ]]; then
    DELAY="${RETRY_DELAYS[$((attempt-1))]}"
    echo "[!] Sync failed; cleaning workspace and retrying in ${DELAY}s..."
    find "${PWD}" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
    sleep "${DELAY}"
  else
    echo "::error::All ${MAX_RETRIES} repo sync attempts failed."
    exit 1
  fi
  attempt=$((attempt+1))
done

test -f common/Makefile || { echo "::error::common/Makefile missing after sync"; exit 1; }

SUBLEVEL="$(awk -F= '/^SUBLEVEL[[:space:]]*=/{gsub(/[[:space:]]/,"",$2); print $2; exit}' common/Makefile)"
KERNEL_FULL_VER="${KERNEL_VERSION}.${SUBLEVEL}"
COMMIT_SHA="$(git -C common rev-parse HEAD)"
COMMIT_UNIX="$(git -C common log -1 --format=%ct)"
COMMIT_TS="$(LC_ALL=C date -u -d "@${COMMIT_UNIX}" '+%a %b %e %H:%M:%S UTC %Y')"

echo "[+] Synced GKI kernel ${KERNEL_FULL_VER} (${FORMATTED_BRANCH}, tag=${TAG_PIN:-tip}, sha=${COMMIT_SHA:0:12})"

if [[ -n "${GITHUB_ENV:-}" ]]; then
  {
    echo "ANDROID_VERSION=${ANDROID_VERSION}"
    echo "KERNEL_VERSION=${KERNEL_VERSION}"
    echo "VERSION=${VERSION}"
    echo "SUBLEVEL=${SUBLEVEL}"
    echo "KERNEL_FULL_VER=${KERNEL_FULL_VER}"
    echo "LATEST_TAG=${TAG_PIN}"
    echo "KERNEL_SOURCE_COMMIT=${COMMIT_SHA}"
    echo "SOURCE_DATE_EPOCH=${COMMIT_UNIX}"
    echo "KBUILD_BUILD_TIMESTAMP=${COMMIT_TS}"
  } >> "${GITHUB_ENV}"
fi
