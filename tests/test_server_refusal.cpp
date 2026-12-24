/*
    srtla - SRT transport proxy with link aggregation
    Copyright (C) 2026 CeraLive

    The SRT server goes away and comes back while a group is streaming.

    Refusals come from the kernel. To "stop", the fake server connects its
    socket to another peer: the group's packets then find no listener and are
    refused, yet no other process can take the port. Connecting back to the
    group "restarts" it. Loopback delivers synchronously, so nothing here waits
    on a timer.
*/

#include <gtest/gtest.h>
#include <spdlog/sinks/ostream_sink.h>
#include <spdlog/spdlog.h>

#include <algorithm>
#include <deque>
#include <sstream>
#include <string>
#include <tuple>

#include "handler_harness.h"

// Only this executable controls the monotonic clock used for log throttling.
static uint64_t now_ms = 10000;
extern "C" int __wrap_get_ms(uint64_t *ms) {
    *ms = now_ms;
    return 0;
}

// Results for the next reads of one socket: an errno, 0 for a real read, or
// kExtraPacket for one more ACK. The kernel does not produce these on demand.
constexpr int kExtraPacket = -1;
struct Reads {
    int fd = -1;
    std::deque<int> next;
    int calls = 0;
};
static Reads reads;
extern "C" ssize_t __real_recv(int, void *, size_t, int);
extern "C" ssize_t __wrap_recv(int fd, void *buf, size_t len, int flags) {
    if (fd != reads.fd) {
        return __real_recv(fd, buf, len, flags);
    }
    ++reads.calls;
    if (reads.next.empty()) {
        return __real_recv(fd, buf, len, flags);
    }
    const int result = reads.next.front();
    reads.next.pop_front();
    if (result == 0) {
        return __real_recv(fd, buf, len, flags);
    }
    if (result == kExtraPacket) {
        srt_header_t ack {};
        ack.type = htons(SRT_TYPE_ACK);
        std::memcpy(buf, &ack, sizeof(ack));
        return sizeof(ack);
    }
    errno = result;
    return -1;
}

namespace srtla::test {
namespace {

enum class By { Receive, Send };

constexpr uint32_t kOldSession = 0x1234, kNewSession = 0x5678, kThirdSession = 0x9abc;

struct Packet {
    uint16_t type;
    uint32_t session;
    uint32_t serial;
    bool operator==(const Packet &other) const {
        return type == other.type && session == other.session && serial == other.serial;
    }
    friend void PrintTo(const Packet &packet, std::ostream *out) {
        *out << std::hex << packet.type << " to " << packet.session << std::dec << " #" << packet.serial;
    }
};

class ServerRefusal : public testing::Test {
protected:
    HandlerHarness harness;
    Client first = harness.make_client(), second = harness.make_client();
    connection::ConnectionGroupPtr group;
    utils::AuthRateLimiter limiter;
    metrics::Exporter exporter{harness.registry(), limiter};
    int server = -1;
    int epoll = epoll_create1(EPOLL_CLOEXEC);
    sockaddr_storage address{}, source{};
    std::unique_ptr<protocol::SRTHandler> handler;
    const char data[SRT_MIN_LEN] {};
    time_t epoch = 0;
    uint32_t serial = 0;
    std::vector<Packet> sent; // By the server, since the last expect_relayed().

    void SetUp() override {
        // cleanup_inactive() remembers its last run for the whole process.
        now_ms += (GROUP_TIMEOUT + CLEANUP_PERIOD + 1) * 1000;
        epoch = static_cast<time_t>(now_ms / 1000);
        ASSERT_GE(epoll, 0);
        std::vector<uint8_t> reply;
        first.send_reg1(make_client_id(1));
        ASSERT_EQ(harness.pump(epoch), 1);
        ASSERT_TRUE(first.recv_one(reply));
        ASSERT_EQ(pkt_type(reply), SRTLA_TYPE_REG2);
        const auto id = extract_full_id(reply);
        for (auto *link : {&first, &second}) {
            link->send_reg2(id);
            ASSERT_EQ(harness.pump(epoch), 1);
            ASSERT_TRUE(link->recv_one(reply));
            ASSERT_EQ(pkt_type(reply), SRTLA_TYPE_REG3);
        }
        group = harness.registry().groups().at(0);
        group->set_last_address(group->connections().at(0)->address());
    }

