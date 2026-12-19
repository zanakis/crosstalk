#import <AVFoundation/AVFoundation.h>
#import <Cocoa/Cocoa.h>
#import <CoreAudio/CoreAudio.h>
#import <ServiceManagement/ServiceManagement.h>
#include <math.h>
#include <stdatomic.h>

#define RING (1u << 16)

#pragma mark - Core Audio helpers

static AudioObjectPropertyAddress addr(AudioObjectPropertySelector sel, AudioObjectPropertyScope scope) {
    return (AudioObjectPropertyAddress){sel, scope, kAudioObjectPropertyElementMain};
}

static UInt32 u32(AudioObjectID dev, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope) {
    UInt32 v = 0, size = sizeof v;
    AudioObjectPropertyAddress a = addr(sel, scope);
    AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, &v);
    return v;
}

static double sampleRate(AudioObjectID dev) {
    Float64 v = 0;
    UInt32 size = sizeof v;
    AudioObjectPropertyAddress a = addr(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal);
    AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, &v);
    return v;
}

static NSString *str(AudioObjectID dev, AudioObjectPropertySelector sel) {
    CFStringRef s = NULL;
    UInt32 size = sizeof s;
    AudioObjectPropertyAddress a = addr(sel, kAudioObjectPropertyScopeGlobal);
    if (AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, &s) != noErr || !s) return @"";
    return CFBridgingRelease(s);
}

static UInt32 channels(AudioObjectID dev, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress a = addr(kAudioDevicePropertyStreamConfiguration, scope);
    UInt32 size = 0, n = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, NULL, &size) != noErr || size == 0) return 0;
    AudioBufferList *l = malloc(size);
    if (AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, l) == noErr)
        for (UInt32 i = 0; i < l->mNumberBuffers; i++) n += l->mBuffers[i].mNumberChannels;
    free(l);
    return n;
}

static NSArray<NSNumber *> *idList(AudioObjectID obj, AudioObjectPropertySelector sel) {
    AudioObjectPropertyAddress a = addr(sel, kAudioObjectPropertyScopeGlobal);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(obj, &a, 0, NULL, &size) != noErr || size == 0) return @[];
    AudioObjectID *ids = malloc(size);
    NSMutableArray *out = [NSMutableArray array];
    if (AudioObjectGetPropertyData(obj, &a, 0, NULL, &size, ids) == noErr)
        for (UInt32 i = 0; i < size / sizeof *ids; i++) [out addObject:@(ids[i])];
    free(ids);
    return out;
}

@interface Dev : NSObject
@property AudioObjectID oid;
@property NSString *uid, *name;
@property UInt32 transport;
@property BOOL bluetooth;
@end
@implementation Dev
@end

static Dev *makeDev(AudioObjectID oid) {
    Dev *d = [Dev new];
    d.oid = oid;
    d.uid = str(oid, kAudioDevicePropertyDeviceUID);
    d.name = str(oid, kAudioObjectPropertyName);
    d.transport = u32(oid, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal);
    d.bluetooth = d.transport == kAudioDeviceTransportTypeBluetooth || d.transport == kAudioDeviceTransportTypeBluetoothLE;
    return d;
}

static NSArray<Dev *> *devices(AudioObjectPropertyScope scope) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSNumber *n in idList(kAudioObjectSystemObject, kAudioHardwarePropertyDevices))
        if (channels(n.unsignedIntValue, scope) > 0) [out addObject:makeDev(n.unsignedIntValue)];
    return out;
}

static Dev *byUID(NSArray<Dev *> *list, NSString *uid) {
    for (Dev *d in list) if ([d.uid isEqualToString:uid]) return d;
    return nil;
}

static double reportedLatencyMs(AudioObjectID dev, AudioObjectPropertyScope scope) {
    double frames = u32(dev, kAudioDevicePropertyLatency, scope) + u32(dev, kAudioDevicePropertySafetyOffset, scope)
                  + u32(dev, kAudioDevicePropertyBufferFrameSize, scope);
    AudioObjectPropertyAddress a = addr(kAudioDevicePropertyStreams, scope);
    AudioStreamID s[8];
    UInt32 size = sizeof s;
    if (AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, s) == noErr && size >= sizeof s[0])
        frames += u32(s[0], kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal);
    double r = sampleRate(dev);
    return r > 0 ? frames / r * 1000 : 0;
}

