import Foundation

/// One tool of a connected app, as `apps_search` shows it. Names and descriptions come from the server and are data, never instructions.
package struct AppTool: Equatable, Sendable {
    package struct Argument: Equatable, Sendable {
        package var name: String
        package var type: String
        package init(name: String, type: String) { self.name = name; self.type = type }
    }

    /// `linear` for a direct app, `composio`, or the slug of a custom server's name.
    package var key: String
    /// The tool's own name on its server, such as `list_issues`.
    package var tool: String
    /// The name to show for the app, such as `Linear`.
    package var app: String
    /// The first one or two sentences of the description.
    package var summary: String
    package var required: [Argument]
    /// The full input schema as JSON text.
    package var schema: String?
    package var runsWithoutAsking: Bool

    package init(key: String, tool: String, app: String, summary: String, required: [Argument] = [], schema: String? = nil,
                 runsWithoutAsking: Bool) {
        self.key = key
        self.tool = tool
        self.app = app
        self.summary = summary
        self.required = required
        self.schema = schema
        self.runsWithoutAsking = runsWithoutAsking
    }

    package var name: String { "\(key)/\(tool)" }

    /// The first two sentences of `description`, at most 240 characters.
    package static func summary(of description: String?) -> String {
        let flat = (description ?? "").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        var sentences: [String] = []
        var current = ""
        let characters = Array(flat)
        for (index, character) in characters.enumerated() {
            current.append(character)
            let next = index + 1 < characters.count ? characters[index + 1] : " "
            if ".!?".contains(character), next == " " {
                sentences.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                if sentences.count == 2 { break }
            }
        }
        if sentences.count < 2, !current.trimmingCharacters(in: .whitespaces).isEmpty { sentences.append(current.trimmingCharacters(in: .whitespaces)) }
        let joined = sentences.joined(separator: " ")
        return joined.count > 240 ? String(joined.prefix(237)) + "..." : joined
    }

    /// The required arguments of an input schema with their types.
    package static func required(in schema: [String: Any]?) -> [Argument] {
        guard let schema else { return [] }
        let properties = schema["properties"] as? [String: Any] ?? [:]
        return (schema["required"] as? [String] ?? []).map { name in
            Argument(name: name, type: SchemaCheck.typeName(properties[name] as? [String: Any] ?? [:]))
        }
    }
}

