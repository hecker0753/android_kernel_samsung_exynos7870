#!/usr/bin/env bash
set -euo pipefail

WORKSPACE="${1:-$PWD}"

docker run --rm -i \
  -v "${WORKSPACE}:/work" \
  -w /work \
  ubuntu:20.04 \
  bash -euxo pipefail -s <<'EOS'
export DEBIAN_FRONTEND=noninteractive
export ARCH=arm64
export DEFCONFIG=exynos7870-j7y17lte_defconfig
export KSU_REPO=https://github.com/itsshashanksp/KernelSU.git
export KSU_BRANCH=non-GKI
export TC_DIR=/work/toolchain
export TC_URL=https://huggingface.co/csukuangfj/sherpa-ncnn-toolchains/resolve/main/gcc-linaro-7.5.0-2019.12-x86_64_aarch64-linux-gnu.tar.xz
export TC_NAME=gcc-linaro-7.5.0-2019.12-x86_64_aarch64-linux-gnu
export CROSS_COMPILE="${TC_DIR}/${TC_NAME}/bin/aarch64-linux-gnu-"

apt-get update
apt-get install -y --no-install-recommends \
  build-essential bc bison flex libssl-dev libncurses5-dev libelf-dev \
  curl xz-utils cpio git ca-certificates file python3 ccache

cd /work

# Toolchain: Linaro GCC 7.5.0
mkdir -p "${TC_DIR}"
if [ ! -x "${CROSS_COMPILE}gcc" ]; then
  curl -fL --retry 5 --connect-timeout 30 -o "${TC_DIR}/gcc.tar.xz" "${TC_URL}"
  file "${TC_DIR}/gcc.tar.xz"
  tar -tJf "${TC_DIR}/gcc.tar.xz" >/dev/null
  tar -xf "${TC_DIR}/gcc.tar.xz" -C "${TC_DIR}"
fi
"${CROSS_COMPILE}gcc" --version | head -1

# KernelSU 3.18-compatible non-GKI source
rm -rf kernelsu-src drivers/kernelsu
git clone --depth 1 --branch "${KSU_BRANCH}" "${KSU_REPO}" kernelsu-src
mkdir -p drivers/kernelsu
cp -a kernelsu-src/. drivers/kernelsu/
rm -rf drivers/kernelsu/.git

grep -q 'source "drivers/kernelsu/Kconfig"' drivers/Kconfig || \
  printf '\nsource "drivers/kernelsu/Kconfig"\n' >> drivers/Kconfig
grep -q 'obj-$(CONFIG_KSU) += kernelsu/' drivers/Makefile || \
  printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> drivers/Makefile

DEFCONFIG_PATH="arch/arm64/configs/${DEFCONFIG}"
grep -q '^CONFIG_KSU=y' "${DEFCONFIG_PATH}" || printf '\nCONFIG_KSU=y\n' >> "${DEFCONFIG_PATH}"
grep -q '^CONFIG_SECURITY_SELINUX_DEVELOP=y' "${DEFCONFIG_PATH}" || \
  printf '\nCONFIG_SECURITY_SELINUX_DEVELOP=y\n' >> "${DEFCONFIG_PATH}"
sed -i -E 's/^CONFIG_KPROBES=y$/# CONFIG_KPROBES is not set/' "${DEFCONFIG_PATH}" || true
grep -q '^# CONFIG_KPROBES is not set' "${DEFCONFIG_PATH}" || \
  printf '\n# CONFIG_KPROBES is not set\n' >> "${DEFCONFIG_PATH}"
grep -q '^# CONFIG_KSU_LSM_SECURITY_HOOKS is not set' "${DEFCONFIG_PATH}" || \
  printf '\n# CONFIG_KSU_LSM_SECURITY_HOOKS is not set\n' >> "${DEFCONFIG_PATH}"

# Keep system/vendor/data on f2fs: force F2FS built-in and disable EXT4.
for opt in CONFIG_F2FS_FS CONFIG_F2FS_STAT_FS CONFIG_F2FS_FS_XATTR \
           CONFIG_F2FS_FS_POSIX_ACL CONFIG_F2FS_FS_SECURITY \
           CONFIG_F2FS_FS_ENCRYPTION; do
  grep -q "^${opt}=" "${DEFCONFIG_PATH}" || \
    printf '\n%s=y\n' "${opt}" >> "${DEFCONFIG_PATH}"
