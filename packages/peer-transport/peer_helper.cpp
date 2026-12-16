#include "peer_channel.h"

#include <array>
#include <cerrno>
#include <cstdint>
#include <iostream>
#include <poll.h>
#include <stdexcept>
#include <string>
#include <unistd.h>

namespace {
constexpr std::size_t max_payload = 64 * 1024;
constexpr std::size_t header_size = 5;

std::size_t payload_length(const std::string& frame) {
    std::size_t length = 0;
    for (std::size_t i = 1; i < header_size; ++i) {
        length = (length << 8) | static_cast<unsigned char>(frame[i]);
    }
    return length;
}

void emit(char op, const std::string& data = {}) {
    auto size = static_cast<std::uint32_t>(data.size());
    std::array<char, header_size> header{op, static_cast<char>(size >> 24), static_cast<char>(size >> 16),
                                      static_cast<char>(size >> 8), static_cast<char>(size)};
    std::cout.write(header.data(), header.size());
    std::cout.write(data.data(), data.size());
    std::cout.flush();
}

bool dispatch(termrelay::PeerChannel& channel, char op, const std::string& data) {
    switch (op) {
        case 'S': channel.offer(); break;
        case 'O': channel.receive_offer(data); break;
        case 'A': channel.receive_answer(data); break;
        case 'M':
            if (!channel.send(data)) emit('E', "Data Channel is not ready or is congested.");
            break;
        case 'X': return false;
        default: throw std::runtime_error("Unknown transport operation.");
    }
    return true;
}

int run(termrelay::PeerChannel& channel) {
    std::string input;
    for (;;) {
        for (const auto& event : channel.take_events()) {
            using Kind = termrelay::PeerChannel::Event::Kind;
            switch (event.kind) {
                case Kind::Description: emit('D', event.text); break;
                case Kind::Open: emit('C'); break;
                case Kind::Message: emit('M', event.text); break;
                case Kind::Closed: emit('X'); return 0;
                case Kind::Overflow: emit('E', "Peer exceeded receive limits."); return 1;
            }
        }
        pollfd descriptor{STDIN_FILENO, POLLIN, 0};
        const auto ready = poll(&descriptor, 1, 20);
        if (ready < 0 && errno != EINTR) return 1;
        if (!(descriptor.revents & (POLLIN | POLLHUP))) continue;
        std::array<char, 4096> bytes{};
        const auto received = read(STDIN_FILENO, bytes.data(), bytes.size());
        if (received == 0) return 0;
        if (received < 0) {
            if (errno == EINTR) continue;
            return 1;
        }
        input.append(bytes.data(), static_cast<std::size_t>(received));
        while (input.size() >= header_size) {
            const auto size = payload_length(input);
            if (size > max_payload) throw std::runtime_error("Transport frame exceeds 64 KiB.");
            if (input.size() < header_size + size) break;
            if (!dispatch(channel, input[0], input.substr(header_size, size))) return 0;
            input.erase(0, header_size + size);
        }
    }
}
}

int main(int argc, char** argv) {
    try {
        if (argc > 9) throw std::runtime_error("Too many ICE servers.");
        std::vector<std::string> servers(argv + 1, argv + argc);
        termrelay::PeerChannel channel(servers);
        return run(channel);
    } catch (const std::exception&) {
        emit('E', "WebRTC initialization or negotiation failed.");
        return 1;
    }
}
