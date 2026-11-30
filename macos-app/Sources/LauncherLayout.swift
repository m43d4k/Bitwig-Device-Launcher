import AppKit

struct LauncherLayout: Codable, Equatable {
    static let imageHeightRange = 60...220

    var fullScreen = true
    var windowWidth = 760
    var windowHeight = 380
    var windowX = 50
    var windowY = 50
    var safeTop = 0
    var safeBottom = 0
    var tabSize = 13
    var tabY = 0
    var tabMargin = 16
    var imageHeight = 108
    var cardsY = 0
    var cardMargin = 16

    struct Field {
        let title: String
        let key: WritableKeyPath<LauncherLayout, Int>
        let range: ClosedRange<Int>
        var unit = "pt"

        func clamp(_ value: Int) -> Int {
            min(max(value, range.lowerBound), range.upperBound)
        }
    }

    static let windowFields: [Field] = [
        Field(title: "Width", key: \.windowWidth, range: 360...3840),
        Field(title: "Height", key: \.windowHeight, range: 300...2160),
        Field(title: "Horizontal position", key: \.windowX, range: 0...100, unit: "%"),
        Field(title: "Vertical position", key: \.windowY, range: 0...100, unit: "%"),
    ]

    static let tabFields: [Field] = [
        Field(title: "Top margin", key: \.safeTop, range: 0...160),
        Field(title: "Bottom margin", key: \.safeBottom, range: 0...160),
        Field(title: "Tab text size", key: \.tabSize, range: 9...48),
        Field(title: "Tab vertical offset", key: \.tabY, range: -16...120),
        Field(title: "Tab side margin", key: \.tabMargin, range: 0...800),
    ]

    static let cardFields: [Field] = [
        Field(title: "Card side margin", key: \.cardMargin, range: 0...96),
        Field(title: "Image height", key: \.imageHeight, range: imageHeightRange),
        Field(title: "Card vertical offset", key: \.cardsY, range: -14...180),
    ]

    func constrained() -> Self {
        var result = self
        for field in Self.windowFields + Self.tabFields + Self.cardFields {
            result[keyPath: field.key] = field.clamp(self[keyPath: field.key])
        }
        return result
    }

    func frame(screen: NSRect, visible: NSRect) -> NSRect {
        if fullScreen { return screen }
        let width = min(CGFloat(windowWidth), visible.width)
        let height = min(CGFloat(windowHeight), visible.height)
        return NSRect(
            x: visible.minX + (visible.width - width) * CGFloat(windowX) / 100,
            y: visible.maxY - height - (visible.height - height) * CGFloat(windowY) / 100,
            width: width,
            height: height
        )
    }
}
