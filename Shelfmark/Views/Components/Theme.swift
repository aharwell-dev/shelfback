import SwiftUI

/// Shelfmark's graphic language: near-black ground, a single signal orange for "here it is",
/// heavy condensed headings, and monospaced shelf addresses and call numbers.
enum Theme {
    static let ground = Color(red: 0.055, green: 0.055, blue: 0.063)
    static let panel = Color(red: 0.11, green: 0.11, blue: 0.125)
    static let panelRaised = Color(red: 0.16, green: 0.16, blue: 0.18)
    static let line = Color.white.opacity(0.12)
    static let signal = Color(red: 1.0, green: 0.353, blue: 0.122)     // #FF5A1F
    static let signalSoft = signal.opacity(0.18)
    static let ink = Color.white
    static let inkMuted = Color.white.opacity(0.6)
    static let wood = Color(red: 0.23, green: 0.20, blue: 0.17)

    static func display(_ size: CGFloat) -> Font { .system(size: size, weight: .black, design: .default).width(.condensed) }
    static func mono(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font { .system(size: size, weight: weight, design: .monospaced) }
}

extension Color {
    init(hex: String, fallback: Color = .gray) {
        if let ui = UIColor(hex: hex) { self.init(uiColor: ui) } else { self = fallback }
    }

    /// Black or white, whichever reads better on this color.
    static func readable(onHex hex: String) -> Color {
        guard let ui = UIColor(hex: hex) else { return .white }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (0.299 * r + 0.587 * g + 0.114 * b) > 0.6 ? .black : .white
    }
}

/// The shelf address rendered as a bold tag: [B | 3 | 07].
struct AddressBadge: View {
    let address: String
    var large = false

    var body: some View {
        if !address.contains("-") {
            // Not an address: a book that isn't on a shelf.
            Text(address)
                .font(Theme.mono(large ? 16 : 11, weight: .bold))
                .padding(.horizontal, large ? 9 : 5)
                .padding(.vertical, large ? 8 : 4)
                .background(Theme.panelRaised, in: RoundedRectangle(cornerRadius: large ? 8 : 5))
                .foregroundStyle(Theme.inkMuted)
                .fixedSize()
        } else {
            badge
        }
    }

    private var badge: some View {
        let parts = address.split(separator: "-").map(String.init)
        // The bookcase's own code (room, cluster, case) is everything before shelf and book.
        let caseParts = max(parts.count - 2, 1)
        return HStack(spacing: 0) {
            ForEach(Array(parts.enumerated()), id: \.offset) { i, p in
                Text(p)
                    .font(Theme.mono(large ? 22 : 13, weight: .bold))
                    .padding(.horizontal, large ? 9 : 5)
                    .padding(.vertical, large ? 8 : 4)
                    .background(i < caseParts ? Theme.signal : Theme.panelRaised)
                    .foregroundStyle(i < caseParts ? Color.black : Theme.ink)
                if i < parts.count - 1 {
                    // A hairline inside the bookcase code, a full gap before shelf and book.
                    Rectangle().fill(i < caseParts - 1 ? Color.black.opacity(0.25) : Theme.ground).frame(width: i < caseParts - 1 ? 1 : 2)
                }
            }
        }
        .fixedSize()
        .clipShape(RoundedRectangle(cornerRadius: large ? 8 : 5))
        .accessibilityLabel("Shelf address \(address)")
    }
}

/// A book spine drawn in the color measured from the photograph, with the title (and,
/// when there is room, the author's surname) set along the spine, reading top to bottom
/// as on American and British bindings. Text is truncated to fit.
struct SpineSwatch: View {
    let colorHex: String
    let accentHex: String
    var title: String = ""
    var author: String = ""
    var width: CGFloat = 26
    var height: CGFloat = 96
    /// Smallest type size to draw. Overview drawings pass a small value so every spine keeps
    /// its title even when tiny; the default hides text that would be too small to read.
    var minFont: CGFloat = 5

