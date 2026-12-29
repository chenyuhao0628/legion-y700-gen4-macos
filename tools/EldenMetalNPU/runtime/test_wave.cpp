// SPDX-License-Identifier: BSD-2-Clause-Patent
#define ELDEN_NPU_RELEASE
#define ELDEN_SOCKET_PAIR_TEST
#include "Unified.h"
#include "Wave.h"
#include <cassert>
#include <thread>
#include <vector>

using namespace elden;
struct Fake {
    std::vector<uint8_t> data=std::vector<uint8_t>(ELDEN_QBYTES);
    uint8_t *wired=nullptr;
    unsigned pending=0,read=0;
    uint8_t *payload(unsigned i) {return data.data()+i*ELDEN_DMA_BYTES;}
    bool post(unsigned i,unsigned plan) {
        if (i!=pending || pending>=ELDEN_QSLOTS) return false;
        if (!i) read=0;
        auto slot=[&](unsigned j){return wired ? wired+j*ELDEN_DMA_BYTES : payload(j);};
        auto a=slot(plan&ELDEN_QREUSE ? 0 : i)[0];
        auto b=slot(i)[weightOffset];
        memset(slot(i)+ELDEN_DMA_INPUT,a+b,Tile{plan}.y());
        ++pending;
        return true;
    }
    bool pop(uint64_t (&stats)[ELDEN_QFIELDS]) {
        if (!pending) return false;
        stats[0]=++read;
        --pending;
        return true;
    }
};