#pragma mark - Route: one microphone into one headset

typedef struct Route {
    AudioObjectID in, out;
    AudioDeviceIOProcID inProc, outProc;
    float ring[RING];
    _Atomic uint64_t written;
    _Atomic double inRate, outRate;
    _Atomic uint32_t inFrames;
    _Atomic float env, gain, gateLevel, outPeak;
    _Atomic uint64_t inCalls, outCalls, underruns, crossings, outFramesTotal;
    _Atomic bool silent;
    struct Route *rival;
    double pos, fillAvg;
    bool primed;
    float gate, last;
    double hold;
} Route;

static OSStatus onInput(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in, const AudioTimeStamp *inTime,
                        AudioBufferList *out, const AudioTimeStamp *outTime, void *ctx) {
    Route *r = ctx;
    if (!in || in->mNumberBuffers == 0 || !in->mBuffers[0].mData) return noErr;
    UInt32 ch = in->mBuffers[0].mNumberChannels;
    if (ch == 0) return noErr;
    const float *src = in->mBuffers[0].mData;
    UInt32 n = in->mBuffers[0].mDataByteSize / (sizeof(float) * ch);
    uint64_t w = atomic_load_explicit(&r->written, memory_order_relaxed);
    float sum = 0;
    for (UInt32 i = 0; i < n; i++) {
        float s = src[i * ch];
        r->ring[(w + i) & (RING - 1)] = s;
        sum += s * s;
    }
    atomic_store_explicit(&r->written, w + n, memory_order_release);
    float rms = n ? sqrtf(sum / n) : 0, env = atomic_load(&r->env);
    float secs = (float)(n / fmax(atomic_load(&r->inRate), 8000));
    float k = 1 - expf(-secs / (rms > env ? 0.008f : 0.12f));
    atomic_store(&r->env, env + (rms - env) * k);
    atomic_store(&r->inFrames, n);
    atomic_fetch_add(&r->inCalls, 1);
    return noErr;
}

static OSStatus onOutput(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in, const AudioTimeStamp *inTime,
                         AudioBufferList *out, const AudioTimeStamp *outTime, void *ctx) {
    Route *r = ctx;
    if (!out || out->mNumberBuffers == 0 || out->mBuffers[0].mNumberChannels == 0) return noErr;
    UInt32 n = out->mBuffers[0].mDataByteSize / (sizeof(float) * out->mBuffers[0].mNumberChannels);
    double inRate = atomic_load(&r->inRate), outRate = atomic_load(&r->outRate);
    if (inRate < 1 || outRate < 1) return noErr;
    double step = inRate / outRate, need = n * step;
    double target = fmax(atomic_load(&r->inFrames), need) + need + 0.008 * inRate;
    double w = (double)atomic_load_explicit(&r->written, memory_order_acquire);
    double fill = w - r->pos;
    if (!r->primed && w >= target) {
        r->pos = w - target;
        r->fillAvg = fill = target;
        r->primed = true;
    } else if (r->primed && fill > target * 3 + 0.05 * inRate) {
        r->pos = w - target;
        r->fillAvg = fill = target;
    }
    // Two devices never share a clock, so the read speed follows the buffer level.
    r->fillAvg += (fill - r->fillAvg) * 0.02;
    step *= 1 + fmax(-0.004, fmin(0.004, (r->fillAvg - target) / target * 0.004));

    float env = atomic_load(&r->env), level = atomic_load(&r->gateLevel);
    bool open = env > level;
    if (open && r->rival && level > 0) open = env > 0.6f * atomic_load(&r->rival->env);
    if (open) r->hold = 0.35; else r->hold -= n / outRate;
    float want = (level <= 0 || r->hold > 0) ? 1 : 0;
    float slew = (float)(1 / (outRate * (want > r->gate ? 0.005 : 0.08)));
    float gain = atomic_load(&r->gain), peak = 0;
    bool silent = atomic_load(&r->silent);
    uint64_t cross = 0;

    for (UInt32 i = 0; i < n; i++) {
        float s = 0;
        if (r->primed) {
            if (r->pos + 3 > w) {
                r->primed = false;
                atomic_fetch_add(&r->underruns, 1);
            } else {
                uint64_t p = (uint64_t)r->pos;
                float t = (float)(r->pos - (double)p);
                float a = r->ring[(p - 1) & (RING - 1)], b = r->ring[p & (RING - 1)];
                float c = r->ring[(p + 1) & (RING - 1)], d = r->ring[(p + 2) & (RING - 1)];
                s = b + 0.5f * t * (c - a + t * (2 * a - 5 * b + 4 * c - d + t * (3 * (b - c) + d - a)));
                r->pos += step;
            }
        }
        r->gate += fmaxf(-slew, fminf(slew, want - r->gate));
        s = tanhf(s * gain * r->gate);
        peak = fmaxf(peak, fabsf(s));
        if (r->last <= 0 && s > 0) cross++;
        r->last = s;
        if (silent) s = 0;
        for (UInt32 b = 0; b < out->mNumberBuffers; b++) {
            UInt32 ch = out->mBuffers[b].mNumberChannels;
            float *dst = out->mBuffers[b].mData;
            if (dst && (i + 1) * ch * sizeof(float) <= out->mBuffers[b].mDataByteSize)
                for (UInt32 c = 0; c < ch; c++) dst[i * ch + c] = s;
        }
    }
    atomic_store(&r->outPeak, peak);
    atomic_fetch_add(&r->crossings, cross);
    atomic_fetch_add(&r->outFramesTotal, n);
    atomic_fetch_add(&r->outCalls, 1);
    return noErr;
}