    void TearDown() override {
        reads = {};
        harness.registry().groups().clear();
        group.reset();
        if (server >= 0) close(server);
        if (epoll >= 0) close(epoll);
    }

    void start_server(int family = AF_INET) {
        address = loopback_addr(0, family);
        server = socket(family, SOCK_DGRAM | SOCK_NONBLOCK, 0);
        ASSERT_GE(server, 0);
        ASSERT_EQ(bind(server, reinterpret_cast<sockaddr *>(&address), sizeof(address)), 0);
        socklen_t len = sizeof(address);
        ASSERT_EQ(getsockname(server, reinterpret_cast<sockaddr *>(&address), &len), 0);
        handler = std::make_unique<protocol::SRTHandler>(harness.recv_fd(), address, epoll,
                                                        harness.registry(), limiter);
        ASSERT_TRUE(forward_data());
        char received[MTU];
        len = sizeof(source);
        ASSERT_EQ(recvfrom(server, received, sizeof(received), 0,
                           reinterpret_cast<sockaddr *>(&source), &len),
                  static_cast<ssize_t>(sizeof(data)));
        ASSERT_NO_FATAL_FAILURE(connect_server(source));
    }

    void connect_server(const sockaddr_storage &peer) {
        ASSERT_EQ(connect(server, reinterpret_cast<const sockaddr *>(&peer), sizeof(peer)), 0);
    }

    // Leaves one refusal pending on the group's socket.
    void stop_server() {
        ASSERT_NO_FATAL_FAILURE(connect_server(address));
        ASSERT_NO_FATAL_FAILURE(refuse_one());
    }

    void refuse_one() {
        ASSERT_TRUE(forward_data());
        pollfd event {group->srt_socket(), 0, 0};
        ASSERT_EQ(poll(&event, 1, 500), 1);
        ASSERT_TRUE(event.revents & POLLERR);
    }

    bool forward_data() { return handler->forward_to_srt_server(group, data, sizeof(data)); }

    bool forward_handshake(uint32_t id) {
        srt_handshake_t request {};
        request.header.type = htons(SRT_TYPE_HANDSHAKE);
        request.source_id = htonl(id);
        return handler->forward_to_srt_server(group, reinterpret_cast<const char *>(&request), sizeof(request));
    }

    void login(uint32_t id) {
        ASSERT_TRUE(forward_handshake(id));
        srt_handshake_t request {};
        ASSERT_EQ(recv(server, &request, sizeof(request), 0), static_cast<ssize_t>(sizeof(request)));
        ASSERT_EQ(request.source_id, htonl(id));
        // Nothing sent before it, such as the packet that met the refusal, arrived.
        ASSERT_EQ(recv(server, &request, sizeof(request), 0), -1);
    }

    void server_sends(uint16_t type, uint32_t id, size_t length = SRT_MIN_LEN) {
        srt_header_t packet {};
        packet.type = htons(type);
        packet.dest_id = htonl(id);
        packet.timestamp = htonl(++serial);
        ASSERT_EQ(send(server, &packet, length, 0), static_cast<ssize_t>(length));
        sent.push_back({type, id, serial});
    }

    // What the main loop does for every event on the group's socket.
    void read_all() {
        pollfd event {group->srt_socket(), POLLIN, 0};
        while (registered() && poll(&event, 1, 0) == 1) {
            handler->handle_srt_data(group);
        }
    }

    void reply(uint16_t type, uint32_t id) {
        ASSERT_NO_FATAL_FAILURE(server_sends(type, id));
        read_all();
    }

    // Takes the pending refusal on one path.
    void take_refusal(By path) {
        const auto before = metrics::value(metrics::SRT_REFUSED);
        if (path == By::Send) {
            // This packet is lost even if the server is back already.
            const bool kept = forward_handshake(kNewSession);
            EXPECT_EQ(kept, registered());
        } else {
            handler->handle_srt_data(group);
        }
        EXPECT_EQ(metrics::value(metrics::SRT_REFUSED), before + 1);
    }

    void establish() {
        ASSERT_NO_FATAL_FAILURE(start_server());
        ASSERT_NO_FATAL_FAILURE(reply(SRT_TYPE_ACK, kOldSession));
        ASSERT_TRUE(group->is_established());
    }

    bool registered() { return !harness.registry().groups().empty(); }

    static uint64_t failures() { return metrics::value(metrics::AUTH_FAILURES); }

