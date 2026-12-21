#ifndef VP_VIRTIO_SOUND_PRIVATE_H
#define VP_VIRTIO_SOUND_PRIVATE_H

#import "VPVirtIOSoundAudioServerDriver.h"

#include <IOKit/IOKitLib.h>
#include <mach-o/dyld.h>
#include <mach/mach_time.h>
#include <math.h>
#include <notify.h>
#include <os/log.h>
#include <stdatomic.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#include "VPVirtIOSoundClock.h"
#include "VPVirtIOSoundConverter.h"
#include "VPVirtIOSoundFilter.h"
#include "VPVirtIOSoundLatency.h"
#include "VPVirtIOSoundProtocol.h"
#include "VPVirtIOSoundRing.h"

// Newer CoreAudio spelling of element 0; both arms of the mute check accept
// the raw 0 regardless.
#ifndef kAudioObjectPropertyElementMain
#define kAudioObjectPropertyElementMain 0
#endif

// MARK: - Constants

/// The macOS plugin's timestamp period: 260 ms of frames.
static const double kTimestampPeriodSeconds = 0.26;
static const UInt32 kSafetyOffsetFrames = 100;
/// How often queued periods are handed to the device: 1/24 s, as the macOS
/// plugin flushes, a little under half a period.
static const uint64_t kFlushIntervalNanoseconds = NSEC_PER_SEC / 24;
static const uint32_t kAsyncReferenceCount = 3;
/// Periods of the input ring the kernel holds at a time, as the macOS plugin
/// keeps (`kInputInitialBuffers`).
static const uint32_t kInputReadsInFlight = 4;
/// Periods captured before reads are served (VPVirtIOSoundRing.h, the input
/// reader), and the most that may be buffered before the oldest are dropped.
static const uint32_t kInputLeadPeriods = 2;
static const uint32_t kInputMaximumBacklogPeriods = 4;
/// How long a stopped input stream waits for its reads to come back before
/// it releases the device with them still out.
static const uint64_t kInputDrainNanoseconds = NSEC_PER_SEC;
/// A start that finds the trigger file also writes what it captures, as the
/// host sent it, to the path beside it, up to the limit. For comparing the
/// capture with what a recording app makes of it.
static const char *const kInputDumpTrigger = "/var/mobile/vpinput.dump";
static const char *const kInputDumpPath = "/var/mobile/vpinput.raw";
static const uint64_t kInputDumpMaximumBytes = 16 * 1024 * 1024;
/// Where the capture's low cut sits. See VPVirtIOSoundFilter.h.
static const double kInputHighPassHertz = 120;

/// How the speaker's queued latency is followed (VPVirtIOSoundLatency.h): a
/// window of in-flight counts every five seconds, once a run has settled as
/// long; up after two windows that ask for more, down after twelve, a minute,
/// that ask for less.
static const uint64_t kLatencyWindowNanoseconds = 5 * NSEC_PER_SEC;
static const uint64_t kLatencySettleNanoseconds = 5 * NSEC_PER_SEC;
static const uint32_t kLatencyRisingWindows = 2;
static const uint32_t kLatencyFallingWindows = 12;

/// What vphoned posts after it stores `VPhoneVirtIOSoundHostLatency`.
static const char *const kHostLatencyNotification = "com.vphone.audio.host-latency";

/// The speaker volume control's range. VirtualAudio maps the guest's volume
/// onto it in a straight line and reads the decibels back, so the range is
/// only how the guest's volume reaches the plugin: `applyGain` takes the
/// position in it, not the decibels, as the gain.
static const float kSpeakerMinimumDecibels = -36.0f;
static const float kMicrophoneMinimumDecibels = -60.0f;

static CFStringRef const kSettingsDomain = CFSTR("com.apple.coreaudio");

/// The data sources the macOS plugin selects: the internal speaker for its
/// output and the internal microphone for its input ('ispk', 'imic'; no SDK
/// constant carries them).
static const UInt32 kVPDataSourceInternalSpeaker = 0x6973706b;
static const UInt32 kVPDataSourceInternalMicrophone = 0x696d6963;

/// `kAudioDevicePropertyMute` ('mute'), which the trimmed iPhoneOS CoreAudio
/// headers leave out (AudioHardwareBase.h stops at the server-side set).
static const UInt32 kVPDevicePropertyMute = 0x6d757465;

/// `kAudioDevicePropertyNominalSampleRate` ('nsrt'), absent from the same
/// trimmed headers.
static const UInt32 kVPDevicePropertyNominalSampleRate = 0x6e737274;

/// The rate a ringtone-preview aggregate runs the vdef at. The virtio wire
/// itself only offers 48000, so the device advertises this rate beside it
/// and the mix converts into the wire rate.
static const double kVPAlternateRate = 44100;


// MARK: - Resampler & Mix Types

static const uint32_t kResampleChunkFrames = 512;
static const uint32_t kResampleScratchFrames = 1024;

