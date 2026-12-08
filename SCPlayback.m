#import "SCPlayer.h"
#import "SCMetrics.h"
#import <objc/runtime.h>

@protocol SCMAssetMetadata <NSObject>
- (id)transcoding;
- (id)item;
- (NSArray *)transcodings;
- (NSString *)preset;
- (id)format;
- (NSString *)protocol;
- (NSUInteger)quality;
- (BOOL)snipped;
@end

static BOOL SCMMetadataGetter(id owner, SEL selector, const char *signature) {
    Method method = owner ? class_getInstanceMethod(object_getClass(owner),selector) : NULL;
    return method && !strcmp(method_getTypeEncoding(method),signature);
}
static id<SCMAssetMetadata> SCMCurrentEncoding(AVAsset *asset) {
    Class stream = NSClassFromString(@"_TtC8Playback10SCURLAsset");
    Class transcode = NSClassFromString(@"_TtC6SCData11Transcoding");
    if (!stream || !transcode || ![asset isKindOfClass:stream] ||
        !SCMMetadataGetter(asset,@selector(transcoding),"@16@0:8")) return nil;
    id selected = [(id<SCMAssetMetadata>)asset transcoding];
    return [selected isKindOfClass:transcode] ? selected : nil;
}

static int SCMCurrentPreset(AVAsset *asset) {
    id<SCMAssetMetadata> selected = SCMCurrentEncoding(asset);
    if (!SCMMetadataGetter(selected,@selector(preset),"@16@0:8")) return 0;
    NSString *preset = [selected preset];
    if (![preset isKindOfClass:NSString.class] || preset.length>64) return 0;
    return SCMPresetKbps(preset.UTF8String);
}

// SCData.AudioQuality.string in SoundCloud 8.73.0 build 1260641.
static NSString *SCMEncodingTier(id<SCMAssetMetadata> encoding) {
    if (![encoding isKindOfClass:NSClassFromString(@"_TtC6SCData11Transcoding")] ||
        !SCMMetadataGetter(encoding,@selector(quality),"Q16@0:8")) return nil;
    switch ([encoding quality]) {
        case 0: return @"SQ";
        case 1: return @"HQ";
        case 2: return @"LQ";
        default: return nil;
    }
}
static NSString *SCMEncodingProtocol(id<SCMAssetMetadata> encoding) {
    if (!SCMMetadataGetter(encoding,@selector(format),"@16@0:8")) return nil;
    id<SCMAssetMetadata> format = [encoding format];
    if (![format isKindOfClass:NSClassFromString(@"TranscodingFormat")] ||
        !SCMMetadataGetter(format,@selector(protocol),"@16@0:8")) return nil;
    NSString *name = [format protocol];
    return [name isKindOfClass:NSString.class] ? name.lowercaseString : nil;
}
// The track's advertised options can include tiers unavailable to this session.
// Only the selected SCURLAsset.transcoding describes the current rendition.
static NSString *SCMCandidateTiers(id<SCMAssetMetadata> asset) {
    if (!SCMMetadataGetter(asset,@selector(item),"@16@0:8")) return nil;
    id<SCMAssetMetadata> item = [asset item];
    if (!SCMMetadataGetter(item,@selector(transcodings),"@16@0:8")) return nil;
    NSArray *list = [item transcodings];
    if (![list isKindOfClass:NSArray.class] || list.count > 128) return nil;
    NSMutableSet *seen = [NSMutableSet set];
    for (id<SCMAssetMetadata> entry in list) {
        NSString *tier = SCMEncodingTier(entry);
        if (!tier || !SCMMetadataGetter(entry,@selector(snipped),"B16@0:8") || [entry snipped]) continue;
        [seen addObject:tier];
    }
    NSMutableArray *tiers = [NSMutableArray array];
    for (NSString *tier in @[@"LQ",@"SQ",@"HQ"]) if ([seen containsObject:tier]) [tiers addObject:tier];
    return tiers.count ? [tiers componentsJoinedByString:@"/"] : nil;
}

