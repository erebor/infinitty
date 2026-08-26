import CoreText
import Foundation
import AppKit
import SwiftUI

/// Fonts that Infinitty ships for its interface surfaces.
enum BundledTypography {
    static let interfaceFontFamily = "Bricolage Grotesque"

    private static let interfaceFontResource = "BricolageGrotesque-Variable"

    /// Registers the bundled interface font for this process. AppKit and
    /// SwiftUI then expose it through the normal system font catalog without
    /// installing anything into the user's system font library.
    static func registerInterfaceFont() {
        guard let url = Bundle.infinittyResourceURL(
            forResource: interfaceFontResource,
            withExtension: "ttf",
            subdirectory: "Fonts") else {
            return
        }

        _ = CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
    }
}

/// One AppKit font resolver for every native surface. SwiftUI gets the same
/// family from `UISurfaceTheme`; this keeps controls created outside SwiftUI
/// (files, browser chrome, titlebar and settings) on that exact family too.
enum InterfaceTypography {
    static let defaultPointSize: CGFloat = 14
    static let menuPointSize: CGFloat = 12

    /// Font.Weight corresponding to a Bricolage Grotesque style name.
    /// Enables SwiftUI to apply the correct weight even when a named face is
    /// selected, since `.weight()` is absolute and would otherwise override it.
    static func fontWeight(for style: String?) -> Font.Weight {
        guard let style = style?.trimmingCharacters(in: .whitespacesAndNewlines),
              !style.isEmpty else { return .regular }
        switch style.lowercased() {
        case "medium": return .medium
        case "semibold", "semi-bold": return .semibold
        case "bold": return .bold
        case "extrabold", "extra-bold", "heavy": return .heavy
        case "black": return .black
        default: return .regular
        }
    }

    /// PostScript name of the real face `style` names inside `family`, or the
    /// family itself when the style is absent or unmatched.
    ///
    /// Variable families such as Bricolage Grotesque expose their weights as
    /// named instances, and `NSFontDescriptor`'s weight trait is silently
    /// ignored for them — asking for `.semibold` returns Regular. Selecting
    /// the instance by name is therefore the only mechanism that actually
    /// changes weight, so callers resolve a face rather than a weight.
    static func faceName(family: String?, style: String?) -> String? {
        let trimmedFamily = family?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmedFamily, !trimmedFamily.isEmpty else { return nil }
        let trimmedStyle = style?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmedStyle, !trimmedStyle.isEmpty,
              trimmedStyle.caseInsensitiveCompare("Regular") != .orderedSame
        else { return trimmedFamily }
        let members = NSFontManager.shared
            .availableMembers(ofFontFamily: trimmedFamily) ?? []
        for member in members {
            guard let postScript = member[0] as? String,
                  let name = member.count > 1 ? member[1] as? String : nil,
                  name.caseInsensitiveCompare(trimmedStyle) == .orderedSame
            else { continue }
            return postScript
        }
        return trimmedFamily
    }

    static func appKitFont(
        family: String?,
        size: CGFloat,
        weight: NSFont.Weight = .regular,
        style: String? = nil
    ) -> NSFont {
        let pointSize = size.isFinite && size > 0 ? size : defaultPointSize
        let resolved = faceName(family: family, style: style)
        guard let resolved, let base = NSFont(name: resolved, size: pointSize) else {
            return .systemFont(ofSize: pointSize, weight: weight)
        }
        // A configured face already carries its own weight. Only synthesize
        // emphasis when the caller asked for bold on the family's plain face.
        guard style == nil || style?.isEmpty == true else { return base }
        let needsBold = weight == .bold || weight == .semibold
            || weight == .heavy || weight == .black
        return needsBold
            ? NSFontManager.shared.convert(base, toHaveTrait: .boldFontMask)
            : base
    }

    static func appKitFont(family: String?, replacing original: NSFont, style: String? = nil) -> NSFont {
        let traits = original.fontDescriptor.symbolicTraits
        let weight: NSFont.Weight = traits.contains(.bold) ? .semibold : .regular
        var replacement = appKitFont(
            family: family, size: original.pointSize, weight: weight, style: style)
        if traits.contains(.italic) {
            replacement = NSFontManager.shared.convert(
                replacement, toHaveTrait: .italicFontMask)
        }
        return replacement
    }