/// What `writeMixBlock` captures instead of the stream object: the I/O
/// thread must not touch Objective-C, so it gets plain pointers that live as
/// long as the device.
typedef struct {
    VPVirtIOSoundRing *ring;
    _Atomic uint32_t *halRate;
    VPVirtIOSoundConverter *resampler;
    float *scratch;
    uint32_t bytesPerFrame;
    uint32_t wireRate;
    uint32_t channels;
    /// The gain the device's volume and mute controls ask for, as the bits
    /// of a float; and the gain the last block ended at, the I/O thread's
    /// own. Applied to float samples only, which is what the device offers.
    bool isFloat;
    _Atomic uint32_t gainBits;
    float appliedGain;
    /// The lead, in bytes, that the first write after a start queues ahead
    /// of its frames. The stream's queue sets it at the start; the I/O thread
    /// takes it.
    _Atomic uint32_t leadRequest;
    /// Since the last start: frames the HAL handed over, bytes that went into
    /// the ring, bytes the ring refused because the device had not returned
    /// the space, and bytes of silence queued as the lead.
    _Atomic uint64_t framesIn;
    _Atomic uint64_t bytesOut;
    _Atomic uint64_t dropped;
    _Atomic uint64_t leadOut;
} VPMixState;


// MARK: - Shared Helpers

os_log_t VPLog(void);
BOOL VPVirtIOSoundDebugLogEnabled(void);
void VPLogToFile(const char *format, ...) __attribute__((format(printf, 1, 2)));
BOOL VPImageLoaded(const char *fragment);
NSString *VPFourCC(UInt32 code);
void VPLogSelectorQuery(const char *operation, const AudioObjectPropertyAddress *address);

UInt32 VPTransportType(void);
const char *VPMachine(void);
int VPGuestProductID(void);
NSString *VPDeviceUID(ASDStreamDirection direction, unsigned index);
void VPEnsureVirtualAudioProduct(void);
uint32_t VPLeadPeriods(void);
double VPStoredHostLatency(void);
double VPNominalRateOverride(void);

uint32_t VPGainBits(float gain);
int VPMixWrite(VPMixState *mix, void *buffer, UInt32 frameCount);

// MARK: - Stream

typedef NS_ENUM(NSInteger, VPStreamState) {
    /// The virtio stream is released; SET_PARAMS comes first.
    VPStreamStateIdle,
    /// Started on the device, and CoreAudio is doing I/O.
    VPStreamStateRunning,
    /// CoreAudio stopped; the device stops once what it holds comes back.
    VPStreamStateDraining,
    /// Input only: the device was released with reads still out, and the
    /// stream waits for them before it can be set up again.
    VPStreamStateReleasing,
};

/// The refcon of one async transfer: the stream, and the transfer's bytes in
/// its ring.
typedef struct {
    void *stream;
    uint32_t offset;
    uint32_t length;
} VPTransfer;

/// What the output and input streams share: the virtio stream's identity and
/// format, the serial queue its device commands and completions run on, and
/// the property inventory.
@interface VPVirtIOSoundStream : ASDStream {
@protected
    io_connect_t _connection;
    ASDStreamDirection _direction;
    uint32_t _streamID;
    VPVirtIOSoundStreamFormat _format;
    uint32_t _periodBytes;
    uint32_t _bufferBytes;
    dispatch_queue_t _queue;
    IONotificationPortRef _port;
    VPStreamState _state;
    BOOL _reportedTransferError;
    /// When CoreAudio last started the stream, for the counters' rates.
    uint64_t _startedAt;
}
- (instancetype)initWithConnection:(io_connect_t)connection
                          streamID:(uint32_t)streamID
                            format:(VPVirtIOSoundStreamFormat)format
                         direction:(ASDStreamDirection)direction
                            plugin:(ASDPlugin *)plugin;
/// Frames, at the wire rate, between the guest's I/O and the host's.
@property (nonatomic, readonly) UInt32 queuedLatencyFrames;
/// Called on the stream's queue when `queuedLatencyFrames` changed. Set once,
/// by the device, before the stream runs.
@property (copy, nonatomic) void (^queuedLatencyChanged)(UInt32 frames);
/// The device the stream belongs to, which is where its rate is changed.
@property (weak, nonatomic) ASDAudioDevice *device;
/// Whether the stream answers `kVPAlternateRate` beside the wire rate,
/// converting between the two itself.
@property (nonatomic, readonly) BOOL offersAlternateRate;
/// What the device's volume and mute controls come to, 0 to 1.
- (void)setGain:(float)gain;
- (ASDStreamFormat *)physicalFormatAtRate:(double)rate;
- (void)logFormatWithLeadPeriods:(uint32_t)leadPeriods;
- (kern_return_t)callSelector:(uint32_t)selector;
- (BOOL)prepareDevice;
- (void)releaseDevice;
- (void)reportTransferError:(IOReturn)result length:(uint32_t)length;
@end


// MARK: - Output stream

