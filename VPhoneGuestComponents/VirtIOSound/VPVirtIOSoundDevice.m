#import "VPVirtIOSoundPrivate.h"

@implementation VPVirtIOSoundLevelControl

- (BOOL)changeDecibelValue:(float)value {
    [self setDecibelValue:value];
    [self.device volumeChanged];
    return YES;
}

- (BOOL)changeScalarValue:(float)value {
    [self setScalarValue:value];
    [self.device volumeChanged];
    return YES;
}

@end

@implementation VPVirtIOSoundMuteControl

- (BOOL)changeValue:(BOOL)value {
    [self setValue:value];
    [self.device muteChangedTo:value];
    return YES;
}

@end


@implementation VPVirtIOSoundDevice

- (instancetype)initWithConnection:(VPVirtIOSoundConnection *)connection
                         direction:(ASDStreamDirection)direction
                             index:(unsigned)index
                            plugin:(ASDPlugin *)plugin {
    self = [super initWithDeviceUID:VPDeviceUID(direction, index) withPlugin:plugin];
    if (!self) {
        return nil;
    }
    _connection = connection;
    _direction = direction;
    atomic_init(&_homePodMode, 'defa');
    BOOL input = direction == ASDStreamDirectionInput;

    double sampleRate = 0;
    UInt32 latencyFrames = 0;
    BOOL alternate = YES;
    for (uint32_t streamID = 0; streamID < connection.streamCount; streamID++) {
        VPVirtIOSoundPCMInfo info;
        if (![connection getInfo:&info forStream:streamID]) {
            continue;
        }
        if (info.direction != (input ? kVPVirtIOSoundDirectionInput : kVPVirtIOSoundDirectionOutput)) {
            continue;
        }
        VPVirtIOSoundStreamFormat format;
        if (!VPVirtIOSoundChooseFormat(&info, &format)) {
            os_log_error(VPLog(), "stream %u: no usable format (formats 0x%llx, rates 0x%llx)",
                streamID, info.formats, info.rates);
            continue;
        }
        // One device has one clock, so every stream must share its rate.
        if (sampleRate != 0 && format.sampleRate != sampleRate) {
            continue;
        }
        VPVirtIOSoundStream *stream;
        if (input) {
            stream = [[VPVirtIOSoundInputStream alloc] initWithConnection:connection.port
                                                                 streamID:streamID
                                                                   format:format
                                                                   plugin:plugin];
        } else {
            stream = [[VPVirtIOSoundOutputStream alloc] initWithConnection:connection.port
                                                                  streamID:streamID
                                                                    format:format
                                                                    plugin:plugin];
        }
        if (!stream) {
            continue;
        }
        stream.device = self;
        if (!input) {
            __weak VPVirtIOSoundDevice *weakSelf = self;
            stream.queuedLatencyChanged = ^(UInt32 frames) {
                [weakSelf queuedLatencyChangedTo:frames];
            };
        }
        if (!_streams) {
            _streams = [NSMutableArray array];
        }
        [_streams addObject:stream];
        sampleRate = format.sampleRate;
        latencyFrames = stream.queuedLatencyFrames;
        alternate = alternate && stream.offersAlternateRate;
        if (input) {
            [self addInputStream:stream];
        } else {
            [self addOutputStream:stream];
        }
    }
    if (sampleRate == 0) {
        return nil;
    }

    _wireRate = sampleRate;
    // The streams convert between the two rates themselves, the mix as it
    // is written and captured frames as they are read.
    _alternateRate = alternate ? kVPAlternateRate : 0;
    // The nominal rate the device answers at boot: the wire rate unless the
    // override names the alternate (testing VirtualAudio's aggregate-member
    // selection, which may compare the current nominal rate, not the list).
    double nominalRate = sampleRate;
    double override = VPNominalRateOverride();
    if (_alternateRate > 0 && override == _alternateRate) {
        nominalRate = _alternateRate;
    }
    // The period is fixed at `kTimestampPeriodSeconds` of the rate the device
    // starts at, and published below as its timestamp period.
    VPVirtIOSoundClockConfigure(&_clock, (uint32_t)(nominalRate * kTimestampPeriodSeconds), nominalRate,
        mach_absolute_time());
    _clockRate = nominalRate;
    self.deviceName = input ? @"vphone Microphone" : @"vphone Speaker";
    self.modelName = @"Virtual Sound Device";
    self.manufacturerName = @"vphone";
    self.canBeDefaultOutputDevice = !input;
    self.canBeDefaultSystemDevice = !input;
    self.canBeDefaultInputDevice = input;
    self.canChangeDeviceName = NO;
    self.samplingRates = _alternateRate ? @[@(_alternateRate), @(sampleRate)] : @[@(sampleRate)];
    self.samplingRate = nominalRate;
    // What the stream keeps between the guest's I/O and the host's, so the
    // HAL presents video against when the sound is heard, not when it is
    // written, and stamps a recording with when it was captured. In frames
    // of the rate the device starts at. The speaker's adds what the Mac's
    // output device does after its mixer, and follows both parts as they
    // change (`updateOutputLatency:`); the microphone's is set once.
    _latencyRate = (uint32_t)nominalRate;
    if (input) {
        self.inputSafetyOffset = kSafetyOffsetFrames;
        self.inputLatency = VPVirtIOSoundLatencyFrames(latencyFrames, sampleRate, nominalRate, 0);
    } else {
        _latencyQueue = dispatch_queue_create("com.vphone.audio.virtiosound.latency", DISPATCH_QUEUE_SERIAL);
        _queuedLatencyFrames = latencyFrames;
        _hostLatency = VPStoredHostLatency();
        _requestedLatency = VPVirtIOSoundLatencyFrames(latencyFrames, sampleRate, nominalRate, _hostLatency);
        self.outputSafetyOffset = kSafetyOffsetFrames;
        self.outputLatency = _requestedLatency;
        VPLogToFile("speaker latency %u frames at %.0f Hz (%.1f ms): queued %u frames + host %.1f ms",
            _requestedLatency, nominalRate, _requestedLatency * 1000.0 / nominalRate, latencyFrames,
            _hostLatency * 1000);
    }
    self.transportType = VPTransportType();
    self.timestampPeriod = _clock.periodFrames;

    [self installIOBlocks];
    UInt32 transport = self.transportType;
    os_log(VPLog(), "device %{public}@: %.0f Hz nominal (%.0f wire, %.0f advertised too), transport '%c%c%c%c'",
        VPDeviceUID(direction, index), nominalRate, sampleRate, _alternateRate,
        (char)(transport >> 24), (char)(transport >> 16), (char)(transport >> 8), (char)transport);
    VPLogToFile("device %s: %.0f Hz nominal (%.0f wire, %.0f advertised too), transport '%c%c%c%c'",
        VPDeviceUID(direction, index).UTF8String, nominalRate, sampleRate, _alternateRate,
        (char)(transport >> 24), (char)(transport >> 16), (char)(transport >> 8), (char)transport);
    return self;
}

