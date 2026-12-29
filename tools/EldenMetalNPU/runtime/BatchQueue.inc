// SPDX-License-Identifier: BSD-2-Clause-Patent
namespace elden::compute {
// Split along independent output planes. Always check one shared plane.
// Each wave owns the entire ring until its store is ordered on the GPU.
template<class Submit>
bool executePlanes(const Segment &s,adreno::Device *gpu,adreno::Queue *queue,Submit submit) {
    if (busy.test_and_set(std::memory_order_acquire)) return false;
    Guard guard;
    ++generation;
    auto &dma=elden::queueSession();
    const auto &p=s.planes;
    int state=s.planeCosts->qualified.load();
    if (disabled || !dma.queued || state<0) return false;
    const bool audit=!state || mode()==Mode::Audit;
    const auto geometry=eldenTilePlan((p.rows+31)/32,(p.cols+31)/32,p.depth/32);
    const uint64_t first=dma.serial+1,start=mach_absolute_time();
    uint64_t last=0,prefix=0,service=0;
    auto join=[&](uint64_t f) {
        return f && adreno::wait(gpu,queue,f,UINT64_MAX) && !adreno::lost(gpu) && !adreno::newestFault(queue);
    };
    auto abort=[&] {
#ifndef ELDEN_NPU_RELEASE
        disabled=true;
#endif
        if (last) (void)join(last);
        (void)dma.drain();
        if constexpr (traceQueue) fprintf(stderr,"QUEUE fallback at %llu\n",(unsigned long long)dma.serial);
        return false;
    };
    for (unsigned w=0;w<p.waves();w++) {
#ifdef ELDEN_NPU_RELEASE
        if (!dma.begin(p.width(w))) return abort();
#endif
        // The previous store ends with an all-units barrier. Reuse
        // its slots only after this barrier, in the same GPU submission.
        const auto previous=!w ? nullptr : audit ? s.checks[w-1] : s.stores[w-1];
        auto pack=last=submit(previous,s.prepares[w]);
        if (!pack) return abort();
        if (!w) {
            prefix=submit(nullptr,audit?s.commands:s.prefix);
            if (!prefix) return abort();
            last=prefix;
        }
        if (!join(pack) || (!w && mode()==Mode::Serial && !join(prefix))) return abort();
        for (unsigned j=0;j<p.width(w);j++) if (!dma.post(j,geometry)) return abort();
        for (unsigned j=0;j<p.width(w);j++) {
            uint64_t v[ELDEN_QFIELDS]={};
            if (!dma.pop(v) || v[0]!=first+4*w+j) return abort();
            service+=v[5]+v[6]+v[7];
            if constexpr (traceQueue) fprintf(stderr,"BJOB %llu %u %llu %llu %llu %llu %llu %llu\n",v[0],j,v[1],v[2],v[4],v[5],v[6],v[7]);
        }
        if (w+1==p.waves()) {
            last=submit(nullptr,audit?s.checks[w]:s.stores[w]);
            if (!last) return abort();
        }
    }
    if (!join(last)) return abort();
    double norm=0,diff=0,peak=0;
    bool valid=true;
    auto *stats=static_cast<const uint8_t *>(s.conversion.contents);
    for (unsigned i=0;i<p.rows*p.remote;i++) {
        float row[4];
        memcpy(row,stats+16*i,sizeof row);
        valid&=row[3]==0 && std::isfinite(row[2]);
        norm+=row[0];diff+=row[1];peak=std::max(peak,double(row[2]));
    }
    double rms=std::sqrt(diff/std::max(1e-30,norm));
    valid&=std::isfinite(rms) && std::isfinite(norm) && norm>0 &&
        rms<=0.001 && peak<=0.002*std::sqrt(norm)+0.0001;
    if (!valid) s.planeCosts->qualified=-1;
    else if (audit) s.planeCosts->qualified=1;
    uint64_t t[2];
    memcpy(t,s.stamps.contents,sizeof t);
    auto finish=mach_absolute_time();
    uint64_t a=adreno::hostTime(gpu,t[0]),b=adreno::hostTime(gpu,t[1]);
    // Exclude preceding producer grids submitted together with the first pack.
    uint64_t tick=0;
    memcpy(&tick,stats+p.remote*p.rows*16,8);
    auto begin=adreno::hostTime(gpu,tick);
    auto elapsed=micros(finish-(begin>=start && begin<=a ? begin : start));
    auto gpuUs=b>a ? micros(b-a) : 0ull;
    if (valid && gpuUs && b<=finish && mode()==Mode::Parallel)
        s.planeCosts->observe(p,audit,gpuUs,service,elapsed);
    if constexpr (traceQueue) fprintf(stderr,"BATCH_RUN %llu %u %u %u %u %u %u %u %llu %llu %llu %.8g %.8g\n",
            first,p.rows,p.cols,p.depth,p.batches,p.remote,unsigned(audit),unsigned(valid),
            gpuUs,service,elapsed,rms,peak);
    return audit || valid;
}
} // namespace elden::compute