done
for opt in CONFIG_EXT4_FS CONFIG_EXT4_USE_FOR_EXT23 \
           CONFIG_EXT4_FS_POSIX_ACL CONFIG_EXT4_FS_SECURITY; do
  sed -i -E "s/^${opt}=.*/# ${opt} is not set/" "${DEFCONFIG_PATH}"
done
grep -q '^CONFIG_F2FS_FS=y' "${DEFCONFIG_PATH}"
! grep -q '^CONFIG_EXT4_FS=' "${DEFCONFIG_PATH}"

# Shared KernelSU hook declarations for kernel source files
mkdir -p include/linux
cp drivers/kernelsu/include/ksu_hook.h include/linux/ksu_hook.h

# KernelSU 3.x compatibility backports required by drivers/kernelsu/Makefile
python3 - <<'PY'
from pathlib import Path

# 1) path_umount() backport from Linux 5.9 / KernelSU PR #1464
p = Path('fs/namespace.c')
s = p.read_text()
if 'int path_umount(' not in s:
    anchor = '''static inline bool may_mount(void)
{
\treturn ns_capable(current->nsproxy->mnt_ns->user_ns, CAP_SYS_ADMIN);
}
'''
    if anchor not in s:
        raise SystemExit('fs/namespace.c: may_mount anchor not found')
    addition = anchor + '''
static int can_umount(const struct path *path, int flags)
{
\tstruct mount *mnt = real_mount(path->mnt);

\tif (flags & ~(MNT_FORCE | MNT_DETACH | MNT_EXPIRE | UMOUNT_NOFOLLOW))
\t\treturn -EINVAL;
\tif (!may_mount())
\t\treturn -EPERM;
\tif (path->dentry != path->mnt->mnt_root)
\t\treturn -EINVAL;
\tif (!check_mnt(mnt))
\t\treturn -EINVAL;
\tif (mnt->mnt.mnt_flags & MNT_LOCKED)
\t\treturn -EINVAL;
\tif (flags & MNT_FORCE && !capable(CAP_SYS_ADMIN))
\t\treturn -EPERM;
\treturn 0;
}

int path_umount(struct path *path, int flags)
{
\tstruct mount *mnt = real_mount(path->mnt);
\tint ret;

\tret = can_umount(path, flags);
\tif (!ret)
\t\tret = do_umount(mnt, flags);

\t/* we mustn't call path_put() as that would clear mnt_expiry_mark */
\tdput(path->dentry);
\tmntput_no_expire(mnt);
\treturn ret;
}
EXPORT_SYMBOL(path_umount);
'''
    s = s.replace(anchor, addition, 1)
    p.write_text(s)

# 2) get_cred_rcu() backport
p = Path('include/linux/cred.h')
s = p.read_text()
if 'get_cred_rcu' not in s:
    anchor = '''static inline const struct cred *get_cred(const struct cred *cred)
{
\tstruct cred *nonconst_cred = (struct cred *) cred;
\tvalidate_creds(cred);
\treturn get_new_cred(nonconst_cred);
}
'''
    if anchor not in s:
        raise SystemExit('include/linux/cred.h: get_cred anchor not found')
    addition = anchor + '''
static inline const struct cred *get_cred_rcu(const struct cred *cred)
{
\tstruct cred *nonconst_cred = (struct cred *) cred;

\tif (!cred)
\t\treturn NULL;
\tif (!atomic_inc_not_zero(&nonconst_cred->usage))
\t\treturn NULL;
\tvalidate_creds(cred);
\treturn cred;
}
'''
    s = s.replace(anchor, addition, 1)
    p.write_text(s)

# 3) strncpy_from_user_nofault() compatibility wrapper
p = Path('include/linux/uaccess.h')
s = p.read_text()
if 'strncpy_from_user_nofault' not in s:
    pos = s.rfind('#endif')
    if pos < 0:
        raise SystemExit('include/linux/uaccess.h: final endif not found')
    addition = '''
#ifndef KSU_COMPAT_STRNCPY_FROM_USER_NOFAULT
#define KSU_COMPAT_STRNCPY_FROM_USER_NOFAULT
static inline long strncpy_from_user_nofault(char *dst,
\t\t\t\t\t     const void __user *unsafe_addr,
\t\t\t\t\t     long count)
{
\treturn strncpy_from_user(dst, unsafe_addr, count);
}
#endif
'''
    s = s[:pos] + addition + s[pos:]
    p.write_text(s)

