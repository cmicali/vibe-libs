//
//  VibeTagLyrics.mm
//  vibe-libs
//

#import "VibeTagLyrics.h"

#import "TagLibAudioFile.h"
#import "VibeMacros.h"

#include <id3v2tag.h>
#include <synchronizedlyricsframe.h>
#include <unsynchronizedlyricsframe.h>

namespace {

using TagLib::ID3v2::SynchronizedLyricsFrame;
using TagLib::ID3v2::UnsynchronizedLyricsFrame;

void Add(NSMutableArray<NSData *> *found, const TagLib::ByteVector &bytes, NSUInteger maxBytes) {
    if (!bytes.isEmpty() && bytes.size() <= maxBytes) {
        NSData *data = [NSData dataWithBytes:bytes.data() length:bytes.size()];
        // LYRICS answers the USLT frames again, and a TXXX of that name.
        if (![found containsObject:data]) [found addObject:data];
    }
}

void Add(NSMutableArray<NSData *> *found, const TagLib::String &text, TagLib::String::Type encoding,
         NSUInteger maxBytes) {
    if (!text.stripWhiteSpace().isEmpty()) {
        Add(found, text.data(encoding == TagLib::String::Latin1 ? TagLib::String::Latin1 : TagLib::String::UTF8),
            maxBytes);
    }
}

void AppendTime(TagLib::ByteVector &out, char open, unsigned int milliseconds, char close) {
    char time[32];
    snprintf(time, sizeof time, "%c%02u:%02u.%03u%c", open, milliseconds / 60000, milliseconds / 1000 % 60,
             milliseconds % 1000, close);
    out.append(TagLib::ByteVector(time));
}

// The frame as LRC. Its entries are syllables, with a line break where a line
// starts or ends. A frame with no line break has a line in each entry.
TagLib::ByteVector LRCOfFrame(const SynchronizedLyricsFrame *frame, NSUInteger maxBytes) {
    const TagLib::String::Type encoding =
        frame->textEncoding() == TagLib::String::Latin1 ? TagLib::String::Latin1 : TagLib::String::UTF8;
    const SynchronizedLyricsFrame::SynchedTextList entries = frame->synchedText();
    bool syllables = false;
    for (const auto &entry : entries) {
        syllables = syllables || entry.text.find("\n") >= 0 || entry.text.find("\r") >= 0;
    }
    TagLib::ByteVector out;
    bool lineOpen = false, hasText = false;
    for (const auto &entry : entries) {
        if (out.size() > maxBytes) {
            return TagLib::ByteVector();
        }
        // The part before a break ends the open line, and the part after the
        // last one starts another, at the same time.
        TagLib::ByteVector part;
        const TagLib::ByteVector text = entry.text.data(encoding);
        const auto write = [&] {
            if (!lineOpen) {
                AppendTime(out, '[', entry.time, ']');
                lineOpen = true;
            }
            if (syllables) AppendTime(out, '<', entry.time, '>');
            out.append(part);
            hasText = hasText || !part.isEmpty();
            part.clear();
        };
        for (char c : text) {
            if (c != '\n' && c != '\r') {
                part.append(c);
                continue;
            }
            // A break before any text closes the line before, at this time.
            if (!part.isEmpty() || (syllables && lineOpen)) write();
            if (lineOpen) out.append('\n');
            lineOpen = false;
        }
        if (!part.isEmpty() || !syllables || (text.isEmpty() && lineOpen)) write();
        if (!syllables) {
            out.append('\n');
            lineOpen = false;
        }
    }
    return hasText ? out : TagLib::ByteVector();
}

} // namespace

NSArray<NSData *> *VibeTagLibReadLyrics(NSString *path, NSUInteger maxBytes) {
    try {
        TagLibAudioFile fileRef(path.fileSystemRepresentation, false);
        if (fileRef.isNull()) {
            return nil;
        }
        NSMutableArray<NSData *> *found = [NSMutableArray array];
        TagLib::ID3v2::Tag *id3 = VibeID3v2TagOfFile(fileRef.file());
        if (id3) {
            for (TagLib::ID3v2::Frame *frame : id3->frameList("SYLT")) {
                const auto *lyrics = dynamic_cast<SynchronizedLyricsFrame *>(frame);
                if (lyrics && lyrics->timestampFormat() == SynchronizedLyricsFrame::AbsoluteMilliseconds
                    && lyrics->type() <= SynchronizedLyricsFrame::TextTranscription) {
                    Add(found, LRCOfFrame(lyrics, maxBytes), maxBytes);
                }
            }
        }
        // USLT's frames come before LYRICS, for the encoding a property loses.
        const TagLib::PropertyMap properties = fileRef.file()->properties();
        const auto addKey = [&](const char *name) {
            for (const auto &[key, values] : properties) {
                const TagLib::String upper = key.upper();
                if (upper != name && !upper.startsWith(TagLib::String(name) + ":")) continue;
                for (const TagLib::String &value : values) Add(found, value, TagLib::String::UTF8, maxBytes);
            }
        };
        addKey("SYNCEDLYRICS");
        if (id3) {
            for (TagLib::ID3v2::Frame *frame : id3->frameList("USLT")) {
                if (const auto *lyrics = dynamic_cast<UnsynchronizedLyricsFrame *>(frame)) {
                    Add(found, lyrics->text(), lyrics->textEncoding(), maxBytes);
                }
            }
        }
        addKey("LYRICS");
        addKey("UNSYNCEDLYRICS");
        addKey("UNSYNCED LYRICS");
        return found;
    }
    catch (const std::exception &e) {
        LogError(@"TagLib lyrics read failed for %@: %s", path, e.what());
    }
    catch (...) {
        LogError(@"TagLib lyrics read failed for %@", path);
    }
    return nil;
}
