#import "VPVirtIOSoundPrivate.h"

static void VPWriteCompleted(void *refcon, IOReturn result, void **arguments, UInt32 argumentCount) {
    (void)arguments;
    (void)argumentCount;
    VPTransfer *transfer = refcon;
    VPVirtIOSoundOutputStream *stream = CFBridgingRelease(transfer->stream);
    uint32_t length = transfer->length;
    free(transfer);
    [stream transferCompletedWithLength:length result:result];
}

@implementation VPVirtIOSoundOutputStream {
    VPVirtIOSoundRing _ring;
    dispatch_source_t _timer;
    /// Periods of silence queued ahead of the mix at each device start.
    uint32_t _leadPeriods;
    /// Since the last start: what the device still held then, writes handed
    /// to the device, and how many of them found it with nothing left to
    /// play.
    uint64_t _inFlightAtStart;
    uint64_t _submissions;
    uint64_t _starved;
    /// The fewest and most bytes in flight a write after the first found, for
    /// the run and for the minute `logProgress` last covered.
    uint64_t _minInFlight;
    uint64_t _maxInFlight;
    uint64_t _windowMinInFlight;
    uint64_t _windowMaxInFlight;
    uint64_t _reportedAt;
    /// The host's consumption once the run has settled: when the first write
    /// came back, the bytes returned after it, and when the last one did;
    /// and the longest wait between two returns.
    uint64_t _firstCompletedAt;
    uint64_t _lastCompletedAt;
    uint64_t _completedAfterFirst;
    uint64_t _maxCompletionGap;
    /// The periods queued ahead of the host as reported, and the window it
    /// is fed from: when the window began, the most bytes in flight a write
    /// in it found, and how many writes it saw.
    VPVirtIOSoundLatencyTracker _latency;
    uint64_t _latencyWindowStartedAt;
    uint64_t _latencyWindowMaxInFlight;
    uint64_t _latencyWindowWrites;
    /// The rate CoreAudio runs the stream at, which is the wire rate until a
    /// 44100 aggregate switches the device. The mix block reads it, the rate
    /// change writes it, both lock-free.
    _Atomic uint32_t _halRate;
    VPVirtIOSoundConverter _resampler;
    float *_resampleScratch;
    VPMixState _mix;
}

/// ASDStream's `stopStream` releases every I/O block the stream holds and
/// `startStream` copies them again from the same properties, so a block set
/// once at init is gone after the first stop: the next start runs with no
/// write block and nothing reaches the ring. It goes back in before every
/// start. The I/O thread must not touch Objective-C or take locks, so the
/// block captures plain state; the stream lives as long as its device.
- (void)installMixBlock {
    VPMixState *mix = &_mix;
    self.writeMixBlock = ^int(UInt32 frameCount, const AudioServerPlugInIOCycleInfo *cycleInfo,
        void *mainBuffer, void *secondaryBuffer, UInt32 clientID) {
        (void)cycleInfo;
        (void)secondaryBuffer;
        (void)clientID;
        return VPMixWrite(mix, mainBuffer, frameCount);
    };
}

