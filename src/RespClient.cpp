// RedisPlugin.macos — minimal RESP2 client implementation. See RespClient.h.

#include "RespClient.h"

#include <arpa/inet.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <ctime>

namespace redisplugin {

// ── config string ───────────────────────────────────────────────────────────

static std::string trim(const std::string &s) {
    size_t a = s.find_first_not_of(" \t\r\n");
    if (a == std::string::npos) return "";
    size_t b = s.find_last_not_of(" \t\r\n");
    return s.substr(a, b - a + 1);
}

RedisConfig RedisConfig::parse(const std::string &configString) {
    RedisConfig cfg;
    std::vector<std::string> parts;
    std::string cur;
    for (char c : configString) {
        if (c == ',') { parts.push_back(cur); cur.clear(); }
        else cur.push_back(c);
    }
    parts.push_back(cur);

    bool haveHost = false;
    for (auto &raw : parts) {
        std::string p = trim(raw);
        if (p.empty()) continue;
        size_t eq = p.find('=');
        if (eq == std::string::npos) {
            if (haveHost) continue;  // StackExchange allows several endpoints; we take the first
            haveHost = true;
            // host[:port] — leave IPv6 bracket parsing simple: last ':' splits
            // only when everything after it is digits.
            size_t colon = p.rfind(':');
            bool portLike = colon != std::string::npos && colon + 1 < p.size();
            if (portLike)
                for (size_t i = colon + 1; i < p.size(); ++i)
                    if (!isdigit((unsigned char)p[i])) { portLike = false; break; }
            if (portLike) {
                cfg.host = p.substr(0, colon);
                cfg.port = (uint16_t)std::min(65535L, std::max(1L, strtol(p.c_str() + colon + 1, nullptr, 10)));
            } else {
                cfg.host = p;
            }
            // strip IPv6 brackets if present
            if (cfg.host.size() >= 2 && cfg.host.front() == '[' && cfg.host.back() == ']')
                cfg.host = cfg.host.substr(1, cfg.host.size() - 2);
        } else {
            std::string key = trim(p.substr(0, eq));
            std::string val = p.substr(eq + 1);
            std::transform(key.begin(), key.end(), key.begin(), ::tolower);
            if (key == "password") cfg.password = val;
            else if (key == "user" || key == "username") cfg.user = val;
            // other StackExchange options (ssl=, abortConnect=, syncTimeout=…) ignored
        }
    }
    return cfg;
}

// ── connection ──────────────────────────────────────────────────────────────

RespClient::~RespClient() { close(); }

void RespClient::close() {
    if (_fd >= 0) { ::close(_fd); _fd = -1; }
    _rbuf.clear();
    _rpos = 0;
}

bool RespClient::connect(const RedisConfig &cfg, int timeoutSeconds) {
    close();
    _lastError.clear();
    if (!cfg.valid()) { _lastError = "empty server address"; return false; }

    struct addrinfo hints = {};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    char portBuf[8];
    snprintf(portBuf, sizeof(portBuf), "%u", cfg.port);
    struct addrinfo *res = nullptr;
    int rc = getaddrinfo(cfg.host.c_str(), portBuf, &hints, &res);
    if (rc != 0 || !res) {
        _lastError = std::string("cannot resolve '") + cfg.host + "': " + gai_strerror(rc);
        return false;
    }

    int fd = -1;
    for (struct addrinfo *ai = res; ai; ai = ai->ai_next) {
        fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) continue;
        // Non-blocking connect with a select() deadline.
        int fl = fcntl(fd, F_GETFL, 0);
        fcntl(fd, F_SETFL, fl | O_NONBLOCK);
        rc = ::connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (rc != 0 && errno == EINPROGRESS) {
            fd_set wfds;
            FD_ZERO(&wfds);
            FD_SET(fd, &wfds);
            struct timeval tv = {timeoutSeconds, 0};
            rc = select(fd + 1, nullptr, &wfds, nullptr, &tv);
            if (rc == 1) {
                int err = 0; socklen_t len = sizeof(err);
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len);
                rc = err == 0 ? 0 : -1;
                if (err) errno = err;
            } else {
                if (rc == 0) errno = ETIMEDOUT;
                rc = -1;
            }
        }
        if (rc == 0) {
            fcntl(fd, F_SETFL, fl);  // back to blocking
            break;
        }
        ::close(fd);
        fd = -1;
    }
    freeaddrinfo(res);
    if (fd < 0) {
        _lastError = std::string("connect to ") + cfg.host + ":" + portBuf +
                     " failed: " + strerror(errno ? errno : ETIMEDOUT);
        return false;
    }

    // Matches the Windows plugin's 30 s SyncTimeout.
    struct timeval io = {30, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &io, sizeof(io));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &io, sizeof(io));
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    _fd = fd;

    if (!cfg.password.empty()) {
        std::vector<std::string> auth = {"AUTH"};
        if (!cfg.user.empty()) auth.push_back(cfg.user);
        auth.push_back(cfg.password);
        RespValue v = command(auth);
        if (v.isError()) {
            _lastError = "AUTH failed: " + v.str;
            close();
            return false;
        }
    }
    return true;
}

