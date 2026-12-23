import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

/// A QR code for a short string (EPIC-companion-phone) — the "Link your phone" screen encodes the
/// companion page URL so the phone opens it (code prefilled) with a single scan. One reusable
/// component per CLAUDE.md; renders crisply (no interpolation) on a white tile for contrast.
struct QRCodeView: View {
    private let image: UIImage?
    private let size: CGFloat

    init(_ string: String, size: CGFloat = 320) {
        self.size = size
        self.image = Self.render(string)
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(16)
                    .background(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
            } else {
                RoundedRectangle(cornerRadius: 20).fill(.quaternary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)   // the code text next to it carries the a11y payload
    }

    private static func render(_ string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        // Scale up the (small) generated bitmap so it's sharp on the 4K TV.
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        guard let cgImage = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
