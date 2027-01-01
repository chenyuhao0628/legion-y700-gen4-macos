#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Create an isolated Y700 source tree. No checkout changes, building, signing or device I/O."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import tomllib

HERE = Path(__file__).resolve().parent
# Start from the same clean Git commit as scripts/run_upstream_host_tests.sh.
ELDEN = HERE.parents[2]
BASE = "7e6ee045c7da64aacc8f24fb7ec8e6a7ea2e34e0"
METAL = "13d1782c909ceb9c2be45ab45d6e3fd8f5826193"
# snwct, yzddmr6/onepluspad-2pro-macos#510, 53c686a6b673e1479d9b1296edbf9a1bf57986ce.
UPSTREAM = "8f2c1ea8f94b10b6b0ba2e23e86227a986da725690dba858022eaef9a8864ef8"
SUPPORT = "6fe4ccf7023ea537ea66ff22785fe0badea11fe16c5dd24c9376a050d79e73d5"
HARDWARE = "a83cb01a1e495aab637e3f7f53e62ecd7dc063d08e95b64df828856c069176cf"
POWER = "drivers/soc/power/Sm8750Power"
SENSORS = "drivers/soc/sensors/Sm8750Sensors"


def swap(text, before, after):
    if text.count(before) != 1:
        raise ValueError("unexpected source around " + before)
    return text.replace(before, after)


def hardware(source):
    # Select only the pinned includes, hardware constants, MMIO, SMMU, SMEM,
    # PAS firmware, IPCC sends and power helpers. Omit the auto-start thread,
    # IRQ changes, async queue, DMA clients and all user-controlled RPC.
    lines = source.splitlines(keepends=True)

    def take(*ranges):
        return "".join("".join(lines[a-1:b]) for a, b in ranges)

    result = (take((1, 1)) + "// Hardware helpers from snwct #510 (BSD-2-Clause-Patent).\n" +
              take((5, 13), (15, 29), (43, 67)) + "constexpr uint32_t kIpccSend = 0x0cu;\n" +
              take((69, 70), (73, 75)) + "constexpr uint32_t kInvokePages = elden_query::pages;\n" +
              take((81, 81), (88, 96), (98, 102), (132, 137), (139, 140)) +
              "bool gPartReady, gHandedOver;\nuint32_t gSlave, gFatalCount;\nint32_t gError;\n" +
              take((153, 156), (159, 159), (163, 224), (245, 279), (285, 303), (305, 310),
                   (312, 350), (376, 538), (572, 632), (639, 721)) + "} // namespace\n")
    result = swap(result, "volatile uint8_t *in = item(kItemIn);", """uint32_t length = 0;
        volatile uint8_t *in = item(kItemIn, &length);
        if (length < QCOM_SMP2P_ITEM_BYTES) return;""")
    result = swap(result, "if (!gPtVa || !gPtPa ||", "if (!gPtVa || gPtPa < (1ull << 32) ||")
    result = swap(result, "    uint32_t mapped = 0;", "    uint32_t mapped = 0, adopted = 0;")
    result = swap(result, "if ((p + kPage - 1) >> bits) {", """if (!elden_dma::owned(p,bits,pmap_valid_address)) {
                say("DMA page rejected index=%u high=%u managed=%u bits=%u",mapped,
                    unsigned(p>>32),unsigned(pmap_valid_address(p)),bits);""")
    result = swap(result, "            l3[firstPage + mapped++]",
                  "            if (p < (1ull<<32)) ++adopted;\n            l3[firstPage + mapped++]")
    result = swap(result, "    cleanToPoc(l3 + firstPage,",
                  '    say("DMA pages mapped=%u adopted=%u",mapped,adopted);\n    cleanToPoc(l3 + firstPage,')
    result = swap(result, "if (!phys || (phys & 0xfff)) {\n        buf->release();",
                  "if (!va || !phys || (phys & 0xfff)) {\n        buf->complete();\n        buf->release();")
    result = swap(result, "if (!i.meta || i.meta->prepare() != kIOReturnSuccess) return false;",
                  """if (!i.meta) return false;
    if (i.meta->prepare() != kIOReturnSuccess) { i.meta->release(); i.meta = nullptr; return false; }""")
    result = swap(result, "if (qcom_mdt_metadata(&i.mdt,", "if (!va || qcom_mdt_metadata(&i.mdt,")
    result = swap(result, "kIovaBase, kWindowBytes,", "kIovaBase, kInvokeBytes,")
    result = swap(result, """    if (sm8750_fw_open(path, &i.file, &i.size)) return false;
    return qcom_mdt_parse(&i.mdt, i.size, sm8750_fw_read, i.file) == 0;""",
                  """    int rc = sm8750_fw_open(path, &i.file, &i.size);
    if (rc) { say("%s: open failed %d", path, rc); return false; }
    rc = qcom_mdt_parse(&i.mdt, i.size, sm8750_fw_read, i.file);
    if (rc) say("%s: parse failed %d", path, rc);
    return !rc;""")
    result = swap(result, "sm8750_scm_kernel_give(&gScmShared);\n    if (ok) say(",
                  "sm8750_scm_kernel_give(&gScmShared);\n    if (initialized && !ok) shutdownPas(pas);\n    if (ok) say(")
    # v1 has separate ARC voters. PAS 18 must not overwrite the SoCCP,
    # display or HLOS floor. Level zero releases only our own vote.
    result = swap(result, "sm8750_rpmh_proxy_arc(uint32_t addr,",
                  "sm8750_rpmh_proxy_arc(uint32_t voter, uint32_t addr,")
    result = swap(result, "sm8750_rpmh_proxy_arc(resource.address, index)",
                  "sm8750_rpmh_proxy_arc(kPasCdsp, resource.address, index)")
    result = swap(result, "sm8750_rpmh_proxy_arc(gArcAddrs[i], 0xffffffffu)",
                  "sm8750_rpmh_proxy_arc(kPasCdsp, gArcAddrs[i], 0)")
    return swap(result, "if (ok && i.mdt.relocatable)", "const bool initialized = ok;\n    if (ok && i.mdt.relocatable)")


