#include "peer_identity.h"
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/rand.h>
#include <array>
#include <memory>
#include <stdexcept>

namespace connection {
namespace {
using Key = std::unique_ptr<EVP_PKEY, decltype(&EVP_PKEY_free)>;
using Context = std::unique_ptr<EVP_MD_CTX, decltype(&EVP_MD_CTX_free)>;

std::string base64(const unsigned char* data, int size) {
    std::string output(static_cast<std::size_t>(4 * ((size + 2) / 3) + 1), '\0');
    const auto length = EVP_EncodeBlock(reinterpret_cast<unsigned char*>(output.data()), data, size);
    if (length < 0) throw std::runtime_error("Cannot encode peer key");
    output.resize(static_cast<std::size_t>(length));
    return output;
}

Key private_key(std::string_view seed) {
    if (seed.size() != 44 || seed.back() != '=') throw std::runtime_error("Invalid private peer key");
    std::array<unsigned char, 33> bytes{};
    const auto size = EVP_DecodeBlock(bytes.data(), reinterpret_cast<const unsigned char*>(seed.data()), 44);
    const bool valid = size == 33 && base64(bytes.data(), 32) == seed;
    Key key(valid ? EVP_PKEY_new_raw_private_key(EVP_PKEY_ED25519, nullptr, bytes.data(), 32) : nullptr, EVP_PKEY_free);
    OPENSSL_cleanse(bytes.data(), bytes.size());
    if (!key) throw std::runtime_error("Invalid private peer key");
    return key;
}

std::string signing_input(std::string_view grant, std::string_view connection, std::string_view kind,
                         std::int64_t issued_at, std::string_view sdp) {
    std::string input = "termrelay-peer-signal-v1\n";
    input.append(grant).push_back('\n');
    input.append(connection).push_back('\n');
    input.append(kind).push_back('\n');
    input.append(std::to_string(issued_at)).push_back('\n');
    input.append(sdp);
    return input;
}

template <std::size_t Size>
bool decode_exact(std::string_view input, std::array<unsigned char, Size>& decoded, int desired) {
    if (input.size() != (Size / 3) * 4) return false;
    const auto size = EVP_DecodeBlock(decoded.data(), reinterpret_cast<const unsigned char*>(input.data()),
                                      static_cast<int>(input.size()));
    return size == static_cast<int>(Size) && base64(decoded.data(), desired) == input;
}
}

std::string generate_peer_seed() {
    std::array<unsigned char, 32> seed{};
    if (RAND_bytes(seed.data(), static_cast<int>(seed.size())) != 1) throw std::runtime_error("Secure random unavailable");
    auto output = base64(seed.data(), static_cast<int>(seed.size()));
    OPENSSL_cleanse(seed.data(), seed.size());
    return output;
}

std::string peer_public_key(std::string_view seed) {
    const auto key = private_key(seed);
    std::array<unsigned char, 32> bytes{};
    auto size = bytes.size();
    if (EVP_PKEY_get_raw_public_key(key.get(), bytes.data(), &size) != 1 || size != bytes.size())
        throw std::runtime_error("Cannot read public peer key");
    return base64(bytes.data(), static_cast<int>(size));
}

std::string sign_peer_signal(std::string_view seed, std::string_view grant, std::string_view connection,
                             std::string_view kind, std::int64_t issued_at, std::string_view sdp) {
    const auto input = signing_input(grant, connection, kind, issued_at, sdp);
    const auto key = private_key(seed);
    Context context(EVP_MD_CTX_new(), EVP_MD_CTX_free);
    std::array<unsigned char, 64> signature{};
    auto size = signature.size();
    if (!context || EVP_DigestSignInit(context.get(), nullptr, nullptr, nullptr, key.get()) != 1
        || EVP_DigestSign(context.get(), signature.data(), &size,
                          reinterpret_cast<const unsigned char*>(input.data()), input.size()) != 1
        || size != signature.size()) throw std::runtime_error("Cannot sign peer connection");
    return base64(signature.data(), static_cast<int>(size));
}

bool verify_peer_signal(std::string_view public_key, std::string_view signature, std::string_view grant,
                        std::string_view connection, std::string_view kind, std::int64_t issued_at,
                        std::string_view sdp) {
    std::array<unsigned char, 33> key_bytes{};
    std::array<unsigned char, 66> signature_bytes{};
    if (!decode_exact(public_key, key_bytes, 32) || !decode_exact(signature, signature_bytes, 64)) return false;
    Key key(EVP_PKEY_new_raw_public_key(EVP_PKEY_ED25519, nullptr, key_bytes.data(), 32), EVP_PKEY_free);
    Context context(EVP_MD_CTX_new(), EVP_MD_CTX_free);
    const auto input = signing_input(grant, connection, kind, issued_at, sdp);
    return key && context && EVP_DigestVerifyInit(context.get(), nullptr, nullptr, nullptr, key.get()) == 1
        && EVP_DigestVerify(context.get(), signature_bytes.data(), 64,
                            reinterpret_cast<const unsigned char*>(input.data()), input.size()) == 1;
}
}
