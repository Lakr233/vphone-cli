#import "VPVirtIOSoundPrivate.h"

/// IOKit calls an async completion with as many arguments as the kernel
/// sent, so with one this is `IOAsyncCallback1`. The macOS plugin's block
/// receives the same pair and reads neither; the argument is only logged
/// here, once.
static void VPReadCompleted(void *refcon, IOReturn result, void *argument) {
    VPTransfer *transfer = refcon;
    VPVirtIOSoundInputStream *stream = CFBridgingRelease(transfer->stream);
    uint32_t offset = transfer->offset;
    free(transfer);
    [stream readCompletedAtOffset:offset result:result argument:(uint64_t)(uintptr_t)argument];
}

/// Frames per converter pass; 512 out at 48000→44100 take at most 559 in,
/// so a 1024-frame scratch bounds the allocation.
static const uint32_t kCaptureChunkFrames = 512;
static const uint32_t kCaptureScratchFrames = 1024;

/// What `readInputBlock` captures instead of the stream object, as the mix
/// block does (`VPMixState`).
typedef struct {
    VPVirtIOSoundInputReader *reader;
    uint32_t bytesPerFrame;
    uint32_t wireRate;
    /// The rate CoreAudio reads the stream at, which is the wire rate until
    /// a route that plays and records at 44100 switches the device. The
    /// read block reads it, the rate change writes it.
    _Atomic uint32_t halRate;
    /// The conversion between the two, the I/O thread's own. `scratch` is
    /// NULL for a format the converter does not take; the stream then
    /// offers the wire rate only.
    VPVirtIOSoundConverter converter;
    float *scratch;
    /// Set when the stream starts: the converter starts over, as the reader
    /// does.
    _Atomic bool restart;
} VPCaptureState;

/// Fills `buffer` with `frameCount` captured frames at the rate CoreAudio
/// reads at, or with silence where the reader has none.
static void VPCaptureRead(VPCaptureState *capture, void *buffer, UInt32 frameCount) {
    uint32_t halRate = atomic_load_explicit(&capture->halRate, memory_order_relaxed);
    bool restart = atomic_exchange_explicit(&capture->restart, false, memory_order_acq_rel);
    if (halRate == capture->wireRate || capture->scratch == NULL) {
        VPVirtIOSoundInputReaderRead(capture->reader, buffer, frameCount);
        return;
    }
    VPVirtIOSoundConverter *converter = &capture->converter;
    if (restart || converter->outputRate != halRate) {
        VPVirtIOSoundConverterReset(converter, capture->wireRate, halRate, converter->channels);
    }
    UInt32 done = 0;
    while (done < frameCount) {
        uint32_t chunk = MIN(frameCount - done, kCaptureChunkFrames);
        float *output = (float *)((uint8_t *)buffer + done * capture->bytesPerFrame);
        uint32_t needed = VPVirtIOSoundConverterInputFrames(converter, chunk);
        if (needed > kCaptureScratchFrames) {
            // No pair of rates the device offers comes near this.
            memset(output, 0, chunk * capture->bytesPerFrame);
        } else {
            VPVirtIOSoundInputReaderRead(capture->reader, capture->scratch, needed);
            VPVirtIOSoundConverterProcess(converter, capture->scratch, output, chunk);
        }
        done += chunk;
    }
}

@implementation VPVirtIOSoundInputStream {
    VPVirtIOSoundInputRing _ring;
    VPVirtIOSoundInputReader _reader;
    VPCaptureState _capture;
    /// Counts stops, so a drain deadline knows the stop it was set for.
    uint64_t _stops;
    /// CoreAudio started the stream while it was `Releasing`.
    BOOL _startWhenReleased;
    BOOL _refillScheduled;
    BOOL _loggedFirstRead;
    /// Reads the device returned since CoreAudio last started the stream.
    uint64_t _completions;
    /// The level of what those reads held, per channel for the first two:
    /// the largest sample and the sum of squares over `_measuredFrames`.
    float _peak[2];
    double _squares[2];
    uint64_t _measuredFrames;
    /// Where the captured periods are also written, when
    /// `kInputDumpTrigger` exists at a start. Diagnostic only.
    FILE *_dump;
    uint64_t _dumpedBytes;
    /// The low cut each captured period goes through before the HAL reads it.
    VPVirtIOSoundHighPass _highPass;
    /// The device's mute control. Its volume is not applied: what the host
    /// captures is already at the level the Mac's input is set to.
    _Atomic bool _muted;
}

