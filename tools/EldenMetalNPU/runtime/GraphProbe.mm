// SPDX-License-Identifier: BSD-2-Clause-Patent
// A direct Metal graph. Score projection -> attention is a true dependency.
// The following image and row operations and their two-stage residual
// chain can cross that dependency. The final merge needs both sides.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <algorithm>
#include <cmath>
#include <cstdio>

static NSString *source=@R"metal(
#include <metal_stdlib>
using namespace metal;
struct Shape { uint rows,cols,depth; };
kernel void scores(constant Shape &a [[buffer(0)]],device const half *w [[buffer(1)]],
                   device const half *x [[buffer(2)]],device float *y [[buffer(3)]],
                   uint2 t [[thread_position_in_grid]]) {
    float sum=0;
    for (uint i=0;i<a.depth;i++) sum+=float(x[t.y*a.depth+i])*float(w[t.x*a.depth+i]);
    y[t.y*a.cols+t.x]=sum;
}
kernel void attention(constant Shape &a [[buffer(0)]],device const float *score [[buffer(1)]],
                      device const float *value [[buffer(2)]],device float *out [[buffer(3)]],
                      uint r [[thread_position_in_grid]]) {
    float mx=-INFINITY;
    score+=r*a.cols;
    for (uint j=0;j<a.cols;j++) mx=max(mx,score[j]);
    float mass=0,numerator=0;
    for (uint j=0;j<a.cols;j++) {
        float e=exp((score[j]-mx)*rsqrt(float(a.depth)));
        mass+=e;
        numerator+=value[j]*e;
    }
    out[r]=numerator/mass;
}
kernel void branches(constant uint &op [[buffer(0)]],device const float *x [[buffer(1)]],
                     device float *out [[buffer(2)]],uint i [[thread_position_in_grid]]) {
    uint start=i&~31u;
    float sum=0,squares=0,mx=-INFINITY;
    for (uint j=0;j<32;j++) {
        float v=x[start+j];
        sum+=v;
        squares+=v*v;
        mx=max(mx,v);
    }
    float mean=sum/32;
    float y=0;
    switch (op) {
        case 0: y=x[i]*rsqrt(squares/32+1e-5f); break;
        case 1: y=(x[i]-mean)*rsqrt(squares/32-mean*mean+1e-5f); break;
        case 2:
            for (uint j=0;j<32;j++) y+=exp(x[start+j]-mx);
            y=exp(x[i]-mx)/y; break;
        case 3: y=sum; break;
        case 4: // Depthwise 1D convolution, four channels.
            y=(x[(i+1020)%1024]+2*x[i]+x[(i+4)%1024])*float(i%4+1); break;
        case 5: // Box filter, periodic padding in both dimensions.
            for (uint a=31;a<=33;a++) for (uint b=31;b<=33;b++)
                y+=x[((i/32+a)%32)*32+(i+b)%32]/9;
            break;
        case 6: for (uint j=0;j<32;j++) y+=x[start+j]*x[j]; break;
        case 7: // Dense two-channel convolution.
            for (uint j=0;j<6;j++) y+=x[(i/2*2+j+1022)%1024]*float(j+1+i%2);
            break;
    }
    out[i]=y;
}
kernel void residual(device const float *x [[buffer(0)]],device const float *skip [[buffer(1)]],
                     device float *y [[buffer(2)]],uint i [[thread_position_in_grid]]) {
    y[i]=x[i]+0.5f*skip[i];
}
)metal";

static double reference(unsigned op,unsigned i,const float *x) {
    auto row=x+i/32*32;
    double sum=0,sq=0,mass=0,dot=0;
    for (unsigned j=0;j<32;j++) {
        sum+=row[j];
        sq+=row[j]*row[j];
        dot+=row[j]*x[j];
        mass+=std::exp(double(row[j]));
    }
    double mean=sum/32,v=0;
    switch (op) {
        case 0: return x[i]/std::sqrt(sq/32+1e-5);
        case 1: return (x[i]-mean)/std::sqrt(sq/32-mean*mean+1e-5);
        case 2: return std::exp(double(x[i]))/mass;
        case 3: return sum;
        case 4: return (x[(i+1020)%1024]+2*x[i]+x[(i+4)%1024])*(i%4+1);
        case 5:
            for (int dy=-1;dy<=1;dy++) for (int dx=-1;dx<=1;dx++)
                v+=x[((int(i/32)+dy+32)%32)*32+(int(i)+dx+32)%32];
            return v/9;
        case 6: return dot;
        default:
            for (int j=-2;j<4;j++) v+=x[(int(i/2)*2+j+1024)%1024]*(j+3+int(i%2));
            return v;
    }
}

