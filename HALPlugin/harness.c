// Loads LSOutput.driver in-process and exercises its AudioServerPlugInDriverInterface with a fake
// host, so the plug-in can be checked before it is installed into coreaudiod.
// Build: clang -O1 -o harness harness.c -framework CoreAudio -framework CoreFoundation
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <dlfcn.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <dispatch/dispatch.h>

static int gFail = 0;
#define CHECK(c, ...) do { if(!(c)) { printf("FAIL: " __VA_ARGS__); printf("\n"); gFail++; } else { printf("ok: " __VA_ARGS__); printf("\n"); } } while(0)

static _Atomic UInt64 gRequestedChange = 0;
static atomic_int gInSetProp = 0;
static _Atomic uintptr_t gSetPropThread = 0;
static atomic_int gSyncPropChangedCount = 0;
static atomic_int gLatencyNotified = 0;
static OSStatus H_PropertiesChanged(AudioServerPlugInHostRef h, AudioObjectID o, UInt32 n, const AudioObjectPropertyAddress* a) {
    pthread_t expected = (pthread_t)atomic_load(&gSetPropThread);
    if(atomic_load(&gInSetProp) && expected != NULL && pthread_equal(pthread_self(), expected)) atomic_fetch_add(&gSyncPropChangedCount, 1);
    for(UInt32 i = 0; i < n && a != NULL; i++) {
        if(a[i].mSelector == kAudioDevicePropertyLatency) atomic_fetch_add(&gLatencyNotified, 1);
    }
    return 0;
}
static OSStatus H_Copy(AudioServerPlugInHostRef h, CFStringRef k, CFPropertyListRef* d) { *d = NULL; return 0; }
static OSStatus H_Write(AudioServerPlugInHostRef h, CFStringRef k, CFPropertyListRef d) { return 0; }
static OSStatus H_Delete(AudioServerPlugInHostRef h, CFStringRef k) { return 0; }
static _Atomic UInt64 gReqLog[4096];
static _Atomic int gReqLogN = 0;
static _Atomic int gReqLogRes = 0;
static OSStatus H_Request(AudioServerPlugInHostRef h, AudioObjectID d, UInt64 action, void* info) { atomic_store(&gRequestedChange, action); int i = atomic_fetch_add(&gReqLogRes, 1); if(i < 4096) atomic_store(&gReqLog[i], action); atomic_fetch_add(&gReqLogN, 1); return 0; }
static AudioServerPlugInHostInterface gHost = { H_PropertiesChanged, H_Copy, H_Write, H_Delete, H_Request };

enum { kDev = 3, kIn = 4, kOut = 8 };

static double gTicksPerSec;