/// ASDStream releases this block at every stop, as it does the output
/// stream's (`installMixBlock`), so it goes back in before every start.
- (void)installReadBlock {
    VPCaptureState *capture = &_capture;
    _Atomic bool *muted = &_muted;
    uint32_t bytesPerFrame = _format.bytesPerFrame;
    self.readInputBlock = ^int(UInt32 frameCount, const AudioServerPlugInIOCycleInfo *cycleInfo,
        void *mainBuffer, void *secondaryBuffer, UInt32 clientID) {
        (void)cycleInfo;
        (void)secondaryBuffer;
        (void)clientID;
        // Read even when muted, so the ring keeps moving.
        VPCaptureRead(capture, mainBuffer, frameCount);
        if (atomic_load_explicit(muted, memory_order_relaxed)) {
            memset(mainBuffer, 0, frameCount * bytesPerFrame);
        }
        return kAudioHardwareNoError;
    };
}

- (void)setGain:(float)gain {
    atomic_store_explicit(&_muted, gain == 0, memory_order_relaxed);
}

- (instancetype)initWithConnection:(io_connect_t)connection
                          streamID:(uint32_t)streamID
                            format:(VPVirtIOSoundStreamFormat)format
                            plugin:(ASDPlugin *)plugin {
    self = [super initWithConnection:connection streamID:streamID format:format
                           direction:ASDStreamDirectionInput plugin:plugin];
    if (!self) {
        return nil;
    }
    if (!VPVirtIOSoundInputRingInit(&_ring, _bufferBytes, _periodBytes)) {
        os_log_error(VPLog(), "stream %u: cannot allocate a %u-byte ring", streamID, _bufferBytes);
        return nil;
    }
    _reader = (VPVirtIOSoundInputReader){
        .ring = &_ring,
        .bytesPerFrame = format.bytesPerFrame,
        .leadBytes = kInputLeadPeriods * _periodBytes,
        .maximumBacklogBytes = kInputMaximumBacklogPeriods * _periodBytes,
    };
    _capture = (VPCaptureState){
        .reader = &_reader,
        .bytesPerFrame = format.bytesPerFrame,
        .wireRate = (uint32_t)format.sampleRate,
    };
    atomic_init(&_capture.halRate, (uint32_t)format.sampleRate);
    // The 44100 twin, as the speaker's stream has it: a route that plays and
    // records at that rate sets it on both streams of its aggregate, and
    // fails when one refuses. The virtio stream stays at the wire rate;
    // captured frames are converted as they are read. Only for what the
    // converter takes, which is what the host sends.
    if (format.sampleRate == 48000.0 && format.isFloat && format.bitsPerChannel == 32
        && format.channels <= kVPVirtIOSoundConverterMaximumChannels) {
        _capture.scratch = malloc(kCaptureScratchFrames * format.bytesPerFrame);
    }
    if (_capture.scratch) {
        VPVirtIOSoundConverterReset(&_capture.converter, _capture.wireRate, (uint32_t)kVPAlternateRate,
            format.channels);
        ASDStreamFormat *reduced = [self physicalFormatAtRate:kVPAlternateRate];
        self.physicalFormats = @[self.physicalFormat, reduced];
        self.physicalFormatSettable = YES;
        if (VPNominalRateOverride() == kVPAlternateRate) {
            self.physicalFormat = reduced;
            atomic_store(&_capture.halRate, (uint32_t)kVPAlternateRate);
        }
    }
    // The low cut runs on each captured period in the ring, at the wire rate,
    // before the converter above reads it.
    VPVirtIOSoundHighPassConfigure(&_highPass, format.sampleRate, kInputHighPassHertz);
    [self installReadBlock];
    [self logFormatWithLeadPeriods:kInputLeadPeriods];
    return self;
}

