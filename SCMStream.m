#import "SCPlayer.h"
#import "SCMRender.h"
#import <AudioToolbox/AudioToolbox.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <pthread/pthread.h>
#import <substrate.h>

// Equaliser. AVPlayer plays HLS outside the app's reach and buffers minutes ahead,
// so the audio is taken over at the output instead. SoundCloud redirects every HLS
// part to its own proxy on 127.0.0.1. Remember those addresses, load the same parts
// again around the playing position, decode them and play them through an
// AVAudioEngine that follows the player's clock, while the player itself is silent.
// The player's loading, queue, clock and controls stay native. Whenever our output
// is not demonstrably running, the player gets its volume back.

enum { SCMMaxPackets = 4096, SCMMaxPart = 8*1024*1024, SCMMaxParts = 4096, SCMFrame = 1024 };
static const OSStatus SCMNeedInput = 'more';

// ---- Settings ----

// The stored keys keep the former name, so that nobody loses settings.
static NSString *const eqEnabledKey = @"SCMusicPlusRevanced.equalizer.enabled";
static NSString *const eqPreampKey = @"SCMusicPlusRevanced.equalizer.preamp";
static NSString *const eqGainsKey = @"SCMusicPlusRevanced.equalizer.gains";
static NSString *const eqParametricKey = @"SCMusicPlusRevanced.equalizer.parametric";
static NSString *const eqPointsKey = @"SCMusicPlusRevanced.equalizer.points"; // shape, Hz, dB, Q each

// Main thread only, like everything below that is not marked otherwise.
static SCMEQSettings eqSettings;
static unsigned eqGeneration = 1;
static unsigned eqStrikes; // recent returns to the native sound
static double eqEngageAfter;
static BOOL SCMEQActive(void);
static void SCMWake(void);
static void SCMTick(void);

SCMEQSettings SCMEQCurrent(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        eqSettings.enabled = [defaults boolForKey:eqEnabledKey];
        eqSettings.preamp = SCMEQClamp([defaults doubleForKey:eqPreampKey]);
        NSArray *gains = [defaults arrayForKey:eqGainsKey];
        for (NSUInteger i = 0; i < SCMEQBands; i++) {
            id value = i < gains.count ? gains[i] : nil;
            eqSettings.gains[i] = [value isKindOfClass:NSNumber.class] ? SCMEQClamp([value doubleValue]) : 0;
        }
        eqSettings.parametric = [defaults boolForKey:eqParametricKey];
        NSArray *points = [defaults arrayForKey:eqPointsKey];
        for (NSUInteger i = 0; i < SCMEQBands; i++) {
            eqSettings.points[i] = SCMEQDefaultPoint((int)i);
            NSArray *stored = i < points.count ? points[i] : nil;
            if (![stored isKindOfClass:NSArray.class] || stored.count != 4) continue;
            double value[4];
            BOOL numbers = YES;
            for (NSUInteger k = 0; k < 4; k++) {
                numbers &= [stored[k] isKindOfClass:NSNumber.class];
                value[k] = numbers ? [stored[k] doubleValue] : 0;
            }
            if (numbers) eqSettings.points[i] = SCMEQClampPoint((SCMEQPoint){value[0] == 1 ? SCMEQLowShelf :
                value[0] == 2 ? SCMEQHighShelf : SCMEQPeak,value[1],value[2],value[3]});
        }
    });
    return eqSettings;
}
void SCMEQApply(SCMEQSettings settings) {
    SCMEQCurrent();
    settings.preamp = SCMEQClamp(settings.preamp);
    for (int i = 0; i < SCMEQBands; i++) {
        settings.gains[i] = SCMEQClamp(settings.gains[i]);
        settings.points[i] = SCMEQClampPoint(settings.points[i]);
    }
    eqSettings = settings;
    eqGeneration++;
    eqStrikes = 0;
    eqEngageAfter = 0;
    SCMWake();
    SCMTick();
}
void SCMEQSave(SCMEQSettings settings) {
    SCMEQApply(settings);
    NSMutableArray *gains = [NSMutableArray array], *points = [NSMutableArray array];
    for (int i = 0; i < SCMEQBands; i++) {
        SCMEQPoint p = eqSettings.points[i];
        [gains addObject:@(eqSettings.gains[i])];
        [points addObject:@[@(p.shape),@(p.frequency),@(p.gain),@(p.q)]];
    }
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setBool:eqSettings.enabled forKey:eqEnabledKey];
    [defaults setDouble:eqSettings.preamp forKey:eqPreampKey];
    [defaults setObject:gains forKey:eqGainsKey];
    [defaults setBool:eqSettings.parametric forKey:eqParametricKey];
    [defaults setObject:points forKey:eqPointsKey];
}
// A flat setting changes nothing, so it leaves the native output alone.
static BOOL SCMEQActive(void) {
    SCMEQSettings s = SCMEQCurrent();
    if (!s.enabled) return NO;
    BOOL shaped = fabs(s.preamp) >= .05;
    for (int i = 0; i < SCMEQBands; i++) if (fabs(s.parametric ? s.points[i].gain : s.gains[i]) >= .05) shaped = YES;
    return shaped;
}

