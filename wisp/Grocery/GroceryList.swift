import Foundation

/// One item that could be read. `json` is all of it, unknown fields included.
nonisolated struct GroceryItem: Equatable {

    /// A recipe's share of an amount that web added up.
    struct Source: Equatable {
        let recipeId: String
        let occurrenceId: String
        let quantity: String
    }

    let json: MealPlanJSON.Object

    var id: String { text("id") }
    var name: String { text("name") }
    var quantity: String { text("quantity") }
    /// Any text: web has categories iOS doesn't know, such as `baking`.
    var category: String { json["category"]?.stringValue ?? "other" }
    var checked: Bool { json["checked"]?.boolValue ?? false }
    /// Address of the recipe it came from.
    var recipeId: String? { text("recipeId").isEmpty ? nil : text("recipeId") }
    var addedAt: Int { json["addedAt"]?.secondsValue ?? 0 }
    /// Only web writes `unit` and `sources`. iOS compares them but never adds them up.
    var unit: String { text("unit") }
    var sources: [Source] {
        (json["sources"]?.arrayValue ?? []).compactMap(\.objectValue).map {
            Source(recipeId: $0["recipeId"]?.stringValue ?? "", occurrenceId: $0["occurrenceId"]?.stringValue ?? "",
                   quantity: $0["quantity"]?.stringValue ?? "")
        }
    }

    init(id: String = UUID().uuidString.lowercased(), name: String, quantity: String = "", category: String = "other",
         checked: Bool = false, recipeId: String? = nil, addedAt: Int = NostrClock.now()) {
        var json: MealPlanJSON.Object = [
            "id": .string(id), "name": .string(name), "quantity": .string(quantity),
            "category": .string(category), "checked": .bool(checked), "addedAt": .int(Int64(addedAt)),
        ]
        if let recipeId { json["recipeId"] = .string(recipeId) }
        self.json = json
    }

    /// Nil for an item iOS can't show: not an object, a field of the wrong type, or no
    /// id or name. Without an id an edit can't be sure which item it changes, and web
    /// doesn't show such items either.
    init?(json: MealPlanJSON) {
        guard let fields = json.objectValue else { return nil }
        func fits(_ key: String, _ isRightType: (MealPlanJSON) -> Bool) -> Bool {
            guard let value = fields[key], value != .null else { return true }
            return isRightType(value)
        }
        guard ["id", "name", "quantity", "category", "recipeId"].allSatisfy({ fits($0) { $0.stringValue != nil } }),
              fits("checked", { $0.boolValue != nil }), fits("addedAt", { $0.numberValue != nil }) else { return nil }
        self.json = fields
        if id.isEmpty || WebText.trim(name).isEmpty { return nil }
    }

    /// This item with some fields replaced; nil removes one.
    func setting(_ changes: [String: MealPlanJSON?]) -> GroceryItem {
        var json = json
        for (key, value) in changes { json[key] = value }
        return GroceryItem(fields: json)
    }

    private init(fields: MealPlanJSON.Object) { json = fields }

    private func text(_ key: String) -> String { json[key]?.stringValue ?? "" }
}

