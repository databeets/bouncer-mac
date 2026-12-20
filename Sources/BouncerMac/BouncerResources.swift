import AppKit
import Foundation
import SwiftUI

enum BouncerResources {
    private static func resourceURL(name: String, ext: String) -> URL? {
        if let bundleURL = Bundle.main.url(forResource: name, withExtension: ext) {
            return bundleURL
        }

        let fileName = "\(name).\(ext)"
        let executableDir = Bundle.main.executableURL?.deletingLastPathComponent()
        var candidates: [URL] = [
            executableDir?
                .deletingLastPathComponent()
                .appendingPathComponent("Resources", isDirectory: true)
                .appendingPathComponent(fileName),
            executableDir?
                .appendingPathComponent("Resources", isDirectory: true)
                .appendingPathComponent(fileName),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
                .appendingPathComponent("Resources", isDirectory: true)
                .appendingPathComponent(fileName),
        ].compactMap { $0 }

        #if DEBUG
            candidates.append(
                URL(fileURLWithPath: #filePath)
                    .deletingLastPathComponent()
                    .deletingLastPathComponent()
                    .deletingLastPathComponent()
                    .appendingPathComponent("Resources", isDirectory: true)
                    .appendingPathComponent(fileName)
            )
        #endif

        for candidate in candidates where FileManager.default.isReadableFile(atPath: candidate.path) {
            return candidate
        }
        return nil
    }

    static func menuBarTemplateImage() -> NSImage? {
        let image = NSImage(size: NSSize(width: 18, height: 18))
        var loadedCount = 0

        if let url1x = resourceURL(name: "menubar-18", ext: "png"),
           let data1x = try? Data(contentsOf: url1x),
           let rep1x = NSBitmapImageRep(data: data1x)
        {
            rep1x.size = NSSize(width: 18, height: 18)
            image.addRepresentation(rep1x)
            loadedCount += 1
        }

        if let url2x = resourceURL(name: "menubar-36@2x", ext: "png"),
           let data2x = try? Data(contentsOf: url2x),
           let rep2x = NSBitmapImageRep(data: data2x)
        {
            rep2x.size = NSSize(width: 18, height: 18)
            image.addRepresentation(rep2x)
            loadedCount += 1
        }

        guard loadedCount > 0 else { return nil }
        image.isTemplate = true
        return image
    }

    static func menuBarBadgedImage(baseTemplate: NSImage, critical: Bool) -> NSImage {
        let size = NSSize(width: 20, height: 18)
        let badged = NSImage(size: size, flipped: false) { _ in
            let drawRect = NSRect(x: 0, y: 0, width: 18, height: 18)

            // Tint template image with current labelColor so it adapts to Light/Dark menu bar
            if let tinted = baseTemplate.copy() as? NSImage {
                tinted.isTemplate = false
                let tintLayer = NSImage(size: drawRect.size, flipped: false) { rect in
                    tinted.draw(in: rect)
                    NSColor.labelColor.setFill()
                    rect.fill(using: .sourceAtop)
                    return true
                }
                tintLayer.draw(in: drawRect)
            } else {
                baseTemplate.draw(in: drawRect)
            }

            // Crisp status badge dot at top-right
            let dotSize: CGFloat = 6.0
            let dotRect = NSRect(
                x: size.width - dotSize - 0.5,
                y: size.height - dotSize - 0.5,
                width: dotSize,
                height: dotSize
            )
            let dotColor: NSColor = critical ? .systemRed : .systemOrange
            dotColor.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
        badged.isTemplate = false
        return badged
    }

    static func appIconImage(for colorScheme: ColorScheme) -> NSImage? {
        let name = colorScheme == .dark ? "Bouncer-dark" : "Bouncer-light"
        if let url = resourceURL(name: name, ext: "icns"),
           let image = NSImage(contentsOf: url)
        {
            return image
        }
        return nil
    }
}
