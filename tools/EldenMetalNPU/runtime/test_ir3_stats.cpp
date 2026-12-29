// SPDX-License-Identifier: BSD-2-Clause-Patent
// Offline only. Link against the matching host libturnip.a, with the Mesa
// compiler include flags, to exercise Turnip's actual statistic exporter.
#include "tu_pipeline.h"
#include "tu_device.h"
#include "ir3/ir3_compiler.h"
#include "IR3Stats.h"
#include <string>

int main() {
    static tu_device device{};
    static tu_pipeline pipeline{};
    static struct fd_dev_info info{};
    static ir3_compiler compiler{};
    info.threadsize_base=64;
    compiler.info=&info;
    device.compiler=&compiler;
    device.vk.base.type=VK_OBJECT_TYPE_DEVICE;
    pipeline.base.type=VK_OBJECT_TYPE_PIPELINE;
    auto dev=tu_device_to_handle(&device);
    auto handle=tu_pipeline_to_handle(&pipeline);
    FILE *output=std::tmpfile();
    if (!output) return 1;
    util_dynarray_init(&pipeline.executables,nullptr);
    auto trace=[&](uint64_t id) {elden::compute::traceIR3(dev,handle,id,output);};
    trace(1); // absent
    tu_pipeline_executable exe{};
    exe.stage=MESA_SHADER_COMPUTE;
    auto &s=exe.stats;
    s.double_threadsize=true;
    s.max_waves=8;s.max_reg=21;s.max_half_reg=-1;
    s.instrs_count=711;s.nops_count=48;s.mov_count=2;s.cov_count=7;
    s.ldp_count=26;s.stp_count=14;s.ss=8;s.sy=9;
    s.sstall=76;s.systall=87;s.loops=3;s.sizedwords=1360;s.preamble_instrs_count=25;
    for (unsigned i=0;i<8;i++) s.instrs_per_cat[i]=10+i;
    util_dynarray_append(&pipeline.executables,exe);
    trace(4294967297ull);
    util_dynarray_append(&pipeline.executables,exe);
    trace(2); // ambiguous
    util_dynarray_clear(&pipeline.executables);
    exe.stage=MESA_SHADER_FRAGMENT;
    util_dynarray_append(&pipeline.executables,exe);
    trace(3); // wrong stage
    util_dynarray_fini(&pipeline.executables);
    std::rewind(output);
    char bytes[1024];
    const auto n=std::fread(bytes,1,sizeof bytes,output);
    std::fclose(output);
    const std::string expected=
        "IR3 1 ok=0\n"
        "IR3 4294967297 ok=1 wave=128 waves=8 regs=22 half=0 inst=711 nop=48 mov=2 cov=7"
        " ldp=26 stp=14 ss=8 sy=9 ssstall=76 systall=87 loops=3 dwords=1360 preamble=25"
        " cat0=10 cat1=11 cat2=12 cat3=13 cat4=14 cat5=15 cat6=16 cat7=17\n"
        "IR3 2 ok=0\nIR3 3 ok=0\n";
    if (std::string(bytes,n)!=expected) return 2;
    std::puts("PASS Turnip IR3 exporter, 64-bit pipeline ID and missing statistics");
}
