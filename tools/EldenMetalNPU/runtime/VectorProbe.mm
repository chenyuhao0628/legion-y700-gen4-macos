// SPDX-License-Identifier: BSD-2-Clause-Patent
// Standalone Metal row projections with a compact argument block. Also
// exercise a different operation with the same layout that must be rejected.
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <initializer_list>

static NSString *src=@R"msl(
#include <metal_stdlib>
using namespace metal;
struct Block { half scale; char q[32]; };
kernel void features(constant uint4 &shape [[buffer(0)]],device const uchar *w [[buffer(1)]],
                     device const float *x [[buffer(2)]],device float *out [[buffer(3)]],
                     uint i [[threadgroup_position_in_grid]]) {
    float s=0;
    for (uint j=0;j<shape.x;j++) {
        uint pos=i*shape.x+j;
        if (shape.z==shape.x*2) s+=float(((device const half *)w)[pos])*x[j];
        else if (shape.z==shape.x*4) s+=((device const float *)w)[pos]*x[j];
        else {
            device const Block &b=((device const Block *)w)[pos/32];
            s+=float(b.q[pos%32])*float(b.scale)*x[j];
        }
    }
    out[i]=s;
}
kernel void offset_features(constant uint4 &shape [[buffer(0)]],device const float *w [[buffer(1)]],
                            device const float *x [[buffer(2)]],device float *out [[buffer(3)]],
                            uint i [[threadgroup_position_in_grid]]) {
    float s=3;
    for (uint j=0;j<shape.x;j++) s+=w[i*shape.x+j]*x[j];
    out[i]=s;
}
)msl";

int main(int argc,char **argv) {
    const bool odd=argc==2 && !std::strcmp(argv[1],"--odd");
    if (argc!=1 && !odd) return 64;
    @autoreleasepool {
        auto dev=MTLCreateSystemDefaultDevice();
        auto q=[dev newCommandQueue];
        NSError *error=nil;
        auto lib=[dev newLibraryWithSource:src options:nil error:&error];
        if (!q || !lib) {fprintf(stderr,"%s\n",error.localizedDescription.UTF8String);return 2;}
        for (bool bias:{false,true}) {
            auto f=[lib newFunctionWithName:bias ? @"offset_features" : @"features"];
            auto pipe=[dev newComputePipelineStateWithFunction:f error:&error];
            if (!pipe) return 3;
            for (unsigned format:{0u,1u,2u}) {
                if (bias && format!=2) continue;
                for (unsigned width:{736u,1184u,352u,2080u}) {
                    unsigned k=width+(format && width!=736 ? 5 : 0);
                    // 31 complete stripes plus a prefix exercise the HVX
                    // tail and the final row outside a power-of-two extent.
                    const unsigned n=odd ? 997 : k>2000 ? 417 : 1337+k/4;
                    // Exercise the same pipeline on different layouts and strides.
                    // Include both endpoints of signed int8 and varying block scales.
                    auto weight=[](unsigned i){return int((i*17+i/23+7)%256)-128;};
                    auto scale=[](unsigned b){return (int((b*5+b/17)%7)-3)/64.f;};
                    unsigned stride=format ? k*2*format : k/32*34;
                    unsigned shape[]={k,n,stride,0x31564d45};
                    auto buffer=[&](unsigned bytes){return [dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];};
                    auto w=buffer(n*stride),x=buffer(k*4),y=buffer(n*4);
                    if (!w || !x || !y) return 4;
                    auto bytes=static_cast<int8_t *>(w.contents);
                    for (unsigned i=0;i<n*k;i++) {
                        int v=weight(i);
                        if (!format) {
                            auto off=i/32*34;
                            if (!(i%32)) *reinterpret_cast<_Float16 *>(bytes+off)=scale(i/32);
                            bytes[off+2+i%32]=v;
                        } else if (format==1) reinterpret_cast<_Float16 *>(bytes)[i]=v/8.f;
                        else reinterpret_cast<float *>(bytes)[i]=v/8.f;
                    }
                    for (unsigned j=0;j<k;j++) static_cast<float *>(x.contents)[j]=(int(j%7)-3)/4.f;
                    auto cb=[q commandBuffer];
                    auto e=[cb computeCommandEncoder];
                    [e setComputePipelineState:pipe];
                    [e setBytes:shape length:sizeof shape atIndex:0];
                    [e setBuffer:w offset:0 atIndex:1];
                    [e setBuffer:x offset:0 atIndex:2];
                    [e setBuffer:y offset:0 atIndex:3];
                    [e dispatchThreadgroups:MTLSizeMake(n,1,1) threadsPerThreadgroup:MTLSizeMake(1,1,1)];
                    [e endEncoding];[cb commit];[cb waitUntilCompleted];
                    if (cb.status!=MTLCommandBufferStatusCompleted) return 5;
                    for (unsigned i=0;i<n;i++) {
                        double ref=bias ? 3 : 0;
                        for (unsigned j=0;j<k;j++) ref+=weight(i*k+j)*(int(j%7)-3)*
                            (format ? 0.125 : scale((i*k+j)/32))/4.;
                        if (ref!=static_cast<float *>(y.contents)[i]) return 6;
                    }
                    printf("PASS format=%u bias=%d n=%u depth=%u\n",format,bias,n,k);
                }
            }
        }
    }
}