@interface VPVirtIOSoundOutputStream : VPVirtIOSoundStream
- (instancetype)initWithConnection:(io_connect_t)connection
                          streamID:(uint32_t)streamID
                            format:(VPVirtIOSoundStreamFormat)format
                            plugin:(ASDPlugin *)plugin;
- (void)transferCompletedWithLength:(uint32_t)length result:(IOReturn)result;
@end

// MARK: - Input stream

@interface VPVirtIOSoundInputStream : VPVirtIOSoundStream
- (instancetype)initWithConnection:(io_connect_t)connection
                          streamID:(uint32_t)streamID
                            format:(VPVirtIOSoundStreamFormat)format
                            plugin:(ASDPlugin *)plugin;
- (void)readCompletedAtOffset:(uint32_t)offset result:(IOReturn)result argument:(uint64_t)argument;
@end

/// One open user client of an `AppleVirtIOSound` service. The service's
/// speaker and microphone devices share it, as the output and input streams
/// of the macOS plugin's one device do; each stream still talks to the
/// kernel from its own queue.
@interface VPVirtIOSoundConnection : NSObject
- (instancetype)initWithService:(io_service_t)service;
@property (nonatomic, readonly) io_connect_t port;
@property (nonatomic, readonly) uint32_t streamCount;
/// PCM_INFO for one virtio stream.
- (BOOL)getInfo:(VPVirtIOSoundPCMInfo *)info forStream:(uint32_t)streamID;
@end


@class VPVirtIOSoundDevice;

/// iOS's ASD controls refuse every change a client asks for. A set of the
/// control's value — and of the device's `vold` or `mute`, which the HAL
/// turns into one — ends in `changeDecibelValue:`, `changeScalarValue:` or
/// `changeValue:`, and the framework's own return NO (each is `mov w0, #0;
/// ret` in the guest's AudioServerDriver): the driver is expected to
/// subclass them. Until it does the HAL answers 'what', VirtualAudio logs
/// `FAIL … selector "vold"`, and the guest's volume moves nothing. These
/// take the change and tell the device, which turns it into the gain its
/// streams apply.
@interface VPVirtIOSoundLevelControl : ASDLevelControl
@property (weak, nonatomic) VPVirtIOSoundDevice *device;
@end

@interface VPVirtIOSoundMuteControl : ASDBooleanControl
@property (weak, nonatomic) VPVirtIOSoundDevice *device;
@end

@interface VPVirtIOSoundDevice : ASDAudioDevice {
@package
    VPVirtIOSoundConnection *_connection;
    /// The scope of everything the device has: its streams and its controls.
    ASDStreamDirection _direction;
    VPVirtIOSoundClock _clock;
    /// The virtio wire rate, the only rate the device actually runs at.
    double _wireRate;
    /// The second advertised rate, or 0 when the wire rate leaves nothing to
    /// convert (44100 beside 48000).
    double _alternateRate;
    /// The nominal rate the clock last ran, so a re-set of the current rate
    /// does not re-anchor it.
    double _clockRate;
    /// The mute control `addControls` registered, for the device-level
    /// mute selector's forwarding below.
    ASDBooleanControl *_muteControl;
    ASDLevelControl *_volumeControl;
    /// The device's streams, which apply the gain the controls come to.
    NSMutableArray<VPVirtIOSoundStream *> *_streams;
    /// The mute state the device-level selector answers; shadowed beside the
    /// control because the control's own value is only reachable through its
    /// 'bcvl' property, whose getter shape the guest ASD does not publish.
    UInt32 _muteState;
    /// B520 routing selects a hardware processing mode on PuffinOutput.
    /// The virtual device has no board DSP; retain the requested native mode
    /// as a synchronous HAL property while the host receives ordinary PCM.
    _Atomic UInt32 _homePodMode;
    /// The speaker's output latency and its parts, on `_latencyQueue`: what
    /// the stream keeps queued ahead of the host (wire frames), what the
    /// Mac's output device adds (seconds), and the figure last handed to the
    /// HAL. `_latencyRate` is the nominal rate it is counted in, which a
    /// rate change moves from another thread.
    dispatch_queue_t _latencyQueue;
    UInt32 _queuedLatencyFrames;
    double _hostLatency;
    UInt32 _requestedLatency;
    _Atomic uint32_t _latencyRate;
}
/// The device for one direction of a service's streams, or nil when the
/// service has no usable stream that way.
- (instancetype)initWithConnection:(VPVirtIOSoundConnection *)connection
                         direction:(ASDStreamDirection)direction
                             index:(unsigned)index
                            plugin:(ASDPlugin *)plugin;
- (void)addControls;
- (void)volumeChanged;
- (void)muteChangedTo:(BOOL)muted;
/// The speaker's part of the host's output latency changed; see
/// `updateOutputLatency:`.
- (void)hostLatencyChangedTo:(double)seconds;
@property (nonatomic, readonly) BOOL isSpeaker;
@end

@interface VPVirtIOSoundPlugin : ASDPlugin
@end


#endif
