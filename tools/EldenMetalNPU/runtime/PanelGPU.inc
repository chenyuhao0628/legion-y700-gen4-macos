// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "Dma.h"

// A process-local Metal arena in the system driver. The isolated direct
// test can instead map the kernel lease into both IOMMUs.
namespace elden::compute {
static NSString *panelSource=@R"msl(
#include <metal_stdlib>
using namespace metal;
struct Limits { uint n,m,k,first,gpu,scalar,kind,offset,parts,kt,nt,xt,row,carry,partial; };
struct Block { half scale; char q[32]; };
kernel void prepare_panel(constant Limits &s [[buffer(0)]],
                          device const half *w [[buffer(1)]],
                          device const half *x [[buffer(2)]],
                          device half *panel [[buffer(3)]],
                          uint i [[thread_position_in_grid]]) {
    uint j=i/1024, r=i%1024/64*2+i%2, c=i%64/2;
    half value=0;
    if (i<s.xt*1024) {
        uint row=j/s.kt*32+r,k=j%s.kt*32+c+s.offset;
        if (row<s.n && k<s.k) {
            uint ix=(row+s.row)*s.k+k;
            value=s.scalar==2 ? x[ix] : half(((device const float *)x)[ix]);
        }
    } else {
        j-=s.xt;
        uint col=s.first+j/s.kt*32+c, k=j%s.kt*32+r+s.offset;
        if (col<s.m && k<s.k) {
            if (s.kind) value=w[col*s.k+k];
            else {
                device const Block &b=((device const Block *)w)[(col*s.k+k)/32];
                value=b.scale*half(b.q[k%32]);
            }
        }
    }
    panel[i+(i<s.xt*1024 ? 0 : 524288-s.xt*1024)]=value;
}
// One SIMD group per row. Only the checked prefix contributes to
// the error norm. Every candidate component is checked for NaN/Inf.
// The output stays inside this submission until the guard passes.
kernel void store_panel(constant Limits &s [[buffer(0)]],device const half *panel [[buffer(1)]],
                        device float *y [[buffer(2)]],device float4 *rowStats [[buffer(3)]],
                        device const half *x [[buffer(4)]],device const half *w [[buffer(5)]],
                        device float *partial [[buffer(6)]],
                        uint r [[threadgroup_position_in_grid]],uint lane [[thread_index_in_threadgroup]]) {
    if (r>=s.n) return;
    float error=0,norm=0,peak=0;
    uint bad=0;
    for (uint c=lane;c<1024 && c+s.first<s.m;c+=32) {
        uint slot=(r/32*s.nt+c/32)*1024+(r&30)*32+(c&31)*2+(r&1);
        float value=s.carry ? partial[r*1024+c] : 0;
        for (uint part=0;part<s.parts;part++) {
            half h=panel[part*2097152+1572864+slot];
            bad|=uint((as_type<ushort>(h)&0x7c00)==0x7c00);
            value+=float(h);
        }
        if (s.partial) {
            partial[r*1024+c]=value;
            continue;
        }
        uint ix=(r+s.row)*s.m+s.first+c;
        if (s.kind==3 ? r<s.gpu : s.first+c<s.gpu) {
            float ref=s.kind>=2 ? float(((device half *)y)[ix]) : y[ix];
            float delta=abs(value-ref);
            bad|=uint((as_type<uint>(ref)&0x7f800000)==0x7f800000);
            error+=delta*delta;
            norm+=ref*ref;
            peak=max(peak,delta);
            // The prefix is an independent witness only for whole jobs.
            // On failure executeRing replays the entire original dispatch.
            if (s.first || s.kind==3) continue;
        }
        if (s.kind>=2) {
            // A sum of finite partials can overflow the final FP16 cast.
            half rounded=half(value);
            bad|=uint((as_type<ushort>(rounded)&0x7c00)==0x7c00);
            ((device half *)y)[ix]=rounded;
        } else y[ix]=value;
    }
    // A second check outside the common prefix, including later panels
    // which have no overlap at all. Load the original dense operands
    // directly, independently of the packing and DSP tile addresses.
    threadgroup float reference[64];
    uint c0=s.kind==3 ? s.first : max(s.first,s.gpu);
    if (!r && !s.partial && s.kind && s.scalar==2 && s.n>=8 && c0+8<=s.m) {
        simdgroup_float8x8 check=make_filled_simdgroup_matrix<float,8,8>(0);
        for (uint k=0;k<s.k;k+=8) {
            simdgroup_half8x8 a,b;
            simdgroup_load(a,x+(s.row+s.n-8)*s.k+k,s.k);
            simdgroup_load(b,w+c0*s.k+k,s.k,ulong2(0),true);
            simdgroup_multiply_accumulate(check,a,b,check);
        }
        simdgroup_store(check,reference,8);
        simdgroup_barrier(mem_flags::mem_threadgroup);
        for (uint index=lane;index<64;index+=32) {
            uint row=s.n-8+index/8,col=c0-s.first+index%8;
            uint slot=(row/32*s.nt+col/32)*1024+(row&30)*32+(col&31)*2+(row&1);
            float v=s.carry ? partial[row*1024+col] : 0;
            for (uint part=0;part<s.parts;part++) v+=float(panel[part*2097152+1572864+slot]);
            float ref=reference[index],delta=abs(ref-v);
            bad|=uint((as_type<uint>(ref)&0x7f800000)==0x7f800000);
            norm+=ref*ref; error+=delta*delta; peak=max(peak,delta);
        }
    }
    float4 stats=float4(simd_sum(norm),simd_sum(error),simd_max(peak),simd_sum(float(bad)));
    if (!lane) rowStats[r]=stats;
}
)msl";

