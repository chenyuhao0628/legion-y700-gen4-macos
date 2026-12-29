// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
namespace elden::compute {
// Describe a direct grid in logical output coordinates. A prefix ends
// on a complete group along a single axis. Compact descriptors
// are accepted only for unpadded, exactly sized half/float operands.
struct NativeGrid {
    unsigned axis=1, width=group;
    bool compact=false;
    unsigned prefix(unsigned columns) const {return columns/width;}
};
inline bool denseLayout(const uint32_t (&dims)[3],Span w,Span x,Span y,Layout &l) {
    const unsigned m=dims[0],n=dims[1],k=dims[2];
    if (!m || m>height || !n || n>(1u<<20) || !k || k>4096 || k%32 ||
        w.bytes!=2ull*n*k || y.bytes!=4ull*m*n ||
        (x.bytes!=2ull*m*k && x.bytes!=4ull*m*k)) return false;
    auto bytes=x.bytes/(m*k);
    l={int(k),1,2ull*k,w.bytes,w.bytes,1,0,bytes,bytes*k,x.bytes,x.bytes,int(n),int(m),1,1,0};
    return true;
}
inline bool nativeGrid(const Layout &l,unsigned gx,unsigned gy,NativeGrid &g) {
    if (l.rows<=0 || l.columns<=0 || !gx || !gy) return false;
    unsigned m=l.rows,n=l.columns;
    if (gx==(m+31)/32 && gy==(n+group-1)/group) {
        g={1,group,false};
        return true;
    }
    // One group per rectangular output tile, or a thread per element.
    // Exact coverage makes the cut unambiguous even for SIMD microtiles.
    if (m%gy || n%gx || m/gy>64 || n/gx>group || group%(n/gx)) return false;
    g={0,n/gx,true};
    return true;
}
// A GPU-only input is read by the adjacent conversion kernel and never
// dereferenced by the host. Validate its complete device range and both
// disjoint bindings. Owner, storage and ordering are checked by the encoder.
struct PrivateInput {
    uint64_t address=0,bytes=0,other=0,output=0;
    bool surface=false;
    bool valid(uint64_t nx,uint64_t nw,uint64_t ny) const {
        auto separate=[&](uint64_t b,uint64_t n) {
            if (!b || b>UINT64_MAX-n) return false;
            return address<b ? b-address>=bytes : address-b>=n;
        };
        // A linear IOSurface may include an allocator tail. The dense
        // descriptor fixes the readable extent. Never pack that padding.
        return address && !(address&1) && nx<=bytes &&
            (surface ? bytes-nx<=128 && !(bytes&1) : nx==bytes) && address<=UINT64_MAX-bytes &&
            separate(other,nw) && separate(output,ny);
    }
};
// Dense NDArray direct grid. Read only the active Metal bindings
// used by this pipeline variant. The descriptor is untrusted. Unknown
// strides, broadcasting, beta, padding or auxiliary outputs stay on GPU.
inline bool arrayProduct(const uint32_t (&d)[25],Span w,Span x,Span y,
                         unsigned gx,unsigned gy,NativeGrid &grid,Product &p,PrivateInput input={},
                         PrivateInput weight={}) {
    const unsigned m=d[0],n=d[1],k=d[2];
    // Byte strides and descriptor extents are uint32_t. Check them
    // before multiplication, rounding the dispatch, or narrowing.
    if (m<=group || !n || !k || k%32 || uint64_t(m)*n>UINT32_MAX/2 ||
        uint64_t(k)*n>UINT32_MAX/2 || uint64_t(k)*m>UINT32_MAX/2 ||
        uint64_t(n)*m*k<(1ull<<25) ||
        gx!=(m+group-1)/group || (gy!=(n+31)/32 && gy!=(n+63)/64)) return false;
    const StreamPlan stream{1,m,k};
    const bool wide=uint64_t(stream.parts())*stream.panels()>ELDEN_QSLOTS;
    // The service budget bounds the suffix, not the original row count.
    // At least one complete row band must fit for a column/depth stream.
    if (wide && (n<height || !stream.valid())) return false;
    const unsigned bytes=n*m*2;
    const uint32_t expected[]={m,n,k,1,2*k,2*k,2*m,2*m,0,0,bytes,bytes,
        0x3f800000,0,1,0,0,bytes,bytes,1,1,0,0,1,k};
    if (memcmp(d,expected,sizeof d) || y.bytes!=bytes || !y.covers(y.bytes) ||
        uintptr_t(y.base)%4) return false;
    const uint64_t nw=2ull*m*k,nx=2ull*n*k;
    auto readable=[&](Span s,uint64_t size,PrivateInput gpu,uint64_t other) {
        if (!s.base) return !s.bytes && gpu.valid(size,other,y.bytes);
        return s.bytes==size && s.covers(size) && !(uintptr_t(s.base)%2) &&
               apart(s.base,size,y.base,y.bytes);
    };
    if (input.surface || (weight.surface && w.base)) return false;
    if (!readable(w,nw,weight,nx) || !readable(x,nx,input,nw)) return false;
    if (w.base && x.base && !apart(w.base,nw,x.base,nx)) return false;
    if (!w.base && !x.base && (weight.address!=input.other || input.address!=weight.other ||
                              input.output!=weight.output)) return false;
    // Split long matrices along rows without materializing graph-level
    // splits, duplicate weights or concatenations. The first 64 rows
    // of the tail are an independent witness produced by both devices.
    const unsigned stride=gy==(n+31)/32 ? 32 : 64;
    // Some edge kernels remap partial groups. Shrinking their grid
    // changes which rows they write. Preserve the complete GPU dispatch.
    if (n>height && n%stride) return false;
    const unsigned base=n>height ? n-height : 0;
    if (base && (base+group>=n || uint64_t(n-base-group)*m*k<(1ull<<25))) return false;
    grid=(base || wide) ? NativeGrid{1,stride,true} : NativeGrid{0,group,true};
    p={n-base,m,k,0,group,Format::Half,2,2*k,static_cast<uint8_t *>(w.base),
        x.base ? static_cast<uint8_t *>(x.base)+2ull*base*k : nullptr,
        static_cast<uint8_t *>(y.base)+2ull*base*m,nullptr,true,base};
    return true;
}
} // namespace elden::compute