- (void)dealloc {
    free(_capture.scratch);
    VPVirtIOSoundInputRingDestroy(&_ring);
}

- (BOOL)offersAlternateRate {
    return _capture.scratch != NULL;
}

// MARK: Rate changes

- (BOOL)deviceChangedToSamplingRate:(double)rate {
    if (rate != _format.sampleRate && !(rate == kVPAlternateRate && self.offersAlternateRate)) {
        return NO;
    }
    if (![super deviceChangedToSamplingRate:rate] || self.physicalFormat.sampleRate != rate) {
        return NO;
    }
    uint32_t previous = atomic_load(&_capture.halRate);
    if (rate > 0 && (uint32_t)rate != previous) {
        atomic_store(&_capture.halRate, (uint32_t)rate);
        os_log(VPLog(), "stream %u: device rate %.0f -> %.0f, physical format %.0f Hz",
            _streamID, (double)previous, rate, self.physicalFormat.sampleRate);
        VPLogToFile("stream %u: device rate %.0f -> %.0f, physical format %.0f Hz",
            _streamID, (double)previous, rate, self.physicalFormat.sampleRate);
    }
    return YES;
}

/// What the reader keeps between the host's capture and the guest's read.
- (UInt32)queuedLatencyFrames {
    return kInputLeadPeriods * (_periodBytes / _format.bytesPerFrame);
}

// MARK: Device commands

/// The macOS plugin's order: the reads go to the device between PREPARE and
/// START, so capture has somewhere to land from its first frame.
- (BOOL)startDevice {
    dispatch_assert_queue(_queue);
    VPVirtIOSoundInputRingReset(&_ring);
    if (![self prepareDevice]) {
        return NO;
    }
    _state = VPStreamStateRunning;
    [self submitReads];
    if ([self callSelector:kVPVirtIOSoundSelectorStart] != KERN_SUCCESS) {
        [self stopDevice];
        return NO;
    }
    return YES;
}

/// STOP and RELEASE. Reads still out keep their ring slots until the kernel
/// returns them, so the stream is not `Idle` before then.
- (void)stopDevice {
    [self releaseDevice];
    _state = VPVirtIOSoundInputRingInFlight(&_ring) == 0 ? VPStreamStateIdle : VPStreamStateReleasing;
}

/// One line per run, the input twin of the output stream's: `in` is what
/// the host captured, `out` what CoreAudio read of it, `silent` the frames
/// it was handed as silence instead (the lead at each start, then gaps), and
/// `skipped` what was dropped to bound the backlog.
- (void)logCounters {
    double seconds = (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - _startedAt) / 1e9;
    uint64_t framesIn = _completions * (_periodBytes / _format.bytesPerFrame);
    uint64_t framesOut = atomic_load(&_reader.servedFrames);
    VPLogToFile("stream %u: %.2f s, %llu reads, in %llu frames (%.0f/s), out %llu frames (%.0f/s), "
        "%llu silent, %llu bytes skipped",
        _streamID, seconds, (unsigned long long)_completions,
        (unsigned long long)framesIn, seconds > 0 ? framesIn / seconds : 0,
        (unsigned long long)framesOut, seconds > 0 ? framesOut / seconds : 0,
        (unsigned long long)atomic_load(&_reader.silentFrames),
        (unsigned long long)atomic_load(&_reader.skippedBytes));
    if (_measuredFrames > 0) {
        double level[2] = {0, 0};
        double peak[2] = {0, 0};
        for (unsigned channel = 0; channel < 2; channel++) {
            level[channel] = 10 * log10(MAX(_squares[channel] / (double)_measuredFrames, 1e-12));
            peak[channel] = 20 * log10(MAX((double)_peak[channel], 1e-6));
        }
        VPLogToFile("stream %u: captured level %.1f / %.1f dBFS RMS, peak %.1f / %.1f dBFS",
            _streamID, level[0], level[1], peak[0], peak[1]);
    }
    if (_dump) {
        fclose(_dump);
        _dump = NULL;
        VPLogToFile("stream %u: wrote %llu captured bytes to %s",
            _streamID, (unsigned long long)_dumpedBytes, kInputDumpPath);
    }
}