#ifdef ELDEN_NPU_RELEASE
static NSString *vectorSource=@R"msl(
#include <metal_stdlib>
using namespace metal;
struct V { uint rows,depth,first,count,hmx,check; };
struct Q { half scale; packed_char4 v[8]; };
kernel void stripe_q8(constant V &s [[buffer(0)]],device const Q *weights [[buffer(1)]],
                      device const float *input [[buffer(2)]],device uint *data [[buffer(3)]],
                      uint i [[thread_position_in_grid]]) {
    // All 32 lanes of an activation block share one power-of-two
    // scale. The three balanced base-256 digits fit signed bytes.
    if (i<s.depth) {
        float v=input[i];
        uint e=simd_max((as_type<uint>(v)>>23)&255u);
        float step=as_type<float>((max(e,22u)-21u)<<23);
        int q=e==255 ? 0 : int(rint(v/step));
        int mid=(q+128)>>8,hi=(mid+128)>>8;
        uint b=(i/32)*32;
        device uchar *digits=(device uchar *)(data+b);
        digits[i%32]=uchar(q&255);
        digits[i%32+32]=uchar(mid&255);
        digits[i%32+64]=uchar(hi&255);
        if (!(i%32)) data[b+24]=e==255 ? 0x7fc00000u : as_type<uint>(step);
    }
    if (i>=s.count*(s.depth/32)) return;
    uint lane=i%32,block=(i/32)%(s.depth/32),r=i/s.depth*32+lane+s.first;
    device const Q &q=weights[r*(s.depth/32)+block];
    uint dst=262144+(i/32)*288+lane;
    for (uint j=0;j<8;j++) data[dst+j*32]=as_type<uint>(char4(q.v[j]));
    data[dst+256]=as_type<uint>(float(q.scale));
}
kernel void join_q8(constant V &s [[buffer(0)]],device const uint *data [[buffer(1)]],
                    device float *out [[buffer(2)]],device float *checked [[buffer(3)]],
                    uint i [[thread_position_in_grid]]) {
    if (i>=s.count) return;
    float value=0;
    if (s.hmx) value=float(((device const half *)data)[(i/32)*1024+(i%32)*2]);
    else for (uint b=0;b<s.depth/32;b++) {
        uint block=(i/32)*(s.depth/32)+b;
        uint j=786432+block*96+i%32;
        float dot=(float(as_type<int>(data[j+64]))*256.f+float(as_type<int>(data[j+32])))*256.f+
                  float(as_type<int>(data[j]));
        float scale=as_type<float>(data[b*32+24])*as_type<float>(data[262144+block*288+256+i%32]);
        value+=dot*scale;
    }
    if (s.check || i<32) checked[i]=value;
    else out[s.first+i]=value;
}
)msl";