- (instancetype)initWithConnection:(io_connect_t)connection
                          streamID:(uint32_t)streamID
                            format:(VPVirtIOSoundStreamFormat)format
                            plugin:(ASDPlugin *)plugin {
    self = [super initWithConnection:connection streamID:streamID format:format
                           direction:ASDStreamDirectionOutput plugin:plugin];
    if (!self) {
        return nil;
    }
    if (!VPVirtIOSoundRingInit(&_ring, _bufferBytes, _periodBytes)) {
        os_log_error(VPLog(), "stream %u: cannot allocate a %u-byte ring", streamID, _bufferBytes);
        return nil;
    }
    _leadPeriods = VPLeadPeriods();
    VPVirtIOSoundLatencyTrackerInit(&_latency, _leadPeriods + 1, kLatencyRisingWindows, kLatencyFallingWindows);
    _resampleScratch = malloc(kResampleScratchFrames * format.bytesPerFrame);
    if (!_resampleScratch) {
        return nil;
    }

    double nominalRate = 0;
    // The 44100 twin: a ringtone-preview aggregate runs the vdef at 44100,
    // and the aggregate only carries devices that answer that rate. The
    // virtio stream itself stays at the wire rate; the mix resamples. The
    // current format follows the nominal-rate override so the device boots
    // already answering 44100, matching how the vdef composes.
    if (self.offersAlternateRate) {
        ASDStreamFormat *reduced = [self physicalFormatAtRate:kVPAlternateRate];
        self.physicalFormats = @[self.physicalFormat, reduced];
        self.physicalFormatSettable = YES;
        double override = VPNominalRateOverride();
        if (override == kVPAlternateRate) {
            nominalRate = override;
            self.physicalFormat = reduced;
        }
    }

    uint32_t initialHalRate = nominalRate > 0 ? (uint32_t)nominalRate : (uint32_t)format.sampleRate;
    atomic_init(&_halRate, initialHalRate);
    VPVirtIOSoundConverterResetPush(&_resampler, initialHalRate, (uint32_t)format.sampleRate, format.channels);
    _mix = (VPMixState){
        .ring = &_ring,
        .halRate = &_halRate,
        .resampler = &_resampler,
        .scratch = _resampleScratch,
        .bytesPerFrame = format.bytesPerFrame,
        .wireRate = (uint32_t)format.sampleRate,
        .channels = format.channels,
        .isFloat = format.isFloat,
        .appliedGain = 1.0f,
    };
    atomic_init(&_mix.gainBits, VPGainBits(1.0f));
    [self installMixBlock];
    [self logFormatWithLeadPeriods:_leadPeriods];
    return self;
}

- (void)dealloc {
    if (_timer) {
        dispatch_source_cancel(_timer);
    }
    free(_resampleScratch);
    VPVirtIOSoundRingDestroy(&_ring);
}

- (void)setGain:(float)gain {
    atomic_store_explicit(&_mix.gainBits, VPGainBits(gain), memory_order_relaxed);
}

- (BOOL)offersAlternateRate {
    // B520's speaker DSP requires a 48 kHz physical endpoint. Advertising
    // 44.1 kHz makes its 1024-frame graph read 1115 frames from that buffer,
    // producing silence before the PCM reaches us. Source audio at 44.1 kHz
    // still plays through CoreAudio's converter with the endpoint at 48 kHz.
    return _format.sampleRate == 48000.0 && strcmp(VPMachine(), "AudioAccessory5,1") != 0;
}

// MARK: Rate changes

- (BOOL)deviceChangedToSamplingRate:(double)rate {
    // ASD returns YES even when no physical format supports the new rate.
    // Only accept rates this stream actually configured above.
    if (rate != _format.sampleRate && !(rate == kVPAlternateRate && self.offersAlternateRate)) {
        return NO;
    }
    os_log(VPLog(), "rate-probe: stream %u deviceChangedToSamplingRate %.0f (hal %.0f, format %.0f)",
        _streamID, rate, (double)atomic_load(&_halRate), self.physicalFormat.sampleRate);
    VPLogToFile("rate-probe: stream %u deviceChangedToSamplingRate %.0f (hal %.0f, format %.0f)",
        _streamID, rate, (double)atomic_load(&_halRate), self.physicalFormat.sampleRate);
    if (![super deviceChangedToSamplingRate:rate] || self.physicalFormat.sampleRate != rate) {
        return NO;
    }
    uint32_t previous = atomic_load(&_halRate);
    if (rate > 0 && (uint32_t)rate != previous) {
        atomic_store(&_halRate, (uint32_t)rate);
        os_log(VPLog(), "stream %u: device rate %.0f -> %.0f, physical format %.0f Hz",
            _streamID, (double)previous, rate, self.physicalFormat.sampleRate);
    }
    return YES;
}

// MARK: Device commands

- (BOOL)startDevice {
    dispatch_assert_queue(_queue);
    VPVirtIOSoundRingReset(&_ring);
    if (![self prepareDevice]) {
        return NO;
    }
    if ([self callSelector:kVPVirtIOSoundSelectorStart] != KERN_SUCCESS) {
        [self callSelector:kVPVirtIOSoundSelectorRelease];
        return NO;
    }
    return YES;
}

