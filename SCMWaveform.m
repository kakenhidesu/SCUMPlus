#import "SCPlayer.h"
#import "SCMetrics.h"

// Only SoundCloud's existing visual envelope JSON is accepted. Never request the
// stream, decode media, send account credentials or guess a new resource URL.
static NSCache *SCMGraphs(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 180; });
    return cache;
}

static NSString *SCMGraphKey(NSString *title, NSString *artist) {
    return [NSString stringWithFormat:@"%@\n%@", title.lowercaseString,artist.lowercaseString ?: @""];
}

void SCMRememberGraph(id title, id artist, id raw, double length) {
    if (![title isKindOfClass:NSString.class] || ![artist isKindOfClass:NSString.class] ||
        ![title length] || ![artist length]) return;
    NSURL *url = [raw isKindOfClass:NSURL.class] ? raw :
                 ([raw isKindOfClass:NSString.class] ? [NSURL URLWithString:raw] : nil);
    if (![url.scheme.lowercaseString isEqual:@"https"] || ![url.host.lowercaseString isEqual:@"wave.sndcdn.com"] ||
        ![url.pathExtension.lowercaseString isEqual:@"json"] || url.user || url.password || url.port ||
        url.query || url.fragment) return;
    [SCMGraphs() setObject:@[url,@(length)] forKey:SCMGraphKey(title,artist)];
}

@interface SCMGraphSession : NSObject <NSURLSessionTaskDelegate>
@end
@implementation SCMGraphSession
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
 willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest *))completionHandler {
    completionHandler(nil);
}
@end

static NSURLSession *SCMGraphLoader(void) {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        cfg.HTTPCookieStorage = nil;
        cfg.URLCredentialStorage = nil;
        cfg.HTTPShouldSetCookies = NO;
        cfg.timeoutIntervalForRequest = 8;
        cfg.timeoutIntervalForResource = 12;
        cfg.HTTPAdditionalHeaders = @{@"Accept":@"application/json"};
        session = [NSURLSession sessionWithConfiguration:cfg delegate:[SCMGraphSession new] delegateQueue:nil];
    });
    return session;
}

static NSData *SCMGraphValues(NSData *data) {
    if (!data.length || data.length > 256*1024) return nil;
    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![object isKindOfClass:NSDictionary.class]) return nil;
    NSArray *samples = object[@"samples"];
    if (![samples isKindOfClass:NSArray.class] || samples.count < 16 || samples.count > 32768) return nil;
    NSMutableData *result = [NSMutableData dataWithLength:samples.count*sizeof(float)];
    float *values = result.mutableBytes;
    float peak = 0;
    for (NSUInteger i=0; i<samples.count; ++i) {
        NSNumber *n = samples[i];
        if (![n isKindOfClass:NSNumber.class] || !isfinite(n.floatValue) || n.floatValue < 0) return nil;
        values[i] = n.floatValue;
        peak = fmaxf(peak,values[i]);
    }
    if (peak <= 0) return nil;
    for (NSUInteger i=0; i<samples.count; ++i) values[i] /= peak;
    return result;
}

