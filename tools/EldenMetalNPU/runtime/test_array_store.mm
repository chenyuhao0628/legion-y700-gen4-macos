// SPDX-License-Identifier: BSD-2-Clause-Patent
// Exercise the actual Metal writeback kernel with synthetic FP16 panel
// data. This checks memory bounds and witnesses, not DSP execution.
#import <Metal/Metal.h>
#include "Stream.h"
#include <cassert>
#include <cstdio>
#include <initializer_list>

// Feed the real pack/store pipelines synthetic DSP receipts in the hardware
// tile order. Vary the activation per band, the weight per output column,
// and the sign per depth slice. Inspect the entire result and both guards.
static void stream(id<MTLDevice> device,id<MTLCommandQueue> queue,id<MTLLibrary> lib,
                   elden::compute::StreamPlan plan) {
    using namespace elden::compute;
    assert(plan.valid());
    auto pipeline=[&](NSString *name){
        auto p=[device newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:nil];
        assert(p);
        return p;
    };
    auto pack=pipeline(@"prepare_panel"),store=pipeline(@"store_panel");
    auto buffer=[&](unsigned bytes){return [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];};
    const unsigned rows=height*plan.bands,m=plan.columns,k=plan.depth;
    auto x=buffer(2*rows*k),w=buffer(2*m*k),y=buffer(2*(rows+2)*m);
    auto slots=buffer(ELDEN_QBYTES),stats=buffer(16*height*4),partial=buffer(4*tile*height);
    auto a=[](unsigned row){return float(1+row%7)/16;};
    auto b=[](unsigned col){return float(1+col%3)/8;};
    auto sign=[](unsigned i){return (i/tile)%2 ? -1 : 1;};
    int scale=0;
    for (unsigned i=0;i<k;i++) scale+=sign(i);
    auto ref=[&](unsigned r,unsigned c){return __fp16(a(r)*b(c)*scale);};
    auto *out=(__fp16 *)y.contents;
    for (unsigned i=0;i<rows*k;i++) ((__fp16 *)x.contents)[i]=a(i/k)*sign(i%k);
    for (unsigned i=0;i<m*k;i++) ((__fp16 *)w.contents)[i]=b(i/k);
    for (bool audit:{true,false}) {
        for (unsigned i=0;i<(rows+2)*m;i++) {
            unsigned row=i/m-1;
            out[i]=row<rows && (audit || row<group) ? ref(row,i%m) : -7;
        }
        memset(partial.contents,0xff,partial.length);
        for (unsigned step=0;step<plan.waves();step++) {
            @autoreleasepool {
                auto wave=plan.at(step);
                auto run=[&](bool write) {
                    auto cb=[queue commandBuffer];
                    auto enc=[cb computeCommandEncoder];
                    [enc setComputePipelineState:write ? store : pack];
                    for (unsigned j=0;j<wave.slots();j+=write ? wave.parts : 1) {
                        auto l=PanelLimits::make(wave,j,m,k,audit);
                        [enc setBytes:&l length:sizeof l atIndex:0];
                        if (write) {
                            [enc setBuffer:slots offset:j*ELDEN_DMA_BYTES atIndex:1];
                            [enc setBuffer:y offset:2*m atIndex:2];
                            [enc setBuffer:stats offset:16*j*height atIndex:3];
                            [enc setBuffer:x offset:0 atIndex:4];
                            [enc setBuffer:w offset:0 atIndex:5];
                            [enc setBuffer:partial offset:0 atIndex:6];
                        } else {
                            [enc setBuffer:w offset:0 atIndex:1];
                            [enc setBuffer:x offset:0 atIndex:2];
                            [enc setBuffer:slots offset:j*ELDEN_DMA_BYTES atIndex:3];
                        }
                        const unsigned blocks=l.xt+(wave.reuseWeights ? 0 : l.kt*l.nt);
                        [enc dispatchThreadgroups:MTLSizeMake(write ? height : blocks*8,1,1)
                            threadsPerThreadgroup:MTLSizeMake(write ? 32 : 128,1,1)];
                    }
                    [enc endEncoding];
                    [cb commit];
                    [cb waitUntilCompleted];
                    assert(cb.status==MTLCommandBufferStatusCompleted);
                };
                run(false);
                for (unsigned j=0;j<wave.slots();j++) {
                    const auto l=PanelLimits::make(wave,j,m,k,audit);
                    auto *p=(__fp16 *)slots.contents+j*ELDEN_DMA_BYTES/2;
                    for (unsigned r=0;r<height;r+=17)
                        for (unsigned t=0;t<l.kt*32;t+=13)
                            assert(p[eldenTileIndex(r,t,l.kt)]==a(r+l.row)*sign(l.offset+t));
                    for (unsigned c=0;c<l.nt*32;c+=11)
                        for (unsigned t=0;t<l.kt*32;t+=13)
                            assert(p[524288+(c/32*l.kt+t/32)*1024+((t&30)*32)+(c%32)*2+(t&1)]==
                                   (l.first+c<m ? b(l.first+c) : 0));
                    const unsigned width=std::min(m-l.first,tile);
                    for (unsigned r=0;r<height;r++) for (unsigned c=0;c<width;c++)
                        p[1572864+eldenTileIndex(r,c,l.nt)]=a(l.row+r)*b(l.first+c)*sign(l.offset)*(32*l.kt);
                }
                run(true);
                for (unsigned j=0;j<wave.slots();j+=wave.parts) {
                    float *row=(float *)stats.contents+4*j*height;
                    for (unsigned r=0;r<height;r++)
                        assert(row[r*4+1]==0 && row[r*4+2]==0 && row[r*4+3]==0);
                    if (wave.final) assert(row[0]>0);
                    if (!wave.final && !audit)
                        assert(out[(wave.row+group+1)*m+wave.first(j)]==-7);
                }
            }
        }
        for (unsigned i=0;i<(rows+2)*m;i++) {
            unsigned row=i/m-1;
            assert(out[i]==(row<rows ? ref(row,i%m) : -7));
        }
    }
    printf("PASS Metal stream %u x %u x %u, %u waves, audit and publication\n",rows,m,k,plan.waves());
}