/// The device plays what it is handed as it arrives and the mix arrives in
/// real time, so with nothing queued ahead every late period is a gap on the
/// host: measured, a third to a half of all writes found the device with
/// nothing left to play. A few periods of silence first put that much audio
/// between the guest's writes and the host's playback. The I/O thread queues
/// them itself, ahead of its first write (`VPMixQueueLead`): only then is it
/// known what a draining run still holds and how long the HAL took to start,
/// and `written` keeps its one writer.
- (void)queueLead {
    dispatch_assert_queue(_queue);
    atomic_store_explicit(&_mix.leadRequest, _leadPeriods * _periodBytes, memory_order_release);
}

/// The lead plus one period until the host is seen keeping more in flight
/// (`trackLatency`).
- (UInt32)queuedLatencyFrames {
    return _latency.periods * (_periodBytes / _format.bytesPerFrame);
}

// MARK: Counters

- (void)resetCounters {
    dispatch_assert_queue(_queue);
    _startedAt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    _reportedAt = _startedAt;
    _inFlightAtStart = VPVirtIOSoundRingInFlight(&_ring);
    _submissions = 0;
    _starved = 0;
    _minInFlight = UINT64_MAX;
    _maxInFlight = 0;
    _windowMinInFlight = UINT64_MAX;
    _windowMaxInFlight = 0;
    _firstCompletedAt = 0;
    // A draining run's returns carry on into this one, so a gap between its
    // tail and this run's lead still shows.
    if (_inFlightAtStart == 0) {
        _lastCompletedAt = 0;
    }
    _completedAfterFirst = 0;
    _maxCompletionGap = 0;
    _latencyWindowStartedAt = _startedAt;
    _latencyWindowMaxInFlight = 0;
    _latencyWindowWrites = 0;
    atomic_store(&_mix.framesIn, 0);
    atomic_store(&_mix.bytesOut, 0);
    atomic_store(&_mix.dropped, 0);
    atomic_store(&_mix.leadOut, 0);
}

- (double)periodsForBytes:(uint64_t)bytes {
    return bytes == UINT64_MAX ? 0 : (double)bytes / _periodBytes;
}

/// Wire frames a second the host has played since the run settled, from the
/// device's completions. The mix arrives at the wire rate of the guest's
/// clock, so against it this is how far the host's audio clock runs from
/// the guest's, and how fast the cushion would erode or grow.
- (double)hostRate {
    if (_firstCompletedAt == 0 || _lastCompletedAt <= _firstCompletedAt) {
        return 0;
    }
    return (double)_completedAfterFirst / _format.bytesPerFrame / ((_lastCompletedAt - _firstCompletedAt) / 1e9);
}

- (double)hostDriftPPM {
    double rate = self.hostRate;
    return rate > 0 ? (rate / _format.sampleRate - 1) * 1e6 : 0;
}

/// One line per run of the device, for telling a gap on the host (`starved`)
/// from an unhappy HAL clock (`in` far from the nominal rate) from a full
/// ring (`dropped`). `start` is what a draining run still held when this one
/// started, `lead` the silence queued ahead of it, `in flight` the cushion
/// writes after the first found (whole periods: the device returns whole
/// writes, each a period after the last while it plays), `host` the rate
/// the device played at, and `returns` the longest wait between two returns,
/// which a stall on either side stretches.
- (void)logCounters {
    double seconds = (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - _startedAt) / 1e9;
    uint64_t framesIn = atomic_load(&_mix.framesIn);
    uint64_t framesOut = atomic_load(&_mix.bytesOut) / _format.bytesPerFrame;
    VPLogToFile("stream %u: %.2f s, %llu writes, %llu starved, %llu bytes dropped, "
        "in %llu frames (%.0f/s, hal %u), out %llu frames (%.0f/s); "
        "start %.2f, lead %.2f, in flight %.2f-%.2f periods; host %.1f/s (%+.0f ppm), returns <= %.0f ms apart",
        _streamID, seconds, (unsigned long long)_submissions, (unsigned long long)_starved,
        (unsigned long long)atomic_load(&_mix.dropped),
        (unsigned long long)framesIn, seconds > 0 ? framesIn / seconds : 0, atomic_load(&_halRate),
        (unsigned long long)framesOut, seconds > 0 ? framesOut / seconds : 0,
        [self periodsForBytes:_inFlightAtStart], [self periodsForBytes:atomic_load(&_mix.leadOut)],
        [self periodsForBytes:_minInFlight], [self periodsForBytes:_maxInFlight],
        self.hostRate, self.hostDriftPPM, _maxCompletionGap / 1e6);
}