/// Adds one returned period to the level counters, and to the dump when
/// there is one, then runs it through the low cut. Float samples only, which
/// is what the host sends.
- (void)measurePeriodAtOffset:(uint32_t)offset {
    if (!_format.isFloat || _format.bitsPerChannel != 32 || _format.channels == 0) {
        return;
    }
    const float *samples = (const float *)(_ring.bytes + offset);
    uint32_t channels = _format.channels;
    uint32_t frames = _periodBytes / _format.bytesPerFrame;
    for (uint32_t frame = 0; frame < frames; frame++) {
        for (uint32_t channel = 0; channel < MIN(channels, 2u); channel++) {
            float sample = samples[frame * channels + channel];
            if (!isfinite(sample)) {
                continue;
            }
            _peak[channel] = MAX(_peak[channel], fabsf(sample));
            _squares[channel] += (double)sample * sample;
        }
    }
    if (channels == 1) {
        _peak[1] = _peak[0];
        _squares[1] = _squares[0];
    }
    _measuredFrames += frames;
    if (_dump && _dumpedBytes < kInputDumpMaximumBytes) {
        _dumpedBytes += fwrite(samples, 1, _periodBytes, _dump);
    }
    // Measured and dumped as the host sent it; the HAL reads it filtered.
    VPVirtIOSoundHighPassProcess(&_highPass, (float *)(_ring.bytes + offset), frames, channels);
}

// MARK: Transfers

/// Keeps `kInputReadsInFlight` periods with the device. A full ring leaves
/// fewer out, and a failed read is not replaced at once, so either way the
/// stream looks again a period later instead of waiting for a completion
/// that may not come.
- (void)submitReads {
    dispatch_assert_queue(_queue);
    mach_port_t wakePort = IONotificationPortGetMachPort(_port);
    uint32_t offset = 0;
    while (VPVirtIOSoundInputRingInFlight(&_ring) < kInputReadsInFlight * _periodBytes
        && VPVirtIOSoundInputRingNextSubmission(&_ring, &offset)) {
        VPTransfer *transfer = malloc(sizeof(*transfer));
        if (!transfer) {
            break;
        }
        transfer->stream = (void *)CFBridgingRetain(self);
        transfer->offset = offset;
        transfer->length = _periodBytes;
        uint64_t reference[kOSAsyncRef64Count] = {0};
        reference[kIOAsyncCalloutFuncIndex] = (uint64_t)(uintptr_t)VPReadCompleted;
        reference[kIOAsyncCalloutRefconIndex] = (uint64_t)(uintptr_t)transfer;
        uint64_t scalar = _streamID;
        size_t size = _periodBytes;
        VPVirtIOSoundInputRingDidSubmit(&_ring);
        kern_return_t result = IOConnectCallAsyncMethod(_connection, kVPVirtIOSoundSelectorRead, wakePort,
            reference, kAsyncReferenceCount, &scalar, 1, NULL, 0, NULL, NULL, _ring.bytes + offset, &size);
        if (result != KERN_SUCCESS) {
            // Nothing will complete this one, so return its slot now.
            CFBridgingRelease(transfer->stream);
            free(transfer);
            [self readCompletedAtOffset:offset result:result argument:0];
            return;
        }
    }
    if (VPVirtIOSoundInputRingInFlight(&_ring) < kInputReadsInFlight * _periodBytes) {
        [self scheduleRefill];
    }
}

- (void)scheduleRefill {
    if (_refillScheduled) {
        return;
    }
    _refillScheduled = YES;
    uint64_t period = NSEC_PER_SEC * (_periodBytes / _format.bytesPerFrame) / (uint64_t)_format.sampleRate;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)period), _queue, ^{
        self->_refillScheduled = NO;
        if (self->_state == VPStreamStateRunning) {
            [self submitReads];
        }
    });
}

