// SPDX-License-Identifier: BSD-2-Clause-Patent
#define ELDEN_SOCKET_PAIR_TEST
#define ELDEN_SIMDGROUP_TRIAL
#include "Unified.h"
#include "Transport.h"
#include <memory>
#include <cstdio>
#include <thread>
#include "../native/PanelPlan.h"
#include <cassert>
#include <vector>
#include <cmath>

// Model the three VTCM ranges and every tile transfer, including the
// short final stripe. The indices in B are transposed at tile granularity.
static void checkStripe(unsigned n) {
    const auto s=eldenStripe(n);
    const unsigned k=s.depth, rows=k/2;
    assert(k==n/32 && s.rows && s.columns && !(rows%s.rows));
    assert(eldenStripeBytes(s)<=eldenPanelBytes);
    assert(((eldenStripeBytes(s)-eldenScaleBytes)&255)==0);
    std::vector<unsigned> reads(rows*k),weights(k*k),writes(rows*k);
    unsigned passes=0;
    for(unsigned j=0;j<k;j+=s.columns) {
        unsigned width=std::min(s.columns,k-j);
        ++passes;
        for(unsigned t=0;t<width*k;t++) ++weights.at(j*k+t);
        for(unsigned i=0;i<rows;i+=s.rows) {
            for(unsigned t=0;t<s.rows*k;t++) ++reads.at(i*k+t);
            for(unsigned r=0;r<s.rows;r++) for(unsigned c=0;c<width;c++) {
                assert(r*width+c<s.rows*s.columns);
                ++writes.at((i+r)*k+j+c);
            }
        }
    }
    assert(passes==n/512-1);
    for(auto v:reads) assert(v==passes);
    for(auto v:weights) assert(v==1);
    for(auto v:writes) assert(v==1);
    printf("PASS stripe n=%u passes=%u VTCM=%u\n",n,passes,eldenStripeBytes(s));
}

// A truncated reply must not expose a partial output or remain reusable.
static void checkExchange() {
    elden::Client client;
    int fd=client.openTestPair();
    assert(fd>=0);
    std::thread peer([&] {
        elden::Request request{};
        assert(elden::transfer(fd,&request,sizeof request,false));
        assert(request.magic==elden::signature && request.method==ELDEN_PANEL_1024);
        std::vector<uint8_t> packet(eldenInputBytes(request.method));
        assert(elden::transfer(fd,packet.data(),packet.size(),false));
        elden::Reply reply{elden::signature,request.method,1,1};
        assert(elden::transfer(fd,&reply,sizeof reply,true));
        assert(elden::transfer(fd,packet.data(),17,true));
        close(fd);
    });
    auto b=std::make_unique<elden::compute::Scratch>();
    assert(!client.run(ELDEN_PANEL_1024,b.get(),b->output));
    peer.join();
    assert(!client.last.serial && !client.stillConnected());
}