int main(int argc,char **argv) {
    @autoreleasepool {
        if (argc!=2) return 1;
        NSError *error=nil;
        NSString *source=[NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:&error];
        auto device=MTLCreateSystemDefaultDevice();
        auto lib=source ? [device newLibraryWithSource:source options:nil error:&error] : nil;
        auto pipe=lib ? [device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"store_panel"] error:&error] : nil;
        if (!pipe || pipe.threadExecutionWidth<32) {NSLog(@"%@",error);return 2;}
        auto queue=[device newCommandQueue];
        constexpr unsigned m=1152,k=1280,base=640,n=469,overlap=64;
        auto buffer=[&](unsigned bytes){return [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];};
        auto x=buffer(2*(base+n)*k),w=buffer(2*m*k),y=buffer(2*(base+n+1)*m);
        auto panels=buffer(2*4194304),stats=buffer(16*n);
        auto *out=(__fp16 *)y.contents;
        for (unsigned i=0;i<(base+n)*k;i++) ((__fp16 *)x.contents)[i]=0.25f;
        for (unsigned i=0;i<m*k;i++) ((__fp16 *)w.contents)[i]=0.125f;
        for (unsigned i=0;i<(base+n+1)*m;i++) out[i]=i<(base+overlap)*m ? 40 : -1;
        for (unsigned start:{0u,1024u}) {
            unsigned width=start ? m-start : 1024,nt=width/32;
            unsigned limits[]={n,m,k,start,overlap,2,3,0,2,32,nt,0,0,0,0};
            auto *p=(__fp16 *)panels.contents+1572864;
            for (unsigned r=0;r<n;r++) for (unsigned c=0;c<width;c++) {
                unsigned slot=eldenTileIndex(r,c,nt);
                p[slot]=32;
                p[2097152+slot]=8;
            }
            auto run=[&]{
                auto cb=[queue commandBuffer];
                auto enc=[cb computeCommandEncoder];
                [enc setComputePipelineState:pipe];
                [enc setBytes:limits length:sizeof limits atIndex:0];
                [enc setBuffer:panels offset:0 atIndex:1];
                [enc setBuffer:y offset:2*base*m atIndex:2];
                [enc setBuffer:stats offset:0 atIndex:3];
                [enc setBuffer:x offset:2*base*k atIndex:4];
                [enc setBuffer:w offset:0 atIndex:5];
                [enc setBuffer:stats offset:0 atIndex:6];
                [enc dispatchThreadgroups:MTLSizeMake(n,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
                [enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                assert(cb.status==MTLCommandBufferStatusCompleted);
            };
            auto *rows=(float *)stats.contents;
            run();
            for (unsigned r=0;r<n;r++) {
                assert(!rows[4*r+1] && !rows[4*r+2] && !rows[4*r+3]);
                if (r<overlap) assert(rows[4*r]>0);
            }
            // Deliberately corrupt the witness. Its GPU value must survive
            // so that the caller can reject the candidate and replay.
            p[eldenTileIndex(5,11,nt)]=31;
            run();
            assert(rows[5*4+1]==1 && rows[5*4+2]==1);
        }
        for (unsigned i=0;i<(base+n+1)*m;i++)
            assert(out[i]==(i<(base+n)*m ? 40 : -1));
        stream(device,queue,lib,{5,4224,1056});
        stream(device,queue,lib,{2,1152,4128});
        stream(device,queue,lib,{1,352,9248});
        puts("PASS FP16 Metal row tail, two depth/column panels, corruption and guard row");
    }
}
