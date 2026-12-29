// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vulkan/vulkan_core.h>

// Private, statically linked Turnip entry points only. This backend consumes
// precompiled shader blobs and always copies variant->info into its executable,
// including on a cache hit. No Vulkan loader, capture flag or recompile.
extern decltype(vkGetPipelineExecutablePropertiesKHR) tu_GetPipelineExecutablePropertiesKHR;
extern decltype(vkGetPipelineExecutableStatisticsKHR) tu_GetPipelineExecutableStatisticsKHR;

namespace elden::compute {
// Once per live compute pipeline. Waves are a static ceiling, not measured
// residency. LDP/STP count private components, not necessarily RA spills.
inline void traceIR3(VkDevice device,VkPipeline pipeline,uint64_t id,FILE *out=stderr) {
    static constexpr struct {const char *name,*key;} fields[]={
        {"Max Waves Per Core","waves"},{"Registers used","regs"},{"Half-registers used","half"},
        {"Instruction Count","inst"},{"NOPs Count","nop"},{"MOV Count","mov"},{"COV Count","cov"},
        {"LDP Count","ldp"},{"STP Count","stp"},{"Instructions with SS sync bit","ss"},
        {"Instructions with SY sync bit","sy"},{"Estimated cycles stalled on SS","ssstall"},
        {"Estimated cycles stalled on SY","systall"},{"Loops","loops"},{"Code size","dwords"},
        {"Preamble Instruction Count","preamble"},{"cat0 instructions","cat0"},{"cat1 instructions","cat1"},
        {"cat2 instructions","cat2"},{"cat3 instructions","cat3"},{"cat4 instructions","cat4"},
        {"cat5 instructions","cat5"},{"cat6 instructions","cat6"},{"cat7 instructions","cat7"}
    };
    auto missing=[&] {std::fprintf(out,"IR3 %llu ok=0\n",static_cast<unsigned long long>(id));};
    const VkPipelineInfoKHR info{.sType=VK_STRUCTURE_TYPE_PIPELINE_INFO_KHR,.pipeline=pipeline};
    VkPipelineExecutablePropertiesKHR props{.sType=VK_STRUCTURE_TYPE_PIPELINE_EXECUTABLE_PROPERTIES_KHR};
    uint32_t count=1;
    if (!device || !pipeline || tu_GetPipelineExecutablePropertiesKHR(device,&info,&count,&props)!=VK_SUCCESS ||
        count!=1 || props.stages!=VK_SHADER_STAGE_COMPUTE_BIT || !props.subgroupSize) return missing();
    const VkPipelineExecutableInfoKHR exe{.sType=VK_STRUCTURE_TYPE_PIPELINE_EXECUTABLE_INFO_KHR,.pipeline=pipeline};
    VkPipelineExecutableStatisticKHR stats[32]{};
    for (auto &s:stats) s.sType=VK_STRUCTURE_TYPE_PIPELINE_EXECUTABLE_STATISTIC_KHR;
    count=sizeof stats/sizeof *stats;
    if (tu_GetPipelineExecutableStatisticsKHR(device,&exe,&count,stats)!=VK_SUCCESS ||
        count>sizeof stats/sizeof *stats) return missing();
    // Match names, not table indices. Missing or malformed metadata must
    // never appear as a zero-cost kernel. Emit one line even on a shared log.
    char line[1024];
    int n=std::snprintf(line,sizeof line,"IR3 %llu ok=1 wave=%u",static_cast<unsigned long long>(id),props.subgroupSize);
    if (n<0 || size_t(n)>=sizeof line) return missing();
    for (const auto &field:fields) {
        const VkPipelineExecutableStatisticKHR *found=nullptr;
        for (unsigned i=0;i<count;i++) {
            if (std::strncmp(stats[i].name,field.name,sizeof stats[i].name)) continue;
            if (found || stats[i].format!=VK_PIPELINE_EXECUTABLE_STATISTIC_FORMAT_UINT64_KHR) return missing();
            found=&stats[i];
        }
        if (!found) return missing();
        const int written=std::snprintf(line+n,sizeof line-n," %s=%llu",field.key,
                                        static_cast<unsigned long long>(found->value.u64));
        if (written<0 || size_t(written)>=sizeof line-n) return missing();
        n+=written;
    }
    line[n++]='\n';
    std::fwrite(line,1,n,out);
}
} // namespace elden::compute
