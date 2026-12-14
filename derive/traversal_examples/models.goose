namespace traversal_fixture;

// Every application field is immutable after construction. There are no
// defaults, constructors, hooks, borrows, or recursively unbounded types.
struct Leaf { const text: u8[], const bytes: u8[] }
struct Shallow { const leaf: Leaf }
struct Level01 { const next: Leaf }
struct Level02 { const next: Level01 }
struct Level03 { const next: Level02 }
struct Level04 { const next: Level03 }
struct Level05 { const next: Level04 }
struct Level06 { const next: Level05 }
struct Level07 { const next: Level06 }
struct Level08 { const next: Level07 }
struct Level09 { const next: Level08 }
struct Level10 { const next: Level09 }
struct Level11 { const next: Level10 }
struct Level12 { const next: Level11 }
struct Level13 { const next: Level12 }
struct Level14 { const next: Level13 }
struct Level15 { const next: Level14 }
struct Deep { const next: Level15 }
// Branching siblings and an array of records prevent a chain-only witness from
// hiding repeated ancestor or per-field scans.
struct Nested { const left: Shallow, const right: Deep, const rows: Leaf[] }
