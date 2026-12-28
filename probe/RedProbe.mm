// RedProbe — in-app probe for RedisPlugin.macos. NOT part of the plugin.
// Runs a scripted fake Redis server on loopback, points the plugin's ini at
// it, then drives the panel end to end: Connect → key grid → Load → new tab.
// Writes /tmp/claude-502/g09b-probe/red-probe.log + red-probe-done.
//
// Compile:
//   clang++ -std=c++17 -fobjc-arc -ObjC++ -dynamiclib -O2 -arch arm64 -arch x86_64 \
//     -I ../../notepad-plus-plus-macos/src -I ../../notepad-plus-plus-macos/scintilla/include \
//     -framework Cocoa probe/RedProbe.mm -o probe/RedProbe.dylib

#import <Cocoa/Cocoa.h>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

#include <atomic>
#include <cstdio>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"

#define IDM_FILE_CLOSE 41003
static const char *kDir = "/tmp/claude-502/g09b-probe";

static NppData g_npp;
static FuncItem g_item[1];
static FILE *g_log = nullptr;
static int g_pass = 0, g_fail = 0;
static NSTimer *g_pump = nil;
static int g_pending = -1;
static CFAbsoluteTime g_due = 0;
static bool g_inPump = false;

static intptr_t npp(uint32_t m, uintptr_t w = 0, intptr_t l = 0) {
    return g_npp._sendMessage(g_npp._nppHandle, m, w, l);
}
static intptr_t sci(uint32_t m, uintptr_t w = 0, intptr_t l = 0) {
    return g_npp._sendMessage(g_npp._scintillaMainHandle, m, w, l);
}
static void logf(const char *fmt, ...) {
    if (!g_log) return;
    va_list a; va_start(a, fmt); vfprintf(g_log, fmt, a); va_end(a);
    fputc('\n', g_log); fflush(g_log);
}
static void check(bool ok, const char *what) {
    (ok ? g_pass : g_fail)++;
    logf("[%s] %s", ok ? "PASS" : "FAIL", what);
}
static void next(int s, double d) { g_pending = s; g_due = CFAbsoluteTimeGetCurrent() + d; }

// ── fake Redis server (sequential connections, scripted replies) ────────────

static int g_listenFd = -1;
static uint16_t g_port = 0;
static std::thread g_srvThread;
static std::atomic<bool> g_srvStop{false};
static const char *kProbeValue = "redis probe value 42";

static std::string bulk(const std::string &s) {
    return "$" + std::to_string(s.size()) + "\r\n" + s + "\r\n";
}

static void serveConnection(int fd) {
    std::string buf;
    size_t pos = 0;
    char tmp[4096];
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
    while (!g_srvStop) {
        std::vector<std::string> args;
        std::string header;
        if (!needLine(header) || header.empty() || header[0] != '*') return;
        int argc = atoi(header.c_str() + 1);
        for (int i = 0; i < argc; i++) {
            std::string lenLine, payload;
            if (!needLine(lenLine) || lenLine[0] != '$' ||
                !needBytes((size_t)atoi(lenLine.c_str() + 1), payload))
                return;
            args.push_back(payload);
        }
        buf.erase(0, pos);
        pos = 0;
        const std::string &verb = args.empty() ? "" : args[0];
        std::string reply;
        if (verb == "SCAN")
            reply = "*2\r\n$1\r\n0\r\n*2\r\n" + bulk("zebra") + bulk("apple");
        else if (verb == "MEMORY")
            reply = ":1536\r\n";
        else if (verb == "EXPIRETIME")
            reply = args.size() > 1 && args[1] == "apple" ? ":4102444800\r\n"
                                                          : ":-1\r\n";
        else if (verb == "GET")
            reply = bulk(kProbeValue);
        else
            reply = "-ERR unknown\r\n";
        if (send(fd, reply.data(), reply.size(), 0) <= 0) return;
    }
}

