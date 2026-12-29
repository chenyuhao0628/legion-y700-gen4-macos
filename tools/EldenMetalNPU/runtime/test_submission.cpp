// SPDX-License-Identifier: BSD-2-Clause-Patent
// Run the production scheduling loops against a deterministic command
// recorder. This tests ordering and failure paths, not hardware timing.
#define ELDEN_SIMDGROUP_TRIAL
#include "Unified.h"
#include "Transport.h"
#include <cassert>
#include <mach/mach_time.h>
#include <new>
#include <vector>

using VkCommandBuffer=const char *;
namespace adreno {
struct Device {};
struct Queue {std::vector<uint64_t> waits;};
bool wait(Device *,Queue *q,uint64_t f,uint64_t) {q->waits.push_back(f);return true;}
bool lost(Device *) {return false;}
bool newestFault(Queue *) {return false;}
uint64_t hostTime(Device *,uint64_t t) {return t;}
}
namespace elden {
struct TestQueue {
    bool queued=true;
    unsigned pending=0,drains=0;
    uint64_t serial=0,failPost=0,failPop=0,wrongSeq=0;
    std::vector<uint8_t> storage=std::vector<uint8_t>(ELDEN_QBYTES);
    void *payload(unsigned j) {return storage.data()+j*ELDEN_DMA_BYTES;}
    bool post(unsigned i,unsigned) {
        assert(i==pending && i<4);
        if (serial+i+1==failPost) return false;
        ++pending;
        return true;
    }
    bool pop(uint64_t (&stats)[ELDEN_QFIELDS]) {
        assert(pending);
        if (serial+1==failPop) return false;
        --pending;
        stats[0]=++serial;
        if (serial==wrongSeq) ++stats[0];
        return true;
    }
    void drain() {++drains;pending=0;}
};
TestQueue &queueSession() {static TestQueue q;return q;}

namespace compute {
uint64_t micros(uint64_t v) {return v;}
struct Segment {
    Product product{};
    bool stream=true;
    Planes planes{};
    PlaneCosts *planeCosts=nullptr;
    Balance *balance=nullptr;
    Comparison comparison{};
    unsigned packets=4,geometry[4]{};
    VkCommandBuffer commands="full",prefix="prefix",reuseW=nullptr,reuseX=nullptr;
    VkCommandBuffer prepares[4]={"a","b","c","d"},stores[4]={"A","B","C","D"};
    VkCommandBuffer checks[4]={"1","2","3","4"};
    struct Slice {void *contents;};
    Slice stamps{},conversion{};
};
}
}
#include "Queue.inc"