using namespace elden::compute;
static void verify(bool quant,unsigned n,unsigned m,unsigned k,unsigned scalar) {
    unsigned stride=quant?k/32*34:k*2;
    Layout l={int(k),1,stride,stride*m,stride*m,1,0,scalar,k*scalar,n*k*scalar,n*k*scalar,int(m),int(n),1,1,0};
    std::vector<uint8_t> weights(m*stride), inputs(n*k*scalar);
    std::vector<float> y(m*n,1);
    Span w{weights.data(),weights.size()},x{inputs.data(),inputs.size()},out{y.data(),y.size()*4};
    Product p{};
    auto accept=[&] {return plan(l,w,x,out,(n+31)/32,(m+63)/64,p);};
    assert(accept() && p.gpuColumns>p.first && p.gpuColumns<m);
    --w.bytes; assert(!accept()); ++w.bytes;
    out.base=x.base; assert(!accept()); out.base=y.data();
    l.repeat2=2; assert(!accept()); l.repeat2=1;
    l.depth=-1; assert(!accept()); l.depth=k;
    assert(!plan(l,w,x,out,0,1,p));
    assert(accept());
    auto b=std::make_unique<Scratch>();
    for (unsigned i=0;i<n*k;i++) {
        float z=float(int(i%51)-25)*0.125f;
        Half h=z;
        if (scalar==4) memcpy(inputs.data()+i*4,&z,4);
        else memcpy(inputs.data()+i*2,&h,2);
    }
    auto value=[](unsigned row,unsigned col){return int((row+7*col)%251)-125;};
    for (unsigned r=p.first;r<m;r++) for (unsigned t=0;t<k;t++) {
        Half v=Half(value(r,t)*0.015625f);
        auto dst=weights.data()+r*stride;
        if (!quant) memcpy(dst+2*t,&v,2);
        else {
            dst+=34*(t/32);
            Half scale=0.015625f;
            memcpy(dst,&scale,2);
            dst[2+t%32]=uint8_t(value(r,t));
        }
    }
    for (unsigned base=0;base<k;base+=tile) {
        assert(b->pack(p,base));
        for (unsigned t=0;t<tile;t++) {
            for (unsigned r=0;r<height;r++) {
                unsigned ix=((r/32)*32+t/32)*1024+64*(r%32/2)+2*(t%32)+r%2;
                float want=r<n && t+base<k ? float(int((r*k+t+base)%51)-25)*0.125f : 0;
                assert(float(b->input[ix])==want);
            }
            for (unsigned c=0;c<tile;c++) {
                unsigned ix=((c/32)*32+t/32)*1024+64*(t%32/2)+2*(c%32)+t%2;
                float want=c+p.first<m && t+base<k ? value(c+p.first,t+base)*0.015625f : 0;
                assert(float(b->weight[ix])==want);
            }
        }
        std::fill_n(b->output,height*tile,Half(1));
        assert(b->collect(p,base!=0));
    }
    float result=(k+tile-1)/tile;
    std::fill(y.begin(),y.end(),result);
    double err,maxDiff;
    assert(b->compare(p,true,err,maxDiff) && err==0);
    y[p.first]+=1;
    assert(!b->compare(p,false,err,maxDiff));
    y[p.first]=result;
    for (unsigned i=0;i<n;i++) std::fill(y.begin()+i*m+p.gpuColumns,y.begin()+(i+1)*m,0);
    assert(b->compare(p,false,err,maxDiff));
    assert(!b->compare(p,true,err,maxDiff));
    b->publish(p);
    for (float z:y) assert(z==result);
    std::fill(y.begin(),y.end(),-256);
    for (unsigned i=0;i<n;i++) for (unsigned j=p.first;j<m;j++) {
        Half v=Half(value(i,j));
        b->output[index(i,j-p.first)]=v;
        if (j<p.gpuColumns) y[i*m+j]=float(v);
    }
    assert(b->finitePanel() && b->compare(p,false,err,maxDiff,true) && !err);
    assert(!b->compare(p,true,err,maxDiff,true));
    b->direct(p);
    assert(b->compare(p,true,err,maxDiff,true) && !err);
    for (unsigned i=0;i<n;i++) for (unsigned j=0;j<m;j++)
        assert(y[i*m+j]==(j<p.first ? -256 : value(i,j)));
    // An invalid value outside the overlap must be rejected before publication.
    b->output[index(n-1,m-1-p.first)]=Half(NAN);
    assert(!b->finitePanel());
    std::vector<float> second(n*m);
    Product q=p;
    q.y=reinterpret_cast<uint8_t *>(second.data());
    assert(independent(p,q));
    q.w=p.y;
    assert(!independent(p,q));
    q.w=p.w;
    q.y=p.y+4;
    assert(!independent(p,q));
    q.y=reinterpret_cast<uint8_t *>(second.data());
    q.x=p.y+4;
    assert(!canOverlap(p,q));
    q.x=p.x;
    q.y=const_cast<uint8_t *>(p.x)+p.scalar;
    assert(!canOverlap(p,q));
    q.y=reinterpret_cast<uint8_t *>(second.data());
    std::vector<uint8_t> different(size_t(p.rows)*p.depth*p.scalar);
    q.x=different.data();
    assert(canOverlap(p,q));
    assert(!independent(p,q));
    b->output[0]=Half(INFINITY);
    assert(!b->collect(p,false));
    memset(inputs.data(),255,4);
    assert(!b->pack(p,0));
    printf("PASS dynamic %u x %u x %u, scalar=%u, Q8=%d\n",n,m,k,scalar,quant);
}

