import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins

enum QRCode {
    /// A crisp QR code for `text`: each module is scaled by an integer factor with nearest-neighbor
    /// sampling (no smoothing), so it scans at any display size when shown with `.interpolation(.none)`.
    static func image(for text: String, moduleScale: CGFloat = 8) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.samplingNearest()
            .transformed(by: CGAffineTransform(scaleX: moduleScale, y: moduleScale))
        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}