def add_query(root, release=False):
    power, sensors = root / POWER, root / SENSORS
    upstream = power / "Sm8750Cdsp.cpp"
    if upstream.exists():
        data = hardware(upstream.read_text()).encode()
        upstream.unlink()
    else:
        data = (HERE / "CdspHardware.inc").read_bytes()
    if hashlib.sha256(data).hexdigest() != HARDWARE:
        raise ValueError("unexpected CDSP hardware helper digest")
    (power / "CdspHardware.inc").write_bytes(data)
    for file in ("CdspProbe.cpp", "Query.h", "ProbeABI.h", "DmaRange.h"):
        shutil.copyfile(HERE / file, power / file)
    for file in ("SensorClient.inc", "ProbeABI.h"):
        shutil.copyfile(HERE / file, sensors / file)
    build = root / "drivers/soc/adsp/compile.py"
    build.write_text(swap(build.read_text(), "sources = ['Sm8750Adsp.cpp',",
                          "sources = ['Sm8750Adsp.cpp', 'CdspProbe.cpp',"))
    src = sensors / "Sm8750Sensors.cpp"
    text = swap(src.read_text(), "class Sm8750Sensors : public IOService {",
                """#include <IOKit/IOUserClient.h>
class Sm8750Sensors : public IOService {""")
    text = swap(text, "OSDeclareDefaultStructors(Sm8750Sensors)", """OSDeclareDefaultStructors(Sm8750Sensors)
  IOReturn newUserClient(task_t, void *, UInt32, OSDictionary *, IOUserClient **) override;""")
    text = swap(text, "uint32_t gMappedBank;", "elden_sensor::Plan gSensorPlan{};\nuint32_t gMappedBank;")
    text = swap(text, "  __atomic_store_n(&gMappedBank,",
                "  gSensorPlan = p;\n  __atomic_store_n(&gMappedBank,")
    text = swap(text, "volatile uint32_t gChannelUp, gChannelUps;",
                '#include "ProbeABI.h"\nvolatile uint32_t gChannelUp, gChannelUps, gSensorRpcReady, gSensorArmed;')
    if release:
        # The normal sensor service starts even when Toolkit is absent.
        text = swap(text, "  surveySmmu();",
                    "  surveySmmu();\n  setProperty(ELDEN_NPU_ABI, kOSBooleanTrue);")
        for folder in (power, sensors):
            with (folder / "ProbeABI.h").open("a") as header:
                header.write("\n#define ELDEN_NPU_RELEASE 1\n")
    else:
        text = swap(text, "  surveySmmu();", """  // No SMMU survey or bind at boot on the diagnostic kernel.
  setProperty(ELDEN_SENSOR_WAITING, kOSBooleanTrue);""")
        text = swap(text, '  stage(3, "the file service: attach when the guard allows, then serve");',
                    """  // Restore the known-good next boot before the operator releases this gate.
  while (!__atomic_load_n(&gSensorArmed, __ATOMIC_ACQUIRE)) waitEvents(&gRpcEvents, 1000);
  setProperty(ELDEN_SENSOR_WAITING, kOSBooleanFalse);
  stage(3, "the file service: attach when the guard allows, then serve");""")
        text = swap(text, "void surveySmmu()", "[[maybe_unused]] void surveySmmu()")
    text = swap(text, "  __atomic_store_n(&gChannelUp,",
                "  if (!up) __atomic_store_n(&gSensorRpcReady, 0u, __ATOMIC_RELEASE);\n  __atomic_store_n(&gChannelUp,")
    text = swap(text, "void fileServiceStopped()\n{", """void fileServiceStopped()
{
  __atomic_store_n(&gSensorRpcReady, 0u, __ATOMIC_RELEASE);
  gSelf->setProperty(ELDEN_SENSOR_READY, kOSBooleanFalse);""")
    text = swap(text, "    if (gCore->status.attaches != attaches)", """    if (gCore->status.stage >= SsrStListen &&
        __atomic_load_n(&gMappedBank, __ATOMIC_ACQUIRE) &&
        !__atomic_exchange_n(&gSensorRpcReady, 1u, __ATOMIC_ACQ_REL))
      setProperty(ELDEN_SENSOR_READY, kOSBooleanTrue);
    if (gCore->status.attaches != attaches)""")
    src.write_text(text + '\n#include "SensorClient.inc"\n')


