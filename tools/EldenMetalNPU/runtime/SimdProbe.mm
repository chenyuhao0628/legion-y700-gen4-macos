// SPDX-License-Identifier: BSD-2-Clause-Patent
// Stock Metal API only. Two logical groups must not exchange reductions.
// The matrices are row major. Each output group covers one 8 x 8 tile.
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include <cstdio>
#include <cmath>
#include <cstring>
#include <cstdint>
static NSString *source=@R"msl(
#include <metal_stdlib>
using namespace metal;
struct Extent { uint m,n,k; };
kernel void aggregate(device const float *src [[buffer(0)]], device float4 *dst [[buffer(1)]],
                      uint i [[thread_position_in_grid]], uint lane [[thread_index_in_simdgroup]],
                      uint width [[threads_per_simdgroup]]) {
    float v=src[i];
    float4 r=float4(simd_sum(v),simd_min(v),simd_max(v),width);
    if (!lane) dst[i/32]=r;
}
kernel void tile(constant Extent &s [[buffer(0)]],device const half *w [[buffer(1)]],
                 device const half *x [[buffer(2)]],device float *y [[buffer(3)]],
                 uint2 g [[threadgroup_position_in_grid]]) {
    simdgroup_float8x8 acc=make_filled_simdgroup_matrix<float,8,8>(0);
    for (uint k=0;k<s.k;k+=8) {
        simdgroup_half8x8 a,b;
        simdgroup_load(a,x+g.y*8*s.k+k,s.k);
        simdgroup_load(b,w+g.x*8*s.k+k,s.k,ulong2(0),true);
        simdgroup_multiply_accumulate(acc,a,b,acc);
    }
    simdgroup_store(acc,y+g.y*8*s.n+g.x*8,s.n);
}
kernel void scalar(constant Extent &s [[buffer(0)]],device const half *w [[buffer(1)]],
                   device const half *x [[buffer(2)]],device float *y [[buffer(3)]],
                   uint2 g [[thread_position_in_grid]]) {
    float v=0;
    for (uint k=0;k<s.k;++k) v+=float(w[g.x*s.k+k])*float(x[g.y*s.k+k]);
    y[g.y*s.n+g.x]=v;
}
)msl";

static int run(bool dense) {
    auto d=MTLCreateSystemDefaultDevice();
    auto q=[d newCommandQueue];
    NSError *error=nil;
    auto lib=[d newLibraryWithSource:source options:nil error:&error];
    if (!lib) {fprintf(stderr,"%s\n",error.description.UTF8String);return 1;}
    auto reduce=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"aggregate"] error:&error];
    auto mul=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:dense ? @"scalar" : @"tile"] error:&error];
    if (!mul || !reduce || reduce.threadExecutionWidth!=32 || (!dense && mul.threadExecutionWidth!=32)) {
        fprintf(stderr,"pipeline error %s\n",error.description.UTF8String?:"width");return 2;
    }
    constexpr unsigned m=384,n=1200,k=512;
    auto buffer=[&](unsigned bytes){return [d newBufferWithLength:bytes options:MTLResourceStorageModeShared];};
    auto x=buffer(2*m*k),w=buffer(2*n*k),y=buffer(4*m*n),z=buffer(m*n/2);
    if (!q || !x || !w || !y || !z) return 3;
    const uint32_t shape[3]={m,n,k};
    for (unsigned pass=0;pass<=4;pass++) {
        auto *xp=static_cast<_Float16 *>(x.contents),*wp=static_cast<_Float16 *>(w.contents);
        // Each RHS row selects a distinct element of every 8-wide
        // fragment. A swapped pair changes the result even if all
        // products remain finite. Use exact binary fractions throughout.
        const bool basis=pass==4;
        if (basis) {
            for(unsigned i=0;i<m*k;i++) xp[i]=(int((i+3*(i/k))%8)-4)*0.125f;
            for(unsigned i=0;i<n*k;i++) wp[i]=i%8==(i/k)%8 ? 1.f : 0.f;
        } else {
            for(unsigned i=0;i<m*k;i++) xp[i]=_Float16(int((i/k+pass)%5)-2)*0.25f;
            for(unsigned i=0;i<n*k;i++) wp[i]=_Float16(int((i/k+pass)%9)-4)*0.125f;
            // Distinguish every depth coordinate from its neighbour.
            for(unsigned i=0;i<m;i++) xp[i*k+(i+pass)%k]+=0.5f;
            for(unsigned j=0;j<n;j++) wp[j*k+(j+pass)%k]-=0.25f;
        }
        memset(y.contents,0xff,y.length);memset(z.contents,0xff,z.length);
        auto cb=[q commandBuffer];
        auto e=[cb computeCommandEncoderWithDispatchType:MTLDispatchTypeConcurrent];
        [e setComputePipelineState:mul];
        [e setBytes:shape length:sizeof shape atIndex:0];
        [e setBuffer:w offset:0 atIndex:1];[e setBuffer:x offset:0 atIndex:2];[e setBuffer:y offset:0 atIndex:3];
        if (dense) [e dispatchThreads:MTLSizeMake(n,m,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
        else [e dispatchThreadgroups:MTLSizeMake(n/8,m/8,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
        [e endEncoding];
        e=[cb computeCommandEncoder];
        [e setComputePipelineState:reduce];[e setBuffer:y offset:0 atIndex:0];[e setBuffer:z offset:0 atIndex:1];
        [e dispatchThreadgroups:MTLSizeMake(m*n/128,1,1) threadsPerThreadgroup:MTLSizeMake(128,1,1)];
        [e endEncoding];[cb commit];[cb waitUntilCompleted];
        if (cb.status!=MTLCommandBufferStatusCompleted) return 4;
        auto *yp=static_cast<float *>(y.contents),*zp=static_cast<float *>(z.contents);
        for(unsigned i=0;i<m*n;i+=32) {
            float sum=0,low=INFINITY,high=-INFINITY;
            for(unsigned j=i;j<i+32;j++) {
                unsigned r=j/n,c=j%n;
                float a=(int((r+pass)%5)-2)*0.25f,b=(int((c+pass)%9)-4)*0.125f;
                float v=basis ? float(k/8)*(int((c+3*r)%8)-4)*0.125f
                              : k*a*b+0.5f*b-0.25f*a-(r%k==c%k?0.125f:0.f);
                if (yp[j]!=v) {fprintf(stderr,"index %u want %g got %g\n",j,v,yp[j]);return 5;}
                sum+=v;low=fminf(low,v);high=fmaxf(high,v);
            }
            float *r=zp+(i/32)*4;
            if (r[0]!=sum || r[1]!=low || r[2]!=high || r[3]!=32) return 6;
        }
        printf("PASS %s round=%u products=%u reductions=%u\n",dense?"scalar":"simd",pass,m*n,m*n/32);
    }
    return 0;
}
int main(int argc,char **argv) {
    @autoreleasepool {return run(argc==2 && !strcmp(argv[1],"--scalar"));}
}
