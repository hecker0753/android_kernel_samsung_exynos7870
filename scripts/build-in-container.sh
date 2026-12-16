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
  curl xz-utils cpio git ca-certificates file python3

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

# Shared KernelSU hook declarations for kernel source files
mkdir -p include/linux
cp drivers/kernelsu/include/ksu_hook.h include/linux/ksu_hook.h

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

printf '\nCONFIG_KSU=y\n' > /tmp/ksu_config_check
grep -R "ksu_handle_execveat\|ksu_handle_faccessat\|ksu_handle_vfs_read\|ksu_handle_stat\|ksu_handle_input_handle_event" fs drivers/input | head -20

make O=out "${DEFCONFIG}"
make O=out -j"$(nproc)" Image

test -s out/arch/arm64/boot/Image
cp out/arch/arm64/boot/Image /work/Image
ls -lh /work/Image
file /work/Image || true
EOS
