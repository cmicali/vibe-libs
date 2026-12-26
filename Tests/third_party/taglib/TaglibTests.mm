//
//  TaglibTests.mm
//
//  The vendored TagLib subset builds and links on its own: a FLAC picture
//  block renders and parses back, and a string converts its case.
//

#import <XCTest/XCTest.h>

#include <flacpicture.h>
#include <tstring.h>
#include <tbytevectorstream.h>

@interface TaglibTests : XCTestCase
@end

@implementation TaglibTests

- (void)testSupplementaryCharactersSurviveTheUTF16RoundTrip {
    const std::string text = "水🎧";
    const TagLib::String value(text, TagLib::String::UTF8);
    XCTAssertTrue(value.to8Bit(true) == text);
}

- (void)testFLACPictureRoundTrips {
    TagLib::FLAC::Picture picture;
    picture.setMimeType("image/png");
    picture.setType(TagLib::FLAC::Picture::FrontCover);
    picture.setData(TagLib::ByteVector("\x89PNG", 4));
    TagLib::FLAC::Picture parsed(picture.render());
    XCTAssertTrue(parsed.mimeType() == "image/png");
    XCTAssertEqual(parsed.type(), TagLib::FLAC::Picture::FrontCover);
    XCTAssertEqual(parsed.data().size(), 4u);
}

- (void)testSliceStopsAtItsSource {
    const TagLib::ByteVector data("0123456789", 10);
    const TagLib::ByteVector slice(data, 3, 4);
    XCTAssertTrue(TagLib::ByteVector(slice, 3, 5) == "6");
    XCTAssertTrue(TagLib::ByteVector(slice, 9, 2).isEmpty());
    XCTAssertTrue(TagLib::ByteVector() == TagLib::ByteVector());
}

- (void)testInvalidReplacementLeavesTheStreamAlone {
    TagLib::ByteVectorStream stream(TagLib::ByteVector("audio", 5));
    stream.insert(TagLib::ByteVector("tags", 4), 3, 4);
    stream.seek(0);
    XCTAssertTrue(stream.readBlock(5) == "audio");
}

- (void)testStringConvertsCase {
    XCTAssertTrue(TagLib::String("Vibe").upper() == "VIBE");
}

@end
