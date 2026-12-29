// SPDX-License-Identifier: BSD-2-Clause-Patent
// One GPU queue, one V79 consumer. Timestamps are observed on each
// device's own clock. No dependency on the two clocks sharing an epoch.
namespace elden::compute {
static std::atomic_flag busy=ATOMIC_FLAG_INIT;
static bool disabled=false;
static uint64_t generation=0;
static void releaseProducer();
struct Guard { ~Guard(){releaseProducer();} };
#ifdef ELDEN_NPU_RELEASE
// Protected by busy. Never hold a resource or a second arena alive.
static WeightMemo weights;
static __weak id owner;
static uint64_t session=0;
static bool sameOwner(id resource,uint64_t connection) {
    if (!resource || owner!=resource || session!=connection) {
        weights={};
        owner=resource;
        session=connection;
        return false;
    }
    return true;
}
#include "Layers.inc"
#include "VectorQueue.inc"
#endif
static void releaseProducer() {
#ifdef ELDEN_NPU_RELEASE
    if (pressure.load()) layers.clear();
#endif
    busy.clear(std::memory_order_release);
}
struct ReuseScope {
    const Segment *previous=nullptr;
    size_t next=0;
    uint64_t stamp=0;
};
#ifdef ELDEN_SIMDGROUP_TRIAL
template<class Submit>
void vectorTrial(const Segment &s,adreno::Device *gpu,adreno::Queue *queue,Submit submit) {
    if (busy.test_and_set(std::memory_order_acquire)) return;
    Guard guard;
    ++generation;
    auto &dma=elden::queueSession();
    if (disabled || s.comparison.state->load()!=1 || !dma.queued) return;
    const auto &p=s.product;
    uint64_t t[3], stats[ELDEN_QFIELDS]{};
    memcpy(t,s.comparison.stamps,sizeof t);
    auto ref=micros(adreno::hostTime(gpu,t[2])-adreno::hostTime(gpu,t[1]));
    // Replay the same immutable payloads to bound warm service cost.
    // The reference GPU output is always retained.
    for (unsigned pass=0;pass<6;pass++) {
        uint64_t first=dma.serial+1, start=mach_absolute_time(), compute=0, cache=0;
        for (unsigned j=0;j<s.packets;j++) {
            if (pass) {
                if (!dma.post(j,s.geometry[j])) {disabled=true;(void)dma.drain();return;}
                continue;
            }
            auto f=submit(s.prepares[j]);
            if (!f || !adreno::wait(gpu,queue,f,UINT64_MAX) || adreno::lost(gpu) ||
                adreno::newestFault(queue) || !dma.post(j,s.geometry[j])) {
                disabled=true;(void)dma.drain();return;
            }
        }
        for (unsigned j=0;j<s.packets;j++) {
            if (!dma.pop(stats)) {disabled=true;(void)dma.drain();return;}
            compute+=stats[4]; cache+=stats[5]+stats[7];
        }
        auto us=micros(mach_absolute_time()-start);
        if (pass) {
            if constexpr (traceQueue) fprintf(stderr,"GEMV_WARM first=%llu slots=%u gpu_us=%llu queue_us=%llu compute_us=%llu cache_us=%llu\n",
                    first,s.packets,ref,us,compute,cache);
            continue;
        }
        double norm=0,diff=0,maxError=0;
        for (unsigned i=0;i<p.columns;i++) {
            unsigned j=i/tile;
            auto *packet=new(dma.payload(j)) Packet;
            double refValue=read<float>(p.y+4*i);
            double alt=float(packet->output[eldenTileIndex(0,i%tile,eldenTileCols(s.geometry[j]))]);
            double delta=std::abs(refValue-alt);
            diff+=delta*delta; norm+=refValue*refValue;
            maxError=std::max(maxError,delta);
        }
        if constexpr (traceQueue) fprintf(stderr,"GEMV_CHECK first=%llu slots=%u k=%u outputs=%u gpu_us=%llu queue_us=%llu compute_us=%llu cache_us=%llu rms=%.8g peak=%.8g\n",
                first,s.packets,p.depth,p.columns,ref,us,compute,cache,std::sqrt(diff/std::max(1e-30,norm)),maxError);
    }
}
#endif
#include "BandQueue.inc"
template<class Submit>
bool executeRing(const Segment &s,adreno::Device *gpu,adreno::Queue *queue,ReuseScope &reuse,size_t pos,Submit submit,const unsigned &companions) {
    if (busy.test_and_set(std::memory_order_acquire)) return false;
    Guard guard;
    const auto stamp=++generation;
    auto &dma=elden::queueSession();
    const Product &p=s.product;
    const int state=p.qualification->load();
    unsigned n=s.packets;
    if (!n || n>ELDEN_QSLOTS || state<0 || !dma.queued || disabled) return false;
    if (p.streaming()) {
        reuse={};
        return executeBands(s,gpu,queue,submit,dma);
    }
#ifdef ELDEN_NPU_RELEASE
    if (!dma.begin(n)) return false;
#endif
    const bool audit=!state || mode()==Mode::Audit;
    const bool serial=mode()==Mode::Serial;
    auto join=[&](uint64_t f) {
        return f && adreno::wait(gpu,queue,f,UINT64_MAX) && !adreno::lost(gpu) && !adreno::newestFault(queue);
    };
    uint64_t start[4]={},stop[4]={},v[4][ELDEN_QFIELDS]={};
    uint64_t prefix=0,last=0,ready=0,done=0;
    auto abort=[&] {
#ifndef ELDEN_NPU_RELEASE
        disabled=true;
#endif
        if (last) (void)join(last);
        (void)dma.drain();
        if constexpr (traceQueue) fprintf(stderr,"QUEUE fallback at %llu\n",(unsigned long long)dma.serial);
        return false;
    };
    const auto cost=s.balance->readCosts();
    if constexpr (traceQueue) fprintf(stderr,"LOAD %u %u %u %u %u %u %u %u %u %u\n",p.rows,p.columns,p.depth,
            unsigned(cost.gpu),unsigned(cost.packet),s.balance->occupancy.load(),
            s.balance->conversionUs.load(),s.balance->fenceUs.load(),p.gpuColumns,n);
    uint64_t first=dma.serial+1;
    // Never carry a view across recordings, intervening dispatches, a
    // different queue's ownership or a failed numerical qualification.
    unsigned retained=0;
    if (s.reuseX && reuse.stamp+1==stamp && reuse.next==pos && reuse.previous &&
        independent(reuse.previous->product,p)) {
        const auto &prev=reuse.previous->product;
        retained=n==1 && s.reuseW && reuse.previous->packets==1 && prev.w==p.w &&
                 prev.columns==p.columns && prev.first==p.first ? ELDEN_QSAME_W : ELDEN_QREUSE;
    }
    auto post=[&](unsigned j) {
        start[j]=mach_absolute_time();
        return dma.post(j,s.geometry[j] | (j ? 0 : retained));
    };
    const unsigned parts=Balance::chunks(p);
    if (!parts || n%parts) return abort();
    PanelCommands<VkCommandBuffer> writes,prepares;
    if (!audit && !writes.collect(n,parts,[&](unsigned j){return s.stores[j];})) return abort();
    bool packed=false;
#ifdef ELDEN_NPU_RELEASE
    // Reuse the packed DMA panel, never the DSP's stale VTCM. An
    // activation-only fence also retires all preceding GPU writes before
    // comparing the current bytes (including writes via an alias).
    static_assert(ELDEN_QSLOTS>=4 && ELDEN_DMA_BYTES>=(4u<<20));
    const bool cacheable=p.w && n<=2 && dma.shared && s.reuseW && s.weightOwner;
    WeightView view{p.w ? p.w+size_t(p.first)*p.weightStride : nullptr,p.weightStride,
                    p.columns-p.first,p.depth,unsigned(p.format)};
    bool checked=false;
    uint64_t checkUs=0;
    LayerCache::Entry *layer=nullptr;
    bool local=false;
    if (cacheable && !retained) {
        memoryWatch();
        local=sameOwner(s.weightOwner,dma.session) && weights.ready && weights.candidate(view,stamp);
        layer=layers.lookup(s.weightOwner,view,stamp,dma.session);
        if (local) layer=nullptr;
    }
    if (local || (layer && layer->data)) {
        last=submit(&s.reuseW,1,false);
        if (!join(last)) return abort();
        const auto checkStart=mach_absolute_time();
        checked=true;
        packed=local ? weights.matches(view,stamp,dma.payload(3)) :
                       layers.restore(*layer,view,s,dma);
        checkUs=micros(mach_absolute_time()-checkStart);
        if constexpr (traceQueue) fprintf(stderr,layer ? "LAYER hit=%d bytes=%zu check_us=%llu\n" : "CACHE matrix hit=%d bytes=%zu check_us=%llu\n",packed,view.size(),checkUs);
    }
#endif
    // One pack fence covers every independent DMA slot. Queue the
    // prefix and verified graph siblings before the host waits, so
    // GPU work can run while the DSP consumes the entire wave.
    uint64_t packFence=0;
    if (!packed) {
        if (!prepares.collect(n,1,[&](unsigned j) {
            return !j && retained ? (retained==ELDEN_QREUSE ? s.reuseX : s.reuseW) : s.prepares[j];
        })) return abort();
        packFence=last=submit(prepares.items,prepares.count,false);
        if (!last) return abort();
    }
    prefix=submit(audit ? &s.commands : &s.prefix,1,!serial && !audit);
    if (!prefix) return abort(); // keep the last successful DMA fence
    last=prefix;
    if (serial ? !join(prefix) : !packed && !join(packFence)) return abort();
    for (unsigned j=0;j<n;j++) if (!post(j)) return abort();
    bool valid=true;
    double rms=0,peak=0;
    uint64_t service=0,queued=0,sync=0;
    unsigned stores=0;
    Packet *buf[4]={};
    for (unsigned j=0;j<n;j++) {
        if (!dma.pop(v[j])) return abort();
        stop[j]=mach_absolute_time();
        if (v[j][0]!=first+j) return abort();
        service+=v[j][5]+v[j][6]+v[j][7];
        if (j) queued+=uint32_t(v[j][8]-v[j-1][9]);
        buf[j]=new(dma.payload(j)) Packet;
        if (audit) valid&=buf[j]->finitePanel(1024*eldenTileRows(s.geometry[j])*eldenTileCols(s.geometry[j]));
        if ((j+1)%parts) continue;
        if (j+1==parts) {
            ready=mach_absolute_time();
            // Stores are ordered after the prefix by the GPU queue. Only
            // CPU audit reads need a separate wait for that prefix.
            if (audit && !join(prefix)) return abort();
            done=mach_absolute_time();
        }
        // Full audit preserves the original. For accepted splits, the
        // GPU reduces the error of the common group during conversion.
        if (valid && audit) {
            const unsigned begin=p.first+j/parts*tile;
            const unsigned end=std::min(begin+tile,p.columns);
            double diff=0,norm=0;
            for (unsigned i=0;i<p.rows;i++)
                for (unsigned col=begin;col<end;col++) {
                    const size_t ix=size_t(i)*p.columns+col;
                    double ref=p.halfOutput ? double(read<Half>(p.y+2*ix)) : read<float>(p.y+4*ix);
                    float value=0;
                    for (unsigned l=j+1-parts;l<=j;l++) value+=float(buf[l]->output[eldenTileIndex(i,col-begin,eldenTileCols(s.geometry[l]))]);
                    double d=std::abs(ref-value);
                    diff+=d*d;norm+=ref*ref;
                    peak=std::max(peak,d);
                }
            double rel=std::sqrt(diff/std::max(1e-30,norm));
            valid=std::isfinite(rel) && norm>0 && rel<=0.001 && peak<=0.002*std::sqrt(norm)+0.0001;
            rms=std::max(rms,rel);
        }
    }
    // No consumer can observe a partial result. Keep the GPU replay
    // available until the witness from every column panel is checked.
    if (!audit && valid) {
        const auto stored=submit(writes.items,writes.count,false);
        if (!stored) return abort();
        last=stored;
        for (unsigned j=parts-1;j<n;j+=parts) stores|=1u<<j;
    }
    if (!join(last)) return abort();
    if (!audit) {
        done=mach_absolute_time();
        const auto *stats=static_cast<const uint8_t *>(s.conversion.contents)+32*n;
        double diff=0,norm=0;
        for (unsigned j=parts-1;j<n;j+=parts)
            for (unsigned i=0;i<p.rows;i++) {
                float row[4];
                memcpy(row,stats+16*(j*p.rows+i),sizeof row);
                valid&=row[3]==0 && std::isfinite(row[2]);
                norm+=row[0];diff+=row[1];peak=std::max(peak,double(row[2]));
            }
        rms=std::sqrt(diff/std::max(1e-30,norm));
        valid&=std::isfinite(rms) && std::isfinite(norm) && norm>0 &&
            rms<=0.001 && peak<=0.002*std::sqrt(norm)+0.0001;
    }
    if (!valid) *p.qualification=-1;
    else if (audit) *p.qualification=1;
#ifdef ELDEN_NPU_RELEASE
    if (valid && cacheable && !retained) {
        const auto begin=mach_absolute_time();
        if (layer && !packed) layers.save(*layer,view,s,dma);
        weights.observe(view,stamp,dma.payload(3),local && packed);
        checkUs+=micros(mach_absolute_time()-begin);
    }
#endif
    uint64_t end=mach_absolute_time();
    uint64_t ticks[2];
    memcpy(ticks,s.stamps.contents,sizeof ticks);
    uint64_t a=adreno::hostTime(gpu,ticks[0]),z=adreno::hostTime(gpu,ticks[1]);
    auto *raw=static_cast<const uint8_t *>(s.conversion.contents);
    uint64_t convert=0,begin=std::min(a,start[0]);
#ifdef ELDEN_NPU_RELEASE
    uint64_t packUs=0;
    convert=checkUs;
#endif
    const auto dur=[&](uint64_t l,uint64_t h) {
        return l<h ? micros(adreno::hostTime(gpu,h)-adreno::hostTime(gpu,l)) : uint64_t(0);
    };
    for (unsigned j=0;j<n;j++) {
        uint64_t t[4]={};
        memcpy(t,raw+32*j,(stores&(1u<<j)) ? 32 : 16);
#ifdef ELDEN_NPU_RELEASE
        if (packed && j) t[0]=t[1]=0; // no second activation or weight command
#endif
        auto pack=dur(t[0],t[1]),store=dur(t[2],t[3]);
        if (t[0] && t[0]<t[1]) {
            const auto t0=adreno::hostTime(gpu,t[0]);
            if (t0 && t0<begin) begin=t0;
        }
        convert+=pack+store;
#ifdef ELDEN_NPU_RELEASE
        packUs+=pack;
#endif
        auto ts=[&](uint64_t tick){return tick ? micros(adreno::hostTime(gpu,tick)) : 0ull;};
        if constexpr (traceQueue) fprintf(stderr,"PHASE %llu %llu %llu %llu %llu\n",v[j][0],ts(t[0]),ts(t[1]),ts(t[2]),ts(t[3]));
        if constexpr (traceQueue) fprintf(stderr,"SLOT %llu %u %llu %llu %llu %llu %llu %llu %llu %llu %llu %llu %llu %llu %llu %llu\n",
            v[j][0],j,pack,store,micros(start[j]),micros(stop[j]),v[j][1],v[j][2],v[j][3],
            v[j][4],v[j][5],v[j][6],v[j][7],v[j][8],v[j][9],micros(adreno::hostTime(gpu,t[0])));
    }
#ifdef ELDEN_NPU_RELEASE
    if (valid && layer) layers.account(*layer,packed,packUs,checkUs);
    if (valid && cacheable && !retained && weights.account(checked,packed,packUs,checkUs)) {
        if constexpr (traceQueue) fprintf(stderr,"CACHE backoff bytes=%zu\n",view.size());
    }
#endif
    if (valid && z>a && z<=done && mode()==Mode::Parallel) {
        const auto elapsed=micros(end-begin);
        auto critical=std::max(micros(z-a),service)+convert;
        sync=elapsed>critical ? elapsed-critical : 0;
        Product measured=p;
        measured.rows=audit ? p.rowBase+p.rows : p.gpuRows();
        s.balance->sample(measured,(audit || p.rowBase) ? p.columns : p.gpuColumns,micros(z-a),service*parts/n);
        // The first submit never waits for an older panel. Estimate
        // additional pressure from the observed producer and consumer
        // intervals. Do not count a completed result waiting for the host.
        uint64_t backlog=0;
        if (n>1) {
            auto feed=micros(start[n-1]-start[0]);
            auto active=service-(v[n-1][5]+v[n-1][6]+v[n-1][7]);
            if (active>feed) backlog=active-feed;
        }
        // Neither useful companion work nor a full CPU qualification
        // should be charged as steady-state fence overhead.
        s.balance->account(unsigned(convert/n),(companions || audit) ? s.balance->fenceUs.load() : unsigned(sync),unsigned(1000*backlog/std::max(service,uint64_t(1))));
    }
    if constexpr (traceQueue) fprintf(stderr,"GROUP %llu packs=%u stores=%u gpu=%u prefix_us=%llu convert_us=%llu service_us=%llu total_us=%llu\n",
        first,prepares.count,writes.count,companions,z>a ? micros(z-a) : 0ull,convert,service,
        begin && end>begin ? micros(end-begin) : 0ull);
    if constexpr (traceQueue) fprintf(stderr,"RING %llu %u %u %u %u %u %u %u %llu %llu %llu %llu %llu %llu %llu %.8g %.8g\n",
        first,n,p.rows,p.columns,p.depth,p.gpuColumns,unsigned(audit),unsigned(valid),micros(a),micros(z),
        micros(ready),micros(done),micros(end),sync,queued,rms,peak);
    if constexpr (traceQueue) fprintf(stderr,"ALLOC %s\n",
        audit || !valid ? "gpu" : p.first || p.rowBase ? "split" : "whole");
    if (valid && parts==1) reuse={&s,pos+2,stamp};
    if constexpr (traceQueue) fprintf(stderr,"TILES %llu %u",first,retained);
    for (unsigned j=0;j<n;j++) if constexpr (traceQueue) fprintf(stderr," %u",s.geometry[j] | (j ? 0 : retained));
    if constexpr (traceQueue) fprintf(stderr,"\n");
    return valid || audit;
}
} // namespace elden::compute
#include "BatchQueue.inc"
