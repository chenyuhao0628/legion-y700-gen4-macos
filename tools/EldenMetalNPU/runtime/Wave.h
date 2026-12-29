// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "SharedArena.h"
#include <algorithm>

namespace elden {
// A wave has one writer until its last input, then one reader until its
// last result. Neither side waits for a reply while writing a large input.
// Slot numbers, lengths and offsets are never chosen independently.
constexpr uint32_t arenaMagic=0x454d5803;
constexpr uint32_t waveMagic=0x454d5802;
constexpr uint32_t reportMagic=0x454d5804;
// Optional client timing observations. Never used to authorize requests
// or decide work for another process.
struct VectorReport {
    Request request{reportMagic,0};
    uint32_t gpu,prepare,service,store,total,ppm,valid,adopted;
};
struct WaveMeter {
    uint64_t calls[2]{},compute[2]{},cache[2]{};
};
constexpr unsigned weightOffset=1u<<20, tileBytes=32*32*2;
struct Tile {
    uint32_t bits;
    unsigned x() const { return eldenTileRows(bits)*eldenTileDepth(bits)*tileBytes; }
    unsigned w() const { return eldenTileCols(bits)*eldenTileDepth(bits)*tileBytes; }
    unsigned y() const { return eldenTileRows(bits)*eldenTileCols(bits)*tileBytes; }
    bool valid(unsigned slot,Tile first) const {
        if (eldenVectorValid(bits)) return slot==0;
        if (bits>65535 || slot>=ELDEN_QSLOTS || (slot && eldenVectorValid(first.bits))) return false;
        if (bits&ELDEN_QSAME_W) return !slot && !(bits&ELDEN_QREUSE);
        return !slot || !(bits&ELDEN_QREUSE) ||
            (eldenTileRows(first.bits)==eldenTileRows(bits) && eldenTileDepth(first.bits)==eldenTileDepth(bits));
    }
    template<class IO> bool inputs(uint8_t *base,IO io) const {
        return ((bits&ELDEN_QREUSE) || io(base,x())) &&
               ((bits&ELDEN_QSAME_W) || io(base+weightOffset,w()));
    }
};
struct WaveResult {
    uint32_t magic,slot;
    uint64_t stats[ELDEN_QFIELDS];
};

// An authorization to reuse slot zero belongs to one still-connected
// peer and the immediately preceding successful wave. Never infer it
// from a user-supplied pointer, a pid or an untrusted sequence number.
struct Retained {
    int peer=-1;
    unsigned x=0,w=0;
    bool permits(int fd,Tile t) const {
        if (!(t.bits&(ELDEN_QREUSE|ELDEN_QSAME_W))) return true;
        return fd==peer && ((t.bits&ELDEN_QREUSE) ? t.x()==x : t.w()==w);
    }
};
template<class Queue>
bool receiveWave(int fd,unsigned count,Queue &dma,Retained &history,unsigned &completed,bool wired=false,WaveMeter *meter=nullptr) {
    auto prior=history;
    history={};
    if (!count || count>ELDEN_QSLOTS || dma.pending) return false;
    Tile tiles[ELDEN_QSLOTS]{};
    const auto deadline=std::chrono::steady_clock::now()+std::chrono::milliseconds(250);
    auto read=[&](void *p,size_t n) {
        return std::chrono::steady_clock::now()<deadline && transfer(fd,p,n,false);
    };
    for (unsigned i=0;i<count;++i) {
        auto &t=tiles[i];
        if (!read(&t,sizeof t) || !t.valid(i,tiles[0]) || (!i && !prior.permits(fd,t))) return false;
        if (eldenVectorValid(t.bits) && (!wired || count!=1)) return false;
        // In wired mode Metal has already written the exact pages seen by
        // the DSP. Never touch the private IOBuffer, even for a short tile.
        if ((!wired && !t.inputs(dma.payload(i),read)) || !dma.post(i,t.bits)) return false;
    }
    for (unsigned i=0;i<count;++i) {
        WaveResult reply{waveMagic,i,{}};
        if (!dma.pop(reply.stats)) return false;
        ++completed;
        if (meter) {
            unsigned h=eldenVectorValid(tiles[i].bits) ? 0 : 1;
            ++meter->calls[h];
            meter->compute[h]+=reply.stats[4];
            meter->cache[h]+=reply.stats[5]+reply.stats[7];
        }
        if (!transfer(fd,&reply,sizeof reply,true) ||
            (!wired && !transfer(fd,dma.payload(i)+ELDEN_DMA_INPUT,tiles[i].y(),true))) return false;
    }
    if (!eldenVectorValid(tiles[0].bits)) history={fd,tiles[0].x(),count==1 ? tiles[0].w() : 0};
    return true;
}

// The Metal buffer is local to the submitting process. Only npud opens
// the kernel lease. A disconnected queue cannot leave a partial result
// visible to a consumer, as the caller replays the complete GPU dispatch.
struct Relay {
    Client channel;
    Arena arena;
    bool shared=false,registered=false;
    uint64_t session=0;
    uint8_t *base=nullptr;
    uint64_t serial=0;
    unsigned count=0,sent=0,received=0;
    Tile tiles[ELDEN_QSLOTS]{};
    bool queued=false;
    pid_t owner=0;
    uint8_t *payload(unsigned j=0) {return base+j*ELDEN_DMA_BYTES;}
    bool drain() {
        channel.reset();
        registered=false;
        count=sent=received=0;
        return true;
    }
    bool begin(unsigned n) {
        if (!queued || !base || !n || n>ELDEN_QSLOTS || count || owner!=getpid()) return false;
        if (!channel.stillConnected()) drain();
        if (!channel.connectLocal(125000)) return false;
        if (shared && !registered) {
            Request setup{arenaMagic,0};
            uint32_t ack=0;
            if (!transfer(channel.stream(),&setup,sizeof setup,true) || !arena.publish(channel.stream()) ||
                !transfer(channel.stream(),&ack,sizeof ack,false) || ack!=arenaMagic) {
                drain();
                return false;
            }
            ++session;
            registered=true;
        }
        count=n;
        sent=received=0;
        return true;
    }
    bool post(unsigned j,unsigned bits) {
        if ((eldenVectorValid(bits) && (!shared || count!=1)) || j!=sent || j>=count) return false;
        Tile t{bits};
        if (!t.valid(j,tiles[0])) return false;
        Request r{waveMagic,count};
        auto write=[&](void *p,size_t n){return transfer(channel.stream(),p,n,true);};
        if (shared) {
            // The producer has fenced every slot. Preserve the existing
            // byte stream so an installed daemon needs no protocol change.
            // Never publish a partial wave on a local validation error.
            tiles[j]=t;
            if (j+1==count) {
                struct Header { Request request; Tile list[ELDEN_QSLOTS]; };
                static_assert(offsetof(Header,list)==sizeof(Request));
                Header header{r,{}};
                std::copy_n(tiles,count,header.list);
                if (!write(&header,sizeof(Request)+count*sizeof(Tile))) return false;
            }
        } else {
            // Staged peers interleave payloads with descriptors.
            if ((!j && !write(&r,sizeof r)) || !write(&t,sizeof t) ||
                !t.inputs(payload(j),write)) return false;
            tiles[j]=t;
        }
        ++sent;
        return true;
    }
    bool pop(uint64_t (&v)[ELDEN_QFIELDS]) {
        WaveResult reply{};
        if (received>=count || sent!=count ||
            !transfer(channel.stream(),&reply,sizeof reply,false) ||
            reply.magic!=waveMagic || reply.slot!=received ||
            (!shared && !transfer(channel.stream(),payload(received)+ELDEN_DMA_INPUT,tiles[received].y(),false))) return false;
        std::copy_n(reply.stats,ELDEN_QFIELDS,v);
        v[0]=++serial; // kernel sequence is global to all clients
        if (++received==count) count=0;
        return true;
    }
};
} // namespace elden
