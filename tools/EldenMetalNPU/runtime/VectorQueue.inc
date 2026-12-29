// SPDX-License-Identifier: BSD-2-Clause-Patent
// Called in submission order. Never replace a vector before comparing all
// candidate rows with a completed original grid on the same input.
template<class Submit>
bool runVector(const Segment &s,bool probe,adreno::Device *gpu,adreno::Queue *queue,Submit submit) {
    auto &dma=elden::queueSession();
    if (busy.test_and_set(std::memory_order_acquire)) return false;
    Guard guard;
    const auto stamp=++generation;
    const auto &v=s.vector;
    auto &cost=*v.decision;
    if (!dma.queued || !dma.shared || disabled || !v.prefix || !v.output || !v.checked.contents) return false;
    const unsigned choice=cost.choice(v.depth,v.rows);
    if (probe) {
        uint64_t ticks[3];
        memcpy(ticks,s.comparison.stamps,sizeof ticks);
        if (ticks[2]<=ticks[1]) return false;
        cost.gpuUs=unsigned(micros(adreno::hostTime(gpu,ticks[2])-adreno::hostTime(gpu,ticks[1])));
        cost.wallUs[0]=cost.wallUs[1]=0;
    } else if (!choice) return false;
    auto wait=[&](uint64_t f) {
        return f && adreno::wait(gpu,queue,f,UINT64_MAX) && !adreno::lost(gpu) && !adreno::newestFault(queue);
    };
    uint64_t last=0;
    auto reject=[&]() {
        if (last) (void)wait(last);
        cost.selection.store(0,std::memory_order_release);
        (void)dma.drain();
        return false;
    };
    WeightView view{v.weights,34u*(v.depth/32),v.count,v.depth,2};
    bool repeat=false;
    for (unsigned pass=0;pass<3;pass++) {
        const unsigned h=pass==2;
        if (pass==1 && !repeat) continue;
        if ((!probe && choice!=h+1) || !v.prepare[h] || !v.join[h]) continue;
        const uint64_t start=mach_absolute_time();
        if (!dma.begin(1)) return reject();
        bool hit=false;
        if (!h && sameOwner(s.weightOwner,dma.session) && v.activation &&
            (pass==1 || (!probe && weights.ready && weights.candidate(view,stamp)))) {
            if (!wait(submit(v.activation))) return reject();
            // Immediate warm probe has no intervening producer. Across
            // recordings validate scales and quantized bytes after the fence.
            hit=pass==1 || weights.matches(view,stamp,dma.payload(3));
            if constexpr (traceQueue) fprintf(stderr,"CACHE vector hit=%d probe=%d bytes=%zu\n",hit,probe,view.size());
        }
        if (!hit && !wait(submit(v.prepare[h]))) return reject();
        const uint64_t prepared=mach_absolute_time();
        uint64_t stats[ELDEN_QFIELDS]{};
        auto plan=h ? eldenTilePlan(1,v.count/32,v.depth/32) : v.plan;
        if (!dma.post(0,plan)) return reject();
        // The GPU concurrently owns the prefix plus a guard stripe.
        last=submit(v.prefix);
        if (!last || !dma.pop(stats) || !wait(last)) return reject();
        last=0;
        const uint64_t served=mach_absolute_time();
        if (!wait(submit(v.join[h]))) return reject();
        double error=0,norm=0,peak=0;
        unsigned n=probe ? v.count : 32;
        auto *y=static_cast<const float *>(v.checked.contents);
        for (unsigned j=0;j<n;j++) {
            double ref=v.output[v.first+j],d=ref-y[j];
            error+=d*d;norm+=ref*ref;peak=std::max(peak,std::abs(d));
        }
        const double rms=std::sqrt(error/std::max(1.e-30,norm));
        bool valid=std::isfinite(norm) && norm>0 && std::isfinite(rms) && rms<=0.00002 &&
                   peak<=0.0002*std::sqrt(norm/n)+0.00002;
        if (!probe) for (unsigned j=n;j<v.count;j++) valid&=std::isfinite(v.output[v.first+j]);
        if (!probe && !h && valid) weights.observe(view,stamp,dma.payload(3),hit);
        const auto end=mach_absolute_time();
        auto us=unsigned(micros(end-start));
        elden::VectorReport report{};
        report.request.method=h;
        report.gpu=cost.gpuUs;
        report.prepare=unsigned(micros(prepared-start));
        report.service=unsigned(micros(served-prepared));
        report.store=unsigned(micros(end-served));
        report.total=us;
        report.ppm=std::isfinite(rms) ? unsigned(std::min(1.e9,rms*1.e6+0.5)) : UINT32_MAX;
        report.valid=valid;
        if constexpr (traceQueue) fprintf(stderr,"VECQ h=%u hit=%d wall=%u gpu=%u prep=%u service=%u store=%u dsp=%llu cache=%llu ppm=%u valid=%d adopted=%d\n",
            h,hit,us,report.gpu,report.prepare,report.service,report.store,stats[4],stats[5]+stats[7],report.ppm,valid,!probe && valid);
        // A second calibration cannot rescue an already slower compute
        // kernel. Trace builds measure that lower bound explicitly.
        if (!pass && probe && valid && v.activation && (traceQueue || stats[4]<cost.gpuUs)) repeat=true;
        report.adopted=!probe && valid;
        if (!elden::transfer(dma.channel.stream(),&report,sizeof report,true)) return reject();
        if (valid) {
            unsigned observed=unsigned(micros(mach_absolute_time()-start));
            // A warm probe alone cannot win for a stream of new weights.
            if (pass==1) observed=std::max(observed,cost.wallUs[h]);
            cost.wallUs[h]=probe ? observed : unsigned((3ull*cost.wallUs[h]+observed+2)/4);
        } else cost.wallUs[h]=0;
        if (!probe) {
            cost.publish(v.depth,v.rows);
            return valid;
        }
    }
    cost.publish(v.depth,v.rows);
    return false;
}
