#pragma once
#include "peer_channel.h"
#include <nlohmann/json.hpp>
#include <chrono>
#include <memory>
#include <optional>
#include <string>

namespace connection {

class PeerLink {
public:
    enum class State { Idle, Connecting, Verified, Failed };

    void begin(const nlohmann::json& grant, std::string connection);
    void accept_answer(const nlohmann::json& response);
    std::optional<nlohmann::json> poll(const std::string& seed);
    bool send(const nlohmann::json& request);
    std::vector<nlohmann::json> take_acknowledgements();
    void reset(State state = State::Idle);
    const std::string& grant_id() const { return grant_id_; }
    State state() const { return state_; }

private:
    std::unique_ptr<termrelay::PeerChannel> channel_;
    std::string grant_id_, connection_id_, host_key_;
    std::chrono::steady_clock::time_point deadline_;
    State state_ = State::Idle;
    bool answered_ = false;
    std::vector<nlohmann::json> acknowledgements_;
};
}
