# KnowledgeEditor

Native SwiftUI library for inspecting and editing version-1 decision graphs and
expert rules on macOS, iOS, and visionOS. It has no dependency on BorgVR.

The host supplies a `KnowledgeEditorSession` and the active package's JSON to
`KnowledgeEditorView`. Keep the session alive across presentations to retain
unsaved edits. An optional operation catalog supplies suggestions and validates
node operations. The host can provide further validation and an explicit apply
callback; without an apply callback, drafts can still be imported and exported.

An optional `KnowledgeActivity` identifies the package, chosen path, matching
steps, and rules used by a run. The editor highlights this only when displaying
that exact package, never over a draft. Package workflows and unrecognized JSON
fields are preserved when editing graph nodes and rules.

Run the independent tests with `swift test --package-path Tests --filter KnowledgeEditorTests`
from the repository root.