- (void)readCompletedAtOffset:(uint32_t)offset result:(IOReturn)result argument:(uint64_t)argument {
    dispatch_assert_queue(_queue);
    if (!_loggedFirstRead) {
        _loggedFirstRead = YES;
        VPLogToFile("stream %u: first read back: result 0x%x, argument 0x%llx",
            _streamID, result, (unsigned long long)argument);
    }
    if (result != kIOReturnSuccess) {
        // Whatever the slot holds is not this period's capture.
        memset(_ring.bytes + offset, 0, _periodBytes);
        [self reportTransferError:result length:_periodBytes];
    } else if (_state == VPStreamStateRunning) {
        [self measurePeriodAtOffset:offset];
    }
    VPVirtIOSoundInputRingDidComplete(&_ring);
    _completions++;
    BOOL returned = VPVirtIOSoundInputRingInFlight(&_ring) == 0;
    switch (_state) {
    case VPStreamStateRunning:
        if (result == kIOReturnSuccess) {
            [self submitReads];
        } else {
            [self scheduleRefill];
        }
        break;
    case VPStreamStateDraining:
        if (returned) {
            [self stopDevice];
        }
        break;
    case VPStreamStateReleasing:
        if (returned) {
            _state = VPStreamStateIdle;
            if (_startWhenReleased) {
                _startWhenReleased = NO;
                [self startDevice];
            }
        }
        break;
    case VPStreamStateIdle:
        break;
    }
}

// MARK: ASDStream

- (void)startStream {
    dispatch_sync(_queue, ^{
        self->_completions = 0;
        memset(self->_peak, 0, sizeof(self->_peak));
        memset(self->_squares, 0, sizeof(self->_squares));
        self->_measuredFrames = 0;
        self->_dumpedBytes = 0;
        VPVirtIOSoundHighPassReset(&self->_highPass);
        if (!self->_dump && access(kInputDumpTrigger, F_OK) == 0) {
            self->_dump = fopen(kInputDumpPath, "w");
        }
        atomic_store(&self->_reader.servedFrames, 0);
        atomic_store(&self->_reader.silentFrames, 0);
        atomic_store(&self->_reader.skippedBytes, 0);
        self->_startedAt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        // What an earlier run left in the ring is old by now.
        atomic_store(&self->_reader.restart, true);
        atomic_store(&self->_capture.restart, true);
        switch (self->_state) {
        case VPStreamStateIdle:
            [self startDevice];
            break;
        case VPStreamStateDraining:
            // Still started on the device: capture carries on.
            self->_state = VPStreamStateRunning;
            [self submitReads];
            break;
        case VPStreamStateReleasing:
            self->_startWhenReleased = YES;
            break;
        case VPStreamStateRunning:
            break;
        }
    });
    [self installReadBlock];
    [super startStream];
}

/// The reads still out come back as the host fills them, a period apart, and
/// the device is released after the last. Releasing it first would leave the
/// kernel holding ring slots with nothing said about when it returns them;
/// that is the fallback, for a host that has stopped filling them.
- (void)stopStream {
    dispatch_sync(_queue, ^{
        self->_startWhenReleased = NO;
        if (self->_state != VPStreamStateRunning) {
            return;
        }
        [self logCounters];
        if (VPVirtIOSoundInputRingInFlight(&self->_ring) == 0) {
            [self stopDevice];
            return;
        }
        self->_state = VPStreamStateDraining;
        uint64_t stop = ++self->_stops;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)kInputDrainNanoseconds), self->_queue, ^{
            if (self->_state == VPStreamStateDraining && self->_stops == stop) {
                VPLogToFile("stream %u: %llu bytes of reads still out, releasing",
                    self->_streamID, (unsigned long long)VPVirtIOSoundInputRingInFlight(&self->_ring));
                [self stopDevice];
            }
        });
    });
    [super stopStream];
}

@end

