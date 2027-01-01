// SPDX-License-Identifier: BSD-2-Clause-Patent

// Build separately against each pin. Only compile this synthetic library.
// The matching AIR plug-in runs in-process and no system files are changed.
#ifdef NDEBUG
#error "This probe requires all result and ABI checks"
#endif
#import <Metal/Metal.h>
#include "shader_abi.h"
#include <dlfcn.h>
#include <IOKit/IOKitLib.h>
#include <cassert>
#include <cstdio>
#include <cstring>

@interface NSObject (EldenComputeTest)
- (dispatch_data_t)bitcodeData;
- (instancetype)initWithCompilerOutput:(dispatch_data_t)output;
- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLComputePipelineDescriptor *)descriptor
                        kernel:(id)kernel error:(NSString **)error;
@end

extern "C" {
void *MTLCompilerCreate(const void *,size_t);
void MTLCompilerDelete(void *);
void MTLCompilerReleaseReply(void *);
int MTLCompilerBuildRequestWithSerializedBitcode(void *,const void *,size_t,uint32_t,const void *,size_t,
    const void **,size_t *,const void **,size_t *,const void **,size_t *,const char **);
}

static id<MTLComputePipelineState> testPipeline(id<MTLDevice> device,id<MTLLibrary> library,bool system) {
    NSString *prefix=system ? @"" : @"Experiment";
    auto variant=NSClassFromString([prefix stringByAppendingString:@"AdrenoFunctionVariant"]);
    auto pipeline=NSClassFromString([prefix stringByAppendingString:@"AdrenoComputePipeline"]);
    assert(variant && pipeline);
    assert(library.functionNames.count==1);
    auto desc=[MTLComputePipelineDescriptor new];
    desc.computeFunction=[library newFunctionWithName:library.functionNames.firstObject];
    assert(desc.computeFunction && !desc.supportIndirectCommandBuffers && desc.maxCallStackDepth<=1);
    NSData *data=(NSData *)[(id)library bitcodeData];
    auto bytes=static_cast<const uint8_t *>(data.bytes);
    auto word=[&](size_t i){uint32_t v;memcpy(&v,bytes+i,4);return v;};
    shader::CompileKey key{};
    key.stage=shader::Stage::Compute;
    dispatch_data_t output=nil;
    for (size_t i=0;i+20<=data.length;i++) {
        if (word(i)!=0x0b17c0de) continue;
        size_t offset=word(i+8),length=word(i+12);
        assert(!output && offset>=20 && offset<=data.length-i && length && length<=data.length-i-offset);
        auto plugin=MTLCompilerCreate(&shader::chipID,sizeof shader::chipID);
        assert(plugin);
        const void *binary,*stats,*time;
        size_t n,s,t;
        const char *error=nullptr;
        if (MTLCompilerBuildRequestWithSerializedBitcode(plugin,&key,sizeof key,0,bytes+i+offset,length,
                           &binary,&n,&stats,&s,&time,&t,&error)) {
            fprintf(stderr,"compute compile failed: %s\n",error);
            abort();
        }
        shader::CompiledStage stage;
        assert(n>=sizeof stage);
        memcpy(&stage,binary,sizeof stage);
        size_t end=sizeof stage;
        for (auto size:stage.codeBytes) end+=size;
        assert(n>=end && end>sizeof stage);
        output=dispatch_data_create(binary,n,nil,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        MTLCompilerReleaseReply(plugin);
        MTLCompilerDelete(plugin);
        i+=offset+length-1;
    }
    assert(output);
    id compiled=[[variant alloc] initWithCompilerOutput:output];
    NSString *problem=nil;
    id result=[[pipeline alloc] initWithDevice:device descriptor:desc kernel:compiled error:&problem];
    if (!result) fprintf(stderr,"compute pipeline failed: %s\n",problem.UTF8String);
    return result;
}

@interface NSObject (TestDevice)
- (id)initWithAcceleratorPort:(io_service_t)port;
@end
static id<MTLDevice> selectDevice(bool system) {
    if(system) return MTLCreateSystemDefaultDevice();
    NSString *driver=[NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent
                      stringByAppendingPathComponent:@"trialdriver"];
    if(!driver || !dlopen(driver.fileSystemRepresentation,RTLD_NOW|RTLD_LOCAL)) {
        fprintf(stderr,"trialdriver: %s\n",dlerror() ?: "missing path");
        abort();
    }
    auto port=IOServiceGetMatchingService(kIOMainPortDefault,IOServiceMatching("AGXAccelerator"));
    assert(port);
    id device=[[NSClassFromString(@"ExperimentTurnipMetalDevice") alloc] initWithAcceleratorPort:port];
    IOObjectRelease(port);
    return device;
}
#include <vector>
#include <algorithm>
static NSString *source=@R"msl(
#include <metal_stdlib>
using namespace metal;
struct Shape { uint m,n,k; };
kernel void probe(device const half *x [[buffer(0)]], device const half *w [[buffer(1)]],
                  device float *y [[buffer(2)]], constant Shape &s [[buffer(3)]],
                  uint2 g [[threadgroup_position_in_grid]], uint lane [[thread_index_in_simdgroup]]) {
    auto acc=make_filled_simdgroup_matrix<float,8,8>(0);
#if !PACKED
    uint pitch=(s.n+7)&~7u;
#endif
    for (uint t=0;t<TAPS;++t)
        for (uint k=0;k<s.k;k+=8) {
            simdgroup_half8x8 a,b;
#if PACKED
            for (uint i=0;i<2;++i) {
                a.thread_elements()[i]=x[(g.y*s.k+k)*8+lane*2+i];
                b.thread_elements()[i]=w[(g.x*s.k+k)*8+lane*2+i];
            }
#else
            simdgroup_load(a,x+(g.y*8+t)*s.k+k,s.k);
            simdgroup_load(b,w+(t*s.k+k)*pitch+g.x*8,pitch);
#endif
            simdgroup_multiply_accumulate(acc,a,b,acc);
        }
#if PACKED
    for (uint i=0;i<2;++i)
        y[(g.y*((s.n+7)/8)+g.x)*64+lane*2+i]=acc.thread_elements()[i];
#else
    threadgroup float tile[64];
    simdgroup_store(acc,tile,8);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint i=lane;i<64;i+=32) {
        uint r=g.y*8+i/8,c=g.x*8+i%8;
        if (r<s.m && c<s.n) y[r*s.n+c]=tile[i];
    }
#endif
}
)msl";