    void expect_retained() {
        ASSERT_EQ(harness.registry().groups().size(), 1u);
        EXPECT_EQ(harness.registry().groups().front(), group);
        EXPECT_EQ(group->connections().size(), 2u);
    }

    // The server closes a session it never acknowledged.
    void expect_rejection(uint32_t id) {
        const auto failed = failures();
        const auto removed = metrics::value(metrics::GROUPS_REMOVED_AUTH);
        ASSERT_NO_FATAL_FAILURE(reply(SRT_TYPE_SHUTDOWN, id));
        EXPECT_EQ(failures(), failed + 1);
        EXPECT_EQ(metrics::value(metrics::GROUPS_REMOVED_AUTH), removed + 1);
        EXPECT_FALSE(registered());
    }

    static std::vector<Packet> received(const Client &link) {
        std::vector<Packet> packets;
        std::vector<uint8_t> packet;
        while (link.recv_one(packet, 0)) {
            srt_header_t header {};
            std::memcpy(&header, packet.data(), std::min(packet.size(), sizeof(header)));
            packets.push_back({ntohs(header.type), ntohl(header.dest_id), ntohl(header.timestamp)});
        }
        return packets;
    }

    // Both links got what the server sent since the last check, once and in
    // order: ACKs on every link, the rest on the last used one only.
    void expect_relayed() {
        std::vector<Packet> acks;
        for (const auto &packet : sent) {
            if (packet.type == SRT_TYPE_ACK) acks.push_back(packet);
        }
        EXPECT_EQ(received(first), sent);
        EXPECT_EQ(received(second), acks);
        sent.clear();
    }

