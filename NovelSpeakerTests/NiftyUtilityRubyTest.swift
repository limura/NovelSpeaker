//
//  NiftyUtilityRubyTest.swift
//  NovelSpeakerTests
//
//  ルビタグ(<ruby>...</ruby>)を「|ベース(ルビ)」形式へ変換する
//  ConvertRubyTagToVerticalBarRubyText の回帰テスト。
//

import XCTest
@testable import NovelSpeaker

class NiftyUtilityRubyTest: XCTestCase {

    // <rb>/<rt>/<rp> を含む一般的なルビ。最後の <rt> の後ろに残る閉じ側の <rp>）</rp> の
    // 中身「）」が本文に残ってしまわない事を確認する(残っていたのが今回の不具合)。
    func testRubyWithRbAndRpTags() {
        let input = "<ruby><rb>親譲</rb><rp>（</rp><rt>おやゆず</rt><rp>）</rp></ruby>りの"
        let result = NiftyUtility.ConvertRubyTagToVerticalBarRubyText(htmlString: input)
        XCTAssertEqual(result, "|親譲(おやゆず)りの")
    }

    // 連続した rb/rt/rp(1文字ずつ傍点のように振る)でも、末尾に余分な「)」が残らない事。
    func testRubyWithMultipleRbRpSequences() {
        let input = "<ruby><rb>赤</rb><rp>(</rp><rt>・</rt><rp>)</rp><rb>い</rb><rp>(</rp><rt>・</rt><rp>)</rp></ruby>"
        let result = NiftyUtility.ConvertRubyTagToVerticalBarRubyText(htmlString: input)
        XCTAssertEqual(result, "|赤(・)|い(・)")
    }

    // rp を含まない単純なルビは従来通り変換される事(回帰防止)。
    func testRubyWithoutRpTags() {
        let input = "<ruby>漢字<rt>かんじ</rt></ruby>"
        let result = NiftyUtility.ConvertRubyTagToVerticalBarRubyText(htmlString: input)
        XCTAssertEqual(result, "|漢字(かんじ)")
    }
}

final class AppStoreVersionLookupTest: XCTestCase {
    private func fixture(version: String = "2.15.0", minimum: String = "16.0",
                         id: Int = 914344185, bundle: String = "com.limuraproducts.novelspeaker") -> Data {
        Data("""
        {"resultCount":1,"results":[{"trackId":\(id),"bundleId":"\(bundle)","version":"\(version)","minimumOsVersion":"\(minimum)"}]}
        """.utf8)
    }

    func testOnlyNewerSupportedStoreVersionRecommendsUpdate() throws {
        let listing = try XCTUnwrap(AppStoreVersionLookup.decode(fixture(version: "2.10.0")))
        XCTAssertTrue(AppStoreVersionLookup.shouldOfferUpdate(listing, installed: "2.9.9", operatingSystem: "16.0"))
        XCTAssertFalse(AppStoreVersionLookup.shouldOfferUpdate(listing, installed: "2.10", operatingSystem: "16.0"))
        XCTAssertFalse(AppStoreVersionLookup.shouldOfferUpdate(listing, installed: "2.10.1", operatingSystem: "16.0"))
        XCTAssertFalse(AppStoreVersionLookup.shouldOfferUpdate(listing, installed: "2.9.9", operatingSystem: "15.7"))
        XCTAssertFalse(AppStoreVersionLookup.shouldOfferUpdate(listing, installed: "2.9 beta", operatingSystem: "16.0"))
    }

    func testLookupRejectsMissingWrongAndInvalidRecords() {
        XCTAssertNil(AppStoreVersionLookup.decode(Data(#"{"resultCount":0,"results":[]}"#.utf8)))
        XCTAssertNil(AppStoreVersionLookup.decode(fixture(id: 1)))
        XCTAssertNil(AppStoreVersionLookup.decode(fixture(bundle: "another.app")))
        XCTAssertNil(AppStoreVersionLookup.decode(fixture(version: "2..15")))
        XCTAssertNil(AppStoreVersionLookup.decode(fixture(minimum: "invalid")))
        XCTAssertNil(AppStoreVersionLookup.decode(Data("<html>Unavailable</html>".utf8)))
    }

    func testLookupUsesActualStorefrontAndDoesNotGuessUnknownRegion() {
        XCTAssertEqual(AppStoreVersionLookup.countryCode("JPN"), "jp")
        XCTAssertEqual(AppStoreVersionLookup.countryCode("USA"), "us")
        XCTAssertEqual(AppStoreVersionLookup.countryCode("CHN"), "cn")
        XCTAssertEqual(AppStoreVersionLookup.countryCode("GBR"), "gb")
        XCTAssertNil(AppStoreVersionLookup.countryCode("ZZZ"))
        XCTAssertNil(AppStoreVersionLookup.countryCode("JP"))
    }
}