/// A line a minute while the device runs, so a long playback shows whether
/// the cushion holds.
- (void)logProgress {
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (now - _reportedAt < 60 * NSEC_PER_SEC) {
        return;
    }
    VPLogToFile("stream %u: running %.0f s, %llu writes, %llu starved, in flight %.2f-%.2f periods "
        "this minute; host %.1f/s (%+.0f ppm)",
        _streamID, (now - _startedAt) / 1e9, (unsigned long long)_submissions, (unsigned long long)_starved,
        [self periodsForBytes:_windowMinInFlight], [self periodsForBytes:_windowMaxInFlight],
        self.hostRate, self.hostDriftPPM);
    _reportedAt = now;
    _windowMinInFlight = UINT64_MAX;
    _windowMaxInFlight = 0;
}

/// Feeds the latency tracker one window at a time (VPVirtIOSoundLatency.h)
/// and tells the device when the queued figure moves. Windows that began
/// before the run settled do not count: they hold the lead going out at
/// once and a draining run's tail, not what the host keeps.
- (void)trackLatency {
    dispatch_assert_queue(_queue);
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (now - _latencyWindowStartedAt < kLatencyWindowNanoseconds) {
        return;
    }
    BOOL settled = _latencyWindowStartedAt >= _startedAt + kLatencySettleNanoseconds;
    if (settled && _latencyWindowWrites > 0) {
        uint32_t previous = _latency.periods;
        uint32_t inFlight = VPVirtIOSoundLatencyPeriods(_latencyWindowMaxInFlight, _periodBytes);
        if (VPVirtIOSoundLatencyTrackerAddWindow(&_latency, inFlight)) {
            VPLogToFile("stream %u: queued ahead of the host %u -> %u periods "
                "(in flight up to %u periods in the last %.0f s, floor %u)",
                _streamID, previous, _latency.periods, inFlight, kLatencyWindowNanoseconds / 1e9,
                _latency.floorPeriods);
            if (self.queuedLatencyChanged) {
                self.queuedLatencyChanged(self.queuedLatencyFrames);
            }
        }
    }
    _latencyWindowStartedAt = now;
    _latencyWindowMaxInFlight = 0;
    _latencyWindowWrites = 0;
}

- (void)stopDevice {
    [self releaseDevice];
    _state = VPStreamStateIdle;
}

// MARK: Transfers

- (void)submitPending:(BOOL)partial {
    dispatch_assert_queue(_queue);
    mach_port_t wakePort = IONotificationPortGetMachPort(_port);
    uint32_t offset = 0;
    uint32_t length = 0;
    while (VPVirtIOSoundRingNextSubmission(&_ring, partial, &offset, &length)) {
        VPTransfer *transfer = malloc(sizeof(*transfer));
        if (!transfer) {
            return;
        }
        transfer->stream = (void *)CFBridgingRetain(self);
        transfer->offset = offset;
        transfer->length = length;
        uint64_t reference[kOSAsyncRef64Count] = {0};
        reference[kIOAsyncCalloutFuncIndex] = (uint64_t)(uintptr_t)VPWriteCompleted;
        reference[kIOAsyncCalloutRefconIndex] = (uint64_t)(uintptr_t)transfer;
        uint64_t scalar = _streamID;
        // Nothing in flight when a period goes out means the device already
        // played everything it had: a gap on the host.
        uint64_t inFlight = VPVirtIOSoundRingInFlight(&_ring);
        if (_submissions > 0) {
            if (inFlight == 0) {
                _starved++;
            }
            _minInFlight = MIN(_minInFlight, inFlight);
            _maxInFlight = MAX(_maxInFlight, inFlight);
            _windowMinInFlight = MIN(_windowMinInFlight, inFlight);
            _windowMaxInFlight = MAX(_windowMaxInFlight, inFlight);
            _latencyWindowMaxInFlight = MAX(_latencyWindowMaxInFlight, inFlight);
            _latencyWindowWrites++;
        }
        _submissions++;
        VPVirtIOSoundRingDidSubmit(&_ring, length);
        kern_return_t result = IOConnectCallAsyncMethod(_connection, kVPVirtIOSoundSelectorWrite, wakePort,
            reference, kAsyncReferenceCount, &scalar, 1, _ring.bytes + offset, length, NULL, NULL, NULL, NULL);
        if (result != KERN_SUCCESS) {
            // Nothing will complete this one, so return its space now.
            CFBridgingRelease(transfer->stream);
            free(transfer);
            [self transferCompletedWithLength:length result:result];
        }
    }
}

