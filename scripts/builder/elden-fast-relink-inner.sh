#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Container-side entrypoint invoked by scripts/builder/elden-fast-relink-installer.sh.
set -euo pipefail

python3 - <<'PY'
import hashlib, importlib.util, json, os, re, shutil, subprocess
from pathlib import Path

spec = importlib.util.spec_from_file_location("bld", "/work/a/b/elden-installer-build.py")
bld = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bld)

root = Path("/work/initramfs-root")
elden_repo = Path("/elden-repo")
up_repo = Path("/up-repo")
ui_cache = Path("/ui-cache")
version = os.environ["VERSION"]
release_url = os.environ["RELEASE_URL"]
jobs = os.environ.get("JOBS", "8")

# 1. Sync TB322FC installer modules, scripts, configs, multiboot, prebuilt.sha256, /init, and erhai-net
bld.stage_elden_runtime_files(root, elden_repo)
# Sync erhai-net (upstream v1.1.0 PSK quoting fix + Elden clock sync & Wi-Fi resilience patches);
# keep Elden-adapted bin/installer-device untouched.
erhai_net_dst = root / "bin/erhai-net"
shutil.copy2(up_repo / "boot/installer/erhai-net", erhai_net_dst)
bld.patch_erhai_net_clock_sync(erhai_net_dst)
bld.patch_erhai_net_wifi_resilience(erhai_net_dst)
os.chmod(erhai_net_dst, 0o755)
# Sync rebuilt kernel modules from /work/out-modules/*.ko into initramfs
mod_dst_dir = root / "lib/modules"
mod_dst_dir.mkdir(parents=True, exist_ok=True)
for ko_src in sorted(Path("/work/out-modules").glob("*.ko")):
    shutil.copy2(ko_src, mod_dst_dir / ko_src.name)

shutil.copyfile("/work/prebuilt.sha256", root / "opt/erhai/prebuilt.sha256")
(root / "init").write_text(bld.generate_elden_init_script(1800), encoding="utf-8")
os.chmod(root / "init", 0o755)

# 2. Rebuild erhai-installer-ui automatically whenever ELDEN_UI_SRC_SHA256 differs or is missing
ui_dir = elden_repo / "scripts/builder/elden-ui"
expected_ui_sha = bld.compute_elden_ui_source_sha256(ui_dir)
ui_bin_dst = root / "opt/erhai/ui/erhai-installer-ui"
have_stamp = bld._extract_ui_stamp(ui_bin_dst.read_bytes()) if ui_bin_dst.is_file() else None
if have_stamp != expected_ui_sha:
    print(f"REBUILD erhai-installer-ui (have={have_stamp!r} != want={expected_ui_sha})", flush=True)
    ui_src = Path("/tmp/ui-src")
    if ui_src.exists():
        shutil.rmtree(ui_src)
    shutil.copytree(ui_dir, ui_src)
    lvgl_root = ui_cache / "lvgl-unpack/lvgl-v9.6.1-lite"
    cjson_dir = ui_cache / "cjson"
    ui_sysroot = ui_cache / "ui-sysroot"
    ui_obj = ui_cache / "ui-obj"
    ui_obj.mkdir(parents=True, exist_ok=True)
    c_sources = sorted(lvgl_root.glob("src/**/*.c")) + [cjson_dir / "cJSON.c", ui_src / "main.c", ui_src / "ui.c"]
    ft_inc = ui_sysroot / "usr/include/freetype2"
    ft_lib = ui_sysroot / "usr/lib/aarch64-linux-gnu"
    cflags = (
        f"-std=gnu11 -O2 -g0 -ffunction-sections -fdata-sections -DLV_CONF_INCLUDE_SIMPLE "
        f"-DERHAI_UI_DEVICE -DELDEN_UI_SRC_SHA256={expected_ui_sha} "
        f"-I{ui_src} -I{lvgl_root} -I{cjson_dir} -I{ft_inc}"
    )
    cc = f"clang --target=aarch64-linux-gnu --sysroot={ui_sysroot}"
    ldflags = (
        f"--sysroot={ui_sysroot} -fuse-ld=lld -Wl,--gc-sections -Wl,-s -Wl,--build-id=none "
        f"-L{ft_lib} -Wl,-rpath-link,{ft_lib} -lfreetype -lm -lpthread"
    )
    ninja_lines = [
        f"rule cc\n  command = {cc} {cflags} -MD -MF $out.d -c $in -o $out\n  depfile = $out.d\n",
        f"rule link\n  command = {cc} -o $out $in {ldflags}\n",
    ]
    objs = []
    for idx, src_f in enumerate(c_sources):
        obj = f"o/{idx:04d}-{src_f.stem}.o"
        objs.append(obj)
        ninja_lines.append(f"build {obj}: cc {src_f}\n")
    joined_objs = " ".join(objs)
    ninja_lines.append(f"build erhai-installer-ui: link {joined_objs}\n")
    ninja_txt = "".join(ninja_lines)
    ninja_file = ui_obj / "build.ninja"
    if not ninja_file.is_file() or ninja_file.read_text() != ninja_txt:
        ninja_file.write_text(ninja_txt)
    subprocess.run(["ninja", "-C", str(ui_obj), "-j", str(jobs)], check=True)
    shutil.copy2(ui_obj / "erhai-installer-ui", ui_bin_dst)
    os.chmod(ui_bin_dst, 0o755)
