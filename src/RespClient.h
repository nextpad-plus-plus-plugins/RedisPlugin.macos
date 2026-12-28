// RedisPlugin.macos — minimal RESP2 Redis client (no external dependencies).
// Replaces StackExchange.Redis from the Windows plugin for the four commands
// the plugin actually uses: SCAN, MEMORY USAGE, EXPIRETIME (PTTL fallback),
// GET — plus AUTH/SELECT from the connection string.
//
// Pure C++/POSIX so it is unit-testable without AppKit. Blocking sockets with
// send/recv timeouts; callers run it on a background queue.

#pragma once

#include <cstdint>
#include <optional>
#include <string>
#include <vector>

namespace redisplugin {

// Parsed form of the StackExchange-style configuration string the Windows
// plugin accepted: "host[:port][,password=pw][,user=name][,...]".
// Unknown options are ignored (StackExchange had many; we honor the ones
// that affect a plain connection).
struct RedisConfig {
    std::string host;
    uint16_t    port = 6379;
    std::string user;      // optional (Redis 6 ACL)
    std::string password;  // optional
    static RedisConfig parse(const std::string &configString);
    bool valid() const { return !host.empty(); }
};

struct RespValue {
    enum class Type { SimpleString, Error, Integer, BulkString, Array, Null };
    Type type = Type::Null;
    std::string str;               // SimpleString / Error / BulkString payload
    long long integer = 0;         // Integer payload
    std::vector<RespValue> array;  // Array payload
    bool isError() const { return type == Type::Error; }
};

class RespClient {
public:
    RespClient() = default;
    ~RespClient();
    RespClient(const RespClient &) = delete;
    RespClient &operator=(const RespClient &) = delete;

    // Connects, then runs AUTH when the config has credentials.
    // Returns false and sets lastError() on failure.
    bool connect(const RedisConfig &cfg, int timeoutSeconds = 10);
    void close();
    bool isConnected() const { return _fd >= 0; }
    const std::string &lastError() const { return _lastError; }

    // Sends one command (array of bulk strings) and reads one reply.
    // A transport failure returns an Error-typed value and closes the socket.
    RespValue command(const std::vector<std::string> &args);

    // ── the plugin's operations ────────────────────────────────────────────
    // All keys in the keyspace, sorted (SCAN cursor loop, COUNT 500) —
    // mirrors StackExchange server.Keys(). Empty optional on failure.
    std::optional<std::vector<std::string>> scanAllKeys();

    // MEMORY USAGE <key> in bytes; nullopt when unavailable (nil/error).
    std::optional<long long> memoryUsage(const std::string &key);

    // Expiration as a unix-seconds timestamp. nullopt = no expiry / unknown.
    // Uses EXPIRETIME (Redis >= 7.0.0) and falls back to PTTL + now on
    // servers that don't know it — mirrors KeyExpireTimeAsync semantics.
    std::optional<long long> expireTimeUnixSeconds(const std::string &key);

    // GET <key>. nullopt on nil (missing key) or on a non-string key
    // (WRONGTYPE error — errorOut receives the message when non-null).
    std::optional<std::string> get(const std::string &key,
                                   std::string *errorOut = nullptr);

private:
    bool sendAll(const std::string &bytes);
    bool readByte(char &c);
    bool readLine(std::string &line);  // up to CRLF, CRLF not included
    bool readExact(size_t n, std::string &out);
    RespValue readReply();
    RespValue transportError(const std::string &what);

    int _fd = -1;
    std::string _lastError;
    std::string _rbuf;   // receive buffer
    size_t _rpos = 0;
};

// "1.23 KB"-style size formatting, matching the Windows plugin's
// {0:0.00} B / KB / MB thresholds (KB used until value/1024 > 1024).
std::string formatMemoryUsage(long long bytes);

// Local-time "YYYY-MM-DD HH:MM:SS" for the Expiration column; empty for nullopt.
std::string formatExpiry(const std::optional<long long> &unixSeconds);

}  // namespace redisplugin
