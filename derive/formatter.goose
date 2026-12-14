namespace goose_wire_derive_formatter;
import std;

// Uses the selected compiler's actual `format -` frontend, with independent
// anonymous standard streams and no shell. Formatted bytes are appended only
// after successful exit; diagnostic bytes are owned by the caller.
extern fn run(compiler_path: const u8[:], source: const u8[:], formatted: u8[>..]&,
              diagnostic: u8[>..]&) -> bool = "gs_os_format_goose";