// All state is main-queue confined. A play request can precede both readiness
// and the clock starting, so keep weak candidates and evaluate them on refresh.
static NSHashTable<AVPlayer *> *players;
static NSHashTable<AVPlayerItem *> *observedItems;
static __weak AVPlayer *lastRequested;
static __weak AVPlayerItem *lastAudible;
static __weak AVPlayerItem *lastJump;
static NSUInteger jumpCount;
static __weak AVAudioPlayer *filePlayer;

void SCMObserveFilePlayer(AVAudioPlayer *player) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (player.duration >= 5 && player.volume > 0) filePlayer = player;
    });
}

void SCMStartPlaybackObservers(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        players = [NSHashTable weakObjectsHashTable];
        observedItems = [NSHashTable weakObjectsHashTable];
        for (NSString *event in @[AVPlayerItemNewAccessLogEntryNotification,
                                  AVPlayerItemTimeJumpedNotification,
                                  AVPlayerItemMediaSelectionDidChangeNotification]) {
            [NSNotificationCenter.defaultCenter addObserverForName:event object:nil
                queue:nil usingBlock:^(NSNotification *note) {
                    AVPlayerItem *item = note.object;
                    if ([item isKindOfClass:AVPlayerItem.class])
                        dispatch_async(dispatch_get_main_queue(), ^{
                            [observedItems addObject:item];
                            if ([event isEqual:AVPlayerItemTimeJumpedNotification]) {
                                lastJump = item;
                                jumpCount++;
                            }
                        });
                }];
        }
    });
}

static BOOL SCMSounding(AVPlayer *player) {
    AVPlayerItem *item = player.currentItem;
    return item && player.rate > 0 && !player.muted && player.volume > 0 &&
        CGSizeEqualToSize(item.presentationSize,CGSizeZero);
}
NSUInteger SCMSoundingPlayers(void) {
    NSUInteger count = 0;
    for (AVPlayer *player in players) count += SCMSounding(player);
    return count;
}
// The player behind the sound the user hears, for the equaliser. The latest request
// wins, otherwise stay with the current one.
AVPlayer *SCMAudiblePlayer(AVPlayer *current) {
    AVPlayer *requested = lastRequested;
    if (SCMSounding(requested)) return requested;
    if (SCMSounding(current)) return current;
    for (AVPlayer *player in players) if (SCMSounding(player)) return player;
    return current ?: requested;
}
void SCMObservePlayer(AVPlayer *player) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [players addObject:player];
        lastRequested = player;
        SCMEQPlaybackStarted();
    });
}

static BOOL SCMReady(AVPlayerItem *item, double duration) {
    return item && item.status == AVPlayerItemStatusReadyToPlay &&
        SCMMatchesDuration(duration,CMTimeGetSeconds(item.duration));
}

static AVPlayerItem *SCMActiveItem(double duration, AVPlayer **selected) {
    AVPlayer *best = nil;
    for (AVPlayer *candidate in players) {
        if (candidate.muted || candidate.volume <= 0 || !SCMReady(candidate.currentItem,duration)) continue;
        if (candidate.rate <= 0 && candidate.currentItem != lastAudible) continue;
        if (!best || (candidate.rate > 0 && (best.rate <= 0 || candidate == lastRequested))) best = candidate;
    }
    if (best.rate > 0) {
        *selected = best;
        lastAudible = best.currentItem;
        return best.currentItem;
    }
    // Handle queue/subclass playback that bypasses the hooked AVPlayer methods.
    // Do not use preloaded items or a silent video preview as a quality source.
    AVPlayerItem *running = nil;
    for (AVPlayerItem *candidate in observedItems) {
        if (!SCMReady(candidate,duration) || !candidate.timebase ||
            CMTimebaseGetRate(candidate.timebase) <= 0 || !CGSizeEqualToSize(candidate.presentationSize,CGSizeZero)) continue;
        BOOL silent = NO;
        for (AVPlayer *known in players) if (known.currentItem == candidate &&
            (known.muted || known.volume <= 0)) silent = YES;
        if (silent) continue;
        if (running && running != candidate) return nil;
        running = candidate;
    }
    if (running) { lastAudible = running; return running; }
    if (best) { *selected = best; return best.currentItem; }
    return nil;
}

