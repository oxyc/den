import AVFoundation
import AVKit
import DenKit
import UIKit

/// Where a display-criteria preset is written: the window's `AVDisplayManager`, or a fake in the tests.
@MainActor
protocol PresetDisplay: AnyObject {
    /// tvOS's single Match Content switch (dynamic range and frame rate share it). Off, a write is a no-op.
    var matchingEnabled: Bool { get }
    /// Write the criteria for `preset`, or clear them for nil. False when there is no window to write to.
    func write(_ preset: DisplayCriteriaPreset?) -> Bool
}

/// The criteria Den writes at Play (`DisplayCriteriaPreset`), and who is responsible for clearing them.
///
/// One for the app, because the display is one: a preset written for the next episode must not be cleared by
/// the watcher of the episode that just closed. Each write gets a token, and only the latest token's owner may
/// clear it. Once the engine has written its own criteria the token is handed over and Den never touches the
/// display again for it — the engine's `stop()` resets what it wrote, as it always has.
@MainActor
final class DisplayCriteriaPresetter {
    static let shared = DisplayCriteriaPresetter(display: WindowPresetDisplay())

    private let display: any PresetDisplay
    /// The token of the preset Den is still responsible for, nil when there is none.
    private(set) var outstanding: Int?
    private var lastToken = 0

    init(display: any PresetDisplay) {
        self.display = display
    }

    var matchingEnabled: Bool { display.matchingEnabled }

    /// Write `preset`, returning the token that owns it, or nil when nothing was written.
    func preset(_ preset: DisplayCriteriaPreset) -> Int? {
        guard display.write(preset) else { return nil }
        lastToken += 1
        outstanding = lastToken
        return lastToken
    }

    /// The engine wrote its own criteria over the preset; clearing them is now its job.
    func handOver(_ token: Int) {
        if outstanding == token { outstanding = nil }
    }

    /// Clear the preset, unless a later one replaced it or the engine took it over. True when it cleared.
    @discardableResult
    func release(_ token: Int) -> Bool {
        guard outstanding == token else { return false }
        outstanding = nil
        _ = display.write(nil)
        return true
    }
}

/// The real display. The window is found the way AetherEngine's `DisplayCriteriaController.resolveWindow`
/// finds it, so both write to the same `AVDisplayManager`; the criteria are built as its `apply` builds them.
@MainActor
final class WindowPresetDisplay: PresetDisplay {
    private var manager: AVDisplayManager? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first?.avDisplayManager
    }

    var matchingEnabled: Bool { manager?.isDisplayCriteriaMatchingEnabled ?? false }

    func write(_ preset: DisplayCriteriaPreset?) -> Bool {
        guard let manager else { return false }
        guard let preset else {
            manager.preferredDisplayCriteria = nil
            return true
        }
        guard let criteria = Self.criteria(for: preset) else { return false }
        manager.preferredDisplayCriteria = criteria
        return true
    }

    /// A 3840×2160 format description of the preset's codec with BT.2020 colour extensions, at its rate.
    static func criteria(for preset: DisplayCriteriaPreset) -> AVDisplayCriteria? {
        let codec: CMVideoCodecType = preset.range == .dolbyVision ? 0x6476_6831 /* dvh1 */ : kCMVideoCodecType_HEVC
        let transfer = preset.range == .hlg
            ? kCVImageBufferTransferFunction_ITU_R_2100_HLG : kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        let extensions: NSDictionary = [
            kCMFormatDescriptionExtension_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_2020,
            kCMFormatDescriptionExtension_TransferFunction: transfer,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_2020,
        ]
        var description: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: codec, width: 3840, height: 2160,
                                       extensions: extensions, formatDescriptionOut: &description)
        guard let description else { return nil }
        return AVDisplayCriteria(refreshRate: Float(preset.frameRate), formatDescription: description)
    }
}
