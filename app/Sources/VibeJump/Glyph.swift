import AppKit

@MainActor
enum Glyph {
    static var shared: NSImage?
    nonisolated static let maxHeight: CGFloat = 16

    nonisolated static func load(from supportDir: URL) -> NSImage? {
        let dir = supportDir.appendingPathComponent("menubar-icon", isDirectory: true)
        func rep(_ name: String) -> NSBitmapImageRep? {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(name)),
                  let rep = NSBitmapImageRep(data: data), rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return nil }
            return rep
        }
        guard let one = rep("glyph@1x.png"), let two = rep("glyph@2x.png") else { return nil }
        let natural = NSSize(width: one.pixelsWide, height: one.pixelsHigh)
        let size = natural.height > maxHeight ? NSSize(width: natural.width * maxHeight / natural.height, height: maxHeight) : natural
        one.size = size
        two.size = size
        let image = NSImage(size: size)
        image.addRepresentation(one)
        image.addRepresentation(two)
        image.isTemplate = true
        image.accessibilityDescription = "VibeJump"
        return image
    }
}

extension NSImage {
    func tinted(_ color: NSColor, opacity: CGFloat = 1) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            self.draw(in: rect)
            color.withAlphaComponent(opacity).setFill()
            rect.fill(using: .sourceIn)
            return true
        }
        image.accessibilityDescription = accessibilityDescription
        return image
    }
}

struct MenuBarLook: Equatable {
    let attention: CardStatus?
    let title: String

    var tint: NSColor? { attention?.tint }
    var pulses: Bool { attention?.pulses ?? false }

    static func make(cards: [SessionCard], state: LoadState) -> MenuBarLook {
        let attention = CardStatus.mostUrgent(cards)
        if case .failed(_, previous: nil) = state { return MenuBarLook(attention: attention, title: " !") }
        let counted = state.snapshot != nil || !cards.isEmpty
        return MenuBarLook(attention: attention, title: counted ? " \(cards.count)" : "")
    }

    func icon(_ glyph: NSImage) -> NSImage {
        guard let tint else { return glyph }
        return glyph.tinted(tint)
    }

    func attributedTitle(color: NSColor? = nil) -> NSAttributedString {
        var attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)]
        if let color { attributes[.foregroundColor] = color }
        return NSAttributedString(string: title, attributes: attributes)
    }
}