static NSString *SCMUniqueCodec(NSArray<NSNumber *> *ids) {
    NSString *codec = nil;
    for (NSNumber *number in ids) {
        const char *name = SCMCodec(number.unsignedIntValue);
        if (!name[0]) return nil;
        NSString *next = [NSString stringWithUTF8String:name];
        if (codec && ![codec isEqual:next]) return nil;
        codec = next;
    }
    return codec;
}

static AVAssetVariant *SCMCurrentVariant(NSArray<AVAssetVariant *> *variants, AVPlayerItemAccessLogEvent *event) {
    AVAssetVariant *found = nil;
    for (AVAssetVariant *v in variants) {
        if (v.videoAttributes || !v.audioAttributes) continue;
        if (variants.count > 1 &&
            !SCMRateMatches(v.peakBitRate,event.indicatedBitrate) &&
            !SCMRateMatches(v.averageBitRate,event.indicatedAverageBitrate)) continue;
        if (found) return nil;
        found = v;
    }
    return found;
}

static double SCMFormatAverage(CMFormatDescriptionRef format) {
    id atoms = (__bridge id)CMFormatDescriptionGetExtension(format,kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
    if (![atoms isKindOfClass:NSDictionary.class]) return 0;
    id atom = atoms[@"btrt"];
    if ([atom isKindOfClass:NSArray.class] && [atom count] == 1) atom = [atom firstObject];
    if (![atom isKindOfClass:NSData.class]) return 0;
    NSData *payload = atom;
    return SCMBoxAverage(payload.bytes,payload.length);
}

@implementation SCMPlayback {
    __weak AVPlayer *_seekPlayer;
    __weak AVPlayerItem *_seekItem;
    __weak AVAudioPlayer *_seekFile;
    NSUInteger _trackToken;
    __weak AVPlayerItem *_inspected;
    AVAssetTrack *_track, *_soleTrack;
    NSString *_codec, *_qualitySource;
    double _estimate, _average, _nextRead, _boxMean, _trackMean;
    BOOL _lengthRequested;
    NSString *_heldCodec, *_heldRate, *_heldIdentity;
    double _heldLength;
    __weak AVPlayerItem *_heldItem;
    NSUInteger _eventsCount;
    NSUInteger _seenJump;
    SCMBufferSample _buffer;
    NSUInteger _generation;
    BOOL _loading;
    double _transitionStart, _qualityHoldUntil;
    AVMediaSelectionGroup *_audioGroup;
    NSArray<AVAssetVariant *> *_variants;
    AVPlayerItemAccessLogEvent *_event;
    BOOL _hasVideo;
    double _itemSince;
    MPMediaItemArtwork *_cover;
    NSString *_identity;
    double _reportedTime, _reportedAt;
}

+ (instancetype)current {
    static SCMPlayback *state;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ state = [SCMPlayback new]; });
    return state;
}