static bool startFakeRedis() {
    g_listenFd = socket(AF_INET, SOCK_STREAM, 0);
    if (g_listenFd < 0) return false;
    int one = 1;
    setsockopt(g_listenFd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    if (bind(g_listenFd, (sockaddr *)&addr, sizeof(addr)) != 0) return false;
    socklen_t len = sizeof(addr);
    getsockname(g_listenFd, (sockaddr *)&addr, &len);
    g_port = ntohs(addr.sin_port);
    if (listen(g_listenFd, 4) != 0) return false;
    g_srvThread = std::thread([] {
        while (!g_srvStop) {
            int fd = accept(g_listenFd, nullptr, nullptr);
            if (fd < 0) return;
            serveConnection(fd);
            close(fd);
        }
    });
    return true;
}

static void stopFakeRedis() {
    g_srvStop = true;
    if (g_listenFd >= 0) { close(g_listenFd); g_listenFd = -1; }
    if (g_srvThread.joinable()) g_srvThread.detach();  // accept() unblocks on close
}

static void finish() {
    logf("RESULT: %s (%d pass, %d fail)", g_fail ? "FAILURES" : "ALL PASS", g_pass, g_fail);
    if (g_log) fclose(g_log); g_log = nullptr;
    stopFakeRedis();
    char p[256]; snprintf(p, sizeof(p), "%s/red-probe-done", kDir);
    FILE *f = fopen(p, "w"); if (f) fclose(f);
    [g_pump invalidate]; g_pump = nil;
}

// ── UI helpers ──────────────────────────────────────────────────────────────

static bool menuItemExists(const char *plugin, const char *item) {
    for (NSMenuItem *top in NSApp.mainMenu.itemArray) {
        if (![top.submenu.title isEqualToString:@"Plugins"]) continue;
        for (NSMenuItem *p in top.submenu.itemArray) {
            if (![p.title isEqualToString:@(plugin)]) continue;
            for (NSMenuItem *c in p.submenu.itemArray)
                if ([c.title isEqualToString:@(item)]) return true;
        }
    }
    return false;
}

static bool invokeMenu(const char *plugin, const char *item) {
    for (NSMenuItem *top in NSApp.mainMenu.itemArray) {
        if (![top.submenu.title isEqualToString:@"Plugins"]) continue;
        for (NSMenuItem *p in top.submenu.itemArray) {
            if (![p.title isEqualToString:@(plugin)]) continue;
            NSMenu *sub = p.submenu;
            for (NSInteger i = 0; i < (NSInteger)sub.itemArray.count; ++i)
                if ([sub.itemArray[(NSUInteger)i].title isEqualToString:@(item)]) {
                    [sub performActionForItemAtIndex:i];
                    return true;
                }
        }
    }
    return false;
}

static NSView *findViewOfClass(NSView *root, NSString *className) {
    if ([NSStringFromClass(root.class) isEqualToString:className]) return root;
    for (NSView *sub in root.subviews) {
        NSView *hit = findViewOfClass(sub, className);
        if (hit) return hit;
    }
    return nil;
}

static NSTableView *findKeyTable() {
    for (NSWindow *w in NSApp.windows) {
        NSView *hit = findViewOfClass(w.contentView, @"RedisKeyTableView");
        if (hit) return (NSTableView *)hit;
    }
    return nil;
}

// Walks up from the table to the panel root, then finds a descendant.
static NSView *panelRootFor(NSView *v) {
    NSView *root = v;
    while (root.superview &&
           ![NSStringFromClass(root.class) hasPrefix:@"Redis"] )
        root = root.superview;
    // climb a fixed, safe amount: the registered content view is an ancestor
    // that still contains all our controls; use the window contentView scope
    // instead when unsure.
    return v.window.contentView;
}

static NSButton *findButton(NSView *root, NSString *title) {
    if ([root isKindOfClass:[NSButton class]] &&
        [((NSButton *)root).title isEqualToString:title])
        return (NSButton *)root;
    for (NSView *sub in root.subviews) {
        NSButton *hit = findButton(sub, title);
        if (hit) return hit;
    }
    return nil;
}

static NSTextField *findEditableField(NSView *root) {
    if ([root isKindOfClass:[NSTextField class]] &&
        ((NSTextField *)root).isEditable)
        return (NSTextField *)root;
    for (NSView *sub in root.subviews) {
        NSTextField *hit = findEditableField(sub);
        if (hit) return hit;
    }
    return nil;
}

static std::string docText() {
    intptr_t len = sci(SCI_GETLENGTH);
    std::string s((size_t)len + 1, 0);
    sci(SCI_GETTEXT, (uintptr_t)len + 1, (intptr_t)s.data());
    s.resize(strlen(s.c_str()));
    return s;
}

// ── probe steps ─────────────────────────────────────────────────────────────

static void step(int s) {
    switch (s) {
    case 0: {
        check(menuItemExists("Redis", "About"), "menu 'About' present");
        check(menuItemExists("Redis", "Open settings file"),
              "menu 'Open settings file' present");
        check(invokeMenu("Redis", "Show dialog"), "menu 'Show dialog' invoked");
        next(1, 1.2);
        break;
    }
    case 1: {
        NSTableView *table = findKeyTable();
        check(table != nil, "RedisKeyTableView present after toggle");
        if (!table) { finish(); return; }
        NSView *scope = panelRootFor(table);
        NSTextField *server = findEditableField(scope);
        bool prefilled = server &&
            [server.stringValue containsString:@"127.0.0.1"];
        char line[160];
        snprintf(line, sizeof(line), "server field prefilled from ini (got '%s')",
                 server ? server.stringValue.UTF8String : "<none>");
        check(prefilled, line);
        NSButton *connect = findButton(scope, @"Connect");
        check(connect != nil, "Connect button found");
        if (connect) [connect performClick:nil];
        next(2, 2.0);
        break;
    }
    case 2: {
        NSTableView *table = findKeyTable();
        NSInteger rows = table ? table.numberOfRows : -1;
        char line[120];
        snprintf(line, sizeof(line), "key grid shows 2 rows (got %ld)", (long)rows);
        check(rows == 2, line);
        // sorted: apple before zebra — read the first row's text field
        NSView *cell = rows > 0 ? [table viewAtColumn:0 row:0 makeIfNecessary:YES] : nil;
        NSString *first = nil;
        if ([cell isKindOfClass:[NSTableCellView class]])
            first = ((NSTableCellView *)cell).textField.stringValue;
        snprintf(line, sizeof(line), "keys sorted, first is 'apple' (got '%s')",
                 first ? first.UTF8String : "<none>");
        check([first isEqualToString:@"apple"], line);

        NSView *scope = panelRootFor(table);
        NSButton *load = findButton(scope, @"Load");
        check(load != nil && load.enabled, "Load button enabled after connect");
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:0]
            byExtendingSelection:NO];
        if (load) [load performClick:nil];
        next(3, 2.0);
        break;
    }
    case 3: {
        std::string t = docText();
        char line[200];
        snprintf(line, sizeof(line), "key value loaded into new tab (got '%s')",
                 t.c_str());
        check(t == kProbeValue, line);
        sci(SCI_SETSAVEPOINT);
        npp(NPPM_MENUCOMMAND, 0, IDM_FILE_CLOSE);
        next(4, 1.0);
        break;
    }
    case 4: {
        check(invokeMenu("Redis", "Show dialog"), "menu toggled again to hide");
        next(5, 0.8);
        break;
    }
    case 5: {
        NSTableView *table = findKeyTable();
        bool hidden = !table || table.window == nil ||
                      table.hiddenOrHasHiddenAncestor;
        check(hidden, "panel hidden after second toggle");
        finish();
        break;
    }
    }
}