// ---- Decoder ----

typedef struct {
    const uint8_t *data;
    const SCMSpan *packets;
    uint32_t index, count;
    AudioStreamPacketDescription description;
    UInt32 channels;
} SCMPacketFeed;
static OSStatus SCMFeedPackets(AudioConverterRef converter, UInt32 *count, AudioBufferList *list,
                               AudioStreamPacketDescription **description, void *context) {
    SCMPacketFeed *feed = context;
    if (feed->index >= feed->count) { *count = 0; return SCMNeedInput; }
    SCMSpan packet = feed->packets[feed->index++];
    feed->description = (AudioStreamPacketDescription){0,0,packet.length};
    list->mBuffers[0] = (AudioBuffer){feed->channels,packet.length,(void *)(feed->data+packet.offset)};
    if (description) *description = &feed->description;
    *count = 1;
    return noErr;
}

// Kept alive across consecutive segments, so that the AAC overlap at each
// boundary is complete.
@interface SCMDecoder : NSObject
- (instancetype)initWithFormat:(SCMAudioFormat)format cookie:(NSData *)cookie;
- (SCMChunk *)decode:(NSData *)segment packets:(const SCMSpan *)packets count:(uint32_t)count start:(int64_t)start;
@end
@implementation SCMDecoder {
    AudioConverterRef _converter;
    UInt32 _channels;
    BOOL _started;
}
- (instancetype)initWithFormat:(SCMAudioFormat)format cookie:(NSData *)cookie {
    if (!(self = [super init])) return nil;
    _channels = format.channels;
    UInt32 stride = _channels*(UInt32)sizeof(float);
    AudioStreamBasicDescription aac = {.mSampleRate = format.rate, .mFormatID = kAudioFormatMPEG4AAC,
        .mFramesPerPacket = SCMFrame, .mChannelsPerFrame = _channels};
    AudioStreamBasicDescription pcm = {.mSampleRate = format.rate, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat|kAudioFormatFlagIsPacked, .mBytesPerPacket = stride,
        .mFramesPerPacket = 1, .mBytesPerFrame = stride, .mChannelsPerFrame = _channels, .mBitsPerChannel = 32};
    // The hardware codec can be taken away in the background.
    AudioClassDescription software = {kAudioDecoderComponentType,kAudioFormatMPEG4AAC,kAppleSoftwareAudioCodecManufacturer};
    if (AudioConverterNewSpecific(&aac,&pcm,1,&software,&_converter) != noErr) { _converter = NULL; return nil; }
    // Plain AAC-LC also decodes without the cookie, so a refusal is not fatal.
    AudioConverterSetProperty(_converter,kAudioConverterDecompressionMagicCookie,(UInt32)cookie.length,cookie.bytes);
    return self;
}
- (void)dealloc { if (_converter) AudioConverterDispose(_converter); }
- (SCMChunk *)decode:(NSData *)segment packets:(const SCMSpan *)packets count:(uint32_t)count start:(int64_t)start {
    UInt32 wanted = count*SCMFrame, frames = wanted+4*SCMFrame;
    NSMutableData *decoded = [NSMutableData dataWithLength:(NSUInteger)frames*_channels*sizeof(float)];
    SCMPacketFeed source = {.data = segment.bytes, .packets = packets, .count = count, .channels = _channels};
    AudioBufferList list = {1,{{_channels,(UInt32)decoded.length,decoded.mutableBytes}}};
    OSStatus status = AudioConverterFillComplexBuffer(_converter,SCMFeedPackets,&source,&frames,&list,NULL);
    if (status != SCMNeedInput || source.index != count || frames > wanted) return NULL;
    // A decoder may hold back its first frame. Keep the timeline whole with silence.
    UInt32 missing = wanted-frames;
    if (missing > (_started ? 0 : 4*SCMFrame)) return NULL;
    _started = YES;
    SCMChunk *chunk = SCMChunkNew(start,wanted);
    const float *pcm = decoded.bytes;
    for (UInt32 i = 0; chunk && i < frames; i++) {
        chunk->pcm[(missing+i)*2] = pcm[i*_channels];
        chunk->pcm[(missing+i)*2+1] = pcm[i*_channels+_channels-1];
    }
    return chunk;
}
@end

// ---- Tracks ----

