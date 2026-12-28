//
//  AudioFileHandle.h
//  vibe-libs
//
//  One opened audio file. For reading: a descriptor this process owns and a
//  decoder over it. dr_flac, dr_wav and libvorbis parse their own containers,
//  and the handle's own MPEG open frames an MPEG file for dr_mp3. Any other file opens
//  CoreAudio's parser over the descriptor through AudioFileOpenWithCallbacks,
//  and an ExtAudioFile decodes it. A file in a container and coding the
//  handle's own decoders take reaches the parser only once its decoder
//  refused it. Playback refuses it there too. For
//  writing: an ExtAudioFile encoding PCM into a file it creates. The surface
//  is AVAudioFile's — the file's facts, a cursor in file frames, reads from
//  and writes of a PCM buffer. So an app's player, its voice bus, its
//  waveform loader, its converter, and its test fixtures share one class and
//  one lifetime rule.
//  The last reference closes the decoder, then the parser, then the
//  descriptor. A FAILED open leaks nothing, which is why no preflight
//  precedes it. For an open with an `interrupted` block, the last
//  step runs later, on a serial queue of the handle's own. That step closes
//  the descriptor, or the parser opened by URL that holds one. A close can
//  wait on a network share's server. The owners of such handles let them go
//  on threads main waits on.
//
//  Reading facts are immutable after init, but for the length of a streaming
//  or read-ahead MP3 with no VBR header: estimated from its head's frames
//  (lengthIsEstimated), and settled by its decode (AudioFileHandle+MPEG.m).
//  Writing advances length. Cursor, read, write and close operations belong
//  to one consumer at a time, such as the app's voice bus once a voice starts.
//
//  An MPEG file (MP1, MP2, MP3) is decoded by dr_mp3 instead of ExtAudioFile.
//  Apple's arm64 MPEG decoder outputs 16-bit integers, clipped at full scale
//  and rounded without dither. Its x86_64 decoder outputs float32 but still
//  clips overs. The handle frames the stream itself. It states CoreAudio's
//  facts and length, except where CoreAudio is wrong (AudioFileHandle+MPEG.m).
//
//  A FLAC file is decoded by dr_flac, bit-identical to Apple's decode, which
//  it replaces for its cost and its seeks: Apple's scans the stream from its
//  start on the first seek into any part not yet read, and never uses the seek
//  table (this piece's AGENTS.md). dr_flac reads the stream through the
//  handle's reads itself.
//  It states the file's format and layout as the parser would. It answers
//  the length, found from the last frames when STREAMINFO leaves it unknown. The vendored copy
//  carries fixes of its own (third_party/dr_flac/AGENTS.md).
//
//  A WAV, W64, RF64 or AIFF file is decoded by dr_wav the same way, when it
//  holds a coding dr_wav decodes (third_party/dr_wav/AGENTS.md lists them). The open
//  tells these containers and FLAC by the file's first bytes. A coding
//  dr_wav lacks, such as GSM, is CoreAudio's.
//
//  DSD, in a DSF or a WavPack file, is converted to PCM by the handle's own
//  filters, to float at 176.4 kHz, or 192 kHz in the 48 kHz family, whatever
//  its DSD rate (docs/dsd-to-pcm.md). The same DSD decodes to the same
//  samples in either. The facts are that PCM's. dsdSampleRate keeps the DSD
//  rate. A DSDIFF file (.dff) and an SACD image (.iso) decode the same way.
//
//  A file a remote transfer is still writing from byte 0
//  (CloudFileMaterializer's availabilityForURL:) is read from its part file
//  at its final size, and a read past the bytes written waits for them. A
//  wait ends in one of three ways: the bytes arrived; the transfer failed, a
//  read failure with its error; or it was interrupted, which is neither the
//  end nor a failure. Waits happen only on the reading thread, never the
//  render's. A handle that holdStream was sent is one of the transfer's
//  readers until its dealloc (CloudFileAvailability's addReader); one that
//  was not reads what the transfer writes and fails with it.
//
//  A file on a network mount reads ahead, when its opener can be
//  interrupted: a thread of the handle's own reads it into an availability
//  with no part file, and every read waits for its bytes there, as a
//  stream's does. The handle then holds no descriptor. A read the server
//  fails is retried until the handle goes. A dead server is then a wait,
//  never a failure. Its dealloc ends the thread once the thread's read
//  returns.
//

