import Foundation

// Logic without UI (tested by scripts/test-editor.sh): saved connections,
// query history and how results are paged.

struct SavedConnection: Codable, Equatable {
    var id = UUID().uuidString
    var name: String
    var url: String
    var color = ConnectionColor.green
    var readOnly = false

    /// "banco · host", used when the user gives no name.
    static func defaultName(for url: String) -> String {
        guard let parts = URLComponents(string: url), let host = parts.host else { return "Conexão" }
        let database = String(parts.path.dropFirst())
        return database.isEmpty ? host : "\(database) · \(host)"
    }

    /// Host and database, shown under the name (never the password).
    var location: String { Self.defaultName(for: url) }
}

enum ConnectionColor: String, Codable, CaseIterable {
    case green, blue, purple, orange, red, gray

    var title: String {
        switch self {
        case .green: return "Verde"
        case .blue: return "Azul"
        case .purple: return "Roxo"
        case .orange: return "Laranja"
        case .red: return "Vermelho"
        case .gray: return "Cinza"
        }
    }
}

struct ConnectionList: Codable, Equatable {
    var items: [SavedConnection] = []
    var activeID: String?

    var active: SavedConnection? { items.first { $0.id == activeID } ?? items.first }

    mutating func save(_ connection: SavedConnection) {
        if let index = items.firstIndex(where: { $0.id == connection.id }) { items[index] = connection }
        else { items.append(connection) }
        activeID = connection.id
    }

    mutating func remove(id: String) {
        items.removeAll { $0.id == id }
        if activeID == id { activeID = items.first?.id }
    }
}

/// Files in the app's support folder, readable only by the user. Connection
/// URLs carry passwords, so nothing here goes to UserDefaults.
struct LocalStore {
    let directory: URL