// The proxy can come back on another port after the app was suspended. The newest
// address the app has used shows where it is now.
static pthread_mutex_t eqProxyLock = PTHREAD_MUTEX_INITIALIZER;
static NSURL *eqProxy;
static NSURLRequest *SCMMovedRequest(NSURLRequest *request) {
    pthread_mutex_lock(&eqProxyLock);
    NSURL *proxy = eqProxy;
    pthread_mutex_unlock(&eqProxyLock);
    if (!proxy.port || [proxy.port isEqual:request.URL.port]) return nil;
    NSURLComponents *parts = [NSURLComponents componentsWithURL:request.URL resolvingAgainstBaseURL:NO];
    NSString *token = nil;
    for (NSURLQueryItem *item in [NSURLComponents componentsWithURL:proxy resolvingAgainstBaseURL:NO].percentEncodedQueryItems)
        if ([item.name isEqual:@"__hls_token"]) token = item.value;
    NSMutableArray *query = [NSMutableArray array];
    for (NSURLQueryItem *item in parts.percentEncodedQueryItems)
        [query addObject:token && [item.name isEqual:@"__hls_token"] ? [NSURLQueryItem queryItemWithName:item.name value:token] : item];
    parts.port = proxy.port;
    if (query.count) parts.percentEncodedQueryItems = query;
    NSMutableURLRequest *moved = [request mutableCopy];
    moved.URL = parts.URL;
    return moved.URL ? moved : nil;
}
// Called on a track queue. The app's proxy answers on its own threads.
static NSData *SCMLoadOnce(NSURLRequest *source) {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.timeoutIntervalForRequest = 15;
        config.timeoutIntervalForResource = 30;
        session = [NSURLSession sessionWithConfiguration:config];
    });
    NSMutableURLRequest *request = [source mutableCopy];
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    [request setValue:nil forHTTPHeaderField:@"Range"];
    // A signed address can contain text that the ad filter matches by accident.
    [NSURLProtocol setProperty:@YES forKey:@"SCAdBlockerHandled" inRequest:request];
    __block NSData *result = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        if (!error && status == 200 && data.length && data.length <= SCMMaxPart) result = data;
        dispatch_semaphore_signal(done);
    }] resume];
    dispatch_semaphore_wait(done,DISPATCH_TIME_FOREVER);
    return result;
}
static NSData *SCMLoadPart(NSURLRequest *source) {
    NSData *data = SCMLoadOnce(source);
    NSURLRequest *moved = data ? nil : SCMMovedRequest(source);
    return moved ? SCMLoadOnce(moved) : data;
}

@interface SCMPart : NSObject
@property(nonatomic,strong) NSURLRequest *request;
@property(nonatomic) double start, end; // seconds, start < 0: not loaded yet
@property(nonatomic) int failures;
@end
@implementation SCMPart
@end

// All parts of one asset that the player has asked for, and the decoded audio
// around one position.
@interface SCMTrack : NSObject
- (void)remember:(NSURLRequest *)request map:(BOOL)map; // any thread
- (void)prepare:(double)time loaded:(double)loaded duration:(double)duration;
- (BOOL)covers:(double)time;
- (double)reach:(double)time;
- (void)fillScene:(SCMScene *)scene duration:(double)duration;
- (void)drop;
@property(nonatomic,readonly) double rate;
@property(nonatomic,readonly) NSString *issue;
@end
@implementation SCMTrack {
    pthread_mutex_t _lock;
    // Guarded by _lock.
    NSURLRequest *_map;
    NSMutableArray<SCMPart *> *_parts; // in the order of the player's requests
    // Main thread.
    SCMChunk *_chunks[SCMSceneChunks];
    int _count;
    BOOL _busy;
    double _retry;
    NSUInteger _epoch;
    // The track's queue.
    dispatch_queue_t _queue;
    NSURL *_formatSource;
    SCMAudioFormat _format;
    NSData *_cookie;
    BOOL _supported;
    SCMDecoder *_decoder;
    double _next;
    int64_t _nextFrame;
}
- (instancetype)init {
    if (!(self = [super init])) return nil;
    pthread_mutex_init(&_lock,NULL);
    _parts = [NSMutableArray array];
    _queue = dispatch_queue_create("scumplus.equalizer.track",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,QOS_CLASS_USER_INITIATED,0));
    return self;
}
- (void)dealloc {
    for (int i = 0; i < _count; i++) SCMChunkRelease(_chunks[i]);
    pthread_mutex_destroy(&_lock);
}
- (void)remember:(NSURLRequest *)request map:(BOOL)map {
    pthread_mutex_lock(&_lock);
    if (map) _map = request;
    else {
        SCMPart *known = nil;
        for (SCMPart *part in _parts.reverseObjectEnumerator)
            if ([part.request.URL isEqual:request.URL]) { known = part; break; }
        if (known) { known.request = request; known.failures = 0; }
        else if (_parts.count < SCMMaxParts) {
            SCMPart *part = [SCMPart new];
            part.request = request;
            part.start = part.end = -1;
            [_parts addObject:part];
        }
    }
    pthread_mutex_unlock(&_lock);
}