/// ASDAudioDevice's `performStopIO` releases every I/O block the device holds
/// (and clears the unretained copies the I/O thread calls), and
/// `performStartIO` copies them again from the same properties. Blocks set
/// once at init therefore survive exactly one start: after the first stop
/// the device has no zero-timestamp block, the HAL reads "Device … is not
/// running", waits five seconds for a timeline and fails the start — every
/// start after the first. They go back in before every start.
- (void)installIOBlocks {
    VPVirtIOSoundClock *clock = &_clock;
    Boolean input = _direction == ASDStreamDirectionInput;
    self.getZeroTimestampBlock = ^int(Float64 *sampleTime, UInt64 *hostTime, UInt64 *seed, UInt32 clientID) {
        (void)clientID;
        // False only when anchors kept landing through every read attempt;
        // no timestamp beats one built from two timelines.
        return VPVirtIOSoundClockZeroTimestamp(clock, mach_absolute_time(), sampleTime, hostTime, seed)
            ? kAudioHardwareNoError : kAudioHardwareUnspecifiedError;
    };
    self.willDoReadInputBlock = ^int(UInt32 operationID, Boolean *willDo, Boolean *willDoInPlace) {
        (void)operationID;
        *willDo = input;
        *willDoInPlace = true;
        return kAudioHardwareNoError;
    };
    self.willDoWriteMixBlock = ^int(UInt32 operationID, Boolean *willDo, Boolean *willDoInPlace) {
        (void)operationID;
        *willDo = !input;
        *willDoInPlace = true;
        return kAudioHardwareNoError;
    };
}

- (int)performStartIO {
    [self installIOBlocks];
    int result = [super performStartIO];
    if (result == kAudioHardwareNoError) {
        VPVirtIOSoundClockAnchor(&_clock, mach_absolute_time());
    }
    // Looks at the stored host latency again, in case its notification did
    // not reach audiomxd: then the next playback after a change still has it.
    if (_latencyQueue) {
        dispatch_async(_latencyQueue, ^{
            [self updateHostLatency:VPStoredHostLatency() reason:"start"];
        });
    }
    return result;
}

