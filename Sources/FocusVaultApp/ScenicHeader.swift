import SwiftUI

/// Static vector postcards. Scenery is a background, never part of a control's hit area.
enum Landscape {
    case canyon, river, aurora, coast, alpine, moonrise

    fileprivate var sky: [Color] {
        switch self {
        case .canyon: return [Color(0xffdf98), Color(0xea9165), Color(0x764858)]
        case .river: return [Color(0xffedb0), Color(0x78b9a4), Color(0x21545e)]
        case .aurora: return [Color(0x57d5bc), Color(0x215677), Color(0x111c39)]
        case .coast: return [Color(0xffc291), Color(0x6996ac), Color(0x263957)]
        case .alpine: return [Color(0xffdca0), Color(0x73afbf), Color(0x29526d)]
        case .moonrise: return [Color(0x87bbee), Color(0x3e5c91), Color(0x121d38)]
        }
    }
}

private extension Color {
    init(_ rgb: Int) {
        self.init(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
                  blue: Double(rgb & 255) / 255)
    }
}

extension View {
    /// Leave a quiet margin behind any trailing actions or game counters.
    func scenicHeader(_ scene: Landscape, trailing: CGFloat = 90, height: CGFloat = 96) -> some View {
        padding(.horizontal, 20)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
            .background { ScenicPanel(scene: scene, trailing: trailing) }
    }
}