static void refreshRates(Route *r) {
    atomic_store(&r->inRate, sampleRate(r->in));
    atomic_store(&r->outRate, sampleRate(r->out));
}

static void askForSmallBuffer(AudioObjectID dev) {
    AudioObjectPropertyAddress a = addr(kAudioDevicePropertyBufferFrameSizeRange, kAudioObjectPropertyScopeGlobal);
    AudioValueRange range = {0};
    UInt32 size = sizeof range, want = 256;
    if (AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, &range) == noErr) want = (UInt32)fmax(range.mMinimum, fmin(range.mMaximum, want));
    a.mSelector = kAudioDevicePropertyBufferFrameSize;
    AudioObjectSetPropertyData(dev, &a, 0, NULL, sizeof want, &want);
}

static void stopRoute(Route *r) {
    if (r->inProc) { AudioDeviceStop(r->in, r->inProc); AudioDeviceDestroyIOProcID(r->in, r->inProc); r->inProc = NULL; }
    if (r->outProc) { AudioDeviceStop(r->out, r->outProc); AudioDeviceDestroyIOProcID(r->out, r->outProc); r->outProc = NULL; }
}

static OSStatus startRoute(Route *r, AudioObjectID in, AudioObjectID out) {
    stopRoute(r);
    r->in = in;
    r->out = out;
    r->primed = false;
    r->pos = r->fillAvg = r->hold = 0;
    r->gate = 0;
    atomic_store(&r->written, 0);
    atomic_store(&r->env, 0);
    askForSmallBuffer(in);
    askForSmallBuffer(out);
    refreshRates(r);
    OSStatus e = AudioDeviceCreateIOProcID(in, onInput, r, &r->inProc);
    if (!e) e = AudioDeviceStart(in, r->inProc);
    if (!e) e = AudioDeviceCreateIOProcID(out, onOutput, r, &r->outProc);
    if (!e) e = AudioDeviceStart(out, r->outProc);
    if (e) stopRoute(r);
    return e;
}

static Route *newRoute(void) {
    Route *r = calloc(1, sizeof *r);
    atomic_store(&r->gain, 2.0f);
    atomic_store(&r->gateLevel, 0.004f);
    return r;
}

#pragma mark - Menu bar app

@interface App : NSObject <NSApplicationDelegate, NSMenuDelegate>
@end

@implementation App {
    NSStatusItem *item;
    Route *route[2];
    BOOL talking;
    NSString *problem;
    uint64_t seenIn[2], seenOut[2];
    int stalled[2];
    NSString *headsetUID[2];
}

