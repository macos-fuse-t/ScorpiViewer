#import "AudioClient.h"
#import "PlaybackBuffer.h"
#import <scorpi/protocol/audio.h>
#import <AudioToolbox/AudioToolbox.h>
#include <curl/curl.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

_Static_assert(SCORPI_AUDIO_RATE == 1000 * PlaybackMillisecond, "playback buffer rate");
_Static_assert(SCORPI_AUDIO_PLAYBACK_FRAME_BYTES == sizeof(PlaybackFrame), "playback buffer frame");

static OSStatus render(void *context, AudioUnitRenderActionFlags *flags,
                       const AudioTimeStamp *time, UInt32 bus, UInt32 frames, AudioBufferList *list) {
    AudioBuffer *out = &list->mBuffers[0];
    if (!PlaybackBufferRead(context, out->mData, out->mDataByteSize / sizeof(PlaybackFrame)))
        *flags |= kAudioUnitRenderAction_OutputIsSilence;
    return noErr;
}

static AudioUnit openOutput(PlaybackBuffer *buffer) {
    AudioComponentDescription desc = {kAudioUnitType_Output, kAudioUnitSubType_DefaultOutput,
                                      kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent component = AudioComponentFindNext(NULL, &desc);
    AudioUnit unit = NULL;
    if (!component || AudioComponentInstanceNew(component, &unit) != noErr) return NULL;
    AudioStreamBasicDescription fmt = {.mSampleRate = SCORPI_AUDIO_RATE, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = SCORPI_AUDIO_PLAYBACK_FRAME_BYTES, .mFramesPerPacket = 1,
        .mBytesPerFrame = SCORPI_AUDIO_PLAYBACK_FRAME_BYTES,
        .mChannelsPerFrame = SCORPI_AUDIO_PLAYBACK_CHANNELS, .mBitsPerChannel = 16};
    AURenderCallbackStruct callback = {render, buffer};
    if (AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input,
                             0, &fmt, sizeof(fmt)) != noErr ||
        AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input,
                             0, &callback, sizeof(callback)) != noErr ||
        AudioUnitInitialize(unit) != noErr || AudioOutputUnitStart(unit) != noErr) {
        AudioComponentInstanceDispose(unit);
        return NULL;
    }
    return unit;
}

static size_t collectResponse(char *ptr, size_t size, size_t count, void *context) {
    NSMutableData *data = (__bridge NSMutableData *)context;
    size_t bytes = size * count;
    if (bytes > 4096 - data.length) return 0;
    [data appendBytes:ptr length:bytes];
    return bytes;
}

// A frame can span multiple reads, including when the VM and speakers are idle.
static BOOL readBytes(int fd, void *out, size_t length, BOOL allowIdle) {
    uint8_t *p = out;
    while (length) {
        struct pollfd pollfd = {fd, POLLIN, 0};
        int ready = poll(&pollfd, 1, allowIdle ? -1 : 2000);
        if (ready < 0 && errno == EINTR) continue;
        if (ready <= 0) return NO;
        ssize_t n = recv(fd, p, length, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        allowIdle = NO;
        p += n;
        length -= n;
    }
    return YES;
}

static BOOL readable(int fd, int milliseconds) {
    struct pollfd pollfd = {fd, POLLIN, 0};
    return poll(&pollfd, 1, milliseconds) != 0;
}

static BOOL sendControl(int fd, uint32_t type, uint32_t tag) {
    struct scorpi_audio_header h = scorpi_audio_encode(type, tag, 0, SCORPI_AUDIO_PLAYBACK, 0);
    const uint8_t *p = (const uint8_t *)&h;
    size_t left = sizeof(h);
    while (left) {
        ssize_t n = send(fd, p, left, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        p += n;
        left -= n;
    }
    return YES;
}

@implementation AudioClient {
    NSString *_daemonPath, *_url, *_mutePreferenceKey;
    NSCondition *_condition;
    BOOL _running, _enabled;
    int _fd;
    PlaybackBuffer _buffer;
}

@synthesize available = _available;

- (instancetype)initWithDaemonSocket:(NSString *)path vmID:(NSString *)vmID {
    if ((self = [super init])) {
        _condition = [NSCondition new];
        _daemonPath = [path copy];
        NSCharacterSet *safe = [NSCharacterSet characterSetWithCharactersInString:
                                @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-."];
        _url = [NSString stringWithFormat:@"http://localhost/v1/vms/%@/audio",
                [vmID stringByAddingPercentEncodingWithAllowedCharacters:safe]];
        _fd = -1;
        _mutePreferenceKey = [@"ScorpiAudioMuted." stringByAppendingString:vmID];
        _enabled = ![NSUserDefaults.standardUserDefaults boolForKey:_mutePreferenceKey];
        _buffer.lock = OS_UNFAIR_LOCK_INIT;
        PlaybackBufferReset(&_buffer);
    }
    return self;
}

- (BOOL)available {
    [_condition lock];
    BOOL result = _available;
    [_condition unlock];
    return result;
}

- (BOOL)enabled {
    [_condition lock];
    BOOL result = _enabled;
    [_condition unlock];
    return result;
}

- (void)setEnabled:(BOOL)value {
    [_condition lock];
    _enabled = value;
    [NSUserDefaults.standardUserDefaults setBool:!value forKey:_mutePreferenceKey];
    if (!value) {
        if (_fd >= 0) {
            shutdown(_fd, SHUT_RDWR);
            // The worker still owns close(). Retire this session before a quick re-enable.
            _fd = -1;
        }
        PlaybackBufferReset(&_buffer);
    }
    [_condition signal];
    [_condition unlock];
}

- (void)stop {
    [_condition lock];
    _running = NO;
    if (_fd >= 0) shutdown(_fd, SHUT_RDWR);
    [_condition signal];
    [_condition unlock];
}

- (void)start {
    [_condition lock];
    if (!_running) {
        _running = YES;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{ [self run]; });
    }
    [_condition unlock];
}

- (NSDictionary *)discover {
    CURL *curl = curl_easy_init();
    if (!curl) return nil;
    NSMutableData *body = [NSMutableData data];
    curl_easy_setopt(curl, CURLOPT_URL, _url.UTF8String);
    curl_easy_setopt(curl, CURLOPT_UNIX_SOCKET_PATH, _daemonPath.fileSystemRepresentation);
    curl_easy_setopt(curl, CURLOPT_PROXY, "");
    curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, 1500L);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, collectResponse);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, (__bridge void *)body);
    CURLcode result = curl_easy_perform(curl);
    long status = 0;
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
    curl_easy_cleanup(curl);
    if (result != CURLE_OK || status != 200) return nil;
    id envelope = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
    if (![envelope isKindOfClass:NSDictionary.class]) return nil;
    id data = envelope[@"data"];
    return [data isKindOfClass:NSDictionary.class] ? data : nil;
}