// ── transport ───────────────────────────────────────────────────────────────

bool RespClient::sendAll(const std::string &bytes) {
    size_t off = 0;
    while (off < bytes.size()) {
        ssize_t n = ::send(_fd, bytes.data() + off, bytes.size() - off, 0);
        if (n <= 0) return false;
        off += (size_t)n;
    }
    return true;
}

bool RespClient::readByte(char &c) {
    if (_rpos >= _rbuf.size()) {
        char buf[4096];
        ssize_t n = ::recv(_fd, buf, sizeof(buf), 0);
        if (n <= 0) return false;
        _rbuf.assign(buf, (size_t)n);
        _rpos = 0;
    }
    c = _rbuf[_rpos++];
    return true;
}

bool RespClient::readLine(std::string &line) {
    line.clear();
    char c;
    while (true) {
        if (!readByte(c)) return false;
        if (c == '\r') {
            if (!readByte(c)) return false;  // consume '\n'
            return c == '\n';
        }
        line.push_back(c);
        if (line.size() > (16u << 20)) return false;  // runaway guard
    }
}

bool RespClient::readExact(size_t n, std::string &out) {
    out.clear();
    out.reserve(n);
    char c;
    while (out.size() < n) {
        if (!readByte(c)) return false;
        out.push_back(c);
    }
    return true;
}

RespValue RespClient::transportError(const std::string &what) {
    _lastError = what;
    close();
    RespValue v;
    v.type = RespValue::Type::Error;
    v.str = what;
    return v;
}

RespValue RespClient::readReply() {
    char t;
    if (!readByte(t)) return transportError("connection lost while reading reply");
    RespValue v;
    std::string line;
    switch (t) {
        case '+':
            if (!readLine(line)) return transportError("bad simple string");
            v.type = RespValue::Type::SimpleString;
            v.str = line;
            return v;
        case '-':
            if (!readLine(line)) return transportError("bad error reply");
            v.type = RespValue::Type::Error;
            v.str = line;
            return v;
        case ':':
            if (!readLine(line)) return transportError("bad integer reply");
            v.type = RespValue::Type::Integer;
            v.integer = strtoll(line.c_str(), nullptr, 10);
            return v;
        case '$': {
            if (!readLine(line)) return transportError("bad bulk header");
            long long len = strtoll(line.c_str(), nullptr, 10);
            if (len < 0) { v.type = RespValue::Type::Null; return v; }
            if (!readExact((size_t)len, v.str)) return transportError("bulk truncated");
            char cr, lf;
            if (!readByte(cr) || !readByte(lf) || cr != '\r' || lf != '\n')
                return transportError("bulk missing CRLF");
            v.type = RespValue::Type::BulkString;
            return v;
        }
        case '*': {
            if (!readLine(line)) return transportError("bad array header");
            long long n = strtoll(line.c_str(), nullptr, 10);
            if (n < 0) { v.type = RespValue::Type::Null; return v; }
            v.type = RespValue::Type::Array;
            v.array.reserve((size_t)n);
            for (long long i = 0; i < n; ++i) {
                RespValue item = readReply();
                if (!isConnected()) return item;  // transport error already reported
                v.array.push_back(std::move(item));
            }
            return v;
        }
        default:
            return transportError(std::string("unexpected reply type byte '") + t + "'");
    }
}