#import <AVFAudio/AVFAudio.h>
#import <AudioToolbox/AudioToolbox.h>

#import "ServedFileHandle.h"

NS_ASSUME_NONNULL_BEGIN

// An `interrupted` that answers YES: an open that must never wait for a
// file's bytes. It fails at once where it would wait, and never reads ahead.
// Compared by identity.
FOUNDATION_EXPORT BOOL (^const VibeNeverWaitsForAStream)(void);

@interface AudioFileHandle : NSObject <ServedFileHandle>

// Opens CoreAudio's parser alone, with no decoder: the one open every reader
// of CoreAudio's verdict on a file shares. The reading inits open it for
// every file the handle's own decoders do not take. So it refuses what
// playback refuses (a FLAC in Ogg dr_flac refused). The files they take never open it.
// Only `url` and `parser` answer.
// `interrupted`, held only while the open runs, is asked whenever one of its
// waits for a streaming file's bytes would block, and YES fails the open with
// an interruption. A caller ends a blocked open from another thread by making
// it answer YES, then waking the file's waiters
// ([[CloudFileMaterializer availabilityForURL:url] wakeWaiters]).
// Only an open with an `interrupted` block reads ahead. A nil block, or
// VibeNeverWaitsForAStream, reads a network file directly.
- (nullable instancetype)initParserForReading:(NSURL *)url
                                  interrupted:(nullable BOOL (^)(void))interrupted
                                        error:(NSError * _Nullable __autoreleasing * _Nullable)error NS_DESIGNATED_INITIALIZER;
- (nullable instancetype)initParserForReading:(NSURL *)url error:(NSError * _Nullable __autoreleasing * _Nullable)error;

// Opens for reading, decoding to float32 non-interleaved at the file's rate,
// channels and layout — AVAudioFile's standard processing format.
- (nullable instancetype)initForReading:(NSURL *)url error:(NSError * _Nullable __autoreleasing * _Nullable)error;

// Opens for reading, decoding to float32 at the file's rate, channels and
// layout, interleaved or not.
- (nullable instancetype)initForReading:(NSURL *)url
                            interleaved:(BOOL)interleaved
                                  error:(NSError * _Nullable __autoreleasing * _Nullable)error;
// The same, interruptible as initParserForReading:interrupted:error: is.
- (nullable instancetype)initForReading:(NSURL *)url
                            interleaved:(BOOL)interleaved
                            interrupted:(nullable BOOL (^)(void))interrupted
                                  error:(NSError * _Nullable __autoreleasing * _Nullable)error NS_DESIGNATED_INITIALIZER;
// Creates `url` (replacing any file there) as a `fileType` container holding
// `fileFormat` — PCM, or a codec with its rate, channels and, for FLAC, the
// source depth in its flags — encoded from buffers in `processingFormat`. The
// file is complete only once closeWithError: has returned YES.
- (nullable instancetype)initForWriting:(NSURL *)url
                               fileType:(AudioFileTypeID)fileType
                             fileFormat:(AVAudioFormat *)fileFormat
                       processingFormat:(AVAudioFormat *)processingFormat
                                  error:(NSError * _Nullable __autoreleasing * _Nullable)error NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

// "dr_mp3", "dr_flac", "dr_wav", "libvorbis", "libwavpack", "dsd" or "apple", for a
// debug report.
@property (nonatomic, readonly) NSString *decoderName;
// A hybrid WavPack file's correction file, when the open found one beside it
// that holds, and decodes lossless with it. Nil for every other open, a
// hybrid file played lossy included.
@property (nonatomic, readonly, nullable) NSURL *correctionFileURL;
// The native DSD rate of a file that holds DSD, in samples per channel per
// second. Zero for other files. fileFormat gives the decoded PCM rate.
// VibeDSD.h names a rate's multiple of DSD64.
@property (nonatomic, readonly) double dsdSampleRate;
// YES while reads deliver the DSD itself, as DoP (audio/AudioTypes/VibeDoP.h),
// and not PCM converted from it. NO at the open, and always for a file that
// holds no DSD.
//
// TRAP: setting it changes processingFormat, fileFormat, and length, and moves
// the cursor to the start. So nothing may be reading the handle, and a frame
// counted before means another time after.
@property (nonatomic) BOOL deliversDoP;

