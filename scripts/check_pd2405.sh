#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$GITHUB_WORKSPACE"
KERNEL_ROOT="$REPO_ROOT/kernel"
REPORT_DIR="$REPO_ROOT/dist"
STRICT_ABI_GATE=true
mkdir -p "$REPORT_DIR"
cd "$REPO_ROOT"
target=kernel/bazel-bin/common/kernel_aarch64
cp -L "$target/Image" dist/Image
if [[ -s "$target/Image.lz4" ]]; then cp -L "$target/Image.lz4" dist/; fi
config=kernel/bazel-bin/common/kernel_aarch64_config/out_dir/.config
symvers="$target/Module.symvers"
if [[ ! -s "$config" ]]; then config=$(find -L kernel/bazel-bin/common -maxdepth 5 -type f -name .config -size +0 -print -quit); fi
if [[ ! -s "$symvers" ]]; then symvers=$(find -L kernel/bazel-bin/common -maxdepth 5 -type f -name Module.symvers -size +0 -print -quit); fi
cp -L "$config" dist/built.config
cp -L "$symvers" dist/Module.symvers
echo "$KERNEL_SOURCE_COMMIT" > dist/kernel-revision.txt
(cd dist && sha256sum Image* built.config Module.symvers > SHA256SUMS)
python3 scripts/verify_kernel_image.py dist/Image --expect-kmi 6.6.89-android15-8- --expect-4k
for option in MODULE_SIG=y MODULE_SIG_PROTECT=y ARM64_4K_PAGES=y CFI_CLANG=y MODVERSIONS=y MODULES=y KPROBES=y KALLSYMS_ALL=y ZSMALLOC=m ZRAM=m; do
  grep -Fx "CONFIG_$option" dist/built.config
done
python3 - <<'PY'
import ssl, pathlib
cert = ssl.PEM_cert_to_DER_cert(pathlib.Path('configs/pd2405-gki-public.pem').read_text())
image = pathlib.Path('dist/Image').read_bytes()
if image.count(cert) != 1:
    raise SystemExit('Missing or duplicate factory module certificate')
print('Factory module signer present exactly once')
PY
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


[[ "${COMPARED:-0}" -gt 8000 && "${DRIFTED:-1}" == 0 ]]
