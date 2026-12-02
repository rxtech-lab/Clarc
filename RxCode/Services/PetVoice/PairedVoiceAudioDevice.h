#import <Foundation/Foundation.h>
#import <WebRTC/RTCPeerConnectionFactory.h>

NS_ASSUME_NONNULL_BEGIN
/// A mono, 24 kHz software device for the phone-facing peer. All PCM is signed 16-bit.
NS_SWIFT_SENDABLE
@interface PairedVoiceAudioDevice : NSObject
@property (atomic, copy, nullable) void (^receivePCM)(NSData *);
@property (atomic, readonly) NSUInteger transmittedSamples;
@property (nonatomic, readonly) RTCPeerConnectionFactory *makeFactory;
- (BOOL)enqueuePCM:(NSData *)pcm;
- (void)playCue:(NSData *)pcm;
- (void)flush;
- (void)shutdown;
@end
NS_ASSUME_NONNULL_END