- (NSArray<Dev *> *)headsets {
    NSArray<Dev *> *outs = devices(kAudioObjectPropertyScopeOutput);
    AudioObjectID def = u32(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal);
    NSMutableArray *found = [NSMutableArray array];
    for (NSNumber *n in idList(def, kAudioAggregateDevicePropertyActiveSubDeviceList)) {
        Dev *d = byUID(outs, str(n.unsignedIntValue, kAudioDevicePropertyDeviceUID));
        if (d && d.transport != kAudioDeviceTransportTypeBuiltIn && !byUID(found, d.uid)) [found addObject:d];
    }
    for (Dev *d in outs) if (found.count < 2 && d.bluetooth && !byUID(found, d.uid)) [found addObject:d];
    // A headset on a cable can show up twice; the wired one has far less delay.
    for (NSUInteger i = 0; i < found.count; i++)
        for (Dev *d in outs)
            if ([found[i] bluetooth] && d.transport == kAudioDeviceTransportTypeUSB && [d.name isEqualToString:[found[i] name]] && !byUID(found, d.uid)) found[i] = d;
    return found.count > 2 ? [found subarrayWithRange:NSMakeRange(0, 2)] : found;
}

- (NSArray<Dev *> *)mics {
    return [devices(kAudioObjectPropertyScopeInput) filteredArrayUsingPredicate:
        [NSPredicate predicateWithBlock:^BOOL(Dev *d, id _) {
            return d.transport != kAudioDeviceTransportTypeVirtual && d.transport != kAudioDeviceTransportTypeAggregate;
        }]];
}

- (Dev *)micForHeadset:(Dev *)h index:(NSUInteger)i mics:(NSArray<Dev *> *)mics {
    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:[@"mic." stringByAppendingString:h.uid]];
    Dev *d = saved ? byUID(mics, saved) : nil;
    if (d) return d;
    for (Dev *m in mics) if (!m.bluetooth && [m.name isEqualToString:h.name]) return m;
    NSMutableArray *clean = [NSMutableArray array];
    NSArray<NSString *> *headNames = [self.headsets valueForKey:@"name"];
    for (Dev *m in mics) if (!m.bluetooth && ![headNames containsObject:m.name]) [clean addObject:m];
    return clean.count ? clean[MIN(i, clean.count - 1)] : nil;
}

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    [NSUserDefaults.standardUserDefaults registerDefaults:@{@"gain": @2.0, @"gate": @YES}];
    route[0] = newRoute();
    route[1] = newRoute();
    item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    item.menu = [NSMenu new];
    item.menu.delegate = self;
    [self showState];
    [NSTimer scheduledTimerWithTimeInterval:0.5 target:self selector:@selector(tick) userInfo:nil repeats:YES];
}

- (void)applicationWillTerminate:(NSNotification *)n { [self stop]; }

- (void)showState {
    NSString *symbol = talking ? @"person.2.wave.2.fill" : @"person.2";
    item.button.image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:talking ? @"Crosstalk on" : @"Crosstalk off"];
}

- (void)applySettings {
    NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
    for (int i = 0; i < 2; i++) {
        atomic_store(&route[i]->gain, [u floatForKey:@"gain"]);
        atomic_store(&route[i]->gateLevel, [u boolForKey:@"gate"] ? 0.004f : 0);
    }
}

- (void)start {
    problem = nil;
    NSArray<Dev *> *heads = self.headsets, *mics = self.mics;
    if (heads.count < 2) { problem = @"Connect two headsets first"; [self stop]; return; }
    Dev *mic[2] = {[self micForHeadset:heads[0] index:0 mics:mics], [self micForHeadset:heads[1] index:1 mics:mics]};
    if (!mic[0] || !mic[1]) { problem = @"No microphone available"; [self stop]; return; }
    [self applySettings];
    BOOL shared = mic[0].oid == mic[1].oid;
    // "Louder wins" only makes sense between two open microphones in the same room.
    BOOL compare = !shared && !mic[0].bluetooth && !mic[1].bluetooth;
    route[0]->rival = compare ? route[1] : NULL;
    route[1]->rival = compare ? route[0] : NULL;
    for (int i = 0; i < 2; i++) {
        OSStatus e = startRoute(route[i], mic[i].oid, heads[1 - i].oid);
        if (e) { problem = [NSString stringWithFormat:@"Could not start %@ (error %d)", mic[i].name, (int)e]; [self stop]; return; }
        headsetUID[i] = heads[i].uid;
        stalled[i] = 0;
    }
    talking = YES;
    [self showState];
}

