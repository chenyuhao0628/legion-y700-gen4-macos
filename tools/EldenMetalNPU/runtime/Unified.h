// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <algorithm>
#include "Stream.h"
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <atomic>
#include <cstdlib>
#include <cstdio>

#ifdef ELDEN_NPU_RELEASE
#include <sys/stat.h>
#include "Transport.h"
#endif

namespace elden::compute {
#if defined(ELDEN_NPU_RELEASE) && !ELDEN_UNIFIED_TRACE
inline constexpr bool traceQueue=false;
#else
inline constexpr bool traceQueue=true;
#endif
inline bool profileEligible(bool matrix) {
#ifdef ELDEN_NPU_RELEASE
    return matrix;
#else
    (void)matrix;
    return true;
#endif
}

// A single-device compute profile. The experimental capabilities never apply
// to the compositor, or to an application that didn't select the trial.
enum class Mode { Default, GPU, Audit, Serial, Fixed, Parallel };
inline Mode mode() {
#ifdef ELDEN_GPU_PROFILE
    return Mode::GPU;
#elif defined(ELDEN_ISOLATED_COMPARE)
    static const bool gpuOnly=std::getenv("TEST_GPU_ONLY")!=nullptr;
    if (gpuOnly) return Mode::GPU;
#endif
#ifdef ELDEN_NPU_RELEASE
    // A root-owned listener is published only after a real queue self-test.
    // Never cache the setting for the lifetime of a Metal device.
    struct stat st{};
    return !lstat(socketPath,&st) && S_ISSOCK(st.st_mode) && !st.st_uid
        ? Mode::Parallel : Mode::Default;
#else
    static const Mode selected=[] {
        const char *v=std::getenv("ELDEN_COMPUTE_PROFILE");
        if (v) {
            if (!strcmp(v,"gpu")) return Mode::GPU;
            if (!strcmp(v,"audit")) return Mode::Audit;
            if (!strcmp(v,"serial")) return Mode::Serial;
            if (!strcmp(v,"fixed")) return Mode::Fixed;
            if (!strcmp(v,"parallel")) return Mode::Parallel;
        }
        return Mode::Default;
    }();
    return selected;
#endif
}

// Matrix ABI with inline extents/byte strides and three Metal buffers.
// Output [rows,columns] = X[rows,depth] * transpose(W[columns,depth]).
// q8 stores a binary16 scale and 32 signed bytes per block. Never use
// function names, model names, compiled code fingerprints or shape lists.
struct Layout {
    int32_t depth, weightBatches;
    uint64_t weightStride, weightPlane, weightVolume;
    int32_t inputBatches;
    uint32_t padding;
    uint64_t scalar, inputStride, inputPlane, inputVolume;
    int32_t columns, rows;
    int16_t repeat2, repeat3;
    uint32_t tailPadding;
};
static_assert(sizeof(Layout)==88);
struct Span {
    void *base;
    uint64_t bytes;
    bool covers(uint64_t n) const {return base && bytes>=n && uintptr_t(base)<=UINTPTR_MAX-n;}
};
inline bool apart(const void *a,uint64_t na,const void *b,uint64_t nb) {
    auto x=uintptr_t(a), y=uintptr_t(b);
    return x<y ? y-x>=na : x-y>=nb;
}

enum class Format { Q8, Half };
struct Product {
    unsigned rows,columns,depth,first,gpuColumns;
    Format format;
    unsigned scalar, weightStride;
    const uint8_t *w, *x;
    uint8_t *y;
    // Lifetime tied to the retained compute pipeline.
    std::atomic<int> *qualification;
    bool halfOutput=false;
    // A tall dense array retains a complete GPU prefix along Y. x and
    // y point to the suffix. Only that bounded suffix lives in DMA.
    unsigned rowBase=0;
    // Multiple equal-height bands reuse the same packet addresses.
    // A banded grid may start at row zero and still needs a Y witness.
    unsigned bands=1;
    StreamPlan stream() const {return {bands,columns,depth};}
    bool streaming() const {return halfOutput && (bands>1 || stream().packets()>ELDEN_QSLOTS);}
    bool splitRows() const {return rowBase || streaming();}
    unsigned gpuRows() const {return splitRows() ? rowBase+group : rows;}
    unsigned prefixGroupsInput() const {return splitRows() ? gpuRows() : gpuColumns;}
    uint64_t elements() const { return uint64_t(rows)*(columns-gpuColumns); }
};
// A single bounded, process-local panel. Only the current retained
// resource may be read. Old addresses are keys, never dereferenced.
// The packed bytes live in slots zero and one, the exact comparison image in
// unused slot three. Any other queue use consumes a generation.
struct WeightView {
    const uint8_t *source;
    unsigned stride,rows,depth,layout;
    size_t size() const {return size_t(stride)*rows;}
    bool operator==(const WeightView &v) const {
        return source==v.source && stride==v.stride && rows==v.rows &&
               depth==v.depth && layout==v.layout;
    }
};
struct WeightMemo {
    WeightView last{};
    uint64_t generation=0;
    bool ready=false;
    unsigned samples=0,skip=0;
    uint64_t packUs=0,spentUs=0,savedUs=0;
    bool candidate(WeightView v,uint64_t epoch) const {
        return v.source && v.size() && v.size()<=(4u<<20) && generation &&
               generation+1==epoch && last==v;
    }
    bool matches(WeightView v,uint64_t epoch,const void *shadow) const {
        return ready && candidate(v,epoch) && !memcmp(shadow,v.source,v.size());
    }
    void observe(WeightView v,uint64_t epoch,void *shadow,bool hit) {
        // Admit on the second use only. Streaming weights never copy.
        bool same=candidate(v,epoch);
        if (!same) *this={};
        ready=same && !skip;
        if (skip) --skip;
        if (ready && !hit) memcpy(shadow,v.source,v.size());
        last=v;
        generation=epoch;
    }
    // Exact validation can cost more than a new GPU pack. Compare
    // measured activation, validation and snapshot costs to an actual
    // full conversion. Back off for this key, then sample again.
    bool account(bool checked,bool hit,uint64_t gpuUs,uint64_t cpuUs) {
        if (!hit && gpuUs) packUs=gpuUs;
        if (!ready || !packUs) return false;
        spentUs+=cpuUs;
        if (!checked) return false;
        if (hit) {
            savedUs+=packUs;
            spentUs+=gpuUs;
        }
        if (++samples<8) return false;
        if (spentUs>=savedUs) {
            ready=false;
            skip=32;
        }
        samples=0;
        savedUs=spentUs=0;
        return !ready;
    }
};
// Serial encoders only. Check all cross-node read/write hazards even
// for suballocations. Inputs need not be the same to run independently.
inline bool canOverlap(const Product &a,const Product &b) {
    uint64_t ay=4ull*a.rows*a.columns,by=4ull*b.rows*b.columns;
    return apart(a.y,ay,b.y,by) &&
        apart(a.y,ay,b.w,uint64_t(b.columns)*b.weightStride) &&
        apart(a.y,ay,b.x,uint64_t(b.rows)*b.depth*b.scalar) &&
        apart(b.y,by,a.w,uint64_t(a.columns)*a.weightStride) &&
        apart(b.y,by,a.x,uint64_t(a.rows)*a.depth*a.scalar);
}
// Skipping an input conversion additionally requires identical inputs.
inline bool independent(const Product &a,const Product &b) {
    return a.x==b.x && a.format==b.format && a.rows==b.rows &&
        a.scalar==b.scalar && a.depth==b.depth && canOverlap(a,b);
}

inline bool plan(const Layout &l, Span w,Span x,Span y,unsigned gx,unsigned gy, Product &p,bool companion=false,bool ring=false) {
    if (l.depth<=0 || l.depth>4096 || l.depth%32 || l.columns<=0 || l.columns>1<<20 ||
        l.rows<=0 || l.rows>int(height) || l.weightBatches!=1 || l.inputBatches!=1 ||
        l.repeat2!=1 || l.repeat3!=1 || (l.scalar!=4 && l.scalar!=2)) return false;
    unsigned k=l.depth,n=l.rows,m=l.columns;
    if (gx!=(n+31)/32 || gy!=(m+group-1)/group || l.inputStride!=k*l.scalar) return false;
    Format format;
    if (l.weightStride==k/32*34) format=Format::Q8;
    else if (l.weightStride==k*2) format=Format::Half;
    else return false;
    uint64_t nw=m*l.weightStride,nx=n*l.inputStride,ny=uint64_t(m)*n*4;
    if (l.weightPlane!=nw || l.weightVolume!=nw || l.inputPlane!=nx || l.inputVolume!=nx ||
        !w.covers(nw) || !x.covers(nx) || !y.covers(ny) ||
        !apart(w.base,nw,x.base,nx) || !apart(w.base,nw,y.base,ny) || !apart(x.base,nx,y.base,ny) ||
        (uintptr_t(w.base)%2 || uintptr_t(x.base)%l.scalar || uintptr_t(y.base)%4)) return false;

    // Reserve a suffix for HMX. Keep a complete threadgroup in common for
    // a numerical check at the join. Bound padding and the CPU/GPU fence cost.
    unsigned first=((m-std::min(tile,m/2)+group-1)/group)*group;
    unsigned gpu=first+group;
    if (gpu>=m || m-first>tile || uint64_t(m-gpu)*n*k < (uint64_t(1)<<(ring?26:28))*((k+tile-1)/tile)) {
        if (!companion) return false;
        first=gpu=0; // can accompany an independent split, GPU only
    }
    p={n,m,k,first,gpu,format,unsigned(l.scalar),unsigned(l.weightStride),
       static_cast<uint8_t *>(w.base),static_cast<uint8_t *>(x.base),static_cast<uint8_t *>(y.base),nullptr};
    return true;
}

// Microseconds per reference volume of GPU work and per HMX packet.
// A single snapshot per pipeline, including encoder-independent transport
// delays. Only the thread holding the worker can publish observations.
struct Balance {
    std::atomic<uint64_t> estimate{0};
    std::atomic<unsigned> skipped{0};
    std::atomic<unsigned> witnessUs{0};
    struct Costs {
        double gpu,packet;
        static double volume(const Product &p,unsigned cols) {
            return double((p.rows+31)/32)*((cols+group-1)/group)*p.depth/(16*16*1024);
        }
        double duration(const Product &p,unsigned cols) const {return gpu*volume(p,cols);}
        double remote(const Product &p) const {return packet*((p.depth+tile-1)/tile);}
        bool profitable(const Product &p,unsigned following) const {
            if (!gpu || !packet) return true; // initial measurement
            const double full=duration(p,p.columns);
            const double prefix=duration(p,p.gpuColumns);
            // Reserve a quarter of the potential saving for fences and jitter.
            return remote(p)<duration(p,following)+prefix+(full-prefix)*0.75;
        }
    };
    Costs readCosts() const {
        const auto pair=estimate.load(std::memory_order_relaxed);
        return {double(pair>>32),double(uint32_t(pair))};
    }
    void sample(const Product &p,unsigned cols,uint64_t gpuUs,uint64_t serviceUs,bool shortPrefix=false) {
        if (!gpuUs || !serviceUs || !cols) return;
        const Costs c=readCosts();
        auto smooth=[](double prior,double value) -> uint64_t {
            // Follow slowdowns promptly. Require sustained improvement to give
            // the accelerator more work again.
            const double rate=value>prior ? 0.5 : 0.25;
            double v=prior ? prior+rate*(value-prior) : value;
            return uint64_t(std::clamp(v+0.5,1.,1.e8));
        };
        // A narrow NDArray witness is dominated by fixed dispatch
        // latency. Extrapolating it to every column can make the full
        // GPU several times slower on paper. Price the check separately
        // and keep the calibrated full-grid rate for the comparison.
        const bool witness=p.halfOutput && !p.rowBase && cols*4<p.columns;
        if (witness) witnessUs=unsigned(smooth(witnessUs.load(),double(gpuUs)));
        const auto g=(witness || shortPrefix) && c.gpu ? uint64_t(c.gpu) : smooth(c.gpu,gpuUs/Costs::volume(p,cols));
        const auto h=smooth(c.packet,double(serviceUs)/((p.depth+tile-1)/tile));
        estimate.store((g<<32)|h,std::memory_order_relaxed);
        skipped.store(0,std::memory_order_relaxed);
    }
    bool select(const Product &p,unsigned following) {
        // Periodic trials avoid a permanent GPU lock-in after a transient stall.
        return readCosts().profitable(p,following) || skipped.fetch_add(1,std::memory_order_relaxed)%32==31;
    }
    // Time model in microseconds. A packet is the unit of queue occupancy.
    // The conversion runs on the GPU, so charge it even if the DSP is idle.
    std::atomic<unsigned> conversionUs{250},fenceUs{180},occupancy{0};
    static unsigned chunks(const Product &p) {return (p.depth+tile-1)/tile;}
    // The ordinary suffix plan is always available. Extend it backwards
    // only after validating the original full operand spans in arrayProduct.
    // Measure one full GPU dispatch before using the first banded result.
    std::atomic<int> bandsQualified{0},wideQualified{0},carryQualified{0};
    std::atomic<int> &streamState(StreamPlan plan) {
        return plan.parts()>ELDEN_QSLOTS ? carryQualified :
            plan.panels()*plan.parts()>ELDEN_QSLOTS ? wideQualified : bandsQualified;
    }
    std::atomic<unsigned> bandRate{0},bandOverhead{0};
    unsigned rowBands(const Product &p,unsigned count) {
        if (!count || count>StreamPlan::maxPackets) return 1;
        const unsigned limit=std::min(1+p.rowBase/height,StreamPlan::maxPackets/count);
        const StreamPlan plan{limit,p.columns,p.depth};
        if (!p.halfOutput || p.rows!=height || p.bands!=1 || p.rowBase%32 || p.first ||
            !plan.valid() || count!=p.stream().packets() || streamState(plan).load()<0)
            return 1;
        auto c=readCosts();
        if (const auto measured=bandRate.load()) c.gpu=measured;
        if (!c.gpu || !c.packet) return limit;
        // Only the first wave overlaps the GPU prefix. Column groups
        // and long inner products each have their own measured round trip.
        const unsigned waves=plan.waves()/limit;
        const double first=c.packet*plan.at(0).slots();
        const double service=c.packet*(count+occupancy.load()/1000.);
        const double overhead=std::max(double(waves)*bandOverhead.load(),
            double(count)*conversionUs.load()+double(waves)*fenceUs.load());
        unsigned result=1;
        double best=0;
        for (unsigned b=1;b<=limit;b++) {
            Product local=p;
            local.rows=p.rowBase-(b-1)*height+group;
            const double prefix=c.duration(local,p.columns);
            const double elapsed=std::max(prefix,first)-first+b*(service+overhead);
            if (b==1 || elapsed<best*0.96) {result=b;best=elapsed;}
        }
        return result;
    }
    void extendRows(Product &p,unsigned count) {
        const unsigned b=rowBands(p,count);
        if (b==1) return;
        const unsigned rewind=(b-1)*height;
        p.bands=b;
        p.rowBase-=rewind;
        if (p.x) p.x-=2ull*rewind*p.depth;
        p.y-=2ull*rewind*p.columns;
    }
    void observeBands(const Product &p,bool audit,unsigned slots,uint64_t gpuUs,
                      uint64_t service,uint64_t elapsed) {
        if (!gpuUs || !service || !slots || !elapsed || !p.streaming()) return;
        Product local=p;
        local.rows=audit ? p.rowBase+p.bands*height : p.gpuRows();
        const unsigned parts=chunks(p);
        if (audit || local.rows>=height) {
            const double rate=gpuUs/Costs::volume(local,p.columns);
            const double prior=bandRate.load();
            bandRate=unsigned(std::clamp((prior ? 0.75*prior+0.25*rate : rate)+0.5,1.,1.e8));
        }
        // A short witness cannot predict full GPU throughput. The
        // completed packets still measure the current DSP service rate.
        sample(local,p.columns,gpuUs,service*parts/(slots*p.bands),local.rows<height);
        if (audit) return;
        const auto plan=p.stream();
        const auto first=service*plan.at(0).slots()/plan.packets();
        const auto critical=std::max(gpuUs,first)+service-first;
        const auto residual=elapsed>critical ? (elapsed-critical)/plan.waves() : 0;
        const auto prior=bandOverhead.load();
        bandOverhead=unsigned(std::min<uint64_t>(1000000,prior ? (3*prior+residual)/4 : residual));
    }
    unsigned partition(Product &p,bool serialGrid=false) {
        unsigned k=chunks(p);
        auto costs=readCosts();
        if (p.halfOutput) {
            // Dense half outputs support either a whole grid or a row
            // suffix. Do not price a column split that cannot be encoded.
            const unsigned count=k*((p.columns+tile-1)/tile);
            const bool parallel=mode()==Mode::Parallel;
            if (p.first || !count) return 0;
            if (count>ELDEN_QSLOTS && (!parallel || !serialGrid || p.rows!=height ||
                !p.stream().valid() || streamState(p.stream()).load()<0)) return 0;
            if (parallel && serialGrid) extendRows(p,count);
            if (parallel && costs.gpu && costs.packet) {
                Product full=p,local=p;
                full.rows=p.rowBase+p.rows*p.bands;
                local.rows=p.gpuRows();
                const auto plan=p.stream();
                if (p.streaming()) {
                    if (const auto rate=bandRate.load()) costs.gpu=rate;
                }
                double prefix=costs.duration(local,p.splitRows() ? p.columns : group);
                if (!p.splitRows()) prefix=std::max(prefix,double(witnessUs.load()));
                const double first=plan.at(0).slots()*costs.packet;
                const double remote=(plan.packets()+occupancy.load()/1000.)*costs.packet;
                const double overhead=std::max(plan.packets()*double(conversionUs.load())+plan.waves()*double(fenceUs.load()),
                    p.streaming() ? double(plan.waves())*bandOverhead.load() : 0.);
                const double total=std::max(prefix,first)-first+remote+overhead;
                if (total>=costs.duration(full,p.columns)*0.98 && skipped.fetch_add(1)%32!=31) return 0;
            }
            return count;
        }
        // Audit the widest admissible suffix, including every inner
        // panel. Serial is the same assignment without GPU overlap.
        if (mode()==Mode::Audit || mode()==Mode::Serial || !costs.packet || !costs.gpu) {
            const unsigned width=std::min(p.columns,tile*(4/k));
            p.first=((p.columns-width+group-1)/group)*group;
            p.gpuColumns=p.first+group;
            return ((p.columns-p.first+tile-1)/tile)*k;
        }
        if (mode()!=Mode::Parallel) return k;
        const double full=costs.duration(p,p.columns);
        // Observed backlog in thousandths of a packet.
        const unsigned load=occupancy.load(std::memory_order_relaxed);
        const double convert=conversionUs.load(),sync=fenceUs.load();
        double best=full*0.98;
        unsigned count=0,first=0;
        for (unsigned n=1;n*k<=4 && (n-1)*tile+group<p.columns;n++) {
            unsigned offset=p.columns<=n*tile ? 0 : ((p.columns-n*tile+group-1)/group)*group;
            if (offset+group>=p.columns) continue;
            double gpu=costs.duration(p,offset+group);
            double busy=(n*k+load/1000.)*costs.packet;
            double elapsed=std::max(gpu,busy)+n*k*convert+sync;
            if (elapsed<best) {best=elapsed;first=offset;count=n;}
        }
        if (!count) return skipped.fetch_add(1)%32==31 ? k : 0;
        p.first=first;
        p.gpuColumns=first+group;
        return count*k;
    }
    // Retain a full HMX result when its measured cost leaves headroom
    // for a GPU verification group and queue jitter. Keep partial splits
    // available when compute or transport has become the bottleneck.
    bool whole(const Product &p,unsigned count) const {
        if (!count || p.first || count!=chunks(p)*((p.columns+tile-1)/tile)) return false;
        const auto c=readCosts();
        if (!c.gpu || !c.packet) return false;
        double service=(count+occupancy.load()/1000.)*c.packet;
        double time=std::max(c.duration(p,group),service)+count*double(conversionUs.load())+fenceUs.load();
        return time<c.duration(p,p.columns)*0.80;
    }
    // Shorten the last packet in units of one GPU threadgroup. Only use
    // idle prefix time, with headroom for jitter as the suffix gets cheaper.
    void trim(Product &p,unsigned count) const {
        const auto c=readCosts();
        if (!count || mode()!=Mode::Parallel || !c.packet || !c.gpu) return;
        const unsigned panels=count/chunks(p);
        const unsigned last=p.first+(panels-1)*tile;
        const unsigned minimum=panels==1 ? 2*group : group;
        for (unsigned step=group;last+step+minimum<=p.columns;step+=group) {
            double remote=count*c.packet*(1.-double(step)/(p.columns-p.first));
            if (c.duration(p,p.first+step+group)>remote*0.90) break;
            p.gpuColumns=p.first+step+group;
        }
        p.first=p.gpuColumns-group;
    }
    void account(unsigned convert,unsigned sync,unsigned load) {
        auto update=[](std::atomic<unsigned> &v,unsigned t) {
            v=(v.load()*3+std::min(t,20000u)+2)/4;
        };
        update(conversionUs,convert);
        update(fenceUs,sync);
        update(occupancy,load);
    }
    bool separate(const Product &p,const Product &other) const {
        // With spare HMX capacity the next dispatch gets its own decision.
        const auto c=readCosts();
        return c.packet && other.gpuColumns && p.qualification==other.qualification &&
               c.remote(p)<0.75*c.duration(p,p.gpuColumns) &&
               c.remote(other)<0.75*c.duration(other,other.gpuColumns);
    }
};

using Half=_Float16;
static_assert(sizeof(Half)==2);
template<class T> inline T read(const void *data) {T v; memcpy(&v,data,sizeof v); return v;}
inline unsigned index(unsigned i,unsigned j,bool right=false) {
    return ((right ? (j/32)*(tile/32)+i/32 : (i/32)*(tile/32)+j/32)*1024)
           +(i&30)*32+(j&31)*2+(i&1);
}

// Fixed-size packets are the wire contract of the existing V79 firmware,
// independent of the user's matrix dimensions. No user addresses cross it.
struct Packet {
    Half input[height*tile],weight[tile*tile],output[height*tile];

