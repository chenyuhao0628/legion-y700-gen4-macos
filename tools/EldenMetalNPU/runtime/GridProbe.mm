// SPDX-License-Identifier: BSD-2-Clause-Patent
// Independent Metal client. A deliberately ragged grid, no ggml or RPC.
// Change the operation after two runs to force the guard to replay it.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "Unified.h"
#include <chrono>
#include <cstdio>

static NSString *source=@R"metal(
#include <metal_stdlib>
using namespace metal;
struct Args {
    int depth, weights;
    ulong stepW, planeW, volumeW;
    int batches, unused;
    ulong scalar, stepX, planeX, volumeX;
    int columns, rows;
    short rep2, rep3;
    uint reserved;
};
kernel void project_features(constant Args &a [[buffer(0)]],
                             device const half *w [[buffer(1)]],
                             device const half *x [[buffer(2)]],
                             device float *out [[buffer(3)]],
                             threadgroup float *partial [[threadgroup(0)]],
                             uint2 g [[threadgroup_position_in_grid]],
                             uint lane [[thread_index_in_threadgroup]]) {
    for (uint t=lane;t<2048;t+=128) {
        uint row=g.x*32+t/64, col=g.y*64+t%64;
        float acc=0;
        if (row<uint(a.rows) && col<uint(a.columns)) {
            for (int k=0;k<a.depth;k++) acc+=float(x[row*a.depth+k])*float(w[col*a.depth+k]);
        }
        partial[t]=acc;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint t=lane;t<2048;t+=128) {
        uint row=g.x*32+t/64, col=g.y*64+t%64;
        if (row<uint(a.rows) && col<uint(a.columns))
            out[row*a.columns+col]=partial[t]+(x[0]<0 ? 3.f : 0.f);
    }
}
// A real GPU consumer immediately after the three sibling dispatches.
// A missing join, early publication or a replay after this sum is visible.
kernel void consume_features(device const float *a [[buffer(0)]],
                             device const float *b [[buffer(1)]],
                             device const float *c [[buffer(2)]],
                             device float *sum [[buffer(3)]],
                             constant uint &count [[buffer(4)]],
                             uint i [[thread_position_in_grid]]) {
    if (i<count) sum[i]=a[i]+b[i]+c[i];
}
)metal";

