#include <gtest/gtest.h>

#include "handler_harness.h"
#include "receiver_config.h"

using namespace srtla::test;

namespace {

using GroupId = std::array<uint8_t, SRTLA_ID_LEN>;
constexpr time_t kStart = 1000;

void start_group(HandlerHarness &receiver, const Client &client, GroupId &id,
                 time_t now = kStart, uint32_t seed = 1) {
    client.send_reg1(make_client_id(seed));
    ASSERT_EQ(receiver.pump(now), 1);
    std::vector<uint8_t> reply;
    ASSERT_TRUE(client.recv_one(reply));
    ASSERT_EQ(pkt_type(reply), SRTLA_TYPE_REG2);
    ASSERT_EQ(reply.size(), SRTLA_TYPE_REG2_LEN);
    id = extract_full_id(reply);
}

void expect_join_reply(HandlerHarness &receiver, const Client &client, const GroupId &id,
                       time_t now = kStart, uint16_t expected = SRTLA_TYPE_REG3) {
    client.send_reg2(id);
    ASSERT_EQ(receiver.pump(now), 1);
    std::vector<uint8_t> reply;
    ASSERT_TRUE(client.recv_one(reply));
    EXPECT_EQ(pkt_type(reply), expected);
}

} // namespace

TEST(DualStackRegistration, MappedIpv4AndNativeIpv6JoinOneFullIdOnOneSocket) {
    HandlerHarness receiver(AF_INET6);
    auto ipv4 = receiver.make_client(AF_INET);
    auto ipv6 = receiver.make_client(AF_INET6);
    GroupId id;
    ASSERT_NO_FATAL_FAILURE(start_group(receiver, ipv4, id));
    expect_join_reply(receiver, ipv4, id);
    expect_join_reply(receiver, ipv6, id);

    const auto &groups = receiver.registry().groups();
    ASSERT_EQ(groups.size(), 1u);
    const auto &group = groups.front();
    EXPECT_EQ(std::memcmp(group->id().data(), id.data(), id.size()), 0);
    ASSERT_EQ(group->connections().size(), 2u);
    const auto &first = group->connections()[0]->address();
    const auto &second = group->connections()[1]->address();
    ASSERT_EQ(first.ss_family, AF_INET6);
    ASSERT_EQ(second.ss_family, AF_INET6);
    EXPECT_TRUE(IN6_IS_ADDR_V4MAPPED(&reinterpret_cast<const sockaddr_in6 *>(&first)->sin6_addr));
    EXPECT_TRUE(IN6_IS_ADDR_LOOPBACK(&reinterpret_cast<const sockaddr_in6 *>(&second)->sin6_addr));
}

TEST(DualStackRegistration, EqualClientHalfDoesNotAuthorizeAnotherReceiverHalf) {
    HandlerHarness receiver(AF_INET6);
    auto ipv4 = receiver.make_client(AF_INET);
    auto ipv6 = receiver.make_client(AF_INET6);
    GroupId id;
    ASSERT_NO_FATAL_FAILURE(start_group(receiver, ipv4, id));
    expect_join_reply(receiver, ipv4, id);
    id.back() ^= 1;
    expect_join_reply(receiver, ipv6, id, kStart, SRTLA_TYPE_REG_NGP);
    ASSERT_EQ(receiver.registry().groups().size(), 1u);
    EXPECT_EQ(receiver.registry().groups().front()->connections().size(), 1u);
}

TEST(DualStackRegistration, CustomersSharingOneSourceAddressKeepSeparateGroups) {
    HandlerHarness receiver(AF_INET6);
    auto first = receiver.make_client(AF_INET6);
    auto second = receiver.make_client(AF_INET6);
    GroupId first_id, second_id;
    ASSERT_NO_FATAL_FAILURE(start_group(receiver, first, first_id));
    ASSERT_NO_FATAL_FAILURE(start_group(receiver, second, second_id, kStart, 2));
    expect_join_reply(receiver, first, first_id);
    expect_join_reply(receiver, second, second_id);
    ASSERT_EQ(receiver.registry().groups().size(), 2u);
    EXPECT_NE(first_id, second_id);
    EXPECT_EQ(receiver.registry().groups()[0]->connections().size(), 1u);
    EXPECT_EQ(receiver.registry().groups()[1]->connections().size(), 1u);
}

TEST(DualStackRegistration, RefusedEndpointJoinsSameGroupAfterIdleEndpointExpires) {
    constexpr size_t cap = srtla::MAX_CONNS_PER_GROUP;
    // Cleanup throttles across registry instances. Keep time increasing on repeat.
    static time_t next_start = kStart;
    const time_t start = next_start;
    const time_t fresh = start + srtla::CLEANUP_PERIOD;
    const time_t boundary = start + srtla::CONN_TIMEOUT;
    const time_t expired = fresh + srtla::CONN_TIMEOUT;
    next_start = expired + srtla::CLEANUP_PERIOD;

    HandlerHarness receiver(AF_INET6);
    auto stale = receiver.make_client(AF_INET);
    GroupId id;
    ASSERT_NO_FATAL_FAILURE(start_group(receiver, stale, id, start));
    expect_join_reply(receiver, stale, id, start);
    std::vector<Client> active;
    for (size_t index = 1; index < cap; ++index) {
        active.push_back(receiver.make_client(index % 2 ? AF_INET6 : AF_INET));
        expect_join_reply(receiver, active.back(), id, fresh);
    }
    auto replacement = receiver.make_client(AF_INET6);

    auto &registry = receiver.registry();
    ASSERT_EQ(registry.groups().size(), 1u);
    auto group = registry.groups().front();
    ASSERT_EQ(group->connections().size(), cap);
    const auto stale_connection = group->connections().front();

    registry.cleanup_inactive(boundary, nullptr);
    ASSERT_EQ(group->connections().size(), cap) << "Still live at the timeout boundary";
    expect_join_reply(receiver, replacement, id, boundary, SRTLA_TYPE_REG_ERR);

    registry.cleanup_inactive(expired, nullptr);
    ASSERT_EQ(registry.groups().size(), 1u);
    ASSERT_EQ(registry.groups().front(), group);
    ASSERT_EQ(group->connections().size(), cap - 1) << "Exactly the idle link must expire";
    for (const auto &connection : group->connections()) {
        EXPECT_NE(connection, stale_connection);
    }

    expect_join_reply(receiver, replacement, id, expired);
    ASSERT_EQ(registry.groups().size(), 1u);
    EXPECT_EQ(registry.groups().front(), group);
    EXPECT_EQ(group->connections().size(), cap);
}