// MARK: Output latency

- (BOOL)isSpeaker {
    return _direction == ASDStreamDirectionOutput;
}

- (void)queuedLatencyChangedTo:(UInt32)frames {
    dispatch_async(_latencyQueue, ^{
        self->_queuedLatencyFrames = frames;
        [self updateOutputLatency:"queue"];
    });
}

- (void)hostLatencyChangedTo:(double)seconds {
    dispatch_async(_latencyQueue, ^{
        [self updateHostLatency:seconds reason:"host"];
    });
}

- (void)updateHostLatency:(double)seconds reason:(const char *)reason {
    dispatch_assert_queue(_latencyQueue);
    if (seconds == _hostLatency) {
        return;
    }
    _hostLatency = seconds;
    [self updateOutputLatency:reason];
}

/// Hands the HAL the speaker's latency when its parts add up to a new
/// figure. AudioServerPlugIn.h requires a configuration change for that,
/// and the host takes it from PerformDeviceConfigurationChange with I/O
/// stopped, then restarts I/O: the streams stop and start as at any other
/// stop, and a player hears a short break. The tracker keeps those rare.
///
/// The request runs here, not on a stream's queue: a host that performs the
/// change before the request returns stops I/O from inside it, and a
/// stream's `stopStream` waits on its own queue.
///
/// A rate change alone does not ask for one. The figure is counted in the
/// current nominal rate whenever one of its parts moves; until then a 44100
/// run (a ringtone preview or web audio, no picture to keep in step) reads
/// the 48000 count, about 9% long.
- (void)updateOutputLatency:(const char *)reason {
    dispatch_assert_queue(_latencyQueue);
    double rate = atomic_load(&_latencyRate);
    UInt32 frames = VPVirtIOSoundLatencyFrames(_queuedLatencyFrames, _wireRate, rate, _hostLatency);
    if (frames == _requestedLatency) {
        return;
    }
    VPLogToFile("speaker latency %u -> %u frames at %.0f Hz (%.1f ms): queued %u frames (%.1f ms) "
        "+ host %.1f ms; %s changed, requesting a configuration change",
        _requestedLatency, frames, rate, frames * 1000.0 / rate, _queuedLatencyFrames,
        _queuedLatencyFrames * 1000.0 / _wireRate, _hostLatency * 1000, reason);
    _requestedLatency = frames;
    [self requestConfigurationChange:^{
        self.outputLatency = frames;
        VPLogToFile("speaker latency %u frames applied", frames);
    }];
}

// MARK: Rate changes

- (BOOL)supportsSamplingRate:(double)rate {
    BOOL supported = rate == _wireRate || (_alternateRate > 0 && rate == _alternateRate);
    os_log(VPLog(), "rate-probe: supportsSamplingRate %.0f -> %{public}s",
        rate, supported ? "yes" : "no");
    VPLogToFile("rate-probe: supportsSamplingRate %.0f -> %s", rate, supported ? "yes" : "no");
    return supported;
}

/// The virtio stream keeps SET_PARAMS at the wire rate whatever the HAL
/// runs; only the clock's period math and the mix's input rate follow the
/// nominal rate, and the streams hear about it from `super` before the
/// clock moves.
- (void)setSamplingRate:(double)rate {
    os_log(VPLog(), "rate-probe: setSamplingRate %.0f (clock %.0f)", rate, _clockRate);
    VPLogToFile("rate-probe: setSamplingRate %.0f (clock %.0f)", rate, _clockRate);
    [super setSamplingRate:rate];
    if (rate > 0 && [self supportsSamplingRate:rate] && rate != _clockRate) {
        _clockRate = rate;
        atomic_store(&_latencyRate, (uint32_t)rate);
        VPVirtIOSoundClockSetRate(&_clock, rate, mach_absolute_time());
        os_log(VPLog(), "nominal rate -> %.0f Hz", rate);
    }
}


// MARK: Controls