/// A grocery list that could be read. `json` is the whole payload, unknown fields and
/// unreadable items included, and is what gets saved; the accessors only read from it.
///
/// Follows web `docs/grocery-contract.md`, except that iOS never writes recipe tags.
nonisolated struct GroceryList: Equatable {

    static let untitled = "Untitled List"
    static let recipePrefix = "30023:"

    let json: MealPlanJSON.Object

    /// From the event's address, never from the content.
    var id: String { json["id"]?.stringValue ?? "" }
    var title: String {
        guard let title = json["title"]?.stringValue, !WebText.trim(title).isEmpty else { return Self.untitled }
        return title
    }
    var notes: String? { json["notes"]?.stringValue }
    var recipeLinks: [String] { json["recipeLinks"]?.arrayValue?.compactMap(\.stringValue) ?? [] }
    var createdAt: Int { json["createdAt"]?.secondsValue ?? 0 }
    /// The later of the content's own date and the event's, since a save must beat both.
    var updatedAt: Int { json["updatedAt"]?.secondsValue ?? 0 }

    /// Every saved item in order, including those that can't be read.
    var rawItems: [MealPlanJSON] { json["items"]?.arrayValue ?? [] }
    var items: [GroceryItem] { rawItems.compactMap(GroceryItem.init(json:)) }
    /// Items that are saved but can't be shown here.
    var unreadableItemCount: Int { rawItems.count - items.count }

    private init(json: MealPlanJSON.Object) { self.json = json }

    /// This list with some fields replaced; nil removes one.
    func setting(_ changes: [String: MealPlanJSON?]) -> GroceryList {
        var json = json
        for (key, value) in changes { json[key] = value }
        return GroceryList(json: json)
    }

    /// A new list with everything in it, so that it takes one save.
    init(id: String = GroceryList.newId(), title: String, recipeLinks: [String] = [], items: [GroceryItem] = [],
         now: Int = NostrClock.now()) {
        json = [
            "id": .string(id),
            "title": .string(WebText.trim(title).isEmpty ? "New List" : title),
            "items": .array(items.map { .object($0.json) }),
            "recipeLinks": .array(Self.usableLinks(recipeLinks).map(MealPlanJSON.string)),
            "createdAt": .int(Int64(now)),
            "updatedAt": .int(Int64(now)),
        ]
    }

    /// Read decrypted content. Nil when it isn't a list, which must never be taken for
    /// an empty one. `id` comes from the d-tag and wins over the content's own.
    static func parse(_ plaintext: String, id: String, tags: [[String]], eventDate: Int) -> GroceryList? {
        guard case .object(var json)? = try? MealPlanJSON.parse(plaintext) else { return nil }
        let items: [MealPlanJSON]
        switch json["items"] {
        case nil: items = []
        case .array(let found)?: items = found
        default: return nil
        }
        json["id"] = .string(id)
        json["items"] = .array(items)
        json["recipeLinks"] = .array(readLinks(json["recipeLinks"], tags: tags, items: items).map(MealPlanJSON.string))
        if (json["createdAt"]?.numberValue ?? 0) <= 0 { json["createdAt"] = .int(Int64(eventDate)) }
        json["updatedAt"] = .int(Int64(max(json["updatedAt"]?.secondsValue ?? 0, eventDate)))
        return GroceryList(json: json)
    }

    func serialized() throws -> String { try MealPlanJSON.object(json).serialized() }

    /// Date a save later than the version it replaces (contract rule 6). On a tie relays
    /// keep the lowest event id, which can be the older list.
    func stampedForPublish(now: Int) -> GroceryList {
        setting(["updatedAt": .int(Int64(max(now, updatedAt == .max ? .max : updatedAt + 1)))])
    }

    /// Same shape as web's ids: the time and six random characters, in base 36.
    static func newId(now: Date = Date()) -> String {
        let alphabet = "0123456789abcdefghijklmnopqrstuvwxyz"
        let random = String((0..<6).map { _ in alphabet.randomElement()! })
        return String(Int(now.timeIntervalSince1970 * 1000), radix: 36) + "-" + random
    }

    // MARK: - Recipe links

    /// Contract rule 1: the content's own links if they're a list, even an empty one;
    /// then the visible tags; then the items.
    private static func readLinks(_ inContent: MealPlanJSON?, tags: [[String]], items: [MealPlanJSON]) -> [String] {
        if let inContent = inContent?.arrayValue { return usableLinks(inContent.compactMap(\.stringValue)) }
        let tagged = usableLinks(tags.filter { $0.count >= 2 && $0[0] == "a" }.map { $0[1] })
        return tagged.isEmpty ? usableLinks(items.compactMap { $0.objectValue?["recipeId"]?.stringValue }) : tagged
    }

    private static func usableLinks(_ links: [String]) -> [String] {
        WebText.distinct(links.filter { WebText.hasPrefix($0, recipePrefix) })
    }
}

nonisolated extension MealPlanJSON {
    var arrayValue: [MealPlanJSON]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }
}
