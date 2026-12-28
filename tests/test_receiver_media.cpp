#include <gtest/gtest.h>

#include "handler_harness.h"
#include "quality/load_balancer.h"
#include "quality/quality_evaluator.h"

static uint64_t now_ms;
extern "C" int __wrap_get_ms(uint64_t *ms) {
    *ms = now_ms;
    return 0;
}
extern "C" int __wrap_get_seconds(time_t *seconds) {
    *seconds = now_ms / 1000;
    return 0;
}

namespace srtla::test {
namespace {
using Bytes = std::vector<uint8_t>;

void put(Bytes &packet, size_t offset, uint32_t value) {
    value = htonl(value);
    std::memcpy(packet.data() + offset, &value, sizeof(value));
}

class ReceiverMedia : public testing::Test {
protected:
    HandlerHarness harness;
    Client first = harness.make_client(), second = harness.make_client();
    connection::ConnectionGroupPtr group;
    HandlerHarness endpoint;
    const int server = endpoint.recv_fd();

    void SetUp() override {
        now_ms = 100000;
        Bytes reply;
        first.send_reg1(make_client_id(1));
        ASSERT_EQ(harness.pump(100), 1);
        ASSERT_TRUE(first.recv_one(reply, 0));
        ASSERT_EQ(pkt_type(reply), SRTLA_TYPE_REG2);
        const auto id = extract_full_id(reply);
        for (auto *link : {&first, &second}) {
            link->send_reg2(id);
            ASSERT_EQ(harness.pump(100), 1);
            ASSERT_TRUE(link->recv_one(reply, 0));
            ASSERT_EQ(pkt_type(reply), SRTLA_TYPE_REG3);
            ASSERT_EQ(reply.size(), 32u);
        }
        group = harness.registry().groups().at(0);
        auto peer = endpoint.make_client();
        sockaddr_storage address{};
        socklen_t length = sizeof(address);
        ASSERT_EQ(getsockname(peer.fd(), reinterpret_cast<sockaddr *>(&address), &length), 0);
        ASSERT_EQ(connect(server, reinterpret_cast<sockaddr *>(&address), length), 0);
        group->set_srt_socket(dup(peer.fd()));
        ASSERT_GE(group->srt_socket(), 0);
        now_ms += CONNECTION_GRACE_PERIOD * 1000;
    }

    void inject(const Client &link, const Bytes &packet) {
        ASSERT_EQ(send(link.fd(), packet.data(), packet.size(), 0), ssize_t(packet.size()));
        ASSERT_EQ(harness.pump(now_ms / 1000), 1);
    }

    void forwarded(const Bytes &packet) {
        Bytes actual(MTU);
        const auto n = recv(server, actual.data(), actual.size(), MSG_DONTWAIT);
        ASSERT_EQ(n, ssize_t(packet.size()));
        actual.resize(n);
        EXPECT_EQ(actual, packet);
    }

    void telemetry(const Client &link, int window, int in_flight) {
        Bytes ka(SRTLA_KEEPALIVE_EXT_LEN);
        ka[0] = 0x90;
        put(ka, 10, 0xc01f0001);
        put(ka, 18, window);
        put(ka, 22, in_flight);
        put(ka, 26, 30);
        ASSERT_NO_FATAL_FAILURE(inject(link, ka));
        Bytes echo;
        ASSERT_TRUE(link.recv_one(echo, 0));
        EXPECT_EQ(echo, ka);
    }