    static func replacingFonts(
        in value: NSAttributedString,
        family: String?,
        style: String? = nil
    ) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: value)
        guard result.length > 0 else { return result }
        let fullRange = NSRange(location: 0, length: result.length)
        result.enumerateAttribute(.font, in: fullRange) { attribute, range, _ in
            guard let original = attribute as? NSFont else { return }
            result.addAttribute(
                .font,
                value: appKitFont(family: family, replacing: original, style: style),
                range: range)
        }
        return result
    }
}

/// Applies the selected interface family to AppKit controls already in a
/// surface. Text views that are read-only previews or terminal/code editors
/// deliberately keep their content font; editable text views (composer,
/// rename and browser annotation fields) follow the interface family.
extension NSView {
    func applyInterfaceFontRecursively(_ family: String?, style: String? = nil) {
        if self is NSTextView {
            if let textView = self as? NSTextView, textView.isEditable {
                textView.font = InterfaceTypography.appKitFont(
                    family: family, size: textView.font?.pointSize ?? InterfaceTypography.defaultPointSize,
                    style: style)
            }
            return
        }

        // Never walk into WebKit's private view tree. The page owns its own
        // typography; only the native browser chrome should inherit this font.
        if NSStringFromClass(type(of: self)).contains("WKWebView") { return }

        if let field = self as? NSTextField {
            let original = field.font ?? .systemFont(ofSize: InterfaceTypography.defaultPointSize)
            field.font = InterfaceTypography.appKitFont(family: family, replacing: original, style: style)
            if field.allowsEditingTextAttributes, field.attributedStringValue.length > 0 {
                field.attributedStringValue = InterfaceTypography.replacingFonts(
                    in: field.attributedStringValue, family: family, style: style)
            }
        }

        if let button = self as? NSButton {
            let original = button.font ?? .systemFont(ofSize: InterfaceTypography.defaultPointSize)
            button.font = InterfaceTypography.appKitFont(family: family, replacing: original, style: style)
            // Assigning attributedTitle silently resets imagePosition (verified:
            // .imageOnly -> .imageLeading). A bare NSButton() ships with the
            // default title "Button", so an icon-only button touched by this
            // pass starts drawing that word next to its symbol. Skip image-only
            // buttons, and restore the position for every other case.
            if button.imagePosition != .imageOnly, button.attributedTitle.length > 0 {
                let imagePosition = button.imagePosition
                button.attributedTitle = InterfaceTypography.replacingFonts(
                    in: button.attributedTitle, family: family)
                button.imagePosition = imagePosition
            }
            button.menu?.applyInterfaceFontRecursively(family)
        }

        if let control = self as? NSControl, let cell = control.cell,
           let original = cell.font {
            cell.font = InterfaceTypography.appKitFont(family: family, replacing: original)
        }

        subviews.forEach { $0.applyInterfaceFontRecursively(family) }
    }
}

/// AppKit menus are not part of an `NSView` hierarchy, so they need the same
/// explicit pass as popovers and titlebar controls. Reapply this whenever a
/// dynamic menu is rebuilt (model pickers do that while providers load).
extension NSMenu {
    func applyInterfaceFontRecursively(_ family: String?, style: String? = nil) {
        for item in items {
            if let title = item.attributedTitle, title.length > 0 {
                let attributed = NSMutableAttributedString(attributedString: title)
                let fullRange = NSRange(location: 0, length: attributed.length)
                var sawFont = false
                attributed.enumerateAttribute(.font, in: fullRange) { value, range, _ in
                    guard let original = value as? NSFont else { return }
                    sawFont = true
                    attributed.addAttribute(
                        .font,
                        value: InterfaceTypography.appKitFont(
                            family: family, replacing: original, style: style),
                        range: range)
                }
                if !sawFont {
                    attributed.addAttribute(
                        .font,
                        value: InterfaceTypography.appKitFont(
                            family: family, size: InterfaceTypography.menuPointSize, style: style),
                        range: fullRange)
                }
                item.attributedTitle = attributed
            } else if !item.title.isEmpty {
                item.attributedTitle = NSAttributedString(
                    string: item.title,
                    attributes: [
                        .font: InterfaceTypography.appKitFont(
                            family: family, size: InterfaceTypography.menuPointSize, style: style)
                    ])
            }
            item.submenu?.applyInterfaceFontRecursively(family, style: style)
        }
    }
}