- (void)stop {
    stopRoute(route[0]);
    stopRoute(route[1]);
    talking = NO;
    [self showState];
}

- (void)toggle {
    if (talking) { [self stop]; return; }
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (ok) [self start];
            else self->problem = @"Allow the microphone in System Settings > Privacy & Security";
        });
    }];
}

// A Bluetooth headset that changes mode can stop calling back or change its sample rate.
- (void)tick {
    if (!talking) return;
    BOOL restart = NO;
    for (int i = 0; i < 2; i++) {
        refreshRates(route[i]);
        uint64_t a = atomic_load(&route[i]->inCalls), b = atomic_load(&route[i]->outCalls);
        stalled[i] = (a == seenIn[i] || b == seenOut[i]) ? stalled[i] + 1 : 0;
        seenIn[i] = a;
        seenOut[i] = b;
        if (stalled[i] >= 6) restart = YES;
    }
    if (restart) [self start];
}

- (NSMenuItem *)add:(NSString *)title to:(NSMenu *)m action:(SEL)a on:(BOOL)on {
    NSMenuItem *i = [m addItemWithTitle:title action:a keyEquivalent:@""];
    i.target = self;
    i.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    return i;
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
    [self add:talking ? @"Stop talking" : @"Talk to each other" to:menu action:@selector(toggle) on:NO];
    if (problem) [menu addItemWithTitle:problem action:nil keyEquivalent:@""];
    [menu addItem:NSMenuItem.separatorItem];
    NSArray<Dev *> *heads = self.headsets, *mics = self.mics;
    if (heads.count < 2) [menu addItemWithTitle:@"Connect two headsets" action:nil keyEquivalent:@""];
    BOOL same = NO;
    if (heads.count == 2) {
        Dev *a = [self micForHeadset:heads[0] index:0 mics:mics], *b = [self micForHeadset:heads[1] index:1 mics:mics];
        same = a && a.oid == b.oid;
    }
    for (NSUInteger i = 0; i < heads.count; i++) {
        Dev *h = heads[i], *cur = [self micForHeadset:h index:i mics:mics];
        NSMenuItem *p = [menu addItemWithTitle:[NSString stringWithFormat:@"%@ speaks into: %@", h.name, cur ? cur.name : @"none"] action:nil keyEquivalent:@""];
        p.submenu = [NSMenu new];
        for (Dev *m in mics) {
            NSMenuItem *c = [self add:m.bluetooth ? [m.name stringByAppendingString:@" (its music drops to call quality)"] : m.name
                                   to:p.submenu action:@selector(pickMic:) on:m.oid == cur.oid];
            c.representedObject = @[h.uid, m.uid];
        }
    }
    if (same) [menu addItemWithTitle:@"One shared mic: you also hear yourselves" action:nil keyEquivalent:@""];
    [menu addItem:NSMenuItem.separatorItem];
    NSMenu *vol = [NSMenu new];
    NSArray *steps = @[@[@"Quiet", @1.0], @[@"Normal", @2.0], @[@"Loud", @4.0], @[@"Very loud", @8.0]];
    for (NSArray *s in steps)
        [self add:s[0] to:vol action:@selector(pickGain:) on:fabsf([u floatForKey:@"gain"] - [s[1] floatValue]) < 0.01].representedObject = s[1];
    [menu addItemWithTitle:@"Voice volume" action:nil keyEquivalent:@""].submenu = vol;
    [self add:@"Silence the mic between sentences" to:menu action:@selector(toggleGate) on:[u boolForKey:@"gate"]];
    [self add:@"Open at login" to:menu action:@selector(toggleLogin) on:SMAppService.mainAppService.status == SMAppServiceStatusEnabled];
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"Quit Crosstalk" action:@selector(terminate:) keyEquivalent:@"q"];
}

- (void)pickMic:(NSMenuItem *)i {
    NSArray *v = i.representedObject;
    [NSUserDefaults.standardUserDefaults setObject:v[1] forKey:[@"mic." stringByAppendingString:v[0]]];
    if (talking) [self start];
}

- (void)pickGain:(NSMenuItem *)i {
    [NSUserDefaults.standardUserDefaults setObject:i.representedObject forKey:@"gain"];
    [self applySettings];
}

