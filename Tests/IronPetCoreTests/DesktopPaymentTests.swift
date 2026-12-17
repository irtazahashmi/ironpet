import XCTest
@testable import IronPetCore

final class DesktopPaymentTests: XCTestCase {
    func testTheOrderTotalWinsOverTheSubtotal() {
        XCTAssertEqual(DesktopPayment.total(in: ["Subtotal €38.00", "Shipping €4.10", "Order total €42.10"]), "€42.10")
        XCTAssertEqual(DesktopPayment.total(in: ["Subtotal", "$38.00", "Total", "$42.10"]), "$42.10", "a label and its amount on two lines")
    }

    func testAPlainTotalCountsWhenThereIsNoSubtotalOnly() {
        XCTAssertEqual(DesktopPayment.total(in: ["Items (3)", "Total: 19,90 €"]), "19,90 €")
        XCTAssertNil(DesktopPayment.total(in: ["Subtotal €38.00", "Shipping €4.10"]), "a subtotal is never the total")
    }

    func testTheStrongerLabelWinsOverAPlainTotal() {
        XCTAssertEqual(DesktopPayment.total(in: ["Total (3 items) €38.00", "Grand total €42.10"]), "€42.10")
        XCTAssertEqual(DesktopPayment.total(in: ["Total €38.00", "Amount due €42.10"]), "€42.10")
    }

    func testTwoDifferentTotalsOfTheSameRankMeanNoTotal() {
        XCTAssertNil(DesktopPayment.total(in: ["Order total €42.10", "Order total €57.00"]))
        XCTAssertEqual(DesktopPayment.total(in: ["Order total €42.10", "Order total 42,10 €"]), "42,10 €", "the same amount twice is one total")
    }

    func testALabelWithoutAmountDoesNotTakeTheNextLinesSubtotal() {
        XCTAssertNil(DesktopPayment.total(in: ["Order total", "Subtotal EUR 38.00"]))
    }

    func testNoTotalOnThePage() {
        XCTAssertNil(DesktopPayment.total(in: ["Welcome", "Cart (3)", "Pay now"]))
        XCTAssertNil(DesktopPayment.total(in: []))
    }

    func testTheTotalOfAnotherLanguageIsFound() {
        XCTAssertEqual(DesktopPayment.total(in: ["Zwischensumme 10,00 €", "Gesamtbetrag 12,50 €"]), "12,50 €")
        XCTAssertEqual(DesktopPayment.total(in: ["Ukupno za uplatu: 1.250,00 RSD"]), "1.250,00 RSD")
    }

    func testTheShopIsTheHostOfThePageNotItsTitle() {
        let read = DesktopPayment.read(lines: ["Order total €42.10"], pageURL: "https://www.shop.example/checkout?id=1#x", app: "Safari")
        XCTAssertEqual(read, DesktopPayment(total: "€42.10", shop: "shop.example"))
        XCTAssertEqual(read.question, "Pay €42.10 at shop.example?")
    }

    func testOutsideABrowserTheShopIsTheAppName() {
        let read = DesktopPayment.read(lines: ["Total $9.99"], pageURL: nil, app: "Steam")
        XCTAssertEqual(read.question, "Pay $9.99 at Steam?")
    }

    func testAQuestionWithNoTotalSaysSo() {
        let read = DesktopPayment.read(lines: ["Welcome"], pageURL: "https://shop.example/pay", app: "Chrome")
        XCTAssertNil(read.total)
        XCTAssertTrue(read.question.contains("could not read the total"), read.question)
        XCTAssertTrue(read.question.contains("shop.example"))
    }

    func testPayAndOrderButtonsInManyLanguagesAreRecognised() {
        for label in ["Pay now", "Pay €42.10", "Place order", "Complete order", "Confirm your order", "Buy now", "Jetzt bezahlen", "Zahlungspflichtig bestellen",
                      "Payer", "Valider la commande", "Acheter", "Pagar ahora", "Finalizar compra", "Confermare l'ordine", "Conferma ordine", "Acquista",
                      "Nu betalen", "Bestelling plaatsen", "Plati", "Naruči", "Kupi"] {
            XCTAssertTrue(DesktopPayment.isPayControl(label), label)
            XCTAssertNotNil(DesktopConfirmation.riskyWord(in: label), "\(label) is a risky word")
        }
    }

    func testAddToCartInThoseLanguagesIsNotRisky() {
        for label in ["Add to cart", "Add to basket", "In den Warenkorb", "Ajouter au panier", "Añadir al carrito", "Aggiungi al carrello",
                      "In winkelwagen", "Dodaj u korpu", "Dodaj u korpu 3", "Continue shopping", "View cart", "Platinum plan", "Weiter einkaufen"] {
            XCTAssertFalse(DesktopPayment.isPayControl(label), label)
            XCTAssertNil(DesktopConfirmation.riskyWord(in: label), "\(label) must not ask")
        }
    }

    func testCheckoutKeepsItsOwnQuestion() {
        XCTAssertFalse(DesktopPayment.isPayControl("Checkout"))
        XCTAssertNotNil(DesktopConfirmation.riskyWord(in: "Checkout"))
        let call = DesktopToolCall(name: "press", args: ["id": 2])
        XCTAssertEqual(DesktopConfirmation.question(for: call, label: "Checkout", secure: false, payment: DesktopPayment(total: "€1", shop: "a.example")), "Press \"Checkout\"?")
    }

    func testTheQuestionForAPayButtonUsesThePayment() {
        let call = DesktopToolCall(name: "press", args: ["id": 2])
        let payment = DesktopPayment(total: "€42.10", shop: "shop.example")
        XCTAssertEqual(DesktopConfirmation.question(for: call, label: "Pay now", secure: false, payment: payment), "Pay €42.10 at shop.example?")
        XCTAssertEqual(DesktopConfirmation.question(for: call, label: "Pay now", secure: false), "Press \"Pay now\"?", "without a payment the question is as before")
    }
}