// Queue. Media times are only known after loading a part. The player asks for parts
// in order, so estimate from the nearest known one and correct the guess.
- (SCMPart *)guess:(double)time known:(BOOL *)known {
    SCMPart *best = nil;
    double distance = INFINITY, length = 0;
    NSInteger measured = 0;
    *known = NO;
    pthread_mutex_lock(&_lock);
    for (SCMPart *part in _parts) if (part.start >= 0) {
        if (part.failures < 3 && time >= part.start-.0001 && time < part.end) { best = part; *known = YES; }
        length += part.end-part.start;
        measured++;
    }
    length = measured ? length/measured : 10;
    // Once forwards from the known part before, once backwards from the one after.
    for (int way = 1; !*known && way >= -1; way -= 2) {
        double start = way > 0 && !measured ? 0 : NAN;
        NSInteger count = (NSInteger)_parts.count;
        for (NSInteger n = 0; n < count; n++) {
            SCMPart *part = _parts[(NSUInteger)(way > 0 ? n : count-1-n)];
            if (part.start >= 0) { start = part.start+way*length; continue; }
            double off = fabs(start+length/2-time);
            if (part.failures < 3 && off < distance) { distance = off; best = part; }
            start += way*length;
        }
    }
    pthread_mutex_unlock(&_lock);
    return best;
}
- (void)failed:(SCMPart *)part {
    pthread_mutex_lock(&_lock);
    part.failures++;
    pthread_mutex_unlock(&_lock);
}
- (NSString *)readFormat {
    pthread_mutex_lock(&_lock);
    NSURLRequest *map = _map;
    pthread_mutex_unlock(&_lock);
    if (!map) return @"缺头";
    if (![_formatSource isEqual:map.URL]) {
        NSData *data = SCMLoadPart(map);
        if (!data) return @"取头失败";
        _decoder = nil;
        _formatSource = map.URL;
        _supported = SCMReadFormat(data.bytes,(uint32_t)data.length,&_format);
        if (_supported) _cookie = [data subdataWithRange:NSMakeRange(_format.cookie.offset,_format.cookie.length)];
    }
    return _supported ? nil : @"格式不支持";
}
// Queue. The decoded segment at this time, or NULL with a reason.
- (SCMChunk *)load:(double)time issue:(NSString **)issue {
    if ((*issue = [self readFormat])) return NULL;
    NSMutableData *table = [NSMutableData dataWithLength:SCMMaxPackets*sizeof(SCMSpan)];
    for (int attempt = 0; attempt < 12; attempt++) {
        BOOL known = NO;
        SCMPart *part = [self guess:time known:&known];
        if (!part) { *issue = @"等待分片"; return NULL; }
        pthread_mutex_lock(&_lock);
        NSURLRequest *request = part.request;
        pthread_mutex_unlock(&_lock);
        NSData *data = SCMLoadPart(request);
        uint64_t ticks = 0;
        uint32_t count = data ? SCMSegmentPackets(data.bytes,(uint32_t)data.length,table.mutableBytes,SCMMaxPackets,&ticks) : 0;
        if (!count) {
            [self failed:part];
            *issue = data ? @"片结构不支持" : @"取片失败";
            if (!data) return NULL;
            continue;
        }
        double start = (double)ticks/_format.timescale, end = start+(double)count*SCMFrame/_format.rate;
        pthread_mutex_lock(&_lock);
        part.start = start;
        part.end = end;
        pthread_mutex_unlock(&_lock);
        if (time < start-.0001 || time >= end) continue;
        // Continue only where the previous segment ended. A seek starts afresh.
        BOOL follows = _decoder && fabs(start-_next) < .5*SCMFrame/_format.rate;
        if (!follows) _decoder = [[SCMDecoder alloc] initWithFormat:_format cookie:_cookie];
        int64_t frame = follows ? _nextFrame : llround(start*_format.rate);
        SCMChunk *chunk = [_decoder decode:data packets:table.bytes count:count start:frame];
        if (!chunk) {
            *issue = _decoder ? @"解码失败" : @"解码器不可用";
            _decoder = nil;
            [self failed:part];
            return NULL;
        }
        _next = end;
        _nextFrame = frame+chunk->frames;
        *issue = nil;
        return chunk;
    }
    *issue = @"定位失败";
    return NULL;
}

// ---- Main thread from here ----

