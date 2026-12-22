//
//  AudioWaveformLoader.mm
//  vibe-libs
//
// One decode of one file, in four phases — the methods below, in the order
// decode: calls them: open and validate, start the summary, run the
// pipelined decode, and settle what "complete" means. Only the third is long,
// and it is one thing: a two-slot producer/consumer loop whose halves must
// not be read apart.
//

#import "AudioWaveformLoaderInternal.h"
#import "AudioWaveform.h"
#import "AudioWaveformLoader+Debug.h"
#import "CloudFileMaterializer.h"
#import "CueWindowMath.h"
#import "HelperMacros.h"
#import "VibeMacros.h"
#import "VibeMaterializing.h"
#if DEBUG
#import "AudioWaveformCache+Debug.h"
#endif
#import <AVFAudio/AVFAudio.h>

#include <array>
#include <atomic>
#include <errno.h>
#include <memory>
#include <string.h>
#include <time.h>
#include <vector>

// 0 in Release, so every accumulation folds away and call sites need no #if.
static inline uint64_t VibeLoadClockNow(void) {
#if DEBUG
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#else
    return 0;
#endif
}


@implementation AudioWaveformLoader {
    // What cancel interrupts, under @synchronized (self): the file the open
    // asked for, and the handle from its return until the load ends.
    NSURL *_url;
    AudioFileHandle *_file;
    // A scan's pause, under the condition's lock.
    NSCondition *_pause;
    BOOL _paused;
}

// TRAP: the scan's loader and the seam's are made with init, so init is
// where the pause's condition is made. Without it a pause would spin.
- (instancetype)init {
    self = [super init];
    if (self) {
        self.isCancelled = NO;
        self.isComplete = NO;
        _pause = [[NSCondition alloc] init];
        _qualityOfService = QOS_CLASS_UTILITY;
    }
    return self;
}

- (instancetype)initWithDelegate:(id <AudioWaveformLoaderDelegate>)delegate {
    self = [self init];
    if (self) {
        self.delegate = delegate;
    }
    return self;
}

- (void)cancel {
    // Always set isCancelled — even after completion — so a completed-but-
    // undelivered waveform for a previous track is dropped at delivery time.
    NSURL *url;
    AudioFileHandle *file;
    @synchronized (self) {
        self.isCancelled = YES;
        url = _url;
        file = _file;
    }
    // A streaming file's wait for bytes ends here, so its decode slot frees
    // now rather than when the download gets there: the open's through its
    // interrupted block, a read's through the handle.
    [file interruptReads];
    if (url) {
        [[CloudFileMaterializer availabilityForURL:url] wakeWaiters];
    }
    [_pause lock];
    [_pause broadcast];
    [_pause unlock];
}

- (void)pause {
    [_pause lock];
    _paused = YES;
    [_pause unlock];
    AudioFileHandle *file;
    @synchronized (self) {
        file = _file;
    }
    [file interruptReads];
}

- (void)resume {
    [_pause lock];
    _paused = NO;
    [_pause broadcast];
    [_pause unlock];
}

- (BOOL)pausePending {
    [_pause lock];
    BOOL pending = _paused && !self.isCancelled;
    [_pause unlock];
    return pending;
}

// On the decode's thread, before each read. Parks while paused. NO once
// cancelled.
- (BOOL)awaitResume {
    if ([self pausePending]) {
        dispatch_block_t onParked = self.parked;
        if (onParked) {
            onParked();
        }
        [_pause lock];
        while (_paused && !self.isCancelled) {
            [_pause wait];
        }
        [_pause unlock];
    }
    return !self.isCancelled;
}

- (void)detach {
    self.isDetached = YES;
}

- (void)reattach {
    self.isDetached = NO;
}

- (CodableAudioWaveform *)load:(NSString *)filename {
    __block CodableAudioWaveform *result = nil;
    VibeWithoutMaterializing(@"a decode", ^{
        result = [self decode:filename];
    });
    // TRAP: the claim and its wait timer can outlive the load. Release the
    // handle here or each retained loader also retains an open descriptor.
    @synchronized (self) {
        _file = nil;
    }
    return result;
}

