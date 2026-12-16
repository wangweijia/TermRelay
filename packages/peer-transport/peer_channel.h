#pragma once

#include <memory>
#include <string>
#include <vector>

namespace termrelay {

class PeerChannel {
public:
    struct Event {
        enum class Kind { Description, Open, Message, Closed, Overflow };
        Kind kind;
        std::string text;
    };

    explicit PeerChannel(const std::vector<std::string>& ice_servers);
    ~PeerChannel();
    PeerChannel(const PeerChannel&) = delete;
    PeerChannel& operator=(const PeerChannel&) = delete;

    void offer();
    void receive_offer(const std::string& sdp);
    void receive_answer(const std::string& sdp);
    bool send(const std::string& message);
    std::vector<Event> take_events();

private:
    class Impl;
    std::unique_ptr<Impl> impl_;
};
}