- (BOOL)covers:(double)time { return _rate > 0 && [self reach:time] > time; }
- (double)reach:(double)time {
    return _rate > 0 ? SCMReach(_chunks,_count,llround(time*_rate))/_rate : time;
}
- (void)prepare:(double)time loaded:(double)loaded duration:(double)duration {
    // Keep a few seconds behind for small steps back.
    for (int i = 0; i < _count;) {
        double start = _chunks[i]->start/_rate, end = start+_chunks[i]->frames/_rate;
        if (end > time-3 && start < time+30) { i++; continue; }
        SCMChunkRelease(_chunks[i]);
        _chunks[i] = _chunks[--_count];
    }
    double now = CACurrentMediaTime();
    if (_busy || now < _retry || _count >= SCMSceneChunks) return;
    double target = MAX(0,time);
    if ([self covers:target]) {
        target = [self reach:target];
        double left = target-time;
        if (left > 12 || (duration > 0 && target > duration-.05)) return;
        // The proxy caches what the player has loaded. Wait for that instead of
        // loading the same part over the network twice, unless time is short.
        if (loaded < target+.5 && left > 2) return;
        target += .001;
    } else if (loaded < target+.05) return;
    _busy = YES;
    NSUInteger epoch = _epoch;
    dispatch_async(_queue, ^{
        NSString *issue = nil;
        SCMChunk *chunk = [self load:target issue:&issue];
        double rate = self->_format.rate;
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_busy = NO;
            self->_issue = issue;
            if (!chunk) self->_retry = CACurrentMediaTime()+([issue isEqual:@"等待分片"] ? .1 : 1);
            else if (epoch != self->_epoch || self->_count >= SCMSceneChunks) SCMChunkRelease(chunk);
            else {
                self->_rate = rate;
                self->_chunks[self->_count++] = chunk;
                SCMTick();
            }
        });
    });
}
- (void)fillScene:(SCMScene *)scene duration:(double)duration {
    for (int i = 0; i < _count; i++) SCMSceneAdd(scene,_chunks[i]);
    int64_t from = llround(MAX(0,scene->time)*_rate), end = SCMReach(_chunks,_count,from);
    if (end > from && duration > 0 && end >= llround((duration-.3)*_rate)) scene->end = end;
}
- (void)drop {
    _epoch++;
    for (int i = 0; i < _count; i++) SCMChunkRelease(_chunks[i]);
    _count = 0;
}
@end

// ---- Addresses ----

// A track lives as long as the resource loader of its asset.
static char eqLoaderKey, eqTrackKey;
static SCMTrack *SCMTrackOf(AVAssetResourceLoader *loader, BOOL create) {
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    if (!loader) return nil;
    pthread_mutex_lock(&lock);
    SCMTrack *track = objc_getAssociatedObject(loader,&eqTrackKey);
    if (!track && create) {
        track = [SCMTrack new];
        objc_setAssociatedObject(loader,&eqTrackKey,track,OBJC_ASSOCIATION_RETAIN);
    }
    pthread_mutex_unlock(&lock);
    return track;
}
static SCMTrack *SCMItemTrack(AVPlayerItem *item) {
    AVAsset *asset = item.asset;
    return [asset isKindOfClass:AVURLAsset.class] ? SCMTrackOf(((AVURLAsset *)asset).resourceLoader,NO) : nil;
}

// Any thread. A loading request does not say which asset it belongs to, but the
// delegate call that announces it does.
void SCMObserveRedirect(AVAssetResourceLoadingRequest *loading, NSURLRequest *redirect) {
    AVAssetResourceLoader *loader = objc_getAssociatedObject(loading,&eqLoaderKey);
    if (!loader || ![redirect isKindOfClass:NSURLRequest.class]) return;
    objc_setAssociatedObject(loading,&eqLoaderKey,nil,OBJC_ASSOCIATION_RETAIN);
    NSURL *url = redirect.URL;
    if (![url.scheme isEqual:@"http"] || !([url.host isEqual:@"127.0.0.1"] || [url.host isEqual:@"localhost"])) return;
    // Route names of Playback's HLSRouteCollection in 8.73.0 build 1260641.
    NSArray<NSString *> *route = url.path.pathComponents;
    for (NSString *other in @[@"playlist",@"xkey",@"xcustom",@"ping"]) if ([route containsObject:other]) return;
    if ([url.path.pathExtension isEqual:@"m3u8"]) return;
    pthread_mutex_lock(&eqProxyLock);
    eqProxy = url;
    pthread_mutex_unlock(&eqProxyLock);
    [SCMTrackOf(loader,YES) remember:[redirect copy] map:[route containsObject:@"xmap"]];
}
static BOOL SCMHookLoader(NSString *name) {
    Class cls = NSClassFromString(name);
    SEL selector = @selector(resourceLoader:shouldWaitForLoadingOfRequestedResource:);
    Method method = cls ? class_getInstanceMethod(cls,selector) : NULL;
    if (!method || strcmp(method_getTypeEncoding(method),"B32@0:8@16@24")) return NO;
    typedef BOOL (*SCMWait)(id,SEL,AVAssetResourceLoader *,AVAssetResourceLoadingRequest *);
    IMP *native = calloc(1,sizeof *native); // lives as long as the hook
    IMP hook = imp_implementationWithBlock(^BOOL(id owner, AVAssetResourceLoader *loader, AVAssetResourceLoadingRequest *loading) {
        objc_setAssociatedObject(loading,&eqLoaderKey,loader,OBJC_ASSOCIATION_RETAIN);
        return ((SCMWait)*native)(owner,selector,loader,loading);
    });
    MSHookMessageEx(cls,selector,hook,native);
    return YES;
}
static BOOL eqHooked;
static void SCMEngineEnded(id engine);
void SCMInstallEqualizer(void) {
    static dispatch_once_t once;
    if (eqHooked) return;
    eqHooked = SCMHookLoader(@"_TtC8Playback27ProxyResourceLoaderDelegate");
    if (!eqHooked) return;
    dispatch_once(&once, ^{
        // React to pause, resume, stalls and seeks at once, not at the next tick.
        for (NSString *name in @[(__bridge NSString *)kCMTimebaseNotification_EffectiveRateChanged,
                                 (__bridge NSString *)kCMTimebaseNotification_TimeJumped,
                                 AVPlayerItemTimeJumpedNotification])
            [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
                dispatch_async(dispatch_get_main_queue(), ^{ SCMTick(); });
            }];
        // A new route or a restarted media server ends the engine.
        [NSNotificationCenter.defaultCenter addObserverForName:AVAudioEngineConfigurationChangeNotification object:nil
            queue:nil usingBlock:^(NSNotification *note) {
                id ended = note.object;
                dispatch_async(dispatch_get_main_queue(), ^{ SCMEngineEnded(ended); });
            }];
    });
}