    static var standard: LocalStore {
        LocalStore(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PgQuery", isDirectory: true))
    }

    func read<Value: Decodable>(_ type: Value.Type, from name: String) -> Value? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    @discardableResult
    func write<Value: Encodable>(_ value: Value, to name: String) -> Bool {
        let file = directory.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try JSONEncoder().encode(value).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch {
            NSLog("PgQuery: não foi possível salvar %@: %@", name, error.localizedDescription)
            return false
        }
    }

    /// Saved connections, importing the single `connection.txt` written by
    /// versions up to 1.0.15 the first time.
    func loadConnections() -> ConnectionList {
        if let list = read(ConnectionList.self, from: "connections.json") { return list }
        let legacy = directory.appendingPathComponent("connection.txt")
        var list = ConnectionList()
        guard let url = (try? String(contentsOf: legacy, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines),
              !url.isEmpty else { return list }
        list.save(SavedConnection(name: SavedConnection.defaultName(for: url), url: url))
        // The old file is removed only once the new one is safely written.
        if write(list, to: "connections.json") { try? FileManager.default.removeItem(at: legacy) }
        return list
    }
}

struct HistoryEntry: Codable, Equatable {
    var sql: String
    var date: Date
    var connection: String
    var failed = false
}

extension Array where Element == HistoryEntry {
    static var historyLimit: Int { 300 }

    /// Newest first; running the same SQL again moves it to the top.
    mutating func record(_ entry: HistoryEntry) {
        removeAll { $0.sql == entry.sql && $0.connection == entry.connection }
        insert(entry, at: 0)
        if count > Self.historyLimit { removeLast(count - Self.historyLimit) }
    }
}

enum Paging {
    static let pageSize = 500
    static let maxRows = 10_000

    /// Only a single statement that reads can be run again to fetch more
    /// rows. The re-run also happens in a read-only transaction, so a
    /// function with side effects cannot write twice.
    static func canRerun(_ sql: String) -> Bool {
        let source = sql as NSString
        let statements = SQLLexer.statementRanges(in: source).filter { range in
            SQLLexer.tokenize(source.substring(with: range)).contains { !$0.isTrivia && $0.text != ";" }
        }
        guard statements.count == 1,
              let first = SQLLexer.tokenize(source.substring(with: statements[0])).first(where: { !$0.isTrivia && $0.text != "(" })
        else { return false }
        return ["SELECT", "WITH", "TABLE", "VALUES"].contains(first.upper)
    }

    private static func quote(_ identifier: String) -> String {
        "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// The preview of a `schema.table`. One row beyond `limit` is requested
    /// so the UI knows whether there are more.
    static func tableSQL(_ table: String, condition: String, sortColumn: String?, ascending: Bool, limit: Int) -> String {
        let parts = table.split(separator: ".", maxSplits: 1).map(String.init)
        let (schema, name) = parts.count == 2 ? (parts[0], parts[1]) : ("public", table)
        var sql = "SELECT * FROM \(quote(schema)).\(quote(name))"
        if !condition.isEmpty { sql += " WHERE \(condition)" }
        if let sortColumn { sql += " ORDER BY \(quote(sortColumn)) \(ascending ? "ASC" : "DESC")" }
        return sql + " LIMIT \(limit + 1)"
    }

    enum StructureKind: Int, CaseIterable { case columns, indexes, constraints }

    static func structureSQL(_ table: String, kind: StructureKind) -> String {
        let parts = table.split(separator: ".", maxSplits: 1).map(String.init)
        let (schema, name) = parts.count == 2 ? (parts[0], parts[1]) : ("public", table)
        let regclass = "'" + (quote(schema) + "." + quote(name)).replacingOccurrences(of: "'", with: "''") + "'::pg_catalog.regclass"
        switch kind {
        case .columns:
            return """
            SELECT a.attname AS "Coluna", pg_catalog.format_type(a.atttypid, a.atttypmod) AS "Tipo",
              CASE WHEN a.attnotnull THEN 'não' ELSE 'sim' END AS "Aceita NULL",
              pg_catalog.pg_get_expr(d.adbin, d.adrelid) AS "Padrão",
              CASE WHEN EXISTS (SELECT 1 FROM pg_catalog.pg_index i WHERE i.indrelid = a.attrelid AND i.indisprimary AND a.attnum = ANY(i.indkey)) THEN 'PK'
                   WHEN EXISTS (SELECT 1 FROM pg_catalog.pg_constraint k WHERE k.conrelid = a.attrelid AND k.contype = 'f' AND a.attnum = ANY(k.conkey)) THEN 'FK' ELSE '' END AS "Chave",
              coalesce(pg_catalog.col_description(a.attrelid, a.attnum), '') AS "Comentário"
            FROM pg_catalog.pg_attribute a
            LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
            WHERE a.attrelid = \(regclass) AND a.attnum > 0 AND NOT a.attisdropped
            ORDER BY a.attnum
            """
        case .indexes:
            return """
            SELECT c.relname AS "Índice",
              CASE WHEN i.indisprimary THEN 'primário' WHEN i.indisunique THEN 'único' ELSE '' END AS "Tipo",
              pg_catalog.pg_size_pretty(pg_catalog.pg_relation_size(c.oid)) AS "Tamanho",
              pg_catalog.pg_get_indexdef(i.indexrelid) AS "Definição"
            FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class c ON c.oid = i.indexrelid
            WHERE i.indrelid = \(regclass) ORDER BY i.indisprimary DESC, c.relname
            """
        case .constraints:
            return """
            SELECT conname AS "Constraint",
              CASE contype WHEN 'p' THEN 'chave primária' WHEN 'f' THEN 'chave estrangeira' WHEN 'u' THEN 'única' WHEN 'c' THEN 'check' WHEN 'x' THEN 'exclusão' ELSE contype::text END AS "Tipo",
              pg_catalog.pg_get_constraintdef(oid) AS "Definição"
            FROM pg_catalog.pg_constraint WHERE conrelid = \(regclass) ORDER BY contype <> 'p', conname
            """
        }
    }
}
