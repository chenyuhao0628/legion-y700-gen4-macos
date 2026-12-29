// SPDX-License-Identifier: BSD-2-Clause-Patent
// GPU commands are encoded on demand, once per fence, in PanelGPU.inc.
// No pointer into the private DMA arena outlives the producer guard.
VkCommandBuffer streamStep(const Segment &,adreno::Device *,Wave,Wave,bool);
void releaseStep(const Segment &,adreno::Device *,VkCommandBuffer,bool);

struct PanelError {
    double rms=0,peak=0;
    bool check(const uint8_t *rows,bool final) {
        double norm=0,diff=0,maximum=0;
        for (unsigned i=0;i<height;i++) {
            float row[4];
            memcpy(row,rows+16*i,sizeof row);
            if (row[3]!=0 || !std::isfinite(row[2])) return false;
            norm+=row[0];diff+=row[1];maximum=std::max(maximum,double(row[2]));
        }
        if (!final) return true; // partial sums stay private, no witness yet
        const double rel=std::sqrt(diff/std::max(1e-30,norm));
        rms=std::max(rms,rel);peak=std::max(peak,maximum);
        return std::isfinite(rel) && std::isfinite(norm) && norm>0 && rel<=0.001 &&
            maximum<=0.002*std::sqrt(norm)+0.0001;
    }
};