static void timing() {
    Product p{};
    p.rows=height; p.columns=3*tile; p.depth=tile; p.gpuColumns=2*tile+group;
    Balance model{};
    assert(model.select(p,0));
    model.sample(p,p.columns,15000,18000);
    assert(!model.select(p,0) && model.select(p,p.columns) && !model.separate(p,p));
    model.sample(p,p.columns,15000,60000);
    for (unsigned i=0;i<31;++i) assert(!model.select(p,p.columns));
    assert(model.select(p,p.columns));
    for (unsigned i=0;i<16;++i) model.sample(p,p.columns,15000,4000);
    assert(model.select(p,0) && model.separate(p,p));
    Product companion=p;
    companion.gpuColumns=0;
    assert(!model.separate(p,companion));
    p.depth=tile+32;
    assert(model.readCosts().remote(p)==model.readCosts().packet*2);
    puts("PASS measured costs, varying load, retry, independent GPU companion");
}

static void checkQueuePolicy() {
    assert(setenv("ELDEN_COMPUTE_PROFILE","parallel",1)==0);
    Product p{};
    p.rows=height; p.columns=3*tile; p.depth=tile;
    Balance model{};
    assert(model.partition(p)==3 && p.gpuColumns==group);
    model.sample(p,p.columns,15000,1000);
    assert(model.partition(p)==3 && p.first==0);
    // Same input, slower service. Moving a whole packet to the GPU
    // leaves more balanced work than blocking it on three requests.
    for (int i=0;i<20;i++) model.sample(p,p.columns,15000,3400);
    assert(model.partition(p)==2 && p.gpuColumns==tile+group);
    for (int i=0;i<20;i++) model.account(250,180,1400);
    assert(model.partition(p)==1 && p.gpuColumns==2*tile+group);
    for (int i=0;i<20;i++) model.account(250,8000,1400);
    assert(model.partition(p)==0);
    p.depth=3*tile;
    Balance longProduct{};
    assert(longProduct.partition(p)==3 && p.first==2*tile);
    puts("PASS queue costs, backlog, 3/2/1/0 packets, bounded K splitting");
}

static void checkVector() {
    using namespace elden::compute;
    float original[]={-1,0,2,3},candidate[]={-1,0,2,3};
    uint64_t stamps[]={10,40,50};
    std::atomic<int> state{2};
    VectorDecision policy{};
    policy.gpuUs=100;
    policy.wallUs[0]=45;policy.wallUs[1]=112;
    policy.publish(960,399);
    assert(policy.choice(960,399)==1 && !policy.choice(992,399) && !policy.choice(960,400));
    policy.wallUs[0]=175;policy.wallUs[1]=80;
    policy.publish(960,399);
    assert(policy.choice(960,399)==2);
    policy.wallUs[1]=90;
    policy.publish(960,399);
    assert(!policy.choice(960,399));
    Comparison check{&state,reinterpret_cast<uint8_t *>(original),reinterpret_cast<uint8_t *>(candidate),stamps,4,32,2};
    check.finish();
    assert(state==1);
    stamps[2]=71;
    check.finish();
    assert(state==-1);
    stamps[2]=49;
    candidate[3]=4;
    check.finish();
    assert(state==-1);
    candidate[3]=NAN;
    check.finish();
    assert(state==-1);
    for (unsigned s:{ELDEN_DMA_BEGIN,ELDEN_DMA_EXEC,ELDEN_DMA_STOP,ELDEN_DMA_MEMORY})
        assert(!eldenInputBytes(s) && !eldenOutputBytes(s));
}

static void checkPlanes() {
    constexpr unsigned m=285,n=389,k=160,b=10,a=5;
    Layout l={k,a,k*a*2,k*2,n*k*a*2,b,0,4,k*b*4,k*4,m*k*b*4,n,m,b/a,1,0};
    std::vector<uint8_t> w(l.weightVolume),x(l.inputVolume),y(m*n*b*4);
    Span weights{w.data(),w.size()},input{x.data(),x.size()},out{y.data(),y.size()};
    Planes planes{};
    auto ok=[&] {return planeLayout(l,weights,input,out,(m+31)/32,(n+63)/64,b,planes);};
    assert(ok() && planes.kind()==3);
    --out.bytes;assert(!ok());++out.bytes;
    --l.weightPlane;assert(!ok());++l.weightPlane;
    --l.inputPlane;assert(!ok());++l.inputPlane;
    --l.repeat2;assert(!ok());++l.repeat2;
    auto save=out.base;out.base=x.data();assert(!ok());out.base=save;
    l.weightStride=k*2;l.weightPlane=n*k*2;
    l.inputStride=k*4;l.inputPlane=m*k*4;
    assert(ok() && !planes.kind());
    PlaneCosts costs{};
    assert(costs.assign(planes) && planes.remote==4 && planes.prefix()==7);
    costs.observe(planes,true,10000,400,11000);
    assert(costs.assign(planes) && planes.waves()==3 && planes.width(2)==2);
    costs.qualified=-1;assert(!costs.assign(planes));
    Balance scheduler{};
    Product p{};p.rows=height;p.columns=3*tile;p.depth=tile;
    scheduler.sample(p,3*tile,15000,1000);
    auto count=scheduler.partition(p);
    assert(scheduler.whole(p,count));
    scheduler.fenceUs=18000;
    assert(!scheduler.whole(p,count));
    scheduler.trim(p,count);
    assert(count==3 && p.first>0 && p.gpuColumns==p.first+group && p.first<tile);
    puts("PASS plane layout, eligibility, short waves, prefix trimming");
}

