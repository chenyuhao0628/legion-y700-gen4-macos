// SPDX-License-Identifier: BSD-2-Clause-Patent
// One HVX lane per row. A 32-value activation block occupies three
// signed byte planes and a scale. Each vrmpy adds four signed products.
// Even -128 * -128 * 32 fits in one signed word. Keep each partial sum
// exact and apply the two scales only once, during Metal writeback.
#include <hexagon_types.h>
#include <hexagon_protos.h>
__attribute__((noinline))
static void vectorLocked(const void *vx,const void *vw,void *vy,unsigned plan) {
    const unsigned blocks=eldenBlocks(plan),groups=eldenGroups(plan);
    // The resident HMX lease may already have VTCM. Never acquire or
    // resize it in the vector hot path. QueueDSP invalidates savedA/B.
    const uint32_t *x=vx;
    if (base && reserved>=128u*blocks) {
        move_blocks(base,vx,128u*blocks);
        has_weights=0;
        x=(const uint32_t *)base;
    }
    const HVX_Vector *weights=vw;
    HVX_Vector *y=vy;
    // Two independent stripes consume the same three splats. Keep the
    // original group-major ABI and handle the odd tail without overread.
    for (unsigned g=0;g<groups;g+=2) {
        const unsigned pair=g+1<groups;
        for (unsigned b=0;b<blocks;b++) {
            const unsigned at=g*blocks+b;
            HVX_Vector lo=Q6_V_vzero(),mid=Q6_V_vzero(),hi=Q6_V_vzero();
            HVX_Vector lo2=lo,mid2=mid,hi2=hi;
            const uint32_t *a=x+b*32;
            for (unsigned j=0;j<8;j++) {
                HVX_Vector u=Q6_V_vsplat_R(a[j]),v=Q6_V_vsplat_R(a[j+8]),z=Q6_V_vsplat_R(a[j+16]);
                HVX_Vector w=weights[9*at+j];
                lo=Q6_Vw_vrmpyacc_VwVbVb(lo,w,u);
                mid=Q6_Vw_vrmpyacc_VwVbVb(mid,w,v);
                hi=Q6_Vw_vrmpyacc_VwVbVb(hi,w,z);
                if (pair) {
                    w=weights[9*(at+blocks)+j];
                    lo2=Q6_Vw_vrmpyacc_VwVbVb(lo2,w,u);
                    mid2=Q6_Vw_vrmpyacc_VwVbVb(mid2,w,v);
                    hi2=Q6_Vw_vrmpyacc_VwVbVb(hi2,w,z);
                }
            }
            y[3*at]=lo; y[3*at+1]=mid; y[3*at+2]=hi;
            if (pair) {
                y[3*(at+blocks)]=lo2;
                y[3*(at+blocks)+1]=mid2;
                y[3*(at+blocks)+2]=hi2;
            }
        }
    }
    __asm__ volatile("barrier" ::: "memory");
}
static int queueVector(const void *vx,const void *vw,void *vy,unsigned plan,uint64_t *work) {
    if (!eldenVectorValid(plan) || qurt_hvx_try_lock(1)) return -15;
    uint64_t start=HAP_perf_get_time_us();
    vectorLocked(vx,vw,vy,plan);
    uint64_t dt=HAP_perf_get_time_us()-start;
    *work=dt ? dt : 1;
    return qurt_hvx_unlock() ? -17 : 0;
}