int main() {
    @autoreleasepool {
        auto gpu=MTLCreateSystemDefaultDevice();
        NSError *error=nil;
        auto lib=[gpu newLibraryWithSource:source options:nil error:&error];
        if (!lib) {fprintf(stderr,"%s\n",error.localizedDescription.UTF8String);return 2;}
        auto pipeline=[&](NSString *name) {
            return [gpu newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:nil];
        };
        auto q=[gpu newCommandQueue];
        auto project=pipeline(@"scores"),consume=pipeline(@"attention"),branch=pipeline(@"branches");
        auto add=pipeline(@"residual");
        auto buffer=[&](unsigned bytes){return [gpu newBufferWithLength:bytes options:MTLResourceStorageModeShared];};
        constexpr unsigned rows=256,cols=1024,k=768;
        const unsigned dims[]={rows,cols,k};
        auto query=buffer(rows*k*2),output=buffer(rows*cols*4),value=buffer(cols*4),result=buffer(rows*4);
        if (!q || !project || !consume || !branch || !add || !query || !output || !value || !result) return 3;
        id<MTLBuffer> weights[3],branches[8];
        for (unsigned l=0;l<3;l++) {
            weights[l]=buffer(cols*k*2);
            if (!weights[l]) return 3;
            auto w=static_cast<__fp16 *>(weights[l].contents);
            for (unsigned i=0;i<cols*k;i++) w[i]=(int(i/k%5)-2+int(l))*0.25f;
        }
        for (auto &y:branches) {y=buffer(cols*4);if (!y) return 3;}
        auto first=buffer(cols*4),second=buffer(cols*4),merged=buffer(rows*4);
        if (!first || !second || !merged) return 3;
        auto x=static_cast<__fp16 *>(query.contents);
        auto v=static_cast<float *>(value.contents);
        for (unsigned i=0;i<rows*k;i++) x[i]=(i/k%4+1)/16.f;
        for (unsigned i=0;i<cols;i++) v[i]=(int(i%13)-6)*0.125f;
        double peak=0;
        for (unsigned t=0;t<15;t++) {
            auto w=weights[t%3];
            auto cb=[q commandBuffer];
            if (t==9) static_cast<__fp16 *>(w.contents)[cols*k-1]+=2;
            if (t==10) {
                auto blit=[cb blitCommandEncoder];
                [blit fillBuffer:w range:NSMakeRange(cols*k*2-4,4) value:0];
                [blit endEncoding];
            }
            memset(output.contents,0xff,output.length);
            memset(result.contents,0xff,result.length);
            for (auto &y:branches) memset(y.contents,0xff,y.length);
            memset(first.contents,0xff,first.length);
            memset(second.contents,0xff,second.length);
            memset(merged.contents,0xff,merged.length);
            auto enc=[cb computeCommandEncoder];
            [enc setComputePipelineState:project];
            [enc setBytes:dims length:sizeof dims atIndex:0];
            [enc setBuffer:w offset:0 atIndex:1];
            [enc setBuffer:query offset:0 atIndex:2];
            [enc setBuffer:output offset:0 atIndex:3];
            [enc dispatchThreadgroups:MTLSizeMake(cols/16,rows/8,1) threadsPerThreadgroup:MTLSizeMake(16,8,1)];
            [enc setComputePipelineState:consume];
            [enc setBuffer:output offset:0 atIndex:1];
            [enc setBuffer:value offset:0 atIndex:2];
            [enc setBuffer:result offset:0 atIndex:3];
            [enc dispatchThreadgroups:MTLSizeMake(rows/32,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
            [enc setComputePipelineState:branch];
            [enc setBuffer:value offset:0 atIndex:1];
            for (unsigned i=0;i<8;i++) {
                [enc setBytes:&i length:sizeof i atIndex:0];
                [enc setBuffer:branches[i] offset:0 atIndex:2];
                [enc dispatchThreadgroups:MTLSizeMake(cols/32,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
            }
            // Alternate between a schedulable chain and an explicit cut.
            if (t%2) [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];
            [enc setComputePipelineState:add];
            auto residual=[&](id<MTLBuffer> a,id<MTLBuffer> b,id<MTLBuffer> y,unsigned count) {
                [enc setBuffer:a offset:0 atIndex:0];
                [enc setBuffer:b offset:0 atIndex:1];
                [enc setBuffer:y offset:0 atIndex:2];
                [enc dispatchThreadgroups:MTLSizeMake(count/32,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
            };
            residual(branches[0],branches[2],first,cols);
            residual(first,branches[5],second,cols);
            residual(second,result,merged,rows);
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            if (cb.status!=MTLCommandBufferStatusCompleted) return 4;
            auto scores=static_cast<float *>(output.contents);
            auto context=static_cast<float *>(result.contents);
            auto key=static_cast<__fp16 *>(w.contents);
            for (unsigned r=0;r<rows;r++) {
                double mass=0,numerator=0;
                for (unsigned j=0;j<cols;j++) {
                    double dot=x[r*k]*((k-2)*key[j*k]+key[j*k+k-2]+key[j*k+k-1]);
                    if (scores[r*cols+j]!=dot) {
                        fprintf(stderr,"score mismatch t=%u r=%u col=%u got=%g expected=%g\n",t,r,j,scores[r*cols+j],dot);
                        return 5;
                    }
                    double e=std::exp(dot/std::sqrt(double(k)));
                    mass+=e;
                    numerator+=e*v[j];
                }
                double err=std::abs(context[r]-numerator/mass);
                if (!(err<1e-4)) return 6;
                peak=std::max(peak,err);
            }
            for (unsigned i=0;i<cols;i++) {
                const double a=reference(0,i,v)+0.5*reference(2,i,v);
                const double b=a+0.5*reference(5,i,v);
                auto check=[&](id<MTLBuffer> y,double expected) {
                    double err=std::abs(static_cast<float *>(y.contents)[i]-expected);
                    peak=std::max(peak,err);
                    return err<1e-4;
                };
                if (!check(first,a) || !check(second,b) ||
                    (i<rows && !check(merged,b+0.5*context[i]))) return 8;
            }
            for (unsigned op=0;op<8;op++) {
                auto actual=static_cast<float *>(branches[op].contents);
                for (unsigned i=0;i<cols;i++) {
                    double err=std::abs(actual[i]-reference(op,i,v));
                    if (!(err<1e-4)) return 7;
                    peak=std::max(peak,err);
                }
            }
        }
        printf("PASS graph layers=3 rounds=15 branches=8 peak=%.9g chain=2\n",peak);
    }
}