- (BOOL)loadDetailBlocks:(NSIndexSet *)blocks ofFile:(NSString *)filename
            intoWaveform:(CodableAudioWaveform *)waveform {
    __block BOOL ok = NO;
    VibeWithoutMaterializing(@"a decode", ^{
        ok = [self readDetailBlocks:blocks ofFile:filename intoWaveform:waveform];
    });
    return ok;
}

- (BOOL)readDetailBlocks:(NSIndexSet *)blocks ofFile:(NSString *)filename
            intoWaveform:(CodableAudioWaveform *)waveform {
    AudioWaveform *summary = waveform.waveform;
    if (!summary || self.isCancelled) {
        return NO;
    }
    struct VibeWaveformDecodePass pass = {};
    AudioFileHandle *file = [self openFileAtPath:filename pass:&pass];
    // TRAP: a new handle can open on an estimated length. Held to a short one,
    // the last blocks never loaded. The summary's is exact.
    if (file.lengthIsEstimated && summary->totalFrames() > 0) {
        pass.totalFrames = summary->totalFrames();
    }
    const AVAudioFrameCount blockFrames = (AVAudioFrameCount)wavecore::Detail::kBlockFrames;
    AVAudioPCMBuffer *buffer = file ? [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat
                                                                  frameCapacity:blockFrames] : nil;
    BOOL ok = buffer != nil;
    for (NSUInteger block = blocks.firstIndex; ok && block != NSNotFound; block = [blocks indexGreaterThanIndex:block]) {
        AVAudioFramePosition start = (AVAudioFramePosition)block * blockFrames;
        if (summary->detail().hasBlock((int64_t)block) || start >= pass.totalFrames) {
            continue;
        }
        NSError *error = nil;
        AVAudioFrameCount count = (AVAudioFrameCount)MIN((AVAudioFramePosition)blockFrames, pass.totalFrames - start);
        ok = !self.isCancelled && [file seekToFrame:pass.windowStart + start error:&error]
                && [file readIntoBuffer:buffer frameCount:count error:&error];
        if (ok) {
            // Mixed straight into the block the detail keeps.
            std::vector<float> samples(buffer.frameLength);
            const float *mono = AudioWaveformMonoMix(buffer.floatChannelData[0], samples.data(),
                                                     buffer.frameLength, pass.numChannels);
            if (mono != samples.data()) {
                std::copy_n(mono, buffer.frameLength, samples.data());
            }
            summary->detail().insertBlock((int64_t)block, std::move(samples));
        } else if (error && ![AudioFileHandle isInterruption:error]) {
            LogErrorForError(filename, error, @"Detail read failed at frame %lld", start);
        }
    }
    // As load: does, so a loader kept past its read keeps no descriptor.
    @synchronized (self) {
        _file = nil;
    }
    return ok;
}