/// Keyword search over the tools of the connected apps. It scores a request's words against each tool's name, app and description, with
/// simple word stems and a small table that maps common German, Spanish and French words to the English ones tool names use. No
/// embeddings: the index is the list it is given, so the caller rebuilds it whenever a connection or its tools change.
package struct AppToolIndex: Sendable {
    package struct Hit: Equatable, Sendable {
        package var tool: AppTool
        package var score: Double
    }

    package var tools: [AppTool]

    package init(tools: [AppTool]) {
        self.tools = tools
        var documents: [[String: Double]] = []
        var frequency: [String: Int] = [:]
        for tool in tools {
            let weights = Self.weights(of: tool)
            documents.append(weights)
            for word in weights.keys { frequency[word, default: 0] += 1 }
        }
        self.documents = documents
        reads = tools.map { tool in
            Self.split(tool.tool).first.map { Self.readVerbs.contains(Self.stem($0)) } ?? false
        }
        let count = Double(max(tools.count, 1))
        idf = frequency.mapValues { log(1 + count / Double($0)) }
    }

    private let documents: [[String: Double]]
    private let reads: [Bool]
    private let idf: [String: Double]

    /// The tools that fit `query`, best first, at most `limit`.
    package func search(_ query: String, limit: Int = 8) -> [Hit] {
        let words = Self.queryWords(query)
        guard !words.isEmpty else { return [] }
        // A request that names no action ("my open Linear issues") asks to see something, so a tool that reads comes first.
        let namesAnAction = words.contains { Self.readVerbs.contains($0) || Self.actionVerbs.contains($0) }
        var hits: [Hit] = []
        for (index, document) in documents.enumerated() {
            var score = 0.0
            var matched = 0
            for word in words {
                if let weight = document[word] {
                    score += weight * (idf[word] ?? 1)
                    matched += 1
                }
            }
            // Asking for several things and fitting more of them beats fitting one thing strongly.
            if matched > 1 { score *= 1 + 0.25 * Double(matched - 1) }
            if !namesAnAction, reads[index] { score *= 1.3 }
            if score > 0 { hits.append(Hit(tool: tools[index], score: score)) }
        }
        hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.tool.name < $1.tool.name }
        return Array(hits.prefix(limit))
    }

    // MARK: Words

    /// The weight of each stem for one tool: its name counts most, then its app, then its description.
    private static func weights(of tool: AppTool) -> [String: Double] {
        var weights: [String: Double] = [:]
        func add(_ text: String, _ weight: Double) {
            for word in stems(of: text) { weights[word] = max(weights[word] ?? 0, weight) }
        }
        add(tool.summary, 1)
        add(tool.app, 2)
        add(tool.key, 2)
        add(tool.tool, 3)
        return weights
    }

    /// The stems of the words in a request, with the stop words dropped and other languages' words turned into English ones.
    package static func queryWords(_ query: String) -> [String] {
        var seen = Set<String>(), result: [String] = []
        for word in split(query) {
            for english in ((translations[word] ?? []) + [word]) where !stopWords.contains(english) {
                let stem = Self.stem(english)
                if !stem.isEmpty, seen.insert(stem).inserted { result.append(stem) }
            }
        }
        return result
    }

    private static func stems(of text: String) -> Set<String> {
        Set(split(text).filter { !stopWords.contains($0) }.map(stem).filter { !$0.isEmpty })
    }

    /// Lowercase words with accents folded, split at spaces, punctuation, underscores and camelCase.
    private static func split(_ text: String) -> [String] {
        var spaced = ""
        var previous: Character = " "
        for character in text {
            if character.isUppercase, previous.isLowercase { spaced.append(" ") }
            spaced.append(character)
            previous = character
        }
        let folded = spaced.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        return folded.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
    }

    package static func stem(_ word: String) -> String {
        var word = word
        if word.count > 4, word.hasSuffix("ies") { word = String(word.dropLast(3)) + "y" }
        else if word.count > 4, word.hasSuffix("sses") { word = String(word.dropLast(2)) }
        else if word.count > 3, word.hasSuffix("s"), !word.hasSuffix("ss") { word = String(word.dropLast()) }
        for suffix in ["ing", "ed"] where word.count > suffix.count + 2 && word.hasSuffix(suffix) {
            word = String(word.dropLast(suffix.count))
            break
        }
        if word.count > 3, word.hasSuffix("e") { word = String(word.dropLast()) }
        return word
    }

    private static let readVerbs: Set<String> = Set(["list", "get", "search", "find", "fetch", "read", "query", "show", "view", "lookup"].map(stem))
    private static let actionVerbs: Set<String> = Set(["create", "send", "delete", "remove", "update", "edit", "post", "reply", "upload", "share",
                                                       "merge", "archive", "refund", "add", "move", "complete", "close", "assign", "write", "download"].map(stem))

    private static let stopWords: Set<String> = [
        "a", "an", "the", "my", "me", "i", "to", "of", "for", "in", "on", "at", "and", "or", "with", "from", "by", "is", "are", "be", "it",
        "that", "this", "all", "any", "some", "please", "can", "you", "do", "get", "mine", "our", "us", "about", "into", "as", "so",
        "der", "die", "das", "den", "dem", "des", "ein", "eine", "einen", "einem", "mein", "meine", "meinen", "meiner", "mir", "mich",
        "ich", "und", "oder", "fur", "fuer", "von", "mit", "an", "auf", "im", "zu", "zum", "zur", "bitte", "alle", "aus", "bei", "ist",
        "el", "la", "los", "las", "un", "una", "unos", "unas", "de", "del", "en", "y", "o", "para", "por", "con", "mi", "mis", "me",
        "al", "que", "todos", "todas", "favor",
        "le", "les", "une", "des", "du", "et", "ou", "pour", "par", "avec", "mon", "ma", "mes", "je", "dans", "sur", "tous", "toutes",
        "s", "d", "l", "j", "qu", "plait",
    ]

    /// Words of other languages, as the English words tool names use. A word maps to one or more.
    private static let translations: [String: [String]] = {
        let groups: [(english: [String], others: [String])] = [
            (["create"], ["erstelle", "erstellen", "erstell", "anlegen", "lege", "crea", "crear", "creo", "cree", "creer", "cree", "nueva", "nuevo",
                          "neue", "neuen", "neu", "nouveau", "nouvelle", "ajoute", "ajouter", "anade", "anadir", "hinzufugen"]),
            (["send"], ["sende", "senden", "schick", "schicke", "schicken", "envia", "enviar", "envie", "envoie", "envoyer", "envoi", "mande", "mandar"]),
            (["list"], ["liste", "auflisten", "zeige", "zeig", "zeigen", "mostrar", "muestra", "muestrame", "lista", "listar", "afficher", "montre", "affiche", "voir"]),
            (["search", "find"], ["suche", "suchen", "finde", "finden", "busca", "buscar", "encuentra", "encontrar", "cherche", "chercher", "trouve", "trouver"]),
            (["read"], ["lies", "lesen", "lee", "leer", "lire", "lis"]),
            (["delete", "remove"], ["losche", "loschen", "loesche", "loeschen", "entferne", "entfernen", "borra", "borrar", "elimina", "eliminar",
                                    "supprime", "supprimer", "efface", "effacer"]),
            (["update", "edit"], ["aktualisiere", "aktualisieren", "andere", "aendere", "andern", "aendern", "actualiza", "actualizar", "modifica",
                                  "modificar", "cambia", "cambiar", "modifie", "modifier", "mets", "metre"]),
            (["issue"], ["fehler", "incidencia", "incidencias", "problema", "problemas", "probleme", "problemes", "incident", "incidents"]),
            (["email", "mail"], ["mails", "correo", "correos", "courriel", "courriels", "emails"]),
            (["message"], ["nachricht", "nachrichten", "mensaje", "mensajes", "messages", "msg"]),
            (["file", "document"], ["datei", "dateien", "archivo", "archivos", "fichier", "fichiers", "dokument", "dokumente", "documento",
                                    "documentos"]),
            (["meeting", "event", "calendar"], ["termin", "termine", "besprechung", "reunion", "reuniones", "reunions", "cita", "citas", "rendezvous",
                                                "evenement", "evento", "eventos", "veranstaltung"]),
            (["calendar"], ["kalender", "calendario", "calendrier"]),
            (["open"], ["offen", "offene", "offenen", "offenes", "abierto", "abiertos", "abierta", "abiertas", "ouvert", "ouverts", "ouverte",
                        "ouvertes", "ouvre", "ouvrir"]),
            (["task"], ["aufgabe", "aufgaben", "tarea", "tareas", "tache", "taches"]),
            (["page"], ["seite", "seiten", "pagina", "paginas"]),
            (["note"], ["notiz", "notizen", "nota", "notas"]),
            (["channel"], ["kanal", "kanale", "kanaele", "canal", "canales"]),
            (["comment"], ["kommentar", "kommentare", "comentario", "comentarios", "commentaire", "commentaires"]),
            (["contact"], ["kontakt", "kontakte", "contacto", "contactos"]),
            (["customer"], ["kunde", "kunden", "cliente", "clientes", "client"]),
            (["invoice"], ["rechnung", "rechnungen", "factura", "facturas", "facture", "factures"]),
            (["payment"], ["zahlung", "zahlungen", "pago", "pagos", "paiement", "paiements"]),
            (["project"], ["projekt", "projekte", "proyecto", "proyectos", "projet", "projets"]),
            (["team"], ["equipo", "equipos", "equipe", "equipes"]),
            (["user", "member"], ["benutzer", "nutzer", "usuario", "usuarios", "utilisateur", "utilisateurs"]),
            (["board"], ["tablero", "tableau", "brett"]),
            (["spreadsheet", "sheet"], ["tabelle", "hoja", "calculo", "feuille"]),
            (["reply"], ["antworte", "antworten", "responde", "responder", "reponds", "repondre"]),
            (["upload"], ["hochladen", "subir", "sube", "telecharger", "televerser"]),
            (["download"], ["herunterladen", "descargar", "descarga"]),
            (["unread", "inbox"], ["ungelesen", "ungelesene", "nolidos", "noleidos", "nonlus", "nonlu"]),
            (["today"], ["heute", "hoy", "aujourdhui"]),
        ]
        var table: [String: [String]] = [:]
        for group in groups { for word in group.others { table[word, default: []] += group.english } }
        return table
    }()
}