static void checkWeightMemo() {
    using namespace elden::compute;
    uint8_t data[68]{},shadow[68]{};
    WeightMemo memo;
    WeightView key{data,34,2,32,2};
    assert(!memo.matches(key,1,shadow));
    memo.observe(key,1,shadow,false);
    assert(!memo.matches(key,2,shadow));
    memo.observe(key,2,shadow,false);
    assert(memo.matches(key,3,shadow));
    auto wrong=key;
    wrong.layout=0;
    assert(!memo.matches(wrong,3,shadow));
    assert(!memo.matches(key,4,shadow)); // queue ownership changed
    for (auto &byte:data) {
        byte^=1;
        assert(!memo.matches(key,3,shadow));
        byte^=1;
    }
    uint8_t *alias=data+34;
    alias[33]=255;
    memo.observe(key,3,shadow,false);
    assert(memo.matches(key,4,shadow));
    memo.observe(key,4,shadow,true);
    assert(memo.matches(key,5,shadow));
    assert(!memo.account(false,false,150,20));
    for (unsigned i=0;i<8;i++) assert(!memo.account(true,true,40,10));
    for (unsigned i=0;i<8;i++) assert(memo.account(true,true,40,200)==(i==7));
    for (unsigned epoch=5;epoch<37;epoch++) {
        assert(!memo.matches(key,epoch,shadow));
        memo.observe(key,epoch,shadow,false);
    }
    memo.observe(key,37,shadow,false);
    assert(memo.matches(key,38,shadow));
    memo={};
    assert(!memo.matches(key,38,shadow));
}
static void checkArrayProduct() {
    constexpr unsigned m=1536,n=85,k=960,bytes=2*m*n;
    uint32_t d[]={m,n,k,1,2*k,2*k,2*m,2*m,0,0,bytes,bytes,
        0x3f800000,0,1,0,0,bytes,bytes,1,1,0,0,1,k};
    std::vector<Half> a(n*k),b(m*k),c(m*n);
    Span w{b.data(),2*b.size()},x{a.data(),2*a.size()},y{c.data(),2*c.size()};
    NativeGrid grid{};
    Product product{};
    auto valid=[&](unsigned gx=24,unsigned gy=3) {
        return arrayProduct(d,w,x,y,gx,gy,grid,product);
    };
    assert(valid() && product.halfOutput && product.columns==m && product.rows==n);
    assert(grid.axis==0 && grid.prefix(group)==1 && valid(24,2));
    assert(!valid(23,3) && !valid(24,1));
    for (auto &field:d) {
        field^=1;
        assert(!valid());
        field^=1;
    }
    y.base=a.data();
    assert(!valid());
    y.base=c.data();
    --w.bytes;
    assert(!valid());
    ++w.bytes;
    w.base=nullptr;
    assert(!valid());
    puts("PASS NDArray geometry, exact spans, flags and aliasing");
}