    void evaluate() {
        quality::QualityEvaluator{}.evaluate_group(group, now_ms / 1000);
        quality::LoadBalancer{}.adjust_weights(group, now_ms / 1000);
    }
};

TEST_F(ReceiverMedia, OnlyExactReportsRepeat) {
    Bytes nak(16 + 33 * 4);
    nak[0] = 0x80;
    nak[1] = 3;
    for (int i = 0; i < 33; ++i) put(nak, 16 + 4 * i, 100 + i);
    inject(first, nak);
    forwarded(nak);
    put(nak, 16 + 128, 901);
    inject(second, nak);
    forwarded(nak);
    put(nak, 12, 42); // Same loss list, different destination.
    inject(first, nak);
    forwarded(nak);
    now_ms += 99;
    inject(second, nak);
    uint8_t byte;
    EXPECT_EQ(recv(server, &byte, 1, MSG_DONTWAIT), -1);
    EXPECT_EQ(errno, EAGAIN);
    ++now_ms;
    inject(first, nak);
    forwarded(nak);
    now_ms += 100;
    inject(second, nak);
    EXPECT_EQ(recv(server, &byte, 1, MSG_DONTWAIT), -1);
    EXPECT_EQ(errno, EAGAIN);
}

TEST_F(ReceiverMedia, FullHistoryStillForwardsNewReports) {
    Bytes nak(20);
    put(nak, 0, 0x80030000);
    for (unsigned i = 0; i < 256; ++i) {
        put(nak, 16, i);
        ASSERT_NO_FATAL_FAILURE(inject(first, nak));
        ASSERT_NO_FATAL_FAILURE(forwarded(nak));
        ++now_ms;
    }
    put(nak, 16, 900);
    inject(first, nak);
    forwarded(nak);
    EXPECT_EQ(group->nak_cache().size(), 256u);
    for (const auto &entry : group->nak_cache()) {
        EXPECT_GT(entry.second.timestamp_ms, now_ms - 256);
    }
    inject(second, nak);
    uint8_t byte;
    EXPECT_EQ(recv(server, &byte, 1, MSG_DONTWAIT), -1);
    EXPECT_EQ(errno, EAGAIN);
    put(nak, 16, 0);
    inject(second, nak);
    forwarded(nak);
}

TEST_F(ReceiverMedia, PaddingOnlyOnSrtlaReplies) {
    utils::AuthRateLimiter limiter;
    protocol::SRTHandler handler(harness.recv_fd(), loopback_addr(0), -1, harness.registry(), limiter);
    Bytes reply;
    inject(first, {0x90, 0});
    ASSERT_TRUE(first.recv_one(reply, 0));
    Bytes padded(32);
    padded[0] = 0x90;
    EXPECT_EQ(reply, padded);
    group->set_last_address(group->connections().front()->address());
    for (unsigned type : {0x8001, 0, 0x8002, 0x8003}) {
        Bytes packet(type == 0x8001 ? 16 : 20, 0x5a);
        put(packet, 0, type << 16);
        ASSERT_EQ(send(server, packet.data(), packet.size(), 0), ssize_t(packet.size()));
        handler.handle_srt_data(group);
        ASSERT_TRUE(first.recv_one(reply, 0));
        EXPECT_EQ(reply, packet);
        if (type == SRT_TYPE_ACK || type == SRT_TYPE_NAK) {
            ASSERT_TRUE(second.recv_one(reply, 0));
            EXPECT_EQ(reply, packet);
        }
        EXPECT_FALSE(second.recv_one(reply, 0));
    }
}

TEST_F(ReceiverMedia, WindowUsesThousandths) {
    telemetry(first, 20000, 19); // Exactly 95%, not over.
    telemetry(second, 19500, 19);
    evaluate();
    const auto &a = group->connections()[0]->stats();
    const auto &b = group->connections()[1]->stats();
    EXPECT_EQ(a.error_points, 10u);
    EXPECT_EQ(b.error_points, 25u);
    EXPECT_EQ(b.window, 19500);
    now_ms += CONN_QUALITY_EVAL_PERIOD * 1000;
    evaluate();
    EXPECT_EQ(b.error_points, 10u); // Stale telemetry.
    now_ms += CONN_QUALITY_EVAL_PERIOD * 1000;
    telemetry(first, 0, 19);
    telemetry(second, -1, 19);
    evaluate();
    EXPECT_EQ(a.error_points, 10u);
    EXPECT_EQ(b.error_points, 10u);
}

TEST_F(ReceiverMedia, ReplayPacketsAndAcks) {
    telemetry(first, 20000, 20);
    telemetry(second, 20000, 1);
    evaluate();
    ASSERT_EQ(group->connections()[1]->stats().weight_percent, WEIGHT_DEGRADED);
    Bytes acks[2] = {Bytes(44), Bytes(44)};
    for (auto &ack : acks) ack[0] = 0x91;
    for (unsigned i = 0; i < 20; ++i) {
        const auto &link = i % 2 ? second : first;
        Bytes packet(20, 0x55);
        const auto sn = (0x7ffffff6u + i) & 0x7fffffffu;
        put(packet, 0, sn);
        put(acks[i % 2], 4 + 4 * (i / 2), sn);
        ASSERT_NO_FATAL_FAILURE(inject(link, packet));
        ASSERT_NO_FATAL_FAILURE(forwarded(packet));
        Bytes reply;
        if (i >= 18) {
            ASSERT_TRUE(link.recv_one(reply, 0));
            EXPECT_EQ(reply, acks[i % 2]);
        }
        EXPECT_FALSE(first.recv_one(reply, 0));
        EXPECT_FALSE(second.recv_one(reply, 0));
    }
    uint8_t byte;
    EXPECT_EQ(recv(server, &byte, 1, MSG_DONTWAIT), -1);
    EXPECT_EQ(errno, EAGAIN);
}
} // namespace
} // namespace srtla::test