struct Shape { unsigned m,n,k; };

static void resources(id<MTLDevice> device, id<MTLCommandQueue> queue) {
    // Time the whole lifetime, including the completion fence. Check two warm-up frames outside timing.
    auto texture=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                  width:2048 height:2048 mipmapped:NO];
    texture.usage=MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    texture.storageMode=MTLStorageModeShared;
    auto now=[] {return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);};
    std::vector<double> samples;
    for (int i=0;i<110;++i) {
        const auto start=now();
        @autoreleasepool {
            auto image=[device newTextureWithDescriptor:texture];
            assert(image);
            auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
            auto color=pass.colorAttachments[0];
            color.texture=image;
            color.loadAction=MTLLoadActionClear;
            color.storeAction=MTLStoreActionStore;
            color.clearColor=MTLClearColorMake(i%2,0,1,1);
            auto cmd=[queue commandBuffer];
            [[cmd renderCommandEncoderWithDescriptor:pass] endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            assert(cmd.status==MTLCommandBufferStatusCompleted);
            if(i<2) {
                unsigned char pixel[4]={};
                [image getBytes:pixel bytesPerRow:4 fromRegion:MTLRegionMake2D(1024,1024,1,1) mipmapLevel:0];
                assert(pixel[0]==i*255 && !pixel[1] && pixel[2]==255 && pixel[3]==255);
            }
        }
        if(i>=10) samples.push_back((now()-start)/1e3);
    }
    std::sort(samples.begin(),samples.end());
    fprintf(stderr,"TEXTURE us=%.3f p95=%.3f\n",samples[49],samples[94]);
    NSError *error=nil;
    auto set=[device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
    assert(set);
    auto make=[&]() {
        auto buffer=[device newBufferWithLength:256 options:MTLResourceStorageModeShared];
        assert(buffer);
        return buffer;
    };
    for(int i=0;i<6106;++i) [set addAllocation:make()];
    [set commit];
    auto one=make();
    samples.clear();
    for(int i=0;i<1000;++i) {
        if(i%2) [set removeAllocation:one];
        else [set addAllocation:one];
        const auto start=now();
        [set commit];
        samples.push_back((now()-start)/1e3);
        assert([set containsAllocation:one]==!(i%2));
    }
    std::sort(samples.begin(),samples.end());
    fprintf(stderr,"RESIDENT us=%.3f p95=%.3f\n",samples[499],samples[949]);
}

int main(int argc,char **argv) {
    bool system=false, matrixOnly=false;
    for (int i=1;i<argc;++i) {
        if (!strcmp(argv[i],"--system")) system=true;
        else if (!strcmp(argv[i],"--matrix-only")) matrixOnly=true;
        else return 64;
    }
    @autoreleasepool {
        auto device=selectDevice(system);
        auto queue=[device newCommandQueue];
        assert(queue);
        fprintf(stderr,"apple7=%d\n",[device supportsFamily:MTLGPUFamilyApple7]);
        fprintf(stderr,"GPU %s %s\n",device.name.UTF8String,NSStringFromClass([device class]).UTF8String);
        if (!matrixOnly) resources(device,queue);
        unsigned submitted=0;
        for (unsigned layout=0;layout<3;layout++) @autoreleasepool {
            unsigned taps=layout==1 ? 3 : 1;
            bool packed=layout==2;
            auto options=[MTLCompileOptions new];
            options.mathMode=MTLMathModeSafe;
            NSError *error=nil;
            auto text=[NSString stringWithFormat:@"#define TAPS %u\n#define PACKED %u\n%@",taps,unsigned(packed),source];
            auto lib=[device newLibraryWithSource:text options:options error:&error];
            if (!lib) fprintf(stderr,"%s\n",error.localizedDescription.UTF8String);
            assert(lib);
            auto a=testPipeline(device,lib,system);
            assert(a && a.threadExecutionWidth==32);
            for (Shape s:{Shape{384,256,128},Shape{257,191,93},Shape{9,7,13}}) @autoreleasepool {
                auto pad=[](unsigned v){return (v+7)&~7u;};
                unsigned m=pad(s.m),n=pad(s.n),k=pad(s.k);
                auto make=[&](unsigned bytes) {
                    auto buffer=[device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
                    assert(buffer);
                    memset(buffer.contents,0,bytes);
                    return buffer;
                };
                auto x=make(2*(m+taps-1)*k),w=make(2*taps*k*n),y=make(4*(m*n+64));
                auto xp=static_cast<_Float16 *>(x.contents),wp=static_cast<_Float16 *>(w.contents);
                auto yp=static_cast<float *>(y.contents);
                // A one-tap matrix product or a valid three-tap 1D convolution.
                // The padded reduction is zero. All partial sums are exact.
                uint32_t state=70017;
                auto value=[&]{state=1664525*state+1013904223;return (int(state>>28)-8)*0.125f;};
                for (unsigned i=0;i<s.m+taps-1;i++)
                    for (unsigned j=0;j<s.k;j++) xp[i*k+j]=value();
                for (unsigned t=0;t<taps;t++)
                    for (unsigned j=0;j<s.k;j++)
                        for (unsigned i=0;i<s.n;i++) wp[(t*k+j)*n+i]=value();
                std::vector<float> reference(m*n+64,99999.f);
                for (unsigned i=0;i<s.m;i++)
                    for (unsigned j=0;j<s.n;j++) {
                        float sum=0;
                        for (unsigned t=0;t<taps;t++)
                            for (unsigned l=0;l<s.k;l++) sum+=float(xp[(i+t)*k+l])*float(wp[(t*k+l)*n+j]);
                        reference[i*s.n+j]=sum;
                    }
                if (packed) {
                    // Consecutive blocks of 32 lane pairs. Pack each K strip
                    // independently and check all padded output cells as well.
                    auto pack=[](auto *data,unsigned rows,unsigned cols,bool transpose) {
                        using T=std::remove_reference_t<decltype(*data)>;
                        std::vector<T> cells(rows*cols);
                        for (unsigned r=0;r<rows;r++)
                            for (unsigned c=0;c<cols;c++) {
                                auto lane=((r&4)<<2)|((c&4)<<1)|((r&3)<<1)|((c&2)>>1);
                                auto tile=transpose ? c/8*(rows/8)+r/8 : r/8*(cols/8)+c/8;
                                cells[64*tile+2*lane+(c&1)]=data[r*cols+c];
                            }
                        std::copy(cells.begin(),cells.end(),data);
                    };
                    pack(xp,m,k,false);
                    pack(wp,k,n,true);
                    std::vector<float> padded(m*n);
                    for (unsigned r=0;r<s.m;r++)
                        std::copy_n(reference.data()+r*s.n,s.n,padded.data()+r*n);
                    pack(padded.data(),m,n,false);
                    std::copy(padded.begin(),padded.end(),reference.begin());
                }
                Shape params{s.m,s.n,k};
                for (unsigned i=0;i<32;i++) @autoreleasepool {
                    std::fill_n(yp,reference.size(),99999.f);
                    auto cmd=[queue commandBuffer];
                    auto e=[cmd computeCommandEncoder];
                    [e setComputePipelineState:a];
                    [e setBuffer:x offset:0 atIndex:0];
                    [e setBuffer:w offset:0 atIndex:1];
                    [e setBuffer:y offset:0 atIndex:2];
                    [e setBytes:&params length:sizeof params atIndex:3];
                    [e dispatchThreadgroups:MTLSizeMake(n/8,m/8,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
                    [e endEncoding];
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    assert(cmd.status==MTLCommandBufferStatusCompleted);
                    assert(cmd.GPUEndTime>cmd.GPUStartTime);
                    assert(std::equal(reference.begin(),reference.end(),yp));
                    fprintf(stderr,"CHECK %u taps=%u packed=%u shape=%ux%ux%u sample=%u us=%.3f\n",
                            ++submitted,taps,unsigned(packed),s.m,s.n,s.k,i,(cmd.GPUEndTime-cmd.GPUStartTime)*1e6);
                }
            }
        }
        fprintf(stderr,"PASS submitted=%u\n",submitted);
    }
}
