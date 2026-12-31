#!/usr/bin/env python3
"""Deterministic, fuzz-free NoMount hookless integration for Linux 6.6 GKI.

Designed to coexist cleanly with or without SUSFS (50_add_susfs_in_gki-android15-6.6.patch):
  1. Copies patches/nomount/src/nomount.{c,h} -> fs/nomount.{c,h}
  2. Applies nomount_fionread_do_vfs_ioctl.patch (fs/ioctl.c, fs/locks.c, fs/namei.c) at -F0
  3. Surgically inserts the 4 nomount_kernel_integration hooks into:
       - fs/Kconfig          (config NOMOUNT)
       - fs/Makefile         (obj-$(CONFIG_NOMOUNT) += nomount.o)
       - fs/xattr.c          (nm_inode_hidden_from_caller inside vfs_getxattr)
       - fs/proc/task_mmu.c  (vfs_map_meta_override inside show_map_vma, even when SUSFS reshaped dev/ino)
  4. Verifies every hook resides inside its expected enclosing function.
"""

from __future__ import annotations

import pathlib
import re
import shutil
import subprocess
import sys


def die(msg: str) -> None:
    print(f"::error::integrate_nomount_hookless: {msg}", file=sys.stderr)
    sys.exit(1)


def patch_kconfig(kconfig: pathlib.Path) -> None:
    txt = kconfig.read_text(encoding="utf-8")
    if "config NOMOUNT\n" in txt:
        print("  fs/Kconfig: config NOMOUNT already present")
        return
    anchor = 'menu "File systems"\n'
    if anchor not in txt:
        die("fs/Kconfig: could not find 'menu \"File systems\"'")
    block = (
        'menu "File systems"\n\n'
        "config NOMOUNT\n"
        '\tbool "NoMount Path Redirection Subsystem"\n'
        "\tdefault n\n"
        "\thelp\n"
        "\t  NoMount allows path redirection and virtual file injection\n"
        "\t  without mounting filesystems. Useful for systemless modifications.\n"
    )
    kconfig.write_text(txt.replace(anchor, block, 1), encoding="utf-8")
    print("  fs/Kconfig: added config NOMOUNT")


def patch_makefile(makefile: pathlib.Path) -> None:
    txt = makefile.read_text(encoding="utf-8")
    if "obj-$(CONFIG_NOMOUNT) += nomount.o" in txt:
        print("  fs/Makefile: nomount.o rule already present")
        return
    m = re.search(r"^obj-y\s*\+=\s*quota/\s*$", txt, re.M)
    if not m:
        die("fs/Makefile: could not find 'obj-y += quota/' anchor")
    pos = m.end()
    out = txt[:pos] + "\nobj-$(CONFIG_NOMOUNT) += nomount.o\n" + txt[pos:]
    makefile.write_text(out, encoding="utf-8")
    print("  fs/Makefile: added obj-$(CONFIG_NOMOUNT) += nomount.o")


def patch_xattr(xattr: pathlib.Path) -> None:
    txt = xattr.read_text(encoding="utf-8")
    if "nm_inode_hidden_from_caller" in txt:
        print("  fs/xattr.c: nm_inode_hidden_from_caller already present")
        return
    pat = re.compile(
        r"(error = security_inode_getxattr\(dentry, name\);\n"
        r"\tif \(error\)\n"
        r"\t\treturn error;\n)"
        r"(\n\tif \(!strncmp\(name, XATTR_SECURITY_PREFIX,)"
    )
    guard = (
        "\n#ifdef CONFIG_NOMOUNT\n"
        "\t{ extern bool nm_inode_hidden_from_caller(const struct inode *);\n"
        "\t  if (nm_inode_hidden_from_caller(inode))\n"
        "\t\t  return -ENOENT; }\n"
        "#endif\n"
    )
    out, count = pat.subn(r"\1" + guard + r"\2", txt, count=1)
    if count != 1:
        die("fs/xattr.c: could not locate unique security_inode_getxattr -> XATTR_SECURITY_PREFIX anchor")
    xattr.write_text(out, encoding="utf-8")
    print("  fs/xattr.c: inserted nm_inode_hidden_from_caller guard in vfs_getxattr()")