// Read only the enabled track. Never inspect URLs, network throughput or entitlement flags.
- (void)inspect:(AVPlayerItem *)item {
    double now = NSProcessInfo.processInfo.systemUptime;
    if (!item || item != _inspected) {
        if (item != _inspected) _itemSince = now;
        _generation++;
        _inspected = item;
        _track = _soleTrack = nil;
        _loading = NO;
        _codec = nil;
        _audioGroup = nil;
        _event = nil;
        _hasVideo = NO;
        _variants = nil;
        _estimate = _average = _nextRead = _boxMean = _trackMean = 0;
        _lengthRequested = NO;
        _eventsCount = 0;
        _buffer = (SCMBufferSample){0};
        if (!item) return;
        NSUInteger generation = _generation;
        AVAsset *asset = item.asset;
        [asset loadMediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicAudible
            completionHandler:^(AVMediaSelectionGroup *group, NSError *error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (generation == self->_generation) self->_audioGroup = group;
                });
            }];
        [asset loadTracksWithMediaType:AVMediaTypeAudio completionHandler:^(NSArray<AVAssetTrack *> *tracks,NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation == self->_generation && tracks.count == 1) self->_soleTrack = tracks.firstObject;
            });
        }];
        if ([asset isKindOfClass:AVURLAsset.class]) {
            AVURLAsset *urlAsset = (AVURLAsset *)asset;
            [urlAsset loadValuesAsynchronouslyForKeys:@[@"variants"] completionHandler:^{
                if ([urlAsset statusOfValueForKey:@"variants" error:nil] != AVKeyValueStatusLoaded) return;
                NSArray *loaded = urlAsset.variants;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (generation == self->_generation) self->_variants = loaded;
                });
            }];
        }
    }
    AVAssetTrack *audio = nil;
    _hasVideo = !CGSizeEqualToSize(item.presentationSize,CGSizeZero);
    for (AVPlayerItemTrack *entry in item.tracks) {
        if (!entry.enabled) continue;
        AVAssetTrack *track = entry.assetTrack;
        if ([track.mediaType isEqualToString:AVMediaTypeVideo]) _hasVideo = YES;
        if ([track.mediaType isEqualToString:AVMediaTypeAudio]) audio = track;
    }
    if (!audio) audio = _soleTrack;
    if (audio != _track && (!audio || !_track || audio.trackID != _track.trackID)) {
        _track = audio;
        _loading = NO;
        _codec = nil;
        _estimate = _nextRead = _boxMean = _trackMean = 0;
        _lengthRequested = NO;
    }
    audio = _track;
    if (now < _nextRead) return;
    _nextRead = now + 2;
    NSArray<AVPlayerItemAccessLogEvent *> *events = item.accessLog.events;
    if (_eventsCount != events.count || (lastJump == item && jumpCount != _seenJump) ||
        _event.indicatedBitrate != events.lastObject.indicatedBitrate ||
        (_event.playbackSessionID.length && ![_event.playbackSessionID isEqual:events.lastObject.playbackSessionID]))
        _buffer = (SCMBufferSample){0};
    _seenJump = jumpCount;
    _eventsCount = events.count;
    _event = events.lastObject;
    _average = _event.averageAudioBitrate;
    // On resume the newest log entry may not have accumulated a sample yet.
    // Reuse measurements only within the same session and indicated rendition.
    if (!(_average > 0) && _event.playbackSessionID.length && _event.indicatedBitrate > 0) {
        for (AVPlayerItemAccessLogEvent *older in events.reverseObjectEnumerator) {
            if (![older.playbackSessionID isEqual:_event.playbackSessionID] ||
                !SCMRateMatches(older.indicatedBitrate,_event.indicatedBitrate)) break;
            if (older.averageAudioBitrate > 0) { _average = older.averageAudioBitrate; break; }
        }
    }
    if (!audio || _loading) return;
    _loading = YES;
    NSUInteger token = _generation;
    // The old Objective-C keys remain available on iOS 15 and 16. Do not block UIKit.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (!_lengthRequested && !(_average > 0)) {
        _lengthRequested = YES;
        [audio loadValuesAsynchronouslyForKeys:@[@"totalSampleDataLength",@"timeRange"] completionHandler:^{
            if ([audio statusOfValueForKey:@"totalSampleDataLength" error:nil] != AVKeyValueStatusLoaded ||
                [audio statusOfValueForKey:@"timeRange" error:nil] != AVKeyValueStatusLoaded) return;
            double length = CMTimeGetSeconds(audio.timeRange.duration);
            double mean = SCMSegmentEstimate(YES,audio.totalSampleDataLength,length);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (token == self->_generation && self->_track == audio) self->_trackMean = mean;
            });
        }];
    }
    [audio loadValuesAsynchronouslyForKeys:@[@"formatDescriptions", @"estimatedDataRate"]
                        completionHandler:^{
        NSString *codec = nil;
        double estimate = 0, boxMean = 0;
        if ([audio statusOfValueForKey:@"formatDescriptions" error:nil] == AVKeyValueStatusLoaded) {
            for (id format in audio.formatDescriptions) {
                CMFormatDescriptionRef desc = (__bridge CMFormatDescriptionRef)format;
                if (audio.formatDescriptions.count == 1) boxMean = SCMFormatAverage(desc);
                const char *name = SCMCodec(CMFormatDescriptionGetMediaSubType(desc));
                if (!name[0]) continue;
                NSString *value = [NSString stringWithUTF8String:name];
                if (codec && ![codec isEqual:value]) { codec = nil; break; }
                codec = value;
            }
        }
        if ([audio statusOfValueForKey:@"estimatedDataRate" error:nil] == AVKeyValueStatusLoaded)
            estimate = audio.estimatedDataRate;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (token != self->_generation || self->_track != audio) return;
            self->_codec = codec;
            self->_boxMean = boxMean;
            self->_estimate = estimate;
            self->_loading = NO;
        });
    }];