#endif
struct Conversion {
#ifdef ELDEN_NPU_RELEASE
    AdrenoComputePipeline *stripe=nil,*join=nil;
#endif
    AdrenoDevice *device=nil;
    id<MTLBuffer> packet=nil;
    AdrenoComputePipeline *pack=nil,*store=nil;
    explicit Conversion(AdrenoDevice *d):device(d) {
        auto &io=elden::queueSession();
#ifdef ELDEN_NPU_RELEASE
        if (io.arena.create()) {
            packet=[d newBufferWithBytesNoCopy:io.arena.bytes length:ELDEN_QBYTES
                    options:MTLResourceStorageModeShared deallocator:nil];
            io.shared=packet && packet.contents==io.arena.bytes;
        }
        if (!io.shared) {
            packet=nil;
            io.arena.clear();
            // Fail back to the original grid. Never stage a second payload.
            return;
        }
        if (!packet || !packet.contents) return;
        io.base=static_cast<uint8_t *>(packet.contents);
        io.owner=getpid();
        io.queued=true;
#else
        if (!io.open()) return;
        auto data=reinterpret_cast<void *>(io.address);
        packet=[d newBufferWithBytesNoCopy:data length:io.length options:MTLResourceStorageModeShared deallocator:nil];
        if (!packet || packet.contents!=data) return;
#endif
        NSError *error=nil;
        auto lib=[d newLibraryWithSource:panelSource options:nil error:&error];
        auto build=[&](NSString *name) -> AdrenoComputePipeline * {
            auto f=[lib newFunctionWithName:name];
            return f ? (AdrenoComputePipeline *)[d newComputePipelineStateWithFunction:f error:nil] : nil;
        };
        pack=build(@"prepare_panel");
        store=build(@"store_panel");
#ifdef ELDEN_NPU_RELEASE
        lib=[d newLibraryWithSource:vectorSource options:nil error:&error];
        if (lib) {
            stripe=build(@"stripe_q8");
            join=build(@"join_q8");
        }
#endif
        if constexpr (traceQueue) fprintf(stderr,"DMA Metal ready=%u pack=%u store=%u %.200s\n",!!packet,!!pack,!!store,error.localizedDescription.UTF8String?:"");
    }
};
static Conversion &conversion(AdrenoDevice *device) {
    static Conversion session(device);
    return session;
}
// Argument tables never change while their commands are in flight.
// Reuse them for both the original one-wave path and tall/wide streams.
struct PanelCommand {
    VkPipeline pipeline=nullptr;
    uint64_t table=0;
    unsigned shared=0;
    void encode(adreno::Device *gpu,VkCommandBuffer cb,uint64_t timestamp,
                unsigned groups,bool write) const {
        vkCmdBindPipeline(cb,VK_PIPELINE_BIND_POINT_COMPUTE,pipeline);
        vkCmdPushConstants(cb,gpu->layout,VK_SHADER_STAGE_ALL,shader::recordAddressOffset(shader::Stage::Compute),sizeof table,&table);
        adreno::Dispatch d{};
        d.threadgroups[0]=groups;
        d.threadgroups[1]=d.threadgroups[2]=1;
        d.threadsPerThreadgroup[0]=write ? 32 : 128;
        d.threadsPerThreadgroup[1]=d.threadsPerThreadgroup[2]=1;
        d.threadgroupBytes=shared;
        adreno::writeTimestamp(cb,timestamp,false);
        adreno::dispatch(cb,d);
        adreno::writeTimestamp(cb,timestamp+8,true);
        Barrier all;
        all.add(everyUnit,everyUnit);
        record(cb,all);
    }
};
static PanelCommand panelCommand(Recording &rec,Conversion &transfer,const StageArguments &original,
                                 bool write,Slice config,unsigned slot,unsigned slots,uint64_t stats,
                                 uint64_t scratch=0,unsigned rows=height) {
    StageArguments args=original;
    args.setAddress(config.address,sizeof(PanelLimits),0);
    args.setAddress(transfer.packet.gpuAddress+slot*ELDEN_DMA_BYTES,slots*ELDEN_DMA_BYTES,write ? 1 : 3);
    if (write) {
        const auto &w=original.buffer(1),&x=original.buffer(2),&y=original.buffer(3);
        args.setAddress(y.address(),y.bytes(),2);
        args.setAddress(stats,rows*16,3);
        args.setAddress(x.address(),x.bytes(),4);
        args.setAddress(w.address(),w.bytes(),5);
        // Unused for a complete inner product. Supply a valid binding
        // without allocating a second accumulator per recording.
        args.setAddress(scratch ? scratch : stats,scratch ? height*tile*4 : 16,6);
    }
    shader::Grid grid{};
    uint32_t shared[shader::imageblockMemory+1]={};
    const StageArguments::Rest kernel={.grid=&grid,.threadgroup=shared};
    auto pipe=write ? transfer.store : transfer.pack;
    return {pipe->_pipeline,args.write(rec.upkeep,pipe->_kernel,kernel),
            unsigned((pipe->_threadgroupBytes+15)&~15u)};
}
struct StreamGPU {
    Upkeep *owner=nullptr;
    struct Phase {
        PanelCommand cmd;
        Slice limits{};
    } pack[ELDEN_QSLOTS],store[ELDEN_QSLOTS];
};
static void prepareStream(Recording &rec,Segment &s,const StageArguments &original,Conversion &transfer) {
    const auto plan=s.product.stream();
    if (!plan.valid() || s.product.rows!=height) return;
    uint64_t scratch=0;
    if (plan.parts()>ELDEN_QSLOTS) {
        // Like the four DMA slots this is shared by the single producer,
        // never by concurrent submissions. The first depth wave overwrites it.
        static id<MTLBuffer> partial=[rec.device newBufferWithLength:height*tile*4 options:MTLResourceStorageModePrivate];
        if (!partial || !(scratch=partial.gpuAddress)) return;
    }
    auto state=std::make_shared<StreamGPU>();
    state->owner=&rec.upkeep;
    s.conversion=rec.upkeep.allocate(ELDEN_QSLOTS*(32+height*16));
    for (unsigned j=0;j<plan.at(0).slots();j++) {
        auto &a=state->pack[j],&b=state->store[j];
        a.limits=rec.upkeep.allocate(sizeof(PanelLimits));
        b.limits=rec.upkeep.allocate(sizeof(PanelLimits));
        a.cmd=panelCommand(rec,transfer,original,false,a.limits,j,1,0);
        b.cmd=panelCommand(rec,transfer,original,true,b.limits,j,ELDEN_QSLOTS-j,
                           s.conversion.address+32*ELDEN_QSLOTS+16*j*height,scratch);
    }
    s.stream=std::move(state);
    s.packets=plan.at(0).slots();
}

