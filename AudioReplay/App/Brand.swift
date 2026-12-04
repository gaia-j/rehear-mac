import SwiftUI

/// rehear. visual identity: monochrome monogram R, #141414 / #F5F5F2.
enum Brand {
    static let name = "rehear."
    static let tagline = "Hear what just happened."
    static let ink = Color(red: 0x14 / 255, green: 0x14 / 255, blue: 0x14 / 255)
    static let paper = Color(red: 0xF5 / 255, green: 0xF5 / 255, blue: 0xF2 / 255)

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }
}
