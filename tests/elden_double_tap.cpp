// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <initializer_list>
#include "DoubleTap.h"
#include <cassert>
#include <cstdio>

int main() {
    // WillSleep followed by WillNotSleep or HasPoweredOn, panel still dark.
    assert(DarkDoubleTap::parkBus(true, true, true, true));
    assert(!DarkDoubleTap::parkBus(false, true, true, true));
    assert(DarkDoubleTap::parkBus(false, true, false, true));
    assert(DarkDoubleTap::parkBus(false, true, true, false));
    assert(DarkDoubleTap::parkBus(true, false, true, true));
    assert(!DarkDoubleTap::parkBus(false, false, false, false));
    DarkDoubleTap t;
    auto tap = [&](unsigned at, int x=500, unsigned duration=60, int count=1) {
        assert(!t.feed(at,count,1,x,700));
        return t.feed(at+duration,0,0,0,0);
    };
    t.reset(0);
    assert(!tap(500) && tap(700));
    assert(!tap(800) && !tap(920));
    t.reset(0);
    assert(!tap(120) && !tap(460));
    t.reset(0);
    assert(!tap(500) && !tap(881));
    t.reset(0);
    assert(!tap(500) && !tap(599));
    t.reset(0);
    assert(!tap(500) && !tap(700,651));
    t.reset(0);
    assert(!tap(500) && !tap(700,500,191));
    t.reset(0);
    assert(!tap(500) && !tap(700,500,60,2));
    t.reset(0);
    assert(!tap(500) && !tap(700,500,19));
    t.reset(0);
    assert(!tap(500));
    t.reset(580);
    assert(!tap(710));
    t.reset(0);
    assert(!tap(500));
    assert(!t.feed(700,1,1,500,700));
    assert(!t.feed(740,1,1,570,700));
    assert(!t.feed(770,0,0,0,0));
    for (bool wide : {false,true}) {
        uint8_t point[65]={9,10,10,10,10}, up[65]={};
        t.reset(0);
        assert(!t.frame(500,point,wide,1600,2560));
        assert(!t.frame(580,up,wide,1600,2560));
        assert(!t.frame(610,up,wide,1600,2560));
        assert(!t.frame(710,point,wide,1600,2560));
        assert(t.frame(780,up,wide,1600,2560));
        t.reset(0);
        point[6]=17;
        assert(!t.frame(500,point,wide,1600,2560));
        assert(!t.frame(560,up,wide,1600,2560));
        assert(!tap(700));
    }
    puts("Double tap tests passed");
}