else:
    print(f"UP-TO-DATE erhai-installer-ui (ELDEN_UI_SRC_SHA256={expected_ui_sha[:12]})", flush=True)

ui_bin_sha = hashlib.sha256(ui_bin_dst.read_bytes()).hexdigest()
print(f"UI_BINARY: size={ui_bin_dst.stat().st_size:,} B sha256={ui_bin_sha} src_sha256={expected_ui_sha}", flush=True)

# 3. Verify ELF dynamic linker & shared libraries for erhai-installer-ui
libs_dir = root / "lib/aarch64-linux-gnu"
rep = subprocess.run(["llvm-readelf", "-ldW", str(ui_bin_dst)], check=True, capture_output=True, text=True).stdout
for interp in re.findall(r"program interpreter: (\S+)\]", rep):
    loader = root / interp.lstrip("/")
    assert loader.exists() and (loader.resolve().stat().st_mode & 0o111), f"Missing loader {interp}"
for needed in re.findall(r"\(NEEDED\)\s+Shared library: \[([^]]+)\]", rep):
    assert (libs_dir / needed).exists(), f"Missing shared lib in initramfs: {needed}"
print("PASS ✅ ELF audit on erhai-installer-ui", flush=True)

# 4. Sync etc/erhai-installer.json and opt/erhai/release.json
kernel_raw = Path("/work/Image-v2").read_bytes()
dtb_raw = Path("/work/sm8750-lenovo-elden.dtb").read_bytes()
(root / "etc/erhai-installer.json").write_text(
    json.dumps(
        {
            "board": "elden",
            "version": version,
            "url": f"{release_url}/elden-installer.img",
            "kernel_sha256": hashlib.sha256(kernel_raw).hexdigest(),
            "dtb_sha256": hashlib.sha256(dtb_raw).hexdigest(),
        },
        indent=2,
    ) + "\n",
    encoding="utf-8",
)
rel_path = root / "opt/erhai/release.json"
if rel_path.is_file():
    rel = json.loads(rel_path.read_text(encoding="utf-8"))
    rel["version"] = version
    rel["assets"] = release_url
    rel_path.write_text(json.dumps(rel, indent=2) + "\n", encoding="utf-8")

# 5. Mandatory pre-pack gates
errs = bld.audit_initramfs_compliance(root, require_public_aosp_testkey=True)
assert not errs, f"Compliance failed: {errs}"
perrs = bld.audit_installer_ui_and_parity(
    root, elden_repo=elden_repo, prebuilt_sums_path=Path("/work/prebuilt.sha256")
)
assert not perrs, f"UI/script/prebuilt parity failed: {perrs}"
assert bld.verify_public_aosp_testkey_pem(root / bld.ALLOWED_PUBLIC_KEY_REL), "AOSP testkey invalid"
print("PASS ✅ Compliance & UI/server/script/prebuilt parity audit", flush=True)

qemu = ui_cache / "tools/usr/bin/qemu-aarch64-static"
qenv = {"PATH": "/bin:/usr/bin:/usr/sbin:/sbin", "LC_ALL": "C.UTF-8", "PYTHONPYCACHEPREFIX": "/tmp/pycache"}
Path("/tmp/pycache").mkdir(exist_ok=True)
shots_dir = Path("/work/dist/ui-shots")
emitted = bld.run_qemu_ui_smoke(root, qemu, shots_dir, env=qenv, expected_ui_src_sha256=expected_ui_sha)
print(f"PASS ✅ QEMU 3040x1904 UI smoke: {len(emitted)} non-blank screens rendered", flush=True)

