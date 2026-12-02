// A still picture of the Brain's neuron map, for the widget and the app's sidebar.
// Built from Paths (one per colour) rather than Canvas, because widgets render Paths reliably.
import SwiftUI

extension Color {
    init(hex: String) {
        let s = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let v = UInt64(s, radix: 16) ?? 0xcfd8e6
        self.init(.sRGB, red: Double((v >> 16) & 0xff) / 255, green: Double((v >> 8) & 0xff) / 255,
                  blue: Double(v & 0xff) / 255, opacity: 1)
    }
}

struct BrainMap: View {
    var data: WidgetData
    var dotScale: CGFloat = 1

    private struct Point { var p: CGPoint; var color: String }

    private func points(in size: CGSize) -> [Point] {
        let inset: CGFloat = 0.1
        return data.dots.compactMap { d -> Point? in
            guard d.count >= 3 else { return nil }
            let x = (d[0].number + 1) / 2, y = (d[1].number + 1) / 2
            return Point(p: CGPoint(x: size.width * (inset + (1 - 2 * inset) * x),
                                    y: size.height * (inset + (1 - 2 * inset) * y)),
                         color: d[2].string)
        }
    }

    var body: some View {
        GeometryReader { geo in
            let pts = points(in: geo.size)
            // Fewer, smaller dots look better when there are many memories.
            let r = max(1.2, min(4, 2.6 * sqrt(36 / Double(max(pts.count, 1))) * 1.6)) * dotScale
            let groups = Dictionary(grouping: pts.indices, by: { pts[$0].color })
            ZStack {
                Path { path in
                    for l in data.links where l.count == 2 && l[0] < pts.count && l[1] < pts.count {
                        path.move(to: pts[l[0]].p)
                        path.addLine(to: pts[l[1]].p)
                    }
                }
                .stroke(.white.opacity(0.13), lineWidth: 0.6)

                ForEach(groups.keys.sorted(), id: \.self) { hex in
                    let idx = groups[hex] ?? []
                    let c = Color(hex: hex)
                    Path { path in
                        for i in idx { path.addEllipse(in: CGRect(x: pts[i].p.x - r * 2.4, y: pts[i].p.y - r * 2.4, width: r * 4.8, height: r * 4.8)) }
                    }
                    .fill(c.opacity(0.16))
                    Path { path in
                        for i in idx { path.addEllipse(in: CGRect(x: pts[i].p.x - r, y: pts[i].p.y - r, width: r * 2, height: r * 2)) }
                    }
                    .fill(c)
                    .shadow(color: c.opacity(0.9), radius: r * 1.4)
                    Path { path in
                        for i in idx { path.addEllipse(in: CGRect(x: pts[i].p.x - r * 0.4, y: pts[i].p.y - r * 0.4, width: r * 0.8, height: r * 0.8)) }
                    }
                    .fill(.white.opacity(0.85))
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Map of \(data.count) memories")
    }
}

/// The deep-space backdrop the dashboard uses: near black with a faint violet nebula.
struct SpaceBackground: View {
    var body: some View {
        ZStack {
            Color(red: 0.008, green: 0.012, blue: 0.031)
            RadialGradient(colors: [Color(red: 0.32, green: 0.2, blue: 0.62).opacity(0.55), .clear],
                           center: UnitPoint(x: 0.78, y: 0.2), startRadius: 0, endRadius: 260)
            RadialGradient(colors: [Color(red: 0.1, green: 0.35, blue: 0.5).opacity(0.35), .clear],
                           center: UnitPoint(x: 0.15, y: 0.85), startRadius: 0, endRadius: 220)
        }
    }
}
