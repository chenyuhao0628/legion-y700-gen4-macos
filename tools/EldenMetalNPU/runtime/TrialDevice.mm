// SPDX-License-Identifier: BSD-2-Clause-Patent
// Test process only. Select an isolated build of our driver for the system
// accelerator. No changes to the application's Metal pipelines or buffers.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
@interface NSObject(TrialDriver)
- (id)initWithAcceleratorPort:(io_service_t)port;
@end
static id<MTLDevice> trialDevice(void) NS_RETURNS_RETAINED;
static id<MTLDevice> trialDevice(void) {
    static id<MTLDevice> device;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (!dlopen("./trialdriver",RTLD_LOCAL | RTLD_NOW)) {
            fprintf(stderr,"trial driver: %s\n",dlerror());
            return;
        }
        Class entry=NSClassFromString(@"ExperimentTurnipMetalDevice");
        auto port=IOServiceGetMatchingService(kIOMainPortDefault,IOServiceMatching("AGXAccelerator"));
        if (!port) return;
        device=[[entry alloc] initWithAcceleratorPort:port];
        IOObjectRelease(port);
        fprintf(stderr,"TEST Metal driver: %s %s\n",NSStringFromClass([device class]).UTF8String,device.name.UTF8String);
    });
    return device;
}
__attribute__((used,section("__DATA,__interpose")))
static const struct { const void *alternate, *original; } driverChoice = {
    (const void *)trialDevice,(const void *)MTLCreateSystemDefaultDevice
};

// Core ML can enumerate devices rather than open the default. Both paths
// must see the same physical adapter and the same test driver.
static NSArray<id<MTLDevice>> *trialDevices(void) NS_RETURNS_RETAINED;
static NSArray<id<MTLDevice>> *trialDevices(void) {
    id<MTLDevice> device=trialDevice();
    return device ? @[device] : @[];
}
__attribute__((used,section("__DATA,__interpose")))
static const struct { const void *alternate, *original; } driverListChoice = {
    (const void *)trialDevices,(const void *)MTLCopyAllDevices
};