    bool pack(const Product &p,unsigned start) {
        unsigned depth=std::min(tile,p.depth-start), width=p.columns-p.first;
        if (p.rows!=height || depth<tile) memset(input,0,sizeof input);
        if (width!=tile || depth<tile) memset(weight,0,sizeof weight);
        // Read whole contiguous vectors, write each 32x32 HMX tile in order.
        using H8=Half __attribute__((vector_size(16)));
        using F8=float __attribute__((vector_size(32)));
        using U8=uint16_t __attribute__((vector_size(16)));
        using I8=int8_t __attribute__((vector_size(8)));
        U8 bad{};
        for (unsigned i=0;i<p.rows;i+=2) {
            const uint8_t *src=p.x+(size_t(i)*p.depth+start)*p.scalar;
            auto load=[&](const uint8_t *v) {
                H8 h=p.scalar==4 ? __builtin_convertvector(read<F8>(v),H8) : read<H8>(v);
                bad|=(__builtin_bit_cast(U8,h)&0x7fffu)>=0x7c00u;
                return h;
            };
            for (unsigned k=0;k<depth;k+=8) {
                auto left=load(src+k*p.scalar);
                auto right=i+1<p.rows ? load(src+(k+p.depth)*p.scalar) : H8{};
                H8 lo=__builtin_shufflevector(left,right,0,8,1,9,2,10,3,11);
                H8 hi=__builtin_shufflevector(left,right,4,12,5,13,6,14,7,15);
                Half *out=input+index(i,k);
                memcpy(out,&lo,16);
                memcpy(out+8,&hi,16);
            }
        }
        if (__builtin_reduce_or(bad)) return false;
        unsigned j=0;
        // Interleave four Q8 rows at a time. Adjacent pairs of depth
        // elements stay together, so this is a 4x4 transpose of 32-bit words.
        if (p.format==Format::Q8) for (;j+4<=width;j+=4) {
            const uint8_t *src=p.w+size_t(j+p.first)*p.weightStride+(start/32)*34;
            for (unsigned k=0;k<depth;k+=32,src+=34) {
                Half scales[4];
                for (unsigned c=0;c<4;c++) {
                    scales[c]=read<Half>(src+c*p.weightStride);
                    if (!(std::fabs(float(scales[c]))<=511)) return false;
                }
                Half *col=weight+index(k,j,true);
                for (unsigned t=0;t<32;t+=8) {
                    auto lanes=[&](unsigned c) {
                        I8 q=read<I8>(src+p.weightStride*c+2+t);
                        // int8 is exact as binary16. Round only the final product.
                        return __builtin_convertvector(q,H8)*scales[c];
                    };
                    auto a=lanes(0),b=lanes(1),c=lanes(2),d=lanes(3);
                    H8 ab=__builtin_shufflevector(a,b,0,1,8,9,2,3,10,11);
                    H8 cd=__builtin_shufflevector(c,d,0,1,8,9,2,3,10,11);
                    H8 ef=__builtin_shufflevector(a,b,4,5,12,13,6,7,14,15);
                    H8 gh=__builtin_shufflevector(c,d,4,5,12,13,6,7,14,15);
                    H8 rows[]={__builtin_shufflevector(ab,cd,0,1,2,3,8,9,10,11),
                               __builtin_shufflevector(ab,cd,4,5,6,7,12,13,14,15),
                               __builtin_shufflevector(ef,gh,0,1,2,3,8,9,10,11),
                               __builtin_shufflevector(ef,gh,4,5,6,7,12,13,14,15)};
                    for (unsigned r=0;r<4;r++) memcpy(col+(t/2+r)*64,&rows[r],16);
                }
            }
        }
        for (;j<width;j++) {
            const uint8_t *src=p.w+size_t(j+p.first)*p.weightStride;
            for (unsigned k=0;k<depth;k+=32) {
                const uint8_t *q=p.format==Format::Q8 ? src+((start+k)/32)*34 : nullptr;
                Half scale=p.format==Format::Q8 ? read<Half>(q) : Half(1);
                if (p.format==Format::Q8 && !(std::fabs(float(scale))<=511)) return false;
                auto *col=weight+index(k,j,true);
                for (unsigned t=0;t<32;t++) {
                    Half v=p.format==Format::Q8 ? Half(float(scale)*int8_t(q[2+t])) :
                        read<Half>(src+2*(start+k+t));
                    if (p.format==Format::Half && !std::isfinite(float(v))) return false;
                    col[(t/2)*64+t%2]=v;
                }
            }
        }
        return true;
    }
    // The final panel is already in its receive buffer. Verify it before
    // exposing any columns. No second, linear FP32 tensor for one packet.
    bool finitePanel(unsigned elements=height*tile) const {
        using U8=uint16_t __attribute__((vector_size(16)));
        U8 bad{};
        for (unsigned i=0;i<elements;i+=8)
            bad|=(read<U8>(output+i)&0x7fffu)>=0x7c00u;
        return !__builtin_reduce_or(bad);
    }
    void direct(const Product &p) const {
        using H8=Half __attribute__((vector_size(16)));
        using F8=float __attribute__((vector_size(32)));
        unsigned from=p.gpuColumns-p.first,width=p.columns-p.first;
        // Decode pairs of rows directly into their final shared Metal range.
        for (unsigned i=0;i<p.rows;i+=2) {
            auto *a=p.y+4ull*(size_t(i)*p.columns+p.first);
            unsigned j=from;
            if (i+1<p.rows) for (;j+8<=width;j+=8) {
                auto *src=output+index(i,j);
                H8 x=read<H8>(src),y=read<H8>(src+8);
                F8 lo=__builtin_convertvector(__builtin_shufflevector(x,y,0,2,4,6,8,10,12,14),F8);
                F8 hi=__builtin_convertvector(__builtin_shufflevector(x,y,1,3,5,7,9,11,13,15),F8);
                memcpy(a+j*4,&lo,sizeof lo);
                memcpy(a+(j+p.columns)*4,&hi,sizeof hi);
            }
            for (;j<width;j++) {
                float x=output[index(i,j)];
                memcpy(a+j*4,&x,4);
                if (i+1<p.rows) {
                    float y=output[index(i+1,j)];
                    memcpy(a+(j+p.columns)*4,&y,4);
                }
            }
        }
    }
};
static_assert(offsetof(Packet,output)==3*tile*tile && sizeof(Packet)==4*tile*tile);
struct Scratch : Packet {
    float sum[height*tile];
    bool collect(const Product &p,bool add,const Packet *mapped=nullptr) {
        const auto *data=mapped ? mapped->output : output;
        for (unsigned i=0;i<p.rows;i++)
            for (unsigned j=0;j<p.columns-p.first;j++) {
                float x=data[index(i,j)];
                if (!std::isfinite(x)) return false;
                auto &v=sum[i*tile+j];
                v=(add?v:0)+x;
            }
        return true;
    }
    // Run the original grid for initial qualification and the audit mode.
    // A failed guard never publishes a partial tensor. The caller can
    // replay the preserved full GPU command before any downstream work.
    bool compare(const Product &p,bool full,double &relative,double &peak,bool panel=false,const Packet *mapped=nullptr) const {
        const auto *data=mapped ? mapped->output : output;
        double delta=0,norm=0;
        peak=0;
        unsigned end=full?p.columns:p.gpuColumns;
        for (unsigned i=0;i<p.rows;i++)
            for (unsigned j=p.first;j<end;j++) {
                double ref=read<float>(p.y+4*(size_t(i)*p.columns+j));
                double value=panel ? float(data[index(i,j-p.first)]) : sum[i*tile+j-p.first];
                double diff=std::abs(ref-value);
                if (!std::isfinite(diff)) return false;
                peak=std::max(peak,diff);
                delta+=diff*diff;
                norm+=ref*ref;
            }
        relative=std::sqrt(delta/std::max(1e-30,norm));
        return norm>0 && relative<=0.001 && peak<=0.002*std::sqrt(norm)+0.0001;
    }
    void publish(const Product &p) const {
        for (unsigned i=0;i<p.rows;i++)
            memcpy(p.y+4*(size_t(i)*p.columns+p.gpuColumns),sum+i*tile+p.gpuColumns-p.first,
                   (p.columns-p.gpuColumns)*4);
    }
};

#if defined(ELDEN_SIMDGROUP_TRIAL) || defined(ELDEN_NPU_RELEASE)
// Per-pipeline, measured decision. Different strides and extents cannot
// inherit an earlier calibration. Slow or busy queues have no claim on work.
struct VectorDecision {
    std::atomic<uint64_t> selection{0};
    unsigned gpuUs=0,wallUs[2]={};
    static uint64_t key(unsigned depth,unsigned rows) {return (uint64_t(depth)<<32)|(uint64_t(rows)<<2);}
    unsigned choice(unsigned depth,unsigned rows) const {
        auto v=selection.load(std::memory_order_acquire);
        return (v&~3ull)==key(depth,rows) ? unsigned(v&3u) : 0;
    }
    void publish(unsigned depth,unsigned rows) {
        unsigned best=0;
        uint64_t budget=uint64_t(gpuUs)*9;
        for (unsigned h=0;h<2;h++) if (wallUs[h] && uint64_t(wallUs[h])*10<budget) {
            budget=uint64_t(wallUs[h])*10;
            best=h+1;
        }
        selection.store(key(depth,rows)|best,std::memory_order_release);
    }
};
// Benchmark the original grid and a candidate on the same real inputs.
// Keep the original destination for qualification and never publish a
// losing or non-finite candidate. No function names or compiled hashes.
struct Comparison {
    std::atomic<int> *state;
    const uint8_t *reference,*candidate;
    const void *stamps;
    unsigned rows,depth,format;
    void finish() const {
        double delta=0,norm=0,peak=0;
        bool finite=true,variable=false;
        float initial=read<float>(reference);
        for (unsigned i=0;i<rows;i++) {
            float ref=read<float>(reference+4*i),alt=read<float>(candidate+4*i);
            double d=double(ref)-alt;
            if (!std::isfinite(d)) {finite=false;break;}
            variable|=ref!=initial;
            peak=std::max(peak,std::abs(d));
            norm+=double(ref)*ref;
            delta+=d*d;
        }
        uint64_t t[3];
        memcpy(t,stamps,sizeof t);
        double rms=std::sqrt(delta/std::max(1.e-30,norm));
        bool valid=finite && variable && norm>0 && rms<=0.00002 &&
            peak<=0.0002*std::sqrt(norm/rows)+0.00002;
        bool use=valid && t[0]<t[1] && t[1]<t[2] && (t[2]-t[1])*10 < (t[1]-t[0])*9;
        state->store(use ? 1 : -1);
        if constexpr (traceQueue) fprintf(stderr,"VECTOR fmt=%u rows=%u k=%u ok=%u use=%u rms=%.8g peak=%.8g ticks=%llu,%llu\n",
                format,rows,depth,valid,use,rms,peak,t[1]-t[0],t[2]-t[1]);
    }
};
#endif
} // namespace elden::compute
#include "Planes.h"
#include "NativeGrid.h"
#if defined(ELDEN_SIMDGROUP_TRIAL) || defined(ELDEN_NPU_RELEASE)
#include "Graph.h"
#endif
