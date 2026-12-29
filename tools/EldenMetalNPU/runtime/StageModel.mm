// SPDX-License-Identifier: BSD-2-Clause-Patent
// Process-local staging for opt-in immutable MLProgram packages. A model
// is checked out exclusively while executing. No global MLModel hooks.
#import <CoreML/CoreML.h>
#import <Foundation/Foundation.h>
#include <chrono>
#include <mach/mach.h>
#include <sys/sysctl.h>

namespace {
using Clock=std::chrono::steady_clock;
using Time=Clock::time_point;
long long us(Time a,Time b) {
    return std::chrono::duration_cast<std::chrono::microseconds>(b-a).count();
}
constexpr uint64_t MiB=1ull<<20;
NSUInteger gpuWired() {
    char text[16384]={};
    size_t n=sizeof text-1;
    unsigned long long used=0;
    if (!sysctlbyname("machdep.sm8750_gpu_memory",text,&n,nullptr,0) &&
        sscanf(text,"wired %llu MiB",&used)==1) return used*MiB;
    return 0;
}
NSUInteger footprint(bool resident=false) {
    task_vm_info_data_t info={};
    mach_msg_type_number_t count=TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(),TASK_VM_INFO,(task_info_t)&info,&count)!=KERN_SUCCESS)
        return 0;
    return resident ? info.resident_size : info.phys_footprint;
}
void busy(const char *mark,NSURL *url) {
    char text[2048]={};
    size_t n=sizeof text-1;
    if (!sysctlbyname("machdep.sm8750_gpu_busy",text,&n,nullptr,0)) {
        text[strcspn(text,"\n")]=0;
        fprintf(stderr,"GPU %.12s %s %s\n",url.lastPathComponent.UTF8String,mark,text);
    }
}
NSURL *stageURL(NSString *root,NSString *key) {
    NSCharacterSet *invalid=[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"].invertedSet;
    if (![key isKindOfClass:NSString.class] || key.length!=64 ||
        [key rangeOfCharacterFromSet:invalid].location!=NSNotFound || !root.isAbsolutePath) return nil;
    return [[NSURL fileURLWithPath:root isDirectory:YES] URLByAppendingPathComponent:
        [key stringByAppendingPathExtension:@"mlmodelc"] isDirectory:YES];
}
MLModel *loadModel(NSURL *url,NSError **error) {
    MLModelConfiguration *config=[MLModelConfiguration new];
    config.computeUnits=MLComputeUnitsCPUAndGPU;
    return [MLModel modelWithContentsOfURL:url configuration:config error:error];
}
// The package is immutable for the lifetime of the model. The view owns
// its mapping, so an asynchronous consumer cannot outlive the file bytes.
// Only read operands can become internal parameters in the offline pass.
static id<MLFeatureProvider> extended(NSURL *url,MLModel *model,id<MLFeatureProvider> input,NSError **error) {
    NSURL *index=[url URLByAppendingPathComponent:@"external.json"];
    if (![NSFileManager.defaultManager fileExistsAtPath:index.path]) return input;
    NSData *data=[NSData dataWithContentsOfURL:index options:0 error:error];
    if (!data) return nil;
    NSDictionary *fields=[NSJSONSerialization JSONObjectWithData:data options:0 error:error];
    if (![fields isKindOfClass:NSDictionary.class]) return nil;
    NSURL *weights=[url URLByAppendingPathComponent:@"weights/weight.bin"];
    NSData *mapping=[NSData dataWithContentsOfURL:weights options:NSDataReadingMappedAlways error:error];
    if (!mapping) return nil;
    NSMutableDictionary *values=[NSMutableDictionary dictionary];
    for (NSString *key in input.featureNames) {
        id v=[input featureValueForName:key];
        if (v) values[key]=v;
    }
    for (NSString *key in fields) {
        MLMultiArrayConstraint *arg=model.modelDescription.inputDescriptionsByName[key].multiArrayConstraint;
        if (values[key] || !arg || arg.dataType!=MLMultiArrayDataTypeFloat16 ||
            ![fields[key] isKindOfClass:NSNumber.class]) return nil;
        NSUInteger offset=[fields[key] unsignedIntegerValue];
        if (offset%2 || offset>=mapping.length) return nil;
        NSMutableArray *strides=[NSMutableArray array];
        NSUInteger items=1;
        for (NSNumber *size in arg.shape.reverseObjectEnumerator) {
            if (size.longLongValue<=0 || size.unsignedIntegerValue>(mapping.length-offset)/2/items) return nil;
            [strides insertObject:@(items) atIndex:0];
            items*=size.unsignedIntegerValue;
        }
        void *base=(void *)((const uint8_t *)mapping.bytes+offset);
        MLMultiArray *a=[[MLMultiArray alloc] initWithDataPointer:base shape:arg.shape
            dataType:arg.dataType strides:strides deallocator:^(void *){(void)mapping;} error:error];
        if (!a) return nil;
        values[key]=[MLFeatureValue featureValueWithMultiArray:a];
    }
    return [[MLDictionaryFeatureProvider alloc] initWithDictionary:values error:error];
}
} // namespace