namespace elden::compute {
static bool live=false;
static unsigned stepCount=0;
VkCommandBuffer streamStep(const Segment &s,adreno::Device *,Wave previous,Wave next,bool audit) {
    assert(!live && (previous.slots() || next.slots()));
    live=true;
    if (!previous.slots()) stepCount=0;
    const auto plan=s.product.stream();
    auto matches=[](Wave actual,Wave expected) {
        return actual.row==expected.row && actual.column==expected.column &&
            actual.inner==expected.inner && actual.parts==expected.parts &&
            actual.panels==expected.panels && actual.final==expected.final &&
            actual.reuseWeights==expected.reuseWeights && actual.reuseInput==expected.reuseInput;
    };
    assert(matches(previous,stepCount ? plan.at(stepCount-1) : Wave{}));
    assert(matches(next,stepCount<plan.waves() ? plan.at(stepCount) : Wave{}));
    ++stepCount;
    if (!previous.slots()) return s.prepares[0];
    return audit ? s.checks[0] : s.stores[0];
}
void releaseStep(const Segment &,adreno::Device *,VkCommandBuffer,bool complete) {
    assert(live && complete);
    live=false;
}
}
using namespace elden::compute;
int main() {
    assert(setenv("ELDEN_COMPUTE_PROFILE","parallel",1)==0);
    Segment s;
    uint64_t ticks[2]{};
    s.stamps.contents=ticks;
    std::vector<float> stats(32+4*32*16);
    s.conversion.contents=stats.data();
    for (unsigned j=32;j<stats.size();j+=4) stats[j]=1;
    Balance balance;
    s.balance=&balance;
    std::atomic<int> state{1};
    s.product={32,2048,2048,0,64,Format::Half,2,4096,nullptr,nullptr,nullptr,&state};
    auto &dma=elden::queueSession();
    adreno::Device gpu;
    adreno::Queue q;
    ReuseScope reuse{};
    unsigned submissions=0,companions=0,fail=0;
    auto submit=[&](const VkCommandBuffer *items,unsigned count,bool overlap) -> uint64_t {
        ++submissions;
        if (submissions==1) {
            assert(count==4 && !overlap);
            for (unsigned i=0;i<count;i++) assert(items[i]==s.prepares[i]);
        } else if (submissions==2) {
            assert(count==1 && items[0]==s.prefix && overlap && q.waits.empty());
            companions=2;
        } else {
            assert(submissions==3 && !overlap && count==2 && !dma.pending);
            assert(items[0]==s.stores[1] && items[1]==s.stores[3]);
        }
        return submissions==fail ? 0 : submissions;
    };
    assert(executeRing(s,&gpu,&q,reuse,0,submit,companions));
    assert(submissions==3 && dma.serial==4 && (q.waits==std::vector<uint64_t>{1,3}));
    for (fail=1;fail<=3;fail++) {
        submissions=companions=0;
        q.waits.clear();
        disabled=false;
        assert(!executeRing(s,&gpu,&q,reuse,0,submit,companions));
        assert(submissions==fail && disabled && dma.drains==fail);
        if (fail>1) assert(q.waits.back()==fail-1);
    }
    disabled=false;
    PlaneCosts costs;
    s.planeCosts=&costs;
    s.planes.rows=32;s.planes.cols=32;s.planes.depth=32;s.planes.batches=16;
    // A short final wave must consume only the slots it actually owns.
    for (unsigned count=2;count<=16;count++) for (int audit:{0,1}) {
        costs.qualified=audit ? 0 : 1;
        s.planes.remote=count;
        std::fill(stats.begin(),stats.end(),0);
        for (unsigned j=0;j<32*count;j++) stats[j*4]=1;
        std::vector<VkCommandBuffer> commands;
        q.waits.clear();
        uint64_t before=dma.serial;
        submissions=0;
        auto record=[&](VkCommandBuffer prior,VkCommandBuffer cb) {
            if (prior) commands.push_back(prior);
            commands.push_back(cb);
            return ++submissions;
        };
        assert(executePlanes(s,&gpu,&q,record));
        assert(submissions==s.planes.waves()+2 && dma.serial==before+count);
        assert(commands.size()==2*s.planes.waves()+1 && costs.qualified==1);
        assert(commands[0]==s.prepares[0] && commands[1]==(audit ? s.commands : s.prefix));
        for (unsigned w=0;w<s.planes.waves();w++) {
            if (w) assert(commands[2*w+1]==s.prepares[w]);
            assert(commands[2*w+2]==(audit ? s.checks[w] : s.stores[w]));
        }
    }
    // Banded dense projections. The only independent GPU witness spans
    // the first group, including when the suffix starts at row zero.
    {
        Segment dense;
        Balance costs;
        dense.balance=&costs;
        dense.stamps.contents=ticks;
        std::vector<float> rows(4*(8+height*4));
        dense.conversion.contents=rows.data();
        std::vector<uint8_t> x(2*height*4*1280),y(x.size());
        for (unsigned bands=2;bands<=4;bands++) {
            Product p{height,1280,1280,0,group,Format::Half,2,2560,nullptr,
                      x.data()+2*height*(bands-1)*1280,y.data()+2*height*(bands-1)*1280,
                      &state,true,(bands-1)*height};
            assert(costs.rowBands(p,3)==1);
            costs.extendRows(p,4);
            assert(p.bands==bands && p.rowBase==0 && p.gpuRows()==group &&
                   p.prefixGroupsInput()==group && p.x==x.data() && p.y==y.data());
            dense.product=p;
            const unsigned head=8*4;
            std::fill(rows.begin(),rows.end(),0);
            for (unsigned j=head;j<rows.size();j+=4) rows[j]=1;
            for (unsigned audit:{1u,0u}) {
                for (unsigned failure=0;failure<=bands+2;failure++) {
                    costs.bandsQualified=audit ? 0 : 1;
                    disabled=false;submissions=0;q.waits.clear();
                    auto issue=[&](const VkCommandBuffer *v,unsigned count,bool overlap) -> uint64_t {
                        const unsigned step=submissions++;
                        assert(overlap==(!audit && step==1) && count==1 && !dma.pending);
                        if (!step) assert(v[0]==dense.prepares[0]);
                        else if (step==1) assert(v[0]==(audit ? dense.commands : dense.prefix));
                        else assert(v[0]==(audit ? dense.checks : dense.stores)[0]);
                        return submissions==failure ? 0 : submissions;
                    };
                    const uint64_t prior=dma.serial;
                    assert(executeRing(dense,&gpu,&q,reuse,0,issue,companions)==!failure);
                    assert(!live && !dma.pending && !reuse.previous);
                    if (failure) {
                        assert(disabled && submissions==failure);
                        if (failure>1) assert(q.waits.back()==failure-1);
                    } else {
                        assert(submissions==bands+2 && dma.serial==prior+4*bands);
                        assert(q.waits.size()==bands+1 && q.waits.front()==1 && q.waits.back()==bands+2);
                        assert(costs.bandsQualified==1);
                    }
                }
            }
            // The driver may have published earlier stores into the
            // output, so even a late transport error requires a replay.
            auto ok=[](const VkCommandBuffer *,unsigned,bool)->uint64_t{return 1;};
            for (auto fault:{&dma.failPost,&dma.failPop,&dma.wrongSeq}) {
                for (unsigned i=1;i<=4*bands;i++) {
                    disabled=false;
                    *fault=dma.serial+i;
                    unsigned drains=dma.drains;
                    assert(!executeRing(dense,&gpu,&q,reuse,0,ok,companions));
                    assert(disabled && !dma.pending && dma.drains==drains+1 && !reuse.previous);
                    *fault=0;
                }
            }
            // A damaged last column panel must invalidate the entire
            // product. Neither the earlier bands nor the slot may escape.
            rows[head+2*height*4+3]=1;
            disabled=false;
            assert(!executeRing(dense,&gpu,&q,reuse,0,ok,companions));
            assert(costs.bandsQualified<0 && !dma.pending);
            costs.bandsQualified=0;
        }
        // More than four columns, a partial column wave, a multi-wave
        // reduction and a long row suffix all use the same status page.
        std::fill(rows.begin(),rows.end(),0);
        for (unsigned j=32;j<rows.size();j+=4) rows[j]=1;
        const Product original=dense.product;
        for (const StreamPlan plan:{StreamPlan{6,4608,1056},StreamPlan{1,1152,4128},
                                    StreamPlan{3,2176,9248},StreamPlan{16,672,672}}) {
            dense.product.columns=plan.columns;
            dense.product.depth=plan.depth;
            dense.product.bands=plan.bands;
            dense.packets=plan.at(0).slots();
            auto &qualified=costs.streamState(plan);
            qualified=0;
            disabled=false;
            for (unsigned i=0;i<2;i++) {
                submissions=0;
                const uint64_t prior=dma.serial;
                auto issue=[&](const VkCommandBuffer *,unsigned n,bool overlap)->uint64_t{
                    assert(n==1 && overlap==(i==1 && submissions==1));
                    return ++submissions;
                };
                assert(executeRing(dense,&gpu,&q,reuse,0,issue,companions));
                assert(!live && qualified==1 && dma.serial==prior+plan.packets());
                assert(stepCount==plan.waves()+1 && submissions==stepCount+1);
            }
        }
        dense.product=original;
        Product small=dense.product;
        small.rowBase=3*height;
        small.bands=1;
        costs.sample(small,small.columns,24000,1600);
        assert(costs.rowBands(small,4)==4);
        const auto before=costs.readCosts();
        costs.observeBands(dense.product,false,4,1700,24000,26000);
        assert(costs.readCosts().gpu==before.gpu && costs.readCosts().packet>before.packet);
        Product narrow=small;
        narrow.columns=tile+7;
        assert(costs.rowBands(narrow,4)==1);
        costs.bandOverhead=60000;
        assert(costs.rowBands(small,4)==1);
        costs.bandOverhead=0;
        costs.bandsQualified=-1;
        assert(costs.rowBands(small,4)==1);
    }
    puts("PASS bounded row bands, merged stores, calibration, errors and invalidation");
    puts("PASS grouped DMA, partial waves, prefix overlap and failed submissions");
}
