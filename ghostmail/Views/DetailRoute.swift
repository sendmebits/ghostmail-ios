import Foundation
import SwiftData

/// What the detail column of the root `NavigationSplitView` is showing.
///
/// The selection lives in `ContentView` and is shared with `EmailListView`, so the
/// same value drives both layouts: when the app is narrow (iPhone, folded iPhone Duo,
/// a narrow Split View window) the split view collapses and a non-nil route pushes the
/// detail on top of the list; when the app is wide (unfolded iPhone Duo, iPad) the
/// detail sits next to the list. Because nothing branches on size, folding or
/// unfolding never rebuilds the selection or the screens already on the stack.
enum DetailRoute: Hashable {
    case alias(PersistentIdentifier)
    case weekly
    case daily(Date)
}