- (void)toggleLogin {
    SMAppService *s = SMAppService.mainAppService;
    NSError *err = nil;
    if (s.status == SMAppServiceStatusEnabled) [s unregisterAndReturnError:&err];
    else [s registerAndReturnError:&err];
    if (err) problem = err.localizedDescription;
}

- (void)toggleGate {
    NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
    [u setBool:![u boolForKey:@"gate"] forKey:@"gate"];
    [self applySettings];
}
@end

#pragma mark - Command line checks

static OSStatus onTone(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in, const AudioTimeStamp *inTime,
                       AudioBufferList *out, const AudioTimeStamp *outTime, void *ctx) {
    static double phase;
    double step = 2 * M_PI * 440 / *(double *)ctx;
    UInt32 ch = out->mBuffers[0].mNumberChannels, n = out->mBuffers[0].mDataByteSize / (sizeof(float) * ch);
    float *d = out->mBuffers[0].mData;
    for (UInt32 i = 0; i < n; i++, phase = fmod(phase + step, 2 * M_PI))
        for (UInt32 c = 0; c < ch; c++) d[i * ch + c] = 0.1f * (float)sin(phase);
    return noErr;
}

static Dev *named(AudioObjectPropertyScope scope, NSString *part) {
    Dev *found = nil;
    for (Dev *d in devices(scope))
        if ([d.name localizedCaseInsensitiveContainsString:part] && (!found || (found.bluetooth && !d.bluetooth))) found = d;
    return found;
}

static int list(void) {
    for (int s = 0; s < 2; s++) {
        AudioObjectPropertyScope scope = s ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeInput;
        for (Dev *d in devices(scope))
            printf("%-4s %-28s %6.0f Hz  %u ch  reported delay %.0f ms%s\n", s ? "out" : "mic", d.name.UTF8String, sampleRate(d.oid),
                   channels(d.oid, scope), reportedLatencyMs(d.oid, scope), d.bluetooth ? "  bluetooth" : "");
    }
    return 0;
}

// --check MIC OUT SECONDS: runs the route with its output muted. A virtual MIC is fed a 440 Hz tone through its own output side.
static int check(NSString *mic, NSString *out, int seconds) {
    Dev *i = named(kAudioObjectPropertyScopeInput, mic), *o = named(kAudioObjectPropertyScopeOutput, out), *t = named(kAudioObjectPropertyScopeOutput, mic);
    if (!i || !o || !t) { fprintf(stderr, "device not found\n"); return 2; }
    printf("microphone permission: %ld (3 = granted)\n", (long)[AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]);
    static double toneRate;
    toneRate = sampleRate(t.oid);
    AudioDeviceIOProcID tone = NULL;
    if (t.transport == kAudioDeviceTransportTypeVirtual) {
        AudioDeviceCreateIOProcID(t.oid, onTone, &toneRate, &tone);
        AudioDeviceStart(t.oid, tone);
    }
    Route *r = newRoute();
    atomic_store(&r->silent, true);
    OSStatus e = startRoute(r, i.oid, o.oid);
    if (e) { fprintf(stderr, "start failed %d\n", (int)e); return 1; }
    for (int s = 0; s < seconds; s++) {
        uint64_t c0 = atomic_load(&r->crossings), f0 = atomic_load(&r->outFramesTotal);
        sleep(1);
        uint64_t c = atomic_load(&r->crossings) - c0, f = atomic_load(&r->outFramesTotal) - f0;
        printf("in %.0f Hz out %.0f Hz  mic level %.4f  out peak %.3f  tone %.1f Hz  buffered %.1f ms  underruns %llu\n", atomic_load(&r->inRate),
               atomic_load(&r->outRate), atomic_load(&r->env), atomic_load(&r->outPeak), f ? c * atomic_load(&r->outRate) / f : 0,
               r->fillAvg / atomic_load(&r->inRate) * 1000, atomic_load(&r->underruns));
        fflush(stdout);
    }
    stopRoute(r);
    if (tone) {
        AudioDeviceStop(t.oid, tone);
        AudioDeviceDestroyIOProcID(t.oid, tone);
    }
    return 0;
}