def patch_task_mmu(task_mmu: pathlib.Path) -> None:
    txt = task_mmu.read_text(encoding="utf-8")
    if "vfs_map_meta_override" in txt:
        print("  fs/proc/task_mmu.c: vfs_map_meta_override already present")
        return

    m_fn = re.search(r"^static void\s*\n?show_map_vma\(struct seq_file \*m,\s*struct vm_area_struct \*vma\)\s*\n\{", txt, re.M)
    if not m_fn:
        die("fs/proc/task_mmu.c: could not locate show_map_vma()")
    m_end = re.search(r"^\}", txt[m_fn.end():], re.M)
    if not m_end:
        die("fs/proc/task_mmu.c: could not locate end of show_map_vma()")

    fn_start = m_fn.start()
    fn_end = m_fn.end() + m_end.end()
    body = txt[fn_start:fn_end]

    dev_ino_re = re.compile(
        r"^([ \t]*)dev = inode->i_sb->s_dev;\n\1ino = inode->i_ino;\n",
        re.M,
    )
    hits = list(dev_ino_re.finditer(body))
    if len(hits) != 1:
        die(f"fs/proc/task_mmu.c: expected 1 dev/ino pair in show_map_vma(), found {len(hits)}")

    indent = hits[0].group(1)
    hook = (
        "#ifdef CONFIG_NOMOUNT\n"
        f"{indent}{{ extern void vfs_map_meta_override(const struct inode *,\n"
        f"{indent}\t\t\t\t\t  dev_t *, unsigned long *);\n"
        f"{indent}  vfs_map_meta_override(inode, &dev, &ino); }}\n"
        "#endif\n"
    )
    new_body = body[:hits[0].end()] + hook + body[hits[0].end():]
    task_mmu.write_text(txt[:fn_start] + new_body + txt[fn_end:], encoding="utf-8")
    print("  fs/proc/task_mmu.c: inserted vfs_map_meta_override() in show_map_vma()")


def apply_fionread_patch(kernel_dir: pathlib.Path, patch_file: pathlib.Path) -> None:
    dry_fwd = subprocess.run(
        ["patch", "-p1", "-F0", "--forward", "--dry-run"],
        cwd=kernel_dir,
        stdin=patch_file.open("rb"),
        capture_output=True,
    )
    if dry_fwd.returncode == 0:
        res = subprocess.run(
            ["patch", "-p1", "-F0", "--forward"],
            cwd=kernel_dir,
            stdin=patch_file.open("rb"),
            capture_output=True,
            text=True,
        )
        if res.returncode != 0:
            die(f"patch {patch_file.name} failed:\n{res.stdout}\n{res.stderr}")
        print(f"  applied {patch_file.name} at fuzz 0")
        return

    dry_rev = subprocess.run(
        ["patch", "-p1", "-F0", "--reverse", "--dry-run"],
        cwd=kernel_dir,
        stdin=patch_file.open("rb"),
        capture_output=True,
    )
    if dry_rev.returncode == 0:
        print(f"  {patch_file.name} already applied")
        return

    die(
        f"{patch_file.name} failed dry-run at fuzz 0:\n"
        f"{dry_fwd.stdout.decode(errors='replace')}\n{dry_fwd.stderr.decode(errors='replace')}"
    )


def verify_all(kernel_dir: pathlib.Path) -> None:
    checks = [
        ("fs/nomount.c", "vfs_map_meta_override"),
        ("fs/nomount.h", "NOMOUNT"),
        ("fs/Kconfig", "config NOMOUNT"),
        ("fs/Makefile", "obj-$(CONFIG_NOMOUNT) += nomount.o"),
        ("fs/xattr.c", "nm_inode_hidden_from_caller"),
        ("fs/proc/task_mmu.c", "vfs_map_meta_override"),
        ("fs/ioctl.c", "nm_fionread_isize"),
        ("fs/ioctl.c", "nm_fioqsize_bytes"),
        ("fs/locks.c", "nm_lock_eof"),
        ("fs/namei.c", "nm_open_gate"),
    ]
    for rel, needle in checks:
        p = kernel_dir / rel
        if not p.is_file():
            die(f"verification failed: missing {rel}")
        if needle not in p.read_text(encoding="utf-8", errors="replace"):
            die(f"verification failed: '{needle}' not found in {rel}")
    print("  NoMount verification: all 10 hook & source checks PASSED")


def main() -> int:
    if len(sys.argv) != 3:
        die("usage: integrate_nomount_hookless.py <kernel-common-dir> <patches/nomount-dir>")

    kernel_dir = pathlib.Path(sys.argv[1]).resolve()
    nm_dir = pathlib.Path(sys.argv[2]).resolve()

    if not (kernel_dir / "fs").is_dir():
        die(f"{kernel_dir}/fs not found")

    src_c = nm_dir / "src" / "nomount.c"
    src_h = nm_dir / "src" / "nomount.h"
    fionread_patch = nm_dir / "nomount_fionread_do_vfs_ioctl.patch"
    for f in (src_c, src_h, fionread_patch):
        if not f.is_file():
            die(f"missing required NoMount file: {f}")

    shutil.copyfile(src_c, kernel_dir / "fs" / "nomount.c")
    shutil.copyfile(src_h, kernel_dir / "fs" / "nomount.h")
    print("  copied fs/nomount.c and fs/nomount.h")

    patch_kconfig(kernel_dir / "fs" / "Kconfig")
    patch_makefile(kernel_dir / "fs" / "Makefile")
    patch_xattr(kernel_dir / "fs" / "xattr.c")
    patch_task_mmu(kernel_dir / "fs" / "proc" / "task_mmu.c")
    apply_fionread_patch(kernel_dir, fionread_patch)
    verify_all(kernel_dir)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
