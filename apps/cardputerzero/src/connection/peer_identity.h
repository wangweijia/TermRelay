#pragma once
#include <cstdint>
#include <string>
#include <string_view>

namespace connection {
// Raw Ed25519 seed, encoded for the private authorization store.
std::string generate_peer_seed();
std::string peer_public_key(std::string_view seed);
std::string sign_peer_signal(std::string_view seed, std::string_view grant, std::string_view connection,
                             std::string_view kind, std::int64_t issued_at, std::string_view sdp);
bool verify_peer_signal(std::string_view public_key, std::string_view signature, std::string_view grant,
                        std::string_view connection, std::string_view kind, std::int64_t issued_at,
                        std::string_view sdp);
}
