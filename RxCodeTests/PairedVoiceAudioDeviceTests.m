#import <XCTest/XCTest.h>
#import "../RxCode/Services/PetVoice/PairedVoiceAudioDevice.h"
#import "../RxCode/Services/PetVoice/PetRTCAudioDeviceProtocol.h"

@interface PairedVoiceAudioDevice (Testing) <RTCAudioDevice>
@end

@interface TestCallAudioDelegate : NSObject <RTCAudioDeviceDelegate>
@property (atomic) NSUInteger inputTicks, outputTicks, nonzeroTicks;
@property (atomic) BOOL changedThread;
@property (strong) NSThread *audioThread;
@end

@implementation TestCallAudioDelegate
- (void)checkThread {
    @synchronized (self) {
        if (!self.audioThread) self.audioThread = NSThread.currentThread;
        if (self.audioThread != NSThread.currentThread || self.audioThread.isMainThread) self.changedThread = YES;
    }
}
- (RTCAudioDeviceGetPlayoutDataBlock)getPlayoutData {
    return ^OSStatus(AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, NSInteger bus, UInt32 frames, AudioBufferList *data) {
        [self checkThread];
        if (frames != 240) return kAudio_ParamError;
        int16_t *out = data->mBuffers[0].mData;
        for (UInt32 i = 0; i < frames; i++) out[i] = 4321;
        self.outputTicks++;
        return noErr;
    };
}
- (RTCAudioDeviceDeliverRecordedDataBlock)deliverRecordedData {
    return ^OSStatus(AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, NSInteger bus, UInt32 frames,
                     const AudioBufferList *data, void *ctx, RTCAudioDeviceRenderRecordedDataBlock render) {
        [self checkThread];
        if (!data || frames != 240) return kAudio_ParamError;
        const int16_t *samples = data->mBuffers[0].mData;
        if (samples[0] == 1234 && samples[frames - 1] == 1234) self.nonzeroTicks++;
        self.inputTicks++;
        return noErr;
    };
}
- (double)preferredInputSampleRate { return 24000; }
- (double)preferredOutputSampleRate { return 24000; }
- (NSTimeInterval)preferredInputIOBufferDuration { return 0.01; }
- (NSTimeInterval)preferredOutputIOBufferDuration { return 0.01; }
- (void)dispatchAsync:(dispatch_block_t)block { block(); }
- (void)dispatchSync:(dispatch_block_t)block { block(); }
- (void)notifyAudioInputParametersChange {}
- (void)notifyAudioOutputParametersChange {}
- (void)notifyAudioInputInterrupted {}
- (void)notifyAudioOutputInterrupted {}
@end

@interface PairedVoiceAudioDeviceTests : XCTestCase
@end
@implementation PairedVoiceAudioDeviceTests
- (void)testCueMixesIntoPhoneOutputWithoutExtendingSpeech {
    PairedVoiceAudioDevice *device = [PairedVoiceAudioDevice new];
    TestCallAudioDelegate *calls = [TestCallAudioDelegate new];
    XCTAssertTrue([device initializeWithDelegate:calls]);
    int16_t speech[240], cue[240];
    for (NSUInteger i = 0; i < 240; i++) { speech[i] = 1000; cue[i] = 234; }
    XCTAssertTrue([device enqueuePCM:[NSData dataWithBytes:speech length:sizeof(speech)]]);
    [device playCue:[NSData dataWithBytes:cue length:sizeof(cue)]];
    XCTAssertTrue([device startRecording]);
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2];
    while (calls.inputTicks < 3 && deadline.timeIntervalSinceNow > 0) [NSThread sleepForTimeInterval:0.01];
    [device shutdown];
    XCTAssertEqual(calls.nonzeroTicks, 1u);
    XCTAssertEqual(device.transmittedSamples, 240u);
}

- (void)testSoftwareClockTransfersBothDirectionsWithoutHardwareAndStops {
    PairedVoiceAudioDevice *device = [PairedVoiceAudioDevice new];
    TestCallAudioDelegate *calls = [TestCallAudioDelegate new];
    XCTAssertTrue([device initializeWithDelegate:calls]);
    XCTestExpectation *decoded = [self expectationWithDescription:@"Decoded phone speech"];
    __block BOOL delivered = NO;
    device.receivePCM = ^(NSData *pcm) {
        if (!delivered && pcm.length == 480 && ((const int16_t *)pcm.bytes)[0] == 4321) {
            delivered = YES;
            [decoded fulfill];
        }
    };
    int16_t samples[240];
    for (NSUInteger i = 0; i < 240; i++) samples[i] = 1234;
    XCTAssertTrue([device enqueuePCM:[NSData dataWithBytes:samples length:sizeof(samples)]]);
    XCTAssertFalse([device enqueuePCM:[NSMutableData dataWithLength:24000 * 30 * 2 + 2]]);
    XCTAssertTrue([device startPlayout]);
    XCTAssertTrue([device startRecording]);
    [self waitForExpectations:@[decoded] timeout:2];
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:2];
    while (calls.inputTicks < 4 && until.timeIntervalSinceNow > 0) [NSThread sleepForTimeInterval:0.01];
    XCTAssertGreaterThanOrEqual(calls.inputTicks, 4u);
    XCTAssertEqual(calls.nonzeroTicks, 1u);
    XCTAssertEqual(device.transmittedSamples, 240u);
    XCTAssertFalse(calls.changedThread);
    [device stopRecording];
    XCTAssertTrue([device enqueuePCM:[NSData dataWithBytes:samples length:sizeof(samples)]]);
    [device flush];
    NSUInteger ticks = calls.inputTicks;
    [device startRecording];
    until = [NSDate dateWithTimeIntervalSinceNow:2];
    while (calls.inputTicks < ticks + 3 && until.timeIntervalSinceNow > 0) [NSThread sleepForTimeInterval:0.01];
    [device shutdown];
    XCTAssertEqual(device.transmittedSamples, 240u);
    ticks = calls.inputTicks;
    [NSThread sleepForTimeInterval:0.05];
    XCTAssertEqual(ticks, calls.inputTicks);
    XCTAssertFalse(device.isInitialized);
    XCTAssertFalse([device startRecording]);
}
@end