# Tell KernelSU the path_umount backport is present and usable on 3.18
p = Path('drivers/kernelsu/Makefile')
s = p.read_text()
if 'KSU_UMOUNT' not in s:
    s += '\nccflags-y += -DKSU_UMOUNT\n'
    p.write_text(s)
PY

# Link-time compatibility for helpers that do not exist on Linux 3.18.
python3 - <<'PY'
from pathlib import Path

p = Path('drivers/kernelsu/core_hook.c')
s = p.read_text()

anchor = 'static void setup_groups(struct root_profile *profile, struct cred *cred)\n'
if anchor not in s:
    raise SystemExit('core_hook.c: setup_groups anchor not found')

if 'ksu_groups_sort' not in s:
    helper = '''#if LINUX_VERSION_CODE < KERNEL_VERSION(4, 9, 0)
static void ksu_groups_sort(struct group_info *group_info)
{
\tint i, j;

\tfor (i = 1; i < group_info->ngroups; i++) {
\t\tkgid_t tmp = GROUP_AT(group_info, i);
\t\tj = i;
\t\twhile (j > 0 && gid_gt(GROUP_AT(group_info, j - 1), tmp)) {
\t\t\tGROUP_AT(group_info, j) = GROUP_AT(group_info, j - 1);
\t\t\tj--;
\t\t}
\t\tGROUP_AT(group_info, j) = tmp;
\t}
}
#endif

'''
    s = s.replace(anchor, helper + anchor, 1)

if '\tgroups_sort(group_info);' in s:
    s = s.replace(
        '\tgroups_sort(group_info);',
        '#if LINUX_VERSION_CODE < KERNEL_VERSION(4, 9, 0)\n'
        '\tksu_groups_sort(group_info);\n'
        '#else\n'
        '\tgroups_sort(group_info);\n'
        '#endif',
        1,
    )

if '\text4_unregister_sysfs(sb);' in s:
    s = s.replace(
        '\text4_unregister_sysfs(sb);',
        '#if LINUX_VERSION_CODE >= KERNEL_VERSION(4, 0, 0)\n'
        '\text4_unregister_sysfs(sb);\n'
        '#endif',
        1,
    )
p.write_text(s)

p = Path('drivers/kernelsu/ksud.c')
s = p.read_text()
old = '\tif (!d_is_reg(file->f_path.dentry)) {'
if old in s:
    new = ('#if LINUX_VERSION_CODE >= KERNEL_VERSION(4, 0, 0)\n'
           '\tif (!d_is_reg(file->f_path.dentry)) {\n'
           '#else\n'
           '\tif (!file->f_path.dentry->d_inode ||\n'
           '\t    !S_ISREG(file->f_path.dentry->d_inode->i_mode)) {\n'
           '#endif')
    s = s.replace(old, new, 1)
    p.write_text(s)
PY

# 1) execveat hook. Linux 3.18 has do_execve_common(), not do_execveat_common().
python3 - <<'PY'
from pathlib import Path
p = Path('fs/exec.c')
s = p.read_text()
if 'ksu_handle_execveat' not in s:
    anchor = 'static int do_execve_common(struct filename *filename,\n'
    decl = '''#ifdef CONFIG_KSU
#include <linux/fcntl.h>
#include <linux/ksu_hook.h>
extern int ksu_handle_execveat(int *fd, struct filename **filename_ptr,
                               void *argv, void *envp, int *flags);
#endif
'''
    if anchor not in s:
        raise SystemExit('fs/exec.c: do_execve_common anchor not found')
    s = s.replace(anchor, decl + anchor, 1)

    call_anchor = '''\tif (IS_ERR(filename))
\t\treturn PTR_ERR(filename);
'''
    call = call_anchor + '''#ifdef CONFIG_KSU
\t{
\t\tint ksu_fd = AT_FDCWD;
\t\tint ksu_flags = 0;
\t\tksu_handle_execveat(&ksu_fd, &filename, &argv, &envp, &ksu_flags);
\t}
#endif
'''
    if call_anchor not in s:
        raise SystemExit('fs/exec.c: do_execve_common call anchor not found')
    s = s.replace(call_anchor, call, 1)
    p.write_text(s)
PY