@interface EldenStageEntry : NSObject
@property(nonatomic,strong) MLModel *model;
@property(nonatomic) NSUInteger cost;
@property(nonatomic) long long savedUS;
@property(nonatomic) BOOL prefetched;
@end
@implementation EldenStageEntry
@end

// Only the serial loader touches idle entries. Never retain features, or
// hold a lock during prediction. One speculative slot, disjoint from hot
// entries, prevents a sequential scan from evicting the entire previous pass.
@interface EldenStagePool : NSObject
@property(nonatomic,readonly) dispatch_queue_t loader;
@property(nonatomic,readonly) NSUInteger budget;
@end
@implementation EldenStagePool {
    NSMutableDictionary<NSURL *,EldenStageEntry *> *_idle;
    NSURL *_ahead;
    dispatch_group_t _pending;
    NSUInteger _generation;
    dispatch_source_t _pressure;
    BOOL _paused;
}
+ (instancetype)shared {
    static EldenStagePool *pool;
    static dispatch_once_t once;
    dispatch_once(&once,^{pool=[EldenStagePool new];});
    return pool;
}
- (instancetype)init {
    if (!(self=[super init])) return nil;
    _loader=dispatch_queue_create("EldenProgramStage.loader",DISPATCH_QUEUE_SERIAL);
    _idle=[NSMutableDictionary dictionary];
    NSProcessInfo *info=NSProcessInfo.processInfo;
    if (![info.environment[@"ELDEN_STAGE_COLD"] boolValue])
        _budget=MIN(1536*MiB, info.physicalMemory/7);
    _pressure=dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE,0,
        DISPATCH_MEMORYPRESSURE_NORMAL|DISPATCH_MEMORYPRESSURE_WARN|DISPATCH_MEMORYPRESSURE_CRITICAL,_loader);
    if (_pressure) {
        dispatch_source_set_event_handler(_pressure,^{
            self->_paused=(dispatch_source_get_data(self->_pressure)&
                (DISPATCH_MEMORYPRESSURE_WARN|DISPATCH_MEMORYPRESSURE_CRITICAL))!=0;
            if (self->_paused) [self clear];
        });
        dispatch_resume(_pressure);
    } else _budget=0;
    return self;
}
- (void)clear {
    [_idle removeAllObjects];
    _ahead=nil;
    ++_generation; // discard any loader result that predates the trim
}
- (NSUInteger)bytes {
    NSUInteger used=0;
    for (NSURL *key in _idle)
        if (![key isEqual:_ahead]) used+=_idle[key].cost;
    return used;
}
- (NSUInteger)aheadBytes {
    return _ahead ? _idle[_ahead].cost : 0;
}
- (const char *)denial:(NSUInteger)extra {
    if (_paused) return "pressure";
    if (!_budget) return "disabled";
    if (extra>_budget) return "size";
    // Leave most of physical RAM to the allocator and unrelated workloads.
    const NSUInteger limit=NSProcessInfo.processInfo.physicalMemory/3;
    // Include multiply mapped file-backed pages that are not charged to
    // phys_footprint. Refuse speculative work if accounting is unavailable.
    const NSUInteger rss=footprint(true),phys=footprint();
    if (!rss || !phys) return "accounting";
    if (rss+extra>=limit*3/4) return "rss";
    if (phys+extra>=limit) return "footprint";
    if (gpuWired()+extra>=limit) return "wired";
    return nullptr;
}
- (EldenStageEntry *)acquire:(NSURL *)url {
    __block dispatch_group_t pending=nil;
    __block EldenStageEntry *result=nil;
    dispatch_sync(_loader,^{
        if ([url isEqual:self->_ahead]) pending=self->_pending;
        if (!pending) result=[self take:url];
    });
    // A previous stage can finish and free its scratch while loading is
    // in progress. Only the corresponding consumer waits for this model.
    if (pending) {
        dispatch_group_wait(pending,DISPATCH_TIME_FOREVER);
        dispatch_sync(_loader,^{result=[self take:url];});
    }
    return result;
}
- (EldenStageEntry *)take:(NSURL *)url {
    if ([self denial:0]) [self clear];
    EldenStageEntry *e=_idle[url];
    [_idle removeObjectForKey:url];
    if ([_ahead isEqual:url]) _ahead=nil;
    return e;
}
- (void)prefetch:(NSURL *)url bytes:(NSUInteger)bytes {
    if (!url || !bytes || bytes>MIN(512*MiB,_budget/2)) return;
    dispatch_async(_loader,^{
        if (self->_idle[url] || self->_ahead || self->_pending || [self denial:bytes]) return;
        self->_ahead=url;
        self->_pending=dispatch_group_create();
        NSUInteger ticket=self->_generation;
        dispatch_group_async(self->_pending,dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
            @autoreleasepool {
                Time start=Clock::now();
                MLModel *model=nil;
                @autoreleasepool {
                    model=loadModel(url,nil);
                }
                long long elapsed=us(start,Clock::now());
                dispatch_sync(self->_loader,^{
                    self->_pending=nil;
                    const char *reason=self->_generation!=ticket ? "trim" :
                        !model ? "load" : [self denial:0];
                    if (reason) {
                        self->_ahead=nil;
                        fprintf(stderr,"PREFETCH %.12s rejected=%s load_us=%lld\n",
                            url.lastPathComponent.UTF8String,reason,elapsed);
                        return;
                    }
                    EldenStageEntry *e=[EldenStageEntry new];
                    e.model=model;
                    e.prefetched=YES;
                    // Concurrent prediction can fault in a whole graph while
                    // this single successor loads. Its process-wide RSS delta
                    // cannot be attributed to the successor. Reserve its known
                    // weights here; check global pressure at load and checkout
                    // and charge observed cost after its own first prediction.
                    e.cost=bytes;
                    e.savedUS=elapsed;
                    self->_idle[url]=e;
                });
            }
        });
    });
}
- (void)forget:(NSURL *)url {
    if (!url) return;
    dispatch_async(_loader,^{
        if ([self->_ahead isEqual:url]) {
            self->_ahead=nil;
            ++self->_generation;
        }
        [self->_idle removeObjectForKey:url];
    });
}
- (const char *)keep:(EldenStageEntry *)entry url:(NSURL *)url {
    if (const char *reason=[self denial:0]) { [self clear]; return reason; }
    if (!entry.cost || entry.cost>_budget) return "size";
    if (_idle[url] || [_ahead isEqual:url]) return "duplicate";
    // Retain the highest observed loading time per byte. Keep the next
    // stage reserved, without repeatedly cycling through all hot entries.
    while ([self bytes]+entry.cost>_budget) {
        NSURL *victim=nil;
        double value=double(entry.savedUS)/entry.cost;
        for (NSURL *key in _idle) {
            if ([key isEqual:_ahead]) continue;
            EldenStageEntry *candidate=_idle[key];
            double score=double(candidate.savedUS)/candidate.cost;
            if (score<value) {victim=key;value=score;}
        }
        if (!victim) return "value";
        [_idle removeObjectForKey:victim];
    }
    entry.prefetched=NO;
    _idle[url]=entry;
    return "kept";
}
@end