int main(int argc,char **argv) {
    @autoreleasepool {
        const bool bench=argc==2 && !strcmp(argv[1],"--bench");
        const bool step=argc==2 && !strcmp(argv[1],"--step");
        const bool reuse=argc==2 && !strcmp(argv[1],"--reuse");
        if (argc!=1 && !bench && !step && !reuse) return 64;
        using Clock=std::chrono::steady_clock;
        using namespace elden::compute;
        constexpr unsigned n=431,m=1859,k=896;
        Layout l={k,1,k*2,m*k*2,m*k*2,1,0,2,k*2,n*k*2,n*k*2,m,n,1,1,0};
        auto gpu=MTLCreateSystemDefaultDevice();
        NSError *error=nil;
        auto lib=[gpu newLibraryWithSource:source options:nil error:&error];
        if (!lib) {fprintf(stderr,"%s\n",error.localizedDescription.UTF8String);return 2;}
        auto f=[lib newFunctionWithName:@"project_features"];
        auto p=[gpu newComputePipelineStateWithFunction:f error:&error];
        auto consume=[gpu newComputePipelineStateWithFunction:[lib newFunctionWithName:@"consume_features"] error:&error];
        auto queue=[gpu newCommandQueue];
        auto buffer=[&](unsigned bytes){return [gpu newBufferWithLength:bytes options:MTLResourceStorageModeShared];};
        auto w=buffer(m*k*2),x=buffer(n*k*2),out=buffer(n*m*4);
        auto second=buffer(n*m*4),third=buffer(n*m*4),sum=buffer(n*m*4);
        if (!p || !queue || !w || !x || !out || !second || !third || !sum || !consume) return 3;
        // Resolve the shared views once. Access their elements only after
        // producer completion, including every result of every timed round.
        auto *wData=static_cast<Half *>(w.contents);
        auto *xData=static_cast<Half *>(x.contents);
        auto *outData=static_cast<const float *>(out.contents);
        auto *secondData=static_cast<const float *>(second.contents);
        auto *thirdData=static_cast<const float *>(third.contents);
        auto *sumData=static_cast<const float *>(sum.contents);
        for (unsigned i=0;i<m*k;i++) wData[i]=Half(int(i/k%5)-2);
        for (int round=0;step ? getchar()=='+' : round<(bench||reuse?10:4);round++) {
            const int sign=!bench && !step && !reuse && round==2?-1:1;
            unsigned parity=bench || reuse || step ? round%2 : 0;
            for (unsigned i=0;i<n*k;i++) xData[i]=Half(sign*((i/k+parity)%2+1.f)/4.f);
            for (id<MTLBuffer> dest in @[out,second,third,sum]) memset(dest.contents,0xff,dest.length);
            auto start=Clock::now();
            auto cb=[queue commandBuffer];
            // Mutate a weight outside the overlap. A pointer-only cache
            // passes the guard but fails the exhaustive check below.
            if (reuse && round==4) wData[m*k-1]+=Half(4);
            if (reuse && round==7) {
                auto blit=[cb blitCommandEncoder];
                [blit fillBuffer:w range:NSMakeRange((m*k-2)*2,4) value:0];
                [blit endEncoding];
            }
            auto enc=[cb computeCommandEncoder];
            [enc setComputePipelineState:p];
            [enc setBytes:&l length:sizeof l atIndex:0];
            [enc setBuffer:w offset:0 atIndex:1];
            [enc setBuffer:x offset:0 atIndex:2];
            [enc setThreadgroupMemoryLength:8192 atIndex:0];
            for (id<MTLBuffer> dest in @[out,second,third]) {
                // A short independent projection stays on the GPU.
                unsigned cols=m;
                if (reuse && dest!=out) {
                    cols=128;
                    Layout small=l;
                    small.columns=cols;
                    small.weightVolume=small.weightPlane=cols*k*2;
                    [enc setBytes:&small length:sizeof small atIndex:0];
                }
                [enc setBuffer:dest offset:0 atIndex:3];
                [enc dispatchThreadgroups:MTLSizeMake((n+31)/32,(cols+63)/64,1) threadsPerThreadgroup:MTLSizeMake(128,1,1)];
            }
            const unsigned count=n*(reuse ? 128 : m);
            [enc setComputePipelineState:consume];
            [enc setBuffer:out offset:0 atIndex:0];
            [enc setBuffer:second offset:0 atIndex:1];
            [enc setBuffer:third offset:0 atIndex:2];
            [enc setBuffer:sum offset:0 atIndex:3];
            [enc setBytes:&count length:sizeof count atIndex:4];
            [enc dispatchThreadgroups:MTLSizeMake((count+127)/128,1,1) threadsPerThreadgroup:MTLSizeMake(128,1,1)];
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            auto elapsed=std::chrono::duration<double,std::milli>(Clock::now()-start).count();
            if (cb.status!=MTLCommandBufferStatusCompleted) return 4;
            for (unsigned i=0;i<n*m;i++) {
                float expected=(sign*int(k)/4)*(int((i/m+parity)%2)+1)*(int(i%m%5)-2)+(sign<0?3:0);
                if (reuse) {
                    if (round>=4 && i%m==m-1) {
                        float change=round>=7 ? -2.f*(int((m-1)%5)-2) : 4.f;
                        expected+=change*(int((i/m+parity)%2)+1)/4.f;
                    }
                    if (outData[i]!=expected) return 6;
                    if (i<count) {
                        float small=(int(k)/4)*(int((i/128+parity)%2)+1)*(int(i%128%5)-2);
                        if (secondData[i]!=small || thirdData[i]!=small ||
                            sumData[i]!=expected+2*small) return 7;
                    }
                    continue;
                }
                if (outData[i]!=expected ||
                    secondData[i]!=expected ||
                    thirdData[i]!=expected ||
                    sumData[i]!=3*expected) return 5;
            }
            printf("PASS grid round=%d elements=%u tensors=3 sum=ok\n",round,n*m);
            if (reuse) printf("REUSE round=%d ms=%.5f\n",round,elapsed);
            if (step) fflush(stdout);
            if (bench && round>=2) printf("GRID round=%d ms=%.5f\n",round,elapsed);
        }
    }
}
