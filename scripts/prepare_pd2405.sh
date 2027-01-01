#!/usr/bin/env bash
set -euo pipefail
root="$GITHUB_WORKSPACE"
cd "$root/kernel/common"
[[ "$KERNEL_SOURCE_COMMIT" == 9b62b42b40f8* && "$KERNEL_FULL_VER" == 6.6.89 ]]
GLIBC_VERSION="$(ldd --version 2>/dev/null | head -n 1 | awk '{print $NF}')"
if [[ "$(printf '%s\n' "2.38" "${GLIBC_VERSION}" | sort -V | head -n 1)" == "2.38" ]]; then
  if grep -q '\$(Q)\$(MAKE) -C \$(SUBCMD_SRC) OUTPUT=\$(abspath \$(dir \$@))\/ \$(abspath \$@)' tools/bpf/resolve_btfids/Makefile; then
    sed -i '/\$(Q)\$(MAKE) -C \$(SUBCMD_SRC) OUTPUT=\$(abspath \$(dir \$@))\/ \$(abspath \$@)/s//$(Q)$(MAKE) -C $(SUBCMD_SRC) EXTRA_CFLAGS="$(CFLAGS)" OUTPUT=$(abspath $(dir $@))\/ $(abspath $@)/' tools/bpf/resolve_btfids/Makefile
    echo "[+] Applied GLIBC >= 2.38 EXTRA_CFLAGS fix to tools/bpf/resolve_btfids/Makefile"
  fi
fi


# Keep upstream KMI, symbol protection, and storage, scheduler and network defaults.
# The public certificate is the stock module signer, never a signing private key.
pem=certs/pd2405-gki-public.pem
cp "$root/configs/pd2405-gki-public.pem" "$pem"
openssl x509 -in "$pem" -outform DER | sha256sum | grep -q '^8accc938eb6931b6f3440f4c4f78d240dc36a3d0384b36e4a9373a3d4c325e89 '
git add -f "$pem"
FRAG_NAME=x200pro_defconfig.fragment
cp "$root/configs/pd2405-modular.fragment" "$FRAG_NAME"
printf '\nexports_files(["%s"])\n' "$FRAG_NAME" >> BUILD.bazel
CUSTOM_LOCALVERSION=-X200Pro-Compat-4k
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


[[ "$KMI_GEN" == 8 ]]
git add BUILD.bazel scripts/setlocalversion "$FRAG_NAME" tools/bpf/resolve_btfids/Makefile
git commit -qm "PD2405: modular ZRAM and OEM module signer on android15-6.6"