#pragma clang diagnostic pop
}

- (NSString *)qualityReadout {
    [self refresh];
    AVPlayerItem *item = _inspected;
    int preset = self.playing && item && item == _seekItem && !_transitionStart && !_hasVideo
        ? SCMCurrentPreset(item.asset) : 0;
    NSString *summary = [NSString stringWithFormat:@"%@（%@）",self.quality ?: @"码率未知",_qualitySource ?: @"暂无读数"];
    return preset ? [summary stringByAppendingFormat:@" · 预设 %dk",preset] : summary;
}

// Snapshot only. Never attach an audio mix, access URLs, or touch the
// system mixer. Stale/preloaded items are intentionally excluded.
- (NSString *)transportReadout {
    NSBundle *app = NSBundle.mainBundle;
    if (![app.bundleIdentifier isEqual:@"com.soundcloud.TouchApp"] ||
        ![[app objectForInfoDictionaryKey:@"CFBundleShortVersionString"] isEqual:@"8.73.0"] ||
        ![[app objectForInfoDictionaryKey:@"CFBundleVersion"] isEqual:@"1260641"]) return @"当前版本未适配";
    AVPlayerItem *item = _inspected;
    if (!self.playing || !item || item != _seekItem || _transitionStart || _hasVideo ||
        (_seekPlayer && _seekPlayer.currentItem != item)) return @"暂未匹配正在播放的音频项";
    AVAsset *asset = item.asset;
    id<SCMAssetMetadata> encoding = SCMCurrentEncoding(asset);
    if (!encoding) return @"未匹配 SoundCloud 转码信息";
    NSString *protocolName = SCMEncodingProtocol(encoding);
    BOOL cbc = [protocolName isEqual:@"cbc-encrypted-hls"];
    SCMPathKind path = SCMPlaybackPath(cbc || [protocolName isEqual:@"hls"],
        [protocolName isEqual:@"progressive"], [_event.playbackType isEqual:@"FILE"], (int)_variants.count);
    NSString *transport = path == SCMPathHLS ? (cbc ? @"加密 HLS" : @"HLS") :
        path == SCMPathProgressive ? @"渐进式" : path == SCMPathFile ? @"FILE" : @"协议未知";
    NSString *tier = SCMEncodingTier(encoding) ?: @"?";
    NSString *candidates = SCMCandidateTiers((id<SCMAssetMetadata>)asset) ?: @"?";
    NSString *protection = @"保护?";
    AVKeyValueStatus status = [asset statusOfValueForKey:@"hasProtectedContent" error:nil];
    if (status == AVKeyValueStatusLoaded) protection = asset.hasProtectedContent ? @"受保护" : @"未标保护";
    else if (status == AVKeyValueStatusUnknown)
        [asset loadValuesAsynchronouslyForKeys:@[@"hasProtectedContent"] completionHandler:^{}];
    // One line on a 375 pt screen: the equaliser state replaces the settled fields.
    NSString *equalizer = SCMEQReadout();
    if (equalizer) return [NSString stringWithFormat:@"%@ · %@ · %@",transport,tier,equalizer];
    return [NSString stringWithFormat:@"%@ · 当前 %@ · 候选 %@ · %@ · 轨%@ · 混音%@",
        transport,tier,candidates,protection,_track ? @"有" : @"?",item.audioMix ? @"有" : @"无"];
}

