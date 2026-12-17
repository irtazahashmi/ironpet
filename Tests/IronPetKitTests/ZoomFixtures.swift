import Foundation
@testable import IronPetKit

/// Zoom windows saved from real calls with the Accessibility dump script, reduced to the element lines a roster needs.
/// Every person's name is invented: Mara Lindqvist is the user of the Mac, and "Tomas Berg" and "Tomás Berg" are two different
/// people who differ only by an accent. Nothing but names, microphone state, video state and rectangles was kept.
enum ZoomFixtures {
    /// Speaker view with three people. The large tile is the person Zoom promoted: Tomás Berg, who is talking.
    static let speakerView = """
    windows: 2
    === window 0 ===
    Role=AXWindow | Subrole=AXStandardWindow | Identifier=zm.meeting.window.main | Title=Zoom Meeting | RoleDescription=standard window | Focused=1 | Position=(0,31) | Size=3440x1409
      Role=AXTabGroup | Description=Tomás Berg, Computer audio unmuted | RoleDescription=Video render | Focused=0 | Position=(612,193) | Size=2216x1247
        Role=AXImage | RoleDescription=profile image | Focused=0 | Position=(1520,616) | Size=400x400
        Role=AXButton | Description=Tomás Berg | RoleDescription=text | Focused=0 | Position=(617,1409) | Size=148x26
      Role=AXTabGroup | Description=Tomas Berg, Computer audio muted, Video off | RoleDescription=Video render | Focused=0 | Position=(1640,89) | Size=160x90
        Role=AXImage | RoleDescription=profile image | Focused=0 | Position=(1693,107) | Size=54x54
        Role=AXButton | Description=Tomas Berg | RoleDescription=text | Focused=0 | Position=(1642,159) | Size=138x18
      Role=AXTabGroup | Description=Mara Lindqvist, Computer audio muted, Video on | RoleDescription=Video render | Focused=0 | Position=(1474,89) | Size=160x90
        Role=AXButton | Description=Mara Lindqvist | RoleDescription=text | Focused=0 | Position=(1476,159) | Size=138x18
      Role=AXTabGroup | Description=Tomás Berg, Computer audio unmuted, Video off | RoleDescription=Video render | Focused=0 | Position=(1806,89) | Size=160x90
        Role=AXImage | RoleDescription=profile image | Focused=0 | Position=(1859,107) | Size=54x54
        Role=AXButton | Description=Tomás Berg | RoleDescription=text | Focused=0 | Position=(1808,159) | Size=138x18
      Role=AXButton | Identifier=audio | Description=Unmute my audio | RoleDescription=button | Focused=0 | Position=(3,1381) | Size=90x56
      Role=AXButton | Identifier=leave | Description=Leave | RoleDescription=button | Focused=0 | Position=(3355,1381) | Size=82x56
    === window 1 ===
    Role=AXWindow | Subrole=AXStandardWindow | Title=Zoom Workplace | RoleDescription=standard window | Focused=0 | Position=(735,149) | Size=1280x960
      Role=AXButton | Description=Zoom, Mara Lindqvist, In a Zoom Meeting, Pro account | RoleDescription=collapsed,Menu button | Focused=0 | Position=(1974,158) | Size=34x34
    """

    /// Gallery view of three people, no screen share. Nobody has a microphone on.
    static let galleryThree = """
    windows: 2
    === window 0 ===
    Role=AXWindow | Subrole=AXStandardWindow | Identifier=zm.meeting.window.main | Title=Zoom Meeting | RoleDescription=standard window | Focused=1 | Position=(0,31) | Size=3440x1409
      Role=AXTabGroup | Description=Tomás Berg, Computer audio muted, Video off | RoleDescription=Video render | Focused=0 | Position=(597,99) | Size=1120x630
        Role=AXImage | RoleDescription=profile image | Focused=0 | Position=(968,225) | Size=378x378
        Role=AXButton | Description=Tomás Berg | RoleDescription=text | Focused=0 | Position=(602,698) | Size=148x26
      Role=AXTabGroup | Description=Mara Lindqvist, Computer audio muted, Video on | RoleDescription=Video render | Focused=0 | Position=(1723,99) | Size=1120x630
        Role=AXButton | Description=Mara Lindqvist | RoleDescription=text | Focused=0 | Position=(1728,698) | Size=148x26
      Role=AXTabGroup | Description=Tomas Berg, Computer audio muted, Video off | RoleDescription=Video render | Focused=0 | Position=(1160,735) | Size=1120x630
        Role=AXImage | RoleDescription=profile image | Focused=0 | Position=(1531,861) | Size=378x378
        Role=AXButton | Description=Tomas Berg | RoleDescription=text | Focused=0 | Position=(1165,1334) | Size=148x26
      Role=AXButton | Identifier=audio | Description=Unmute my audio | RoleDescription=button | Focused=0 | Position=(3,1381) | Size=90x56
      Role=AXButton | Identifier=leave | Description=End | RoleDescription=button | Focused=0 | Position=(3355,1381) | Size=82x56
    === window 1 ===
    Role=AXWindow | Subrole=AXStandardWindow | Title=Zoom Workplace | RoleDescription=standard window | Focused=0 | Position=(735,149) | Size=1280x960
      Role=AXButton | Description=Zoom, Mara Lindqvist, In a Zoom Meeting, Pro account | RoleDescription=collapsed,Menu button | Focused=0 | Position=(1974,158) | Size=34x34
    """