- (CodableAudioWaveform *)decode:(NSString *)filename {

    // Phase timings for this pass. The clock reads compile to constants in
    // Release, where nothing consumes them; see AudioWaveformLoader+Debug.h.
    VibeLoadPhaseNanos nanos = {};
    uint64_t loadStart = VibeLoadClockNow();

    // A cancel may have arrived while this load was queued, so honor it.
    if (self.isCancelled) {
        return nil;
    }

    struct VibeWaveformDecodePass pass = {};
    AudioFileHandle *file = [self openFileAtPath:filename pass:&pass];
    if (!file) {
        return nil;
    }
    BOOL sizedByEstimate = file.lengthIsEstimated;
    std::unique_ptr<wavecore::SummaryBuilder> builder;
    NSArray<AudioWaveformObserver *> *observers = self.analysis.observers;
    NSMutableArray<id<AudioWaveformSink>> *sinks = [NSMutableArray arrayWithCapacity:observers.count];
    std::vector<uint64_t> appendNanos(observers.count);
    // A pass for its observers' results alone builds no summary.
    const BOOL resultsOnly = self.resultsOnly;
    BOOL started = NO;
    for (;;) {
        if (!started) {
            started = YES;
            if (!resultsOnly) {
                builder = [self builderForPass:&pass sampleRate:file.processingFormat.sampleRate];
            }
            // The observers share the waveform's mono blocks, so none needs a
            // second read of the window. One the request did not list leaves
            // no result, and a later request that lists it misses on the
            // entry and decodes again.
            [sinks removeAllObjects];
            AudioWaveformDecodeStart *start = [[AudioWaveformDecodeStart alloc] initWithLeadingFrames:file.leadingFrames
                                                                                    headerFrameLength:file.headerFrameLength
                                                                                   headerFrameEncoder:file.headerFrameEncoder];
            for (AudioWaveformObserver *observer in observers) {
                [sinks addObject:[observer sinkForSampleRate:file.processingFormat.sampleRate
                                                      window:NSMakeRange((NSUInteger)pass.windowStart,
                                                                         (NSUInteger)pass.totalFrames)
                                                       start:start]];
            }
        }

        if (![self runDecodePass:&pass
                            file:file
                        filename:filename
                         builder:builder.get()
                           sinks:sinks
                           nanos:&nanos
                     appendNanos:appendNanos.data()]) {
            // Cancelled mid-decode, so the data really is partial. A cancel
            // that lands after the loop has read every frame falls through
            // instead: the decode is complete and worth caching for the next
            // play of this track. The cache's delivery site filters cancelled
            // loads out of the UI, so discarding here would only lose that
            // cache write. (The buffer allocation failing answers NO too —
            // there is nothing to show.)
            return nil;
        }
        if (!sizedByEstimate || pass.readError) {
            break;
        }
        // TRAP: a pass sized by an estimated length (a streaming MP3's with
        // no VBR header) would be filed under the file's key, so it is
        // complete only once the length is exact. A bin's frames never depend
        // on the length, so the pass keeps everything it read: it goes on
        // reading to the exact length, or stops where the file did. Only a
        // cue window that moved with the length starts over.
        NSError *error = nil;
        if (![self settleLengthOfFile:file pass:&pass error:&error]) {
            if (![AudioFileHandle isInterruption:error]) {
                VibeLogForErrorAt(self.isDetached ? OS_LOG_TYPE_DEFAULT : OS_LOG_TYPE_ERROR, filename, error,
                                  @"No exact length");
            }
            return nil;
        }
        sizedByEstimate = NO;
        NSRange window = [self windowOfFile:file];
        if ((AVAudioFramePosition)window.location != pass.windowStart) {
            AVAudioFramePosition sized = pass.totalFrames;
            pass = {};
            builder = nullptr;
            started = NO;
            if (![self sizePass:&pass forFile:file filename:filename]) {
                return nil;
            }
            LogInfoFor(filename,
                       @"Waveform window moved once its length of %lld frames was exact (sized by %lld); decoding it again",
                       pass.totalFrames, sized);
            continue;
        }
        pass.totalFrames = (AVAudioFramePosition)window.length;
        if (builder) {
            builder->setExpectedFrames(pass.totalFrames);
        }
        if (pass.framesRead >= pass.totalFrames || pass.reachedEnd) {
            break;
        }
    }

    self.isComplete = [self isDecodeComplete:&pass filename:filename];
    // A pass for its observers' results alone carries them on an empty
    // summary, which nothing files or draws.
    CodableAudioWaveform *result = [[CodableAudioWaveform alloc] initWithWaveform:builder
            ? builder->finish(self.isComplete)
            : std::make_unique<AudioWaveform>(256, false, file.processingFormat.sampleRate)];

    // Only a complete decode's sinks finish, so an entry never holds a
    // result read from part of its window.
    NSMutableDictionary<NSString *, id> *results = [NSMutableDictionary dictionaryWithCapacity:sinks.count];
    NSMutableDictionary<NSString *, id> *unfiledResults = nil;
    std::vector<uint64_t> finishNanos(sinks.count);
    for (NSUInteger i = 0; self.isComplete && i < sinks.count; i++) {
        uint64_t phaseStart = VibeLoadClockNow();
        id observed = [sinks[i] waveformResult];
        finishNanos[i] = VibeLoadClockNow() - phaseStart;
        if (!observers[i].filesResult) {
            // Never archived, so any object.
            if (observed) {
                unfiledResults = unfiledResults ?: [NSMutableDictionary dictionary];
                unfiledResults[observers[i].identifier] = observed;
            }
            continue;
        }
        // The archive holds property-list objects only. Anything else is a
        // sink's bug, dropped so the entry still files.
        BOOL fileable = observed != nil && [NSPropertyListSerialization propertyList:observed
                                                                    isValidForFormat:NSPropertyListBinaryFormat_v1_0];
        NSAssert(fileable, @"Waveform observer %@ gave a result that is not a property list", observers[i].identifier);
        if (!fileable) {
            LogWarn(@"Waveform observer %@ gave a result that is not a property list; dropped", observers[i].identifier);
            continue;
        }
        results[observers[i].identifier] = observed;
    }
    result.results = results;
    result.unfiledResults = unfiledResults;
    nanos.total = VibeLoadClockNow() - loadStart;
#if DEBUG
    NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *observerNanos = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < sinks.count; i++) {
        observerNanos[observers[i].identifier] = @[@(appendNanos[i]), @(finishNanos[i])];
    }
    [AudioLoadTiming recordPath:filename
                   audioSeconds:(NSTimeInterval)pass.totalFrames / file.processingFormat.sampleRate
                          nanos:nanos
                      observers:observerNanos];