// A wired driver must leave the stream empty until the last valid
// descriptor, even if submission is cancelled after a malformed tile.
void partialWave() {
    Relay q;
    int peer=q.channel.openTestPair();
    assert(peer>=0);
    q.registered=q.shared=true;
    q.count=2;
    assert(q.post(0,ELDEN_QFULL));
    assert(!q.post(1,ELDEN_QFULL|ELDEN_QSAME_W));
    char v;
    assert(recv(peer,&v,1,MSG_DONTWAIT)==-1 && errno==EAGAIN);
    assert(q.drain() && !q.count && !q.registered);
    assert(recv(peer,&v,1,0)==0);
    close(peer);
}
void pairs(bool wired) {
    Relay q;
    Fake dma;
    unsigned completed=0;
    Retained retained;
    int peer=q.channel.openTestPair();
    assert(peer>=0 && q.arena.create());
    q.base=q.arena.bytes;
    q.shared=wired;
    q.queued=true;
    q.owner=getpid();
    const auto b=eldenTilePlan(3,4,5);
    const unsigned counts[]={4,1,1,2};
    std::thread consumer([&] {
        Arena arena;
        if (wired) {
            Request r{};
            assert(transfer(peer,&r,sizeof r,false) && r.magic==arenaMagic && !r.method);
            assert(arena.receive(peer,getuid()));
            assert(transfer(peer,&r.magic,sizeof r.magic,true));
        }
        if (wired) dma.wired=arena.bytes;
        for (unsigned n:counts) {
            Request r{};
            assert(transfer(peer,&r,sizeof r,false) && r.magic==waveMagic && r.method==n);
            assert(receiveWave(peer,n,dma,retained,completed,wired));
            assert(!retained.permits(peer+1,Tile{b|ELDEN_QREUSE}));
        }
    });
    unsigned a=0,w=0;
    for (unsigned round=0;round<4;round++) {
        unsigned n=counts[round];
        assert(q.begin(n));
        if (round!=1) a=round+1;
        if (round!=2) w=10+round;
        for (unsigned i=0;i<n;i++) {
            auto bits=b|(i || round==1 ? ELDEN_QREUSE : round==2 ? ELDEN_QSAME_W : 0);
            auto p=q.payload(i);
            if (!(bits&ELDEN_QREUSE)) p[0]=a;
            if (!(bits&ELDEN_QSAME_W)) p[weightOffset]=w+i;
            memset(p+ELDEN_DMA_INPUT,0xff,Tile{bits}.y()+1);
            assert(q.post(i,bits));
        }
        for (unsigned i=0;i<n;i++) {
            uint64_t result[ELDEN_QFIELDS]{};
            assert(q.pop(result));
            auto p=q.payload(i)+ELDEN_DMA_INPUT;
            assert(p[0]==a+w+i && p[Tile{b}.y()-1]==a+w+i && p[Tile{b}.y()]==0xff);
        }
    }
    consumer.join();
    if (wired) for (auto value:dma.data) assert(value==0);
    assert(completed==8 && !dma.pending && q.serial==completed);
    close(peer);
    assert(!q.begin(1));
}
// An idle lease, competing peer, or invalid next input must never make
// a previous client's contents available to the next wave.
void reject() {
    int pair[2];
    assert(!socketpair(AF_UNIX,SOCK_STREAM,0,pair));
    Fake dma;
    unsigned completed=0;
    Tile t{eldenTilePlan(3,4,5)|ELDEN_QREUSE};
    Retained previous{pair[0],t.x(),t.w()};
    assert(transfer(pair[0],&t,sizeof t,true));
    assert(!receiveWave(pair[1],1,dma,previous,completed));
    assert(previous.peer<0 && !dma.pending && !completed);
    assert(!receiveWave(pair[1],0,dma,previous,completed));
    assert(!receiveWave(pair[1],ELDEN_QSLOTS+1,dma,previous,completed));
    t.bits=ELDEN_QREUSE|ELDEN_QSAME_W;
    assert(transfer(pair[0],&t,sizeof t,true));
    assert(!receiveWave(pair[1],1,dma,previous,completed));
    t.bits=ELDEN_QFULL;
    assert(transfer(pair[0],&t,sizeof t,true));
    close(pair[0]);
    assert(!receiveWave(pair[1],1,dma,previous,completed));
    assert(!dma.pending && !completed);
    close(pair[1]);
}
// Model the three balanced base-256 digits in stripe_q8. Crossing
// signed byte boundaries must carry into the next plane, including
// for negative inputs and at the maximum shared exponent.
static void signedDigits() {
    for (int q=-(1<<22);q<=(1<<22);++q) {
        int mid=(q+128)>>8,hi=(mid+128)>>8;
        assert(hi>=-128 && hi<128);
        int rebuilt=(hi*256+int8_t(mid))*256+int8_t(q);
        assert(rebuilt==q);
    }
}
void vectorWave() {
    int pair[2];
    assert(!socketpair(AF_UNIX,SOCK_STREAM,0,pair));
    Tile v{eldenVectorPlan(32,23)};
    Fake dma;
    unsigned completed=0;
    WaveMeter meter;
    Retained prior{pair[1],2048,2048};
    auto send=[&] {assert(transfer(pair[0],&v,sizeof v,true));};
    send();
    assert(!receiveWave(pair[1],1,dma,prior,completed,false,&meter));
    send();
    assert(!receiveWave(pair[1],2,dma,prior,completed,true,&meter));
    assert(!completed && !dma.pending && !meter.calls[0] && !meter.calls[1]);
    prior={pair[1],2048,2048};
    send();
    assert(receiveWave(pair[1],1,dma,prior,completed,true,&meter));
    WaveResult r{};
    assert(transfer(pair[0],&r,sizeof r,false) && r.magic==waveMagic && !r.slot);
    assert(completed==1 && !dma.pending && meter.calls[0]==1 && !meter.calls[1]);
    assert(prior.peer<0 && !prior.permits(pair[1],Tile{ELDEN_QREUSE}));
    close(pair[0]);close(pair[1]);
}
int main() {
    signedDigits();
    vectorWave();
    reject();
    partialWave();
    pairs(false);
    pairs(true);
    for (unsigned t=0;t<65536;++t) {
        Tile p{t};
        assert(p.x()<=weightOffset && p.w()<=ELDEN_DMA_INPUT-weightOffset &&
               p.y()<=ELDEN_DMA_BYTES-ELDEN_DMA_INPUT);
    }
    Tile a{eldenTilePlan(2,3,4)};
    assert(Tile{ELDEN_VECTOR}.valid(0,a));
    assert(!Tile{0x14000u}.valid(0,a) && !Tile{0x20000u}.valid(0,a));
    assert(!Tile{a.bits|ELDEN_QSAME_W}.valid(1,a));
    assert(!Tile{a.bits|ELDEN_QREUSE|ELDEN_QSAME_W}.valid(0,a));
    assert(!Tile{ELDEN_QREUSE}.valid(1,a));
    Arena writer,reader;
    int pair[2];
    assert(!socketpair(AF_UNIX,SOCK_STREAM,0,pair));
    assert(writer.create() && writer.publish(pair[0]));
    assert(!reader.receive(pair[1],getuid()+1));
    writer.clear();
    char name[]="/tmp/elden-wave-XXXXXX";
    writer.fd=mkstemp(name);
    assert(writer.fd>=0 && !unlink(name) && !ftruncate(writer.fd,ELDEN_QBYTES));
    assert(writer.publish(pair[0]) && !reader.receive(pair[1],getuid()));
    close(pair[0]);close(pair[1]);
    using namespace elden::compute;
    NativeGrid grid{};
    for (unsigned g=1;g<=32;g++) for (unsigned k=1;k<=512;k++) {
        unsigned plan=eldenVectorPlan(g,k);
        bool fits=g*k*1152<=ELDEN_DMA_INPUT-weightOffset;
        assert(bool(eldenVectorValid(plan))==fits);
        if (!fits) continue;
        assert(eldenGroups(plan)==g && eldenBlocks(plan)==k);
        assert(eldenVectorOutput(plan)==g*k*384 && eldenVectorOutput(plan)<=ELDEN_DMA_BYTES-ELDEN_DMA_INPUT);
        assert(eldenVectorWeights(plan)==g*k*1152 && !eldenVectorValid(plan|0x4000));
        assert((Tile{plan}.valid(0,Tile{}) && !Tile{plan}.valid(1,Tile{plan})));
    }
    assert(!eldenVectorValid(eldenVectorPlan(0,1)) && !eldenVectorValid(eldenVectorPlan(33,1)));
    assert(!eldenVectorValid(eldenVectorPlan(1,513)) && !eldenVectorValid(0xffff));
    Layout l{};
    auto s=[](uint64_t n){return Span{nullptr,n};};
    assert(denseLayout({256,992,512},s(992*1024),s(256*1024),s(256*992*4),l));
    assert(nativeGrid(l,124,32,grid) && grid.axis==0 && grid.prefix(64)==8);
    assert(!nativeGrid(l,123,32,grid));
    assert(!denseLayout({256,992,512},s(992*1024+1),s(256*1024),s(256*992*4),l));
    puts("PASS queue waves, direct pages, retention, descriptor isolation, compact grids");
}
