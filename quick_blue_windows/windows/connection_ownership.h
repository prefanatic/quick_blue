#ifndef QUICK_BLUE_WINDOWS_CONNECTION_OWNERSHIP_H_
#define QUICK_BLUE_WINDOWS_CONNECTION_OWNERSHIP_H_

#include <cstdint>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <utility>
#include <vector>

namespace quick_blue_windows::internal {

// Thread-safe ownership for connections shared by multiple plugin clients.
template <typename DeviceId,
          typename Client,
          typename NotificationKey,
          typename NotificationProperty>
class ConnectionOwnership {
 public:
  struct Attachment {
    Client host;
    bool is_new;
  };

  struct DetachPlan {
    Client previous_host;
    Client new_host{};
    Client notification_host{};
    bool final_client;
    std::vector<NotificationKey> notifications_to_disable;
  };

  enum class NotificationClaimStatus {
    kAccepted,
    kConflicting,
    kNotAttached,
    kPending,
  };

  struct NotificationClaimUpdate {
    NotificationClaimStatus status;
    bool needs_native_write = false;
    uint64_t ticket = 0;
  };

  Attachment Attach(const DeviceId& device_id, Client client) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto connection = connections_.find(device_id);
    if (connection == connections_.end()) {
      connections_.emplace(
          device_id,
          SharedConnection{client, {{client, ++sequence_}}, {}, {}, 0});
      return {client, true};
    }
    connection->second.clients.emplace(client, ++sequence_);
    return {connection->second.host, false};
  }