@property (nonatomic, readonly) NSURL *url;
// For property reads while the handle lives. NULL once one of the handle's
// own decoders has taken the file over, and for a writing handle.
@property (nonatomic, readonly, nullable) AudioFileID parser;
// On the opening thread: NO when the parser's kAudioFilePropertyInfoDictionary
// must not be read, for a CAF whose info chunk is absent, runs past the file
// or declares more entries than it can hold. YES for every other container.
// It reads as the parser does, so it may wait for a streaming file's bytes.
@property (nonatomic, readonly) BOOL infoDictionaryReadable;
// The file's own format: codec, native rate, channels, and for PCM the depth.
@property (nonatomic, readonly) AVAudioFormat *fileFormat;
// The source representation used to choose and check a device's precision.
// A float APE carries float PCM, which its compressed format cannot express.
@property (nonatomic, readonly) AVAudioFormat *sourceFormatForOutput;
// What reads deliver.
@property (nonatomic, readonly) AVAudioFormat *processingFormat;
// Logical decoded frames, encoder priming and padding excluded.
@property (nonatomic, readonly) AVAudioFramePosition length;
// The frames the decode drops before logical frame 0: the encoder's priming,
// as the file states it, and an MPEG decoder's delay of 529 frames for Layer
// III and 241 for Layers I and II. A decoder that keeps every frame it makes
// puts frame 0 this many frames in. For CoreAudio's decode it is the packet
// table's priming. 0 for a coding with none, such as PCM or FLAC, and for a
// file that states none.
@property (nonatomic, readonly) AVAudioFramePosition leadingFrames;
// An MPEG file's header frame: a Xing, Info, or VBRI frame before the audio,
// which holds none. Its length in frames, or 0 when the stream has none. A
// decoder that took it for audio would put that much silence first.
@property (nonatomic, readonly) AVAudioFrameCount headerFrameLength;
// The encoder that the LAME tag in a Xing or Info frame names, such as
// "LAME3.99r" or "Lavc59.18", when the tag's CRC holds. Nil without a tag,
// and for a tag whose CRC fails. The decode uses the tag's priming either way.
@property (nonatomic, readonly, nullable) NSString *headerFrameEncoder;
// Any thread: YES while length is a guess, a streaming MP3's with no VBR
// header, or one read ahead from a network mount, constant rate or not, until
// the decode settles it: at the first read once the rest of the file is here,
// or where the reads reach the stream's end, whichever is first; or
// awaitExactLength: does. A guessed length is
// kept ahead of the cursor, a seek's included, so the reads run to the
// stream's true end, short or long of it, and grows as they pass it.
@property (nonatomic, readonly) BOOL lengthIsEstimated;
// Any thread: length and lengthIsEstimated as one consistent pair, for a
// reader that needs both. The flag is read first, so NO pairs with the settled
// length; read the other way, a settle between the two showed a short
// estimate as exact.
- (AVAudioFramePosition)lengthEstimated:(BOOL *)estimated;
// On the reading thread: an estimated length made exact, waiting for the
// rest of the file, interruptibly as any read does, and counting its
// frames. YES once exact, at once for a length that is; NO for an interruption
// or a transfer or packet-count failure. What a decode sized by a guess (the waveform
// loader's) checks before calling itself complete.
- (BOOL)awaitExactLength:(NSError * _Nullable __autoreleasing * _Nullable)error;
// Logical file frames. A refused seek leaves the cursor at the decoder's
// reported position; callers must stop that operation rather than assume it moved.
@property (nonatomic, readonly) AVAudioFramePosition framePosition;
- (BOOL)seekToFrame:(AVAudioFramePosition)frame error:(NSError * _Nullable * _Nullable)error;

