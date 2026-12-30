import AppKit

// Coordinates in native image pixels, origin at bottom left, shared by preview and export.
enum ShotTool: String, CaseIterable, Identifiable, Codable {
    case arrow, rectangle, ellipse, pen, highlighter, text, number, mosaic, cover
    var id: String { rawValue }
    var title: String {
        switch self {
        case .arrow: "箭头"
        case .rectangle: "矩形"
        case .ellipse: "椭圆"
        case .pen: "画笔"
        case .highlighter: "荧光笔"
        case .text: "文字"
        case .number: "编号"
        case .mosaic: "马赛克"
        case .cover: "实色遮盖"
        }
    }
    var icon: String {
        switch self {
        case .arrow: "arrow.up.right"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        case .pen: "pencil.tip"
        case .highlighter: "highlighter"
        case .text: "textformat.size"
        case .number: "1.circle"
        case .mosaic: "checkerboard.rectangle"
        case .cover: "rectangle.fill"
        }
    }
    var freehand: Bool { self == .pen || self == .highlighter }
    var usesColor: Bool { self != .mosaic && self != .cover }
}

enum ShotInk: String, CaseIterable, Identifiable, Codable {
    case red, orange, green, blue, purple, white, black
    var id: String { rawValue }
    var rgb: Int {
        switch self {
        case .red: 0xf84242
        case .orange: 0xffb121
        case .green: 0x17c675
        case .blue: 0x1785ff
        case .purple: 0xa759fa
        case .white: 0xffffff
        case .black: 0x141622
        }
    }
    var color: NSColor {
        NSColor(srgbRed:CGFloat(rgb >> 16)/255, green:CGFloat((rgb >> 8) & 255)/255, blue:CGFloat(rgb & 255)/255, alpha:1)
    }
}

