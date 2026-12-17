import Foundation

/// What the user is asked before the agent presses a button that pays: the total on the page and the shop. The total comes from the
/// text of the window at the time of the question. The shop is the host of the page, which the page cannot change, and not its title,
/// which it can. Outside a browser it is the name of the app.
package struct DesktopPayment: Equatable {
    /// The total as the page shows it ("€42.10"), or nil when it could not be read or two totals looked equally likely.
    package var total: String?
    package var shop: String

    package init(total: String?, shop: String) {
        self.total = total
        self.shop = shop
    }

    /// The question for a pay button.
    package var question: String {
        guard let total else { return "Pay at \(shop)? I could not read the total on this page, so check it first." }
        return "Pay \(total) at \(shop)?"
    }

    // MARK: Reading

    /// Reads the total and the shop from the text lines of a window. `pageURL` is the address of the page when the window is a browser.
    package static func read(lines: [String], pageURL: String?, app: String) -> DesktopPayment {
        let host = pageURL.map { DesktopStepTitle.host(of: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        return DesktopPayment(total: total(in: lines), shop: host ?? (app.isEmpty ? "this app" : app))
    }

    /// The words that mark a total, best first. A "subtotal" is never one.
    private static let strong = ["order total", "grand total", "total due", "amount due", "total to pay", "to pay", "amount to pay", "total amount",
                                 "gesamtbetrag", "gesamtsumme", "zu zahlen", "total à payer", "montant total", "total a pagar", "importe total",
                                 "totale ordine", "totale da pagare", "totaal te betalen", "ukupno za uplatu", "ukupno za plaćanje"]
    private static let plain = ["total", "totale", "totaal", "gesamt", "summe", "ukupno", "importe"]
    private static let sub = ["subtotal", "sub-total", "sub total", "zwischensumme", "sous-total", "subtotale", "subtotaal", "međuzbir", "medjuzbir", "item total", "items total"]

    private struct Candidate { var rank: Int; var amount: String; var cents: Int? }

    private static let amountPattern = try! NSRegularExpression(
        pattern: #"(?:(?:[€$£¥]|EUR|USD|GBP|CHF|RSD)\s?\d{1,3}(?:[.,\x{202F}\x{00A0} ]\d{3})*(?:[.,]\d{1,2})?|\d{1,3}(?:[.,\x{202F}\x{00A0} ]\d{3})*[.,]\d{1,2}\s?(?:[€$£¥]|EUR|USD|GBP|CHF|RSD|din\.?)?|\d+\s?(?:[€$£¥]|EUR|USD|GBP|CHF|RSD|din\.?))"#,
        options: .caseInsensitive)

    static func amounts(in line: String) -> [String] {
        let range = NSRange(line.startIndex..., in: line)
        return amountPattern.matches(in: line, range: range).compactMap { Range($0.range, in: line).map { String(line[$0]).trimmingCharacters(in: .whitespaces) } }
    }

    /// The amount in cents, with the last separator as the decimal point when one or two digits follow it.
    static func cents(_ amount: String) -> Int? {
        let digits = amount.filter { $0.isNumber || $0 == "." || $0 == "," }
        guard !digits.isEmpty else { return nil }
        var whole = digits, fraction = ""
        if let last = digits.lastIndex(where: { $0 == "." || $0 == "," }) {
            let after = digits[digits.index(after: last)...]
            if after.count <= 2 { whole = String(digits[..<last]); fraction = String(after) }
        }
        let integer = whole.filter(\.isNumber)
        guard let value = Int(integer.isEmpty ? "0" : integer) else { return nil }
        let cents = Int(fraction.padding(toLength: 2, withPad: "0", startingAt: 0)) ?? 0
        return value * 100 + cents
    }

    private static func rank(of line: String) -> Int? {
        let lower = line.lowercased()
        if sub.contains(where: lower.contains) { return nil }
        if strong.contains(where: lower.contains) { return 2 }
        // "Total" as a word of its own, so "totally" or a product name that holds the letters does not count.
        let words = lower.split(whereSeparator: { !$0.isLetter && $0 != "-" }).map(String.init)
        if plain.contains(where: { words.contains($0) }) { return 1 }
        return nil
    }

    /// The total, or nil when there is none or the best-ranked ones differ.
    package static func total(in lines: [String]) -> String? {
        var found: [Candidate] = []
        for (index, line) in lines.enumerated() {
            guard let rank = rank(of: line) else { continue }
            var amounts = Self.amounts(in: line)
            // A label and its amount are often two lines: "Order total" then "€42.10".
            if amounts.isEmpty {
                for next in lines.dropFirst(index + 1).prefix(2) {
                    if self.rank(of: next) != nil || sub.contains(where: next.lowercased().contains) { break }
                    let following = Self.amounts(in: next)
                    if !following.isEmpty { amounts = [following[0]]; break }
                }
            }
            // A line of several amounts is a table row: the last one is the sum.
            if let amount = amounts.last { found.append(Candidate(rank: rank, amount: amount, cents: cents(amount))) }
        }
        guard let best = found.map(\.rank).max() else { return nil }
        let top = found.filter { $0.rank == best }
        let distinct = Set(top.map { $0.cents.map(String.init) ?? $0.amount })
        guard distinct.count == 1 else { return nil }
        return top.last?.amount
    }

    // MARK: Which buttons pay

    /// Labels that pay or order, in the languages the agent is likely to meet. "Add to cart" never matches, and "Checkout" is a step
    /// before the payment, so it keeps its own question.
    private static let payLabels = try! NSRegularExpression(
        pattern: [
            #"pay(?:s|ing|ment)?\b"#, #"buy(?:s|ing)?\b"#, #"purchase"#, #"place (?:your |my |the )?order"#, #"order now"#,
            #"complete (?:your |my |the )?(?:order|purchase)"#, #"confirm (?:your |my |the )?(?:order|purchase)"#,
            #"bezahlen"#, #"jetzt kaufen"#, #"kaufen"#, #"zahlungspflichtig"#, #"bestellung abschlie(?:ß|ss)en"#, #"jetzt bestellen"#,
            #"payer"#, #"acheter"#, #"commander"#, #"valider (?:ma |la )?commande"#, #"confirmer (?:ma |la )?commande"#, #"finaliser (?:ma |la )?commande"#,
            #"pagar"#, #"comprar"#, #"realizar (?:el )?pedido"#, #"confirmar (?:el )?pedido"#, #"finalizar (?:la )?compra"#,
            #"pagare"#, #"paga ora"#, #"acquista"#, #"acquistare"#, #"conferm(?:a|are) (?:l['’]|il )?ordine"#, #"complet(?:a|are) (?:l['’]|il )?ordine"#, #"ordina ora"#,
            #"betalen"#, #"nu betalen"#, #"bestelling plaatsen"#, #"bestelling afronden"#, #"nu kopen"#, #"kopen"#,
            #"plati"#, #"plaćanje"#, #"kupi"#, #"naruči"#, #"poruči"#, #"završi kupovinu"#, #"potvrdi narudžbin[uau]"#,
        ].map { #"(?<![\p{L}])(?:"# + $0 + #")\b"# }.joined(separator: "|"),
        options: .caseInsensitive)

    /// Whether the label of a button pays or orders.
    package static func isPayControl(_ label: String) -> Bool { payWord(in: label) != nil }

    /// The word or phrase in `text` that pays or orders, lower case, or nil.
    package static func payWord(in text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = payLabels.firstMatch(in: text, range: range), let found = Range(match.range, in: text) else { return nil }
        return text[found].lowercased()
    }
}
