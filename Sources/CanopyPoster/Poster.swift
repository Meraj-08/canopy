import AppKit
import ImageIO

enum PosterError: LocalizedError {
    case image, write, render
    var errorDescription: String? {
        switch self {
        case .image: "Could not read that picture. Choose another image."
        case .write: "The saved poster could not be verified."
        case .render: "Could not render the poster."
        }
    }
}

@MainActor
struct Poster {
    static let width = 1200
    static let height = 1800
    let title: String
    let picture: NSImage?
    var subject: NSImage?
    var subtitle = ""
    var face = "HelveticaNeue-Bold"
    var tracking: CGFloat = 0
    var scale: CGFloat = 1
    var horizontal: CGFloat = 0
    var vertical: CGFloat = 0
    var lighting = false

    enum Pass: String {
        case background = "Artwork", subject = "Subject", light = "Lighting"
    }

    var passes: [Pass] {
        var result: [Pass] = [.background]
        if subject != nil { result.append(.subject) }
        if lighting { result.append(.light) }
        return result
    }

    init(_ text: String, picture: NSImage? = nil) {
        let name = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        title = name.isEmpty ? "NIGHTFALL" : String(name.uppercased().prefix(24))
        self.picture = picture
    }

    static func read(_ url: URL) throws -> NSImage {
        let image = try Subject.load(url)
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    private func lettering(_ text: String, _ size: CGFloat, heading: Bool) -> [NSAttributedString.Key: Any] {
        let name = heading ? face : "HelveticaNeue-Bold"
        let font = NSFont(name: name, size: size) ?? NSFont.systemFont(ofSize: size, weight: .black)
        return [.font: font, .foregroundColor: color(0xFFF2CB), .kern: heading ? tracking * size / 1000 : 0]
    }

    private func titleSize(_ text: String, maximum: CGFloat) -> CGFloat {
        let width = (text as NSString).size(withAttributes: lettering(text, 100, heading: true)).width
        let fitted = 108000 / max(1, width)
        // AppKit treats a zero point size as the default font size.
        return min(maximum, fitted < 1 ? fitted : floor(fitted))
    }

    // Drawing uses 72 dpi, bottom-left origin. One canvas unit is one exported pixel.
    func render(includeType: Bool = true, pass: Pass? = nil) throws -> NSBitmapImageRep {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Self.width, pixelsHigh: Self.height,
              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
              bytesPerRow: 0, bitsPerPixel: 0), let context = NSGraphicsContext(bitmapImageRep: bitmap)
        else { throw PosterError.render }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        let canvas = CGRect(x: 0, y: 0, width: 1200, height: 1800)
        context.cgContext.clear(canvas)
        if pass == nil || pass == .background { drawBackdrop(canvas) }
        if (pass == nil || pass == .subject), let subject {
            let ratio = min(1100 / subject.size.width, 1450 / subject.size.height) * scale
            let w = ratio * subject.size.width, h = ratio * subject.size.height
            subject.draw(in: CGRect(x: 600 + horizontal - w / 2, y: 970 + vertical - h / 2, width: w, height: h))
        }
        if lighting && (pass == nil || pass == .light) {
            for (hue, x, y) in [(0x117BFF, 120, 1150), (0xFF671C, 1080, 690)] {
                let tint = color(hue)
                NSGradient(colors: [tint.withAlphaComponent(0.65), tint.withAlphaComponent(0.2),
                                    tint.withAlphaComponent(0)])?
                    .draw(fromCenter: CGPoint(x: x, y: y), radius: 0,
                          toCenter: CGPoint(x: x, y: y), radius: 860, options: [])
            }
        }
        if includeType && pass == nil {
            for (text, baseline, size, heading) in lines {
                let attributes = lettering(text, size, heading: heading)
                let font = attributes[.font] as! NSFont
                let x = (1200 - (text as NSString).size(withAttributes: attributes).width) / 2
                let y = 1800 - baseline - font.leading + font.descender
                (text as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: attributes)
            }
        }
        context.flushGraphics()
        return bitmap
    }

