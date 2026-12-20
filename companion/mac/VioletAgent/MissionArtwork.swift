import SwiftUI

/// Reusable mission scenes drawn from paths, selected by mission language.
/// The geometry shares the approved hand-drawn prototype's 300 × 150 drawing space.
struct MissionArtwork: View {
    let title: String
    let description: String
    private struct Stroke { let d: String; let color: String; let width: CGFloat }
    private var scene: Int {
        let text = (title + " " + description).lowercased()
        if text.contains("prompt") || text.contains("consent") { return 0 }
        if text.contains("screen") || text.contains("surface") { return 1 }
        if text.contains("sandbox") || text.contains("isolation") { return 2 }
        if text.contains("file") || text.contains("folder") || text.contains("storage") { return 3 }
        if text.contains("sensor") || text.contains("frame") || text.contains("parser") { return 4 }
        return 5
    }
    var body: some View {
        Canvas { context, size in
            let scale = min(size.width / 300, size.height / 150)
            context.translateBy(x: (size.width - 300 * scale) / 2, y: (size.height - 150 * scale) / 2)
            context.scaleBy(x: scale, y: scale)
            for stroke in Self.scenes[scene] {
                let accent = ["#ad8bf2", "#bda4f5", "#bea3f3", "#bc9cf3", "#b99aeb", "#bfa3ec", "#bda1ec", "#bba0e6"].contains(stroke.color)
                let color: Color = accent ? Color(red: 0.64, green: 0.48, blue: 0.86) : Violet.ink
                context.stroke(Self.path(stroke.d), with: .color(color.opacity(stroke.width < 1.5 ? 0.35 : 0.85)), style: StrokeStyle(lineWidth: stroke.width, lineCap: .round, lineJoin: .round))
            }
        }
        .accessibilityHidden(true)
    }
    /// Handles the compact SVG path vocabulary used by the procedural renderer.
    private static func path(_ text: String) -> Path {
        let expression = try! NSRegularExpression(pattern: "[A-Za-z]|-?[0-9]+(?:\\.[0-9]+)?")
        let range = NSRange(text.startIndex..., in: text)
        let tokens = expression.matches(in: text, range: range).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
        var result = Path(), point = CGPoint.zero, start = CGPoint.zero
        var index = 0, command = "M"
        func number() -> CGFloat { defer { index += 1 }; return CGFloat(Double(tokens[index]) ?? 0) }
        func nextPoint(relative: Bool) -> CGPoint {
            let x = number(), y = number()
            return CGPoint(x: x + (relative ? point.x : 0), y: y + (relative ? point.y : 0))
        }
        while index < tokens.count {
            if tokens[index].first?.isLetter == true { command = tokens[index]; index += 1 }
            let relative = command == command.lowercased()
            switch command.uppercased() {
            case "Z": result.closeSubpath(); point = start; command = "M"
            case "M", "L":
                guard index + 1 < tokens.count else { return result }
                let p = nextPoint(relative: relative)
                if command.uppercased() == "M" { result.move(to: p); start = p; command = relative ? "l" : "L" } else { result.addLine(to: p) }
                point = p
            case "H": let x = number() + (relative ? point.x : 0); point.x = x; result.addLine(to: point)
            case "V": let y = number() + (relative ? point.y : 0); point.y = y; result.addLine(to: point)
            case "Q":
                guard index + 3 < tokens.count else { return result }
                let c = nextPoint(relative: relative), p = nextPoint(relative: relative)
                result.addQuadCurve(to: p, control: c); point = p
            case "C":
                guard index + 5 < tokens.count else { return result }
                let a = nextPoint(relative: relative), b = nextPoint(relative: relative), p = nextPoint(relative: relative)
                result.addCurve(to: p, control1: a, control2: b); point = p
            default: index += 1
            }
        }
        return result
    }
    private static let scenes: [[Stroke]] = [
[
Stroke(d: "M38 133 Q149.51 133.3 260 133", color: "#49414f", width: 1),
Stroke(d: "M67 137 Q150.67 136.74 235 137", color: "#302b35", width: 1),
Stroke(d: "M104 15 Q92 15 92 27 L92 115 Q92 127 104 127 L192 127 Q204 127 204 115 L204 27 Q204 15 192 15 Z", color: "#d9d2e1", width: 1.7),
Stroke(d: "M127 23 Q147.77 22.99 168 23", color: "#514859", width: 1.7),
Stroke(d: "M110 49 Q104 49 104 55 L104 103 Q104 109 110 109 L186 109 Q192 109 192 103 L192 55 Q192 49 186 49 Z", color: "#bea3f3", width: 1.7),
Stroke(d: "M141 64 C140 54.9 155 54.9 155 64 C155 73.45 141 73.1 141 64", color: "#ad8bf2", width: 1.8),
Stroke(d: "M118 80 Q147.04 79.77 176 80", color: "#bbb2c5", width: 1.7),
Stroke(d: "M139 90 Q135 90 135 94 L135 96 Q135 100 139 100 L157 100 Q161 100 161 96 L161 94 Q161 90 157 90 Z", color: "#ad8bf2", width: 1.7),
Stroke(d: "M142 96 l4 5 10 -12", color: "#bda4f5", width: 2.5),
Stroke(d: "M135 33 Q148.51 32.86 162 33", color: "#bc9cf3", width: 4),
Stroke(d: "M74 67 l-15 -7 M76 85 l-19 3 M222 65 l13 -8", color: "#81708e", width: 1.7),
Stroke(d: "M225 35 Q228.89 34.93 233 35", color: "#8e74b7", width: 1.2),
Stroke(d: "M229 31 Q228.61 35.18 229 39", color: "#8e74b7", width: 1.2),
Stroke(d: "M65 38 Q69.15 37.99 73 38", color: "#8e74b7", width: 1.2),
Stroke(d: "M69 34 Q68.53 38.53 69 42", color: "#8e74b7", width: 1.2)
],
[
Stroke(d: "M38 133 Q149.37 133.12 260 133", color: "#49414f", width: 1),
Stroke(d: "M67 137 Q151.49 136.65 235 137", color: "#302b35", width: 1),
Stroke(d: "M56 32 Q49 32 49 39 L49 102 Q49 109 56 109 L140 109 Q147 109 147 102 L147 39 Q147 32 140 32 Z", color: "#cfc7d9", width: 1.7),
Stroke(d: "M50 48 Q97.71 48.26 145 48", color: "#554b61", width: 1.7),
Stroke(d: "M68 61 Q65 61 65 64 L65 91 Q65 94 68 94 L89 94 Q92 94 92 91 L92 64 Q92 61 89 61 Z", color: "#d7d0df", width: 1.7),
Stroke(d: "M72 71 Q78.73 71.26 86 71", color: "#77717f", width: 1.7),
Stroke(d: "M72 77 Q77.87 77.23 84 77", color: "#77717f", width: 1.7),
Stroke(d: "M72 83 Q76.6 82.45 81 83", color: "#77717f", width: 1.7),
Stroke(d: "M171 52 Q164 52 164 59 L164 112 Q164 119 171 119 L240 119 Q247 119 247 112 L247 59 Q247 52 240 52 Z", color: "#a98bd5", width: 1.7),
Stroke(d: "M164 68 Q204.78 68.13 246 68", color: "#69557c", width: 1.7),
Stroke(d: "M190 91 C189 74.1 216 74.1 216 91 C216 108.55 190 107.9 190 91", color: "#ad8bf2", width: 1.8),
Stroke(d: "M192 91 Q203 77 215 91 Q203 105 192 91", color: "#c4aceb", width: 1.7),
Stroke(d: "M200 91 C199 87.1 206 87.1 206 91 C206 95.05 200 94.9 200 91", color: "#ad8bf2", width: 1.8),
Stroke(d: "M154 29 Q153.64 77.75 154 126", color: "#b99aeb", width: 2),
Stroke(d: "M108 71 Q147 44 179 74", color: "#786386", width: 1.5),
Stroke(d: "M148 62 Q154.39 68.46 160 74", color: "#bc9cf3", width: 2),
Stroke(d: "M160 62 Q154.41 68.02 148 74", color: "#bc9cf3", width: 2),
Stroke(d: "M253 38 Q257.03 38.18 261 38", color: "#8e74b7", width: 1.2),
Stroke(d: "M257 34 Q257 38.26 257 42", color: "#8e74b7", width: 1.2)
],
[
Stroke(d: "M38 133 Q149.37 133.22 260 133", color: "#49414f", width: 1),
Stroke(d: "M67 137 Q150.51 136.65 235 137", color: "#302b35", width: 1),
Stroke(d: "M88 57 L147 28 207 57 148 88 Z", color: "#b49acb", width: 1.7),
Stroke(d: "M88 57 l0 49 60 26 59 -27 0 -48 M148 88 l0 44", color: "#c4b5d5", width: 1.7),
Stroke(d: "M131 48 Q123 48 123 56 L123 84 Q123 92 131 92 L164 92 Q172 92 172 84 L172 56 Q172 48 164 48 Z", color: "#bfa3ec", width: 1.7),
Stroke(d: "M135 70 l-6 5 6 5 M158 70 l6 5 -6 5 M150 65 l-6 21", color: "#d9c6f4", width: 1.7),
Stroke(d: "M72 34 Q47 72 70 112 M222 34 Q248 74 225 111", color: "#6a557b", width: 1.5),
Stroke(d: "M233 110 l4 5 10 -12", color: "#bda4f5", width: 2.5),
Stroke(d: "M72 21 Q75.74 20.5 80 21", color: "#8e74b7", width: 1.2),
Stroke(d: "M76 17 Q76.05 20.78 76 25", color: "#8e74b7", width: 1.2),
Stroke(d: "M217 21 Q221.53 21.3 225 21", color: "#8e74b7", width: 1.2),
Stroke(d: "M221 17 Q221.1 20.59 221 25", color: "#8e74b7", width: 1.2)
],
[
Stroke(d: "M38 133 Q149.32 133 260 133", color: "#49414f", width: 1),
Stroke(d: "M67 137 Q150.85 136.46 235 137", color: "#302b35", width: 1),
Stroke(d: "M78 56 L78 43 Q78 38 85 38 L113 38 125 49 204 49 Q211 49 211 57 L211 116 Q211 123 204 123 L85 123 Q78 123 78 116 Z", color: "#c4b6d4", width: 1.7),
Stroke(d: "M79 66 L210 66", color: "#66566e", width: 1.7),
Stroke(d: "M102 76 Q99 76 99 79 L99 106 Q99 109 102 109 L123 109 Q126 109 126 106 L126 79 Q126 76 123 76 Z", color: "#d7d0df", width: 1.7),
Stroke(d: "M106 86 Q112.57 85.82 120 86", color: "#77717f", width: 1.7),
Stroke(d: "M106 92 Q112.46 91.73 118 92", color: "#77717f", width: 1.7),
Stroke(d: "M106 98 Q110.45 98.33 115 98", color: "#77717f", width: 1.7),
Stroke(d: "M139 76 Q136 76 136 79 L136 106 Q136 109 139 109 L160 109 Q163 109 163 106 L163 79 Q163 76 160 76 Z", color: "#d7d0df", width: 1.7),
Stroke(d: "M143 86 Q149.76 85.68 157 86", color: "#77717f", width: 1.7),
Stroke(d: "M143 92 Q148.61 92.37 155 92", color: "#77717f", width: 1.7),
Stroke(d: "M143 98 Q147.04 97.65 152 98", color: "#77717f", width: 1.7),
Stroke(d: "M181 82 Q177 82 177 86 L177 103 Q177 107 181 107 L199 107 Q203 107 203 103 L203 86 Q203 82 199 82 Z", color: "#bda1ec", width: 1.7),
Stroke(d: "M183 82 v-7 Q190 64 198 75 v7", color: "#bda1ec", width: 1.7),
Stroke(d: "M188 93 C187 90.4 192 90.4 192 93 C192 95.7 188 95.6 188 93", color: "#ad8bf2", width: 1.8),
Stroke(d: "M190 95 Q190.31 97.6 190 100", color: "#bda1ec", width: 1.7),
Stroke(d: "M48 83 l15 0 m-6 -6 6 6 -6 6", color: "#877096", width: 1.7),
Stroke(d: "M220 73 Q223.79 72.57 228 73", color: "#8e74b7", width: 1.2),
Stroke(d: "M224 69 Q224.54 73.34 224 77", color: "#8e74b7", width: 1.2),
Stroke(d: "M59 48 Q62.97 47.64 67 48", color: "#8e74b7", width: 1.2),
Stroke(d: "M63 44 Q62.62 48.37 63 52", color: "#8e74b7", width: 1.2)
],
[
Stroke(d: "M38 133 Q148.6 132.83 260 133", color: "#49414f", width: 1),
Stroke(d: "M67 137 Q151.02 136.75 235 137", color: "#302b35", width: 1),
Stroke(d: "M45 53 Q38 53 38 60 L38 95 Q38 102 45 102 L87 102 Q94 102 94 95 L94 60 Q94 53 87 53 Z", color: "#bbaacb", width: 1.7),
Stroke(d: "M54 77 C53 61.4 78 61.4 78 77 C78 93.2 54 92.6 54 77", color: "#ad8bf2", width: 1.8),
Stroke(d: "M62 77 C61 71.8 70 71.8 70 77 C70 82.4 62 82.2 62 77", color: "#ad8bf2", width: 1.8),
Stroke(d: "M93 77 L112 77 119 63 128 94 139 53 150 85 158 77 176 77", color: "#bba0e6", width: 2),
Stroke(d: "M193 43 Q185 43 185 51 L185 107 Q185 115 193 115 L246 115 Q254 115 254 107 L254 51 Q254 43 246 43 Z", color: "#d5c8e3", width: 1.7),
Stroke(d: "M195 56 Q218.55 56.25 242 56", color: "#71617e", width: 1.7),
Stroke(d: "M195 66 Q208.7 65.96 222 66", color: "#71617e", width: 1.7),
Stroke(d: "M213 91 l4 5 10 -12", color: "#bda4f5", width: 2.5),
Stroke(d: "M113 115 l5 -7 5 7 -5 7 Z", color: "#71617e", width: 1.7),
Stroke(d: "M144 111 Q148.16 114.87 152 119", color: "#71617e", width: 1.7),
Stroke(d: "M152 111 Q148.28 114.85 144 119", color: "#71617e", width: 1.7),
Stroke(d: "M170 28 Q173.9 28.41 178 28", color: "#8e74b7", width: 1.2),
Stroke(d: "M174 24 Q174.54 28.28 174 32", color: "#8e74b7", width: 1.2)
],
[
Stroke(d: "M38 133 Q149.32 133 260 133", color: "#49414f", width: 1),
Stroke(d: "M67 137 Q151 137.24 235 137", color: "#302b35", width: 1),
Stroke(d: "M110 38 Q103 38 103 45 L103 112 Q103 119 110 119 L187 119 Q194 119 194 112 L194 45 Q194 38 187 38 Z", color: "#e4dfeb", width: 1.7),
Stroke(d: "M125 68 l-11 11 11 11 M172 68 l11 11 -11 11 M154 61 l-13 35", color: "#bfa3ec", width: 2),
Stroke(d: "M76 48 Q80.07 47.55 84 48", color: "#8e74b7", width: 1.2),
Stroke(d: "M80 44 Q79.59 48.49 80 52", color: "#8e74b7", width: 1.2),
Stroke(d: "M212 91 Q215.78 91.2 220 91", color: "#8e74b7", width: 1.2),
Stroke(d: "M216 87 Q215.94 90.85 216 95", color: "#8e74b7", width: 1.2)
]
]
}