# 2) faccessat hook
python3 - <<'PY'
from pathlib import Path
p = Path('fs/open.c')
s = p.read_text()
if 'ksu_handle_faccessat' not in s:
    anchor = 'SYSCALL_DEFINE3(faccessat, int, dfd, const char __user *, filename, int, mode)\n{\n'
    decl = '''#ifdef CONFIG_KSU
#include <linux/ksu_hook.h>
#endif
'''
    if anchor not in s:
        raise SystemExit('fs/open.c: faccessat anchor not found')
    s = s.replace(anchor, decl + anchor, 1)
    call = anchor + '''#ifdef CONFIG_KSU
\tksu_handle_faccessat(&dfd, &filename, &mode, NULL);
#endif
'''
    s = s.replace(anchor, call, 1)
    p.write_text(s)
PY

# 3) vfs_read hook
python3 - <<'PY'
from pathlib import Path
p = Path('fs/read_write.c')
s = p.read_text()
if 'ksu_handle_vfs_read' not in s:
    anchor = 'ssize_t vfs_read(struct file *file, char __user *buf, size_t count, loff_t *pos)\n{\n'
    decl = '''#ifdef CONFIG_KSU
#include <linux/ksu_hook.h>
#endif
'''
    if anchor not in s:
        raise SystemExit('fs/read_write.c: vfs_read anchor not found')
    s = s.replace(anchor, decl + anchor, 1)
    call = anchor + '''#ifdef CONFIG_KSU
\tksu_handle_vfs_read(&file, &buf, &count, &pos);
#endif
'''
    s = s.replace(anchor, call, 1)
    p.write_text(s)
PY

# 4) vfs_fstatat hook
python3 - <<'PY'
from pathlib import Path
p = Path('fs/stat.c')
s = p.read_text()
if 'ksu_handle_stat' not in s:
    anchor = 'int vfs_fstatat(int dfd, const char __user *filename, struct kstat *stat,\n'
    b = s.find(anchor)
    if b < 0:
        raise SystemExit('fs/stat.c: vfs_fstatat anchor not found')
    decl = '''#ifdef CONFIG_KSU
#include <linux/ksu_hook.h>
#endif
'''
    s = s[:b] + decl + s[b:]
    brace = s.find('{', b + len(decl))
    if brace < 0:
        raise SystemExit('fs/stat.c: vfs_fstatat brace not found')
    ins = brace + 1
    s = s[:ins] + '''
#ifdef CONFIG_KSU
\tksu_handle_stat(&dfd, &filename, &flag);
#endif
''' + s[ins:]
    p.write_text(s)
PY

# 5) input_event hook (KernelSU safe mode)
python3 - <<'PY'
from pathlib import Path
p = Path('drivers/input/input.c')
s = p.read_text()
if 'ksu_handle_input_handle_event' not in s:
    anchor = 'static void input_handle_event(struct input_dev *dev,\n'
    b = s.find(anchor)
    if b < 0:
        raise SystemExit('drivers/input/input.c: input_handle_event anchor not found')
    decl = '''#ifdef CONFIG_KSU
#include <linux/ksu_hook.h>
#endif
'''
    s = s[:b] + decl + s[b:]
    brace = s.find('{', b + len(decl))
    if brace < 0:
        raise SystemExit('drivers/input/input.c: input_handle_event brace not found')
    ins = brace + 1
    s = s[:ins] + '''
#ifdef CONFIG_KSU
\tksu_handle_input_handle_event(&type, &code, &value);
#endif
''' + s[ins:]
    p.write_text(s)
PY

# GPU overclock: raise Mali T830 max from 1146 MHz / 1300 MHz table to 1600 MHz.
GPU_DVFS=drivers/gpu/arm/t83x/r28p0/platform/exynos/gpu_exynos7870.c
test -f "$GPU_DVFS"
sed -i \
  -e 's/{1300, 900000,/{1600, 900000,/' \
  -e 's/{GPU_MAX_CLOCK, 1146}/{GPU_MAX_CLOCK, 1600}/' \
  -e 's/{GPU_MAX_CLOCK_LIMIT, 1146}/{GPU_MAX_CLOCK_LIMIT, 1600}/' \
  "$GPU_DVFS"
grep -q '{1600, 900000,' "$GPU_DVFS"
grep -q '{GPU_MAX_CLOCK, 1600}' "$GPU_DVFS"
grep -q '{GPU_MAX_CLOCK_LIMIT, 1600}' "$GPU_DVFS"

printf '\nCONFIG_KSU=y\n' > /tmp/ksu_config_check

make O=out "${DEFCONFIG}"
make O=out -j"$(nproc)" Image

test -s out/arch/arm64/boot/Image
cp out/arch/arm64/boot/Image /work/Image
ls -lh /work/Image
file /work/Image || true
EOS