@implementation SCMWaveform {
    NSString *_key;
    NSURL *_url;
    NSURLSessionDataTask *_task;
    NSData *_graph;
    SCMPlayback *_playback;
    NSUInteger _token;
    double _length, _fraction, _settleUntil;
    BOOL _scrubbing;
}
@synthesize scrubbing = _scrubbing, fraction = _fraction;

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.opaque = NO;
        self.backgroundColor = UIColor.clearColor;
        self.exclusiveTouch = YES;
        self.isAccessibilityElement = YES;
        self.accessibilityLabel = @"播放进度";
        self.accessibilityTraits = UIAccessibilityTraitAdjustable;
        self.contentMode = UIViewContentModeRedraw;
    }
    return self;
}
- (void)dealloc { [_task cancel]; }
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) {
        [self resetInteraction];
        [_task cancel]; _task = nil; _url = nil;
    }
}
- (void)loadGraph:(NSURL *)url {
    if (!url || [_url isEqual:url]) return;
    [_task cancel];
    _url = url;
    _graph = [SCMGraphs() objectForKey:url];
    if (_graph) return;
    __weak typeof(self) weakSelf = self;
    _task = [SCMGraphLoader() dataTaskWithURL:url completionHandler:^(NSData *data,NSURLResponse *response,NSError *error) {
        if (error || ![response isKindOfClass:NSHTTPURLResponse.class] ||
            ((NSHTTPURLResponse *)response).statusCode != 200 || ![url isEqual:response.URL]) return;
        NSData *values = SCMGraphValues(data);
        if (!values) return;
        [SCMGraphs() setObject:values forKey:url];
        dispatch_async(dispatch_get_main_queue(), ^{
            SCMWaveform *owner = weakSelf;
            if (!owner || ![owner->_url isEqual:url]) return;
            owner->_graph = values;
            [owner setNeedsDisplay];
        });
    }];
    [_task resume];
}
- (void)sync:(SCMPlayback *)playback title:(NSString *)title artist:(NSString *)artist {
    NSString *key = SCMGraphKey(title,artist);
    if (![_key isEqual:key] || _token != playback.trackToken) {
        _scrubbing = NO; _settleUntil = 0;
        [_task cancel]; _task = nil; _url = nil; _graph = nil;
        _key = key; _token = playback.trackToken;
    }
    _playback = playback;
    _length = playback.duration;
    NSArray *meta = [SCMGraphs() objectForKey:key];
    if (meta && (SCMMatchesDuration(_length,[meta[1] doubleValue]) ||
                 SCMMatchesDuration(_length,[meta[1] doubleValue]/1000.))) [self loadGraph:meta.firstObject];
    if (!_scrubbing && NSProcessInfo.processInfo.systemUptime >= _settleUntil)
        _fraction = SCMSeekRatio(playback.elapsed,_length);
    NSString *status = _graph.length ? @"完整波形" : !_url ? @"无匹配图形数据 · 进度条" :
        _task.state == NSURLSessionTaskStateRunning ? @"正在读取图形数据" : @"图形数据不可用 · 进度条";
    playback.graphStatus = [NSString stringWithFormat:@"波形 %@ · %lu 点",status,(unsigned long)(_graph.length/sizeof(float))];
    self.accessibilityValue = [NSString stringWithFormat:@"%.0f%%",100*_fraction];
    [self setNeedsDisplay];
}
- (void)resetInteraction {
    _scrubbing = NO; _settleUntil = 0;
    _fraction = SCMSeekRatio(_playback.elapsed,_length);
    [self setNeedsDisplay];
}
- (void)updateTouch:(UITouch *)touch {
    _fraction = SCMSeekRatio([touch locationInView:self].x,self.bounds.size.width);
    if (_preview) _preview(_fraction*_length);
    [self setNeedsDisplay];
}
- (BOOL)beginTracking:(UITouch *)touch withEvent:(UIEvent *)event {
    if (_length <= 0 || !isfinite(_length) || _playback.trackToken != _token) return NO;
    _scrubbing = YES;
    [self updateTouch:touch];
    return YES;
}
- (BOOL)continueTracking:(UITouch *)touch withEvent:(UIEvent *)event {
    if (!_scrubbing || _playback.trackToken != _token) { [self resetInteraction]; return NO; }
    [self updateTouch:touch];
    return YES;
}
- (void)commit {
    _scrubbing = NO;
    if ([_playback seekRatio:_fraction token:_token]) {
        _settleUntil = NSProcessInfo.processInfo.systemUptime+.65;
    } else {
        [self resetInteraction];
        UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,@"当前进度暂时不可定位");
    }
    if (_preview) _preview(_fraction*_length);
    [self setNeedsDisplay];
}
- (void)endTracking:(UITouch *)touch withEvent:(UIEvent *)event {
    if (!_scrubbing) return;
    if (touch) [self updateTouch:touch];
    [self commit];
}
- (void)cancelTrackingWithEvent:(UIEvent *)event {
    [super cancelTrackingWithEvent:event];
    [self resetInteraction];
    if (_preview) _preview(_playback.elapsed);
}
- (void)accessibilityIncrement { if (_length > 0) { _fraction = MIN(1,_fraction+10/_length); [self commit]; } }
- (void)accessibilityDecrement { if (_length > 0) { _fraction = MAX(0,_fraction-10/_length); [self commit]; } }
- (void)drawRect:(CGRect)rect {
    CGContextRef c = UIGraphicsGetCurrentContext();
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    if (!c || w < 1 || h < 1) return;
    CGFloat playhead = _fraction*w;
    UIColor *orange = [UIColor colorWithRed:1 green:.37 blue:.085 alpha:1];
    if (_graph.length) {
        NSUInteger bars = MAX(1,(NSUInteger)floor(w/3.1));
        CGFloat dx = w/bars;
        for (NSUInteger i=0;i<bars;i++) {
            double peak = SCMBarPeak(_graph.bytes,_graph.length/sizeof(float),i,bars);
            CGFloat height = 2 + peak*(h*.65-3);
            UIColor *color = dx*(i+.5)<playhead ? orange : UIColor.whiteColor;
            CGContextSetFillColorWithColor(c,color.CGColor);
            CGContextFillRect(c,CGRectMake(dx*i,h*.65-height,dx*.7,height));
            CGContextSetAlpha(c,.39);
            CGContextFillRect(c,CGRectMake(dx*i,h*.65+1,dx*.7,height*.47));
            CGContextSetAlpha(c,1);
        }
    } else {
        // No invented samples when the app supplies no complete envelope.
        CGContextSetFillColorWithColor(c,[UIColor colorWithWhite:1 alpha:.38].CGColor);
        CGContextFillRect(c,CGRectMake(0,h*.5-1.5,w,3));
        CGContextSetFillColorWithColor(c,orange.CGColor);
        CGContextFillRect(c,CGRectMake(0,h*.5-1.5,playhead,3));
        CGContextFillEllipseInRect(c,CGRectMake(MAX(0,MIN(w-9,playhead-4.5)),h*.5-4.5,9,9));
    }
    if (_scrubbing) {
        CGContextSetFillColorWithColor(c,UIColor.whiteColor.CGColor);
        CGContextFillRect(c,CGRectMake(MIN(w-2,playhead),0,2,h));
    }
}
@end
