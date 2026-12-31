#include "../connection_ownership.h"

// These assertions also execute the state transitions under test.
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <cassert>
#include <string>

namespace {

enum class NotificationProperty {
  kDisabled,
  kNotification,
  kIndication,
};

struct Client {};

using Ownership = quick_blue_windows::internal::ConnectionOwnership<
    int,
    Client*,
    std::string,
    NotificationProperty>;

void TestAttachAndHostTransfer() {
  Ownership ownership;
  Client first;
  Client second;

  const auto first_attachment = ownership.Attach(1, &first);
  const auto second_attachment = ownership.Attach(1, &second);

  const auto a = ownership.AttachmentId(1, &first);
  const auto b = ownership.AttachmentId(1, &second);
  ownership.Attach(1, &first);
  assert(a && a == ownership.AttachmentId(1, &first));
  assert(first_attachment.is_new);
  assert(first_attachment.host == &first);
  assert(!second_attachment.is_new);
  assert(second_attachment.host == &first);
  assert(ownership.HostFor(1, &first) == &first);
  assert(ownership.HostFor(1, &second) == &first);

  const auto plan = ownership.Detach(1, &first);
  assert(plan.has_value());
  assert(!plan->final_client);
  assert(plan->previous_host == &first);
  assert(plan->new_host == &second);
  assert(plan->notification_host == &second);
  assert(!ownership.HostFor(1, &first).has_value());
  assert(ownership.HostFor(1, &second) == &second);
  assert(!ownership.AttachmentId(1, &first));
  ownership.Attach(1, &first);
  assert(a != ownership.AttachmentId(1, &first));
  assert(b && b == ownership.AttachmentId(1, &second));
}

void TestNotificationClaimsAndFinalDetach() {
  Ownership ownership;
  Client first;
  Client second;
  ownership.Attach(1, &first);
  ownership.Attach(1, &second);

  const auto first_claim = ownership.UpdateNotificationClaim(
      1, "service|value", &first, NotificationProperty::kNotification,
      NotificationProperty::kDisabled);
  assert(ownership.FinishNotificationChange(
      1, "service|value", first_claim.ticket, true));
  const auto second_claim = ownership.UpdateNotificationClaim(
      1, "service|value", &second, NotificationProperty::kNotification,
      NotificationProperty::kDisabled);
  const auto conflicting_claim = ownership.UpdateNotificationClaim(
      1, "service|value", &second, NotificationProperty::kIndication,
      NotificationProperty::kDisabled);

  assert(first_claim.status ==
         Ownership::NotificationClaimStatus::kAccepted);
  assert(first_claim.needs_native_write);
  assert(!second_claim.needs_native_write);
  assert(conflicting_claim.status ==
         Ownership::NotificationClaimStatus::kConflicting);

  const auto first_plan = ownership.Detach(1, &first);
  assert(first_plan.has_value());
  assert(first_plan->notifications_to_disable.empty());

  const auto second_plan = ownership.Detach(1, &second);
  assert(second_plan.has_value());
  assert(second_plan->final_client);
  assert(second_plan->notifications_to_disable.size() == 1);
  assert(second_plan->notifications_to_disable.front() == "service|value");
}

void TestRejectsClaimsFromDetachedClients() {
  Ownership ownership;
  Client client;

  const auto claim = ownership.UpdateNotificationClaim(
      1, "service|value", &client, NotificationProperty::kNotification,
      NotificationProperty::kDisabled);

  assert(claim.status == Ownership::NotificationClaimStatus::kNotAttached);
}

void TestConnectionAttemptLifetime() {
  Ownership state;
  Client a, b;
  state.Attach(1, &a);
  const auto old = state.BeginConnect(1, &a);
  state.Detach(1, &a);
  state.Attach(1, &a);
  assert(!state.IsCurrent(1, &a, old));
  const auto next = state.BeginConnect(1, &a);
  assert(state.IsCurrent(1, &a, next));
  state.Attach(1, &b);
  state.Detach(1, &a);
  state.Attach(1, &a);
  assert(!state.IsCurrent(1, &a, next));
}

void TestNotificationFailuresAndInvalidation() {
  Ownership state;
  Client a, b;
  state.Attach(1, &a);
  state.Attach(1, &b);
  auto enable = [&](Client* client) {
    return state.UpdateNotificationClaim(1, "key", client,
        NotificationProperty::kNotification, NotificationProperty::kDisabled);
  };
  const auto first = enable(&a);
  assert(first.needs_native_write);
  assert(enable(&b).status != Ownership::NotificationClaimStatus::kAccepted);
  assert(state.FinishNotificationChange(1, "key", first.ticket, false));
  const auto retry = enable(&a);
  assert(retry.needs_native_write);
  assert(state.FinishNotificationChange(1, "key", retry.ticket, true));
  const auto disable = state.UpdateNotificationClaim(1, "key", &a,
      NotificationProperty::kDisabled, NotificationProperty::kDisabled);
  assert(disable.needs_native_write);
  assert(state.FinishNotificationChange(1, "key", disable.ticket, false));
  assert(!enable(&b).needs_native_write);
  state.InvalidateNotifications(1, &a);
  const auto fresh = enable(&b);
  assert(fresh.needs_native_write);
  state.InvalidateNotifications(1, &a);
  assert(enable(&a).needs_native_write);
  assert(!state.FinishNotificationChange(1, "key", fresh.ticket, true));
}

void TestPendingDetach() {
  Ownership state;
  Client a, b;
  state.Attach(1, &a);
  state.Attach(1, &b);
  const auto enable = state.UpdateNotificationClaim(1, "key", &a,
      NotificationProperty::kNotification, NotificationProperty::kDisabled);
  state.Detach(1, &a);
  const auto disable = [&] {
    return state.UpdateNotificationClaim(1, "key", &b,
        NotificationProperty::kDisabled, NotificationProperty::kDisabled);
  };
  assert(disable().status == Ownership::NotificationClaimStatus::kPending);
  state.Attach(1, &a);
  assert(!state.FinishNotificationChange(1, "key", enable.ticket, true));
  const auto cleanup = state.BeginNotificationCleanup(1, "key");
  assert(cleanup);
  assert(disable().status == Ownership::NotificationClaimStatus::kPending);
  state.FinishNotificationChange(1, "key", cleanup, false);
  const auto retry = disable();
  assert(retry.needs_native_write);
  assert(state.FinishNotificationChange(1, "key", retry.ticket, true));
  assert(!disable().needs_native_write);
}

void TestCleanupRechecksEachKey() {
  Ownership state;
  Client a, b;
  state.Attach(1, &a);
  state.Attach(1, &b);
  auto enable = [&](const char* key, Client* client) {
    return state.UpdateNotificationClaim(1, key, client,
        NotificationProperty::kNotification, NotificationProperty::kDisabled);
  };
  for (auto key : {"one", "two"}) {
    assert(state.FinishNotificationChange(1, key, enable(key, &a).ticket, true));
  }
  const auto plan = state.Detach(1, &a);
  assert(plan->notifications_to_disable.size() == 2);
  const auto first = state.BeginNotificationCleanup(1, "one");
  assert(first);
  assert(enable("one", &b).status == Ownership::NotificationClaimStatus::kPending);
  const auto reclaim = enable("two", &b);
  assert(reclaim.needs_native_write);
  assert(!state.BeginNotificationCleanup(1, "two"));
  assert(state.FinishNotificationChange(1, "two", reclaim.ticket, true));
  state.FinishNotificationChange(1, "one", first, true);
  assert(!state.BeginNotificationCleanup(1, "two"));
  assert(enable("one", &b).needs_native_write);
  assert(!enable("two", &b).needs_native_write);
}

void TestGuardedReadFailure() {
  struct Agent {
    int address = 1;
    bool closed = false;
    int revision = 0;
    struct Device {
      int BluetoothAddress() { throw 1; }
    } device;
  };
  Ownership state;
  Client a;
  state.Attach(1, &a);
  auto lifetime = std::make_shared<int>();
  auto agent = std::make_shared<Agent>();
  int cancelled = 0, failed = 0;
  bool matches = true;
  const auto current = state.OperationGuard(
      &a, lifetime, agent, [&] { return matches; }, [&] { ++cancelled; });
  auto fail = [&] {
    try {
      agent->device.BluetoothAddress();
    } catch (int) {
      if (current()) ++failed;
    }
  };
  fail();
  assert(failed == 1 && !cancelled);
  matches = false;
  fail();
  assert(failed == 1 && cancelled == 1);
  matches = true;
  state.Detach(1, &a);
  state.Attach(1, &a);
  fail();
  assert(failed == 1 && cancelled == 2);
  lifetime.reset();
  fail();
  assert(failed == 1 && cancelled == 2);
}

}  // namespace

int main() {
  TestGuardedReadFailure();
  TestCleanupRechecksEachKey();
  TestPendingDetach();
  TestConnectionAttemptLifetime();
  TestNotificationFailuresAndInvalidation();
  TestAttachAndHostTransfer();
  TestNotificationClaimsAndFinalDetach();
  TestRejectsClaimsFromDetachedClients();
  return 0;
}
