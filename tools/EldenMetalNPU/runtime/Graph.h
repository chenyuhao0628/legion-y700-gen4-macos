// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <vector>

namespace elden::compute {
// Only coalesce commands that touch independent DMA slots. A store
// consumes all depth slices of a column panel. Never issue a partial
// batch if an allocation failed while recording its commands.
template<class Command> struct PanelCommands {
    Command items[4]{};
    unsigned count=0;
    template<class Get> bool collect(unsigned slots,unsigned depthSlices,Get get) {
        count=0;
        if (!slots || slots>4 || !depthSlices || slots%depthSlices) return false;
        for (unsigned j=depthSlices-1;j<slots;j+=depthSlices) {
            auto cb=get(j);
            if (!cb) return false;
            items[j/depthSlices]=cb;
        }
        count=slots/depthSlices;
        return true;
    }
};

// Tracked buffer ranges in the process address space. A read/read overlap is the only
// overlap that can cross a dispatch without creating a dependency.
struct AccessRegion {
    const void *base;
    uint64_t bytes;
    bool write;
};
struct GraphNode {
    std::vector<AccessRegion> regions;
    // A direct GPU dispatch uses the command buffer in which the encoder
    // already bound its pipeline. A split has a separate setup segment.
    bool linked=false,direct=false;
    // A measured projection may run entirely on the GPU
    // only if it fits behind an independent DSP wave. Charging the
    // full dispatch avoids treating a small verification grid as free.
    double gpuUs=0,slackUs=0;
    void measure(const Product &p,const Balance &balance,unsigned packets) {
        const auto costs=balance.readCosts();
        if (!packets || !costs.gpu || !costs.packet || !p.qualification ||
            p.qualification->load()<=0 || p.halfOutput) return;
        gpuUs=costs.duration(p,p.columns);
        // Only DSP service overlaps the prefix. Leave headroom and
        // exclude queue stalls, DMA packing and stores from the budget.
        slackUs=std::max(0.,0.8*packets*costs.packet-costs.duration(p,p.gpuColumns));
    }
    bool add(Span s,bool write) {
        if (!s.bytes || !s.covers(s.bytes)) return false;
        regions.push_back({s.base,s.bytes,write});
        return true;
    }
    bool depends(const GraphNode &other) const {
        for (const auto &a:regions)
            for (const auto &b:other.regions)
                if ((a.write || b.write) && !apart(a.base,a.bytes,b.base,b.bytes)) return true;
        return false;
    }
};

// A schedule for the entire visible submission. Opaque work, events,
// encoder boundaries and surfaces cut it into independent regions.
// Every GPU move remains after its last conflicting predecessor, even
// if that predecessor is replayed. Keep original order within a lane.
struct ComputeGraph {
    struct Entry {
        std::vector<size_t> gpu;
        size_t owner=SIZE_MAX;
        bool sent=false;
        double remaining=0;
    };
    std::vector<Entry> entries;
    template<class Parts> explicit ComputeGraph(const Parts &parts) {
        bool active=false;
        for (const auto &part:parts) if (part.segment->packets) {active=true; break;}
        if (!active || mode()!=Mode::Parallel) return;
        entries.resize(parts.size());
        auto clean=[](const auto *s) {
            return s->commands && !s->call && s->waits.empty() && s->signals.empty() &&
                   !s->comparison.state && !s->batchReady;
        };
        std::vector<size_t> lane;
        for (size_t j=0;j<parts.size();++j) {
            const auto *s=parts[j].segment;
            // Recording::close appends the end timestamp to the final
            // buffer. Never detach it from the work's completion path.
            if (!clean(s) || j+1==parts.size() || parts[j+1].recording!=parts[j].recording) {
                lane.clear();
                continue;
            }
            if (s->graph.regions.empty()) {
                if (s->packets) lane.clear();
                continue;
            }
            if (!lane.empty()) {
                const size_t prev=lane.back();
                const bool adjacent=s->graph.direct ? j==prev+1 && !s->packets :
                    j==prev+2 && parts[j-1].recording==parts[j].recording;
                if (!s->graph.linked || !adjacent || parts[prev].recording!=parts[j].recording)
                    lane.clear();
            }
            entries[j].remaining=s->graph.slackUs;
            const size_t prior=lane.size();
            lane.push_back(j);
            if (!prior || (s->packets && !s->graph.gpuUs)) continue;

            // A predecessor assigned to a different prefix may still run
            // in place if that prefix fails. Only its own submission can
            // take a dependent chain along, in original order. Keep any
            // nearer legal placement if the chain cannot move as a unit.
            size_t best=j,required=SIZE_MAX;
            for (size_t n=prior;n && prior-n<4096;) {
                const size_t k=lane[--n];
                const auto *older=parts[k].segment;
                const auto &e=entries[k];
                if (s->graph.depends(older->graph)) {
                    if (e.owner==SIZE_MAX || (required!=SIZE_MAX && required!=e.owner)) break;
                    required=e.owner;
                } else if (older->packets && e.owner==SIZE_MAX &&
                           (required==SIZE_MAX || required==k) &&
                           (!s->packets || s->graph.gpuUs<=e.remaining)) best=k;
                if (k==required) break;
            }
            if (best!=j) {
                entries[best].gpu.push_back(j);
                entries[j].owner=best;
                // An unpriced GPU kernel consumes the remaining headroom.
                entries[best].remaining=s->packets ? entries[best].remaining-s->graph.gpuUs : 0;
            }
        }
    }
    bool sent(size_t p) const {return !entries.empty() && entries[p].sent;}
    bool hasWork(size_t p) const {
        return !entries.empty() && !entries[p].gpu.empty() && !sent(entries[p].gpu.front());
    }
    // Called only after a successful queue submission. If the DSP check
    // later fails, replay the root alone and never duplicate these writes.
    unsigned submitted(size_t p) {
        if (!hasWork(p)) return 0;
        for (size_t j:entries[p].gpu) entries[j].sent=true;
        return unsigned(entries[p].gpu.size());
    }
};
} // namespace elden::compute