// Turnip command buffers are single-use. Record one per step with the
// previous store followed by the next input pack. Recycle at its fence.
VkCommandBuffer streamStep(const Segment &s,adreno::Device *gpu,Wave previous,Wave next,bool audit) {
    const auto &p=s.product;
    auto cb=adreno::begin(gpu,VK_COMMAND_BUFFER_LEVEL_PRIMARY,nullptr);
    if (!cb) return nullptr;
    for (unsigned j=0;j<previous.slots();j+=previous.parts) {
        auto &b=s.stream->store[j];
        const auto limits=PanelLimits::make(previous,j,p.columns,p.depth,audit);
        memcpy(b.limits.contents,&limits,sizeof limits);
        b.cmd.encode(gpu,cb,s.conversion.address+32*(j+previous.parts-1)+16,height,true);
    }
    if (elden::repack()) next.reuseInput=next.reuseWeights=false;
    for (unsigned j=0;j<next.slots();j++) {
        auto &a=s.stream->pack[j];
        const auto limits=PanelLimits::make(next,j,p.columns,p.depth,false);
        memcpy(a.limits.contents,&limits,sizeof limits);
        const unsigned blocks=limits.xt+(next.reuseWeights ? 0 : limits.kt*limits.nt);
        a.cmd.encode(gpu,cb,s.conversion.address+32*j,blocks*8,false);
    }
    if (vkEndCommandBuffer(cb)==VK_SUCCESS) return cb;
    adreno::recycle(gpu,cb);
    return nullptr;
}
void releaseStep(const Segment &s,adreno::Device *gpu,VkCommandBuffer cb,bool complete) {
    if (complete) adreno::recycle(gpu,cb);
    else s.stream->owner->retain(cb); // leave failed waits to recording retirement
}

