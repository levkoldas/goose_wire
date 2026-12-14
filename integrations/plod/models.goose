namespace goose_wire_plod_fixture;
import goose_wire.error;

// Native storage is wider than the explicit checked i8 wire adapter, permitting
// the routed serialization-failure fixture without constructing an invalid i8.
struct Payload { accepted: i64, secret: bool }
enum Outcome { Value { value: Payload }, Error { error: goose_wire_error::Error } }
