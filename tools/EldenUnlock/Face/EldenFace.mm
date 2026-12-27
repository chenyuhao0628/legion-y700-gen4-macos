// SPDX-License-Identifier: BSD-2-Clause-Patent
// Short-lived, offline camera worker. No files, IPC service, saved images or user secrets.
// stdin: 128-float reference for matching. stdout: 128-float reference on enrollment only.
#import "CameraClient.h"
#include "onnxruntime_c_api.h"
#include "FaceCapture.h"
#include <array>
#include <future>
#include <memory>
#include <vector>
#include <cmath>
#include <cstdlib>
#include <algorithm>
#include <unistd.h>
#include <sys/resource.h>
#include <mach-o/dyld.h>
#include <sys/stat.h>

using Vec=std::vector<float>;
using Feature=std::array<float,128>;
struct FacePoint { double x,y; };
struct Face { FacePoint pt[5]; float score; };
static const OrtApi *api;
static OrtEnv *env;
static OrtMemoryInfo *memory;
static void check(OrtStatus *err) {
    if (err) {api->ReleaseStatus(err); _exit(20);}
}
struct Network {
    OrtSession *session=nullptr;
    int size;
    Network(const char *model,int s):size(s) {
        OrtSessionOptions *opts=nullptr;
        check(api->CreateSessionOptions(&opts));
        check(api->SetIntraOpNumThreads(opts,2));
        check(api->SetInterOpNumThreads(opts,1));
        check(api->CreateSession(env,model,opts,&session));
        api->ReleaseSessionOptions(opts);
    }
    std::vector<Vec> run(Vec &input) {
        const char *name=size==112?"data":"input";
        const char *keys[]={"cls_8","cls_16","cls_32","obj_8","obj_16","obj_32","bbox_8","bbox_16","bbox_32","kps_8","kps_16","kps_32"};
        if (size==112) keys[0]="fc1";
        const int n=size==112?1:12;
        OrtValue *x=nullptr,*out[12]={};
        int64_t shape[]={1,3,size,size};
        check(api->CreateTensorWithDataAsOrtValue(memory,input.data(),input.size()*sizeof(float),shape,4,ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,&x));
        check(api->Run(session,nullptr,&name,&x,1,keys,n,out));
        std::vector<Vec> v;
        for(int i=0;i<n;i++){
            OrtTensorTypeAndShapeInfo *info=nullptr;
            check(api->GetTensorTypeAndShape(out[i],&info));
            size_t len=0;
            check(api->GetTensorShapeElementCount(info,&len));
            int side=80>>(i%3);
            if(len!=(size_t)(n==1?128:side*side*(i<6?1:i<9?4:10))) _exit(20);
            float *p=nullptr;
            check(api->GetTensorMutableData(out[i],(void**)&p));
            v.emplace_back(p,p+len);
            api->ReleaseTensorTypeAndShapeInfo(info);
            api->ReleaseValue(out[i]);
        }
        api->ReleaseValue(x);
        return v;
    }
};
static double dot(const Feature&a,const Feature&b){
    double v=0;for(int i=0;i<128;i++)v+=a[i]*b[i]; return v;
}
static bool normalize(Feature &v){
    double len=sqrt(dot(v,v)); if(!(len>1e-5 && std::isfinite(len))) return false;
    for(auto &x:v)x/=len;return true;
}
// YuNet, BGR with symmetric black padding. One clear face, reject independent detections.
static int detect(Network &net,Vec &img,Face& f){
    auto v=net.run(img);
    std::vector<Face> candidates;
    for(int i=0;i<3;i++){
        const int stride=8<<i, side=640/stride;
        for(int j=0;j<side*side;j++){
            float score=sqrtf(std::clamp(v[i][j],0.f,1.f)*std::clamp(v[i+3][j],0.f,1.f));
            if(!(score>0.80))continue;
            Face a{};a.score=score;
            for(int k=0;k<5;k++)a.pt[k]={(j%side+v[i+9][10*j+k*2])*double(stride),(j/side+v[i+9][10*j+k*2+1])*double(stride)};
            candidates.push_back(a);
            if(score>f.score)f=a;
        }
    }
    if(f.score<0.88)return 0;
    double eyes=hypot(f.pt[1].x-f.pt[0].x,f.pt[1].y-f.pt[0].y);
    for(auto &a:candidates)if(hypot(a.pt[2].x-f.pt[2].x,a.pt[2].y-f.pt[2].y)>eyes*0.8)return -1;
    if(eyes<39 || eyes>230 || f.pt[1].x-f.pt[0].x<eyes*.78 || f.pt[2].y<f.pt[0].y)return 0;
    return 1;
}
// Similarity fit of the five landmarks to the SFace 112x112 reference.
static bool embed(Network &net,const Vec &img,Face f,Feature &feature,double& yaw){
    const FacePoint ref[5]={{38.2946,51.6963},{73.5318,51.5014},{56.0252,71.7366},{41.5493,92.3655},{70.7299,92.2041}};
    double u=0,v=0,x=0,y=0;
    for(int i=0;i<5;i++){u+=ref[i].x/5;v+=ref[i].y/5;x+=f.pt[i].x/5;y+=f.pt[i].y/5;}
    double a=0,b=0,d=0;
    for(int i=0;i<5;i++){
        double s=ref[i].x-u,t=ref[i].y-v;
        a+=s*(f.pt[i].x-x)+t*(f.pt[i].y-y);
        b+=s*(f.pt[i].y-y)-t*(f.pt[i].x-x);
        d+=s*s+t*t;
    }
    a/=d;b/=d;
    if(!std::isfinite(a+b+x+y)) return false;
    double dx=f.pt[1].x-f.pt[0].x,dy=f.pt[1].y-f.pt[0].y;
    yaw=((f.pt[2].x-f.pt[0].x)*dx+(f.pt[2].y-f.pt[0].y)*dy)/(dx*dx+dy*dy)-0.5;
    if(!std::isfinite(yaw)||fabs(yaw)>0.42)return false;
    Vec aligned(112*112*3);
    for(int j=0;j<112;j++)for(int i=0;i<112;i++){
        double sx=x+a*(i-u)-b*(j-v),sy=y+b*(i-u)+a*(j-v);
        if(sx<0 || sy<0 || sx>=639 || sy>=639) continue;
        int px=int(sx),py=int(sy);
        double rx=sx-px,ry=sy-py;
        for(int k=0;k<3;k++){
            const float *p=img.data()+(2-k)*640*640+py*640+px;
            aligned[k*112*112+j*112+i]=(1-ry)*((1-rx)*p[0]+rx*p[1])+ry*((1-rx)*p[640]+rx*p[641]);
        }
    }
    auto output=net.run(aligned);
    std::copy_n(output[0].begin(),128,feature.begin());
    return normalize(feature);
}
static Vec makeImage(CGImageRef cg, int turn) {
    std::vector<uint8_t> rgb(640*640*4);
    CGColorSpaceRef cs=CGColorSpaceCreateDeviceRGB();
    auto ctx=CGBitmapContextCreate(rgb.data(),640,640,8,640*4,cs,kCGImageAlphaNoneSkipLast|kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if(!ctx)_exit(20);
    CGContextTranslateCTM(ctx,320,320);
    CGContextRotateCTM(ctx,turn*M_PI_2);
    double w=CGImageGetWidth(cg),h=CGImageGetHeight(cg),scale=640/std::max(w,h);
    CGContextDrawImage(ctx,CGRectMake(-w*scale/2,-h*scale/2,w*scale,h*scale),cg);
    CGContextRelease(ctx);
    Vec out(640*640*3);
    for(int i=0;i<640*640;i++)for(int k=0;k<3;k++)out[k*640*640+i]=rgb[i*4+2-k];
    return out;
}
struct Models {
    Network detector{"yunet.onnx",640};
    Network recognizer{"sface.onnx",112};
};

struct CameraFrame {
    NSBitmapImageRep *image;
    kern_return_t error;
};

static int runCamera(bool enroll,Feature reference){
    // The worker already has a validated request. Hide model initialization
    // behind camera startup without keeping the camera or models resident.
    auto loading=std::async(std::launch::async, [] {
        return std::make_unique<Models>();
    });
    CameraClient *cam=[CameraClient new];
    if(![cam open])return 21;
    [cam loadCalibrationForSensor:kSm8750CameraFront];
    if(![cam start:kSm8750CameraFront]){[cam close];return 21;}
    auto readFrame=[cam]() -> CameraFrame {
        @autoreleasepool {
            NSBitmapImageRep *image=[cam frame];
            return {image,cam.lastError};
        }
    };
    std::future<CameraFrame> next;
    @try {
        std::unique_ptr<Models> models;
        int turn=-1,seen=0,frames=0,misses=0;
        double lo=1,hi=-1;
        Feature anchor{},sum{};
        const double end=NSProcessInfo.processInfo.systemUptime+8.0;
        while(NSProcessInfo.processInfo.systemUptime<end)@autoreleasepool {
            auto frame=next.valid()?next.get():readFrame();
            if(!frame.image){if(frame.error==kIOReturnTimeout)continue;return 21;}
            if(++frames<=3)continue;
            CGImageRef cg=frame.image.CGImage;
            if(!cg)continue;
            // CameraClient returns an independent image copy. Keep at most one
            // read in flight and never queue a read beyond the final match.
            if(!enroll && seen<3)next=std::async(std::launch::async,readFrame);
            if(!models)models=loading.get();
            int angle=turn<0?(frames-4)%4:turn;
            Vec input;
            Face f{};
            int result=0;
            // Probe orientation on the first usable frame. Rotations of that
            // frame can only select an angle, never count as multiple matches.
            const int probes=(!enroll && frames==4)?4:1;
            for(int i=0;i<probes;i++){
                if(i)angle=(angle+1)%4;
                input=makeImage(cg,angle);
                f={};
                result=detect(models->detector,input,f);
                if(result!=0)break;
            }
            if(result<0)return 23;
            if(!result) {
                if(++misses>3){turn=-1;seen=0;sum={};lo=1;hi=-1;}
                continue;
            }
            misses=0;turn=angle;
            Feature vec{};
            double yaw=0;
            if(!embed(models->recognizer,input,f,vec,yaw))continue;
            if(!enroll && !(dot(vec,reference)>=0.56))return 24;
            if(!seen){if(fabs(yaw)>0.17)continue;anchor=vec;}
            if(!(dot(vec,anchor)>=0.56))return 24;
            for(int i=0;i<128;i++)sum[i]+=vec[i];
            seen++;lo=std::min(lo,yaw);hi=std::max(hi,yaw);
            // Motion cue only. A 2D camera cannot establish depth or resist video replay.
            if(captureComplete(enroll,seen,hi-lo)){
                if(!normalize(sum))return 24;
                if(enroll && fwrite(sum.data(),sizeof(sum),1,stdout)!=1)return 20;
                return 0;
            }
            // CameraClient.frame waits for a separate live frame on each call.
            // Only enrollment needs extra spacing to observe a head turn.
            if(enroll)usleep(80000);
        }
        return enroll && seen ? 25 : 22;
    } @finally {
        if(next.valid())next.wait();
        [cam close];
    }
}
int main(int argc,char**argv) { @autoreleasepool {
    struct rlimit core={0,0};setrlimit(RLIMIT_CORE,&core);
    if(argc!=2)return 20;
    char path[PATH_MAX];uint32_t size=sizeof(path);
    if(_NSGetExecutablePath(path,&size)!=0)return 20;
    char *p=strrchr(path,'/');if(!p)return 20;*p=0;if(chdir(path)!=0)return 20;
    api=OrtGetApiBase()->GetApi(ORT_API_VERSION); if(!api)return 20;
    check(api->CreateEnv(ORT_LOGGING_LEVEL_ERROR,"EldenFace",&env));
    check(api->CreateCpuMemoryInfo(OrtArenaAllocator,OrtMemTypeDefault,&memory));
    if(!strcmp(argv[1],"--self-test")){
        Models models;
        Vec blank(640*640*3);Face f={};if(detect(models.detector,blank,f)!=0)return 20;
        Vec data(112*112*3);auto v=models.recognizer.run(data);return v[0].size()==128?0:20;
    }
    if(geteuid()!=0)return 20;
    bool enroll=!strcmp(argv[1],"--enroll");
    Feature ref{};
    if(!enroll && (strcmp(argv[1],"--match")||fread(ref.data(),sizeof(ref),1,stdin)!=1||!normalize(ref)))return 20;
    return runCamera(enroll,ref);
}}
