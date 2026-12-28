#pragma once

#include <algorithm>
#include <array>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <unordered_map>
#include <vector>

#include "connection.h"
#include "../receiver_config.h"
#include "../utils/nak_dedup.h"

extern "C" {
#include "../common.h"
}

namespace srtla::connection {

using srtla::utils::NakHashEntry;

class ConnectionGroup {
public:
    ConnectionGroup(const char *client_id, time_t timestamp);
    ~ConnectionGroup();

    const std::array<char, SRTLA_ID_LEN> &id() const { return id_; }

    void add_connection(const ConnectionPtr &conn);
    void remove_connection(const ConnectionPtr &conn);

    std::vector<ConnectionPtr> &connections() { return conns_; }
    const std::vector<ConnectionPtr> &connections() const { return conns_; }

    time_t created_at() const { return created_at_; }

    // Losing all links, even before media arrives, does not reopen REG1.
    bool awaiting_first_link() const { return !joined_ && !data_seen_ && conns_.empty(); }

    // True once the group has forwarded at least one real SRT packet. Used to
    // distinguish authenticated, streaming groups from unauthenticated "ghost"
    // groups created by a REG1 flood, which are reaped/evicted aggressively.
    bool has_seen_data() const { return data_seen_; }
    void mark_data_seen() { data_seen_ = true; }

    // True once the SRT server has ACKed media for this group, i.e. the session
    // was accepted and is running. The SRT server (srt-live-server) accepts the
    // handshake before checking stream auth and, on failure, simply closes the
    // socket (SHUTDOWN) instead of sending a handshake rejection. A SHUTDOWN
    // before the group is established therefore indicates a rejected/failed
    // connection rather than a legitimate end-of-stream.
    bool is_established() const { return established_; }
    void mark_established() { established_ = true; }
    // The SRT server is gone, so the next session has to be accepted again.
    void clear_established() {
        established_ = false;
        for (auto &session : sessions_) {
            session.refused_sn = session.newest_sn;
        }
    }

    // A server on another host can be gone while its packets are still on the
    // way. So the group remembers its last SRT sessions, and a packet for one of
    // them does not count for the next one. A packet for an unknown session does.

    // The server answered a login. Each side sends to the other side's id.
    void add_session(uint32_t client_id, uint32_t server_id) {
        const auto known = find_session(client_id);
        if (known != sessions_.end() && known->server_id == server_id) {
            return; // The same answer again.
        }
        if (known != sessions_.end()) {
            sessions_.erase(known);
        } else if (sessions_.size() == kMaxSessions) {
            sessions_.erase(sessions_.begin());
        }
        sessions_.push_back({client_id, server_id, false, {}, {}});
    }
    void note_sent(uint32_t server_id, uint32_t sn) {
        for (auto &session : sessions_) {
            if (session.server_id == server_id && is_newer(sn, session.newest_sn)) {
                session.newest_sn = sn;
            }
        }
    }
    // The server has all media up to sn. If some of it was sent after the last
    // refusal, the server is running. Otherwise the ACK can be from before.
    void note_ack(uint32_t client_id, std::optional<uint32_t> sn) {
        const auto session = find_session(client_id);
        if (session != sessions_.end()) {
            session->accepted = true;
        }
        if (session == sessions_.end() || is_newer(sn, session->refused_sn)) {
            mark_established();
        }
    }
    // Whether a SHUTDOWN for this session means that its login was rejected.
    bool is_rejection(uint32_t client_id) {
        const auto session = find_session(client_id);
        return !established_ && (session == sessions_.end() || !session->accepted);
    }

    int srt_socket() const { return srt_sock_; }
    void set_srt_socket(int sock);

    const struct sockaddr_storage &last_address() const { return last_addr_; }
    void set_last_address(const struct sockaddr_storage &addr) { last_addr_ = addr; }

    uint64_t total_target_bandwidth() const { return total_target_bandwidth_; }
    void set_total_target_bandwidth(uint64_t bw) { total_target_bandwidth_ = bw; }

    time_t last_quality_eval() const { return last_quality_eval_; }
    void set_last_quality_eval(time_t ts) { last_quality_eval_ = ts; }

    time_t last_load_balance_eval() const { return last_load_balance_eval_; }
    void set_last_load_balance_eval(time_t ts) { last_load_balance_eval_ = ts; }
 
    bool load_balancing_enabled() const { return load_balancing_enabled_; }
    void set_load_balancing_enabled(bool enabled) { load_balancing_enabled_ = enabled; }


    std::unordered_map<std::string, NakHashEntry> &nak_cache() { return nak_cache_; }

    std::vector<struct sockaddr_storage> get_client_addresses() const;
    void write_socket_info_file() const;
    void remove_socket_info_file() const;

    void set_epoll_fd(int fd) { epoll_fd_ = fd; }

private:
    struct SrtSession {
        uint32_t client_id;
        uint32_t server_id;
        bool accepted; // The server has ACKed its media.
        std::optional<uint32_t> newest_sn;  // Of the media sent to the server.
        std::optional<uint32_t> refused_sn; // newest_sn at the last refusal.
    };
    static constexpr size_t kMaxSessions = 8;

    std::vector<SrtSession>::iterator find_session(uint32_t client_id) {
        return std::find_if(sessions_.begin(), sessions_.end(),
                            [client_id](const SrtSession &session) { return session.client_id == client_id; });
    }
    // SRT sequence numbers have 31 bits and wrap. Any number is newer than none.
    static bool is_newer(std::optional<uint32_t> a, std::optional<uint32_t> b) {
        return !b || (a && static_cast<int32_t>((*a - *b) << 1U) > 0);
    }

    std::array<char, SRTLA_ID_LEN> id_ {};
    std::vector<ConnectionPtr> conns_;
    time_t created_at_ = 0;
    bool joined_ = false;
    bool data_seen_ = false;
    bool established_ = false;
    std::vector<SrtSession> sessions_; // The last ones, oldest first.
    int srt_sock_ = -1;
    struct sockaddr_storage last_addr_ {};

    uint64_t total_target_bandwidth_ = 0;
    time_t last_quality_eval_ = 0;
    time_t last_load_balance_eval_ = 0;
    bool load_balancing_enabled_ = true;


    std::unordered_map<std::string, NakHashEntry> nak_cache_;
    int epoll_fd_ = -1;
};

using ConnectionGroupPtr = std::shared_ptr<ConnectionGroup>;

} // namespace srtla::connection