    private func drawBackdrop(_ canvas: CGRect) {
        if let picture {
            let scale = max(canvas.width / picture.size.width, canvas.height / picture.size.height)
            let frame = CGSize(width: picture.size.width * scale, height: picture.size.height * scale)
            picture.draw(in: CGRect(x: (1200-frame.width)/2, y: (1800-frame.height)/2,
                                    width: frame.width, height: frame.height))
            NSGradient(starting: .clear, ending: NSColor.black.withAlphaComponent(0.55))?
                .draw(in: CGRect(x: 0, y: 1400, width: 1200, height: 400), angle: 90)
        } else {
            illustration()
        }
        let ink = color(0x0C1029)
        NSGradient(starting: ink, ending: ink.withAlphaComponent(0))?
            .draw(in: CGRect(x: 0, y: 0, width: 1200, height: 650), angle: 90)
    }

    private var lines: [(String, CGFloat, CGFloat, Bool)] {
        let second = subtitle.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        var result: [(String, CGFloat, CGFloat, Bool)] = [("C A N O P Y    /    O R I G I N S", 125, 31, false)]
        if second.isEmpty {
            result.append((title, 1570, titleSize(title, maximum: 235), true))
        } else {
            let size = min(titleSize(title, maximum: 170), titleSize(second, maximum: 170))
            result.append((title, 1570 - size * 1.05, size, true))
            result.append((second, 1570, size, true))
        }
        result.append(("T H E   C I T Y   N E V E R   S L E E P S", 1690, 31, false))
        return result
    }

    private func color(_ hex: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }

    private func illustration() {
        let ink = color(0x0C1029), red = color(0xE3422D), gold = color(0xFFCF6F)
        func shape(_ fill: NSColor, _ points: (CGFloat, CGFloat)...) {
            let path = NSBezierPath()
            path.move(to: .init(x: points[0].0, y: points[0].1))
            for point in points.dropFirst() { path.line(to: CGPoint(x: point.0, y: point.1)) }
            path.close()
            fill.setFill()
            path.fill()
        }
        NSGradient(colors: [color(0xFFB456), color(0xFF633B), color(0x882847), ink])?
            .draw(in: CGRect(x: 0, y: 0, width: 1200, height: 1800), angle: 90)
        for i in 0..<58 {
            let x = CGFloat(i * 283 % 1200), y = CGFloat(910 + i * 139 % 870)
            gold.setFill()
            NSRect(x: x, y: y, width: 3, height: 3).fill()
        }
        gold.setFill()
        NSBezierPath(ovalIn: CGRect(x: 135, y: 570, width: 930, height: 930)).fill()
        for i in 0..<15 {
            let y = CGFloat(620 + i * 23)
            color(0xF26337).setFill()
            NSRect(x: 0, y: y, width: 1200, height: CGFloat(15 - i)).fill()
        }
        for row in 0...2 {
            let shade = [color(0xBC3B38), color(0x54203D), ink][row]
            for i in 0..<16 {
                let x = i * 80 - row * 15
                let h = 485 + (i * 137 + row * 83) % 220 + abs(8 - i) * 39 - row * 125
                shade.setFill()
                NSRect(x: x, y: 0, width: 82, height: h).fill()
                NSRect(x: x + 50, y: h, width: 4, height: 65).fill()
                gold.withAlphaComponent(0.68).setFill()
                for j in 0..<18 where (i * 5 + j) % 3 == 0 {
                    NSRect(x: x + 10 + j % 4 * 16, y: h - 28 - j / 4 * 21, width: 8, height: 12).fill()
                }
            }
        }
        guard subject == nil else { return }
        // A windswept cape, armour plates and a split comet insignia.
        shape(color(0x861B37), (560,1150),(375,1050),(116,1010),(0,944),(0,648),(171,775),(355,737),(557,858))
        shape(red, (565,1140),(330,1027),(161,1023),(0,944),(0,845),(154,946),(366,899),(550,1045))
        shape(red, (530,1000),(398,887),(208,854),(335,755),(535,870))
        shape(ink, (552,1160),(546,1228),(570,1271),(625,1282),(658,1251),(647,1178),
              (626,1160),(652,1134),(734,1108),(776,982),(754,846),(730,818),(702,841),
              (714,966),(675,1032),(654,906),(687,808),(735,650),(782,478),(838,446),
              (838,421),(716,421),(659,598),(597,729),(531,605),(479,406),(362,406),
              (368,438),(413,471),(460,679),(494,822),(527,900),(493,1021),(454,949),
              (401,857),(350,839),(337,881),(386,958),(441,1087),(537,1139))
        shape(color(0x394069),(641,1226),(610,1221),(581,1206),(586,1260),(624,1269),(646,1245))
        shape(gold,(606,1207),(640,1215),(630,1204),(615,1201))
        shape(color(0x343B64),(495,1088),(544,1122),(595,1090),(558,1007),(533,924))
        shape(red,(631,1101),(590,1024),(638,1034),(557,941),(585,1002),(548,995))
        shape(gold,(652,1134),(734,1108),(748,1065),(719,1094))
        shape(color(0x343B64),(519,839),(573,811),(502,673),(469,602))
        shape(ink,(205,0),(324,413),(660,495),(1012,415),(1102,0))
    }
}