// Reads up to `frameCount` frames (at most the buffer's capacity) at the
// cursor into `buffer`, whose format must be processingFormat, and sets its
// frameLength. Fewer frames than asked means the file ended: the read loops
// until the count is met or the decoder produces nothing. YES with zero frames
// is the end; NO is a decode or I/O failure with `error` set, or an
// interruption (+isInterruption:).
- (BOOL)readIntoBuffer:(AVAudioPCMBuffer *)buffer
            frameCount:(AVAudioFrameCount)frameCount
                 error:(NSError * _Nullable __autoreleasing * _Nullable)error;
// readIntoBuffer:frameCount:error: for the buffer's whole capacity.
- (BOOL)readIntoBuffer:(AVAudioPCMBuffer *)buffer error:(NSError * _Nullable __autoreleasing * _Nullable)error;

// A handle's waits, from any thread: interruptReads ends every wait for bytes
// in flight and to come, though not a read the bytes already here serve. The
// read or seek it ends answers NO with an interruption, the cursor is
// undefined, and reads answer the same until a seek after allowReads, which
// is called once that operation has returned. A read-ahead fetches only what
// a wait asks for in between. A whole file never waits.
- (void)interruptReads;
- (void)allowReads;
// YES for the error an interrupted read, seek or open answers.
+ (BOOL)isInterruption:(nullable NSError *)error;
// YES while the handle's reads wait for bytes a writer fetches: a stream's
// transfer or its own read-ahead. Fixed once open.
@property (nonatomic, readonly) BOOL waitsForBytes;
// Any thread, lock-free: YES while a read is blocked waiting for bytes, never
// for bytes already here.
@property (atomic, readonly) BOOL waitingForBytes;
// What the handle's writer has fetched so far. It only grows. It is the
// transfer's progress or the read-ahead's, and the size of a whole file. Any
// thread.
@property (nonatomic, readonly) uint64_t bytesWritten;
// Once, on the opening thread before the handle is shared: makes it one of
// its transfer's readers until dealloc, which keeps the transfer from being
// abandoned. The coordinator sends it to every handle it serves; the waveform
// loader's never is, so a waveform rides the play's stream and never holds it.
// A read-ahead fetches about 30 s of the file ahead instead
// (VibeReadAheadSpanBytes), or the whole file up to 64 MB while its length is
// an estimate. It fetches ahead only while the plays' read-aheads
// sized before it are idle (VibeNetworkReadAheadSizePlay). A whole file
// ignores it.
- (void)holdStream;

// Writing only: appends the buffer's frameLength frames, whose format must be
// processingFormat, and advances length by them.
- (BOOL)writeFromBuffer:(AVAudioPCMBuffer *)buffer error:(NSError * _Nullable __autoreleasing * _Nullable)error;
// Writing only: flushes the last packet and finishes the container; the
// status the encoder's end returns. Idempotent; dealloc closes silently.
- (BOOL)closeWithError:(NSError * _Nullable __autoreleasing * _Nullable)error;

@end

@interface AudioFileHandle (DSDSplice)

// First PCM frame whose filter needs bits past EOF. Returns -1 for a
// non-DSD file or a playback window that ends inside the file.
- (AVAudioFramePosition)dsdSpliceFrameBeforeEnd:(AVAudioFramePosition)end;

// On the single queue that owns both readers, before reading the last filter
// window. The files must have the same channel order. On success the
// successor is positioned at zero with its lead ready.
// An ordinary seek clears both edges.
- (BOOL)prepareDSDSpliceToFile:(AudioFileHandle *)next;

@end

@interface AudioFileHandle (WavPackCorrection)

// The correction file a hybrid WavPack file at `url` would decode with, by
// the same search a play makes (this piece's AGENTS.md, "A hybrid WavPack
// file"): the first spelling beside it that is a regular file of some bytes
// on this device, and no transfer is writing. Nil when there is none. One
// stat a spelling, and no read, so an indexer asks it of a hybrid file
// cheaply. Blocking. It does not check that the file matches: a play does
// that, and falls back to the lossy half.
+ (nullable NSURL *)correctionFileForWavPack:(NSURL *)url;

@end

NS_ASSUME_NONNULL_END
