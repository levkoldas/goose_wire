namespace generator_behavior;

// The borrowed fact is introduced only in Beta and must traverse the cycle.
struct Alpha { next: Beta&?, value: u8 }
struct Beta { next: Alpha&?, borrowed: const u8[:] }
struct Clean { next: Clean&?, value: u8 }
struct Leaf { value: u8 }
root struct Owner { values: u8[>..] = [] }

// The longer route is deliberately declared before the shortest conflict.
struct Middle { borrowed: const u8[:] }
struct Long { middle: Middle }
struct Conflict { long_route: Long, short_route: const u8[:] }

struct Wire { visible: u8 }
struct Remote { storage: u8 }
var getter_calls: u64 = 0;
var constructor_calls: u64 = 0;
fn remote_get(value: Remote&) -> u8 { getter_calls++; value.storage }
fn remote_construct(value: Wire&) -> Remote {
    constructor_calls++;
    return Remote { value.visible };
}
fn wrong_get(value: Remote&) -> bool { getter_calls++; value.storage != 0 }
fn wrong_construct(value: Wire&) -> bool { constructor_calls++; value.visible != 0 }
// Public in Goose, but deliberately unavailable in the selected callable export.
fn unexported_get(value: Remote&) -> u8 { getter_calls++; value.storage }
fn unexported_construct(value: Wire&) -> Remote {
    constructor_calls++;
    return Remote { value.visible };
}