- (NSUInteger)trackToken { return _trackToken; }

// Commit only on release, to the very same item observed when the drag began.
// Do not change playing/paused status, queue, playback rate or remote commands.
- (BOOL)seekRatio:(double)ratio token:(NSUInteger)token {
    // A queue change may have happened between the last UI tick and finger-up.
    [self refresh];
    if (token != _trackToken || _transitionStart > 0) return NO;
    double position = SCMSeekPosition(ratio,self.duration);
    if (position < 0) return NO;
    AVPlayer *player = _seekPlayer;
    AVPlayerItem *item = _seekItem;
    AVAudioPlayer *file = _seekFile;
    if (item && item.status == AVPlayerItemStatusReadyToPlay &&
        (player ? player.currentItem == item : item == lastAudible)) {
        CMTime target = CMTimeMakeWithSeconds(position,600);
        NSArray<NSValue *> *ranges = item.seekableTimeRanges;
        BOOL valid = ranges.count == 0 && isfinite(CMTimeGetSeconds(item.duration));
        for (NSValue *value in ranges)
            if (CMTimeRangeContainsTime(value.CMTimeRangeValue,target)) { valid = YES; break; }
        if (!valid) return NO;
        CMTime tolerance = CMTimeMake(1,10);
        [item seekToTime:target toleranceBefore:tolerance toleranceAfter:tolerance completionHandler:^(BOOL finished) {}];
    } else if (file && file == filePlayer) {
        file.currentTime = position;
    } else return NO;
    _qualityHoldUntil = NSProcessInfo.processInfo.systemUptime + 2;
    self.elapsed = position;
    return YES;
}