#endif
    return result;
}

// After a pause. TRAP: allowReads also clears the interrupt of a cancel or a
// pause that came since the last look, and a read would then wait through it.
// Each sets its flag before it interrupts, so it shows here.
- (void)allowReadsOfFile:(AudioFileHandle *)file {
    [file allowReads];
    if (self.isCancelled || [self pausePending]) {
        [file interruptReads];
    }
}

// A seek, which can wait for bytes, through any pause. NO for a cancel or a
// failure.
- (BOOL)seekFile:(AudioFileHandle *)file toFrame:(AVAudioFramePosition)frame error:(NSError **)error {
    while (![file seekToFrame:frame error:error]) {
        if (![AudioFileHandle isInterruption:*error] || ![self awaitResume]) {
            return NO;
        }
        [self allowReadsOfFile:file];
    }
    return YES;
}

// awaitExactLength:, through any pause, the cursor then back where the pass
// left it. NO for a cancel or a failure.
- (BOOL)settleLengthOfFile:(AudioFileHandle *)file
                      pass:(const struct VibeWaveformDecodePass *)pass
                     error:(NSError **)error {
    while (![file awaitExactLength:error]) {
        if (![AudioFileHandle isInterruption:*error] || ![self awaitResume]) {
            return NO;
        }
        [self allowReadsOfFile:file];
        if (![self seekFile:file toFrame:pass->windowStart + pass->framesRead error:error]) {
            return NO;
        }
    }
    return YES;
}

#pragma mark - Phase 1: open and validate

