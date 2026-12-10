import CoreGraphics
import CoreText
import Foundation
import Vision

/// Screens of real text rendered with CoreText at 1x (one pixel per point), the way capture stores them, and
/// Vision OCR configured like production (`.accurate`, no language correction).
enum TextScreenRenderer {
    struct Screen {
        let bgra: Data
        let width: Int
        let height: Int
        var bytesPerRow: Int { width * 4 }
    }

    private static let vocabulary = [
        "retrace", "capture", "segment", "invoice", "quarterly", "revenue", "deploy", "staging", "branch",
        "merge", "request", "review", "latency", "throughput", "kernel", "buffer", "pixel", "display", "window",
        "screenshot", "keyboard", "terminal", "compile", "warning", "error", "database", "schema", "migration",
        "vector", "search", "timeline", "calendar", "meeting", "agenda", "budget", "forecast", "contract",
        "customer", "support", "ticket", "priority", "release", "version", "feature", "settings", "privacy",
        "storage", "archive", "network", "server", "client", "session", "token", "password", "account",
        "profile", "message", "channel", "thread", "comment", "document", "spreadsheet", "presentation",
        "summary", "analysis", "report", "metric", "dashboard", "chart", "export", "import", "upload",
    ]

    /// A deterministic pseudo-random line of words, identifiers and numbers.
    static func line(seed: UInt64, index: Int) -> String {
        var state = seed &* 6364136223846793005 &+ UInt64(index) &* 1442695040888963407
        func next() -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int(truncatingIfNeeded: state >> 33)
        }
        var words: [String] = []
        for position in 0..<(6 + next() % 5) {
            switch next() % 7 {
            case 0: words.append(String(1_000 + next() % 90_000))
            case 1 where position > 0: words.append("\(vocabulary[next() % vocabulary.count])_\(next() % 100)")
            default: words.append(vocabulary[next() % vocabulary.count])
            }
        }
        return words.joined(separator: " ")
    }

    /// Text lines on a light window background, 1x.
    static func render(lines: [String], width: Int, height: Int, fontSize: CGFloat = 14, title: String? = nil) -> Screen {
        var data = Data(count: width * height * 4)
        data.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return }
            context.setFillColor(CGColor(red: 0.96, green: 0.96, blue: 0.97, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            // A title bar and a sidebar, like an app window.
            context.setFillColor(CGColor(red: 0.88, green: 0.89, blue: 0.91, alpha: 1))
            context.fill(CGRect(x: 0, y: height - 28, width: width, height: 28))
            context.fill(CGRect(x: 0, y: 0, width: 180, height: height - 28))
            context.setShouldAntialias(true)
            context.setShouldSmoothFonts(false)

            let font = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1),
            ]
            func draw(_ text: String, x: CGFloat, y: CGFloat) {
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
                context.textPosition = CGPoint(x: x, y: y)
                CTLineDraw(line, context)
            }
            if let title { draw(title, x: 200, y: CGFloat(height - 20)) }
            let lineHeight = fontSize * 1.45
            var y = CGFloat(height) - 28 - lineHeight - 8
            for text in lines {
                guard y > 10 else { break }
                draw(text, x: 200, y: y)
                y -= lineHeight
            }
        }
        return Screen(bgra: data, width: width, height: height)
    }

    static func image(_ screen: Screen) -> CGImage? {
        guard let provider = CGDataProvider(data: screen.bgra as CFData) else { return nil }
        return CGImage(
            width: screen.width,
            height: screen.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: screen.bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    /// Recognized words, lowercased, split on anything but letters, digits and underscores.
    static func recognizeTokens(in image: CGImage) throws -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        return tokens(in: text)
    }

    static func tokens(in text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_")).inverted)
            .filter { $0.count >= 2 }
    }

    /// How many `reference` tokens (as a multiset) are also found in `candidate`.
    static func keptCount(reference: [String], candidate: [String]) -> Int {
        var remaining: [String: Int] = [:]
        for token in candidate { remaining[token, default: 0] += 1 }
        var kept = 0
        for token in reference where (remaining[token] ?? 0) > 0 {
            remaining[token]! -= 1
            kept += 1
        }
        return kept
    }

    /// Share of `reference` tokens (as a multiset) also found in `candidate`.
    static func preservation(reference: [String], candidate: [String]) -> Double {
        guard !reference.isEmpty else { return 1 }
        return Double(keptCount(reference: reference, candidate: candidate)) / Double(reference.count)
    }
}