static void checkArrayRows() {
    // Every cut has a full-group prefix, a witness and an HMX-only
    // suffix. Include partial last groups and an exact packet boundary.
    constexpr unsigned m=1280,k=1280;
    std::vector<Half> a(4*height*k),b(m*k),c(4*height*m);
    Span w{b.data(),2*b.size()};
    for (unsigned n:{513u,646u,896u,1025u,1120u,1720u,2048u,2049u}) {
        unsigned bytes=2*m*n;
        uint32_t d[]={m,n,k,1,2*k,2*k,2*m,2*m,0,0,bytes,bytes,
            0x3f800000,0,1,0,0,bytes,bytes,1,1,0,0,1,k};
        for (unsigned stripe:{32u,64u}) {
            NativeGrid grid{};
            Product product{};
            Span x{a.data(),2ull*n*k},y{c.data(),bytes};
            unsigned gy=(n+stripe-1)/stripe;
            bool valid=arrayProduct(d,w,x,y,20,gy,grid,product);
            assert(valid==(n<=4*height && n%stripe==0));
            if (!valid) continue;
            unsigned offset=product.rowBase;
            assert(grid.axis==1 && grid.width==stripe);
            assert(offset && offset%stripe==0 && offset+product.rows==n);
            assert(product.rows<=height && product.rows>group);
            assert(product.y==reinterpret_cast<uint8_t *>(c.data()+offset*m));
            assert(product.x==reinterpret_cast<uint8_t *>(a.data()+offset*k));
            assert(grid.prefix(product.prefixGroupsInput())*stripe==offset+group);
            assert(grid.prefix(product.prefixGroupsInput())<gy);
            PrivateInput privateX{0x10000000,x.bytes,0x20000000,0x30000000};
            assert(arrayProduct(d,w,{},y,20,gy,grid,product,privateX) && !product.x);
            for (auto address:{privateX.other,privateX.output-2,privateX.address+1,UINT64_MAX-1}) {
                auto wrong=privateX; wrong.address=address;
                assert(!arrayProduct(d,w,{},y,20,gy,grid,product,wrong));
            }
            PrivateInput privateW{privateX.other,w.bytes,privateX.address,privateX.output};
            assert(arrayProduct(d,{},x,y,20,gy,grid,product,{},privateW) && !product.w);
            assert(arrayProduct(d,{},{},y,20,gy,grid,product,privateX,privateW));
            assert(!product.w && !product.x);
            auto surface=privateW;
            surface.surface=true;
            surface.bytes+=64;
            assert(arrayProduct(d,{},x,y,20,gy,grid,product,{},surface) && !product.w);
            assert(arrayProduct(d,{},{},y,20,gy,grid,product,privateX,surface));
            assert(!product.w && !product.x);
            for (unsigned fault=0;fault<5;fault++) {
                auto a=privateX,b=surface;
                if (!fault) a.surface=true;
                if (fault==1) b.output+=2;
                if (fault==2) a.address=b.other=b.address+w.bytes; // overlaps allocator tail
                if (fault==3) b.other+=2;
                if (fault==4) a.address=0;
                assert(!arrayProduct(d,{},{},y,20,gy,grid,product,a,b));
            }
            for (int delta:{-2,1,130}) {
                surface.bytes=privateW.bytes+delta;
                assert(!arrayProduct(d,{},x,y,20,gy,grid,product,{},surface));
            }
            auto wrongW=privateW;
            --wrongW.bytes;
            assert(!arrayProduct(d,{},x,y,20,gy,grid,product,{},wrongW));
            for (auto address:{privateX.address,privateX.output-2,privateW.address+1,UINT64_MAX-1}) {
                wrongW=privateW; wrongW.address=address;
                assert(!arrayProduct(d,{},x,y,20,gy,grid,product,{},wrongW));
            }
            wrongW=privateW; wrongW.other+=2;
            assert(!arrayProduct(d,{},{},y,20,gy,grid,product,privateX,wrongW));
            --privateX.bytes;
            assert(!arrayProduct(d,w,{},y,20,gy,grid,product,privateX));
            assert(!arrayProduct(d,w,{},y,20,gy,grid,product));
            Balance budget;
            assert(budget.partition(product)==4 && product.first==0);
            budget.sample(product,m,20000,100);
            assert(budget.partition(product)==4);
            Balance slow;
            slow.sample(product,m,10,100000);
            for (unsigned i=1;i<32;i++) assert(!slow.partition(product));
            assert(slow.partition(product)==4); // one periodic retry
            assert(!slow.partition(product));
            assert(!arrayProduct(d,w,x,y,20,gy+1,grid,product));
            y.base=a.data();
            assert(!arrayProduct(d,w,x,y,20,gy,grid,product));
        }
    }
    puts("PASS dense row suffix, strides, witness and measured-cost gate");
}