  uint64_t BeginConnect(const DeviceId& id, Client host) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = connections_.find(id);
    if (it == connections_.end() || it->second.host != host) return 0;
    return it->second.attempt = ++sequence_;
  }

  bool IsCurrent(const DeviceId& id, Client host, uint64_t attempt) const {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = connections_.find(id);
    return attempt != 0 && it != connections_.end() &&
           it->second.host == host && it->second.attempt == attempt;
  }

  uint64_t AttachmentId(const DeviceId& id, Client client) const {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = connections_.find(id);
    if (it == connections_.end()) return 0;
    auto owner = it->second.clients.find(client);
    return owner == it->second.clients.end() ? 0 : owner->second;
  }

  template <typename Agent, typename Matches, typename Cancel>
  auto OperationGuard(Client client, std::weak_ptr<int> lifetime,
                      const std::shared_ptr<Agent>& agent, Matches matches,
                      Cancel cancel) const {
    const auto attachment = AttachmentId(agent->address, client);
    return [this, client, lifetime, agent, attachment, matches, cancel,
            revision = agent->revision] {
      if (lifetime.expired()) return false;
      if (agent->closed || agent->revision != revision || !attachment ||
          AttachmentId(agent->address, client) != attachment || !matches()) {
        cancel();
        return false;
      }
      return true;
    };
  }

  std::optional<Client> HostFor(const DeviceId& device_id,
                                Client client) const {
    std::lock_guard<std::mutex> lock(mutex_);
    const auto connection = connections_.find(device_id);
    if (connection == connections_.end() ||
        connection->second.clients.count(client) == 0) {
      return std::nullopt;
    }
    return connection->second.host;
  }

  bool Release(const DeviceId& device_id, Client host) {
    std::lock_guard<std::mutex> lock(mutex_);
    const auto connection = connections_.find(device_id);
    if (connection == connections_.end() ||
        connection->second.host != host) {
      return false;
    }
    connections_.erase(connection);
    return true;
  }

  std::optional<DetachPlan> Detach(const DeviceId& device_id, Client client) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto connection = connections_.find(device_id);
    if (connection == connections_.end() ||
        connection->second.clients.erase(client) == 0) {
      return std::nullopt;
    }

    std::vector<NotificationKey> notifications_to_disable;
    // Empty claim sets represent enabled descriptors awaiting cleanup.
    for (auto& claim : connection->second.notification_claims) {
      if (claim.second.erase(client) && claim.second.empty()) {
        notifications_to_disable.push_back(claim.first);
      }
    }
    // A descriptor write cannot be cancelled by removing its caller.
    for (auto& entry : connection->second.pending) {
      if (entry.second.client == client) entry.second.detached = true;
    }
    const auto previous_host = connection->second.host;
    Client new_host{};
    Client notification_host{};
    const bool final_client = connection->second.clients.empty();
    if (final_client) {
      connections_.erase(connection);
    } else {
      if (connection->second.host == client) {
        new_host = connection->second.clients.begin()->first;
        connection->second.host = new_host;
        connection->second.attempt = 0;
      }
      notification_host = connection->second.host;
    }
    return DetachPlan{previous_host, new_host, notification_host, final_client,
                      std::move(notifications_to_disable)};
  }

  std::vector<DeviceId> DeviceIdsFor(Client client) const {
    std::lock_guard<std::mutex> lock(mutex_);
    std::vector<DeviceId> device_ids;
    for (const auto& connection : connections_) {
      if (connection.second.clients.count(client) != 0) {
        device_ids.push_back(connection.first);
      }
    }
    return device_ids;
  }

  std::vector<Client> ClientsFor(const DeviceId& device_id) const {
    std::lock_guard<std::mutex> lock(mutex_);
    const auto connection = connections_.find(device_id);
    if (connection == connections_.end()) {
      return {};
    }
    std::vector<Client> result;
    for (const auto& client : connection->second.clients) {
      result.push_back(client.first);
    }
    return result;
  }

  NotificationClaimUpdate UpdateNotificationClaim(
      const DeviceId& device_id,
      const NotificationKey& key,
      Client client,
      NotificationProperty property,
      NotificationProperty disabled_property) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto connection = connections_.find(device_id);
    if (connection == connections_.end() ||
        connection->second.clients.count(client) == 0) {
      return {NotificationClaimStatus::kNotAttached};
    }

    auto& state = connection->second;
    if (state.pending.count(key)) {
      return {NotificationClaimStatus::kPending};
    }
    auto claims = state.notification_claims.find(key);
    const bool disable = property == disabled_property;
    if (disable) {
      if (claims == state.notification_claims.end() ||
          (!claims->second.empty() && !claims->second.count(client))) {
        return {NotificationClaimStatus::kAccepted};
      }
      if (claims->second.size() > 1) {
        claims->second.erase(client);
        return {NotificationClaimStatus::kAccepted};
      }
    } else if (claims != state.notification_claims.end() &&
               !claims->second.empty()) {
      if (claims->second.begin()->second != property) {
        return {NotificationClaimStatus::kConflicting};
      }
      claims->second[client] = property;
      return {NotificationClaimStatus::kAccepted};
    }

    // Reserve the transition without changing the confirmed native state.
    const auto ticket = ++sequence_;
    state.pending.emplace(key, Pending{ticket, client, property, disable});
    return {NotificationClaimStatus::kAccepted, true, ticket};
  }

  // Recheck each key after any preceding asynchronous cleanup. Reserve it
  // until the disable completes so a new enable cannot race the write.
  uint64_t BeginNotificationCleanup(const DeviceId& id,
                                    const NotificationKey& key) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto connection = connections_.find(id);
    if (connection == connections_.end()) return 0;
    auto& state = connection->second;
    auto claims = state.notification_claims.find(key);
    if (claims == state.notification_claims.end() || !claims->second.empty() ||
        state.pending.count(key)) return 0;
    const auto ticket = ++sequence_;
    state.pending.emplace(key, Pending{ticket, {}, {}, true, true});
    return ticket;
  }

  bool FinishNotificationChange(const DeviceId& id, const NotificationKey& key,
                                uint64_t ticket, bool success,
                                bool listener_ready = true) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto connection = connections_.find(id);
    if (connection == connections_.end()) return false;
    auto& state = connection->second;
    auto entry = state.pending.find(key);
    if (entry == state.pending.end() || entry->second.ticket != ticket) {
      return false;
    }
    const auto change = entry->second;
    state.pending.erase(entry);
    if (success) {
      if (change.disable) {
        state.notification_claims.erase(key);
      } else {
        auto& claims = state.notification_claims[key];
        if (!change.detached && listener_ready) {
          claims[change.client] = change.property;
        }
      }
    }
    return !change.detached && listener_ready;
  }

  void InvalidateNotifications(const DeviceId& id, Client host) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = connections_.find(id);
    if (it == connections_.end() || it->second.host != host) return;
    it->second.notification_claims.clear();
    it->second.pending.clear();
  }

 private:
  struct Pending {
    uint64_t ticket;
    Client client;
    NotificationProperty property;
    bool disable;
    bool detached = false;
  };

  struct SharedConnection {
    Client host;
    std::map<Client, uint64_t> clients;
    std::map<NotificationKey, std::map<Client, NotificationProperty>>
        notification_claims;
    std::map<NotificationKey, Pending> pending;
    uint64_t attempt;
  };

  uint64_t sequence_ = 0;
  mutable std::mutex mutex_;
  std::map<DeviceId, SharedConnection> connections_;
};

}  // namespace quick_blue_windows::internal

#endif  // QUICK_BLUE_WINDOWS_CONNECTION_OWNERSHIP_H_
