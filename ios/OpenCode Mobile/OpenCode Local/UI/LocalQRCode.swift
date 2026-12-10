import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

/// A QR code for the pairing payload, drawn from the app's own colours.
///
/// The code carries the same JSON the opencode mobile app's scanner expects, so scanning it in that
/// app fills in the local machine's address and password without typing either. Rendered as an
/// image rather than a view so it can be saved or shared like any other picture.
enum LocalQRCode {
    static func image(for payload: String, scale: CGFloat = 10) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        // Medium correction: the code is shown on a phone screen and scanned by another phone close
        // to it, so a little resilience to glare is worth the extra modules.
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    /// The payload for a machine, as JSON: the addresses, the username and the password.
    static func payload(baseURL: String, username: String, password: String) -> String {
        let object: [String: Any] = [
            "urls": [baseURL],
            "username": username,
            "password": password,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }
}