- (void)playSession:(int)fd {
    struct scorpi_audio_header h;
    if (!sendControl(fd, SCORPI_AUDIO_HELLO, 0) || !readBytes(fd, &h, sizeof(h), NO) ||
        !scorpi_audio_decode(&h) || h.type != SCORPI_AUDIO_WELCOME ||
        h.length || !(h.flags & SCORPI_AUDIO_PLAYBACK) || !sendControl(fd, SCORPI_AUDIO_SET_STATE, 1))
        return;
    AudioUnit unit = NULL;
    uint32_t stream = 0;
    uint8_t pcm[SCORPI_AUDIO_MAX_PCM];
    while (YES) {
        if (unit && !stream) {
            // Windows ends a stream right after its last packet. Let the rest be
            // heard, unless a new stream comes first and continues it.
            for (int wait = 500; wait > 0 && !PlaybackBufferEnded(&_buffer) && !readable(fd, 5); wait -= 5);
            if (!readable(fd, 0)) {
                AudioOutputUnitStop(unit);
                AudioComponentInstanceDispose(unit);
                unit = NULL;
                PlaybackBufferReset(&_buffer);
            }
        }
        if (!readBytes(fd, &h, sizeof(h), YES) || !scorpi_audio_decode(&h)) break;
        uint32_t length = h.length, incoming = h.stream;
        if (h.type == SCORPI_AUDIO_PLAYBACK_STATE && !length && h.tag == 1) {
            stream = incoming;
            if (!stream) PlaybackBufferFinish(&_buffer);
            if (stream && !unit) {
                unit = openOutput(&_buffer);
                if (!unit) { NSLog(@"Cannot start Mac audio output"); break; }
            }
        } else if (h.type == SCORPI_AUDIO_PLAYBACK_PCM) {
            if (!length || length > sizeof(pcm) || length % SCORPI_AUDIO_PLAYBACK_FRAME_BYTES)
                break;
            if (!readBytes(fd, pcm, length, NO)) break;
            if (!stream || incoming != stream) continue;
            [_condition lock];
            if (_running && _enabled && _fd == fd)
                PlaybackBufferWrite(&_buffer, pcm, length / SCORPI_AUDIO_PLAYBACK_FRAME_BYTES);
            [_condition unlock];
        } else {
            break;
        }
    }
    if (unit) {
        AudioOutputUnitStop(unit);
        AudioComponentInstanceDispose(unit);
    }
    PlaybackBufferReset(&_buffer);
}

- (void)run {
    while (YES) {
        @autoreleasepool {
            [_condition lock];
            // A Viewer opened muted still needs to discover the device for the menu.
            while (_running && !_enabled && _available) [_condition wait];
            BOOL running = _running;
            [_condition unlock];
            if (!running) return;

            NSDictionary *info = [self discover];
            NSString *path = info[@"socket"];
            BOOL available = [info[@"present"] isEqual:@YES] &&
                [info[@"directions"] isKindOfClass:NSArray.class] &&
                [info[@"directions"] containsObject:@"playback"] &&
                [path isKindOfClass:NSString.class] && path.isAbsolutePath;
            struct sockaddr_un addr = {.sun_family = AF_UNIX};
            int fd = -1;
            if (available && strlcpy(addr.sun_path, path.fileSystemRepresentation, sizeof(addr.sun_path)) < sizeof(addr.sun_path))
                fd = socket(AF_UNIX, SOCK_STREAM, 0);
            [_condition lock];
            _available = available;
            BOOL connectNow = _running && _enabled && fd >= 0;
            if (connectNow) _fd = fd;
            [_condition unlock];
            if (connectNow) {
                int yes = 1;
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
                if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
                    [_condition lock];
                    BOOL play = _running && _enabled && _fd == fd;
                    [_condition unlock];
                    if (play) [self playSession:fd];
                }
            }
            [_condition lock];
            _fd = -1;
            if (fd >= 0) close(fd);
            if (_running && (_enabled || !available))
                [_condition waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:available ? 0.5 : 3]];
            [_condition unlock];
        }
    }
}
@end