static void checkGraph() {
    using namespace elden::compute;
    PanelCommands<unsigned> batch;
    for (unsigned slots=0;slots<=5;slots++) {
        for (unsigned parts=0;parts<=5;parts++) {
            bool ok=batch.collect(slots,parts,[](unsigned j){return j+1;});
            assert(ok==(slots && slots<=4 && parts && slots%parts==0));
            assert(batch.count==(ok ? slots/parts : 0));
            for (unsigned j=0;j<batch.count;j++) assert(batch.items[j]==parts*(j+1));
        }
    }
    for (unsigned missing=0;missing<4;missing++) {
        assert(!batch.collect(4,1,[&](unsigned j){return j==missing ? 0 : j+1;}));
        assert(batch.count==0);
    }
    struct Node {
        bool commands=true,call=false,batchReady=false;
        unsigned packets=0;
        std::vector<int> waits,signals;
        Comparison comparison{};
        GraphNode graph;
    } nodes[29];
    struct Part {Node *segment;int recording;};
    std::vector<Part> parts;
    uint8_t bytes[512]{};
    for (size_t i=0;i<29;i++) {
        parts.push_back({nodes+i,0});
        if (!(i%2)) continue;
        auto &g=nodes[i].graph;
        g.linked=i>1;
        assert(g.add({bytes+8*i,8},true));
        assert(g.add({bytes+400,8},false)); // common input
    }
    nodes[1].packets=1;
    assert(nodes[3].graph.add({bytes+13,8},false)); // RAW, partial alias
    assert(nodes[5].graph.add({bytes+28,8},true)); // WAW
    assert(nodes[7].graph.add({bytes+402,4},true)); // WAR, also blocks readers
    nodes[9].packets=1;
    ComputeGraph graph(parts);
    assert(!graph.hasWork(1) && graph.hasWork(9));
    assert(graph.entries[9].gpu.size()==9 && graph.entries[9].gpu.back()==27);
    assert(graph.submitted(9)==9 && !graph.hasWork(9) && !graph.submitted(9));
    assert(graph.sent(27) && graph.sent(25) && !graph.sent(9));
    nodes[7].graph.regions.pop_back();
    assert(ComputeGraph(parts).entries[1].gpu.size()==10); // across a dependent chain
    nodes[4].signals.push_back(0);
    assert(!ComputeGraph(parts).hasWork(1));
    nodes[4].signals.clear();
    parts[5].recording=1;
    assert(!ComputeGraph(parts).hasWork(1));
    parts[5].recording=0;
    nodes[5].graph.linked=false;
    assert(!ComputeGraph(parts).hasWork(1));
    nodes[1].packets=nodes[9].packets=0;
    assert(ComputeGraph(parts).entries.empty());
    // Price two independent accelerator candidates into one GPU
    // prefix. No candidate may become both a companion and a root.
    parts.resize(8);
    for (unsigned j:{1u,3u,5u,7u}) {
        nodes[j].packets=1;
        auto &g=nodes[j].graph;
        g.regions.resize(2);
        g.linked=j!=1;
        g.gpuUs=30;
        g.slackUs=j==1 ? 70 : 110;
    }
    ComputeGraph priced(parts);
    assert((priced.entries[1].gpu==std::vector<size_t>{3,5}));
    assert(!priced.hasWork(3) && !priced.hasWork(5) && priced.entries[7].owner==SIZE_MAX);
    assert(!priced.sent(3)); // original nodes are kept until actual dispatch
    nodes[3].graph.add({bytes+8,8},false);
    assert(ComputeGraph(parts).entries[3].owner==SIZE_MAX);
    nodes[3].graph.regions.resize(2);
    nodes[3].packets=0;
    assert(ComputeGraph(parts).entries[1].gpu.size()==1);
    std::atomic<int> qualified{0};
    Product job{512,1024,1024,0,64,Format::Half,2,2048,nullptr,nullptr,nullptr,&qualified};
    Balance cost;
    cost.sample(job,1024,1600,1000);
    GraphNode estimate;
    estimate.measure(job,cost,1);
    assert(!estimate.gpuUs && !estimate.slackUs);
    qualified=1;
    estimate.measure(job,cost,1);
    assert(estimate.gpuUs==1600 && estimate.slackUs==700);
    // A slow, narrow verification dispatch must not inflate the
    // full GPU estimate or let an unprofitable split keep winning.
    job.halfOutput=true;
    cost.sample(job,group,2000,100);
    assert(cost.readCosts().gpu==1600 && cost.witnessUs==2000);
    assert(!cost.partition(job));
    // A compact GPU chain can travel together, past a consumer
    // of the root. A join that also needs that consumer stays put.
    {
        Node chain[8];
        std::vector<Part> p;
        for (size_t j=0;j<8;j++) {
            p.push_back({chain+j,0});
            if (!j) continue;
            auto &g=chain[j].graph;
            g.direct=g.linked=j>1;
            assert(g.add({bytes+16*j,16},true));
        }
        chain[1].packets=4;
        assert(chain[2].graph.add({bytes+20,4},false));
        assert(chain[4].graph.add({bytes+56,8},false));
        assert(chain[5].graph.add({bytes+64,16},false));
        assert(chain[5].graph.add({bytes+51,3},true));
        assert(chain[6].graph.add({bytes+40,4},false));
        assert(chain[6].graph.add({bytes+80,16},false));
        assert(chain[7].graph.add({bytes+101,8},false));
        ComputeGraph g(p);
        assert((g.entries[1].gpu==std::vector<size_t>{3,4,5}));
        assert(!g.sent(3) && !g.sent(4) && !g.sent(5)); // no successful submit
        assert(g.submitted(1)==3 && !g.submitted(1));
        assert(!g.sent(1) && !g.sent(2) && !g.sent(6) && !g.sent(7));
        chain[3].waits.push_back(1);
        assert(!ComputeGraph(p).hasWork(1));
        chain[3].waits.clear();
        chain[4].call=true;
        assert((ComputeGraph(p).entries[1].gpu==std::vector<size_t>{3}));
        chain[4].call=false;
        chain[3].graph.linked=false;
        assert(!ComputeGraph(p).hasWork(1));
        chain[3].graph.linked=true;
        p.resize(4);
        assert(!ComputeGraph(p).hasWork(1)); // retain recording completion
    }
    // Compare arbitrary overlapping subranges against serial order. Try
    // every combination of successful and declined roots. A late failure
    // puts the replay *after* its companions, the stricter ordering test.
    unsigned rng=7;
    auto random=[&] {rng=rng*1664525u+1013904223u;return rng>>16;};
    for (unsigned round=0;round<256;round++) {
        Node trial[18];
        std::vector<Part> p;
        for (unsigned i=0;i<12;i++) {
            const bool root=i%4==0;
            if (root) p.push_back({trial+p.size(),0}); // matrix setup
            Node &n=trial[p.size()];
            p.push_back({&n,0});
            n.graph.direct=!root;
            n.graph.linked=i>0;
            n.packets=root ? 2 : 0;
            if (root) {n.graph.gpuUs=1; n.graph.slackUs=random()%3;}
            assert(n.graph.add({bytes+random()%64,1+random()%8},true));
            assert(n.graph.add({bytes+random()%64,1+random()%8},false));
        }
        const ComputeGraph plan(p);
        for (unsigned mask=0;mask<8;mask++) {
            ComputeGraph run=plan;
            unsigned order[18]{},position=0,root=0;
            for (size_t j=0;j<p.size();j++) {
                if (p[j].segment->graph.regions.empty()) continue;
                bool accept=p[j].segment->packets && (mask & (1u<<root++));
                if (run.sent(j)) continue;
                if (accept && run.hasWork(j)) {
                    for (size_t k:run.entries[j].gpu) {
                        assert(!order[k] && !run.hasWork(k));
                        order[k]=++position;
                    }
                    assert(run.submitted(j)==run.entries[j].gpu.size());
                }
                assert(!order[j]);
                order[j]=++position;
            }
            assert(position==12);
            for (size_t j=0;j<p.size();j++) for (size_t k=0;k<j;k++)
                if (p[j].segment->graph.depends(p[k].segment->graph)) assert(order[k]<order[j]);
        }
    }
    GraphNode bad;
    assert(!bad.add({nullptr,20},true) && !bad.add({bytes,0},false));
    puts("PASS graph edges, nonadjacent moves, barriers and recordings");
}