py_p = subprocess.run(
    [str(qemu), "-L", str(root), str(root / "usr/bin/python3.12"), "-c", bld.PYTHON_SMOKE],
    env=qenv, capture_output=True, text=True, errors="replace", timeout=300,
)
assert py_p.returncode == 0 and "PYTHON_SMOKE_OK" in (py_p.stdout + py_p.stderr), \
    f"PYTHON_SMOKE failed: rc={py_p.returncode}\n{(py_p.stdout + py_p.stderr)[-600:]}"
print("PASS ✅ QEMU PYTHON_SMOKE_OK", flush=True)

sh_p = subprocess.run(
    [str(qemu), "-L", str(root), str(root / "bin/busybox"), "sh", "-n", str(root / "init")],
    env=qenv, capture_output=True, text=True, errors="replace", timeout=60,
)
assert sh_p.returncode == 0, f"/init syntax check failed: {sh_p.stdout + sh_p.stderr}"

bld.write_newc_cpio(root, Path("/work/initramfs.cpio"))
PY

xz -T0 -9e --check=crc32 -f /work/initramfs.cpio
cd /work/kobj-fast
cp /work/initramfs.cpio.xz usr/initramfs_inc_data
aarch64-linux-gnu-gcc -nostdinc \
  -I/work/linux-src/arch/arm64/include -I./arch/arm64/include/generated \
  -I/work/linux-src/include -I./include \
  -I/work/linux-src/arch/arm64/include/uapi -I./arch/arm64/include/generated/uapi \
  -I/work/linux-src/include/uapi -I./include/generated/uapi \
  -include /work/linux-src/include/linux/compiler-version.h \
  -include /work/linux-src/include/linux/kconfig.h \
  -D__KERNEL__ -mlittle-endian -D__ASSEMBLY__ -fno-PIE -mabi=lp64 \
  -fno-asynchronous-unwind-tables -fno-unwind-tables \
  -I/work/linux-src/usr -Iusr \
  -c -o usr/initramfs_data.o /work/linux-src/usr/initramfs_data.S
rm -f usr/built-in.a
aarch64-linux-gnu-ar cDPrST usr/built-in.a usr/initramfs_data.o

export ARCH=arm64 SRCARCH=arm64 srctree=/work/linux-src objtree=/work/kobj-fast \
  CC=aarch64-linux-gnu-gcc LD=aarch64-linux-gnu-ld NM=aarch64-linux-gnu-nm \
  OBJCOPY=aarch64-linux-gnu-objcopy OBJDUMP=aarch64-linux-gnu-objdump \
  STRIP=aarch64-linux-gnu-strip AR=aarch64-linux-gnu-ar READELF=aarch64-linux-gnu-readelf \
  KCONFIG_CONFIG=.config MAKE=true KBUILD_LDS=arch/arm64/kernel/vmlinux.lds \
  KBUILD_VMLINUX_LIBS="./drivers/firmware/efi/libstub/lib.a" NOSTDINC_FLAGS="" KBUILD_CFLAGS="" KBUILD_AFLAGS=""
/work/linux-src/scripts/link-vmlinux.sh "aarch64-linux-gnu-ld" \
  "-EL -maarch64elf -z noexecstack --no-warn-rwx-segments" \
  "--no-undefined -X --pic-veneer -shared -Bsymbolic -z notext --no-apply-dynamic-relocs --fix-cortex-a53-843419 --build-id=sha1 -z pack-relative-relocs --orphan-handling=warn" \
  "vmlinux.unstripped"
aarch64-linux-gnu-objcopy --remove-section=.modinfo -w --strip-unneeded-symbol="__mod_device_table__*" vmlinux.unstripped vmlinux
aarch64-linux-gnu-objcopy -O binary -R .note -R .note.gnu.build-id -R .comment -S vmlinux /work/Image-gki-v4

python3 - <<'PY'
import gzip, hashlib, importlib.util, json, os
from pathlib import Path
spec = importlib.util.spec_from_file_location("bld", "/work/a/b/elden-installer-build.py")
bld = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bld)

initramfs_xz = Path("/work/initramfs.cpio.xz").read_bytes()
initrd_sha = hashlib.sha256(initramfs_xz).hexdigest()
dtb_raw = Path("/work/sm8750-lenovo-elden.dtb").read_bytes()
kernel_raw = Path("/work/Image-v2").read_bytes()
kernel_gz = gzip.compress(kernel_raw, compresslevel=9, mtime=0)
cmdline = (
    f"rdinit=/init erhai.installer=1 console=tty0 panic=10 softlockup_panic=1 "
    f"cpuidle.off=1 deferred_probe_timeout=-1 erhai.initrd_sha256={initrd_sha}"
).encode("ascii")

