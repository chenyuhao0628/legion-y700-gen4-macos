// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#if !defined(ELDEN_GPU_PROFILE) || !defined(ELDEN_ISOLATED_COMPARE)
#error "This probe is restricted to isolated GPU-only diagnostics"
#endif
#include "IR3Stats.h"
#include <atomic>
#include <cstdlib>
#include <vector>

// Timestamps live in this recording's existing argument blocks until finish.
// Never add a command buffer, submit, poll, or inspect any application memory.
namespace elden::compute {
inline unsigned sampleRate() {
    static const unsigned rate=[] {
        const char *p=std::getenv("ELDEN_PROFILE_RATE");
        if (!p || !*p) return 0u;
        char *end=nullptr;
        auto n=std::strtoul(p,&end,10);
        return *end || n>65536 ? 0u : unsigned(n);
    }();
    return rate;
}

struct GPUProfile {
    struct Sample {
        uint64_t pipeline;
        uint32_t groups[3],threads[3],bytes,m,n,k;
        const void *stamp;
    };
    std::vector<Sample> samples;
    unsigned seen=0,skipped=0,redirected=0;
    static bool selected(unsigned rate) {
        // Hash the global ordinal so a regular model cadence cannot phase
        // lock to a fixed sampling stride. Include all grids at rate=1.
        static std::atomic<uint32_t> seq{0};
        uint32_t v=seq.fetch_add(1,std::memory_order_relaxed);
        v=(v^(v>>16))*0x7feb352du;
        v=(v^(v>>15))*0x846ca68bu;
        return ((v>>16)^v)%rate==0;
    }
    template<class Pipeline>
    uint64_t before(Upkeep &memory,VkCommandBuffer cb,Pipeline *p,const adreno::Dispatch &job,
                    const uint32_t *shape) {
        const unsigned rate=sampleRate();
        if (!rate) return 0;
        ++seen;
        if (job.indirect || samples.size()>=8192) {++skipped;return 0;}
        if (!selected(rate)) return 0;
        static std::atomic<uint64_t> next{0};
        auto &key=p->_profileID;
        uint64_t id=key.load();
        if (!id) {
            const auto ticket=next.fetch_add(1)+1;
            if (key.compare_exchange_strong(id,ticket)) {
                id=ticket;
                traceIR3(p->_device->_gpu->handle,p->_pipeline,id);
                // Function names identify the selected shader for diagnosis
                // only. Do not record labels, addresses or argument contents.
                const char *s=p->_descriptor.computeFunction.name.UTF8String;
                char entry[97]{};
                if (s) for (size_t i=0;i<sizeof entry-1 && s[i];++i) {
                    char c=s[i];
                    entry[i]=(c>='a' && c<='z') || (c>='A' && c<='Z') || (c>='0' && c<='9') ? c : '_';
                }
                std::fprintf(stderr,"GPUKERNEL %llu entry=%s logical=%u static_tg=%u\n",
                             id,*entry ? entry : "unknown",unsigned(p.threadExecutionWidth),p->_threadgroupBytes);
            }
        }
        auto clocks=memory.allocate(16);
        std::memset(clocks.contents,0,16); // pooled blocks can still hold older timestamps
        auto &r=samples.emplace_back();
        r.pipeline=id;r.stamp=clocks.contents;r.bytes=job.threadgroupBytes;
        for (int j=0;j<3;++j) {
            const auto size=job.threadsPerThreadgroup[j],n=job.threadsPerGrid[j];
            r.threads[j]=size;
            r.groups[j]=n && size ? n/size+unsigned(n%size!=0) : job.threadgroups[j];
        }
        r.m=shape ? shape[0] : 0;r.n=shape ? shape[1] : 0;r.k=shape ? shape[2] : 0;
        // Drain previous work before reading the start counter. Both
        // boundaries cost a WFI, so measure the uninstrumented control too.
        adreno::writeTimestamp(cb,clocks.address,true);
        return clocks.address+8;
    }
    void finish(bool ok) {
        if (seen || redirected) {
            static std::atomic<uint64_t> serial{0};
            const auto rec=serial.fetch_add(1)+1;
            for (const auto &r:samples) {
                uint64_t ticks[2]{};
                if (ok) std::memcpy(ticks,r.stamp,sizeof ticks);
                const auto &g=r.groups,&t=r.threads;
                auto ns=ticks[0] && ticks[1]!=UINT64_MAX && ticks[1]>ticks[0] ? adreno::nanoseconds(ticks[1]-ticks[0]) : 0;
                std::fprintf(stderr,"GPUJOB %llu %llu groups=%u,%u,%u threads=%u,%u,%u tg=%u mnk=%u,%u,%u ns=%llu\n",
                    rec,r.pipeline,g[0],g[1],g[2],t[0],t[1],t[2],r.bytes,r.m,r.n,r.k,ns);
            }
            std::fprintf(stderr,"GPUCB %llu seen=%u sampled=%zu skipped=%u redirected=%u ok=%u\n",
                         rec,seen,samples.size(),skipped,redirected,unsigned(ok));
        }
        samples.clear();seen=skipped=redirected=0;
    }
};
} // namespace elden::compute