@interface EldenProgramStage : NSObject<MLCustomModel>
@end
@implementation EldenProgramStage {
    NSURL *_url,*_next;
    NSUInteger _cost,_nextBytes;
    MLModelDescription *_interface;
}
- (instancetype)initWithModelDescription:(MLModelDescription *)description
                    parameterDictionary:(NSDictionary<NSString *, id> *)parameters
                                  error:(NSError **)error {
    if (!(self=[super init])) return nil;
    NSString *root=NSProcessInfo.processInfo.environment[@"ELDEN_STAGE_DIRECTORY"];
    _url=stageURL(root,parameters[@"stage"]);
    _next=stageURL(root,parameters[@"next"]);
    if (!_url || (parameters[@"next"] && !_next)) {
        if (error) *error=[NSError errorWithDomain:@"EldenProgramStage" code:1 userInfo:nil];
        return nil;
    }
    NSNumber *weight=parameters[@"weightBytes"], *next=parameters[@"nextBytes"];
    if ([weight isKindOfClass:NSNumber.class] && weight.longLongValue>0) _cost=weight.unsignedIntegerValue;
    if ([next isKindOfClass:NSNumber.class] && next.longLongValue>0) _nextBytes=next.unsignedIntegerValue;
    _interface=description;
    return self;
}
- (void)dealloc {
    // Drop idle compiled resources before a later independent graph runs.
    [EldenStagePool.shared forget:_url];
}
- (id<MLFeatureProvider>)predictionFromFeatures:(id<MLFeatureProvider>)input
                                      options:(MLPredictionOptions *)options error:(NSError **)error {
    NSMutableDictionary *retained=[NSMutableDictionary dictionary];
    NSError *failure=nil;
    EldenStagePool *pool=EldenStagePool.shared;
    Time start=Clock::now(),acquired,ready,done,copied;
    NSUInteger wired=gpuWired(),mem=footprint(),rss=footprint(true);
    __block NSUInteger held=0,ahead=0;
    __block const char *reason="failed";
    NSUInteger cost=0;
    int hit=0;
    long long load=0;
    busy("begin",_url);
    @autoreleasepool {
        EldenStageEntry *entry=[pool acquire:_url];
        acquired=Clock::now();
        BOOL ok=NO;
        // Charge only after draining the compiler and prediction scratch.
        // Keep the model and detached outputs alive across that boundary.
        @autoreleasepool {
            if (entry) hit=entry.prefetched ? 2 : 1;
            else {
                entry=[EldenStageEntry new];
                entry.model=loadModel(_url,&failure);
                entry.savedUS=us(acquired,Clock::now());
            }
            load=entry.savedUS;
            ready=Clock::now();
            if (entry.model) [pool prefetch:_next bytes:_nextBytes];
            id<MLFeatureProvider> inData=entry.model ? extended(_url,entry.model,input,&failure) : nil;
            id<MLFeatureProvider> result=inData ? [entry.model predictionFromFeatures:inData options:options error:&failure] : nil;
            done=Clock::now();
            if (result) {
                for (NSString *key in _interface.outputDescriptionsByName) {
                    MLMultiArray *source=[result featureValueForName:key].multiArrayValue;
                    if (!source) break;
                    MLMultiArray *copy=[[MLMultiArray alloc] initWithShape:source.shape dataType:source.dataType error:&failure];
                    if (!copy) break;
                    [source transferToMultiArray:copy];
                    retained[key]=copy;
                }
            }
            copied=Clock::now();
            ok=!failure && result && retained.count==_interface.outputDescriptionsByName.count;
        }
        NSUInteger endWired=gpuWired(),endMem=footprint(),endRSS=footprint(true);
        if (_cost && endRSS>rss) entry.cost=MAX(entry.cost,endRSS-rss);
        if (_cost) entry.cost=MAX(MAX(entry.cost,_cost),
            MAX(endWired> wired ? endWired-wired : 0,endMem>mem ? endMem-mem : 0));
        cost=entry.cost;
        dispatch_sync(pool.loader,^{
            if (ok) reason=[pool keep:entry url:self->_url]; else [pool clear];
            held=[pool bytes];
            ahead=[pool aheadBytes];
        });
    }
    Time released=Clock::now();
    busy("end",_url);
    fprintf(stderr,"STAGE %.12s outputs=%zu hit=%d wait_us=%lld load_us=%lld original_load_us=%lld "
        "exec_us=%lld copy_us=%lld release_us=%lld resident_mib=%zu ahead_mib=%zu wired_mib=%zu footprint_mib=%zu rss_mib=%zu "
        "cost_mib=%zu budget_mib=%zu admission=%s\n",
        _url.lastPathComponent.UTF8String,retained.count,hit,us(start,acquired),us(acquired,ready),load,
        us(ready,done),us(done,copied),us(copied,released),size_t(held/MiB),size_t(ahead/MiB),
        size_t(gpuWired()/MiB),size_t(footprint()/MiB),size_t(footprint(true)/MiB),
        size_t(cost/MiB),size_t(pool.budget/MiB),reason);
    if (failure || retained.count!=_interface.outputDescriptionsByName.count) {
        if (error) *error=failure ?: [NSError errorWithDomain:@"EldenProgramStage" code:2 userInfo:nil];
        return nil;
    }
    return [[MLDictionaryFeatureProvider alloc] initWithDictionary:retained error:error];
}
@end
