// SPDX-License-Identifier: BSD-2-Clause-Patent
// A 32-lane stripe consumes the quantized blocks of 32 consecutive rows.
// The producer transposes packed bytes without changing signed values. The DSP
// reads exactly these pages. No CPU expansion or FP16 matrix intermediate.
namespace elden::compute {
static void encodeVector(Recording &rec,Segment &s,const StageArguments &original,
                         const adreno::Dispatch &dotGrid,AdrenoComputePipeline *dot,
                         uint64_t table,VectorDecision &decision,unsigned depth,unsigned rows,bool probe) {
    const unsigned blocks=depth/32;
    if (!blocks || blocks>512 || rows<64 || depth%32) return;
    const unsigned groups=std::min({32u,rows/32,2097152u/1152/blocks});
    if (groups<2) return;
    auto &transfer=conversion(rec.device);
    if (transfer.device!=rec.device || !transfer.packet || !transfer.stripe || !transfer.join) return;
    auto &v=s.vector;
    v.count=groups*32;
    v.first=rows-v.count;
    v.rows=rows;
    v.depth=depth;
    v.plan=eldenVectorPlan(groups,blocks);
    v.checked=rec.upkeep.allocate(4*v.count,128);
    s.weightOwner=original.buffer(1).memory;
    v.weights=static_cast<const uint8_t *>(sharedSpan(original.buffer(1)).base)+size_t(v.first)*blocks*34;
    v.output=static_cast<const float *>(sharedSpan(original.buffer(3)).base);
    auto gpu=rec.device->_gpu;
    auto encode=[&](AdrenoComputePipeline *pipe,unsigned n,StageArguments args,uint64_t bound) {
        auto cb=adreno::begin(gpu,VK_COMMAND_BUFFER_LEVEL_PRIMARY,nullptr);
        if (!cb) {rec.failWithoutMemoryFor(@"vector command"); return cb;}
        rec.upkeep.retain(cb);
        rec.upkeep.retain(pipe);
        shader::Grid grid{};
        uint32_t shared[shader::imageblockMemory+1]={};
        const StageArguments::Rest kernel={.grid=&grid,.threadgroup=shared};
        if (!bound) bound=args.write(rec.upkeep,pipe->_kernel,kernel);
        vkCmdBindPipeline(cb,VK_PIPELINE_BIND_POINT_COMPUTE,pipe->_pipeline);
        vkCmdPushConstants(cb,rec.device->_gpu->layout,VK_SHADER_STAGE_ALL,
                           shader::recordAddressOffset(shader::Stage::Compute),sizeof bound,&bound);
        auto d=dotGrid;
        d.threadgroups[0]=n;
        d.threadgroupBytes=(pipe->_threadgroupBytes+15)&~15u;
        adreno::dispatch(cb,d);
        Barrier all;
        all.add(everyUnit,everyUnit);
        record(cb,all);
        if (vkEndCommandBuffer(cb)!=VK_SUCCESS) {rec.failWithoutMemoryFor(@"vector dispatch");return VkCommandBuffer{};}
        return cb;
    };
    const uint64_t arena=transfer.packet.gpuAddress;
    for (unsigned h=0;h<2;h++) {
        if (h && (!transfer.pack || blocks>32)) break;
        const uint32_t limits[]={rows,depth,v.first,v.count,h,unsigned(probe)};
        auto config=rec.upkeep.copy(limits,sizeof limits);
        StageArguments args=original;
        args.setAddress(config.address,sizeof limits,0);
        args.setAddress(arena,ELDEN_DMA_INPUT,3);
        if (!h) {
            v.prepare[h]=encode(transfer.stripe,groups*blocks,args,0);
            const uint32_t onlyX[]={rows,depth,v.first,0,0,unsigned(probe)};
            auto activation=rec.upkeep.copy(onlyX,sizeof onlyX);
            args.setAddress(activation.address,sizeof onlyX,0);
            v.activation=encode(transfer.stripe,blocks,args,0);
        }
        else {
            const uint32_t shape[]={1,rows,depth,v.first,0,4,0,0,1,blocks,groups,blocks};
            auto temp=rec.upkeep.copy(shape,sizeof shape);
            args.setAddress(temp.address,sizeof shape,0);
            v.prepare[h]=encode(transfer.pack,(groups+1)*blocks*32,args,0);
        }
        args.setAddress(config.address,sizeof limits,0);
        unsigned offset=h ? ELDEN_DMA_INPUT : 0;
        args.setAddress(arena+offset,ELDEN_DMA_BYTES-offset,1);
        args.setAddress(original.buffer(3).address(),original.buffer(3).bytes(),2);
        args.setAddress(v.checked.address,4*v.count,3);
        v.join[h]=encode(transfer.join,groups,args,0);
    }
    // Include the GPU work remaining after the split in the calibration.
    // The first 32 rows of the DSP range provide an independent overlap.
    v.prefix=encode(dot,v.first+32,original,table);
    v.decision=&decision;
}
} // namespace elden::compute
