// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <algorithm>
#include <cstdint>
#include "../native/ProbeABI.h"

namespace elden::compute {
struct StreamGPU;
constexpr unsigned tile=1024, height=tile/2, group=64;
constexpr unsigned ceilDiv(unsigned x,unsigned n) {return x/n+unsigned(x%n!=0);}

// Each descriptor is relative to the validated suffix. When a dot
// product crosses waves, finish just one output tile before advancing.
// Otherwise visit all rows of a group of columns with the weights in place.
struct Wave {
    unsigned row=0, column=0, inner=0, parts=0, panels=0;
    bool reuseWeights=false, final=false, reuseInput=false;
    unsigned slots() const {return parts*panels;}
    unsigned first(unsigned slot) const {return column+slot/parts*tile;}
    unsigned offset(unsigned slot) const {return inner+slot%parts*tile;}
    unsigned plan(unsigned slot,unsigned m,unsigned k) const {
        return eldenTilePlan(height/32,ceilDiv(std::min(tile,m-first(slot)),32),
                             std::min(tile,k-offset(slot))/32);
    }
};

struct StreamPlan {
    // Bound the duration of a single uninterruptible dispatch as well
    // as its storage. Only one wave is materialized at a time.
    static constexpr unsigned maxPackets=256;
    unsigned bands,columns,depth;
    unsigned parts() const {return ceilDiv(depth,tile);}
    unsigned panels() const {return ceilDiv(columns,tile);}
    unsigned packets() const {return bands*panels()*parts();}
    bool valid() const {
        return bands && columns>group && depth && depth%32==0 &&
            (columns%tile==0 || columns%tile>=8) &&
            uint64_t(panels())*parts()<=maxPackets/bands;
    }
    unsigned width() const {return std::max(1u,ELDEN_QSLOTS/parts());}
    unsigned waves() const {return bands*ceilDiv(panels(),width())*ceilDiv(parts(),ELDEN_QSLOTS);}
    Wave at(unsigned i) const {
        if (parts()>ELDEN_QSLOTS) {
            const unsigned steps=ceilDiv(parts(),ELDEN_QSLOTS),start=(i%steps)*ELDEN_QSLOTS;
            return {(i/steps%bands)*height,i/steps/bands*tile,start*tile,
                    std::min(parts()-start,ELDEN_QSLOTS),1,false,start+ELDEN_QSLOTS>=parts()};
        }
        // Reverse row traversal on alternate column groups. The first
        // wave of the next group then has exactly the previous activation
        // in each physical slot, including a short final column group.
        const unsigned stripe=i/bands,panel=stripe*width(),step=i%bands;
        const unsigned band=stripe%2 ? bands-1-step : step;
        return {band*height,panel*tile,0,parts(),std::min(width(),panels()-panel),
                step!=0,true,stripe!=0 && !step};
    }
};

// Matches panelSource::Limits. The FP32 accumulator is needed only when
// four slots cannot hold the full inner dimension of a single panel.
struct PanelLimits {
    uint32_t n,m,k,first,gpu,scalar,kind,offset,parts,kt,nt,xt,row,carry,partial;
    static PanelLimits make(Wave w,unsigned j,unsigned m,unsigned k,bool audit) {
        const auto plan=w.plan(j,m,k);
        unsigned kt=eldenTileDepth(plan);
        return {height,m,k,w.first(j),audit ? height : w.row ? 0u : group,2,3,
                w.offset(j),w.parts,kt,eldenTileCols(plan),w.reuseInput ? 0u : height/32*kt,w.row,
                unsigned(w.inner!=0),unsigned(!w.final)};
    }
};
static_assert(sizeof(PanelLimits)==60);
} // namespace elden::compute