struct ScenicPanel: View {
    let scene: Landscape
    let trailing: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        GeometryReader { proxy in
            let width = proxy.size.width
            let space = max(0, width - trailing)
            let span = min(proxy.size.height * 3.6, space * 0.64)
            let fade = min(trailing + span * 0.14, span * 0.35)
            Canvas { context, size in
                guard span > 0 else { return }
                // The subject stays just left of the actions as the window resizes.
                context.translateBy(x: space - span, y: 0)
                context.scaleBy(x: span / 300, y: size.height / 100)
                scene.draw(in: &context, aspect: size.height * 3 / span)
            }
            .mask {
                HStack(spacing: 0) {
                    Color.clear.frame(width: max(0, space - span))
                    LinearGradient(colors: [.clear, .black.opacity(0.25), .black], startPoint: .leading, endPoint: .trailing)
                        .frame(width: span * 0.52)
                    Color.black
                    if trailing > 0 {
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: fade)
                        Color.clear.frame(width: max(0, trailing + span * 0.14 - fade))
                    }
                }
            }
            .opacity(contrast == .increased ? 0.7 : 1)
        }
        .background(Tideglass.surface)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(contrast == .increased ? 0.32 : 0.09)))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private extension Landscape {
    func draw(in context: inout GraphicsContext, aspect: CGFloat) {
        let night = self == .moonrise || self == .aurora
        let sun = CGPoint(x: 190, y: night ? 32 : 44)
        context.fill(Path(CGRect(x: 0, y: 0, width: 500, height: 100)),
                     with: .radialGradient(Gradient(colors: sky), center: sun, startRadius: 0, endRadius: 154))

        func polygon(_ points: [(CGFloat, CGFloat)], _ color: Color) {
            var path = Path()
            path.addLines(points.map { CGPoint(x: $0.0, y: $0.1) })
            path.closeSubpath()
            context.fill(path, with: .color(color))
        }
        func ridge(_ points: [(CGFloat, CGFloat)], _ rgb: Int) {
            polygon([(0, 100)] + points + [(500, 100)], Color(rgb))
        }
        func disc(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ color: Color) {
            let rect = CGRect(x: x - r * aspect, y: y - r, width: r * 2 * aspect, height: r * 2)
            context.fill(Path(ellipseIn: rect), with: .color(color))
        }
        func pines(_ x: CGFloat, _ y: CGFloat, _ height: CGFloat, _ count: Int, _ rgb: Int) {
            for i in 0..<count {
                let px = x + CGFloat(i) * height * 0.31
                let h = height * (0.52 + CGFloat((i * 7 + 2) % 13) / 24)
                polygon([(px - h * 0.21, y), (px, y - h), (px + h * 0.21, y)], Color(rgb))
            }
        }
        if night {
            for i in 0..<47 {
                disc(CGFloat((i * 73) % 323), CGFloat((i * i * 7 + 3) % 51), i % 5 == 0 ? 0.95 : 0.48, .white.opacity(0.78))
            }
        }
        if self != .aurora { disc(sun.x, sun.y, night ? 11 : 14, Color(night ? 0xe3f5ff : 0xffebbd)) }

        switch self {
        case .canyon:
            ridge([(0,49),(81,65),(92,39),(117,39),(123,57),(175,71),(224,60),(238,51),(272,51),(330,67)], 0xbb6251)
            ridge([(0,76),(122,82),(185,72),(208,77),(252,64),(262,32),(285,32),(291,57),(340,65)], 0x82434a)
            polygon([(262,32),(269,32),(265,61),(252,64)], Color(0xe58a5a))
            ridge([(0,51),(88,35),(96,53),(133,70),(161,76),(194,90),(245,85),(282,69),(340,64)], 0x432f42)
            // A small striped balloon above the far mesa.
            disc(232, 22, 9, Color(0x753644))
            polygon([(224,26),(240,26),(234,35),(230,35)], Color(0x753644))
            polygon([(232,13),(235,20),(234,27),(232,34),(230,27),(229,20)], Color(0xffc476))
            polygon([(230,37),(234,37),(233,40),(231,40)], Color(0x512f41))
        case .river:
            ridge([(0,50),(85,49),(119,28),(152,48),(183,58),(226,41),(244,46),(290,18),(360,51)], 0x458a80)
            ridge([(0,42),(101,51),(148,64),(180,67),(227,56),(252,43),(272,50),(330,30)], 0x256661)
            polygon([(185,66),(215,69),(171,76),(235,83),(194,100),(137,100),(212,84),(153,76),(204,69)], Color(0xa5dfc6))
            ridge([(0,68),(106,63),(143,81),(189,95),(211,100),(240,80),(300,64),(350,58)], 0x103b40)
            pines(235,83,31,10,0x103b40); pines(274,88,62,5,0x103139); pines(64,78,42,6,0x103b40)
        case .alpine:
            ridge([(0,64),(126,32),(200,67),(244,24),(310,57),(380,25)], 0x528199)
            ridge([(0,78),(100,62),(141,28),(181,70),(225,49),(256,15),(312,65),(355,44)], 0x315872)
            polygon([(225,49),(256,15),(282,38),(261,29),(254,38),(251,30)], Color(0xd2e5df))
            polygon([(119,46),(141,28),(161,49),(143,38),(138,43),(137,39)], Color(0xc3dcde))
            ridge([(0,66),(118,58),(163,78),(210,84),(288,54),(380,61)], 0x1c4054)
            ridge([(0,87),(117,75),(192,100),(272,76),(360,68)], 0x132c3a)
            pines(260,89,35,8,0x132c3a)
        case .coast, .moonrise, .aurora:
            if self == .aurora {
                var ribbon = Path()
                ribbon.move(to: CGPoint(x: 30, y: 55))
                ribbon.addCurve(to: CGPoint(x: 318, y: 5), control1: CGPoint(x: 174, y: -32), control2: CGPoint(x: 187, y: 87))
                ribbon.addLine(to: CGPoint(x: 318, y: -24))
                ribbon.addCurve(to: CGPoint(x: 30, y: 32), control1: CGPoint(x: 165, y: 60), control2: CGPoint(x: 220, y: -52))
                context.fill(ribbon, with: .linearGradient(Gradient(colors: [.clear, Tideglass.seafoam.opacity(0.64)]), startPoint: .zero, endPoint: CGPoint(x: 0, y: 42)))
            }
            let water = Color(night ? 0x25466a : 0x497b90)
            ridge([(0,42),(84,39),(145,59),(195,63),(222,56),(264,37),(305,49),(390,35)], night ? 0x20354e : 0x415d74)
            polygon([(0,64),(500,64),(500,100),(0,100)], water)
            for i in 0..<10 {
                let x = sun.x + CGFloat((i * 17) % 21) - 10
                let y = CGFloat(i * 4 + 65)
                let length = CGFloat(11 + (i * 19) % 21)
                context.fill(Path(CGRect(x: x - length / 2, y: y, width: length, height: 1.3)), with: .color(sky[0].opacity(0.62 - Double(i) * 0.047)))
            }
            let shore = night ? 0x101f36 : 0x162f44
            ridge([(0,54),(120,64),(169,92),(198,100),(217,82),(224,64),(249,57),(267,61),(326,36),(390,44)], shore)
            if self == .coast {
                polygon([(242,31),(152,48),(152,25)], Color(0xffebbd).opacity(0.32))
                polygon([(236,60),(240,35),(247,35),(250,60)], Color(0xffdfb6))
                polygon([(238,48),(239,41),(248,41),(249,48)], Color(0xc2654d))
                polygon([(236,35),(236,33),(239,33),(239,29),(236,29),(243,23),(251,29),(248,29),(248,33),(251,33),(251,35)], Color(shore))
                disc(243,31,2.8,Color(0xffefb3))
            } else {
                pines(257,65,36,9,shore); pines(95,76,34,5,shore)
                if self == .moonrise {
                    polygon([(229,65),(229,52),(239,43),(250,52),(250,65)], Color(shore))
                    polygon([(235,58),(235,52),(242,52),(242,58)], Color(0xffc377))
                }
            }
        }
    }
}
