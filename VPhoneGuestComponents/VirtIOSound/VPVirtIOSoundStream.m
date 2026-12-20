#import "VPVirtIOSoundPrivate.h"

@implementation VPVirtIOSoundStream

- (instancetype)initWithConnection:(io_connect_t)connection
                          streamID:(uint32_t)streamID
                            format:(VPVirtIOSoundStreamFormat)format
                         direction:(ASDStreamDirection)direction
                            plugin:(ASDPlugin *)plugin {
    self = [super initWithDirection:direction withPlugin:plugin];
    if (!self) {
        return nil;
    }
    _connection = connection;
    _direction = direction;
    _streamID = streamID;
    _format = format;
    VPVirtIOSoundBufferSizes(&format, (uint32_t)getpagesize(), &_periodBytes, &_bufferBytes);
    _queue = dispatch_queue_create("com.vphone.audio.virtiosound.stream", DISPATCH_QUEUE_SERIAL);
    _port = IONotificationPortCreate(kIOMainPortDefault);
    if (!_port) {
        return nil;
    }
    IONotificationPortSetDispatchQueue(_port, _queue);
    ASDStreamFormat *physical = [self physicalFormatAtRate:format.sampleRate];
    self.streamName = direction == ASDStreamDirectionInput ? @"Input Stream" : @"Output Stream";
    self.physicalFormat = physical;
    self.physicalFormats = @[physical];
    return self;
}

- (void)dealloc {
    if (_port) {
        IONotificationPortDestroy(_port);
    }
}

/// The stream's format as CoreAudio is told it, at one fixed rate.
- (ASDStreamFormat *)physicalFormatAtRate:(double)rate {
    AudioStreamBasicDescription description = {
        .mSampleRate = rate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = (_format.isFloat ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger)
            | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = _format.bytesPerFrame,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = _format.bytesPerFrame,
        .mChannelsPerFrame = _format.channels,
        .mBitsPerChannel = _format.bitsPerChannel,
    };
    ASDStreamFormat *format = [[ASDStreamFormat alloc] initWithAudioStreamBasicDescription:&description];
    format.minimumSampleRate = rate;
    format.maximumSampleRate = rate;
    return format;
}

- (BOOL)offersAlternateRate {
    return NO;
}

- (void)logFormatWithLeadPeriods:(uint32_t)leadPeriods {
    const char *direction = _direction == ASDStreamDirectionInput ? "input" : "output";
    os_log(VPLog(), "stream %u: %{public}s, %.0f Hz, %u channels, %u-bit %{public}s, period %u bytes",
        _streamID, direction, _format.sampleRate, _format.channels, _format.bitsPerChannel,
        _format.isFloat ? "float" : "integer", _periodBytes);
    VPLogToFile("stream %u: %s, %.0f Hz, %u channels, %u-bit %s, period %u bytes, lead %u period(s)",
        _streamID, direction, _format.sampleRate, _format.channels, _format.bitsPerChannel,
        _format.isFloat ? "float" : "integer", _periodBytes, leadPeriods);
}

- (UInt32)queuedLatencyFrames {
    return 0;
}

- (void)setGain:(float)gain {
    (void)gain;
}

// MARK: Property inventory

// The same five entry points as the device's below, logging what the stream
// object itself is asked (its physical formats and layouts mostly) before
// ASDStream answers.

- (BOOL)hasProperty:(AudioObjectPropertyAddress *)address {
    VPLogSelectorQuery("stream-has", address);
    return [super hasProperty:address];
}

- (BOOL)isPropertySettable:(AudioObjectPropertyAddress *)address {
    VPLogSelectorQuery("stream-settable", address);
    return [super isPropertySettable:address];
}

- (UInt32)dataSizeForProperty:(AudioObjectPropertyAddress *)address
           withQualifierSize:(UInt32)qualifierSize
           andQualifierData:(const void *)qualifierData {
    VPLogSelectorQuery("stream-size", address);
    return [super dataSizeForProperty:address withQualifierSize:qualifierSize
                       andQualifierData:qualifierData];
}