// Opens the file for reading and fills in the shape half of the pass. nil for
// a file that cannot be opened, holds no audio, or whose open blocked long
// enough for a cancel to arrive.
- (AudioFileHandle *)openFileAtPath:(NSString *)filename pass:(struct VibeWaveformDecodePass *)pass {
    NSError *error = nil;
    NSURL *url = [NSURL fileURLWithPath:filename];
    @synchronized (self) {
        _url = url;
    }
    // Interleaved float32, because AudioWaveformMonoMix expects the sample
    // layout L0 R0 L1 R1 and so on. A streaming file's handle never holds
    // its transfer (holdStream): the play's do, and when they let it go the
    // reads fail with it.
    __weak AudioWaveformLoader *weakSelf = self;
    AudioFileHandle *file = [[AudioFileHandle alloc] initForReading:url interleaved:YES interrupted:^BOOL{
        AudioWaveformLoader *loader = weakSelf;
        return !loader || loader.isCancelled;
    } error:&error];
    if (!file) {
        if (![AudioFileHandle isInterruption:error]) {
            LogErrorForError(filename, error, @"Audio open failed");
        }
        return nil;
    }
    BOOL cancelled;
    @synchronized (self) {
        _file = file;
        cancelled = self.isCancelled;
    }
    if (cancelled) {
        // The open blocked, on a cloud placeholder or a slow mount, and the
        // track changed meanwhile. Skip the decode setup entirely.
        return nil;
    }
    return [self sizePass:pass forFile:file filename:filename] ? file : nil;
}

// The row's window of the file, on its length as it stands.
- (NSRange)windowOfFile:(AudioFileHandle *)file {
    BOOL estimated = NO;
    AVAudioFramePosition length = [file lengthEstimated:&estimated];
    double sampleRate = file.processingFormat.sampleRate;
    if (estimated) {
        length = VibeExpectedFileLength(length, self.expectedDuration, sampleRate);
    }
    return VibeCueWindow(self.cueStart, self.cueEnd, sampleRate, length, estimated);
}

// The shape half of the pass, from the window, with the file's cursor at the
// window's start. NO for no audio or a refused seek.
- (BOOL)sizePass:(struct VibeWaveformDecodePass *)pass forFile:(AudioFileHandle *)file filename:(NSString *)filename {
    NSRange window = [self windowOfFile:file];
    pass->windowStart = (AVAudioFramePosition)window.location;
    pass->totalFrames = (AVAudioFramePosition)window.length;
    pass->numChannels = file.processingFormat.channelCount;
    if (pass->totalFrames <= 0 || pass->numChannels == 0) {
        LogErrorFor(filename, @"No audio (frames=%lld channels=%lu)", pass->totalFrames,
                    (unsigned long)pass->numChannels);
        return NO;
    }
    NSError *error = nil;
    if ((window.location > 0 || file.framePosition != 0)
            && ![self seekFile:file toFrame:(AVAudioFramePosition)window.location error:&error]) {
        if (![AudioFileHandle isInterruption:error]) {
            LogErrorForError(filename, error, @"Seek to the window failed");
        }
        return NO;
    }
    return YES;
}

#pragma mark - Phase 2: start the summary

// The summary the decode fills, laid out on the window's length as it stands.
// Its bins sit on a grid of frames from the window's start, so a length that
// changes later moves none of them.
- (std::unique_ptr<wavecore::SummaryBuilder>)builderForPass:(struct VibeWaveformDecodePass *)pass
                                                 sampleRate:(double)sampleRate {
    return std::make_unique<wavecore::SummaryBuilder>(self.analysis.bands, pass->totalFrames, sampleRate);
}

#pragma mark - Phase 3: the pipelined decode

