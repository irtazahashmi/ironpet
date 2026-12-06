import Foundation

/// A family or close relation of the user, kept as a link from the `me` page to the person's page. The link's type names what the person
/// is to the user: a `son` link from `me` to Leo says Leo is the user's son. Relations between other people are not kept this way.
package enum FamilyRelation: String, CaseIterable, Sendable {
    case spouse, wife, husband, partner
    case child, son, daughter
    case parent, mother, father
    case sibling, brother, sister

    /// The relation as a heading word: "Son".
    package var label: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

    /// What the user is to a person who has this relation to them, as far as the relation tells. A brother's sibling is the user,
    /// whose own gender the relation does not give.
    package var inverse: FamilyRelation {
        switch self {
        case .spouse, .wife, .husband: return .spouse
        case .partner: return .partner
        case .child, .son, .daughter: return .parent
        case .parent, .mother, .father: return .child
        case .sibling, .brother, .sister: return .sibling
        }
    }

    /// Which end of a link the relation describes.
    package enum Holder: Equatable, Sendable {
        /// "son", "is_son": the end that is not the user, however the model ordered the ends.
        case other
        /// "son_of", "married_to": the link's source.
        case source
        /// "has_son": the link's target.
        case target
    }

    /// The relation a link type names, also in the forms a model writes: "son", "is_son", "son_of", "has_son", "married_to".
    package static func parse(_ type: String) -> (relation: FamilyRelation, holder: Holder)? {
        var word = type.lowercased()
        var holder = Holder.other
        if word.hasPrefix("is_") { word.removeFirst(3) }
        if word.hasPrefix("has_") { word.removeFirst(4); holder = .target }
        if word == "married_to" { return holder == .other ? (.spouse, .source) : nil }
        if word.hasSuffix("_of") {
            guard holder == .other else { return nil }
            word.removeLast(3)
            holder = .source
        }
        return FamilyRelation(rawValue: aliases[word] ?? word).map { ($0, holder) }
    }

    private static let aliases = ["kid": "child", "mom": "mother", "mum": "mother", "dad": "father", "girlfriend": "partner",
                                  "boyfriend": "partner"]

    /// A link the reflection pass named between the user (`user`, the `me` page's id) and another page, as the person's relation to
    /// the user. Nil when the type is not a family relation or neither end is the user. "me son Leo", "Leo son me", "Leo son_of me" and
    /// "me has_son Leo" all say Leo is the user's son; "me son_of Leo" says the user is Leo's son, so Leo is their parent.
    package static func toUser(from: String, type: String, to: String, user: String = "me") -> (person: String, relation: FamilyRelation)? {
        guard from != to, from == user || to == user, let (relation, holder) = parse(type) else { return nil }
        let person = from == user ? to : from
        let userHolds = (holder == .source && from == user) || (holder == .target && to == user)
        return (person, userHolds ? relation.inverse : relation)
    }
}
