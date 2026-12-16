#include "peer_channel.h"

#include <rtc/rtc.hpp>
#include <mutex>
#include <stdexcept>
#include <utility>

namespace termrelay {
namespace {
constexpr const char* channel_label = "termrelay-peer-v1";
constexpr std::size_t max_message_bytes = 64 * 1024;
constexpr std::size_t max_queued_bytes = 256 * 1024;
constexpr std::size_t max_queued_events = 128;

struct Inbox {
    std::mutex lock;
    std::vector<PeerChannel::Event> events;
    std::size_t bytes = 0;
    bool overflow = false;
    std::shared_ptr<rtc::DataChannel> channel;

    void push(PeerChannel::Event::Kind kind, std::string text = {}) {
        std::lock_guard guard(lock);
        if (overflow) return;
        if (text.size() > max_message_bytes || bytes + text.size() > max_queued_bytes || events.size() >= max_queued_events) {
            events.clear();
            events.push_back({PeerChannel::Event::Kind::Overflow, {}});
            overflow = true;
            return;
        }
        bytes += text.size();
        events.push_back({kind, std::move(text)});
    }
};

void setup_channel(const std::shared_ptr<Inbox>& inbox, std::shared_ptr<rtc::DataChannel> channel) {
    if (channel->label() != channel_label) { channel->close(); return; }
    bool duplicate = false;
    {
        std::lock_guard guard(inbox->lock);
        duplicate = static_cast<bool>(inbox->channel);
        if (!duplicate) inbox->channel = channel;
    }
    if (duplicate) { channel->close(); return; }
    const std::weak_ptr<Inbox> state = inbox;
    channel->onOpen([state] {
        if (const auto inbox = state.lock()) inbox->push(PeerChannel::Event::Kind::Open);
    });
    channel->onClosed([state] {
        if (const auto inbox = state.lock()) inbox->push(PeerChannel::Event::Kind::Closed);
    });
    channel->onError([state](std::string error) {
        if (const auto inbox = state.lock()) inbox->push(PeerChannel::Event::Kind::Closed, std::move(error));
    });
    channel->onMessage([state](rtc::message_variant message) {
        if (const auto inbox = state.lock()) {
            if (auto text = std::get_if<std::string>(&message)) inbox->push(PeerChannel::Event::Kind::Message, std::move(*text));
            else inbox->push(PeerChannel::Event::Kind::Overflow);
        }
    });
}
}

class PeerChannel::Impl {
public:
    explicit Impl(const std::vector<std::string>& ice_servers) {
        rtc::Configuration config;
        config.disableAutoNegotiation = true;
        config.maxMessageSize = max_message_bytes;
        for (const auto& url : ice_servers) config.iceServers.emplace_back(url);
        peer = std::make_shared<rtc::PeerConnection>(config);
        const std::weak_ptr<Inbox> state = inbox;
        const std::weak_ptr<rtc::PeerConnection> connection = peer;
        peer->onGatheringStateChange([state, connection](rtc::PeerConnection::GatheringState gathering) {
            if (gathering != rtc::PeerConnection::GatheringState::Complete) return;
            const auto inbox = state.lock();
            const auto peer = connection.lock();
            if (inbox && peer) {
                if (auto description = peer->localDescription()) inbox->push(Event::Kind::Description, std::string(*description));
            }
        });
        peer->onStateChange([state](rtc::PeerConnection::State connection_state) {
            if (connection_state == rtc::PeerConnection::State::Disconnected ||
                connection_state == rtc::PeerConnection::State::Failed || connection_state == rtc::PeerConnection::State::Closed) {
                if (const auto inbox = state.lock()) inbox->push(Event::Kind::Closed);
            }
        });
        peer->onDataChannel([state](std::shared_ptr<rtc::DataChannel> channel) {
            if (const auto inbox = state.lock()) setup_channel(inbox, std::move(channel));
        });
    }

    ~Impl() { peer->close(); }

    std::shared_ptr<Inbox> inbox = std::make_shared<Inbox>();
    std::shared_ptr<rtc::PeerConnection> peer;
};

PeerChannel::PeerChannel(const std::vector<std::string>& ice_servers) : impl_(std::make_unique<Impl>(ice_servers)) {}
PeerChannel::~PeerChannel() = default;

void PeerChannel::offer() {
    setup_channel(impl_->inbox, impl_->peer->createDataChannel(channel_label));
    impl_->peer->setLocalDescription(rtc::Description::Type::Offer);
}

void PeerChannel::receive_offer(const std::string& sdp) {
    impl_->peer->setRemoteDescription(rtc::Description(sdp, rtc::Description::Type::Offer));
    impl_->peer->setLocalDescription(rtc::Description::Type::Answer);
}

void PeerChannel::receive_answer(const std::string& sdp) {
    impl_->peer->setRemoteDescription(rtc::Description(sdp, rtc::Description::Type::Answer));
}

bool PeerChannel::send(const std::string& message) {
    std::shared_ptr<rtc::DataChannel> channel;
    {
        std::lock_guard guard(impl_->inbox->lock);
        if (impl_->inbox->overflow) return false;
        channel = impl_->inbox->channel;
    }
    if (!channel || !channel->isOpen() || message.size() > max_message_bytes ||
        channel->bufferedAmount() + message.size() > max_queued_bytes) return false;
    // A false return from libdatachannel means queued, not rejected.
    channel->send(message);
    return true;
}

std::vector<PeerChannel::Event> PeerChannel::take_events() {
    std::lock_guard guard(impl_->inbox->lock);
    impl_->inbox->bytes = 0;
    return std::exchange(impl_->inbox->events, {});
}
}