    /// Side-by-side gallery with a shared screen. Five participants in a strip of small tiles. Ines Duarte has a microphone on.
    static let galleryWithShare = """
    windows: 3
    === window 0 ===
    Role=AXWindow | Subrole=AXSystemDialog | Title=zoom annotation entrypoint | RoleDescription=system dialog | Focused=0 | Position=(10,1316) | Size=56x56
      Role=AXButton | Description=Annotate, current location: left-bottom corner | RoleDescription=button | Focused=0 | Position=(13,1319) | Size=50x50
    === window 1 ===
    Role=AXWindow | Subrole=AXStandardWindow | Identifier=zm.meeting.window.main | Title=Zoom Meeting | RoleDescription=standard window | Focused=1 | Position=(0,31) | Size=3440x1409
      Role=AXUnknown | Description=Share content | RoleDescription=unknown | Focused=0 | Position=(0,95) | Size=3220x1345
      Role=AXTabGroup | Description=Ines Duarte, Computer audio unmuted, Video on | Help=Press Control+Command+Arrow key to move order | RoleDescription=Video render | Focused=0 | Position=(3254,386) | Size=160x90
        Role=AXButton | Description=Ines Duarte | RoleDescription=text | Focused=0 | Position=(3256,456) | Size=108x18
      Role=AXTabGroup | Description=Mara Lindqvist, Computer audio unmuted, Video off | Help=Press Control+Command+Arrow key to move order | RoleDescription=Video render | Focused=0 | Position=(3254,290) | Size=160x90
        Role=AXImage | RoleDescription=profile image | Focused=0 | Position=(3307,308) | Size=54x54
        Role=AXButton | Description=Mara Lindqvist | RoleDescription=text | Focused=0 | Position=(3256,360) | Size=124x18
      Role=AXTabGroup | Description=Jonas Ekholm, Computer audio muted, Video on, Reaction: 👍 | Help=Press Control+Command+Arrow key to move order | RoleDescription=Video render | Focused=0 | Position=(3254,482) | Size=160x90
        Role=AXButton | Description=Jonas Ekholm | RoleDescription=text | Focused=0 | Position=(3256,552) | Size=100x18
      Role=AXTabGroup | Description=Sofia Marek, Computer audio muted, Video off | Help=Press Control+Command+Arrow key to move order | RoleDescription=Video render | Focused=0 | Position=(3254,578) | Size=160x90
        Role=AXImage | RoleDescription=profile image | Focused=0 | Position=(3307,596) | Size=54x54
        Role=AXButton | Description=Sofia Marek | RoleDescription=text | Focused=0 | Position=(3256,648) | Size=111x18
      Role=AXTabGroup | Description=Tomas Berg, Computer audio muted, Video off | Help=Press Control+Command+Arrow key to move order | RoleDescription=Video render | Focused=0 | Position=(3254,962) | Size=160x90
        Role=AXButton | Description=Tomas Berg | RoleDescription=text | Focused=0 | Position=(3256,1032) | Size=118x18
      Role=AXButton | Identifier=audio | Description=Mute my audio | RoleDescription=button | Focused=0 | Position=(3,1381) | Size=90x56
      Role=AXButton | Description=View options, Side-by-side: Gallery | RoleDescription=collapsed, menu button | Focused=0 | Position=(3395,40) | Size=34x34
    === window 2 ===
    Role=AXWindow | Subrole=AXStandardWindow | Title=Zoom Workplace | RoleDescription=standard window | Focused=0 | Position=(735,149) | Size=1280x960
      Role=AXButton | Description=Zoom, Mara Lindqvist, In a Zoom Meeting, Pro account | RoleDescription=collapsed,Menu button | Focused=0 | Position=(2319,153) | Size=34x34
    """

    /// Reads the dump format into `CallNode` trees, one per window. Two spaces of indent per level.
    static func windows(_ dump: String) -> [CallNode] {
        var roots: [CallNode] = []
        var stack: [(depth: Int, node: CallNode)] = []
        func close(to depth: Int) {
            while let last = stack.last, last.depth >= depth {
                stack.removeLast()
                if stack.isEmpty { roots.append(last.node) } else { stack[stack.count - 1].node.children.append(last.node) }
            }
        }
        for raw in dump.split(separator: "\n", omittingEmptySubsequences: true) {
            if raw.hasPrefix("windows:") { continue }
            if raw.hasPrefix("=== window") { close(to: 0); continue }
            let indent = raw.prefix { $0 == " " }.count / 2
            var fields: [String: String] = [:]
            for part in raw.drop(while: { $0 == " " }).components(separatedBy: " | ") {
                guard let eq = part.firstIndex(of: "=") else { continue }
                fields[String(part[..<eq])] = String(part[part.index(after: eq)...])
            }
            var node = CallNode(role: fields["Role"].map { $0.hasPrefix("AX") ? String($0.dropFirst(2)) : $0 } ?? "?",
                                identifier: fields["Identifier"], description: fields["Description"])
            if let position = fields["Position"]?.trimmingCharacters(in: CharacterSet(charactersIn: "()")).split(separator: ",").compactMap({ Double($0) }), position.count == 2 {
                node.x = position[0]; node.y = position[1]
            }
            if let size = fields["Size"]?.split(separator: "x").compactMap({ Double($0) }), size.count == 2 {
                node.width = size[0]; node.height = size[1]
            }
            close(to: indent)
            stack.append((indent, node))
        }
        close(to: 0)
        return roots
    }
}