static void checkStreams() {
    for (unsigned bands:{1u,2u,5u,17u,32u}) for (unsigned m:{96u,992u,1024u,1088u,4096u,5216u,12288u})
        for (unsigned k:{32u,768u,1024u,1056u,2752u,4096u,4224u,13120u}) {
            const StreamPlan plan{bands,m,k};
            if (!plan.valid()) {
                assert(plan.packets()>StreamPlan::maxPackets);
                continue;
            }
            std::vector<unsigned> visited(plan.packets());
            Wave prev{};
            for (unsigned i=0;i<plan.waves();i++) {
                Wave w=plan.at(i);
                assert(w.slots() && w.slots()<=ELDEN_QSLOTS && !(w.reuseInput && w.reuseWeights));
                assert(w.row<height*bands && w.row%height==0);
                if (w.inner) assert(!prev.final && prev.column==w.column && prev.row==w.row &&
                                    prev.inner+prev.parts*tile==w.inner);
                for (unsigned j=0;j<w.slots();j++) {
                    const auto config=PanelLimits::make(w,j,m,k,false);
                    const auto col=w.first(j)/tile,part=w.offset(j)/tile;
                    assert(config.first<m && config.offset<k && config.row==w.row);
                    assert(config.kt*32==std::min(tile,k-config.offset));
                    assert(config.nt==ceilDiv(std::min(tile,m-config.first),32));
                    assert(config.partial==(w.inner+w.parts*tile<k));
                    assert(config.gpu==(w.row ? 0 : group));
                    assert(w.reuseInput==!config.xt);
                    if (w.reuseInput || w.reuseWeights) {
                        assert(j<prev.slots() && w.offset(j)==prev.offset(j));
                        assert(w.reuseWeights ? w.first(j)==prev.first(j) : w.row==prev.row);
                    }
                    assert(!visited.at((w.row/height*plan.panels()+col)*plan.parts()+part)++);
                }
                prev=w;
            }
            assert(prev.final && std::count(visited.begin(),visited.end(),1u)==long(plan.packets()));
        }
    auto admit=[](unsigned n,unsigned m,unsigned k,bool serial) {
        const uint64_t nx=2ull*n*k,nw=2ull*m*k,ny=2ull*m*n;
        uint32_t bytes=uint32_t(ny);
        uint32_t d[]={m,n,k,1,2*k,2*k,2*m,2*m,0,0,bytes,bytes,0x3f800000,0,1,0,0,bytes,bytes,1,1,0,0,1,k};
        if (ny>UINT32_MAX || nw>UINT32_MAX || nx>UINT32_MAX) {
            Product p{};NativeGrid grid;
            return arrayProduct(d,{},{},{},ceilDiv(m,group),ceilDiv(n,32),grid,p);
        }
        std::vector<uint8_t> x(nx),w(nw),y(ny);
        NativeGrid grid;
        Product p{};
        if (!arrayProduct(d,{w.data(),nw},{x.data(),nx},{y.data(),ny},ceilDiv(m,group),ceilDiv(n,32),grid,p)) return false;
        Balance policy;
        if (!policy.partition(p,serial)) return false;
        assert(grid.axis==1 && p.splitRows() && p.stream().valid() && p.gpuRows()<n);
        assert(p.rowBase+height*p.bands==n && p.x==x.data()+p.rowBase*k*2ull && p.y==y.data()+p.rowBase*m*2ull);
        return true;
    };
    // A matrix can exceed the service budget: keep its leading rows
    // on GPU instead of rejecting the whole operation.
    Product tall{};
    tall.halfOutput=true;tall.rows=height;tall.rowBase=height*1024;
    tall.columns=5120;tall.depth=1056;
    assert(Balance{}.rowBands(tall,10)==StreamPlan::maxPackets/10);
    assert(admit(512,576,4704,true) && admit(1696,4704,1120,true) && admit(3680,576,640,true));
    assert(!admit(512,576,4704,false) && !admit(513,576,4704,true) && !admit(512,1027,4704,true));
    assert(!admit(65536,65536,32,true) && !admit(UINT32_MAX,128,UINT32_MAX-31,true));
    puts("PASS bounded streams, logical coverage, physical slot reuse, depth carry, descriptor overflow");
}

int main() {
    checkWeightMemo();
    checkQueuePolicy();
    checkGraph();
    checkArrayProduct();
    checkArrayRows();
    checkStreams();
    checkPlanes();
    checkVector();
    timing();
    checkExchange();
    verify(true,512,3072,1024,4);
    verify(true,481,1963,1792,4);
    verify(false,431,1859,896,2);
    for(unsigned n:{1024u,1536u,2048u}) checkStripe(n);
    for(unsigned selector=0;selector<32;++selector) {
        if (selector<10 || selector>15) {
            assert(!eldenPanelSide(selector));
            continue;
        }
        unsigned side=1024+512*((selector-10)/2);
        assert(eldenPanelSide(selector)==side);
        assert(eldenOutputBytes(selector)==side*side);
        assert(eldenInputBytes(selector)==side*side*(selector%2?1:3));
        assert(eldenWeightKey(selector)==(selector&~1u));
        assert(eldenUsesWeights(selector)==bool(selector%2));
    }
}