struct ShotMark: Codable, Equatable {
    let tool: ShotTool
    let ink: ShotInk
    let weight: CGFloat
    var points: [CGPoint]
    var text = ""
    var start: CGPoint { points.first ?? .zero }
    var end: CGPoint { points.last ?? .zero }
    var box: CGRect { CGRect(x:min(start.x,end.x),y:min(start.y,end.y),width:abs(start.x-end.x),height:abs(start.y-end.y)) }
    var visible: Bool {
        switch tool {
        case .text, .number: !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        case .pen, .highlighter: !points.isEmpty
        case .arrow: hypot(end.x-start.x,end.y-start.y) >= 2
        default: box.width >= 1 && box.height >= 1
        }
    }
    func valid(in bounds: CGRect) -> Bool {
        (0.4...256).contains(weight) && (1...30000).contains(points.count) && text.utf8.count <= 4096 &&
        points.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.x >= 0 && $0.x <= bounds.width && $0.y >= 0 && $0.y <= bounds.height }
    }

    func draw(in ctx: CGContext, base: CGImage) {
        guard visible else { return }
        let color = ink.color
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setStrokeColor(color.cgColor); ctx.setFillColor(color.cgColor)
        ctx.setLineWidth(weight); ctx.setLineCap(.round); ctx.setLineJoin(.round)
        switch tool {
        case .rectangle:
            ctx.stroke(box)
        case .ellipse:
            ctx.strokeEllipse(in:box)
        case .pen, .highlighter:
            let diameter = weight * (tool == .highlighter ? 4 : 1)
            ctx.setLineWidth(diameter)
            if tool == .highlighter { ctx.setAlpha(0.38) }
            if points.count == 1 {
                ctx.fillEllipse(in:CGRect(x:start.x-diameter/2,y:start.y-diameter/2,width:diameter,height:diameter))
            } else {
                ctx.addLines(between:points); ctx.strokePath()
            }
        case .arrow:
            let theta = atan2(end.y-start.y,end.x-start.x)
            let head = min(weight*5, hypot(end.x-start.x,end.y-start.y)*0.55)
            let neck = CGPoint(x:end.x-head*cos(theta),y:end.y-head*sin(theta))
            let w = head*0.49
            ctx.move(to:start); ctx.addLine(to:neck); ctx.strokePath()
            ctx.move(to:end)
            ctx.addLine(to:CGPoint(x:neck.x-w*sin(theta),y:neck.y+w*cos(theta)))
            ctx.addLine(to:CGPoint(x:neck.x+w*sin(theta),y:neck.y-w*cos(theta)))
            ctx.closePath(); ctx.fillPath()
        case .number, .text:
            let number = tool == .number
            let size = weight * (number ? 4.2 : 5.6)
            let foreground: NSColor = (number && (ink == .orange || ink == .white)) ? .black : (number ? .white : color)
            let attributes: [NSAttributedString.Key:Any] = [
                .font: NSFont.systemFont(ofSize:size,weight:number ? .bold : .semibold), .foregroundColor:foreground
            ]
            let string = text as NSString
            let measured = string.size(withAttributes:attributes)
            let bounds = base.shotBounds
            let x = min(max(0, start.x - (number ? measured.width/2 : 0)), max(0,bounds.width-measured.width))
            let y = min(max(0, start.y - measured.height/2), max(0,bounds.height-measured.height))
            if number {
                let diameter = max(weight*7,measured.width+weight*2)
                ctx.fillEllipse(in:CGRect(x:x+(measured.width-diameter)/2,y:y+(measured.height-diameter)/2,width:diameter,height:diameter))
            } else {
                ctx.setShadow(offset:CGSize(width:0,height:-weight*0.22),blur:weight*0.8,color:NSColor.black.withAlphaComponent(0.55).cgColor)
            }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext:ctx,flipped:false)
            string.draw(at:CGPoint(x:x,y:y),withAttributes:attributes)
            NSGraphicsContext.restoreGraphicsState()
        case .cover:
            Self.cover(box.integral,in:ctx)
        case .mosaic:
            let r = box.integral.intersection(base.shotBounds)
            guard !r.isNull, !r.isEmpty else { return }
            // Crop before resampling. Never interpolate or leave translucent edges.
            let crop = CGRect(x:r.minX,y:base.shotBounds.height-r.maxY,width:r.width,height:r.height)
            let block = max(10, weight*3)
            let w = max(1,Int(r.width / block)), h = max(1,Int(r.height / block))
            Self.cover(r,in:ctx)
            guard let part = base.cropping(to:crop), let little = ShotDrawing.context(width:w,height:h) else { return }
            little.interpolationQuality = .high
            little.draw(part,in:CGRect(x:0,y:0,width:w,height:h))
            guard let reduced = little.makeImage() else { return }
            ctx.interpolationQuality = .none
            ctx.draw(reduced,in:r)
        }
    }
    private static func cover(_ r:CGRect,in ctx:CGContext) {
        ctx.setShouldAntialias(false)
        ctx.setFillColor(CGColor(srgbRed:0.065,green:0.07,blue:0.09,alpha:1))
        ctx.fill(r)
    }
}

extension CGImage {
    var shotBounds: CGRect { CGRect(x:0,y:0,width:width,height:height) }
}

struct ShotHistory {
    private(set) var marks: [ShotMark] = []
    private(set) var redo: [ShotMark] = []
    init(marks: [ShotMark] = []) { self.marks = marks }
    mutating func add(_ mark: ShotMark) {
        guard mark.visible else { return }
        marks.append(mark)
        redo.removeAll()
    }
    mutating func undoLast() { if let mark = marks.popLast() { redo.append(mark) } }
    mutating func redoLast() { if let mark = redo.popLast() { marks.append(mark) } }
    var nextNumber: Int { marks.filter { $0.tool == .number }.count + 1 }
}