int main(int argc, char** argv)
{
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    gTicksPerSec = 1e9 * tb.denom / tb.numer;
    const char* path = argc > 1 ? argv[1] : "LSOutput.driver";
    char exe[1024]; snprintf(exe, sizeof exe, "%s/Contents/MacOS/LSOutput", path);
    void* lib = dlopen(exe, RTLD_NOW | RTLD_LOCAL);
    CHECK(lib != NULL, "bundle loads (%s)", lib ? "" : dlerror());
    if(!lib) return 1;
    void* (*factory)(CFAllocatorRef, CFUUIDRef) = dlsym(lib, "LSOutput_Create");
    CHECK(factory != NULL, "factory LSOutput_Create found");
    AudioServerPlugInDriverRef drv = factory(NULL, kAudioServerPlugInTypeUUID);
    CHECK(drv != NULL, "driver ref");
    AudioServerPlugInDriverInterface* I = *drv;
    CHECK(I->Initialize(drv, NULL) != 0, "#90 Initialize(NULL host) refused");
    CHECK(I->Initialize(drv, &gHost) == 0, "Initialize");

    // ---- #90 regression: OwnedObjects, ResourceBundle 4-vs-8 byte size check, BoxUID outDataSize, NULL guards
    {
        enum { kBox = 2 };
        AudioObjectPropertyAddress oa = { kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        AudioObjectID owned[2] = { 0xDEAD, 0xBEEF }; UInt32 osz = sizeof owned;
        CHECK(I->GetPropertyData(drv, kAudioObjectPlugInObject, 0, &oa, 0, NULL, osz, &osz, owned) == 0
              && osz == 2 * sizeof(AudioObjectID) && owned[0] == kBox && owned[1] == kDev,
              "#90 PlugIn OwnedObjects returns [Box=%u, Dev=%u]", owned[0], owned[1]);

        AudioObjectPropertyAddress rba = { kAudioPlugInPropertyResourceBundle, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        UInt32 smallBuf = 0; UInt32 rbsz = 0;
        OSStatus stRB = I->GetPropertyData(drv, kAudioObjectPlugInObject, 0, &rba, 0, NULL, sizeof(AudioObjectID), &rbsz, &smallBuf);
        CHECK(stRB == kAudioHardwareBadPropertySizeError, "#90 ResourceBundle rejects 4-byte buffer (st=%d)", (int)stRB);

        AudioObjectPropertyAddress uida = { kAudioBoxPropertyBoxUID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        CFStringRef buid = NULL; UInt32 usz = 0xDEAD;
        OSStatus stUID = I->GetPropertyData(drv, kBox, 0, &uida, 0, NULL, sizeof buid, &usz, &buid);
        CHECK(stUID == 0 && usz == sizeof(CFStringRef) && buid != NULL, "#90 BoxUID sets outDataSize=%u", usz);

        Float64 dummyS = 0; UInt64 dummyH = 0, dummySeed = 0;
        CHECK(I->GetZeroTimeStamp(drv, kDev, 1, NULL, &dummyH, &dummySeed) != 0, "#90 GetZeroTimeStamp rejects NULL outSampleTime");
        CHECK(I->GetZeroTimeStamp(drv, kDev, 1, &dummyS, NULL, &dummySeed) != 0, "#90 GetZeroTimeStamp rejects NULL outHostTime");
        CHECK(I->GetZeroTimeStamp(drv, kDev, 1, &dummyS, &dummyH, NULL) != 0, "#90 GetZeroTimeStamp rejects NULL outSeed");

        AudioServerPlugInIOCycleInfo nullCyc; memset(&nullCyc, 0, sizeof nullCyc);
        float tmpBuf[8] = {0};
        CHECK(I->DoIOOperation(drv, kDev, kOut, 1, kAudioServerPlugInIOOperationWriteMix, 4, NULL, tmpBuf, NULL) != 0, "#90 DoIOOperation rejects NULL cycleInfo");
        CHECK(I->DoIOOperation(drv, kDev, kOut, 1, kAudioServerPlugInIOOperationWriteMix, 4, &nullCyc, NULL, NULL) != 0, "#90 DoIOOperation rejects NULL ioMainBuffer");
        CHECK(I->DoIOOperation(drv, kDev, kIn, 1, kAudioServerPlugInIOOperationWriteMix, 4, &nullCyc, tmpBuf, NULL) != 0, "#90 DoIOOperation rejects WriteMix on input stream");
        CHECK(I->DoIOOperation(drv, kDev, kOut, 1, kAudioServerPlugInIOOperationReadInput, 4, &nullCyc, tmpBuf, NULL) != 0, "#90 DoIOOperation rejects ReadInput on output stream");
        nullCyc.mInputTime.mSampleTime = NAN;
        float nanIn[16]; memset(nanIn, 0xff, sizeof nanIn);
        CHECK(I->DoIOOperation(drv, kDev, kIn, 1, kAudioServerPlugInIOOperationReadInput, 4, &nullCyc, nanIn, NULL) == 0 && nanIn[0] == 0.0f && nanIn[15] == 0.0f,
              "#90 DoIOOperation handles NaN sampleTime safely");
        // WriteMix oversize (> kLoop_Frames = 131072) must NOT overflow gLoop_Buffer
        UInt32 bigFrames = 131072 + 128;
        float* bigBuf = calloc((size_t)bigFrames * 2, sizeof(float));
        nullCyc.mOutputTime.mSampleTime = 131000.0;
        CHECK(I->DoIOOperation(drv, kDev, kOut, 1, kAudioServerPlugInIOOperationWriteMix, bigFrames, &nullCyc, bigBuf, NULL) == 0,
              "#90 WriteMix oversize (%u frames) clamped without BSS overflow", bigFrames);
        free(bigBuf);
    }

    // ---- #81 regression: short buffer on kAudioBoxPropertyDeviceList must not leak gPlugIn_StateMutex
    {
        enum { kBox = 2 };
        AudioObjectPropertyAddress ba = { kAudioBoxPropertyDeviceList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        AudioObjectID dev = 0; UInt32 bsz = 0;
        OSStatus stShort = I->GetPropertyData(drv, kBox, 0, &ba, 0, NULL, 0, &bsz, &dev);
        CHECK(stShort == kAudioHardwareBadPropertySizeError, "#81 short buffer on BoxDeviceList returns BadPropertySizeError (%d)", (int)stShort);
        // If gPlugIn_StateMutex leaked, this next locked property call will deadlock permanently.
        AudioObjectPropertyAddress acq = { kAudioBoxPropertyAcquired, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        UInt32 acquired = 99; UInt32 asz = sizeof acquired;
        OSStatus stNext = I->GetPropertyData(drv, kBox, 0, &acq, 0, NULL, asz, &asz, &acquired);
        CHECK(stNext == 0 && acquired == 1, "#81 subsequent state-locked BoxAcquired succeeds without deadlock (st=%d, acq=%u)", (int)stNext, acquired);
        bsz = sizeof dev;
        OSStatus stFull = I->GetPropertyData(drv, kBox, 0, &ba, 0, NULL, bsz, &bsz, &dev);
        CHECK(stFull == 0 && bsz == sizeof(AudioObjectID) && dev == kDev, "#81 valid BoxDeviceList returns kDev (%u)", dev);
    }

    AudioObjectPropertyAddress a = { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFStringRef name = NULL; UInt32 sz = sizeof(name);
    CHECK(I->GetPropertyData(drv, kDev, 0, &a, 0, NULL, sz, &sz, &name) == 0, "device name");
    char buf[256] = ""; if(name) CFStringGetCString(name, buf, sizeof buf, kCFStringEncodingUTF8);
    printf("   name = %s\n", buf);

    a.mSelector = kAudioDevicePropertyAvailableNominalSampleRates;
    CHECK(I->GetPropertyDataSize(drv, kDev, 0, &a, 0, NULL, &sz) == 0 && sz == 6 * sizeof(AudioValueRange), "6 rates (size %u)", sz);
    AudioValueRange rates[8]; I->GetPropertyData(drv, kDev, 0, &a, 0, NULL, sz, &sz, rates);
    printf("   rates:"); for(UInt32 i = 0; i < sz / sizeof(AudioValueRange); i++) printf(" %.0f", rates[i].mMinimum); printf("\n");

    a.mSelector = kAudioStreamPropertyAvailablePhysicalFormats;
    CHECK(I->GetPropertyDataSize(drv, kOut, 0, &a, 0, NULL, &sz) == 0 && sz == 6 * sizeof(AudioStreamRangedDescription), "6 stream formats");
    AudioStreamRangedDescription fm[6]; I->GetPropertyData(drv, kOut, 0, &a, 0, NULL, sz, &sz, fm);
    CHECK(fm[5].mFormat.mSampleRate == 192000 && fm[5].mFormat.mChannelsPerFrame == 2 && fm[5].mFormat.mBytesPerFrame == 8, "output format 6 is 192k 2ch");
    I->GetPropertyData(drv, kIn, 0, &a, 0, NULL, sz, &sz, fm);
    CHECK(fm[0].mFormat.mChannelsPerFrame == 4 && fm[0].mFormat.mBytesPerFrame == 16, "input formats are 4ch (1-2 Music, 3-4 others)");
    {
        AudioStreamBasicDescription vf; UInt32 vz = sizeof vf; AudioObjectPropertyAddress va = { kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        I->GetPropertyData(drv, kIn, 0, &va, 0, NULL, vz, &vz, &vf); UInt32 inCh = vf.mChannelsPerFrame;
        I->GetPropertyData(drv, kOut, 0, &va, 0, NULL, vz, &vz, &vf);
        CHECK(inCh == 4 && vf.mChannelsPerFrame == 2, "virtual formats: input %u ch, output %u ch", inCh, vf.mChannelsPerFrame);
        AudioObjectPropertyAddress la = { kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeInput, kAudioObjectPropertyElementMain };
        UInt32 lz = 0; I->GetPropertyDataSize(drv, kDev, 0, &la, 0, NULL, &lz);
        char lb[256]; UInt32 lz2 = sizeof lb; I->GetPropertyData(drv, kDev, 0, &la, 0, NULL, lz2, &lz2, lb);
        UInt32 inN = ((AudioChannelLayout*)lb)->mNumberChannelDescriptions;
        la.mScope = kAudioObjectPropertyScopeOutput; lz2 = sizeof lb; I->GetPropertyData(drv, kDev, 0, &la, 0, NULL, lz2, &lz2, lb);
        CHECK(inN == 4 && ((AudioChannelLayout*)lb)->mNumberChannelDescriptions == 2 && lz == lz2 + 2 * sizeof(AudioChannelDescription), "channel layouts: input %u, output %u", inN, ((AudioChannelLayout*)lb)->mNumberChannelDescriptions);
    }

    a.mSelector = kAudioDevicePropertyIcon;
    CHECK(!I->HasProperty(drv, kDev, 0, &a), "no icon advertised");

    a.mSelector = kAudioObjectPropertyCustomPropertyInfoList;
    CHECK(I->HasProperty(drv, kDev, 0, &a), "custom property list");
    AudioServerPlugInCustomPropertyInfo ci[7]; sz = 0; I->GetPropertyDataSize(drv, kDev, 0, &a, 0, NULL, &sz);
    CHECK(sz == sizeof ci && (I->GetPropertyData(drv, kDev, 0, &a, 0, NULL, sz, &sz, ci), ci[5].mSelector == 'LSlt' && ci[6].mSelector == 'LSio'), "7 custom properties, the 6th 'LSlt', the 7th 'LSio'");
    {   // 'LSlt': the output reports it as its latency; the input doesn't
        AudioObjectPropertyAddress la = { 'LSlt', kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        SInt32 fr = 15435; CFNumberRef nn = CFNumberCreate(NULL, kCFNumberSInt32Type, &fr);
        CHECK(I->SetPropertyData(drv, kDev, 0, &la, 0, NULL, sizeof nn, &nn) == 0, "set 'LSlt' 15435"); CFRelease(nn);
        AudioObjectPropertyAddress lat = { kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain };
        UInt32 lo = 9, li = 9, lz = 4; I->GetPropertyData(drv, kDev, 0, &lat, 0, NULL, lz, &lz, &lo);
        lat.mScope = kAudioObjectPropertyScopeInput; lz = 4; I->GetPropertyData(drv, kDev, 0, &lat, 0, NULL, lz, &lz, &li);
        CHECK(lo == 15435 && li == 0, "latency: output %u, input %u", lo, li);
        fr = 0; nn = CFNumberCreate(NULL, kCFNumberSInt32Type, &fr); I->SetPropertyData(drv, kDev, 0, &la, 0, NULL, sizeof nn, &nn); CFRelease(nn);
    }
    CHECK(I->GetPropertyData(drv, kDev, 0, &a, 0, NULL, sz, &sz, ci) == 0 && ci[0].mSelector == 'LSrs' && ci[1].mSelector == 'LSst' && ci[4].mSelector == 'LSmx', "custom properties LSrs, LSst, ..., LSmx");

    // rate change: set -> request -> perform
    a.mSelector = kAudioDevicePropertyNominalSampleRate;
    Float64 r = 96000; UInt32 nChanged = 0; AudioObjectPropertyAddress changed[2];
    CHECK(I->SetPropertyData(drv, kDev, 0, &a, 0, NULL, sizeof r, &r) == 0, "set 96k accepted");
    usleep(100000);
    CHECK((atomic_load(&gRequestedChange) & 0xFFFFFFFFULL) == 96000, "config change requested (%llu)", (unsigned long long)atomic_load(&gRequestedChange));
    CHECK(I->PerformDeviceConfigurationChange(drv, kDev, 96000, NULL) == 0, "perform 96k");
    sz = sizeof r; I->GetPropertyData(drv, kDev, 0, &a, 0, NULL, sz, &sz, &r);
    CHECK(r == 96000, "nominal rate now %.0f", r);
    r = 22050; CHECK(I->SetPropertyData(drv, kDev, 0, &a, 0, NULL, sizeof r, &r) != 0, "22.05k refused");

    // clock at scalar 1
    CHECK(I->StartIO(drv, kDev, 1) == 0, "StartIO");
    Float64 s0; UInt64 h0, seed; UInt64 t0 = mach_absolute_time();
    I->GetZeroTimeStamp(drv, kDev, 1, &s0, &h0, &seed);
    double ticksPerFrame = gTicksPerSec / 96000.0;
    // walk the zero time stamps for ~1.2 s (period 16384 frames = 0.17 s at 96k)
    Float64 sPrev = s0; UInt64 hPrev = h0; int steps = 0; double maxErr = 0;
    while(mach_absolute_time() - t0 < 1.2 * gTicksPerSec) {
        Float64 s; UInt64 h; I->GetZeroTimeStamp(drv, kDev, 1, &s, &h, &seed);
        if(s != sPrev) {
            double expect = (s - sPrev) * ticksPerFrame; double err = fabs((double)(h - hPrev) - expect);
            if(err > maxErr) maxErr = err;
            CHECK(s - sPrev == 16384, "zero stamp step %.0f frames", s - sPrev);
            sPrev = s; hPrev = h; steps++;
        }
        usleep(2000);
    }
    CHECK(steps >= 6 && maxErr < 2, "%d zero stamps at nominal pace (max err %.2f ticks)", steps, maxErr);

    // steer: scalar 1.0005 (500 ppm slow) -> host ticks per period grow by 500 ppm
    // #88: capture (sBefore, hBefore) before mid-period scalar change; outHostTime must NOT shift retroactively
    Float64 sBefore = 0; UInt64 hBefore = 0, seedBefore = 0;
    I->GetZeroTimeStamp(drv, kDev, 1, &sBefore, &hBefore, &seedBefore);
    a.mSelector = 'LSrs';
    double sc = 1.0005; CFNumberRef n = CFNumberCreate(NULL, kCFNumberFloat64Type, &sc);
    CHECK(I->SetPropertyData(drv, kDev, 0, &a, 0, NULL, sizeof(CFPropertyListRef), &n) == 0, "set rate scalar 1.0005");
    CFRelease(n);
    CFPropertyListRef got = NULL; sz = sizeof got;
    CHECK(I->GetPropertyData(drv, kDev, 0, &a, 0, NULL, sz, &sz, &got) == 0, "get rate scalar");
    double back = 0; CFNumberGetValue(got, kCFNumberFloat64Type, &back); CFRelease(got);
    CHECK(back == 1.0005, "rate scalar reads back %.9f", back);
    // sample-time continuity at the change: already-emitted timestamp stays immutable, then full post-change periods run at 1.0005
    Float64 sA; UInt64 hA; UInt64 seedA; I->GetZeroTimeStamp(drv, kDev, 1, &sA, &hA, &seedA);
    CHECK(sA != sBefore || hA == hBefore, "#88 mid-period rate scalar does not retroactively shift outHostTime");
    int steps2 = 0; double maxErr2 = 0;
    Float64 sFirstPost = -1; sPrev = sA; hPrev = hA; t0 = mach_absolute_time();
    while(mach_absolute_time() - t0 < 1.3 * gTicksPerSec) {
        Float64 s; UInt64 h; I->GetZeroTimeStamp(drv, kDev, 1, &s, &h, &seed);
        if(s != sPrev) {
            if(sFirstPost >= 0) {
                double expect = (s - sPrev) * ticksPerFrame * 1.0005; double err = fabs((double)(h - hPrev) - expect);
                if(err > maxErr2) maxErr2 = err;
                steps2++;
            } else {
                sFirstPost = s; // skip the single transition period straddling 1.0 -> 1.0005
            }
            sPrev = s; hPrev = h;
        }
        usleep(2000);
    }
    CHECK(steps2 >= 5 && maxErr2 < 2, "%d zero stamps at scalar 1.0005 (max err %.2f ticks)", steps2, maxErr2);
    // #88: multi-period stall jump (> 2 periods at 96k = 450 ms) jumps directly in one call and bumps seed
    {
        Float64 sPreJump = 0, sPostJump = 0; UInt64 hPreJump = 0, hPostJump = 0, seedPre = 0, seedPost = 0;
        I->GetZeroTimeStamp(drv, kDev, 1, &sPreJump, &hPreJump, &seedPre);
        usleep(450000); // ~2.63 periods at 96 kHz (16384 frames = 170.7 ms)
        I->GetZeroTimeStamp(drv, kDev, 1, &sPostJump, &hPostJump, &seedPost);
        CHECK((sPostJump - sPreJump) >= 2.0 * 16384.0 && seedPost > seedPre,
              "#88 multi-period stall jump advances directly (%.0f -> %.0f, seed %llu -> %llu)", sPreJump, sPostJump, seedPre, seedPost);
    }
    double bad = 1.2; n = CFNumberCreate(NULL, kCFNumberFloat64Type, &bad);
    CHECK(I->SetPropertyData(drv, kDev, 0, &a, 0, NULL, sizeof(CFPropertyListRef), &n) != 0, "scalar 1.2 refused");
    CFRelease(n);

    // status
    a.mSelector = 'LSst'; got = NULL; sz = sizeof got;
    CHECK(I->GetPropertyData(drv, kDev, 0, &a, 0, NULL, sz, &sz, &got) == 0 && got && CFGetTypeID(got) == CFDictionaryGetTypeID(), "status dictionary");
    double sn = 0; CFNumberGetValue(CFDictionaryGetValue(got, CFSTR("sampleNow")), kCFNumberFloat64Type, &sn);
    printf("   sampleNow %.1f\n", sn); CFRelease(got);

    // loopback: write a random 24-bit-exact signal, read it back at the same sample times, incl. wrap
    const UInt32 frames = 512; float out[frames * 2], in[frames * 4];
    AudioServerPlugInIOCycleInfo cyc; memset(&cyc, 0, sizeof cyc);
    int mismatches = 0; UInt32 wrapTested = 0;
    srandom(1);
    Float64 starts[] = { 0, 512, 131072 - 100, 131072 * 3 + 7, 1000000.0 };
    for(unsigned k = 0; k < sizeof starts / sizeof starts[0]; k++) {
        for(UInt32 i = 0; i < frames * 2; i++) out[i] = (float)((int)(random() % 16777216) - 8388608) / 8388608.0f;
        cyc.mOutputTime.mSampleTime = starts[k];
        I->DoIOOperation(drv, kDev, kOut, 1, kAudioServerPlugInIOOperationWriteMix, frames, &cyc, out, NULL);
        cyc.mInputTime.mSampleTime = starts[k];
        memset(in, 0xff, sizeof in);
        I->DoIOOperation(drv, kDev, kIn, 1, kAudioServerPlugInIOOperationReadInput, frames, &cyc, in, NULL);
        for(UInt32 i = 0; i < frames; i++) if(memcmp(&in[i * 4], &out[i * 2], 8) != 0 || in[i * 4 + 2] != 0 || in[i * 4 + 3] != 0) { mismatches++; break; }
        if(fmod(starts[k], 131072) + frames > 131072) wrapTested++;
        // read again: cleared -> zeros
        I->DoIOOperation(drv, kDev, kIn, 1, kAudioServerPlugInIOOperationReadInput, frames, &cyc, in, NULL);
        int nz = 0; for(UInt32 i = 0; i < frames * 4; i++) if(in[i] != 0) nz++;
        if(nz) mismatches++;
    }
    CHECK(mismatches == 0 && wrapTested == 1, "loopback bit-exact incl. wrap, cleared after read (mismatches %d, wraps %u)", mismatches, wrapTested);
    cyc.mInputTime.mSampleTime = -300;
    memset(in, 0xff, sizeof in);
    I->DoIOOperation(drv, kDev, kIn, 1, kAudioServerPlugInIOOperationReadInput, frames, &cyc, in, NULL);
    int nz = 0; for(UInt32 i = 0; i < frames * 4; i++) if(in[i] != 0) nz++;
    CHECK(nz == 0, "negative input sample time -> silence (4 ch)");

    // ---- Music only ('LSmx'): per-client ProcessOutput, as coreaudiod would call it: every client's
    // own buffer, then the HAL's mix of the (processed) buffers into WriteMix.
    {
        AudioObjectPropertyAddress ma = { 'LSmx', kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        Boolean st = 0; I->IsPropertySettable(drv, kDev, 0, &ma, &st);
        CHECK(I->HasProperty(drv, kDev, 0, &ma) && st, "'LSmx' present and settable");
        Boolean wd = 0, wip = 0; I->WillDoIOOperation(drv, kDev, 0, kAudioServerPlugInIOOperationProcessOutput, &wd, &wip);
        CHECK(wd && wip, "will do ProcessOutput in place");
        AudioServerPlugInClientInfo music = { 11, 500, false, NULL }, music2 = { 14, 500, false, NULL }, web = { 12, 600, false, NULL }, fb = { 13, 700, false, NULL };
        I->AddDeviceClient(drv, kDev, &music); I->AddDeviceClient(drv, kDev, &music2); I->AddDeviceClient(drv, kDev, &web); I->AddDeviceClient(drv, kDev, &fb);
        #define SETMX(p) do { SInt32 v_ = (p); CFNumberRef n_ = CFNumberCreate(NULL, kCFNumberSInt32Type, &v_); mxs = I->SetPropertyData(drv, kDev, 0, &ma, 0, NULL, sizeof n_, &n_); CFRelease(n_); } while(0)
        OSStatus mxs;
        float m[frames * 2], m2[frames * 2], w[frames * 2], f[frames * 2], mix[frames * 2], wCopy[frames * 2], fCopy[frames * 2];
        // one cycle: ProcessOutput per client (in place), the HAL sums them, WriteMix, then read back
        #define CYCLE(t) do { \
            cyc.mOutputTime.mSampleTime = (t); cyc.mInputTime.mSampleTime = (t); \
            I->DoIOOperation(drv, kDev, kOut, 11, kAudioServerPlugInIOOperationProcessOutput, frames, &cyc, m, NULL); \
            I->DoIOOperation(drv, kDev, kOut, 14, kAudioServerPlugInIOOperationProcessOutput, frames, &cyc, m2, NULL); \
            I->DoIOOperation(drv, kDev, kOut, 12, kAudioServerPlugInIOOperationProcessOutput, frames, &cyc, w, NULL); \
            I->DoIOOperation(drv, kDev, kOut, 13, kAudioServerPlugInIOOperationProcessOutput, frames, &cyc, f, NULL); \
            for(UInt32 i_ = 0; i_ < frames * 2; i_++) mix[i_] = w[i_] + m[i_] + f[i_] + m2[i_]; \
            I->DoIOOperation(drv, kDev, kOut, 0, kAudioServerPlugInIOOperationWriteMix, frames, &cyc, mix, NULL); \
            memset(in, 0xff, sizeof in); \
            I->DoIOOperation(drv, kDev, kIn, 1, kAudioServerPlugInIOOperationReadInput, frames, &cyc, in, NULL); \
        } while(0)
        #define FILL() do { for(UInt32 i_ = 0; i_ < frames * 2; i_++) { \
            m[i_] = (float)((int)(random() % 16777216) - 8388608) / 8388608.0f; m2[i_] = 0.0f; \
            w[i_] = (float)((int)(random() % 16777216) - 8388608) / 16777216.0f; f[i_] = (float)((int)(random() % 65536) - 32768) / 131072.0f; \
            wCopy[i_] = w[i_]; fCopy[i_] = f[i_]; } } while(0)
        float mCopy[frames * 2];
        SETMX(500); CHECK(mxs == 0, "set 'LSmx' = 500 (Music)");
        int badMusic = 0, badOthers = 0, notZeroed = 0, wraps = 0;
        Float64 ts[] = { 4096, 131072 - 200, 131072 * 5 + 33 };
        for(unsigned k = 0; k < 3; k++) {
            FILL(); memcpy(mCopy, m, sizeof m);
            CYCLE(ts[k]);
            for(UInt32 i = 0; i < frames * 2; i++) if(w[i] != 0 || f[i] != 0) { notZeroed++; break; }
            for(UInt32 i = 0; i < frames; i++) {
                if(memcmp(&in[i * 4], &mCopy[i * 2], 8) != 0) { badMusic++; break; }
            }
            for(UInt32 i = 0; i < frames; i++) {
                if(in[i * 4 + 2] != wCopy[i * 2] + fCopy[i * 2] || in[i * 4 + 3] != wCopy[i * 2 + 1] + fCopy[i * 2 + 1]) { badOthers++; break; }
            }
            if(fmod(ts[k], 131072) + frames > 131072) wraps++;
        }
        CHECK(badMusic == 0 && wraps == 1, "Music only: ch 1-2 bit-exact Music (2 Music clients, 2 others playing; incl. wrap)");
        CHECK(notZeroed == 0, "others' buffers zeroed before the mix");
        CHECK(badOthers == 0, "ch 3-4 = the sum of the two other apps");
        // a lap later with nobody reading: the first other client of a cycle replaces the old lap
        FILL(); cyc.mOutputTime.mSampleTime = 8192;
        I->DoIOOperation(drv, kDev, kOut, 12, kAudioServerPlugInIOOperationProcessOutput, frames, &cyc, w, NULL);
        FILL(); cyc.mOutputTime.mSampleTime = 8192 + 131072;
        I->DoIOOperation(drv, kDev, kOut, 12, kAudioServerPlugInIOOperationProcessOutput, frames, &cyc, w, NULL);
        cyc.mInputTime.mSampleTime = 8192 + 131072; memset(in, 0xff, sizeof in);
        I->DoIOOperation(drv, kDev, kIn, 1, kAudioServerPlugInIOOperationReadInput, frames, &cyc, in, NULL);
        int stale = 0; for(UInt32 i = 0; i < frames; i++) if(in[i * 4 + 2] != wCopy[i * 2]) { stale++; break; }
        CHECK(stale == 0, "an unread earlier lap is replaced, not summed");
        // two other apps whose ProcessOutput times differ by 8 frames in one cycle, one of them silent
        // (1.1.4 replaced on each "new" time and lost the audible one: pastor Mac, YouTube silent)
        {
            float silentBuf[frames * 2]; memset(silentBuf, 0, sizeof silentBuf);
            FILL(); Float64 t0 = 50000;
            cyc.mOutputTime.mSampleTime = t0;
            I->DoIOOperation(drv, kDev, kOut, 12, kAudioServerPlugInIOOperationProcessOutput, frames, &cyc, w, NULL);
            cyc.mOutputTime.mSampleTime = t0 + 8;
            I->DoIOOperation(drv, kDev, kOut, 13, kAudioServerPlugInIOOperationProcessOutput, frames, &cyc, silentBuf, NULL);
            cyc.mInputTime.mSampleTime = t0; memset(in, 0xff, sizeof in);
            I->DoIOOperation(drv, kDev, kIn, 1, kAudioServerPlugInIOOperationReadInput, frames, &cyc, in, NULL);
            int lost = 0; for(UInt32 i = 0; i < frames; i++) if(in[i * 4 + 2] != wCopy[i * 2] || in[i * 4 + 3] != wCopy[i * 2 + 1]) { lost++; }
            CHECK(lost == 0, "clients at different sample times in one cycle: the audible one survives a silent one (%d frames lost)", lost);
        }
        a.mSelector = 'LSst'; got = NULL; sz = sizeof got; I->GetPropertyData(drv, kDev, 0, &a, 0, NULL, sz, &sz, &got);
        double calls = 0, mcalls = 0, moved = 0, mpid = 0;
        CFNumberGetValue(CFDictionaryGetValue(got, CFSTR("processOutputCalls")), kCFNumberFloat64Type, &calls);
        CFNumberGetValue(CFDictionaryGetValue(got, CFSTR("musicClientCalls")), kCFNumberFloat64Type, &mcalls);
        CFNumberGetValue(CFDictionaryGetValue(got, CFSTR("othersFramesMoved")), kCFNumberFloat64Type, &moved);
        CFNumberGetValue(CFDictionaryGetValue(got, CFSTR("musicPID")), kCFNumberFloat64Type, &mpid); CFRelease(got);
        CHECK(calls == 16 && mcalls == 6 && moved == 10 * frames && mpid == 500, "status counts per-client calls (%.0f calls, %.0f Music, %.0f frames moved, pid %.0f)", calls, mcalls, moved, mpid);
        // 'LSmx' = 0: as 1.1.3, everything mixed on ch 1-2, 3-4 silent, buffers untouched
        SETMX(0); CHECK(mxs == 0, "set 'LSmx' = 0");
        FILL(); CYCLE(20000);
        int bad0 = 0; for(UInt32 i = 0; i < frames * 2; i++) if(w[i] != wCopy[i] || f[i] != fCopy[i]) { bad0++; break; }
        for(UInt32 i = 0; i < frames; i++) if(memcmp(&in[i * 4], &mix[i * 2], 8) != 0 || in[i * 4 + 2] != 0 || in[i * 4 + 3] != 0) { bad0++; break; }
        CHECK(bad0 == 0, "'LSmx' = 0: the whole mix on ch 1-2, ch 3-4 silent, buffers untouched");
        // ---- #82 regression: lazy generation invalidation clears unread gOthers slots across LSmx toggles without memset
        {
            SETMX(500);
            FILL(); cyc.mOutputTime.mSampleTime = 60000;
            I->DoIOOperation(drv, kDev, kOut, 12, kAudioServerPlugInIOOperationProcessOutput, frames, &cyc, w, NULL);
            // Toggle LSmx 500 -> 0 -> 500 without reading 60000
            SETMX(0);
            SETMX(500);
            // Write unrelated ranges before and after 60000 in the new generation
            FILL(); cyc.mOutputTime.mSampleTime = 52000;
            I->DoIOOperation(drv, kDev, kOut, 12, kAudioServerPlugInIOOperationProcessOutput, frames, &cyc, w, NULL);
            FILL(); cyc.mOutputTime.mSampleTime = 68000;
            I->DoIOOperation(drv, kDev, kOut, 12, kAudioServerPlugInIOOperationProcessOutput, frames, &cyc, w, NULL);
            // Reading 60000 must return exact silence on ch 3-4 (no stale data from prior generation)
            cyc.mInputTime.mSampleTime = 60000; memset(in, 0xff, sizeof in);
            I->DoIOOperation(drv, kDev, kIn, 1, kAudioServerPlugInIOOperationReadInput, frames, &cyc, in, NULL);
            int staleGen = 0; for(UInt32 i = 0; i < frames; i++) if(in[i * 4 + 2] != 0.0f || in[i * 4 + 3] != 0.0f) { staleGen++; break; }
            CHECK(staleGen == 0, "#82 lazy gOthers_Gen invalidation zeros unread stale slots across LSmx toggle");

            // ---- #89 regression: staggered client before writtenThrough must NOT sum stale earlier-lap audio
            float staleOld[frames * 2], clientB[frames * 2], clientC[frames * 2];
            for(UInt32 i = 0; i < frames * 2; i++) { staleOld[i] = 0.75f; clientB[i] = 0.25f; clientC[i] = 0.125f; }
            cyc.mOutputTime.mSampleTime = 992.0;
            I->DoIOOperation(drv, kDev, kOut, 12, kAudioServerPlugInIOOperationProcessOutput, frames, &cyc, staleOld, NULL);
            // One full lap later (+131072), Client B writes [1000+lap, 1512+lap), then staggered Client C writes [992+lap, 1504+lap)
            Float64 lap = 131072.0;
            cyc.mOutputTime.mSampleTime = 1000.0 + lap;
            I->DoIOOperation(drv, kDev, kOut, 12, kAudioServerPlugInIOOperationProcessOutput, frames, &cyc, clientB, NULL);
            cyc.mOutputTime.mSampleTime = 992.0 + lap;
            I->DoIOOperation(drv, kDev, kOut, 13, kAudioServerPlugInIOOperationProcessOutput, frames, &cyc, clientC, NULL);
            cyc.mInputTime.mSampleTime = 992.0 + lap; memset(in, 0xff, sizeof in);
            I->DoIOOperation(drv, kDev, kIn, 1, kAudioServerPlugInIOOperationReadInput, frames, &cyc, in, NULL);
            int staleSumErr = 0;
            for(UInt32 i = 0; i < 8; i++) if(in[i * 4 + 2] != 0.125f) { staleSumErr++; break; }
            for(UInt32 i = 8; i < frames; i++) if(in[i * 4 + 2] != 0.375f) { staleSumErr++; break; }
            CHECK(staleSumErr == 0, "#89 staggered client replaces earlier-lap audio instead of summing stale samples");

            // ---- #89 regression: > 64 clients (add 80 clients with Music at #75) must not drop or zero Music
            AudioServerPlugInClientInfo many[80];
            for(int i = 0; i < 80; i++) {
                many[i].mClientID = (UInt32)(2000 + i);
                many[i].mProcessID = (i == 75) ? 500 : (pid_t)(8000 + i);
                many[i].mIsNativeEndian = false;
                many[i].mBundleID = NULL;
                I->AddDeviceClient(drv, kDev, &many[i]);
            }
            float m75[frames * 2];
            for(UInt32 i = 0; i < frames * 2; i++) m75[i] = 0.5f;
            cyc.mOutputTime.mSampleTime = 300000.0;
            I->DoIOOperation(drv, kDev, kOut, 2075, kAudioServerPlugInIOOperationProcessOutput, frames, &cyc, m75, NULL);
            CHECK(m75[0] == 0.5f && m75[frames * 2 - 1] == 0.5f, "#89 >64 clients: Music client at slot 75 is recognized and not zeroed");
            for(int i = 0; i < 80; i++) I->RemoveDeviceClient(drv, kDev, &many[i]);
            SETMX(0);
        }
        SETMX(-1); CHECK(mxs != 0, "negative pid refused");
        I->RemoveDeviceClient(drv, kDev, &music); I->RemoveDeviceClient(drv, kDev, &music2); I->RemoveDeviceClient(drv, kDev, &web); I->RemoveDeviceClient(drv, kDev, &fb);
    }

    // ---- #82 regression: concurrent lock-free RT GetZeroTimeStamp + DoIOOperation under heavy non-RT churn
    {
        AudioServerPlugInClientInfo stableMusic = { 501, 5500, false, NULL };
        AudioServerPlugInClientInfo stableOther = { 502, 5600, false, NULL };
        I->AddDeviceClient(drv, kDev, &stableMusic);
        I->AddDeviceClient(drv, kDev, &stableOther);
        AudioObjectPropertyAddress ma = { 'LSmx', kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        SInt32 mpid = 5500; CFNumberRef mn = CFNumberCreate(NULL, kCFNumberSInt32Type, &mpid);
        I->SetPropertyData(drv, kDev, 0, &ma, 0, NULL, sizeof mn, &mn); CFRelease(mn);

        __block atomic_int stopStress = 0;
        dispatch_semaphore_t stressDone = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            AudioObjectPropertyAddress rsa = { 'LSrs', kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
            AudioObjectPropertyAddress sta = { 'LSst', kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
            int iter = 0;
            while(!atomic_load(&stopStress)) {
                AudioServerPlugInClientInfo tmp = { (UInt32)(600 + (iter % 16)), (pid_t)(7000 + (iter % 16)), false, NULL };
                I->AddDeviceClient(drv, kDev, &tmp);
                double scv = 1.0 + ((iter % 5) - 2) * 0.0001;
                CFNumberRef sn = CFNumberCreate(NULL, kCFNumberFloat64Type, &scv);
                I->SetPropertyData(drv, kDev, 0, &rsa, 0, NULL, sizeof sn, &sn);
                CFRelease(sn);
                CFPropertyListRef stDict = NULL; UInt32 stSz = sizeof stDict;
                if(I->GetPropertyData(drv, kDev, 0, &sta, 0, NULL, stSz, &stSz, &stDict) == 0 && stDict) CFRelease(stDict);
                I->RemoveDeviceClient(drv, kDev, &tmp);
                iter++;
            }
            dispatch_semaphore_signal(stressDone);
        });

        int rtErrors = 0;
        Float64 prevS = -1.0;
        UInt64 prevSeed = 0;
        float mBuf[512 * 2], oBuf[512 * 2];
        for(int k = 0; k < 2000; k++) {
            Float64 s = 0; UInt64 h = 0, sd = 0;
            I->GetZeroTimeStamp(drv, kDev, 1, &s, &h, &sd);
            if(prevS >= 0 && sd == prevSeed && s < prevS) { rtErrors++; break; }
            if(h == 0) { rtErrors++; break; }
            prevS = s; prevSeed = sd;

            for(int i = 0; i < 512 * 2; i++) { mBuf[i] = 0.25f; oBuf[i] = 0.5f; }
            cyc.mOutputTime.mSampleTime = 100000.0 + k * 512.0;
            I->DoIOOperation(drv, kDev, kOut, 501, kAudioServerPlugInIOOperationProcessOutput, 512, &cyc, mBuf, NULL);
            I->DoIOOperation(drv, kDev, kOut, 502, kAudioServerPlugInIOOperationProcessOutput, 512, &cyc, oBuf, NULL);
            // Stable Music client must NEVER be misclassified/zeroed during concurrent add/remove of other clients
            if(mBuf[0] != 0.25f || oBuf[0] != 0.0f) { rtErrors++; break; }
        }
        atomic_store(&stopStress, 1);
        dispatch_semaphore_wait(stressDone, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
        // Restore scalar to 1.0005 and clear LSmx
        double scReset = 1.0005; CFNumberRef srn = CFNumberCreate(NULL, kCFNumberFloat64Type, &scReset);
        AudioObjectPropertyAddress rsa = { 'LSrs', kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        I->SetPropertyData(drv, kDev, 0, &rsa, 0, NULL, sizeof srn, &srn); CFRelease(srn);
        mpid = 0; mn = CFNumberCreate(NULL, kCFNumberSInt32Type, &mpid);
        I->SetPropertyData(drv, kDev, 0, &ma, 0, NULL, sizeof mn, &mn); CFRelease(mn);
        I->RemoveDeviceClient(drv, kDev, &stableMusic);
        I->RemoveDeviceClient(drv, kDev, &stableOther);
        CHECK(rtErrors == 0, "#82 lock-free RT GetZeroTimeStamp + DoIOOperation stress test passed (errors %d)", rtErrors);
    }

    // ---- holds
    AudioObjectPropertyAddress ha = { 'LShd', kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    #define SETHOLD(m) do { SInt32 v_ = (m); CFNumberRef n_ = CFNumberCreate(NULL, kCFNumberSInt32Type, &v_); hs = I->SetPropertyData(drv, kDev, 0, &ha, 0, NULL, sizeof(CFPropertyListRef), &n_); CFRelease(n_); } while(0)
    OSStatus hs;
    // freeze: zero stamps stop advancing; after release the time line continues from the frozen sample
    Float64 fs0; UInt64 fh0, fseed0; I->GetZeroTimeStamp(drv, kDev, 1, &fs0, &fh0, &fseed0);
    SETHOLD(1); CHECK(hs == 0, "freeze accepted");
    SETHOLD(2); CHECK(hs != 0, "second hold refused while frozen");
    usleep(600000);   // > 3 zero-stamp periods at 96k
    Float64 fs1; UInt64 fh1, fseed1; I->GetZeroTimeStamp(drv, kDev, 1, &fs1, &fh1, &fseed1);
    CHECK(fs1 <= fs0 + 16384, "frozen: zero stamp did not run on (%.0f -> %.0f)", fs0, fs1);
    SETHOLD(0); CHECK(hs == 0, "freeze released");
    a.mSelector = 'LSst'; got = NULL; sz = sizeof got; I->GetPropertyData(drv, kDev, 0, &a, 0, NULL, sz, &sz, &got);
    double snow = 0, lastHold = 0, seedNow = 0; CFNumberGetValue(CFDictionaryGetValue(got, CFSTR("sampleNow")), kCFNumberFloat64Type, &snow);
    CFNumberGetValue(CFDictionaryGetValue(got, CFSTR("lastHoldSeconds")), kCFNumberFloat64Type, &lastHold);
    CFNumberGetValue(CFDictionaryGetValue(got, CFSTR("seed")), kCFNumberFloat64Type, &seedNow); CFRelease(got);
    CHECK(lastHold > 0.55 && lastHold < 0.8, "freeze lasted %.3f s", lastHold);
    printf("   after freeze: sampleNow %.0f (frozen near %.0f), seed %.0f (was %llu)\n", snow, fs0, seedNow, fseed0);
    CHECK(seedNow > fseed0, "seed bumped after freeze");
    // config hold: request, then Perform blocks until released
    atomic_store(&gRequestedChange, 0); SETHOLD(2); CHECK(hs == 0, "config hold accepted");
    usleep(100000); CHECK(atomic_load(&gRequestedChange) == 1, "config change (hold) requested (%llu)", (unsigned long long)atomic_load(&gRequestedChange));
    __block double performSecs = -1;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(0, 0), ^{ UInt64 t = mach_absolute_time(); I->PerformDeviceConfigurationChange(drv, kDev, 1, NULL); performSecs = (mach_absolute_time() - t) / gTicksPerSec; dispatch_semaphore_signal(done); });
    usleep(400000);
    // property reads work while it blocks
    a.mSelector = kAudioDevicePropertyNominalSampleRate; sz = sizeof r;
    CHECK(I->GetPropertyData(drv, kDev, 0, &a, 0, NULL, sz, &sz, &r) == 0, "nominal rate readable during the hold");
    SETHOLD(0);
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    CHECK(performSecs > 0.35 && performSecs < 0.6, "config hold blocked %.3f s until released", performSecs);
    // armed: the next rate change blocks until released
    SETHOLD(3); CHECK(hs == 0, "armed");
    performSecs = -1;
    dispatch_async(dispatch_get_global_queue(0, 0), ^{ UInt64 t = mach_absolute_time(); I->PerformDeviceConfigurationChange(drv, kDev, 48000, NULL); performSecs = (mach_absolute_time() - t) / gTicksPerSec; dispatch_semaphore_signal(done); });
    usleep(300000);
    a.mSelector = kAudioDevicePropertyNominalSampleRate; sz = sizeof r;
    CHECK(I->GetPropertyData(drv, kDev, 0, &a, 0, NULL, sz, &sz, &r) == 0 && r == 48000, "rate already 48k while held (%.0f)", r);
    SETHOLD(0);
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    CHECK(performSecs > 0.25 && performSecs < 0.5, "armed rate change blocked %.3f s until released", performSecs);
    ha.mSelector = 'LShd'; got = NULL; sz = sizeof got; I->GetPropertyData(drv, kDev, 0, &ha, 0, NULL, sz, &sz, &got);
    int hstate = -1; CFNumberGetValue(got, kCFNumberSInt32Type, &hstate); CFRelease(got);
    CHECK(hstate == 0, "hold state back to 0");

    // ---- #91 regression: AbortDeviceConfigurationChange clears wedged hold; detach clears freeze; async PropertiesChanged
    {
        SETHOLD(2); CHECK(hs == 0, "#91 config hold accepted for abort test");
        CHECK(I->AbortDeviceConfigurationChange(drv, kDev, 1, NULL) == 0, "#91 AbortDeviceConfigurationChange succeeds");
        got = NULL; sz = sizeof got; I->GetPropertyData(drv, kDev, 0, &ha, 0, NULL, sz, &sz, &got);
        hstate = -1; CFNumberGetValue(got, kCFNumberSInt32Type, &hstate); CFRelease(got);
        CHECK(hstate == 0, "#91 AbortDeviceConfigurationChange clears kLS_Hold back to 0");

        // Renderer detach (LSac = 0) clears a stale freeze (LShd = 1) and resets + notifies latency
        AudioObjectPropertyAddress aa91 = { 'LSac', kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        AudioObjectPropertyAddress la91 = { 'LSlt', kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        SInt32 p91 = 9191; CFNumberRef np91 = CFNumberCreate(NULL, kCFNumberSInt32Type, &p91);
        I->SetPropertyData(drv, kDev, 0, &aa91, 0, NULL, sizeof np91, &np91); CFRelease(np91);
        SInt32 lat91 = 8192; CFNumberRef nl91 = CFNumberCreate(NULL, kCFNumberSInt32Type, &lat91);
        I->SetPropertyData(drv, kDev, 0, &la91, 0, NULL, sizeof nl91, &nl91); CFRelease(nl91);
        SETHOLD(1); CHECK(hs == 0, "#91 freeze accepted before detach");
        atomic_store(&gLatencyNotified, 0);
        p91 = 0; np91 = CFNumberCreate(NULL, kCFNumberSInt32Type, &p91);
        I->SetPropertyData(drv, kDev, 0, &aa91, 0, NULL, sizeof np91, &np91); CFRelease(np91);
        usleep(100000);
        got = NULL; sz = sizeof got; I->GetPropertyData(drv, kDev, 0, &ha, 0, NULL, sz, &sz, &got);
        hstate = -1; CFNumberGetValue(got, kCFNumberSInt32Type, &hstate); CFRelease(got);
        CHECK(hstate == 0, "#91 renderer detach clears active freeze (holdState == 0)");
        CHECK(atomic_load(&gLatencyNotified) > 0, "#89 renderer detach notifies kAudioDevicePropertyLatency");
    }

    // names and the default-device gate ('LSac')
    {
        AudioObjectPropertyAddress na = { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        CFStringRef nm = NULL; UInt32 nsz = sizeof nm; char nb[256] = "";
        I->GetPropertyData(drv, kDev, 0, &na, 0, NULL, nsz, &nsz, &nm); if(nm) CFStringGetCString(nm, nb, sizeof nb, kCFStringEncodingUTF8);
        CHECK(strcmp(nb, "Nativerate") == 0, "device name is Nativerate (%s)", nb);
        na.mSelector = kAudioObjectPropertyElementName; na.mElement = 1; nm = NULL; nsz = sizeof nm; nb[0] = 0;
        I->GetPropertyData(drv, kDev, 0, &na, 0, NULL, nsz, &nsz, &nm); if(nm) CFStringGetCString(nm, nb, sizeof nb, kCFStringEncodingUTF8);
        CHECK(strcmp(nb, "Left") == 0, "channel 1 is Left (%s)", nb);
        AudioObjectPropertyAddress cb = { kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain };
        UInt32 v = 9, vsz = sizeof v;
        #define CANBE(scope) (cb.mScope = (scope), cb.mSelector = kAudioDevicePropertyDeviceCanBeDefaultDevice, v = 9, vsz = sizeof v, I->GetPropertyData(drv, kDev, 0, &cb, 0, NULL, vsz, &vsz, &v), v)
        CHECK(CANBE(kAudioObjectPropertyScopeOutput) == 0, "not default-able while no renderer is attached");
        AudioObjectPropertyAddress aa = { 'LSac', kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        Boolean st = 0; I->IsPropertySettable(drv, kDev, 0, &aa, &st);
        CHECK(I->HasProperty(drv, kDev, 0, &aa) && st, "'LSac' present and settable");
        SInt32 pid = 4242; CFNumberRef n = CFNumberCreate(NULL, kCFNumberSInt32Type, &pid);
        CHECK(I->SetPropertyData(drv, kDev, 0, &aa, 0, NULL, sizeof n, &n) == 0, "attach pid 4242");
        CFRelease(n);
        CHECK(CANBE(kAudioObjectPropertyScopeOutput) == 1, "default-able output while attached");
        CHECK(CANBE(kAudioObjectPropertyScopeInput) == 0, "never the default input");
        cb.mScope = kAudioObjectPropertyScopeOutput; cb.mSelector = kAudioDevicePropertyDeviceCanBeDefaultSystemDevice; v = 9; vsz = sizeof v;
        I->GetPropertyData(drv, kDev, 0, &cb, 0, NULL, vsz, &vsz, &v);
        CHECK(v == 0, "never the system (alert) device");
        AudioServerPlugInClientInfo other = { 1, 999, false, NULL }, mine = { 2, 4242, false, NULL };
        I->AddDeviceClient(drv, kDev, &mine);
        {   // 'LSio': clients with IO running that are not the attached renderer's process
            AudioObjectPropertyAddress io = { 'LSio', kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
            Boolean iost = 1; I->IsPropertySettable(drv, kDev, 0, &io, &iost);
            CHECK(I->HasProperty(drv, kDev, 0, &io) && !iost, "'LSio' present and read-only");
            #define OTHERSIO() ({ CFNumberRef r_ = NULL; UInt32 z_ = sizeof r_; SInt32 c_ = -1; \
                I->GetPropertyData(drv, kDev, 0, &io, 0, NULL, z_, &z_, &r_); \
                if(r_) { CFNumberGetValue(r_, kCFNumberSInt32Type, &c_); CFRelease(r_); } c_; })
            #define OTHERSRUN() (OTHERSIO() & 0xFFFF)
            #define OTHERSSTARTS() ((OTHERSIO() >> 16) & 0x7FFF)
            I->AddDeviceClient(drv, kDev, &other);
            CHECK(OTHERSRUN() == 0, "'LSio' 0 before any IO");
            CHECK(I->StartIO(drv, kDev, 2) == 0, "StartIO by the attached renderer");
            CHECK(OTHERSRUN() == 0, "'LSio' ignores the attached renderer's own IO");
            CHECK(I->StartIO(drv, kDev, 1) == 0, "StartIO by another app");
            CHECK(OTHERSRUN() == 1, "'LSio' 1 while another app runs IO (%d)", (int)OTHERSRUN());
            CHECK(I->StopIO(drv, kDev, 1) == 0, "StopIO by another app");
            CHECK(OTHERSRUN() == 0, "'LSio' 0 after it stops");
            CHECK(OTHERSSTARTS() == 1, "'LSio' start counter 1 after one start and stop by another app (%d): a short sound still shows", (int)OTHERSSTARTS());
            CHECK(I->StartIO(drv, kDev, 1) == 0, "StartIO by another app again");
            I->RemoveDeviceClient(drv, kDev, &other);
            CHECK(OTHERSRUN() == 0, "'LSio' 0 when that client is removed while running");
            CHECK(I->StopIO(drv, kDev, 1) == 0, "StopIO of the removed client");
            CHECK(I->StopIO(drv, kDev, 2) == 0, "StopIO by the attached renderer");
            I->AddDeviceClient(drv, kDev, &other);
        }
        I->RemoveDeviceClient(drv, kDev, &other);
        CHECK(CANBE(kAudioObjectPropertyScopeOutput) == 1, "another client leaving keeps it");
        I->RemoveDeviceClient(drv, kDev, &mine);
        CHECK(CANBE(kAudioObjectPropertyScopeOutput) == 1, "right after its last client leaves it is still attached (grace)");
        usleep(500000);
        I->AddDeviceClient(drv, kDev, &mine);   // a reconfiguration re-adds the client
        sleep(4);
        CHECK(CANBE(kAudioObjectPropertyScopeOutput) == 1, "client back within the grace: still attached after 4 s");
        I->RemoveDeviceClient(drv, kDev, &mine);
        sleep(4);
        CHECK(CANBE(kAudioObjectPropertyScopeOutput) == 0, "no client for 3 s (a crash): cleared");
        AudioObjectPropertyAddress bl = { kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        UInt32 bz = 0; I->GetPropertyDataSize(drv, kAudioObjectPlugInObject, 0, &bl, 0, NULL, &bz);
        CHECK(bz == 0, "device withdrawn after the crash-detach (device list size %u)", bz);
        sleep(3);
        bz = 0; I->GetPropertyDataSize(drv, kAudioObjectPlugInObject, 0, &bl, 0, NULL, &bz);
        CHECK(bz == sizeof(AudioObjectID), "device back 2 s later (device list size %u)", bz);
        AudioObjectPropertyAddress ol = { kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        AudioObjectID objs[16]; UInt32 oz = sizeof objs; I->GetPropertyData(drv, kDev, 0, &ol, 0, NULL, oz, &oz, objs);
        UInt32 dz = 0; I->GetPropertyDataSize(drv, kDev, 0, &ol, 0, NULL, &dz);
        CHECK(oz == 4 * sizeof(AudioObjectID) && dz == oz && objs[0] == 4 && objs[1] == 8 && objs[2] == 9 && objs[3] == 10, "device publishes 2 streams + output volume/mute only");
        ol.mSelector = kAudioObjectPropertyControlList; oz = sizeof objs; I->GetPropertyData(drv, kDev, 0, &ol, 0, NULL, oz, &oz, objs);
        CHECK(oz == 2 * sizeof(AudioObjectID) && objs[0] == 9 && objs[1] == 10, "controls: output volume + mute");
        {   // the volume control applies no gain, so it must never read above 0 dB; linear in dB like the engine
            AudioObjectPropertyAddress va = { kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
            Float32 f = 99; UInt32 fz = sizeof f;
            I->GetPropertyData(drv, 9, 0, &va, 0, NULL, fz, &fz, &f);
            CHECK(f == 0.0f, "volume at full scale reads 0 dB (read %.2f)", f);
            AudioValueRange r = { 0, 0 }; UInt32 rz = sizeof r; va.mSelector = kAudioLevelControlPropertyDecibelRange;
            I->GetPropertyData(drv, 9, 0, &va, 0, NULL, rz, &rz, &r);
            CHECK(r.mMinimum == -64.0 && r.mMaximum == 0.0, "volume range -64..0 dB (%.1f..%.1f)", r.mMinimum, r.mMaximum);
            va.mSelector = kAudioLevelControlPropertyConvertScalarToDecibels; f = 0.6641f; fz = sizeof f;
            I->GetPropertyData(drv, 9, 0, &va, 0, NULL, fz, &fz, &f);
            CHECK(fabsf(f + 21.5f) < 0.01f, "scalar 0.6641 -> -21.5 dB, the engine's mapping (%.2f)", f);
            va.mSelector = kAudioLevelControlPropertyConvertDecibelsToScalar; f = 6.0f; fz = sizeof f;
            I->GetPropertyData(drv, 9, 0, &va, 0, NULL, fz, &fz, &f);
            CHECK(f == 1.0f, "+6 dB clamps to scalar 1 (0 dB) (%.4f)", f);
            va.mSelector = kAudioLevelControlPropertyScalarValue; f = 0.5f;
            I->SetPropertyData(drv, 9, 0, &va, 0, NULL, sizeof f, &f);
            va.mSelector = kAudioLevelControlPropertyDecibelValue; fz = sizeof f;
            I->GetPropertyData(drv, 9, 0, &va, 0, NULL, fz, &fz, &f);
            CHECK(f == -32.0f, "scalar 0.5 reads -32 dB (%.2f)", f);
            va.mSelector = kAudioLevelControlPropertyScalarValue; f = 1.0f;
            I->SetPropertyData(drv, 9, 0, &va, 0, NULL, sizeof f, &f);
        }
        pid = 4242; n = CFNumberCreate(NULL, kCFNumberSInt32Type, &pid); I->SetPropertyData(drv, kDev, 0, &aa, 0, NULL, sizeof n, &n); CFRelease(n);
        pid = 0; n = CFNumberCreate(NULL, kCFNumberSInt32Type, &pid); I->SetPropertyData(drv, kDev, 0, &aa, 0, NULL, sizeof n, &n); CFRelease(n);
        CHECK(CANBE(kAudioObjectPropertyScopeOutput) == 0, "detach (0) clears it");
        {   // 1.2.1: a clean detach with another app still on the device withdraws it for a moment
            AudioServerPlugInClientInfo browser = { 21, 777, false, NULL }, rend = { 22, 4242, false, NULL };
            I->AddDeviceClient(drv, kDev, &browser); I->AddDeviceClient(drv, kDev, &rend);
            pid = 4242; n = CFNumberCreate(NULL, kCFNumberSInt32Type, &pid); I->SetPropertyData(drv, kDev, 0, &aa, 0, NULL, sizeof n, &n); CFRelease(n);
            atomic_store(&gSetPropThread, (uintptr_t)pthread_self());
            atomic_store(&gSyncPropChangedCount, 0);
            atomic_store(&gInSetProp, 1);
            pid = 0; n = CFNumberCreate(NULL, kCFNumberSInt32Type, &pid); I->SetPropertyData(drv, kDev, 0, &aa, 0, NULL, sizeof n, &n); CFRelease(n);
            atomic_store(&gInSetProp, 0);
            CHECK(atomic_load(&gSyncPropChangedCount) == 0, "#91 LS_BlinkDevice dispatches PropertiesChanged asynchronously (same-thread calls %d)", atomic_load(&gSyncPropChangedCount));
            UInt32 bz2 = 9; I->GetPropertyDataSize(drv, kAudioObjectPlugInObject, 0, &bl, 0, NULL, &bz2);
            CHECK(bz2 == 0, "clean detach with another client: device withdrawn (device list size %u)", bz2);
            sleep(3); bz2 = 0; I->GetPropertyDataSize(drv, kAudioObjectPlugInObject, 0, &bl, 0, NULL, &bz2);
            CHECK(bz2 == sizeof(AudioObjectID), "and back 2 s later (device list size %u)", bz2);
            I->RemoveDeviceClient(drv, kDev, &browser); I->RemoveDeviceClient(drv, kDev, &rend);
            pid = 4242; n = CFNumberCreate(NULL, kCFNumberSInt32Type, &pid); I->SetPropertyData(drv, kDev, 0, &aa, 0, NULL, sizeof n, &n); CFRelease(n);
            atomic_store(&gSetPropThread, (uintptr_t)pthread_self());
            atomic_store(&gSyncPropChangedCount, 0);
            atomic_store(&gInSetProp, 1);
            pid = 0; n = CFNumberCreate(NULL, kCFNumberSInt32Type, &pid); I->SetPropertyData(drv, kDev, 0, &aa, 0, NULL, sizeof n, &n); CFRelease(n);
            atomic_store(&gInSetProp, 0);
            CHECK(atomic_load(&gSyncPropChangedCount) == 0, "#91 LS_BlinkDevice dispatches PropertiesChanged asynchronously (same-thread calls %d)", atomic_load(&gSyncPropChangedCount));
            bz2 = 9; I->GetPropertyDataSize(drv, kAudioObjectPlugInObject, 0, &bl, 0, NULL, &bz2);
            CHECK(bz2 == sizeof(AudioObjectID), "clean detach with no other client: device stays (device list size %u)", bz2);
        }
    }

    // ---- #103 / #104 regressions: firmware version, NaN volume rejection, rapid A->B->A rate change, right-channel peak, factory UUID
    {
        // 1. Factory rejects wrong UUID
        CFUUIDRef badUUID = CFUUIDCreateFromString(NULL, CFSTR("00000000-0000-0000-0000-000000000000"));
        CHECK(factory(NULL, badUUID) == NULL, "#104 LSOutput_Create rejects unknown type UUID");
        CFRelease(badUUID);

        // 2. Firmware version matches Info.plist ("1.4.1")
        AudioObjectPropertyAddress fwa = { kAudioObjectPropertyFirmwareVersion, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        CFStringRef fw = NULL; UInt32 fwsz = sizeof fw; char fwb[64] = "";
        OSStatus fwst = I->GetPropertyData(drv, 2 /* kObjectID_Box */, 0, &fwa, 0, NULL, fwsz, &fwsz, &fw);
        if(fw) { CFStringGetCString(fw, fwb, sizeof fwb, kCFStringEncodingUTF8); CFRelease(fw); }
        CHECK(fwst == 0 && strcmp(fwb, "1.4.1") == 0, "#104 firmware version matches Info.plist 1.4.1 (got %s)", fwb);

        // 3. NaN / Inf volume values are rejected and do not poison gVolume_*_Master_Value
        AudioObjectPropertyAddress va = { kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        Float32 vBefore = 0.5f;
        I->SetPropertyData(drv, 9, 0, &va, 0, NULL, sizeof vBefore, &vBefore);
        Float32 vNan = NAN, vInf = INFINITY;
        CHECK(I->SetPropertyData(drv, 9, 0, &va, 0, NULL, sizeof vNan, &vNan) != 0, "#103 NaN scalar volume rejected");
        CHECK(I->SetPropertyData(drv, 9, 0, &va, 0, NULL, sizeof vInf, &vInf) != 0, "#103 Inf scalar volume rejected");
        va.mSelector = kAudioLevelControlPropertyDecibelValue;
        CHECK(I->SetPropertyData(drv, 9, 0, &va, 0, NULL, sizeof vNan, &vNan) != 0, "#103 NaN dB volume rejected");
        va.mSelector = kAudioLevelControlPropertyScalarValue;
        Float32 vAfter = -1.0f; UInt32 vsz = sizeof vAfter;
        I->GetPropertyData(drv, 9, 0, &va, 0, NULL, vsz, &vsz, &vAfter);
        CHECK(fabsf(vAfter - 0.5f) < 1e-5f, "#103 volume unchanged after NaN/Inf rejection (got %.4f)", vAfter);
        Float32 vRestore = 1.0f;
        I->SetPropertyData(drv, 9, 0, &va, 0, NULL, sizeof vRestore, &vRestore);

        // 4. Rapid A -> B -> A rate switch before PerformDeviceConfigurationChange runs is NOT dropped
        AudioObjectPropertyAddress nra = { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        Float64 curR = 0; UInt32 rsz = sizeof curR;
        I->GetPropertyData(drv, kDev, 0, &nra, 0, NULL, rsz, &rsz, &curR);
        Float64 rateB = (curR == 96000.0) ? 44100.0 : 96000.0;
        atomic_store(&gRequestedChange, 0);
        I->SetPropertyData(drv, kDev, 0, &nra, 0, NULL, sizeof rateB, &rateB);
        usleep(50000);
        CHECK((atomic_load(&gRequestedChange) & 0xFFFFFFFFULL) == (UInt64)rateB, "#103 rate change A->B requested (%llu)", (unsigned long long)atomic_load(&gRequestedChange));
        atomic_store(&gRequestedChange, 0);
        I->SetPropertyData(drv, kDev, 0, &nra, 0, NULL, sizeof curR, &curR);
        usleep(50000);
        CHECK((atomic_load(&gRequestedChange) & 0xFFFFFFFFULL) == (UInt64)curR, "#103 rapid rate return B->A not dropped (%llu, expected %.0f)", (unsigned long long)atomic_load(&gRequestedChange), curR);
        // Settle config change back to curR
        I->PerformDeviceConfigurationChange(drv, kDev, atomic_load(&gRequestedChange), NULL);

        // 4b. An aborted rate change must not wedge its target rate: the same rate can be requested again
        atomic_store(&gRequestedChange, 0);
        I->SetPropertyData(drv, kDev, 0, &nra, 0, NULL, sizeof rateB, &rateB);
        usleep(50000);
        CHECK((atomic_load(&gRequestedChange) & 0xFFFFFFFFULL) == (UInt64)rateB, "#144 rate change to %.0f requested", rateB);
        CHECK(I->AbortDeviceConfigurationChange(drv, kDev, atomic_load(&gRequestedChange), NULL) == 0, "#144 abort of the rate change succeeds");
        atomic_store(&gRequestedChange, 0);
        I->SetPropertyData(drv, kDev, 0, &nra, 0, NULL, sizeof rateB, &rateB);
        usleep(50000);
        CHECK((atomic_load(&gRequestedChange) & 0xFFFFFFFFULL) == (UInt64)rateB, "#144 same rate requested again after abort (%llu, expected %.0f)", (unsigned long long)atomic_load(&gRequestedChange), rateB);
        I->AbortDeviceConfigurationChange(drv, kDev, atomic_load(&gRequestedChange), NULL);

        // 4c. Rapid A -> B -> A -> B ... requests reach the host in the order they were made
        // (batches of 8; the host finishes each batch, so the outstanding table never fills)
        {
            enum { kBatches = 50, kPer = 8 };
            int total = 0, bad = 0;
            for(int bt = 0; bt < kBatches; bt++) {
                atomic_store(&gReqLogRes, 0); atomic_store(&gReqLogN, 0);
                for(int i = 0; i < kPer; i++) {
                    Float64 want = (i % 2 == 0) ? rateB : curR;
                    I->SetPropertyData(drv, kDev, 0, &nra, 0, NULL, sizeof want, &want);
                }
                for(int w = 0; w < 200 && atomic_load(&gReqLogN) < kPer; w++) usleep(1000);
                int n = atomic_load(&gReqLogN);
                for(int i = 0; i < n && i < kPer; i++) {
                    UInt64 want = (i % 2 == 0) ? (UInt64)rateB : (UInt64)curR;
                    if((atomic_load(&gReqLog[i]) & 0xFFFFFFFFULL) != want) bad++;
                }
                total += n;
                for(int i = n - 1; i >= 0; i--) I->AbortDeviceConfigurationChange(drv, kDev, atomic_load(&gReqLog[i]), NULL);
            }
            CHECK(total == kBatches * kPer && bad == 0, "#144 %d rapid rate requests arrive in order (%d logged, %d out of order)", (int)(kBatches * kPer), total, bad);
        }

        // 4e. A full outstanding table rejects the new request and keeps every live one
        {
            Float64 two[2] = { rateB, curR };
            atomic_store(&gReqLogRes, 0); atomic_store(&gReqLogN, 0);
            OSStatus last = 0; int ok = 0;
            for(int i = 0; i < 17; i++) {
                last = I->SetPropertyData(drv, kDev, 0, &nra, 0, NULL, sizeof two[0], &two[i % 2]);
                if(last == 0) ok++;
            }
            for(int w = 0; w < 300 && atomic_load(&gReqLogN) < 16; w++) usleep(1000);
            usleep(20000);
            CHECK(ok == 16 && last != 0, "#144 17th outstanding rate request is rejected (%d accepted)", ok);
            CHECK(atomic_load(&gReqLogN) == 16, "#144 rejected request never reached the host (%d logged)", (int)atomic_load(&gReqLogN));
            int n = atomic_load(&gReqLogN);
            for(int i = n - 1; i >= 0; i--) I->AbortDeviceConfigurationChange(drv, kDev, atomic_load(&gReqLog[i]), NULL);
            atomic_store(&gReqLogRes, 0); atomic_store(&gReqLogN, 0);
            I->SetPropertyData(drv, kDev, 0, &nra, 0, NULL, sizeof two[0], &two[0]);
            usleep(50000);
            CHECK(atomic_load(&gReqLogN) == 1, "#144 rate requests work again after the table drains (%d logged)", (int)atomic_load(&gReqLogN));
            I->AbortDeviceConfigurationChange(drv, kDev, atomic_load(&gReqLog[0]), NULL);
        }

        // 4d. An older request's abort must not clear a newer request for the same rate (B, C, B, abort first B, then ask for A)
        {
            Float64 rateC = (curR != 48000.0 && rateB != 48000.0) ? 48000.0 : 88200.0;
            I->PerformDeviceConfigurationChange(drv, kDev, (UInt64)curR, NULL);
            atomic_store(&gReqLogRes, 0); atomic_store(&gReqLogN, 0);
            I->SetPropertyData(drv, kDev, 0, &nra, 0, NULL, sizeof rateB, &rateB);
            I->SetPropertyData(drv, kDev, 0, &nra, 0, NULL, sizeof rateC, &rateC);
            I->SetPropertyData(drv, kDev, 0, &nra, 0, NULL, sizeof rateB, &rateB);
            usleep(100000);
            CHECK(atomic_load(&gReqLogN) == 3, "#144 three requests logged (%d)", (int)atomic_load(&gReqLogN));
            UInt64 firstAction = atomic_load(&gReqLog[0]);
            I->AbortDeviceConfigurationChange(drv, kDev, firstAction, NULL);
            atomic_store(&gRequestedChange, 0);
            I->SetPropertyData(drv, kDev, 0, &nra, 0, NULL, sizeof curR, &curR);
            usleep(50000);
            CHECK((atomic_load(&gRequestedChange) & 0xFFFFFFFFULL) == (UInt64)curR, "#144 old abort did not clear the newer pending request (%llu, expected %.0f)", (unsigned long long)atomic_load(&gRequestedChange), curR);
            for(int i = 0; i < 3 && i < atomic_load(&gReqLogN); i++) I->AbortDeviceConfigurationChange(drv, kDev, atomic_load(&gReqLog[i]), NULL);
            I->AbortDeviceConfigurationChange(drv, kDev, atomic_load(&gRequestedChange), NULL);
        }

        // 5. Right-channel-only audio updates othersPeakRead
        AudioServerPlugInClientInfo otherC = { 701, 7701, false, NULL };
        I->AddDeviceClient(drv, kDev, &otherC);
        AudioObjectPropertyAddress ma = { 'LSmx', kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        SInt32 mpid = 9999; CFNumberRef mn = CFNumberCreate(NULL, kCFNumberSInt32Type, &mpid);
        I->SetPropertyData(drv, kDev, 0, &ma, 0, NULL, sizeof mn, &mn); CFRelease(mn);
        // Drain any prior peak
        a.mSelector = 'LSst'; got = NULL; sz = sizeof got; I->GetPropertyData(drv, kDev, 0, &a, 0, NULL, sz, &sz, &got);
        if(got) CFRelease(got);
        float rightOnly[256 * 2], readOut[256 * 4];
        for(int i = 0; i < 256; i++) { rightOnly[i * 2] = 0.0f; rightOnly[i * 2 + 1] = 0.75f; }
        cyc.mOutputTime.mSampleTime = 500000.0;
        cyc.mInputTime.mSampleTime = 500000.0;
        I->DoIOOperation(drv, kDev, kOut, 701, kAudioServerPlugInIOOperationProcessOutput, 256, &cyc, rightOnly, NULL);
        I->DoIOOperation(drv, kDev, kIn, 1, kAudioServerPlugInIOOperationReadInput, 256, &cyc, readOut, NULL);
        got = NULL; sz = sizeof got; I->GetPropertyData(drv, kDev, 0, &a, 0, NULL, sz, &sz, &got);
        double peakRead = 0.0;
        if(got) { CFNumberGetValue(CFDictionaryGetValue(got, CFSTR("othersPeakRead")), kCFNumberFloat64Type, &peakRead); CFRelease(got); }
        CHECK(fabs(peakRead - 0.75) < 0.01, "#103 othersPeakRead captures right-channel-only signal (got %.3f)", peakRead);
        mpid = 0; mn = CFNumberCreate(NULL, kCFNumberSInt32Type, &mpid);
        I->SetPropertyData(drv, kDev, 0, &ma, 0, NULL, sizeof mn, &mn); CFRelease(mn);
        I->RemoveDeviceClient(drv, kDev, &otherC);
    }

    CHECK(I->StopIO(drv, kDev, 1) == 0, "StopIO");
    printf(gFail ? "\n%d FAILED\n" : "\nall passed\n", gFail);
    return gFail != 0;
}