def add_tensor(root, hmx=False, queue=False):
    power, sensors = root / POWER, root / SENSORS
    subprocess.run(["bash", HERE/"hexagon.sh", *(["--queue" if queue else "--hmx"] if hmx else [])], check=True)
    data = (HERE.parent/"build/libelden_mix_skel.so").read_bytes()
    if len(data) > 32768 or data[:6] != b"\x7fELF\x01\x01" or data[18:20] != b"\xa4\x00":
        raise ValueError("expected ELF32 little-endian Hexagon module")
    cfg = tomllib.loads((HERE.parents[2]/"config/elden_config.toml").read_text())
    digest = bytes.fromhex(cfg["firmware"]["cdsp_user_shell_sha256"])
    if len(digest) != 32:
        raise ValueError("invalid CDSP factory shell checksum")
    (power/"ModuleImage.h").write_text(
        "// SPDX-License-Identifier: BSD-2-Clause-Patent\nstatic const uint8_t kEldenModule[] = {\n" +
        ",\n".join(",".join(map(str,data[i:i+32])) for i in range(0,len(data),32)) + "\n};\n" +
        "static const uint8_t kShellDigest[] = {" + ",".join(map(str,digest)) + "};\n")
    for f in ("UserPd.h","UserTransport.inc","ModuleFile.h","mix.h"):
        shutil.copyfile(HERE/f, power/f)
    for folder in (sensors,power):
        header = folder/"ProbeABI.h"
        header.write_text(header.read_text() + "\n#define ELDEN_MIX_ENABLED 1\n")
    if hmx:
        shutil.copyfile(HERE/"matrix.h",power/"matrix.h")
        for folder in (sensors,power):
            header = folder/"ProbeABI.h"
            header.write_text(header.read_text() + "#define ELDEN_HMX_ENABLED 1\n")
    hw = power/"CdspHardware.inc"
    body = swap(hw.read_text(),"kInvokePages = elden_query::pages;",
                "kInvokePages = elden_pd::total / 4096;")
    body = swap(body, "            l3[firstPage + mapped++] = (p & kOutMask) | kDescPageCoherent;",
                """            unsigned index = firstPage + mapped++;
            l3[index] = (p & kOutMask) | elden_pd::attributes(index*kPage,kDescPageCoherent);""")
    hw.write_text(body)


