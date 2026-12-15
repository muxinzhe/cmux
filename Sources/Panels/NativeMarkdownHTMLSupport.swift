import AppKit
import Foundation
import libxml2

/// Pure-native, zero-WebKit HTML fragment parser backed by macOS system `libxml2`.
/// Handles inline HTML tags, HTML tables, `<div align="center">`, `<details>/<summary>`,
/// `<img width="..." height="...">`, `<kbd>`, `<mark>`, `<sup>`/`<sub>`, `<span style="color:...">`,
/// and automatic HTML entity decoding in microseconds off the main thread.
enum NativeMarkdownHTMLParser {
    struct Node {
        enum Kind {
            case element(name: String, attributes: [String: String], children: [Node])
            case text(String)
        }
        let kind: Kind
    }

    /// Parses an HTML fragment into a lightweight Swift DOM tree using `libxml2`.
    /// Uses `HTML_PARSE_NONET` so no external DTD/network calls ever happen.
    static func parseFragment(_ html: String) -> [Node] {
        let wrapped = "<!DOCTYPE html><html><body>\(html)</body></html>"
        let utf8 = Array(wrapped.utf8)
        let options = Int32(
            HTML_PARSE_RECOVER.rawValue
                | HTML_PARSE_NOERROR.rawValue
                | HTML_PARSE_NOWARNING.rawValue
                | HTML_PARSE_NONET.rawValue
        )

        let doc: htmlDocPtr? = utf8.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return nil }
            return base.withMemoryRebound(to: CChar.self, capacity: buf.count) { chars in
                htmlReadMemory(chars, Int32(buf.count), nil, "UTF-8", options)
            }
        }
        guard let doc else { return [] }
        defer { xmlFreeDoc(doc) }

        guard let root = xmlDocGetRootElement(doc) else { return [] }
        let body = findElement(named: "body", in: root) ?? root
        return convertChildren(of: body)
    }

    /// Inspects a single HTML block to see if it is a standalone opening alignment container
    /// (such as `<div align="center">` or `<center>` with no matching close tag in the same block),
    /// which GitHub READMEs commonly wrap around Markdown blocks separated by blank lines.
    static func standaloneContainerAlignmentOpen(_ rawHTML: String) -> NSTextAlignment? {
        let trimmed = rawHTML.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<"), !trimmed.hasPrefix("</"), !trimmed.hasPrefix("<!--") else {
            return nil
        }
        // Only treat as standalone open if there is a single tag and no closing tag.
        guard let closeBracket = trimmed.firstIndex(of: ">"),
              trimmed.index(after: closeBracket) == trimmed.endIndex,
              !trimmed.hasSuffix("/>") else {
            return nil
        }
        let inner = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = inner.lowercased()
        if lower == "center" { return .center }
        guard lower.hasPrefix("div") || lower.hasPrefix("p ") || lower.hasPrefix("p\t") else {
            return nil
        }
        let nodes = parseFragment(trimmed + "</div>")
        if case let .element(_, attrs, _) = nodes.first?.kind {
            return parseAlignment(from: attrs)
        }
        return nil
    }

    static func isStandaloneContainerClose(_ rawHTML: String) -> Bool {
        let lower = rawHTML.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "</div>" || lower == "</p>" || lower == "</center>"
    }

    static func parseAlignment(from attrs: [String: String]) -> NSTextAlignment? {
        if let align = attrs["align"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            switch align {
            case "center": return .center
            case "right": return .right
            case "left": return .left
            default: break
            }
        }
        if let style = attrs["style"]?.lowercased() {
            for decl in style.split(separator: ";") {
                let kv = decl.split(separator: ":", maxSplits: 1)
                guard kv.count == 2 else { continue }
                let key = kv[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let val = kv[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if key == "text-align" {
                    switch val {
                    case "center": return .center
                    case "right": return .right
                    case "left": return .left
                    default: break
                    }
                }
            }
        }
        return nil
    }

    static func parseColor(from attrs: [String: String]) -> NSColor? {
        if let direct = attrs["color"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let color = parseCSSColor(direct) {
            return color
        }
        if let style = attrs["style"] {
            for decl in style.split(separator: ";") {
                let kv = decl.split(separator: ":", maxSplits: 1)
                guard kv.count == 2 else { continue }
                let key = kv[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let val = kv[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if key == "color", let color = parseCSSColor(val) {
                    return color
                }
            }
        }
        return nil
    }

    static func parseDimension(_ raw: String?) -> CGFloat? {
        guard let raw else { return nil }
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "px", with: "")
        guard let value = Double(cleaned), value > 0, value.isFinite else { return nil }
        return CGFloat(value)
    }

    static func parseCSSColor(_ raw: String) -> NSColor? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("#") {
            let hex = String(s.dropFirst())
            var value: UInt64 = 0
            guard Scanner(string: hex).scanHexInt64(&value) else { return nil }
            if hex.count == 6 {
                return NSColor(
                    red: CGFloat((value >> 16) & 0xFF) / 255.0,
                    green: CGFloat((value >> 8) & 0xFF) / 255.0,
                    blue: CGFloat(value & 0xFF) / 255.0,
                    alpha: 1.0
                )
            } else if hex.count == 3 {
                let r = CGFloat((value >> 8) & 0xF) / 15.0
                let g = CGFloat((value >> 4) & 0xF) / 15.0
                let b = CGFloat(value & 0xF) / 15.0
                return NSColor(red: r, green: g, blue: b, alpha: 1.0)
            }
        }
        switch s {
        case "red": return .systemRed
        case "green": return .systemGreen
        case "blue": return .systemBlue
        case "orange": return .systemOrange
        case "yellow": return .systemYellow
        case "purple": return .systemPurple
        case "pink": return .systemPink
        case "teal", "cyan": return .systemTeal
        case "gray", "grey": return .secondaryLabelColor
        case "brown": return .systemBrown
        default: return nil
        }
    }

    // MARK: - libxml2 Tree Conversion

    private static func findElement(named target: String, in node: xmlNodePtr) -> xmlNodePtr? {
        var current: xmlNodePtr? = node
        while let n = current {
            if n.pointee.type == XML_ELEMENT_NODE,
               let namePtr = n.pointee.name,
               String(cString: namePtr).lowercased() == target {
                return n
            }
            if let child = n.pointee.children, let found = findElement(named: target, in: child) {
                return found
            }
            current = n.pointee.next
        }
        return nil
    }

    private static func convertChildren(of parent: xmlNodePtr) -> [Node] {
        var result: [Node] = []
        var child = parent.pointee.children
        while let current = child {
            switch current.pointee.type {
            case XML_ELEMENT_NODE:
                if let namePtr = current.pointee.name {
                    let name = String(cString: namePtr).lowercased()
                    if name != "script" && name != "style" {
                        let attrs = extractAttributes(from: current)
                        let children = convertChildren(of: current)
                        result.append(Node(kind: .element(name: name, attributes: attrs, children: children)))
                    }
                }
            case XML_TEXT_NODE, XML_CDATA_SECTION_NODE:
                if let contentPtr = xmlNodeGetContent(current) {
                    let text = String(cString: contentPtr)
                    xmlFree(contentPtr)
                    if !text.isEmpty {
                        result.append(Node(kind: .text(text)))
                    }
                }
            default:
                // Skip comments, processing instructions, etc.
                break
            }
            child = current.pointee.next
        }
        return result
    }

    private static func extractAttributes(from node: xmlNodePtr) -> [String: String] {
        var attrs: [String: String] = [:]
        var prop = node.pointee.properties
        while let currentProp = prop {
            if let namePtr = currentProp.pointee.name {
                let key = String(cString: namePtr).lowercased()
                let value: String
                if let valPtr = xmlNodeListGetString(node.pointee.doc, currentProp.pointee.children, 1) {
                    value = String(cString: valPtr)
                    xmlFree(valPtr)
                } else {
                    value = ""
                }
                attrs[key] = value
            }
            prop = currentProp.pointee.next
        }
        return attrs
    }
}
