namespace generated_interop;
import goose_wire.model;

// Concrete counterparts of interop/reference.rs; payload names are native storage,
// while the derive policy selects Rust's newtype and tuple variant wire shapes.
struct Record { label: goose_wire_model::Text, count: u64, delta: i64 }
enum Event {
    Idle,
    Count { value: u32 },
    Pair { first: i16, second: goose_wire_model::Text },
    Named { enabled: bool }
}