extension Poster {
    func exportPNG(_ url: URL, includeType: Bool = true, pass: Pass? = nil) throws {
        guard let bytes = try render(includeType: includeType, pass: pass).representation(using: .png, properties: [:]) else {
            throw PosterError.render
        }
        try bytes.write(to: url, options: .atomic)
        let saved = try Data(contentsOf: url)
        guard saved == bytes, let bitmap = NSBitmapImageRep(data: saved),
              bitmap.pixelsWide == Self.width, bitmap.pixelsHigh == Self.height else { throw PosterError.write }
    }

    func exportProject(in directory: URL) throws -> URL {
        let folder = directory.appendingPathComponent("Canopy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for pass in passes {
            try exportPNG(folder.appendingPathComponent(pass.rawValue + ".png"), includeType: false, pass: pass)
        }
        let script = folder.appendingPathComponent("Create Poster.jsx")
        let contents = photoshopScript()
        try contents.write(to: script, atomically: true, encoding: .utf8)
        guard try String(contentsOf: script, encoding: .utf8) == contents else { throw PosterError.write }
        return script
    }

    func photoshopScript() -> String {
        // Escape every UTF-16 unit, including JS delimiters, separators and non-BMP pairs.
        func encode(_ text: String) -> String {
            text.utf16.map { String(format: "\\u%04X", Int($0)) }.joined()
        }
        let assets = passes.map { "\"" + $0.rawValue + "\"" }.joined(separator: ", ")
        let layers = lines.map { text, baseline, size, heading in
            let name = encode(heading ? face : "HelveticaNeue-Bold")
            let spacing = heading ? Int(tracking) : 0
            return "caption(\"\(encode(text))\", \(baseline), \(size), \"\(name)\", \(spacing));"
        }.joined(separator: "\n")
        return """
        #target photoshop
        (function () {
            var names = [\(assets)];
            var files = [];
            for (var n = 0; n < names.length; n++) {
                var art = new File(new File($.fileName).parent.fsName + "/" + names[n] + ".png");
                if (!art.exists) throw new Error("Keep all PNG files beside Create Poster.jsx.");
                files.push(art);
            }
            var doc = app.documents.add(UnitValue(1200, "px"), UnitValue(1800, "px"), 72,
                "Canopy Poster", NewDocumentMode.RGB, DocumentFill.TRANSPARENT);
            for (var n = 0; n < files.length; n++) {
                var place = new ActionDescriptor();
                place.putPath(charIDToTypeID("null"), files[n]);
                executeAction(charIDToTypeID("Plc "), place, DialogModes.NO);
                doc.activeLayer.name = names[n];
            }
            function caption(label, y, size, face, spacing) {
                var layer = doc.artLayers.add();
                layer.kind = LayerKind.TEXT;
                layer.name = label;
                var text = layer.textItem;
                text.contents = label;
                text.justification = Justification.CENTER;
                text.position = [UnitValue(600, "px"), UnitValue(y, "px")];
                text.size = UnitValue(size, "pt");
                text.tracking = spacing;
                try { text.font = face; } catch (e) { text.fauxBold = true; }
                var ink = new SolidColor();
                ink.rgb.hexValue = "FFF2CB";
                text.color = ink;
            }
            \(layers)
        }());
        """
    }
}
