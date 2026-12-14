namespace wide_fixture;
import goose_wire.integer;
import goose_wire.model;
import goose_wire.value;

struct Maps { values: goose_wire_value::OrderedMap<goose_wire_integer::UInt128, u8> }
struct Count { count: goose_wire_model::NonZero<u16> }