static void pump() {
    if (g_inPump) return;
    g_inPump = true;
    if (g_pending >= 0 && CFAbsoluteTimeGetCurrent() >= g_due) {
        int s = g_pending; g_pending = -1; step(s);
    }
    g_inPump = false;
}

extern "C" {
NPP_EXPORT void setInfo(struct NppData d) { g_npp = d; }
NPP_EXPORT const char *getName() { return "RedProbe"; }
static void noop() {}
NPP_EXPORT FuncItem *getFuncsArray(int *n) {
    strncpy(g_item[0]._itemName, "RedProbe (no-op)", sizeof(g_item[0]._itemName) - 1);
    g_item[0]._pFunc = &noop;
    *n = 1;
    return g_item;
}
NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n || n->nmhdr.code != NPPN_READY) return;
    mkdir("/tmp/claude-502", 0755); mkdir(kDir, 0755);
    char p[256]; snprintf(p, sizeof(p), "%s/red-probe.log", kDir);
    g_log = fopen(p, "w");
    logf("RedProbe start");

    if (!startFakeRedis()) { check(false, "fake redis failed to start"); finish(); return; }
    logf("fake redis on 127.0.0.1:%u", g_port);

    // Point the plugin's ini at the fake server BEFORE the panel first opens.
    char cfgDir[2048] = {0};
    npp(NPPM_GETPLUGINSCONFIGDIR, sizeof(cfgDir), (intptr_t)cfgDir);
    char iniPath[2304];
    snprintf(iniPath, sizeof(iniPath), "%s/RedisPlugin.ini", cfgDir);
    FILE *ini = fopen(iniPath, "w");
    if (ini) {
        fprintf(ini, "[Strings]\nRedisDefaultServer=127.0.0.1:%u\n", g_port);
        fclose(ini);
    }
    check(ini != nullptr, "seeded RedisPlugin.ini with fake server address");

    g_pump = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *) { pump(); }];
    [NSRunLoop.mainRunLoop addTimer:g_pump forMode:NSRunLoopCommonModes];
    next(0, 3.0);   // menu built after READY
}
NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) { return 1; }
NPP_EXPORT int isUnicode() { return 1; }
}
