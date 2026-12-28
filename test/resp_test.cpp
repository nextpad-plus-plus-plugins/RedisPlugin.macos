// RedisPlugin.macos — RESP client unit tests with an in-process mock server.
// Build: cmake --build build-rel --target resp_test && ./build-rel/resp_test

#include "RespClient.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

#include <atomic>
#include <cstdio>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

using namespace redisplugin;

static int g_pass = 0, g_fail = 0;
#define CHECK(cond, what)                                   \
    do {                                                    \
        if (cond) { g_pass++; }                             \
        else { g_fail++; printf("[FAIL] %s\n", what); }     \
    } while (0)

// ── tiny scripted RESP server ───────────────────────────────────────────────
// Accepts one connection, then answers each incoming command (parsed just
// enough to recognize the verb) from a scripted response table.

struct MockServer {
    int listenFd = -1;
    uint16_t port = 0;
    std::thread thread;
    std::atomic<int> commandsSeen{0};
    std::vector<std::string> seenVerbs;  // filled by the server thread; read after join

    bool start() {
        listenFd = socket(AF_INET, SOCK_STREAM, 0);
        if (listenFd < 0) return false;
        int one = 1;
        setsockopt(listenFd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        sockaddr_in addr = {};
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        addr.sin_port = 0;
        if (bind(listenFd, (sockaddr *)&addr, sizeof(addr)) != 0) return false;
        socklen_t len = sizeof(addr);
        getsockname(listenFd, (sockaddr *)&addr, &len);
        port = ntohs(addr.sin_port);
        return listen(listenFd, 1) == 0;
    }

    // responder(verbs...) -> raw RESP bytes to send back
    void run(std::string (*responder)(const std::vector<std::string> &, int),
             int maxCommands) {
        thread = std::thread([this, responder, maxCommands] {
            int fd = accept(listenFd, nullptr, nullptr);
            if (fd < 0) return;
            std::string buf;
            int handled = 0;
            char tmp[4096];
            while (handled < maxCommands) {
                // Parse one "*N $len arg ..." command from buf, reading as needed.
                std::vector<std::string> args;
                size_t pos = 0;
                auto needLine = [&](std::string &line) -> bool {
                    while (true) {
                        size_t nl = buf.find("\r\n", pos);
                        if (nl != std::string::npos) {
                            line = buf.substr(pos, nl - pos);
                            pos = nl + 2;
                            return true;
                        }
                        ssize_t n = recv(fd, tmp, sizeof(tmp), 0);
                        if (n <= 0) return false;
                        buf.append(tmp, (size_t)n);
                    }
                };
                auto needBytes = [&](size_t count, std::string &out) -> bool {
                    while (buf.size() - pos < count + 2) {
                        ssize_t n = recv(fd, tmp, sizeof(tmp), 0);
                        if (n <= 0) return false;
                        buf.append(tmp, (size_t)n);
                    }
                    out = buf.substr(pos, count);
                    pos += count + 2;
                    return true;
                };
                std::string header;
                if (!needLine(header) || header.empty() || header[0] != '*') break;
                int argc = atoi(header.c_str() + 1);
                bool ok = true;
                for (int i = 0; i < argc && ok; i++) {
                    std::string lenLine, payload;
                    ok = needLine(lenLine) && lenLine[0] == '$' &&
                         needBytes((size_t)atoi(lenLine.c_str() + 1), payload);
                    if (ok) args.push_back(payload);
                }
                if (!ok) break;
                buf.erase(0, pos);
                pos = 0;
                seenVerbs.push_back(args.empty() ? "" : args[0]);
                std::string reply = responder(args, handled);
                if (!reply.empty())
                    send(fd, reply.data(), reply.size(), 0);
                handled++;
                commandsSeen = handled;
            }
            close(fd);
        });
    }

    void stop() {
        if (thread.joinable()) thread.join();
        if (listenFd >= 0) close(listenFd);
    }
};

// ── scripted responders ─────────────────────────────────────────────────────

static std::string respBulk(const std::string &s) {
    return "$" + std::to_string(s.size()) + "\r\n" + s + "\r\n";
}

// Scenario A: full browse flow. SCAN paged twice, MEMORY USAGE, EXPIRETIME, GET.
static std::string responderA(const std::vector<std::string> &args, int) {
    const std::string &verb = args.empty() ? "" : args[0];
    if (verb == "SCAN") {
        if (args[1] == "0")
            return "*2\r\n$2\r\n17\r\n*2\r\n" + respBulk("zebra") + respBulk("apple");
        return "*2\r\n$1\r\n0\r\n*1\r\n" + respBulk("mango");
    }
    if (verb == "MEMORY") return ":2048\r\n";
    if (verb == "EXPIRETIME") {
        if (args[1] == "apple") return ":4102444800\r\n";  // 2100-01-01 UTC
        return ":-1\r\n";
    }
    if (verb == "GET") return respBulk(std::string("val\x01\xc3\xa9ue", 9));
    return "-ERR unknown\r\n";
}

// Scenario B: old server — EXPIRETIME unknown, PTTL fallback; AUTH expected.
static std::string responderB(const std::vector<std::string> &args, int) {
    const std::string &verb = args.empty() ? "" : args[0];
    if (verb == "AUTH") return args.size() == 2 && args[1] == "sekret"
                                   ? "+OK\r\n"
                                   : "-ERR invalid password\r\n";
    if (verb == "EXPIRETIME") return "-ERR unknown command 'EXPIRETIME'\r\n";
    if (verb == "PTTL") return ":60000\r\n";  // 60 s from now
    if (verb == "GET") return "$-1\r\n";      // missing key → nil
    return "-ERR unknown\r\n";
}

int main() {
    // ── config-string parsing ────────────────────────────────────────────────
    {
        RedisConfig c = RedisConfig::parse("localhost");
        CHECK(c.host == "localhost" && c.port == 6379, "default port 6379");
        c = RedisConfig::parse("10.0.0.5:6380,password=pw,user=bob");
        CHECK(c.host == "10.0.0.5" && c.port == 6380, "host:port parsed");
        CHECK(c.password == "pw" && c.user == "bob", "credentials parsed");
        c = RedisConfig::parse(" redis.example.com:7000 , abortConnect=True ");
        CHECK(c.host == "redis.example.com" && c.port == 7000,
              "whitespace + unknown options tolerated");
        c = RedisConfig::parse("");
        CHECK(!c.valid(), "empty config invalid");
    }

    // ── formatting parity ────────────────────────────────────────────────────
    {
        CHECK(formatMemoryUsage(512) == "512.00 B", "bytes format");
        CHECK(formatMemoryUsage(2048) == "2.00 KB", "KB format");
        CHECK(formatMemoryUsage(3 * 1024 * 1024) == "3.00 MB", "MB format");
        // boundary parity: exactly 1 MB is still KB on Windows (valKB > 1024 test)
        CHECK(formatMemoryUsage(1024 * 1024) == "1024.00 KB", "1MB boundary stays KB");
        CHECK(formatExpiry(std::nullopt) == "", "no expiry = empty string");
        CHECK(!formatExpiry(4102444800LL).empty(), "expiry formats");
    }

    // ── scenario A: browse flow ──────────────────────────────────────────────
    {
        MockServer srv;
        CHECK(srv.start(), "mock server A starts");
        srv.run(&responderA, 9);  // SCAN,SCAN, 3x(MEMORY,EXPIRETIME) ... GET fits in 9
        RedisConfig cfg;
        cfg.host = "127.0.0.1";
        cfg.port = srv.port;
        RespClient client;
        CHECK(client.connect(cfg), "connect A");

        auto keys = client.scanAllKeys();
        CHECK(keys.has_value(), "SCAN loop completes");
        CHECK(keys && keys->size() == 3, "3 keys over 2 SCAN pages");
        CHECK(keys && (*keys)[0] == "apple" && (*keys)[2] == "zebra",
              "keys sorted");

        auto mem = client.memoryUsage("apple");
        CHECK(mem && *mem == 2048, "MEMORY USAGE integer");
        auto exp = client.expireTimeUnixSeconds("apple");
        CHECK(exp && *exp == 4102444800LL, "EXPIRETIME value");
        auto noexp = client.expireTimeUnixSeconds("zebra");
        CHECK(!noexp, "EXPIRETIME -1 = no expiry");

        auto val = client.get("apple");
        CHECK(val && val->size() == 9 && (*val)[3] == '\x01',
              "GET binary-safe bulk");
        client.close();
        srv.stop();
    }

    // ── scenario B: AUTH + PTTL fallback + nil GET ───────────────────────────
    {
        MockServer srv;
        CHECK(srv.start(), "mock server B starts");
        srv.run(&responderB, 4);
        RedisConfig cfg;
        cfg.host = "127.0.0.1";
        cfg.port = srv.port;
        cfg.password = "sekret";
        RespClient client;
        CHECK(client.connect(cfg), "connect B with AUTH");

        long long now = (long long)time(nullptr);
        auto exp = client.expireTimeUnixSeconds("k");
        CHECK(exp && *exp >= now + 58 && *exp <= now + 62,
              "PTTL fallback approximates expiry");
        auto missing = client.get("k");
        CHECK(!missing, "GET nil for missing key");
        client.close();
        srv.stop();
        CHECK(!srv.seenVerbs.empty() && srv.seenVerbs[0] == "AUTH",
              "AUTH sent first");
    }

    // ── connection failure path ──────────────────────────────────────────────
    {
        RedisConfig cfg;
        cfg.host = "127.0.0.1";
        cfg.port = 1;  // nothing listens on port 1
        RespClient client;
        CHECK(!client.connect(cfg, 2), "connect refused reported");
        CHECK(!client.lastError().empty(), "lastError set");
    }

    printf("RESULT: %s (%d pass, %d fail)\n", g_fail ? "FAILURES" : "ALL PASS",
           g_pass, g_fail);
    return g_fail ? 1 : 0;
}