def add_shared_dma(root, queue=False, release=False):
    power, sensors = root / POWER, root / SENSORS
    shutil.copyfile(HERE/"DmaBuffer.inc", power/"DmaBuffer.inc")
    for folder in (sensors, power):
        with (folder/"ProbeABI.h").open("a") as f:
            f.write("#define ELDEN_SHARED_DMA 1\n")
    if queue:
        for name in ("ResidentQueue.inc","ArenaBinding.inc"):
            shutil.copyfile(HERE/name,power/name)
        for folder in (sensors,power):
            path=folder/"ProbeABI.h"
            path.write_text(path.read_text().replace("#pragma once", "#pragma once\n#define ELDEN_RESIDENT_QUEUE 1"))
    hw = power/"CdspHardware.inc"
    text = swap(hw.read_text(), "bool prepareSmmu() {", '#include "DmaBuffer.inc"\n\nbool prepareSmmu() {')
    if release:
        # The release daemon binds a verified arena before its first queue
        # command. Leave the data window unmapped between clients.
        text = swap(text, "gInvokeBuf, invokeFirst, kInvokePages,", "gInvokeBuf, invokeFirst, ELDEN_MAP_OFFSET/kPage,")
        text = swap(text, "    cleanToPoc(gPtVa, kTableBytes);", """    memset(gPtVa+1024+ELDEN_MAP_OFFSET/kPage,0,ELDEN_MAP_LENGTH/kPage*sizeof(*gPtVa));
    cleanToPoc(gPtVa, kTableBytes);""")
        hw.write_text(text)
        return
    text = swap(text, "    uint32_t invokeFirst = 0;", """    if (!preparePanel()) {
        strlcpy(gText, "CDSP panel allocation failed", sizeof gText);
        return false;
    }
    uint32_t invokeFirst = 0;""")
    text = swap(text, "gInvokeBuf, invokeFirst, kInvokePages,", "gInvokeBuf, invokeFirst, ELDEN_MAP_OFFSET/kPage,")
    text = swap(text, "    cleanToPoc(gPtVa, kTableBytes);", """    if (!mapDescriptorToL3(panelBuffer,ELDEN_MAP_OFFSET/kPage,ELDEN_MAP_LENGTH/kPage,gSmmuPlan.pasize)) {
        strlcpy(gText, "CDSP panel L3 map failed", sizeof gText);
        return false;
    }
    cleanToPoc(gPtVa, kTableBytes);""")
    hw.write_text(text)