// Reads the file in large blocks, downmixes each to mono once, and feeds the
// block to the summary, which splits the bands from the mono, and the mono to
// every sink, on a serial queue one block behind the decode. It continues
// from pass->framesRead, so a pass sized by an estimate can read on to the
// exact length. NO when the pass has nothing worth keeping — a cancel that
// landed while frames were still missing, or buffers that would not allocate.
// A read failure answers YES with the error in pass->readError;
// isDecodeComplete: still fails the pass, so the partial result is never
// delivered or persisted — only the progressive snapshots already shown
// survive, and they survive a NO the same way.
- (BOOL)runDecodePass:(struct VibeWaveformDecodePass *)pass
                 file:(AudioFileHandle *)file
             filename:(NSString *)filename
              builder:(wavecore::SummaryBuilder *)builder
                sinks:(NSArray<id<AudioWaveformSink>> *)sinks
                nanos:(VibeLoadPhaseNanos *)nanos
          appendNanos:(uint64_t *)appendNanos {

    const AVAudioFramePosition totalFrames = pass->totalFrames;
    const NSUInteger numChannels = pass->numChannels;

    // Bins are sliced in memory. Block N+1 decodes here as block N runs
    // through the serial processing queue. Reuse waits for the slot's
    // semaphore to protect its buffer. The serial queue preserves the stream
    // order required by the analyzers.
    const AVAudioFrameCount kReadBlockFrames = kVibeWaveformReadBlockFrames;
    AVAudioPCMBuffer *buffers[2];
    buffers[0] = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat
                                               frameCapacity:kReadBlockFrames];
    buffers[1] = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat
                                               frameCapacity:kReadBlockFrames];
    if (!buffers[0] || !buffers[1]) {
        LogErrorFor(filename, @"Could not allocate PCM buffers");
        return NO;
    }

    // Scratch for the shared interleaved-to-mono mix, one per pipeline slot.
    // Each decode buffer is downmixed once and fed to the summary and to
    // every sink that takes no channels. Mono files skip the mix entirely, since
    // AudioWaveformMonoMix returns the buffer itself.
    std::vector<float> monoScratches[2];
    if (numChannels > 1) {
        monoScratches[0].resize(kReadBlockFrames);
        monoScratches[1].resize(kReadBlockFrames);
    }
    // Which sinks take the channels themselves, asked once rather than for
    // every block.
    std::vector<bool> takesChannels(sinks.count);
    for (NSUInteger i = 0; i < sinks.count; i++) {
        takesChannels[i] = [sinks[i] respondsToSelector:@selector(appendInterleavedSamples:frameCount:channelCount:)];
    }
    const std::vector<bool> *sinkTakesChannels = &takesChannels;
    // Everything the processing blocks touch. They run one at a time on the
    // serial queue and the decode loop never reads these until the final
    // drain, so no lock is needed. The phase accumulators are split by
    // ownership for the same reason: the processing side writes procNanos
    // and appendNanos, the decode loop writes only nanos->read.
    dispatch_queue_t processQueue = dispatch_queue_create("vibe-libs.waveformloading.process",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, self.qualityOfService, 0));
    __block VibeLoadPhaseNanos procNanos = {};
    // A local decode accumulates a full interval before its first snapshot.
    // A file whose reads wait for bytes, a stream or a read-ahead, publishes
    // its first block before its next read can stall.
    __block CFAbsoluteTime lastProgressTime = file.waitsForBytes ? 0 : CFAbsoluteTimeGetCurrent();
    __block AVAudioFramePosition framesProcessed = pass->framesRead;
    // A snapshot on its way to main. While one is, no newer one is made: a
    // main thread that stalled was handed a queue of them, about 1 MB each,
    // and refilled and retargeted its view for every one already superseded.
    auto snapshotWaiting = std::make_shared<std::atomic<bool>>(false);

    dispatch_semaphore_t slotFree[2] = { dispatch_semaphore_create(1), dispatch_semaphore_create(1) };
    int slot = 0;
    BOOL readError = NO;
    BOOL reachedEnd = NO;
    AVAudioFramePosition framesRead = pass->framesRead;
    NSError *error = nil;
#if DEBUG
    const NSTimeInterval debugDecodeSeconds = AudioWaveformCache.debugDecodeSeconds;
    const CFAbsoluteTime debugDecodeStart = CFAbsoluteTimeGetCurrent();