/// The gain the streams apply: silence when muted or at the bottom of the
/// volume control's range, else the square of the control's position in it.
///
/// The guest's speaker chain is the raw one (`speaker_raw_chains`), with none
/// of the loudness the board's own chain adds at low volumes, so the control's
/// decibels taken as they are leave the middle of the slider quiet: -18 dB at
/// half. The square is the usual taper for a volume with nothing after it:
/// -12 dB at half, -24 dB at a quarter, and unity at the top.
- (void)applyGain {
    float decibels = _volumeControl.decibelValue;
    float minimum = _volumeControl.minimumDecibelValue;
    float position = minimum < 0 ? 1 - decibels / minimum : 1;
    position = fminf(fmaxf(position, 0), 1);
    float gain = _muteState ? 0 : position * position;
    for (VPVirtIOSoundStream *stream in _streams) {
        [stream setGain:gain];
    }
    VPLogToFile("device %s: %s, %.1f dB of %.0f, gain %.3f",
        _direction == ASDStreamDirectionInput ? "microphone" : "speaker",
        _muteState ? "muted" : "unmuted", decibels, minimum, gain);
}

- (void)volumeChanged {
    [self applyGain];
}

- (void)muteChangedTo:(BOOL)muted {
    _muteState = muted;
    [self applyGain];
}

- (void)addControls {
    // The control set a real speaker answers with: one selected data-source
    // value ('ispk', "Speakers"), then mute and volume, all on the master
    // element of the output scope; a microphone has the same three in the
    // input scope, its data source 'imic', "Microphone". Mirrored argument
    // for argument from the
    // macOS plugin, which adds these from its own
    // `halInitializeWithPluginHost:` — after the device is built, before it
    // is registered — and never from inside the device's init: calling
    // `addControl:` during the device's init fails the whole device
    // activation (HALS_PlugIn.cpp:162). The pspk route runs in HardwareOnly
    // volume mode and reads this control set; without it every volume query
    // on the route fails and the endpoint is retyped "Unspecified" after
    // the first playback, silencing every later one.
    BOOL input = _direction == ASDStreamDirectionInput;
    ASDSelectorValue *source = [[ASDSelectorValue alloc] init];
    [source setValue:input ? kVPDataSourceInternalMicrophone : kVPDataSourceInternalSpeaker];
    [source setName:input ? @"Microphone" : @"Speakers"];
    ASDSelectorControl *dataSource = [[ASDSelectorControl alloc]
        initWithIsSettable:YES
                forElement:0
                  inScope:_direction
                withPlugin:self.plugin
         andObjectClassID:kAudioDataSourceControlClassID];
    [dataSource addValue:source];
    [dataSource setSelectedValues:@[source]];
    [self addControl:dataSource];

    // The macOS plugin's `-[AVIODevice _addMuteAndVolumeControlsInScope:]`
    // argument-for-argument: mute off, volume at -30 dB in a [-60, 0] dB
    // range pushed to its maximum, both settable. But not through its
    // factories: on the guest ASD those are state-dependent — runs where
    // they returned real controls still failed VirtualAudio's route unmute
    // with 'what' (a factory mute control does not answer
    // kAudioDevicePropertyMute), and later runs crashed audiomxd outright
    // when the volume factory's return value was the raw FourCharCode
    // 'togl', release-faulted in this function's epilogue (audiomxd-*.ips;
    // successive-crash loops in launchd). The explicit-class initializers
    // construct controls deterministically — a guest-side reflection probe
    // confirmed both initializers return real ASD controls — so pin the
    // class IDs the way the data-source control above pins 'dsrc'.
    ASDPlugin *plugin = self.plugin;
    VPVirtIOSoundMuteControl *mute = [[VPVirtIOSoundMuteControl alloc] initWithValue:NO
        isSettable:YES forElement:0 inScope:_direction
        withPlugin:plugin andObjectClassID:kAudioMuteControlClassID];
    float minimum = input ? kMicrophoneMinimumDecibels : kSpeakerMinimumDecibels;
    VPVirtIOSoundLevelControl *volume = [[VPVirtIOSoundLevelControl alloc] initWithDecibelValue:minimum / 2
        minimumValue:minimum maximumValue:0.0 isSettable:YES
        forElement:0 inScope:_direction
        withPlugin:plugin andObjectClassID:kAudioVolumeControlClassID];
    mute.device = self;
    volume.device = self;
    [self addControl:mute];
    [self addControl:volume];
    [mute setValue:0];
    [volume setDecibelValue:volume.maximumDecibelValue];
    _muteControl = mute;
    _volumeControl = volume;
    _muteState = 0;
    os_log(VPLog(), "%{public}s controls added: dsrc, mute, volume", input ? "microphone" : "speaker");
    VPLogToFile("%s controls added: dsrc '%s', mute, volume",
        input ? "microphone" : "speaker", input ? "imic" : "ispk");
}

@end

