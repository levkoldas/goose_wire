namespace name_scope_fixture;
import goose_wire.capture;

struct Strict { known: u8 }
struct Captured { known: u8, extras: goose_wire_capture::OwnedMembers }
