#include "peer_link.h"
#include "peer_identity.h"

#include <chrono>
#include <cstdlib>
#include <string_view>
#include <utility>

namespace connection {
namespace {
using Json = nlohmann::json;
std::int64_t timestamp() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::system_clock::now().time_since_epoch()).count();
}

std::vector<std::string> ice_servers() {
    const auto* configured = std::getenv("TERMRELAY_PEER_STUN");
    if (!configured) return {"stun:stun.cloudflare.com:3478"};
    if (std::string_view(configured).rfind("stun:", 0) == 0) return {configured};
    return {};
}
}

void PeerLink::begin(const Json& grant, std::string connection) {
    reset();
    try {
        grant_id_ = grant.at("id").get<std::string>();
        host_key_ = grant.at("host").at("publicKey").get<std::string>();
        connection_id_ = std::move(connection);
        channel_ = std::make_unique<termrelay::PeerChannel>(ice_servers());
        deadline_ = std::chrono::steady_clock::now() + std::chrono::seconds(25);
        state_ = State::Connecting;
        channel_->offer();
    } catch (...) { reset(State::Failed); }
}

void PeerLink::accept_answer(const Json& response) {
    if (!channel_ || answered_) return;
    try {
        if (response.at("kind") != "answer" || response.at("grantId") != grant_id_ ||
            response.at("connectionId") != connection_id_) return;
        const auto issued = response.at("issuedAt").get<std::int64_t>();
        const auto time = timestamp();
        const auto& sdp = response.at("sdp").get_ref<const std::string&>();
        if (issued < time - 60'000 || issued > time + 60'000 || sdp.empty() || sdp.size() > 32'768 ||
            !verify_peer_signal(host_key_, response.at("signature").get_ref<const std::string&>(), grant_id_,
                                connection_id_, "answer", issued, sdp)) {
            reset(State::Failed);
            return;
        }
        channel_->receive_answer(sdp);
        answered_ = true;
    } catch (...) { reset(State::Failed); }
}

std::optional<Json> PeerLink::poll(const std::string& seed) {
    if (!channel_) return std::nullopt;
    if (state_ == State::Connecting && std::chrono::steady_clock::now() >= deadline_) {
        reset(State::Failed);
        return std::nullopt;
    }
    try {
        for (auto& event : channel_->take_events()) {
            using Kind = termrelay::PeerChannel::Event::Kind;
            if (event.kind == Kind::Description) {
                const auto time = timestamp();
                const auto signature = sign_peer_signal(seed, grant_id_, connection_id_, "offer", time, event.text);
                return Json{{"grantId", grant_id_}, {"connectionId", connection_id_}, {"kind", "offer"},
                            {"issuedAt", time}, {"sdp", std::move(event.text)}, {"signature", signature}};
            }
            if (event.kind == Kind::Open && !channel_->send("ping:" + connection_id_)) {
                reset(State::Failed);
                break;
            }
            if (event.kind == Kind::Message && event.text == "pong:" + connection_id_) {
                state_ = State::Verified;
            } else if (event.kind == Kind::Message && state_ == State::Verified) {
                auto ack = Json::parse(event.text, nullptr, false);
                if (!ack.is_object() || ack.value("type", "") != "turn.ack" || acknowledgements_.size() >= 4) {
                    reset(State::Failed);
                    break;
                }
                acknowledgements_.push_back(std::move(ack));
            }
            if (event.kind == Kind::Closed || event.kind == Kind::Overflow) {
                reset(State::Failed);
                break;
            }
        }
    } catch (...) { reset(State::Failed); }
    return std::nullopt;
}

bool PeerLink::send(const Json& request) {
    if (state_ != State::Verified || !channel_) return false;
    try { return channel_->send(request.dump()); }
    catch (...) { return false; }
}

std::vector<Json> PeerLink::take_acknowledgements() {
    return std::exchange(acknowledgements_, {});
}

void PeerLink::reset(State state) {
    channel_.reset();
    grant_id_.clear();
    host_key_.clear();
    connection_id_.clear();
    answered_ = false;
    acknowledgements_.clear();
    state_ = state;
}
}
