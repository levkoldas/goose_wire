// Independent generated C++ verifier, used only by flatbuffers_run.py.
#include "flatbuffers_sample_generated.h"
#include <fstream>
#include <iterator>
#include <string>
#include <vector>

int main(int argc, char **argv) {
    if (argc != 3) return 2;
    std::ifstream input(argv[1], std::ios::binary);
    if (!input) return 3;
    const std::vector<uint8_t> buf((std::istreambuf_iterator<char>(input)), {});
    if (input.bad() || buf.empty()) return 4;
    flatbuffers::Verifier verifier(buf.data(), buf.size());
    const bool prefixed = std::string(argv[2]) == "prefixed";
    const bool valid = prefixed ? Interop::VerifySizePrefixedPacketBuffer(verifier)
                                : Interop::VerifyPacketBuffer(verifier);
    return valid ? 0 : 1;
}