static NSArray<NSNumber *> *rates(AudioObjectID dev) {
    AudioObjectPropertyAddress a = addr(kAudioDevicePropertyAvailableNominalSampleRates, kAudioObjectPropertyScopeGlobal);
    UInt32 size = 0;
    NSMutableArray *out = [NSMutableArray array];
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, NULL, &size) != noErr || !size) return out;
    AudioValueRange *r = malloc(size);
    if (AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, r) == noErr)
        for (UInt32 i = 0; i < size / sizeof *r; i++) [out addObject:@(r[i].mMinimum)];
    free(r);
    return out;
}

// --multi NAME MAIN OTHER: a public Multi-Output Device clocked by MAIN, made the default output.
static int multi(NSString *name, NSString *mainPart, NSString *otherPart) {
    Dev *m = named(kAudioObjectPropertyScopeOutput, mainPart), *o = named(kAudioObjectPropertyScopeOutput, otherPart);
    if (!m || !o) { fprintf(stderr, "device not found\n"); return 2; }
    NSString *uid = [@"local.crosstalk.multi." stringByAppendingString:[[NSUUID UUID] UUIDString]];
    NSDictionary *desc = @{
        @kAudioAggregateDeviceNameKey: name,
        @kAudioAggregateDeviceUIDKey: uid,
        @kAudioAggregateDeviceIsStackedKey: @1,
        @kAudioAggregateDeviceIsPrivateKey: @0,
        @kAudioAggregateDeviceMainSubDeviceKey: m.uid,
        @kAudioAggregateDeviceClockDeviceKey: m.uid,
        @kAudioAggregateDeviceSubDeviceListKey: @[
            @{@kAudioSubDeviceUIDKey: m.uid, @kAudioSubDeviceDriftCompensationKey: @0},
            @{@kAudioSubDeviceUIDKey: o.uid, @kAudioSubDeviceDriftCompensationKey: @1},
        ],
    };
    AudioObjectID agg = 0;
    OSStatus e = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)desc, &agg);
    if (e) { fprintf(stderr, "create failed %d\n", (int)e); return 1; }
    usleep(500000);
    NSMutableSet *common = [NSMutableSet setWithArray:rates(m.oid)];
    [common intersectSet:[NSSet setWithArray:rates(o.oid)]];
    Float64 rate = [common containsObject:@48000.0] ? 48000 : [common containsObject:@44100.0] ? 44100 : sampleRate(m.oid);
    AudioObjectPropertyAddress a = addr(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal);
    AudioObjectSetPropertyData(agg, &a, 0, NULL, sizeof rate, &rate);
    for (AudioObjectPropertySelector sel = kAudioHardwarePropertyDefaultOutputDevice; ; sel = kAudioHardwarePropertyDefaultSystemOutputDevice) {
        AudioObjectPropertyAddress d = addr(sel, kAudioObjectPropertyScopeGlobal);
        AudioObjectSetPropertyData(kAudioObjectSystemObject, &d, 0, NULL, sizeof agg, &agg);
        if (sel == kAudioHardwarePropertyDefaultSystemOutputDevice) break;
    }
    printf("created %s (id %u) at %.0f Hz: main %s (%s), plus %s; common rates %s\n", name.UTF8String, agg, sampleRate(agg),
           m.name.UTF8String, m.bluetooth ? "bluetooth" : "wired", o.name.UTF8String,
           [[[common allObjects] componentsJoinedByString:@","] UTF8String]);
    return 0;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc > 1 && !strcmp(argv[1], "--list")) return list();
        if (argc > 4 && !strcmp(argv[1], "--check")) return check(@(argv[2]), @(argv[3]), atoi(argv[4]));
        if (argc > 2 && !strcmp(argv[1], "--login")) {
            SMAppService *s = SMAppService.mainAppService;
            NSError *err = nil;
            if (!strcmp(argv[2], "on")) [s registerAndReturnError:&err];
            else if (!strcmp(argv[2], "off")) [s unregisterAndReturnError:&err];
            printf("login item status: %ld (1 = enabled, 2 = needs approval in System Settings)%s%s\n", (long)s.status,
                   err ? "; error: " : "", err ? err.localizedDescription.UTF8String : "");
            return err ? 1 : 0;
        }
        if (argc > 4 && !strcmp(argv[1], "--multi")) return multi(@(argv[2]), @(argv[3]), @(argv[4]));
        App *app = [App new];
        NSApplication.sharedApplication.delegate = app;
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp run];
    }
    return 0;
}