- (void)refresh {
    NSDictionary *info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
    NSString *title = info[MPMediaItemPropertyTitle], *artist = info[MPMediaItemPropertyArtist];
    self.title = title;
    self.artist = artist;
    id contentID = info[MPNowPlayingInfoPropertyExternalContentIdentifier] ?: info[MPMediaItemPropertyPersistentID];
    NSString *identity = [NSString stringWithFormat:@"%@/%@/%@", title ?: @"", artist ?: @"",contentID ?: @""];
    BOOL changed = title.length && _identity && ![_identity isEqual:identity];
    if (title.length) _identity = identity;
    MPMediaItemArtwork *cover = info[MPMediaItemPropertyArtwork];
    if (_cover != cover || changed) {
        _cover = cover;
        self.artwork = [cover imageWithSize:CGSizeMake(768,768)];
    }
    double reported = [info[MPMediaItemPropertyPlaybackDuration] doubleValue];
    AVPlayer *player = nil;
    AVPlayerItem *item = SCMActiveItem(reported,&player);
    double now = NSProcessInfo.processInfo.systemUptime;
    if (changed && item && item == _inspected && now-_itemSince > 2) _transitionStart = now;
    if (SCMWaitForTransition(now-_transitionStart,item && item == _inspected,_transitionStart > 0)) {
        item = nil;
    } else {
        _transitionStart = 0;
        [self inspect:item];
    }
    double duration = item ? CMTimeGetSeconds(item.duration) : 0;
    NSString *codec = item ? _codec : nil;
    // Some HLS items have no assetTrack but do expose the selected rendition's subtype.
    if (!codec && item && _audioGroup) {
        AVMediaSelectionOption *selected = [item.currentMediaSelection selectedMediaOptionInMediaSelectionGroup:_audioGroup];
        codec = SCMUniqueCodec(selected.mediaSubTypes);
    }
    AVAssetVariant *variant = item && !_hasVideo ? SCMCurrentVariant(_variants,_event) : nil;
    if (!codec) codec = SCMUniqueCodec(variant.audioAttributes.formatIDs);
    BOOL audioOnly = item && !_hasVideo && _event.averageVideoBitrate <= 0 && (_track || variant || _audioGroup);
    double declared = audioOnly ? _event.indicatedAverageBitrate : 0;
    double estimate = SCMMetadataRate(_estimate,declared,variant.averageBitRate);
    BOOL fromBox = _boxMean > 0 && !(estimate > 0);
    if (fromBox) estimate = _boxMean;
    double measured = _average > 0 ? _average : _trackMean;
    BOOL segmentRate = NO;
    if (!(estimate > 0) && !(measured > 0) && item) {
        estimate = SCMSegmentEstimate(audioOnly,_event.numberOfBytesTransferred,_event.segmentsDownloadedDuration);
        segmentRate = estimate > 0;
    }
    BOOL bufferRate = NO;
    if (!(estimate > 0) && !(measured > 0) && audioOnly && item && _event) {
        NSArray<NSValue *> *ranges = item.loadedTimeRanges;
        CMTimeRange range = ranges.count == 1 ? ranges.firstObject.CMTimeRangeValue : kCMTimeRangeInvalid;
        BOOL contiguous = CMTIMERANGE_IS_VALID(range) && CMTimeRangeContainsTime(range,item.currentTime);
        estimate = SCMBufferRate(&_buffer,contiguous,CMTimeGetSeconds(range.start),
                                 CMTimeGetSeconds(CMTimeRangeGetEnd(range)),_event.numberOfBytesTransferred);
        bufferRate = estimate > 0;
    }
    SCMRate rate = item ? SCMResolveRate(measured,estimate) : SCMResolveRate(0, 0);
    AVAudioPlayer *file = filePlayer;
    BOOL matchedFile = !item && file.isPlaying && file.volume > 0 && reported > 0 &&
                       SCMMatchesDuration(reported,file.duration);
    if (changed || (item && item != _seekItem) || (matchedFile && file != _seekFile)) {
        _trackToken++;
        _qualityHoldUntil = 0;
        _seekPlayer = nil;
        _seekItem = nil;
        _seekFile = nil;
    }
    if (item) {
        _seekPlayer = player;
        _seekItem = item;
    } else if (matchedFile) _seekFile = file;
    if (matchedFile) {
        NSDictionary *settings = file.settings;
        NSNumber *format = settings[AVFormatIDKey];
        codec = format ? SCMUniqueCodec(@[format]) : nil;
        if (codec) rate = SCMResolveRate(0,[settings[AVEncoderBitRateKey] doubleValue]);
    }
    // BANDWIDTH is a server declaration. Never present it as a measured audio rate.
    double nominal = SCMAudioBandwidth(audioOnly,_event.indicatedBitrate);
    if (!nominal && variant) nominal = SCMAudioBandwidth(audioOnly,variant.peakBitRate);
    BOOL nominalOnly = !rate.kbps && nominal > 0;
    NSString *rateString = rate.kbps ? [NSString stringWithFormat:@"%@%d kbps",
        rate.source == SCMRateEstimate ? @"≈ " : @"",rate.kbps] : nil;
    if (nominalOnly) rateString = [NSString stringWithFormat:@"标称 %.0f kbps",nominal/1000.];
    double speed = [info[MPNowPlayingInfoPropertyPlaybackRate] doubleValue];
    BOOL playing = item ? (player ? player.rate > 0 : (item.timebase && CMTimebaseGetRate(item.timebase) > 0)) : speed > 0;
    BOOL sameIdentity = title.length && [_heldIdentity isEqual:identity];
    BOOL sameSource = !item || item == _heldItem;
    BOOL hold = SCMCanReuseQuality(!playing || now < _qualityHoldUntil,sameIdentity,sameSource,_heldLength,reported);
    BOOL cached = hold && ((!codec && _heldCodec) || (!rateString && _heldRate));
    if (hold) {
        if (!codec) codec = _heldCodec;
        if (!rateString) rateString = _heldRate;
    }
    if (changed || !sameSource) {
        _heldCodec = _heldRate = _heldIdentity = nil;
        _heldItem = nil;
    }
    if (title.length && (item || matchedFile) && (codec || rateString)) {
        _heldCodec = codec;
        _heldRate = rateString;
        _heldItem = item;
        _heldIdentity = identity;
        _heldLength = reported > 0 ? reported : duration;
    }
    self.quality = [NSString stringWithFormat:@"%@ · %@", codec ?: @"编码未知",rateString ?: @"码率未知"];
    NSString *source = !item ? (_transitionStart ? @"切歌中" : @"未匹配到正在播放的 AVPlayerItem") :
        (player ? @"AVPlayer" : @"播放时间轴");
    NSString *kind = rate.source == SCMRateAverage ? @"音频平均值" :
        rate.source == SCMRateEstimate ? (estimate == _estimate ? @"音轨估算" : @"流声明均值") : @"无有效码率";
    if (fromBox && rate.source == SCMRateEstimate) kind = @"编码声明均值";
    if (segmentRate) kind = @"音频分段估算（含封装）";
    if (bufferRate) kind = @"缓冲媒体时长估算（含封装）";
    if (rate.source == SCMRateAverage && !(_average > 0)) kind = @"音轨字节与时长均值";
    if (nominalOnly) kind = @"标称带宽，非实测";
    if (cached) kind = playing ? @"定位中 · 保留同曲数据" : @"暂停 · 保留同曲数据";
    if (matchedFile) {
        source = @"AVAudioPlayer";
        kind = rate.kbps ? @"文件声明值" : @"无有效码率";
    }
    // Label only the evidence for the current rate. The user's requested
    // streaming setting never participates in bitrate selection.
    _qualitySource = !playing ? @"暂停 · 最近读数" :
        (cached ? @"同曲保留值" : (!item && !matchedFile ? @"未匹配播放项" : kind));
    self.diagnostics = [NSString stringWithFormat:@"%@ · %@\n播放器 %lu · 播放项 %lu · 音轨 %@\n访问日志 %@ · HLS 变体 %lu · 匹配 %@",
        source,kind,(unsigned long)players.count,(unsigned long)observedItems.count,
        item && _track ? @"有" : @"无",item && _event ? @"有" : @"无",
        (unsigned long)(item ? _variants.count : 0),variant ? @"是" : @"否"];
    if (item) {
        self.diagnostics = [self.diagnostics stringByAppendingFormat:
            @"\n日志 %lu 条 · 音频均值 %.0f · 估算 %.0f\n标称 %.0f · 声明均值 %.0f bps\n分段 %lld B / %.1f s · 视频 %@",
            (unsigned long)_eventsCount,_event.averageAudioBitrate,_estimate,_event.indicatedBitrate,
            _event.indicatedAverageBitrate,_event.numberOfBytesTransferred,_event.segmentsDownloadedDuration,
            _hasVideo ? @"有" : @"无"];
    }
    double elapsed = [info[MPNowPlayingInfoPropertyElapsedPlaybackTime] doubleValue];
    if (changed || elapsed != _reportedTime || !_reportedAt || (speed > 0) != self.playing) {
        _reportedAt = now;
        _reportedTime = elapsed;
    }
    self.duration = item && isfinite(duration) && duration > 0 ? duration : reported;
    self.playing = playing;
    double current = item ? CMTimeGetSeconds(item.currentTime) : elapsed + (now-_reportedAt)*speed;
    self.elapsed = isfinite(current) ? MAX(0, current) : 0;
    if (self.duration > 0) self.elapsed = MIN(self.elapsed, self.duration);
}
@end