RespValue RespClient::command(const std::vector<std::string> &args) {
    if (_fd < 0) return transportError("not connected");
    std::string out = "*" + std::to_string(args.size()) + "\r\n";
    for (const auto &a : args) {
        out += "$" + std::to_string(a.size()) + "\r\n";
        out += a;
        out += "\r\n";
    }
    if (!sendAll(out)) return transportError("send failed: " + std::string(strerror(errno)));
    return readReply();
}

// ── plugin operations ───────────────────────────────────────────────────────

std::optional<std::vector<std::string>> RespClient::scanAllKeys() {
    std::vector<std::string> keys;
    std::string cursor = "0";
    do {
        RespValue v = command({"SCAN", cursor, "COUNT", "500"});
        if (v.type != RespValue::Type::Array || v.array.size() != 2) {
            if (v.isError() && _lastError.empty()) _lastError = v.str;
            return std::nullopt;
        }
        cursor = v.array[0].str;
        for (auto &k : v.array[1].array)
            if (!k.str.empty()) keys.push_back(k.str);
        if (keys.size() > 1000000) break;  // sanity cap
    } while (cursor != "0");
    std::sort(keys.begin(), keys.end());
    return keys;
}

std::optional<long long> RespClient::memoryUsage(const std::string &key) {
    RespValue v = command({"MEMORY", "USAGE", key});
    if (v.type == RespValue::Type::Integer) return v.integer;
    return std::nullopt;
}

std::optional<long long> RespClient::expireTimeUnixSeconds(const std::string &key) {
    RespValue v = command({"EXPIRETIME", key});
    if (v.type == RespValue::Type::Integer) {
        if (v.integer < 0) return std::nullopt;  // -1 no expiry, -2 missing
        return v.integer;
    }
    if (v.isError()) {
        // Pre-7.0 server: ERR unknown command — approximate via PTTL.
        RespValue p = command({"PTTL", key});
        if (p.type == RespValue::Type::Integer && p.integer >= 0)
            return (long long)time(nullptr) + p.integer / 1000;
    }
    return std::nullopt;
}

std::optional<std::string> RespClient::get(const std::string &key, std::string *errorOut) {
    RespValue v = command({"GET", key});
    if (v.type == RespValue::Type::BulkString) return v.str;
    if (v.type == RespValue::Type::SimpleString) return v.str;
    if (v.isError() && errorOut) *errorOut = v.str;
    return std::nullopt;
}

// ── formatting (parity with Form1.BtnConnect_Click) ─────────────────────────

std::string formatMemoryUsage(long long bytes) {
    char buf[48];
    if (bytes < 1024) {
        // Windows printed integers through {0:0.00} → "512.00 B" stays "512 B"?
        // No: C# "{val:0.00} B" with int val prints "512.00 B". Match that.
        snprintf(buf, sizeof(buf), "%.2f B", (double)bytes);
    } else {
        double kb = bytes / 1024.0;
        if (kb > 1024.0)
            snprintf(buf, sizeof(buf), "%.2f MB", kb / 1024.0);
        else
            snprintf(buf, sizeof(buf), "%.2f KB", kb);
    }
    return buf;
}

std::string formatExpiry(const std::optional<long long> &unixSeconds) {
    if (!unixSeconds) return "";
    time_t t = (time_t)*unixSeconds;
    struct tm tmv;
    localtime_r(&t, &tmv);
    char buf[32];
    strftime(buf, sizeof(buf), "%Y-%m-%d %H:%M:%S", &tmv);
    return buf;
}

}  // namespace redisplugin