// ---- Native volume ----

// Silence the player without the app noticing: it keeps reading, and setting, the
// volume it asked for. The value is stored only while the player is silent.
static char eqVolumeKey;
// -[AVPlayer setVolume:] stores the value, then asks for it again through this very
// getter and passes the answer on to the real player (AVFCore of iOS 16.6). So only
// the app and this tweak get the app's value. The system must see the silence.
float SCMReportedVolume(AVPlayer *player, float actual, const void *caller) {
    NSNumber *requested = objc_getAssociatedObject(player,&eqVolumeKey);
    Dl_info image, own;
    if (!requested || !dladdr(caller,&image) || !image.dli_fname) return actual;
    BOOL tweak = dladdr(&eqVolumeKey,&own) && own.dli_fbase == image.dli_fbase;
    return tweak || strstr(image.dli_fname,".app/") ? requested.floatValue : actual;
}
float SCMAppliedVolume(AVPlayer *player, float requested) {
    if (!objc_getAssociatedObject(player,&eqVolumeKey)) return requested;
    objc_setAssociatedObject(player,&eqVolumeKey,@(requested),OBJC_ASSOCIATION_RETAIN);
    return 0;
}
static void SCMSilence(AVPlayer *player, BOOL silent) {
    NSNumber *requested = objc_getAssociatedObject(player,&eqVolumeKey);
    if (!player || silent == (requested != nil)) return;
    float volume = player.volume;
    objc_setAssociatedObject(player,&eqVolumeKey,silent ? @(volume) : nil,OBJC_ASSOCIATION_RETAIN);
    player.volume = volume; // through the hooked setter
}

// ---- Output ----

static SCMRenderer eqRenderer = {.fade = SCMEQFade};
static AVAudioEngine *eqEngine;
static double eqEngineRate, eqLatency, eqStartAfter, eqBeatTime;
static unsigned eqBeats, eqStartBeats, eqStarts;
static NSString *eqIssue, *eqEngineIssue;

static void SCMStopEngine(void) {
    [eqEngine stop];
    eqEngine = nil;
    eqEngineRate = 0;
    SCMRendererReset(&eqRenderer);
}
static void SCMEngineEnded(id engine) {
    if (!eqEngine || engine != eqEngine) return;
    SCMStopEngine();
    SCMTick();
}
static BOOL SCMStartEngine(double rate) {
    double now = CACurrentMediaTime();
    if (eqEngine.isRunning && eqEngineRate == rate) return YES;
    if (now < eqStartAfter) return NO;
    NSError *error = nil;
    BOOL running = NO;
    @try {
        if (eqEngine && eqEngineRate != rate) SCMStopEngine();
        if (!eqEngine) {
            AVAudioEngine *engine = [AVAudioEngine new];
            AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:2];
            AVAudioSourceNode *node = [[AVAudioSourceNode alloc] initWithFormat:format
                renderBlock:^OSStatus(BOOL *silence, const AudioTimeStamp *time, AVAudioFrameCount frames, AudioBufferList *out) {
                    if (out->mNumberBuffers != 2) { *silence = YES; return noErr; }
                    SCMRender(&eqRenderer,CACurrentMediaTime(),out->mBuffers[0].mData,out->mBuffers[1].mData,(long)frames);
                    return noErr;
                }];
            [engine attachNode:node];
            [engine connect:node to:engine.mainMixerNode format:format];
            // Blocks grow to 4096 frames while the screen is locked. A unit that refuses
            // the larger size must not keep the engine from starting.
            for (AVAudioNode *part in @[node,engine.mainMixerNode,engine.outputNode]) {
                @try {
                    if (part.AUAudioUnit.maximumFramesToRender < 4096) part.AUAudioUnit.maximumFramesToRender = 4096;
                } @catch (NSException *exception) {}
            }
            eqEngine = engine;
            eqEngineRate = rate;
        }
        // The app owns the audio session. Use it as it is.
        eqRenderer.called = 0;
        [eqEngine prepare];
        running = [eqEngine startAndReturnError:&error];
        AVAudioSession *session = AVAudioSession.sharedInstance;
        eqLatency = session.outputLatency+session.IOBufferDuration;
        if (!(eqLatency >= 0 && eqLatency < 1)) eqLatency = 0;
    } @catch (NSException *exception) {
        running = NO;
    }
    if (!running) {
        SCMStopEngine();
        eqStartAfter = now+1;
        eqEngineIssue = [NSString stringWithFormat:@"输出启动失败 %ld",(long)error.code];
        return NO;
    }
    eqEngineIssue = nil;
    eqStarts++;
    eqStartBeats = eqBeats = atomic_load(&eqRenderer.beats);
    eqBeatTime = CACurrentMediaTime();
    // Take over as soon as the first block has been rendered.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,25*NSEC_PER_MSEC),dispatch_get_main_queue(), ^{ SCMTick(); });
    return YES;
}