static void prepareConversion(Recording &rec,Segment &s,const StageArguments &original,
                              bool vectorTest=false,unsigned arrayPackets=0) {
    if (!elden::dmaRequested() || (!elden::ringRequested() && s.product.depth>tile)) return;
    auto &transfer=conversion(rec.device);
    if (rec.device!=transfer.device || !transfer.pack || !transfer.store || transfer.store.threadExecutionWidth<32) return;
    auto &p=s.product;
    const bool queue=elden::queueSession().queued;
    unsigned count=1;
    if (queue) {
        count=vectorTest ? (p.columns+tile-1)/tile :
              p.halfOutput ? arrayPackets : s.balance->partition(p);
        if (!count) return;
        if (p.halfOutput) {
            // Complete columns of the selected rows, with an independent witness.
            if (p.first || count!=Balance::chunks(p)*((p.columns+tile-1)/tile)) return;
            if (p.streaming()) return prepareStream(rec,s,original,transfer);
        } else if (!vectorTest && !s.balance->whole(p,count)) s.balance->trim(p,count);
        s.packets=count;
    }
    s.conversion=rec.upkeep.allocate(count*(32+p.rows*16));
    const uint64_t stats=s.conversion.address+32*count;
    auto gpu=rec.device->_gpu;
    auto begin=[&]() -> VkCommandBuffer {
        auto cb=adreno::begin(gpu,VK_COMMAND_BUFFER_LEVEL_PRIMARY,nullptr);
        if (!cb) {rec.failWithoutMemoryFor(@"DMA conversion");return cb;}
        rec.upkeep.retain(cb);
        return cb;
    };
    auto finish=[&](VkCommandBuffer cb) {
        if (cb && vkEndCommandBuffer(cb)!=VK_SUCCESS) rec.failWithoutMemoryFor(@"DMA commands");
    };
    for (unsigned slot=0;slot<count;slot++) {
        const unsigned parts=Balance::chunks(p);
        unsigned first=p.first+slot/parts*tile, offset=slot%parts*tile;
        unsigned kt=queue ? std::min(tile,p.depth-offset)/32 : 32;
        unsigned nt=queue ? (std::min(tile,p.columns-first)+31)/32 : 32;
        unsigned mt=queue ? (p.rows+31)/32 : 16;
        const bool repeat=queue && parts==1 && slot!=0 && !elden::repack();
        s.geometry[slot]=eldenTilePlan(mt,nt,kt) | (repeat ? ELDEN_QREUSE : 0);
        auto encode=[&](bool write,bool skipX=false,bool skipW=false) {
            const unsigned xt=skipX ? 0 : mt*kt;
            const PanelLimits limits{p.rows,p.columns,p.depth,first,p.gpuColumns,p.scalar,
                                     p.splitRows() ? 3u : p.halfOutput ? 2u : unsigned(p.format),
                                     offset,parts,kt,nt,xt,0,0,0};
            auto config=rec.upkeep.copy(&limits,sizeof limits);
            auto cb=begin();
            if (!cb) return cb;
            const unsigned base=write ? slot-slot%parts : slot;
            auto cmd=panelCommand(rec,transfer,original,write,config,base,write ? parts : 1,
                                  stats+slot*p.rows*16,0,p.rows);
            cmd.encode(gpu,cb,s.conversion.address+32*slot+(write ? 16 : 0),
                       write ? p.rows : (xt+(skipW ? 0 : nt*kt))*8,write);
            finish(cb);
            return cb;
        };
        if (queue) {
            s.prepares[slot]=encode(false,repeat);
            if (!slot && parts==1 && !vectorTest && !elden::repack()) {
                if (s.adjacent) s.reuseX=encode(false,true);
                if (p.w && count<=2) s.reuseW=encode(false,false,true);
            }
            if (!vectorTest && (slot+1)%parts==0) s.stores[slot]=encode(true);
        } else {
            s.pack=encode(false);
            s.store=encode(true);
        }
    }
}
} // namespace elden::compute
#include "BatchGPU.inc"
#ifdef ELDEN_NPU_RELEASE
#include "VectorGPU.inc"
#endif