#endif

    // A pause interrupted a read, so the cursor is undefined until a seek
    // after allowReads (audio/Decode/AGENTS.md).
    BOOL reseek = NO;
    while (framesRead < totalFrames && [self awaitResume]) {
        if (reseek) {
            reseek = NO;
            [self allowReadsOfFile:file];
            if (![self seekFile:file toFrame:pass->windowStart + framesRead error:&error]) {
                if ([AudioFileHandle isInterruption:error]) {
                    break; // a cancel's
                }
                LogErrorForError(filename, error, @"Seek back to frame %lld after a pause failed", framesRead);
                readError = YES;
                break;
            }
        }
        // Wait for this slot's previous processing to finish before reusing
        // its buffer. With two slots the decode runs at most one block ahead.
        dispatch_semaphore_wait(slotFree[slot], DISPATCH_TIME_FOREVER);
        // TRAP: a pause that came during the wait parks before this read.
        // awaitResume ran before the wait, and bytes already fetched read
        // through an interrupt.
        if ([self pausePending]) {
            dispatch_semaphore_signal(slotFree[slot]);
            continue;
        }
        AVAudioPCMBuffer *buffer = buffers[slot];
        float *scratch = monoScratches[slot].data();

        AVAudioFrameCount toRead = (AVAudioFrameCount)MIN(
                (AVAudioFramePosition)kReadBlockFrames, totalFrames - framesRead);
        // A sequential read: the handle advances its framePosition.
        uint64_t phaseStart = VibeLoadClockNow();
        BOOL readOK = [file readIntoBuffer:buffer frameCount:toRead error:&error];
        nanos->read += VibeLoadClockNow() - phaseStart;
        if (!readOK && !self.isCancelled && [AudioFileHandle isInterruption:error]) {
            // A pause's: the block is read again from its start once the
            // pause ends.
            dispatch_semaphore_signal(slotFree[slot]);
            reseek = YES;
            continue;
        }
        if (!readOK) {
            // An interruption is cancel's own. A detached load's stream
            // failing is the play letting it go, not a fault of this file.
            if (![AudioFileHandle isInterruption:error]) {
                VibeLogForErrorAt(self.isDetached ? OS_LOG_TYPE_DEFAULT : OS_LOG_TYPE_ERROR, filename, error,
                                  @"Read failed at frame %lld of %lld", framesRead, totalFrames);
            }
            readError = YES;
            dispatch_semaphore_signal(slotFree[slot]);
            break;
        }
        if (buffer.frameLength == 0) {
            // EOF; the completeness thresholds below decide what it means.
            reachedEnd = YES;
            dispatch_semaphore_signal(slotFree[slot]);
            break;
        }
        NSUInteger numFrames = buffer.frameLength;
        framesRead += numFrames;
#if DEBUG
        // Held to its share of the debug pace, in short sleeps so a cancel
        // still ends the pass promptly.
        CFAbsoluteTime due = debugDecodeStart + debugDecodeSeconds * (double)framesRead / (double)totalFrames;
        while (!self.isCancelled && CFAbsoluteTimeGetCurrent() < due) {
            [NSThread sleepForTimeInterval:MIN(0.02, due - CFAbsoluteTimeGetCurrent())];
        }
#endif

        dispatch_semaphore_t slotDone = slotFree[slot];
        dispatch_async(processQueue, ^{
            // The downmix counts as baseline: the summary needs it whether or
            // not a sink is running.
            uint64_t procStart = VibeLoadClockNow();
            const float *mono = AudioWaveformMonoMix(buffer.floatChannelData[0], scratch,
                                                     numFrames, numChannels);
            procNanos.chunk += VibeLoadClockNow() - procStart;

            NSUInteger index = 0;
            for (id<AudioWaveformSink> sink in sinks) {
                procStart = VibeLoadClockNow();
                if ((*sinkTakesChannels)[index]) {
                    [sink appendInterleavedSamples:buffer.floatChannelData[0] frameCount:numFrames channelCount:numChannels];
                } else {
                    [sink appendMonoSamples:mono frameCount:numFrames];
                }
                appendNanos[index++] += VibeLoadClockNow() - procStart;
            }

            // The summary slices the block into its bins, and splits the
            // bands from the mono when it keeps them. A pass for its
            // observers alone has none, and shows nothing.
            procStart = VibeLoadClockNow();
            if (builder) {
                builder->append(mono, numFrames);
            }
            procNanos.chunk += VibeLoadClockNow() - procStart;
            framesProcessed += numFrames;

            // Throttle delegate notifications to about 10 Hz, because each one
            // refills the view's target and redraws its picture on main.
            // AudioWaveformCache delivers the final completion callback
            // separately. A detached decode still persists its final result,
            // but its UI-only snapshot copies and main-queue blocks are waste.
            if (builder && !self.isCancelled && !self.isDetached) {
                CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                if (now - lastProgressTime >= 0.1 && !snapshotWaiting->load()) {
                    lastProgressTime = now;
                    // Short of 1 with every frame read: 1 is the completion's,
                    // which AudioWaveformCache delivers, and a pass sized by an
                    // estimate reads its length before the length is exact.
                    float percentComplete = MIN((float)framesProcessed / (float)MAX(totalFrames, 1),
                                                nextafterf(1, 0));
                    // Snapshot on this queue, the only writer, so that the
                    // main thread renders an immutable copy. Reading the live
                    // summary would be a data race, because this queue keeps
                    // appending to it.
                    CodableAudioWaveform *snapshot = [[CodableAudioWaveform alloc] initWithWaveform:builder->snapshot()];
                    if (!self.isCancelled && !self.isDetached) {
                        snapshotWaiting->store(true);
                        run_on_main_thread({
                            snapshotWaiting->store(false);
                            if (!self.isCancelled && !self.isDetached) {
                                [self.delegate audioWaveformLoader:self waveform:snapshot didLoadData:percentComplete];
                            }
                        });
                    }
                }
            }
            dispatch_semaphore_signal(slotDone);
        });
        slot ^= 1;
    }
    // Drain the pipeline. After this the processing state above is safe to
    // read and the pass is single-threaded again.
    dispatch_sync(processQueue, ^{});
    nanos->chunk += procNanos.chunk;

    pass->framesRead = framesRead;
    pass->readError = readError;
    pass->reachedEnd = reachedEnd;

    return !(self.isCancelled && framesRead < totalFrames);
}