// ---- Control ----

static dispatch_source_t eqTimer;
static BOOL eqPageVisible, eqEngaged, eqWasPlaying;
static double eqHealthy, eqPausedAt, eqEngagedAt;
static unsigned eqFallbacks;
static SCMClock eqClock;
// Never keep a player alive that the app has given up: it would go on playing.
static __weak AVPlayer *eqPlayer;
static __weak AVPlayerItem *eqItem;
static SCMTrack *eqTrack, *eqNextTrack;

// An empty scene makes the output fade to silence.
static void SCMPublishSilence(void) {
    SCMScene *empty = calloc(1,sizeof *empty);
    if (empty) SCMPublish(&eqRenderer,empty);
}
static void SCMRelease(void) {
    if (eqEngaged) SCMPublishSilence();
    eqEngaged = NO;
    SCMSilence(eqPlayer,NO);
}
static double SCMLoadedEnd(AVPlayerItem *item, double time) {
    for (NSValue *value in item.loadedTimeRanges) {
        CMTimeRange range = value.CMTimeRangeValue;
        double start = CMTimeGetSeconds(range.start), end = CMTimeGetSeconds(CMTimeRangeGetEnd(range));
        if (time >= start-.5 && time < end) return end;
    }
    return 0;
}
static void SCMSelect(AVPlayer *player) {
    AVPlayerItem *item = player.currentItem;
    if (player != eqPlayer) {
        SCMRelease();
        eqPlayer = player;
    }
    if (item != eqItem) eqClock.known = 0;
    SCMTrack *track = SCMItemTrack(item);
    AVPlayerItem *following = nil;
    if ([player isKindOfClass:AVQueuePlayer.class]) {
        NSArray<AVPlayerItem *> *items = ((AVQueuePlayer *)player).items;
        if (items.count > 1 && items[0] == item) following = items[1];
    }
    SCMTrack *next = SCMItemTrack(following);
    if (eqTrack != track && eqTrack != next) [eqTrack drop];
    if (eqNextTrack != track && eqNextTrack != next) [eqNextTrack drop];
    eqItem = item;
    eqTrack = track;
    eqNextTrack = next;
    if (next && next != track) {
        double length = CMTimeGetSeconds(following.duration);
        [next prepare:0 loaded:SCMLoadedEnd(following,0) duration:isfinite(length) ? length : 0];
    }
}
static void SCMTick(void) {
    BOOL active = SCMEQActive();
    if (!active && !eqEngaged && !eqPageVisible) {
        if (!eqTimer) return;
        dispatch_source_cancel(eqTimer);
        eqTimer = nil;
        SCMRelease();
        SCMStopEngine();
        [eqTrack drop];
        [eqNextTrack drop];
        eqPlayer = nil; eqItem = nil; eqTrack = eqNextTrack = nil;
        return;
    }
    double now = CACurrentMediaTime();
    AVPlayerItem *before = eqItem;
    AVPlayer *player = SCMAudiblePlayer(eqPlayer);
    SCMSelect(player);
    AVPlayerItem *item = eqItem;
    CMTimebaseRef clock = item.timebase;
    double time = clock ? CMTimeGetSeconds(CMTimebaseGetTime(clock)) : NAN;
    BOOL playing = clock && CMTimebaseGetEffectiveRate(clock) > 0;
    double duration = CMTimeGetSeconds(eqItem.duration);
    if (!isfinite(duration)) duration = 0;
    // After switching off, the flat setting keeps playing until a natural break.
    if (!active && eqEngaged && (!playing || eqItem != before)) SCMRelease();
    if (!eqPlayer || !eqTrack || !isfinite(time)) {
        eqIssue = !eqHooked ? @"版本未适配" : !eqPlayer ? @"未找到播放器" : @"未匹配曲目";
        if (now-eqHealthy > .4) SCMRelease();
        SCMPublishSilence();
        return;
    }
    SCMClockFeed(&eqClock,CACurrentMediaTime(),CMTimeGetSeconds(CMTimebaseGetTime(clock)),playing);
    time = eqClock.time; // a single odd reading must not throw away decoded audio
    if (eqClock.suspect > 0) // confirm a seek soon
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,15*NSEC_PER_MSEC),dispatch_get_main_queue(), ^{ SCMTick(); });
    [eqTrack prepare:time loaded:SCMLoadedEnd(eqItem,time) duration:duration];

    BOOL ready = [eqTrack covers:time];
    BOOL plain = !eqPlayer.externalPlaybackActive && (!playing || fabs(CMTimebaseGetEffectiveRate(clock)-1) < .01);
    eqIssue = !plain ? @"变速或投放" : ready ? nil : eqTrack.issue ?: @"准备中";
    if (playing && !eqWasPlaying) eqHealthy = now; // allow the engine to start again
    if (playing) eqPausedAt = now;
    eqWasPlaying = playing;
    BOOL running = eqEngine.isRunning;
    if (ready && plain && playing) running = SCMStartEngine(eqTrack.rate);
    else if (running && now-eqPausedAt > 3) { [eqEngine pause]; running = NO; }
    unsigned beats = atomic_load(&eqRenderer.beats);
    if (beats != eqBeats) { eqBeats = beats; eqBeatTime = now; }
    BOOL healthy = running && ready && plain && beats != eqStartBeats && now-eqBeatTime < .6;
    // An engine can claim to run after the media server was restarted.
    if (running && now-eqBeatTime > 2) SCMStopEngine();
    if (!running && ready && plain && playing) eqIssue = eqEngineIssue;

    if (!eqEngaged && active && healthy && playing && now >= eqEngageAfter) {
        eqEngaged = YES;
        eqHealthy = eqEngagedAt = now;
    }
    if (eqEngaged) {
        if (healthy || !playing || eqItem != before) eqHealthy = now;
        // A short silence after a seek or skip is better than a burst of the
        // unfiltered sound. After that, native sound is better than silence.
        if (now-eqHealthy > .4) {
            eqFallbacks++;
            // Do not swing between the two outputs.
            eqEngageAfter = now+(++eqStrikes > 2 ? 10 : .5);
            SCMRelease();
        } else if (now-eqEngagedAt > 20) eqStrikes = 0;
    }
    SCMSilence(eqPlayer,eqEngaged);

    // Publish even without audio for this position. Otherwise the output would
    // carry on with the previous one after a seek or skip.
    if (!eqEngine) return;
    SCMScene *scene = calloc(1,sizeof *scene);
    if (!scene) return;
    scene->host = eqClock.host;
    scene->time = eqClock.time+eqLatency;
    scene->jump = eqClock.jumps;
    scene->playing = playing;
    scene->audible = eqEngaged;
    scene->volume = eqPlayer.muted ? 0 : eqPlayer.volume;
    scene->generation = eqGeneration;
    scene->track = (uintptr_t)eqTrack;
    scene->rate = eqEngineRate;
    static SCMEqualizer filter;
    static unsigned generation;
    static double rate;
    if (generation != eqGeneration || rate != eqEngineRate) {
        const double flat[SCMEQBands] = {0};
        if (active && eqSettings.parametric) SCMEQConfigurePoints(&filter,eqEngineRate,eqSettings.points,eqSettings.preamp);
        else SCMEQConfigure(&filter,eqEngineRate,active ? eqSettings.gains : flat,active ? eqSettings.preamp : 0);
        generation = eqGeneration;
        rate = eqEngineRate;
    }
    scene->eq = filter;
    // This engine cannot play a track with another sample rate.
    if (eqTrack.rate == eqEngineRate) [eqTrack fillScene:scene duration:duration];
    SCMPublish(&eqRenderer,scene);
}
static void SCMWake(void) {
    if (eqTimer || !(SCMEQActive() || eqPageVisible)) return;
    eqTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,DISPATCH_TIMER_STRICT,dispatch_get_main_queue());
    dispatch_source_set_timer(eqTimer,DISPATCH_TIME_NOW,50*NSEC_PER_MSEC,10*NSEC_PER_MSEC);
    dispatch_source_set_event_handler(eqTimer, ^{ SCMTick(); });
    dispatch_resume(eqTimer);
}
void SCMEQPlaybackStarted(void) { SCMWake(); }
// While the page is open, decode and run the silent output in advance, so that
// switching on only has to exchange the two volumes.
void SCMEQPageVisible(BOOL visible) {
    eqPageVisible = visible;
    SCMWake();
    SCMTick();
}

// 断 gaps, 退 returns to native sound, 跳 repositionings, 启 engine starts, 器 players
// sounding now, 块 longest ms between blocks.
NSString *SCMEQReadout(void) {
    if (!SCMEQActive()) return nil;
    return [NSString stringWithFormat:@"EQ %@ 断%u 退%u 跳%u 启%u 器%lu 块%u%@",eqEngaged ? @"实时" : @"未接管",
        atomic_load(&eqRenderer.gaps),eqFallbacks,atomic_load(&eqRenderer.moves),eqStarts,
        (unsigned long)SCMSoundingPlayers(),atomic_load(&eqRenderer.longest),
        eqIssue ? [@" " stringByAppendingString:eqIssue] : @""];
}
