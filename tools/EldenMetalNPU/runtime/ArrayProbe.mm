// SPDX-License-Identifier: BSD-2-Clause-Patent
// Public MPSGraph API, with a changing feed and a transposed RHS.
#import <MetalPerformanceShadersGraph/MetalPerformanceShadersGraph.h>
#include <cstdio>
#include <vector>
static int run(unsigned m,unsigned n,unsigned k) {
    @autoreleasepool {
        auto device=MTLCreateSystemDefaultDevice();
        auto queue=[device newCommandQueue];
        MPSGraph *graph=[MPSGraph new];
        auto a=[graph placeholderWithShape:@[@(m),@(k)] dataType:MPSDataTypeFloat16 name:nil];
        auto b=[graph placeholderWithShape:@[@(n),@(k)] dataType:MPSDataTypeFloat16 name:nil];
        auto rhs=[graph transposeTensor:b dimension:-1 withDimension:-2 name:nil];
        auto product=[graph matrixMultiplicationWithPrimaryTensor:a secondaryTensor:rhs name:nil];
        auto input=[&](MPSGraphTensor *tensor,unsigned rows,unsigned shift) {
            id<MTLBuffer> buffer=[device newBufferWithLength:2*rows*k options:MTLResourceStorageModeShared];
            for (unsigned i=0;i<rows*k;i++)
                static_cast<__fp16 *>(buffer.contents)[i]=(int((i/k+shift)%5)-2)*0.25f;
            return [[MPSGraphTensorData alloc] initWithMTLBuffer:buffer shape:tensor.shape dataType:MPSDataTypeFloat16];
        };
        auto w=input(b,n,0);
        std::vector<__fp16> values(m*n);
        for (int t=0;t<6;t++) {
            @autoreleasepool {
                auto x=input(a,m,t);
                auto results=[graph runWithMTLCommandQueue:queue feeds:@{a:x,b:w} targetTensors:@[product] targetOperations:nil];
                if (!results[product]) return 2;
                [results[product].mpsndarray readBytes:values.data() strideBytes:nullptr];
                for (unsigned i=0;i<m*n;i++) {
                    float expected=int(k/16)*(int((i/n+t)%5)-2)*(int(i%n%5)-2);
                    if (values[i]!=expected) return 3;
                }
            }
        }
        printf("PASS MPSGraph %u x %u x %u, %u values\n",m,n,k,6*m*n);
        return 0;
    }
}
int main() {
    if (int rc=run(192,1024,1024)) return rc;
    // Check an aligned row split and an incomplete group that must
    // retain its original dispatch. Each feed has an exact oracle.
    if (int rc=run(1536,640,640)) return rc;
    // Multiple depth and column tiles with a partial GPU prefix, and a
    // complete four-band run. Every scalar is compared on every feed.
    if (int rc=run(1664,1152,1280)) return rc;
    if (int rc=run(2048,1184,1088)) return rc;
    if (int rc=run(1109,1152,1280)) return rc;
    // Independently exercise row, column and inner-dimension streaming.
    if (int rc=run(2624,672,640)) return rc;
    if (int rc=run(1024,4416,1056)) return rc;
    return run(1024,704,4128);
}