template<class Submit,class Channel>
bool executeBands(const Segment &s,adreno::Device *gpu,adreno::Queue *queue,Submit &submit,Channel &dma) {
    const Product &p=s.product;
    const StreamPlan plan=p.stream();
    auto &qualified=s.balance->streamState(plan);
    const int state=qualified.load();
    if (state<0 || !p.halfOutput || p.rows!=height || !p.streaming() || !plan.valid() ||
        s.packets!=plan.at(0).slots() || !s.prefix || !s.commands || !s.stream ||
        !s.conversion.contents || !s.stamps.contents) return false;
    const bool audit=!state || mode()==Mode::Audit;
    const unsigned records=plan.packets();
    const uint64_t first=dma.serial+1;
    if constexpr (traceQueue) {
        const auto cost=s.balance->readCosts();
        fprintf(stderr,"LOAD %u %u %u %u %u %u %u %u %u %u\n",p.rows*p.bands,p.columns,p.depth,
                unsigned(cost.gpu),unsigned(cost.packet),s.balance->occupancy.load(),
                s.balance->conversionUs.load(),s.balance->fenceUs.load(),p.gpuColumns,records);
    }
    uint64_t last=0,ready=0,service=0,convert=0;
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
    // Wait for the first pack only. Independent GPU work can follow
    // the original prefix and overlap the first DSP wave. A rejected
    // companion submit must still retire the pack before freeing it.
    auto step=[&](Wave previous,Wave next) {
        VkCommandBuffer cb=streamStep(s,gpu,previous,next,audit);
        if (!cb) return false;
        const auto fence=submit(&cb,1,false);
        if (fence) {
            last=fence;
            if (!previous.slots()) {
                VkCommandBuffer prefix=audit ? s.commands : s.prefix;
                last=submit(&prefix,1,!audit);
            }
        }
        const bool done=join(fence);
        releaseStep(s,gpu,cb,!fence || done);
        return done && last;
    };
    const auto *raw=static_cast<const uint8_t *>(s.conversion.contents);
    const auto *stats=raw+32*ELDEN_QSLOTS;
    PanelError error;
    unsigned completed=0;
    uint64_t initial=0;
    bool valid=true;
    for (unsigned b=0;b<plan.waves();b++) {
        const Wave wave=plan.at(b);
        const unsigned n=wave.slots();
#ifdef ELDEN_NPU_RELEASE
        if (!dma.begin(n)) return abort();
#endif
        if (!b) {
            if (!step({},wave)) return abort();
            memcpy(&initial,raw,sizeof initial);
        }
        uint64_t start[ELDEN_QSLOTS]{},stop[ELDEN_QSLOTS]{},v[ELDEN_QSLOTS][ELDEN_QFIELDS]{};
        uint64_t times[ELDEN_QSLOTS][4]{};
        for (unsigned j=0;j<n;j++) {
            if constexpr (traceQueue) memcpy(times[j],raw+32*j,16);
            start[j]=mach_absolute_time();
            if (!dma.post(j,wave.plan(j,p.columns,p.depth))) return abort();
        }
        for (unsigned j=0;j<n;j++) {
            if (!dma.pop(v[j]) || v[j][0]!=first+completed+j) return abort();
            stop[j]=mach_absolute_time();
            service+=v[j][5]+v[j][6]+v[j][7];
        }
        ready=stop[n-1];
        if (!step(wave,b+1<plan.waves() ? plan.at(b+1) : Wave{})) return abort();
        // Read the fixed-size status page before the next store. Each
        // column panel needs its own independent numerical check.
        for (unsigned j=0;j<n;j+=wave.parts)
            valid&=error.check(stats+16*j*height,wave.final);
        if constexpr (traceQueue) for (unsigned i=0;i<n;i++) {
            auto &t=times[i];
            if ((i+1)%wave.parts==0) memcpy(t+2,raw+32*i+16,16);
            for (auto &tick:t) if (tick) tick=micros(adreno::hostTime(gpu,tick));
            const auto pack=t[1]>=t[0] ? t[1]-t[0] : 0;
            const auto store=t[3]>=t[2] ? t[3]-t[2] : 0;
            convert+=pack+store;
            fprintf(stderr,"PHASE %llu %llu %llu %llu %llu\n",v[i][0],t[0],t[1],t[2],t[3]);
            fprintf(stderr,"SLOT %llu %u %llu %llu %llu %llu %llu %llu %llu %llu %llu %llu %llu %llu %llu %llu\n",
                v[i][0],i,pack,store,micros(start[i]),micros(stop[i]),v[i][1],v[i][2],v[i][3],
                v[i][4],v[i][5],v[i][6],v[i][7],v[i][8],v[i][9],t[0]);
        }
        completed+=n;
        if (!valid) break;
    }
    if (!valid) qualified=-1;
    else if (audit) qualified=1;
    const uint64_t end=mach_absolute_time();
    uint64_t stamps[2]{};
    memcpy(stamps,s.stamps.contents,sizeof stamps);
    auto a=adreno::hostTime(gpu,stamps[0]),z=adreno::hostTime(gpu,stamps[1]);
    auto begin=adreno::hostTime(gpu,initial);
    const uint64_t elapsed=begin && begin<=a && a<z && z<=end ? micros(end-begin) : 0;
    const uint64_t prefix=z>a ? micros(z-a) : 0;
    if (valid && elapsed && mode()==Mode::Parallel)
        s.balance->observeBands(p,audit,plan.panels()*plan.parts(),prefix,service,elapsed);
    if constexpr (traceQueue) {
        fprintf(stderr,"STREAM %llu bands=%u waves=%u gpu_rows=%u submits=%u prefix_us=%llu convert_us=%llu service_us=%llu total_us=%llu\n",
            first,p.bands,plan.waves(),p.gpuRows(),plan.waves()+2,prefix,convert,service,elapsed);
        fprintf(stderr,"RING %llu %u %u %u %u %u %u %u %llu %llu %llu %llu %llu %llu %llu %.8g %.8g\n",
            first,completed,p.bands*p.rows,p.columns,p.depth,p.gpuColumns,unsigned(audit),unsigned(valid),
            micros(a),micros(z),micros(ready),micros(end),micros(end),0ull,0ull,error.rms,error.peak);
        fprintf(stderr,"ALLOC %s\n",audit || !valid ? "gpu" : "split");
        fprintf(stderr,"TILES %llu 0",first);
        for (unsigned i=0;i<plan.waves();i++) {
            const auto wave=plan.at(i);
            for (unsigned j=0;j<wave.slots();j++) fprintf(stderr," %u",wave.plan(j,p.columns,p.depth));
        }
        fprintf(stderr,"\n");
    }
    return audit || valid;
}