def stage(repo, patch, destination, caps, mix=False, hmx=False, shared_dma=False, queue=False, release=False):
    queue = queue or release
    shared_dma = shared_dma or queue
    hmx = hmx or shared_dma
    mix = mix or hmx
    caps = caps or mix
    repo, destination = repo.resolve(), destination.resolve()
    if destination.exists() or destination.is_relative_to(repo):
        raise ValueError("provide a new destination outside the upstream tree")
    # The optional original diff is accepted only for reproducing the source extraction.
    diff = (patch or HERE / "cdsp-support.patch").read_bytes()
    if hashlib.sha256(diff).hexdigest() != (UPSTREAM if patch else SUPPORT):
        raise ValueError("unexpected upstream #510 diff digest")
    git = ["git", "-C", str(repo)]

    def oid(spec):
        return subprocess.check_output(git + ["rev-parse", spec], text=True).strip()

    commit = oid("HEAD")
    if commit != BASE:
        raise ValueError("need the unmodified upstream v1.1.0 checkout at " + BASE)
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination.parent) as td:
        root = Path(td) / "staged"
        root.mkdir()
        archive = Path(td) / "src.tar"
        subprocess.run(git + ["archive", "-o", str(archive), commit], check=True)
        subprocess.run(["tar", "xf", str(archive)], cwd=root, check=True)
        env = {**os.environ, "GIT_CEILING_DIRECTORIES": td}

        def apply(data, includes=()):
            args = ["git", "apply", "--no-index", *["--include="+p for p in includes]]
            subprocess.run(args, cwd=root, env=env, input=data, check=True)

        patches = ELDEN / "patches/v1.1.0-elden"
        for name in (patches / "series").read_text().splitlines():
            if name and not name.startswith("#"):
                if name != Path(name).name or not name.endswith(".patch"):
                    raise ValueError("invalid board patch name")
                apply((patches / name).read_bytes())
        shutil.copytree(ELDEN / "boards/elden", root / "boards/elden",
                        ignore=shutil.ignore_patterns(".DS_Store", "__pycache__"))
        pin = tomllib.loads((root / "pins/turnipmetal.lock.toml").read_text())
        if pin["source"]["commit"] != METAL:
            raise ValueError("unexpected TurnipMetal revision")
        apply((HERE / "sensors.patch").read_bytes())
        shutil.copyfile(HERE / "SensorWindow.h", root / SENSORS / "SensorWindow.h")
        source = root / SENSORS / "Sm8750Sensors.cpp"
        code = swap(source.read_text(), "  auto rc = elden_sensor::bind(",
                    "  elden_sensor::Readback error{};\n  auto rc = elden_sensor::bind(")
        code = swap(code, "dsb();}, nowMs);", "dsb();}, nowMs, &error);")
        code = swap(code, "int opPrepare(void *) {return applySmmu();}", """elden_sensor::Attempt gBindAttempt;
int opPrepare(void *) {return gBindAttempt.prepare(applySmmu);}""")
        code = swap(code, "    if (!ssr_core_step(gCore)) {\n      fileServiceStopped();", """    if (!ssr_core_step(gCore)) {
      fileServiceStopped();
      if (gCore->status.stage == -SsrStSmmu) {
        note("sensor DMA disabled for this boot, no further mapping attempts");
        return;
      }""")
        code = swap(code, "  if (rc != elden_sensor::Result::installed) return -5;", r"""  if (rc != elden_sensor::Result::installed) {
    IOLog("Sm8750Sensors: S1 declined bank=%u result=%u offset=%#x mismatch=%#x\n",
          p.bank, unsigned(rc), error.offset, error.observed ^ error.expected);
    return -5;
  }""")
        source.write_text(code)
        include = [POWER + "/Sm8750CdspWire.h", POWER + "/Sm8750CdspSmmu.h", POWER + "/tests/cdsp_host.cpp"]
        if caps:
            include += [POWER + "/Sm8750Cdsp.cpp", "drivers/common/include/Sm8750ScmLock.h",
                        "drivers/common/scm/Sm8750Scm.c", "drivers/common/scm/Sm8750Scm.h",
                        "drivers/soc/adsp/ErhaiAdsp.json"]
        apply(diff, include)
        if caps:
            add_query(root, release)
        if mix:
            add_tensor(root, hmx, queue)
        if shared_dma:
            add_shared_dma(root, queue, release)
        if not (root / POWER / "Sm8750CdspWire.h").is_file():
            raise ValueError("upstream patch was skipped")
        root.rename(destination)
    print("Created isolated", "tensor" if mix else "sensor + capability" if caps else "sensor-only", "tree", destination)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo", type=Path)
    parser.add_argument("diff", type=Path, nargs="?", help="optional original #510 diff for source comparison")
    parser.add_argument("destination", type=Path)
    parser.add_argument("--caps", action="store_true", help="include the opt-in kernel diagnostic")
    parser.add_argument("--mix", action="store_true", help="include fixed on-device V79 tensor support (implies --caps)")
    parser.add_argument("--hmx", action="store_true", help="opt-in V79 matrix session (implies --mix)")
    parser.add_argument("--shared-dma", action="store_true", help="privileged lab DMA session (implies --hmx)")
    parser.add_argument("--queue", action="store_true", help="isolated resident HMX queue (implies --shared-dma)")
    parser.add_argument("--release", action="store_true", help="resident queue, independent sensor startup")
    args = parser.parse_args()
    stage(args.repo, args.diff, args.destination, args.caps, args.mix, args.hmx, args.shared_dma, args.queue, args.release)