#pragma mark - Phase 4: what counts as complete

+ (AVAudioFramePosition)shortfallToleranceForFrames:(AVAudioFramePosition)totalFrames {
    return MAX((AVAudioFramePosition)2, totalFrames / 4096);
}

// Whether the decode covered enough of the file to cache and to analyze.
// It also promotes an early EOF to a read error, which is why it is not a
// pure predicate. Small length discrepancies stay within the tolerance.
- (BOOL)isDecodeComplete:(struct VibeWaveformDecodePass *)pass filename:(NSString *)filename {
    AVAudioFramePosition tolerance = [AudioWaveformLoader shortfallToleranceForFrames:pass->totalFrames];
    if (!pass->readError && !self.isCancelled
            && pass->framesRead + tolerance < pass->totalFrames) {
        // Ending more than the tolerance early means truncation.
        LogErrorFor(filename, @"Audio ended early at frame %lld of %lld", pass->framesRead, pass->totalFrames);
        pass->readError = YES;
    }

    // Match the EOF tolerance above: a read ending within it of
    // file.length's claim counts as complete, because a VBR mis-tag or slight
    // truncation over-reports the length. A threshold stricter than the EOF
    // tolerance would leave such files neither errored nor complete — frozen
    // mid-load, never cached, and nothing logged.
    BOOL complete = !pass->readError && pass->framesRead > 0
            && pass->framesRead + tolerance >= pass->totalFrames;
    if (complete && pass->framesRead < pass->totalFrames) {
        LogWarnFor(filename, @"Waveform decoded short: %lld of %lld frames (file length over-reported)",
                   pass->framesRead, pass->totalFrames);
    }
    return complete;
}

@end