enum ShotDrawing {
    static func context(width:Int,height:Int) -> CGContext? {
        guard width > 0, height > 0, width <= ShotRaster.maxPixels / height else { return nil }
        return CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:0,
                         space:CGColorSpace(name:CGColorSpace.sRGB)!,
                         bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
    }
    static func draw(_ base:CGImage, marks:[ShotMark], into ctx:CGContext) {
        ctx.saveGState()
        ctx.clip(to:base.shotBounds)
        ctx.draw(base,in:base.shotBounds)
        // An opaque mask always wins, including over a later mosaic of the same pixels.
        for mark in marks where mark.tool != .cover { mark.draw(in:ctx,base:base) }
        for mark in marks where mark.tool == .cover { mark.draw(in:ctx,base:base) }
        ctx.restoreGState()
    }
    static func render(_ base:CGImage,marks:[ShotMark]) throws -> CGImage {
        guard !marks.isEmpty else { return base }
        guard valid(marks,in:base), let ctx = context(width:base.width,height:base.height) else { throw ShotRaster.invalid }
        draw(base,marks:marks,into:ctx)
        guard let image = ctx.makeImage() else { throw ShotRaster.invalid }
        return image
    }
    static func valid(_ marks:[ShotMark],in image:CGImage) -> Bool {
        marks.count <= 1000 && marks.allSatisfy { $0.valid(in:image.shotBounds) && $0.visible }
            && marks.reduce(0) { $0 + $1.points.count } <= 200_000
    }
}

/// A flattened PNG is the sole transferable file. Local sidecars are keyed by
/// the PNG digest and scoped to the destination, so identical private/public
/// exports can never silently share their originals.
struct ShotLayers: Codable {
    let original: String
    let output: String
    let marks: [ShotMark]
    let version: Int
}

extension ShotStorage {
    private func layerURL(_ id:String, _ destination:ShotDestination) -> URL {
        layers.appendingPathComponent(destination.rawValue + "-" + id).appendingPathExtension("json")
    }
    private func sourceURL(_ id:String, _ destination:ShotDestination) -> URL {
        layers.appendingPathComponent(destination.rawValue + "-" + id).appendingPathExtension("png")
    }

    func saveLayers(original:Data, result:Data, marks:[ShotMark], to destination:ShotDestination) throws {
        guard destination != .temporary, !marks.isEmpty else { return }
        let base = try ShotRaster.image(original), flat = try ShotRaster.image(result)
        guard base.shotBounds == flat.shotBounds, ShotDrawing.valid(marks,in:base) else { throw ShotRaster.invalid }
        let input = ShotRaster.digest(original), output = ShotRaster.digest(result)
        let json = layerURL(output,destination)
        let data = try JSONEncoder().encode(ShotLayers(original:input,output:output,marks:marks,version:1))
        guard data.count <= 16*1024*1024 else { throw ShotRaster.invalid }
        try prepare(layers)
        let source = sourceURL(input,destination)
        if FileManager.default.fileExists(atPath:json.path) {
            guard let old = try? JSONDecoder().decode(ShotLayers.self,from:ShotRaster.load(json)),
                  old.original == input && old.marks == marks else {
                throw CaptureFailure(message:"相同成图已有独立图层，已保留较早版本")
            }
        }
        let alreadySaved = FileManager.default.fileExists(atPath:source.path)
        if alreadySaved {
            guard (try? source.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink) == false,
                  try ShotRaster.load(source) == original else {
                throw CaptureFailure(message:"本机图层底图校验失败")
            }
        } else { try Self.create(original,at:source) }
        do {
            if !FileManager.default.fileExists(atPath:json.path) { try Self.create(data,at:json) }
        } catch {
            if !alreadySaved { try? FileManager.default.removeItem(at:source) }
            throw error
        }
    }

    func reopen(_ result:Data, destination:ShotDestination) -> (Data,[ShotMark])? {
        guard destination != .temporary else { return nil }
        let id = ShotRaster.digest(result), json = layerURL(id,destination)
        guard owns(json), let fileSize = try? json.resourceValues(forKeys:[.fileSizeKey]).fileSize,
              fileSize <= 16*1024*1024,
              let data = try? ShotRaster.load(json),
              let saved = try? JSONDecoder().decode(ShotLayers.self,from:data), saved.version == 1, saved.output == id,
              saved.original.count == 64, saved.original.allSatisfy({ $0.isHexDigit }) else { return nil }
        let source = sourceURL(saved.original,destination)
        guard owns(source), let original = try? ShotRaster.load(source),
              ShotRaster.digest(original) == saved.original, let image = try? ShotRaster.image(original),
              let flat = try? ShotRaster.image(result), flat.shotBounds == image.shotBounds,
              ShotDrawing.valid(saved.marks,in:image) else { return nil }
        return (original,saved.marks)
    }
}