    var body: some View {
        let base = Color(hex: colorHex, fallback: Theme.panelRaised)
        let ink = Color.spineInk(colorHex: colorHex, accentHex: accentHex)
        let natural = min(width * 0.5, 13, height * 0.1)
        let fontSize = natural >= minFont ? natural : min(minFont, width * 0.9)
        let showTitle = !title.isEmpty && fontSize >= 2.5 && (minFont < 5 || (width >= 9 && natural >= 5))
        RoundedRectangle(cornerRadius: 2)
            .fill(base)
            // Gentle rounding of the spine; the color itself stays as measured.
            .overlay(LinearGradient(colors: [.white.opacity(0.10), .clear, .black.opacity(0.18)],
                                    startPoint: .leading, endPoint: .trailing))
            .overlay {
                if showTitle && Self.isUpright(title) {
                    // Chinese, Japanese and Korean titles stand upright, one character under the next,
                    // as they are printed on the spine.
                    let size = min(width * 0.62, 13)
                    let fits = max(Int(height * 0.92 / (size * 1.08)), 1)
                    VStack(spacing: size * 0.08) {
                        ForEach(Array(title.prefix(fits).enumerated()), id: \.offset) { _, ch in
                            Text(String(ch)).font(.system(size: size, weight: .bold))
                        }
                    }
                    .foregroundStyle(ink)
                    .frame(width: width, height: height)
                } else if showTitle {
                    HStack(spacing: 4) {
                        Text(title)
                            .font(.system(size: fontSize, weight: .bold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 2)
                        if !author.isEmpty && height >= 70 && natural >= 5 {
                            Text(author)
                                .font(.system(size: fontSize * 0.8, weight: .medium))
                                .lineLimit(1)
                                .layoutPriority(-1)
                        }
                    }
                    .foregroundStyle(ink)
                    .padding(.horizontal, max(height * 0.06, 3))
                    .frame(width: height, height: width)
                    .rotationEffect(.degrees(90))
                    .frame(width: width, height: height)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 2))
            .frame(width: width, height: height)
            .shadow(color: .black.opacity(0.4), radius: 1, x: 1, y: 0)
    }

    /// True when the title is mostly CJK characters (Han, kana, Hangul).
    static func isUpright(_ s: String) -> Bool {
        let scalars = s.unicodeScalars.filter { !$0.properties.isWhitespace }
        guard !scalars.isEmpty else { return false }
        let cjk = scalars.filter { v in
            switch v.value {
            case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x2FA1F: return true
            default: return false
            }
        }.count
        return cjk * 2 > scalars.count
    }
}

/// Something other than a book drawn on a shelf in the same manner as a spine: its measured
/// color, the same shading and shadow, rounded for rounded things, named when there is room.
struct ObjectSwatch: View {
    let colorHex: String
    var label: String = ""
    var round = false
    var width: CGFloat = 40
    var height: CGFloat = 60

    var body: some View {
        let base = Color(hex: colorHex, fallback: Theme.panelRaised)
        let radius = round ? min(width, height) * 0.4 : 2
        let fontSize = min(11, height * 0.22, width * 0.22)
        RoundedRectangle(cornerRadius: radius)
            .fill(base)
            .overlay(LinearGradient(colors: [.white.opacity(0.12), .clear, .black.opacity(0.2)],
                                    startPoint: .leading, endPoint: .trailing))
            .overlay {
                if !label.isEmpty && fontSize >= 6 && width >= 24 {
                    Text(label)
                        .font(.system(size: fontSize, weight: .bold))
                        .foregroundStyle(Color.readable(onHex: colorHex))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.7)
                        .padding(3)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: radius))
            .frame(width: width, height: height)
            .shadow(color: .black.opacity(0.4), radius: 1, x: 1, y: 0)
    }
}

extension Color {
    /// The lettering color for a spine: the color read from the book when it contrasts
    /// enough with the spine, otherwise black or white.
    static func spineInk(colorHex: String, accentHex: String) -> Color {
        func lum(_ hex: String) -> Double? {
            guard let ui = UIColor(hex: hex) else { return nil }
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            ui.getRed(&r, green: &g, blue: &b, alpha: &a)
            return 0.299 * r + 0.587 * g + 0.114 * b
        }
        if let a = lum(accentHex), let b = lum(colorHex), abs(a - b) > 0.35 {
            return Color(hex: accentHex)
        }
        return readable(onHex: colorHex)
    }
}

struct SectionLabel: View {
    let text: String
    var body: some View {
        Text(text.uppercased())
            .font(Theme.mono(11, weight: .bold))
            .tracking(1.5)
            .foregroundStyle(Theme.inkMuted)
    }
}

struct SignalButtonStyle: ButtonStyle {
    var filled = true
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .bold))
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity)
            .background(filled ? Theme.signal : Theme.panelRaised)
            .foregroundStyle(filled ? Color.black : Theme.ink)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(duration: 0.2), value: configuration.isPressed)
    }
}