- (BOOL)getProperty:(AudioObjectPropertyAddress *)address
      withQualifierSize:(UInt32)qualifierSize
          qualifierData:(const void *)qualifierData
               dataSize:(UInt32 *)dataSize
                 andData:(void *)data
              forClient:(UInt32)clientID {
    VPLogSelectorQuery("stream-get", address);
    return [super getProperty:address withQualifierSize:qualifierSize
                 qualifierData:qualifierData dataSize:dataSize
                       andData:data forClient:clientID];
}

- (BOOL)setProperty:(AudioObjectPropertyAddress *)address
      withQualifierSize:(UInt32)qualifierSize
          qualifierData:(const void *)qualifierData
               dataSize:(UInt32)dataSize
                 andData:(const void *)data
              forClient:(UInt32)clientID {
    VPLogSelectorQuery("stream-set", address);
    if ([super setProperty:address withQualifierSize:qualifierSize
             qualifierData:qualifierData dataSize:dataSize
                   andData:data forClient:clientID]) {
        return YES;
    }
    // A route that plays and records puts both devices in one aggregate and
    // sets each stream's format there, where a playback route sets the
    // device's nominal rate. ASDStream refuses a plugin stream's format the
    // way ASDAudioDevice refuses its rate (see the device's `setProperty:`):
    // the HAL reports 'what' and the route fails with "failed to set the new
    // format on the aggregate device". The formats of a stream differ only
    // in rate, so the change is the device's rate change, which reaches
    // every stream.
    if ((address->mSelector == kAudioStreamPropertyPhysicalFormat
            || address->mSelector == kAudioStreamPropertyVirtualFormat)
        && dataSize >= sizeof(AudioStreamBasicDescription) && data != NULL) {
        double rate = ((const AudioStreamBasicDescription *)data)->mSampleRate;
        ASDAudioDevice *device = self.device;
        if (rate > 0 && [device supportsSamplingRate:rate]) {
            VPLogToFile("stream %u: format set to %.0f Hz through the device", _streamID, rate);
            device.samplingRate = rate;
            return YES;
        }
    }
    return NO;
}

// MARK: Device commands

- (kern_return_t)callSelector:(uint32_t)selector {
    uint64_t scalar = _streamID;
    kern_return_t result = IOConnectCallScalarMethod(_connection, selector, &scalar, 1, NULL, NULL);
    if (result != KERN_SUCCESS) {
        os_log_error(VPLog(), "stream %u: selector %u failed: 0x%x", _streamID, selector, result);
    }
    return result;
}

/// SET_PARAMS and PREPARE: the device stream is set up and waits for START.
- (BOOL)prepareDevice {
    dispatch_assert_queue(_queue);
    VPVirtIOSoundPCMParameters parameters = VPVirtIOSoundParameters(&_format, _periodBytes, _bufferBytes);
    uint64_t scalar = _streamID;
    kern_return_t result = IOConnectCallMethod(_connection, kVPVirtIOSoundSelectorSetParameters,
        &scalar, 1, &parameters, sizeof(parameters), NULL, NULL, NULL, NULL);
    if (result != KERN_SUCCESS) {
        os_log_error(VPLog(), "stream %u: SET_PARAMS failed: 0x%x", _streamID, result);
        return NO;
    }
    if ([self callSelector:kVPVirtIOSoundSelectorPrepare] != KERN_SUCCESS) {
        [self callSelector:kVPVirtIOSoundSelectorRelease];
        return NO;
    }
    _reportedTransferError = NO;
    return YES;
}

- (void)releaseDevice {
    dispatch_assert_queue(_queue);
    [self callSelector:kVPVirtIOSoundSelectorStop];
    [self callSelector:kVPVirtIOSoundSelectorRelease];
}

- (void)reportTransferError:(IOReturn)result length:(uint32_t)length {
    if (result != kIOReturnSuccess && !_reportedTransferError) {
        _reportedTransferError = YES;
        os_log_error(VPLog(), "stream %u: transfer of %u bytes failed: 0x%x", _streamID, length, result);
        VPLogToFile("stream %u: transfer of %u bytes failed: 0x%x", _streamID, length, result);
    }
}

@end