    // Scripts the reads that follow the pending refusal.
    void script_drain(By path, std::deque<int> next) {
        if (path == By::Receive) {
            next.push_front(0); // Reads the refusal itself.
        }
        reads = {group->srt_socket(), std::move(next), 0};
    }
};

class RefusalPath : public ServerRefusal, public testing::WithParamInterface<By> {};

std::string path_name(By path) { return path == By::Send ? "Send" : "Receive"; }

INSTANTIATE_TEST_SUITE_P(Taken, RefusalPath, testing::Values(By::Receive, By::Send),
                         [](const auto &info) { return "By" + path_name(info.param); });

// --- Order of old messages, the refusal and the next session --------------

// What the old server sent that is still unread when it goes away.
struct Unread {
    const char *name;
    bool established; // An earlier ACK was read already.
    std::vector<uint16_t> packets;
    friend void PrintTo(const Unread &unread, std::ostream *out) { *out << unread.name; }
};

const Unread kUnread[] = {
    {"FirstAck", false, {SRT_TYPE_ACK}},
    {"FirstAckThenClosed", false, {SRT_TYPE_ACK, SRT_TYPE_SHUTDOWN}},
    {"Ack", true, {SRT_TYPE_ACK}},
    {"Closed", true, {SRT_TYPE_SHUTDOWN}},
    {"AckThenClosed", true, {SRT_TYPE_ACK, SRT_TYPE_SHUTDOWN}},
};

enum class Restart { BeforeRefusalIsTaken, AfterRefusalIsTaken };
enum class NextLogin { BeforeReading, AfterReading };

class RefusalOrder : public ServerRefusal,
                     public testing::WithParamInterface<std::tuple<Unread, By, Restart, NextLogin>> {};

TEST_P(RefusalOrder, OldMessagesDoNotTouchTheNextSession) {
    const auto &[unread, path, restart, next_login] = GetParam();
    ASSERT_NO_FATAL_FAILURE(start_server());
    if (unread.established) {
        ASSERT_NO_FATAL_FAILURE(reply(SRT_TYPE_ACK, kOldSession));
    }
    expect_relayed();
    const auto failed = failures();
    const auto refused = metrics::value(metrics::SRT_REFUSED);
    for (uint16_t type : unread.packets) {
        ASSERT_NO_FATAL_FAILURE(server_sends(type, kOldSession));
    }

    ASSERT_NO_FATAL_FAILURE(stop_server());
    if (restart == Restart::BeforeRefusalIsTaken) {
        ASSERT_NO_FATAL_FAILURE(connect_server(source));
    }
    ASSERT_NO_FATAL_FAILURE(take_refusal(path));
    expect_relayed(); // Before anything else happens on the socket.
    if (restart == Restart::AfterRefusalIsTaken) {
        ASSERT_NO_FATAL_FAILURE(connect_server(source));
    }
    if (next_login == NextLogin::AfterReading) {
        read_all();
    }

    ASSERT_NO_FATAL_FAILURE(expect_retained());
    ASSERT_NO_FATAL_FAILURE(login(kNewSession));
    read_all();
    ASSERT_NO_FATAL_FAILURE(expect_retained());
    EXPECT_FALSE(group->is_established());
    EXPECT_EQ(failures(), failed);
    EXPECT_EQ(metrics::value(metrics::SRT_REFUSED), refused + 1);
    expect_relayed(); // Nothing came later.

    expect_rejection(kNewSession);
}

INSTANTIATE_TEST_SUITE_P(
    Unread, RefusalOrder,
    testing::Combine(testing::ValuesIn(kUnread), testing::Values(By::Receive, By::Send),
                     testing::Values(Restart::BeforeRefusalIsTaken, Restart::AfterRefusalIsTaken),
                     testing::Values(NextLogin::BeforeReading, NextLogin::AfterReading)),
    [](const auto &info) {
        return std::string(std::get<0>(info.param).name) + "_By" + path_name(std::get<1>(info.param)) +
               (std::get<2>(info.param) == Restart::BeforeRefusalIsTaken ? "_BackFirst" : "_BackLater") +
               (std::get<3>(info.param) == NextLogin::BeforeReading ? "_LoginFirst" : "_ReadFirst");
    });

TEST_P(RefusalPath, OldServerRejectionCountsAndStopsTheReading) {
    ASSERT_NO_FATAL_FAILURE(start_server());
    const auto failed = failures();
    const auto read = metrics::value(metrics::SRT_PACKETS_RECEIVED);
    ASSERT_NO_FATAL_FAILURE(server_sends(SRT_TYPE_SHUTDOWN, kOldSession));
    ASSERT_NO_FATAL_FAILURE(server_sends(SRT_TYPE_ACK, kOldSession));
    ASSERT_NO_FATAL_FAILURE(stop_server());
    ASSERT_NO_FATAL_FAILURE(take_refusal(GetParam()));
    EXPECT_EQ(failures(), failed + 1);
    EXPECT_FALSE(registered());

    // The group is gone, so the ACK behind the rejection stays unread.
    EXPECT_EQ(metrics::value(metrics::SRT_PACKETS_RECEIVED), read + 1);
    sent.pop_back();
    expect_relayed();
    srt_header_t left {};
    ASSERT_EQ(recv(group->srt_socket(), &left, sizeof(left), 0), static_cast<ssize_t>(sizeof(left)));
    EXPECT_EQ(ntohl(left.timestamp), serial);
}

std::string read_name(int result) {
    return result == EINTR ? "Interrupted" : result == ENOBUFS ? "NoBuffers" : "Packet";
}

class DrainRead : public ServerRefusal, public testing::WithParamInterface<std::tuple<By, int>> {};

INSTANTIATE_TEST_SUITE_P(Failing, DrainRead,
                         testing::Combine(testing::Values(By::Receive, By::Send), testing::Values(EINTR, ENOBUFS)),
                         [](const auto &info) {
                             return read_name(std::get<1>(info.param)) + "_By" + path_name(std::get<0>(info.param));
                         });

TEST_P(DrainRead, FailedReadIsNotAnEmptyQueue) {
    const auto [path, error] = GetParam();
    ASSERT_NO_FATAL_FAILURE(establish());
    expect_relayed();
    const auto failed = failures();
    ASSERT_NO_FATAL_FAILURE(server_sends(SRT_TYPE_ACK, kOldSession));
    ASSERT_NO_FATAL_FAILURE(server_sends(SRT_TYPE_SHUTDOWN, kOldSession));
    ASSERT_NO_FATAL_FAILURE(stop_server());
    script_drain(path, {error, error, 0, error, 0, error});
    ASSERT_NO_FATAL_FAILURE(take_refusal(path));
    expect_relayed();
    ASSERT_NO_FATAL_FAILURE(expect_retained());
    EXPECT_FALSE(group->is_established());
    EXPECT_EQ(failures(), failed);

    ASSERT_NO_FATAL_FAILURE(connect_server(source));
    ASSERT_NO_FATAL_FAILURE(login(kNewSession));
    expect_rejection(kNewSession);
}

TEST_F(ServerRefusal, FailedReadOutsideADrainIsLeftForTheNextEvent) {
    ASSERT_NO_FATAL_FAILURE(establish());
    expect_relayed();
    for (int error : {EINTR, ENOBUFS}) {
        SCOPED_TRACE(read_name(error));
        ASSERT_NO_FATAL_FAILURE(server_sends(SRT_TYPE_ACK, kOldSession));
        reads = {group->srt_socket(), {error}, 0};
        handler->handle_srt_data(group);
        EXPECT_EQ(reads.calls, 1);
        EXPECT_TRUE(group->is_established());
        ASSERT_NO_FATAL_FAILURE(expect_retained());
        read_all();
        expect_relayed();
    }
}

// A drain reads at most 10,000 times, whichever path noticed that the server is
// gone, and one of these reads has to find the queue empty.
constexpr size_t kLargestBacklog = 9999;

class DrainLimit : public DrainRead {};

INSTANTIATE_TEST_SUITE_P(Backlog, DrainLimit,
                         testing::Combine(testing::Values(By::Receive, By::Send),
                                          testing::Values(EINTR, ENOBUFS, kExtraPacket)),
                         [](const auto &info) {
                             return read_name(std::get<1>(info.param)) + "_By" + path_name(std::get<0>(info.param));
                         });

TEST_P(DrainLimit, LargestBacklogIsDrained) {
    const auto [path, result] = GetParam();
    ASSERT_NO_FATAL_FAILURE(establish());
    ASSERT_NO_FATAL_FAILURE(stop_server());
    script_drain(path, std::deque<int>(kLargestBacklog, result));
    ASSERT_NO_FATAL_FAILURE(take_refusal(path));
    EXPECT_TRUE(reads.next.empty());
    ASSERT_NO_FATAL_FAILURE(expect_retained());
    EXPECT_FALSE(group->is_established());
}

// The queue was not shown to be empty, so the group ends instead of guessing.
TEST_P(DrainLimit, OneMoreEndsTheGroup) {
    const auto [path, result] = GetParam();
    ASSERT_NO_FATAL_FAILURE(establish());
    ASSERT_NO_FATAL_FAILURE(stop_server());
    const auto failed = failures();
    const auto removed = metrics::value(metrics::GROUPS_REMOVED_SRT_ERROR);
    script_drain(path, std::deque<int>(kLargestBacklog + 1, result));
    ASSERT_NO_FATAL_FAILURE(take_refusal(path));
    EXPECT_TRUE(reads.next.empty());
    EXPECT_FALSE(registered());
    EXPECT_EQ(metrics::value(metrics::GROUPS_REMOVED_SRT_ERROR), removed + 1);
    EXPECT_EQ(failures(), failed);
}

TEST_P(RefusalPath, AcceptedSessionAfterRestartEndsNormally) {
    ASSERT_NO_FATAL_FAILURE(establish());
    ASSERT_NO_FATAL_FAILURE(server_sends(SRT_TYPE_SHUTDOWN, kOldSession));
    ASSERT_NO_FATAL_FAILURE(stop_server());
    ASSERT_NO_FATAL_FAILURE(take_refusal(GetParam()));
    ASSERT_NO_FATAL_FAILURE(connect_server(source));
    const auto failed = failures();
    ASSERT_NO_FATAL_FAILURE(login(kNewSession));
    ASSERT_NO_FATAL_FAILURE(reply(SRT_TYPE_ACK, kNewSession));
    EXPECT_TRUE(group->is_established());
    ASSERT_NO_FATAL_FAILURE(reply(SRT_TYPE_SHUTDOWN, kNewSession));
    EXPECT_EQ(failures(), failed);
    expect_retained();
}

TEST_P(RefusalPath, SecondOutageDuringLoginKeepsTheGroup) {
    ASSERT_NO_FATAL_FAILURE(establish());
    ASSERT_NO_FATAL_FAILURE(server_sends(SRT_TYPE_ACK, kOldSession));
    ASSERT_NO_FATAL_FAILURE(stop_server());
    ASSERT_NO_FATAL_FAILURE(take_refusal(GetParam()));
    ASSERT_NO_FATAL_FAILURE(connect_server(source));
    ASSERT_NO_FATAL_FAILURE(login(kNewSession));
    read_all();
    ASSERT_NO_FATAL_FAILURE(server_sends(SRT_TYPE_ACK, kNewSession));
    ASSERT_NO_FATAL_FAILURE(stop_server());
    ASSERT_NO_FATAL_FAILURE(take_refusal(GetParam()));
    read_all();
    ASSERT_NO_FATAL_FAILURE(connect_server(source));
    ASSERT_NO_FATAL_FAILURE(expect_retained());
    ASSERT_NO_FATAL_FAILURE(login(kThirdSession));
    expect_rejection(kThirdSession);
}

// irl-srt-server closes a new login, before acknowledging it, to evict a stale
// publisher of the same stream. The client logs in again over the same links.
TEST_F(ServerRefusal, HealthyServerMayCloseAReplacementLogin) {
    ASSERT_NO_FATAL_FAILURE(establish());
    const auto failed = failures();
    ASSERT_NO_FATAL_FAILURE(login(kNewSession));
    ASSERT_NO_FATAL_FAILURE(reply(SRT_TYPE_SHUTDOWN, kNewSession));
    EXPECT_EQ(failures(), failed);
    expect_retained();
}

TEST_P(RefusalPath, RestartedServerMayCloseAReplacementLogin) {
    ASSERT_NO_FATAL_FAILURE(establish());
    ASSERT_NO_FATAL_FAILURE(stop_server());
    ASSERT_NO_FATAL_FAILURE(take_refusal(GetParam()));
    ASSERT_NO_FATAL_FAILURE(connect_server(source));
    ASSERT_NO_FATAL_FAILURE(login(kNewSession));
    ASSERT_NO_FATAL_FAILURE(reply(SRT_TYPE_ACK, kNewSession));
    const auto failed = failures();
    ASSERT_NO_FATAL_FAILURE(login(kThirdSession));
    ASSERT_NO_FATAL_FAILURE(reply(SRT_TYPE_SHUTDOWN, kThirdSession));
    EXPECT_EQ(failures(), failed);
    expect_retained();
}

// --- Keeping and ending the group ------------------------------------------

TEST_P(RefusalPath, KeepsBothLinksAndCountsOnlyTheRefusal) {
    ASSERT_NO_FATAL_FAILURE(establish());
    ASSERT_NO_FATAL_FAILURE(stop_server());
    first.drain();
    second.drain();
    const std::string name = "\nsrtla_srt_refused_total ";
    const auto refused = metrics::value(metrics::SRT_REFUSED);
    ASSERT_NE(exporter.render(epoch).find(name + std::to_string(refused) + "\n"), std::string::npos);
    const metrics::Counter others[] = {metrics::FORWARDED_PACKETS, metrics::FORWARDED_BYTES,
                                       metrics::FORWARD_DROPPED, metrics::FORWARD_ERRORS,
                                       metrics::SRT_PACKETS_RECEIVED, metrics::GROUPS_REMOVED_SRT_ERROR,
                                       metrics::AUTH_FAILURES};
    std::vector<uint64_t> before;
    for (auto counter : others) before.push_back(metrics::value(counter));

    ASSERT_NO_FATAL_FAILURE(take_refusal(GetParam()));
    handler->handle_srt_data(group); // The error is taken, so this read is empty.

    EXPECT_NE(exporter.render(epoch).find(name + std::to_string(refused + 1) + "\n"), std::string::npos);
    for (size_t i = 0; i < before.size(); ++i) {
        EXPECT_EQ(metrics::value(others[i]), before[i]) << "counter " << i;
    }
    expect_retained();
    EXPECT_FALSE(group->is_established());
    std::vector<uint8_t> packet;
    EXPECT_FALSE(first.recv_one(packet, 0));
    EXPECT_FALSE(second.recv_one(packet, 0));
}

TEST_F(ServerRefusal, PacketsSentWhileTheServerIsGoneCountAsForwarded) {
    ASSERT_NO_FATAL_FAILURE(establish());
    const auto sent = metrics::value(metrics::FORWARDED_PACKETS);
    const auto refused = metrics::value(metrics::SRT_REFUSED);
    ASSERT_NO_FATAL_FAILURE(stop_server());
    ASSERT_NO_FATAL_FAILURE(take_refusal(By::Receive));
    ASSERT_NO_FATAL_FAILURE(refuse_one());
    ASSERT_NO_FATAL_FAILURE(take_refusal(By::Receive));
    EXPECT_EQ(metrics::value(metrics::FORWARDED_PACKETS), sent + 2);
    EXPECT_EQ(metrics::value(metrics::SRT_REFUSED), refused + 2);
}

TEST_F(ServerRefusal, EmptyReadChangesNothing) {
    ASSERT_NO_FATAL_FAILURE(establish());
    const auto refused = metrics::value(metrics::SRT_REFUSED);
    handler->handle_srt_data(group);
    EXPECT_EQ(metrics::value(metrics::SRT_REFUSED), refused);
    EXPECT_TRUE(group->is_established());
    expect_retained();
}

TEST_F(ServerRefusal, IPv6RestartUsesSameGroupAndSourcePort) {
    ASSERT_NO_FATAL_FAILURE(start_server(AF_INET6));
    const int fd = group->srt_socket();
    ASSERT_NO_FATAL_FAILURE(stop_server());
    ASSERT_NO_FATAL_FAILURE(take_refusal(By::Receive));
    // Accepts packets from the group's old source port only.
    ASSERT_NO_FATAL_FAILURE(connect_server(source));
    ASSERT_NO_FATAL_FAILURE(login(kNewSession));
    EXPECT_EQ(group->srt_socket(), fd);
    ASSERT_NO_FATAL_FAILURE(reply(SRT_TYPE_ACK, kNewSession));
    EXPECT_TRUE(group->is_established());
    expect_retained();
}

TEST_F(ServerRefusal, OrdinaryRejectedLoginRemovesGroup) {
    ASSERT_NO_FATAL_FAILURE(start_server());
    expect_rejection(kNewSession);
}

TEST_F(ServerRefusal, ShortPacketRemovesGroup) {
    ASSERT_NO_FATAL_FAILURE(start_server());
    ASSERT_NO_FATAL_FAILURE(server_sends(SRT_TYPE_ACK, kOldSession, SRT_MIN_LEN - 1));
    handler->handle_srt_data(group);
    EXPECT_FALSE(registered());
}

TEST_F(ServerRefusal, InvalidSocketRemovesGroup) {
    protocol::SRTHandler invalid(harness.recv_fd(), address, epoll, harness.registry(), limiter);
    ASSERT_EQ(group->srt_socket(), -1);
    invalid.handle_srt_data(group);
    EXPECT_FALSE(registered());
}

TEST_F(ServerRefusal, SocketCreationFailureRemovesGroup) {
    address.ss_family = AF_UNSPEC;
    protocol::SRTHandler invalid(harness.recv_fd(), address, epoll, harness.registry(), limiter);
    EXPECT_FALSE(invalid.forward_to_srt_server(group, data, sizeof(data)));
    EXPECT_FALSE(registered());
}

TEST_F(ServerRefusal, RefusalsDoNotRefreshDeadLinks) {
    ASSERT_NO_FATAL_FAILURE(establish());
    group->mark_data_seen();
    ASSERT_NO_FATAL_FAILURE(stop_server());
    ASSERT_NO_FATAL_FAILURE(take_refusal(By::Receive));
    harness.registry().cleanup_inactive(epoch + CONN_TIMEOUT + 1, {});
    EXPECT_TRUE(group->connections().empty());
    EXPECT_TRUE(registered());
    harness.registry().cleanup_inactive(epoch + GROUP_TIMEOUT + 1, {});
    EXPECT_FALSE(registered());
}

TEST_F(ServerRefusal, ReportsAccumulatedRefusalsOncePerSecond) {
    ASSERT_NO_FATAL_FAILURE(establish());
    std::ostringstream log;
    auto &sinks = spdlog::default_logger()->sinks();
    sinks.push_back(std::make_shared<spdlog::sinks::ostream_sink_mt>(log));
    struct Restore {
        ~Restore() { spdlog::default_logger()->sinks().pop_back(); }
    } restore;
    ASSERT_NO_FATAL_FAILURE(stop_server());
    ASSERT_NO_FATAL_FAILURE(take_refusal(By::Receive));
    const auto first_line = log.str();
    EXPECT_NE(first_line.find("srtla_srt_refused_total"), std::string::npos);
    now_ms += 999;
    for (int i = 0; i < 3; ++i) {
        ASSERT_NO_FATAL_FAILURE(refuse_one());
        ASSERT_NO_FATAL_FAILURE(take_refusal(By::Receive));
    }
    EXPECT_EQ(log.str(), first_line);
    ++now_ms;
    ASSERT_NO_FATAL_FAILURE(refuse_one());
    ASSERT_NO_FATAL_FAILURE(take_refusal(By::Receive));
    EXPECT_NE(log.str().substr(first_line.size()).find("4 refusals"), std::string::npos);
}

} // namespace
} // namespace srtla::test