- (void)transferCompletedWithLength:(uint32_t)length result:(IOReturn)result {
    dispatch_assert_queue(_queue);
    VPVirtIOSoundRingDidComplete(&_ring, length);
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (_lastCompletedAt > 0) {
        uint64_t gap = now - _lastCompletedAt;
        _maxCompletionGap = MAX(_maxCompletionGap, gap);
    }
    _lastCompletedAt = now;
    // The host's rate counts once the run has settled: its first returns
    // follow the start, a draining run's tail and the host's own buffering.
    if (now - _startedAt >= 5 * NSEC_PER_SEC) {
        if (_firstCompletedAt == 0) {
            _firstCompletedAt = now;
        } else {
            _completedAfterFirst += length;
        }
    }
    [self reportTransferError:result length:length];
    if (_state == VPStreamStateDraining && VPVirtIOSoundRingInFlight(&_ring) == 0) {
        [self stopDevice];
    }
}

// MARK: ASDStream

/// The flush timer runs only while the stream does. audiomxd keeps its
/// streams for its whole life, so a timer left running after the first
/// sound woke an idle audiomxd 24 times a second, about 21,600 times in 15
/// minutes with nothing playing. Arming and disarming happen on `_queue`,
/// in the same blocks that change `_state`.
- (void)armFlushTimer:(BOOL)armed {
    dispatch_assert_queue(_queue);
    if (armed) {
        dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, kFlushIntervalNanoseconds),
            kFlushIntervalNanoseconds, kFlushIntervalNanoseconds / 10);
    } else {
        dispatch_source_set_timer(_timer, DISPATCH_TIME_FOREVER, 0, 0);
    }
}

- (void)startStream {
    if (!_timer) {
        _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
        dispatch_source_set_timer(_timer, DISPATCH_TIME_FOREVER, 0, 0);
        __unsafe_unretained VPVirtIOSoundOutputStream *unretained = self;
        dispatch_source_set_event_handler(_timer, ^{
            if (unretained->_state == VPStreamStateRunning) {
                [unretained submitPending:NO];
                [unretained logProgress];
                [unretained trackLatency];
            }
        });
        dispatch_resume(_timer);
    }
    dispatch_sync(_queue, ^{
        if (self->_state == VPStreamStateIdle && ![self startDevice]) {
            return;
        }
        if (self->_state != VPStreamStateRunning) {
            [self resetCounters];
            [self queueLead];
            [self armFlushTimer:YES];
        }
        self->_state = VPStreamStateRunning;
    });
    [self installMixBlock];
    [super startStream];
}

- (void)stopStream {
    dispatch_sync(_queue, ^{
        if (self->_state != VPStreamStateRunning) {
            return;
        }
        [self logCounters];
        // A start the HAL never wrote after leaves no lead behind.
        atomic_store(&self->_mix.leadRequest, 0);
        [self submitPending:YES];
        // Draining needs no flush: the device's returns end it.
        [self armFlushTimer:NO];
        self->_state = VPStreamStateDraining;
        if (VPVirtIOSoundRingInFlight(&self->_ring) == 0) {
            [self stopDevice];
        }
    });
    [super stopStream];
}

@end

