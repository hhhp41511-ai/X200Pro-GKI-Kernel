#!/usr/bin/env python3
"""Fix two zero-KMI-drift SUSFS stealth leaks after 50_add_susfs_in_gki-android15-6.6.patch:

1. security/selinux/selinuxfs.c (susfs_sel_write_access):
   Upstream susfs4ksu forgets to reset avd.seqno = 1 after computing AV on live
   selinux_state.policy. Because module sepolicy.rule loads bump latest_granting
   (e.g. to 5) while fake_status reports policyload=0, Duck Detector flags
   "DirtySepolicy 异常" and Chunqiu Native check-Eros flags "access seqno".

2. fs/proc/version.c (version_proc_show):
   SUSFS spoofs uname(2) in kernel/sys.c, but /proc/version reads utsname()
   directly. Spoofing it via susfs_spoof_uname() keeps authentic procfs inode
   and SELinux labeling with zero KMI drift.

Idempotent, anchor-checked.
"""

import os
import sys
from typing import NoReturn

SELINUX_FUNC = "static ssize_t susfs_sel_write_access("
SELINUX_OLD = (
    "\tsusfs_security_compute_av_user(ssid, tsid, tclass, &avd);\n"
    "\n"
    "\tlength = scnprintf(buf, SIMPLE_TRANSACTION_LIMIT,"
)
SELINUX_NEW = (
    "\tsusfs_security_compute_av_user(ssid, tsid, tclass, &avd);\n"
    "\t/* Stock reads seqno=1; module sepolicy.rule loads bump live latest_granting */\n"
    "\tavd.seqno = 1;\n"
    "\n"
    "\tlength = scnprintf(buf, SIMPLE_TRANSACTION_LIMIT,"
)

VERSION_OLD = (
    "#include <linux/utsname.h>\n"
    "#include \"internal.h\"\n"
    "\n"
    "static int version_proc_show(struct seq_file *m, void *v)\n"
    "{\n"
    "\tseq_printf(m, linux_proc_banner,\n"
    "\t\tutsname()->sysname,\n"
    "\t\tutsname()->release,\n"
    "\t\tutsname()->version);\n"
    "\treturn 0;\n"
    "}"
)
VERSION_NEW = (
    "#include <linux/utsname.h>\n"
    "#ifdef CONFIG_KSU_SUSFS_SPOOF_UNAME\n"
    "#include <linux/jump_label.h>\n"
    "#include <linux/rwsem.h>\n"
    "#include <linux/string.h>\n"
    "extern struct static_key_false susfs_is_uname_spoof_buffer_set;\n"
    "extern void susfs_spoof_uname(struct new_utsname *tmp);\n"
    "#endif\n"
    "#include \"internal.h\"\n"
    "\n"
    "static int version_proc_show(struct seq_file *m, void *v)\n"
    "{\n"
    "#ifdef CONFIG_KSU_SUSFS_SPOOF_UNAME\n"
    "\tif (static_branch_likely(&susfs_is_uname_spoof_buffer_set)) {\n"
    "\t\tstruct new_utsname tmp;\n"
    "\n"
    "\t\tdown_read(&uts_sem);\n"
    "\t\tmemcpy(&tmp, utsname(), sizeof(tmp));\n"
    "\t\tup_read(&uts_sem);\n"
    "\t\tsusfs_spoof_uname(&tmp);\n"
    "\t\tseq_printf(m, linux_proc_banner,\n"
    "\t\t\ttmp.sysname,\n"
    "\t\t\ttmp.release,\n"
    "\t\t\ttmp.version);\n"
    "\t\treturn 0;\n"
    "\t}\n"
    "#endif\n"
    "\tseq_printf(m, linux_proc_banner,\n"
    "\t\tutsname()->sysname,\n"
    "\t\tutsname()->release,\n"
    "\t\tutsname()->version);\n"
    "\treturn 0;\n"
    "}"
)


def die(msg: str) -> NoReturn:
    sys.exit(f"ERROR: {msg}")


def read_text(path: str) -> str:
    with open(path, encoding="utf-8", newline="") as f:
        return f.read()


def write_text(path: str, data: str) -> None:
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(data)


def patch_selinuxfs(common_dir: str) -> None:
    path = os.path.join(common_dir, "security", "selinux", "selinuxfs.c")
    if not os.path.exists(path):
        die(f"{path}: not found")
    src = read_text(path)

    start = src.find(SELINUX_FUNC)
    if start < 0:
        die(f"{path}: anchor '{SELINUX_FUNC}' not found")
    end = src.find("\n}\n", start)
    if end < 0:
        die(f"{path}: closing brace for susfs_sel_write_access not found")
    body = src[start:end]

    if "avd.seqno = 1;" in body:
        print("  selinuxfs.c: avd.seqno = 1; already present in susfs_sel_write_access")
        return

    count = body.count(SELINUX_OLD)
    if count != 1:
        die(f"{path}: expected 1 match for susfs_sel_write_access anchor, got {count}")

    new_body = body.replace(SELINUX_OLD, SELINUX_NEW, 1)
    updated = src[:start] + new_body + src[end:]
    write_text(path, updated)

    check = read_text(path)
    c_start = check.find(SELINUX_FUNC)
    c_end = check.find("\n}\n", c_start)
    if c_start < 0 or c_end < 0 or "avd.seqno = 1;" not in check[c_start:c_end]:
        die(f"{path}: post-write check failed for avd.seqno = 1;")
    print("  selinuxfs.c: patched susfs_sel_write_access to force avd.seqno = 1;")


def patch_proc_version(common_dir: str) -> None:
    path = os.path.join(common_dir, "fs", "proc", "version.c")
    if not os.path.exists(path):
        die(f"{path}: not found")
    src = read_text(path)

    if "susfs_spoof_uname" in src:
        print("  fs/proc/version.c: susfs_spoof_uname hook already present")
        return

    count = src.count(VERSION_OLD)
    if count != 1:
        die(f"{path}: expected 1 match for version_proc_show anchor, got {count}")

    updated = src.replace(VERSION_OLD, VERSION_NEW, 1)
    write_text(path, updated)

    check = read_text(path)
    for token in ("susfs_is_uname_spoof_buffer_set", "susfs_spoof_uname(&tmp);"):
        if token not in check:
            die(f"{path}: post-write check missing '{token}'")
    print("  fs/proc/version.c: patched version_proc_show to spoof via susfs_spoof_uname")


def main() -> None:
    if len(sys.argv) != 2:
        die("usage: susfs_fix_stealth_leaks.py <common_dir>")
    common_dir = sys.argv[1]
    patch_selinuxfs(common_dir)
    patch_proc_version(common_dir)


if __name__ == "__main__":
    main()
