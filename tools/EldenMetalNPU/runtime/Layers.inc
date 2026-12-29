// SPDX-License-Identifier: BSD-2-Clause-Patent
// Included under the queue's process-wide producer lock. Unlike the
// current-panel memo, these entries survive unrelated DSP submissions.
// Never hold Metal resources alive or dereference a retired source key.
struct LayerCache {
    struct Entry {
        __weak id resource=nil;
        WeightView view{};
        uint8_t *data=nullptr;
        size_t bytes=0;
        uint64_t stamp=0;
        unsigned hits=0,misses=0,cooldown=0;
        uint64_t avoided=0,cost=0,pack=0;
    };
    static constexpr size_t budget=16u<<20;
    Entry entries[64]{};
    size_t used=0;
    uint64_t connection=0;
    bool pressured=false;
    void drop(Entry &e) {
        used-=e.bytes;
        free(e.data);
        e={};
    }
    void clear() {
        for (auto &e:entries) if (e.stamp) drop(e);
    }
    Entry *oldest(Entry *except,bool allocated) {
        Entry *slot=nullptr;
        for (auto &e:entries) {
            if (&e==except || (allocated && !e.data)) continue;
            if (!slot || slot->stamp>e.stamp) slot=&e;
        }
        return slot;
    }
    Entry *lookup(id owner,WeightView v,uint64_t stamp,uint64_t current) {
        if (connection!=current) {clear(); connection=current;}
        if (pressured || !owner || !v.size() || v.size()>4u<<20) return nullptr;
        for (auto &e:entries) {
            if (e.stamp && !e.resource) drop(e);
            if (e.resource==owner && e.view==v) {
                auto age=stamp-e.stamp;
                e.stamp=stamp;
                if (e.cooldown) { --e.cooldown;return nullptr; }
                // Consecutive calls already have the cheaper single-entry memo.
                return age>1 ? &e : nullptr;
            }
        }
        Entry *e=oldest(nullptr,false);
        drop(*e);
        e->view=v;
        e->resource=owner;
        e->stamp=stamp;
        return nullptr; // no allocation on the first observation
    }
    static size_t panel(unsigned bits) {
        return size_t(2048)*eldenTileCols(bits)*eldenTileDepth(bits);
    }
    template<class Dma> static void transferWeights(const Segment &s,Dma &dma,uint8_t *ptr,bool save) {
        for (unsigned j=0;j<s.packets;j++) {
            size_t n=panel(s.geometry[j]);
            auto *dest=dma.payload(j)+(1u<<20);
            if (save) memcpy(ptr,dest,n);
            else memcpy(dest,ptr,n);
            ptr+=n;
        }
    }
    static size_t required(WeightView v,const Segment &s) {
        size_t size=v.size();
        for (unsigned j=0;j<s.packets;j++) size+=panel(s.geometry[j]);
        return size;
    }
    template<class Dma> bool restore(Entry &e,WeightView v,const Segment &s,Dma &dma) {
        if (!e.data || e.bytes!=required(v,s) || !(e.view==v) || memcmp(e.data,v.source,v.size())) return false;
        transferWeights(s,dma,e.data+v.size(),false);
        return true;
    }
    template<class Dma> void save(Entry &e,WeightView v,const Segment &s,Dma &dma) {
        size_t size=required(v,s);
        if (e.data && e.bytes!=size) {drop(e);return;}
        if (!e.data) {
            if (size>budget) return;
            while (used+size>budget) {
                auto *victim=oldest(&e,true);
                if (!victim) return;
                drop(*victim);
            }
            e.data=static_cast<uint8_t *>(malloc(size));
            if (!e.data) return;
            used+=size;
            e.bytes=size;
        }
        memcpy(e.data,v.source,v.size());
        transferWeights(s,dma,e.data+v.size(),true);
    }
    void account(Entry &e,bool hit,uint64_t gpu,uint64_t cpu) {
        if (!hit) {e.pack=gpu; ++e.misses;}
        else {e.avoided+=e.pack; ++e.hits;}
        e.cost+=cpu+(hit ? gpu : 0);
        if (e.hits+e.misses<5) return;
        if (e.cost>=e.avoided) {
            free(e.data); e.data=nullptr; used-=e.bytes; e.bytes=0; e.cooldown=32;
            if constexpr (traceQueue) fprintf(stderr,"LAYER backoff\n");
        }
        e.hits=e.misses=0;
        e.cost=e.avoided=0;
    }
};
static LayerCache layers;
static std::atomic<bool> pressure{false};
static void memoryWatch() {
    static dispatch_once_t once;
    static dispatch_source_t monitor;
    dispatch_once(&once,^{
        monitor=dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE,0,
            DISPATCH_MEMORYPRESSURE_NORMAL|DISPATCH_MEMORYPRESSURE_WARN|DISPATCH_MEMORYPRESSURE_CRITICAL,
            dispatch_get_global_queue(QOS_CLASS_UTILITY,0));
        if (!monitor) {pressure=true;return;}
        dispatch_source_set_event_handler(monitor,^{
            pressure=dispatch_source_get_data(monitor)!=DISPATCH_MEMORYPRESSURE_NORMAL;
            if (pressure && !busy.test_and_set(std::memory_order_acquire)) {
                layers.clear();
                busy.clear(std::memory_order_release);
            }
        });
        dispatch_resume(monitor);
    });
    layers.pressured=pressure.load();
    if (layers.pressured && layers.used) layers.clear();
}