v2_payload = bld.write_v2_boot(kernel_gz, initramfs_xz, dtb_raw, cmdline)
assert len(v2_payload) <= bld.MAX_PAYLOAD_BYTES, f"v2 too large: {len(v2_payload)}"

kernel_image = Path("/work/Image-gki-v4").read_bytes()
assert initramfs_xz in kernel_image, "Relinked Image missing initramfs.cpio.xz!"
assert dtb_raw in kernel_image, "Relinked Image missing sm8750-lenovo-elden.dtb!"
v4_payload = bld.write_gki_v4_boot(kernel_image)
assert len(v4_payload) <= bld.MAX_PAYLOAD_BYTES, f"v4 too large: {len(v4_payload)}"

dist = Path("/work/dist")
dist.mkdir(parents=True, exist_ok=True)
v2_out = dist / "elden-installer.img"
v2_out.write_bytes(v2_payload)
v2_sha = hashlib.sha256(v2_payload).hexdigest()
(dist / "elden-installer.sha256").write_text(f"{v2_sha}  elden-installer.img\n")

v4_out = dist / "elden-installer-gki-v4.img"
v4_out.write_bytes(v4_payload)
v4_sha = hashlib.sha256(v4_payload).hexdigest()
(dist / "elden-installer-gki-v4.sha256").write_text(f"{v4_sha}  elden-installer-gki-v4.img\n")

# 6. Mandatory post-pack unpack audit on BOTH final images
for p in (v2_out, v4_out):
    rep = bld.audit_installer_image_file(
        p, elden_repo=Path("/elden-repo"), prebuilt_sums_path=Path("/work/prebuilt.sha256")
    )
    assert rep["ok"], f"FINAL IMAGE AUDIT FAILED for {p.name}: {rep['errors']}"
    print(
        f"PASS ✅ Final image audit {p.name}: format={rep['format']} "
        f"ui_bin={rep['ui_bin_sha256'][:12]} ui_src={rep['ui_src_sha256'][:12]} "
        f"screens={len(rep['server_screens'])}",
        flush=True,
    )

ui_bin_bytes = Path("/work/initramfs-root/opt/erhai/ui/erhai-installer-ui").read_bytes()
mods = [m for m in os.environ.get("MOD_LIST", "").split(",") if m]
meta = {
    "board": "elden",
    "version": os.environ["VERSION"],
    "kernel_raw_bytes": len(kernel_raw),
    "kernel_gz_bytes": len(kernel_gz),
    "kernel_sha256": hashlib.sha256(kernel_raw).hexdigest(),
    "dtb_bytes": len(dtb_raw),
    "dtb_sha256": hashlib.sha256(dtb_raw).hexdigest(),
    "initramfs_xz_bytes": len(initramfs_xz),
    "initramfs_sha256": initrd_sha,
    "ui_src_sha256": bld.compute_elden_ui_source_sha256(Path("/elden-repo/scripts/builder/elden-ui")),
    "ui_bin_sha256": hashlib.sha256(ui_bin_bytes).hexdigest(),
    "payload_bytes": len(v2_payload),
    "payload_sha256": v2_sha,
    "boot_partition_bytes": bld.BOOT_PARTITION_BYTES,
    "free_avb_bytes": bld.BOOT_PARTITION_BYTES - len(v2_payload),
    "modules": mods,
    "cmdline": cmdline.decode("ascii"),
    "gki_v4_payload_bytes": len(v4_payload),
    "gki_v4_payload_sha256": v4_sha,
    "gki_v4_free_avb_bytes": bld.BOOT_PARTITION_BYTES - len(v4_payload),
}
(dist / "elden-installer-build.json").write_text(json.dumps(meta, indent=2) + "\n")
print(f"PASS BUILT v2={len(v2_payload):,} B (sha={v2_sha[:12]}) + v4={len(v4_payload):,} B (sha={v4_sha[:12]})")
PY

chown -R "$HOST_UID:$HOST_GID" /work/dist /work/Image-gki-v4 /work/initramfs.cpio.xz /work/Image-v2 /work/initramfs-root/opt/erhai /work/initramfs-root/bin/erhai-net /work/initramfs-root/lib/modules /work/initramfs-root/init /work/initramfs-root/etc/erhai-installer.json /ui-cache/ui-obj
