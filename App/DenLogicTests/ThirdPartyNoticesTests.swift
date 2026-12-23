import Foundation
import Testing
@testable import Den

struct ThirdPartyNoticesTests {
    @Test("every listed component's licence text ships in the app bundle")
    func everyNoticeIsBundled() {
        for notice in ThirdPartyNotice.all {
            let text = notice.text ?? ""
            #expect(text.count > 500, "\(notice.file).txt is missing or empty")
            #expect(notice.paragraphs.count > 1, "\(notice.file).txt did not split into paragraphs")
        }
    }

    @Test("the LGPL components carry the licence texts their licences require")
    func lgplTextsAreComplete() throws {
        let ffmpeg = try #require(ThirdPartyNotice.all.first { $0.file == "ffmpeg" }?.text)
        #expect(ffmpeg.contains("GNU LESSER GENERAL PUBLIC LICENSE") && ffmpeg.contains("Version 2.1"))
        let aether = try #require(ThirdPartyNotice.all.first { $0.file == "aetherengine" }?.text)
        #expect(aether.contains("APP STORE / DRM EXCEPTION"))
        #expect(aether.contains("GNU LESSER GENERAL PUBLIC LICENSE") && aether.contains("GNU GENERAL PUBLIC LICENSE"))
    }
}
