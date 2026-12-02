#import "PairedVoiceAudioDevice.h"
#import "PetRTCAudioDeviceProtocol.h"
#import <CoreAudio/HostTime.h>
#import <mach/mach_time.h>

enum { framesPerTick = 240, queueCapacity = 24000 * 30 };

@interface PairedVoiceAudioDevice () <RTCAudioDevice>
@end

@implementation PairedVoiceAudioDevice {
    NSCondition *_state;
    NSThread *_worker;
    id<RTCAudioDeviceDelegate> _delegate;
    BOOL _playing, _recording, _closed;
    NSLock *_output;
    int16_t _samples[queueCapacity];
    NSData *_cue;
    NSUInteger _cueOffset;
    NSUInteger _head, _count, _sent;
}

- (instancetype)init {
    if ((self = [super init])) {
        _state = [NSCondition new];
        _output = [NSLock new];
    }
    return self;
}
- (RTCPeerConnectionFactory *)makeFactory {
    return [[RTCPeerConnectionFactory alloc] initWithEncoderFactory:nil decoderFactory:nil audioDevice:self];
}
- (double)deviceInputSampleRate { return 24000; }
- (double)deviceOutputSampleRate { return 24000; }
- (NSInteger)inputNumberOfChannels { return 1; }
- (NSInteger)outputNumberOfChannels { return 1; }
- (NSTimeInterval)inputIOBufferDuration { return 0.01; }
- (NSTimeInterval)outputIOBufferDuration { return 0.01; }
- (NSTimeInterval)inputLatency { return 0; }
- (NSTimeInterval)outputLatency { return 0; }
- (BOOL)isInitialized {
    [_state lock]; BOOL yes = _delegate != nil; [_state unlock]; return yes;
}
- (BOOL)initializeWithDelegate:(id<RTCAudioDeviceDelegate>)delegate {
    [_state lock];
    if (_closed || _delegate) { [_state unlock]; return NO; }
    _delegate = delegate;
    _worker = [[NSThread alloc] initWithTarget:self selector:@selector(pump) object:nil];
    _worker.name = @"RxCode paired call audio";
    // The WebRTC worker wakes this thread for playout and recording at default QoS.
    _worker.qualityOfService = NSQualityOfServiceDefault;
    [_worker start];
    [_state unlock];
    return YES;
}
- (BOOL)isPlayoutInitialized { return self.isInitialized; }
- (BOOL)isRecordingInitialized { return self.isInitialized; }
- (BOOL)initializePlayout { return self.isInitialized; }
- (BOOL)initializeRecording { return self.isInitialized; }
- (BOOL)isPlaying { [_state lock]; BOOL yes = _playing; [_state unlock]; return yes; }
- (BOOL)isRecording { [_state lock]; BOOL yes = _recording; [_state unlock]; return yes; }
- (BOOL)startPlayout {
    [_state lock]; BOOL ok = _delegate && !_closed; _playing = ok; [_state signal]; [_state unlock]; return ok;
}
- (BOOL)startRecording {
    [_state lock]; BOOL ok = _delegate && !_closed; _recording = ok; [_state signal]; [_state unlock]; return ok;
}
- (BOOL)stopPlayout { [_state lock]; _playing = NO; [_state unlock]; return YES; }
- (BOOL)stopRecording { [_state lock]; _recording = NO; [_state unlock]; [self flush]; return YES; }

- (BOOL)enqueuePCM:(NSData *)pcm {
    if (pcm.length % sizeof(int16_t)) return NO;
    NSUInteger size = pcm.length / sizeof(int16_t);
    [_output lock];
    if (size > queueCapacity - _count) { [_output unlock]; return NO; }
    NSUInteger tail = (_head + _count) % queueCapacity;
    NSUInteger first = MIN(size, queueCapacity - tail);
    if (first) memcpy(_samples + tail, pcm.bytes, first * sizeof(int16_t));
    if (size > first) memcpy(_samples, ((const int16_t *)pcm.bytes) + first, (size - first) * sizeof(int16_t));
    _count += size;
    [_output unlock];
    return YES;
}
- (void)playCue:(NSData *)pcm {
    [_output lock];
    if (!_cue && pcm.length && pcm.length % sizeof(int16_t) == 0) {
        _cue = [pcm copy];
        _cueOffset = 0;
    }
    [_output unlock];
}
- (void)flush { [_output lock]; _head = 0; _count = 0; _cue = nil; [_output unlock]; }
- (NSUInteger)transmittedSamples { [_output lock]; NSUInteger value = _sent; [_output unlock]; return value; }

- (void)pump {
    uint64_t step = AudioConvertNanosToHostTime(10000000);
    uint64_t next = mach_absolute_time();
    for (;;) { @autoreleasepool {
        [_state lock];
        while (!_closed && !_playing && !_recording) { [_state wait]; next = mach_absolute_time(); }
        if (_closed) { _worker = nil; [_state broadcast]; [_state unlock]; return; }
        BOOL play = _playing, record = _recording;
        id<RTCAudioDeviceDelegate> delegate = _delegate;
        [_state unlock];
        AudioTimeStamp ts = {.mHostTime = mach_absolute_time(), .mFlags = kAudioTimeStampHostTimeValid};
        AudioUnitRenderActionFlags flags = 0;
        int16_t samples[framesPerTick] = {0};
        AudioBufferList list = {1, {{1, sizeof(samples), samples}}};
        if (play && delegate.getPlayoutData(&flags, &ts, 0, framesPerTick, &list) == noErr) {
            void (^receive)(NSData *) = self.receivePCM;
            if (receive) receive([NSData dataWithBytes:samples length:sizeof(samples)]);
        }
        if (record) {
            memset(samples, 0, sizeof(samples));
            [_output lock];
            NSUInteger take = MIN(_count, framesPerTick), first = MIN(take, queueCapacity - _head);
            memcpy(samples, _samples + _head, first * sizeof(int16_t));
            if (take > first) memcpy(samples + first, _samples, (take - first) * sizeof(int16_t));
            NSUInteger cueFrames = 0;
            if (_cue) {
                const int16_t *cue = _cue.bytes;
                cueFrames = MIN(framesPerTick, _cue.length / sizeof(int16_t) - _cueOffset);
                for (NSUInteger i = 0; i < cueFrames; i++) {
                    int mixed = samples[i] + cue[_cueOffset + i];
                    samples[i] = MIN(INT16_MAX, MAX(INT16_MIN, mixed));
                }
            }
            flags = 0;
            list.mBuffers[0] = (AudioBuffer){1, sizeof(samples), samples};
            if (delegate.deliverRecordedData(&flags, &ts, 1, framesPerTick, &list, NULL, nil) == noErr) {
                _cueOffset += cueFrames;
                if (_cueOffset == _cue.length / sizeof(int16_t)) _cue = nil;
                _head = (_head + take) % queueCapacity; _count -= take; _sent += take;
            }
            [_output unlock];
        }
        next += step;
        if (next < mach_absolute_time()) next = mach_absolute_time() + step;
        mach_wait_until(next);
    }}
}
- (void)shutdown {
    self.receivePCM = nil;
    [_state lock];
    _closed = YES; _playing = NO; _recording = NO;
    [_state broadcast];
    while (_worker && NSThread.currentThread != _worker) [_state wait];
    _delegate = nil;
    [_state unlock];
    [self flush];
}
- (BOOL)terminateDevice { [self shutdown]; return YES; }
@end
