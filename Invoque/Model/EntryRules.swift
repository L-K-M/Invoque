import Foundation

/// Read/write access to the user's pinned and blocked result entries.
///
/// A pinned entry ranks above ordinary matches whenever it matches the
/// query, until the pinned band fills the result cap (overflow rejoins
/// ranked order — see `SearchModel`); a blocked entry never appears.
/// Only durable ids are entries — `Item.isManageableID` — so functional
/// pins (`path:`/`calc:`/`web:`) and ephemeral `filter:` rows can't be
/// managed.
///
/// The closures keep `SearchModel`/`PanelModel` free of `UserDefaults`:
/// `Preferences` backs them in production, the default instance manages
/// nothing (so unwired models see the feature as absent), and tests
/// stub them outright. Reads are live — a Settings change applies to the
/// next refresh, not the next launch.
struct EntryRules {

    var isPinned: (_ id: String) -> Bool = { _ in false }
    var isBlocked: (_ id: String) -> Bool = { _ in false }

    /// Cached hits must obey the same folder exclusions as a fresh walk.
    /// File ids already contain a standardized path. Inspect the separators
    /// in UTF-8 so a leading combining mark cannot hide a component boundary.
    func isFileBlocked(_ id: String) -> Bool {
        if isBlocked(id) { return true }
        let root = Item.fileIDPrefix + "/"
        guard id.utf8.starts(with: root.utf8), id != root else { return false }

        var ancestor = id.utf8[...]
        while let slash = ancestor.lastIndex(of: UInt8(ascii: "/")) {
            ancestor = ancestor[..<slash]
            if ancestor.count == Item.fileIDPrefix.utf8.count { return isBlocked(root) }
            if isBlocked(String(decoding: ancestor, as: UTF8.self)) { return true }
        }
        return false
    }

    /// Toggle and persist; returns the new state. `title` rides along for
    /// the Settings list — bare ids (`app:com.apple.Safari`) read poorly.
    var togglePin: (_ id: String, _ title: String) -> Bool = { _, _ in false }
    var toggleBlock: (_ id: String, _ title: String) -> Bool = { _, _ in false }
}
