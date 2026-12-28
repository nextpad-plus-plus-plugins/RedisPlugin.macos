// RedisPlugin.macos — docked panel implementation (port of Forms/Form1.cs).
//
// Layout mirrors the Windows form: a top row ("Server Redis:" label, server
// text field, Connect button), the key grid (Key | Expiration | Size), and a
// full-width Load button at the bottom (disabled until keys are listed).
//
// Redis I/O runs on a serial background queue; UI updates hop to main.
// Errors surface as NSAlert sheets/modals, matching the Windows MessageBoxes.

#import "RedisPanel.h"

#include "Scintilla.h"

#include "RespClient.h"

#include <string>
#include <vector>

#import <objc/runtime.h>

@implementation RedisKeyTableView
@end

// Row model for the grid.
@interface RedisKeyRow : NSObject
@property(nonatomic, copy) NSString *key;
@property(nonatomic, copy) NSString *expiry;
@property(nonatomic, copy) NSString *size;
@end
@implementation RedisKeyRow
@end

@interface RedisPanelController
    : NSObject <NSTableViewDataSource, NSTableViewDelegate>
@property(nonatomic, strong) NSTextField *serverField;
@property(nonatomic, strong) NSButton *connectButton;
@property(nonatomic, strong) NSButton *loadButton;
@property(nonatomic, strong) RedisKeyTableView *table;
@property(nonatomic, strong) NSMutableArray<RedisKeyRow *> *rows;
@property(nonatomic, strong) dispatch_queue_t redisQueue;
@end

static NppData sNpp;
static RedisPanelController *sController = nil;

static intptr_t nppSend(uint32_t m, uintptr_t w = 0, intptr_t l = 0) {
    return sNpp._sendMessage(sNpp._nppHandle, m, w, l);
}
static intptr_t sciSend(uint32_t m, uintptr_t w = 0, intptr_t l = 0) {
    return sNpp._sendMessage(sNpp._scintillaMainHandle, m, w, l);
}

// ── settings (IniFile.cs: plugins/Config/RedisPlugin.ini) ───────────────────

NSString *redisSettingsFilePath(const NppData &nppData) {
    char buf[2048] = {0};
    nppData._sendMessage(nppData._nppHandle, NPPM_GETPLUGINSCONFIGDIR,
                         sizeof(buf), (intptr_t)buf);
    if (!buf[0]) return nil;
    return [[NSString stringWithUTF8String:buf]
        stringByAppendingPathComponent:@"RedisPlugin.ini"];
}

void redisEnsureSettingsFile(const NppData &nppData) {
    NSString *path = redisSettingsFilePath(nppData);
    if (!path || [[NSFileManager defaultManager] fileExistsAtPath:path]) return;
    // Same shape Npp.DotNet.Plugin's DefaultSettings wrote on Windows: the
    // value lives under its [Strings] category section.
    NSString *contents = @"; RedisPlugin settings\n"
                         @"[Strings]\n"
                         @"; Redis default server\n"
                         @"RedisDefaultServer=\n";
    [contents writeToFile:path
               atomically:YES
                 encoding:NSUTF8StringEncoding
                    error:nil];
}

NSString *redisLoadDefaultServer(const NppData &nppData) {
    NSString *path = redisSettingsFilePath(nppData);
    if (!path) return @"";
    NSString *text = [NSString stringWithContentsOfFile:path
                                               encoding:NSUTF8StringEncoding
                                                  error:nil];
    if (!text) return @"";
    for (NSString *rawLine in [text componentsSeparatedByString:@"\n"]) {
        NSString *line = [rawLine
            stringByTrimmingCharactersInSet:[NSCharacterSet
                                                whitespaceAndNewlineCharacterSet]];
        if ([line hasPrefix:@";"] || [line hasPrefix:@"#"] || [line hasPrefix:@"["])
            continue;
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *key = [[line substringToIndex:eq.location]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if ([key caseInsensitiveCompare:@"RedisDefaultServer"] == NSOrderedSame)
            return [line substringFromIndex:eq.location + 1];
    }
    return @"";
}

// ── controller ──────────────────────────────────────────────────────────────

@implementation RedisPanelController

- (instancetype)init {
    if ((self = [super init])) {
        _rows = [NSMutableArray array];
        _redisQueue =
            dispatch_queue_create("org.nextpadplusplus.redisplugin", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)showError:(NSString *)message title:(NSString *)title {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = title;
    alert.informativeText = message;
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
}

// Form1.BtnConnect_Click
- (void)connectClicked:(id)sender {
    [self.rows removeAllObjects];
    [self.table reloadData];

    NSString *server = self.serverField.stringValue;
    if (server.length == 0) {
        [self showError:@"Set the server address" title:@"Redis Plugin"];
        return;
    }

    self.connectButton.enabled = NO;
    std::string cfgString = server.UTF8String ?: "";

    dispatch_async(self.redisQueue, ^{
        redisplugin::RedisConfig cfg = redisplugin::RedisConfig::parse(cfgString);
        redisplugin::RespClient client;
        NSMutableArray<RedisKeyRow *> *newRows = [NSMutableArray array];
        NSString *error = nil;

        if (!client.connect(cfg)) {
            error = [NSString
                stringWithFormat:
                    @"Error in server connection, check the exception message:\n %s",
                    client.lastError().c_str()];
        } else {
            auto keys = client.scanAllKeys();
            if (!keys) {
                error = [NSString
                    stringWithFormat:@"Error listing keys: %s",
                                     client.lastError().c_str()];
            } else {
                for (const auto &key : *keys) {
                    RedisKeyRow *row = [[RedisKeyRow alloc] init];
                    row.key = [NSString stringWithUTF8String:key.c_str()] ?: @"";
                    auto mem = client.memoryUsage(key);
                    row.size = mem ? [NSString stringWithUTF8String:
                                                   redisplugin::formatMemoryUsage(*mem)
                                                       .c_str()]
                                   : @"";
                    row.expiry =
                        [NSString stringWithUTF8String:
                                      redisplugin::formatExpiry(
                                          client.expireTimeUnixSeconds(key))
                                          .c_str()];
                    [newRows addObject:row];
                    if (!client.isConnected()) {
                        error = [NSString
                            stringWithFormat:@"Connection lost: %s",
                                             client.lastError().c_str()];
                        break;
                    }
                }
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            self.connectButton.enabled = YES;
            [self.rows setArray:newRows];
            [self.table reloadData];
            // finally-block parity: Load enables whenever rows exist.
            self.loadButton.enabled = self.rows.count > 0;
            if (error) [self showError:error title:@"Redis plugin"];
        });
    });
}

// Form1.BtnLoadKey_Click
- (void)loadClicked:(id)sender {
    NSInteger rowIndex = self.table.selectedRow;
    if (rowIndex < 0 || rowIndex >= (NSInteger)self.rows.count) {
        [self showError:@"Select a key to open." title:@"Redis Plugin"];
        return;
    }
    NSString *key = self.rows[(NSUInteger)rowIndex].key;
    NSString *server = self.serverField.stringValue;
    std::string cfgString = server.UTF8String ?: "";
    std::string keyStr = key.UTF8String ?: "";

    self.loadButton.enabled = NO;
    dispatch_async(self.redisQueue, ^{
        redisplugin::RedisConfig cfg = redisplugin::RedisConfig::parse(cfgString);
        redisplugin::RespClient client;
        NSString *error = nil;
        std::string value;
        bool haveValue = false;

        if (!client.connect(cfg)) {
            error = [NSString stringWithFormat:@"%s", client.lastError().c_str()];
        } else {
            std::string typeError;
            auto v = client.get(keyStr, &typeError);
            if (v) {
                value = *v;
                haveValue = true;
            } else if (!typeError.empty()) {
                error = [NSString stringWithFormat:@"%s", typeError.c_str()];
            }
            // nil value with no error = missing key → empty new tab (parity:
            // StackExchange returned RedisValue.Null and AddText was a no-op).
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            self.loadButton.enabled = YES;
            if (error) {
                [self showError:error title:@"Redis plugin"];
                return;
            }
            nppSend(NPPM_MENUCOMMAND, 0, 41001 /* IDM_FILE_NEW */);
            if (haveValue && !value.empty())
                sciSend(SCI_ADDTEXT, value.size(), (intptr_t)value.data());
        });
    });
}

// ── table plumbing ──────────────────────────────────────────────────────────

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    return (NSInteger)self.rows.count;
}

- (NSView *)tableView:(NSTableView *)tableView
    viewForTableColumn:(NSTableColumn *)column
                   row:(NSInteger)row {
    NSString *ident = column.identifier;
    NSTableCellView *cell = [tableView makeViewWithIdentifier:ident owner:self];
    if (!cell) {
        cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        cell.identifier = ident;
        NSTextField *tf = [NSTextField labelWithString:@""];
        tf.translatesAutoresizingMaskIntoConstraints = NO;
        tf.lineBreakMode = NSLineBreakByTruncatingTail;
        [cell addSubview:tf];
        cell.textField = tf;
        [NSLayoutConstraint activateConstraints:@[
            [tf.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:2],
            [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-2],
            [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }
    RedisKeyRow *r = self.rows[(NSUInteger)row];
    if ([ident isEqualToString:@"key"]) cell.textField.stringValue = r.key;
    else if ([ident isEqualToString:@"expiry"]) cell.textField.stringValue = r.expiry;
    else cell.textField.stringValue = r.size;
    return cell;
}

@end

// ── view construction ───────────────────────────────────────────────────────

NSView *redisPanelView(const NppData &nppData) {
    if (sController) {
        // Rebuilding is never needed; the host retains the registered view.
        return nil;
    }
    sNpp = nppData;
    redisEnsureSettingsFile(nppData);

    RedisPanelController *c = [[RedisPanelController alloc] init];
    sController = c;

    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 420, 480)];

    NSTextField *label = [NSTextField labelWithString:@"Server Redis:"];
    NSTextField *server = [[NSTextField alloc] initWithFrame:NSZeroRect];
    server.placeholderString = @"host:port[,password=…]";
    server.stringValue = redisLoadDefaultServer(nppData) ?: @"";
    c.serverField = server;

    NSButton *connect = [NSButton buttonWithTitle:@"Connect"
                                           target:c
                                           action:@selector(connectClicked:)];
    c.connectButton = connect;

    RedisKeyTableView *table = [[RedisKeyTableView alloc] initWithFrame:NSZeroRect];
    table.allowsMultipleSelection = NO;
    table.usesAlternatingRowBackgroundColors = YES;
    struct ColSpec { NSString *ident, *title; CGFloat width; };
    ColSpec cols[] = {{@"key", @"Key", 180},
                      {@"expiry", @"Expiration", 125},
                      {@"size", @"Size", 65}};
    for (const auto &spec : cols) {
        NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:spec.ident];
        col.title = spec.title;
        col.width = spec.width;
        if ([spec.ident isEqualToString:@"key"]) col.resizingMask = NSTableColumnAutoresizingMask;
        [table addTableColumn:col];
    }
    table.dataSource = c;
    table.delegate = c;
    table.columnAutoresizingStyle = NSTableViewFirstColumnOnlyAutoresizingStyle;
    c.table = table;

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.documentView = table;
    scroll.hasVerticalScroller = YES;
    scroll.hasHorizontalScroller = YES;
    scroll.borderType = NSBezelBorder;

    NSButton *load = [NSButton buttonWithTitle:@"Load"
                                        target:c
                                        action:@selector(loadClicked:)];
    load.enabled = NO;  // BtnLoadKey.Enabled = false until keys are listed
    c.loadButton = load;

    for (NSView *v in @[ label, server, connect, scroll, load ])
        v.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:label];
    [root addSubview:server];
    [root addSubview:connect];
    [root addSubview:scroll];
    [root addSubview:load];

    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:8],
        [label.centerYAnchor constraintEqualToAnchor:server.centerYAnchor],
        [server.topAnchor constraintEqualToAnchor:root.topAnchor constant:8],
        [server.leadingAnchor constraintEqualToAnchor:label.trailingAnchor constant:6],
        [connect.leadingAnchor constraintEqualToAnchor:server.trailingAnchor constant:6],
        [connect.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-8],
        [connect.centerYAnchor constraintEqualToAnchor:server.centerYAnchor],
        [connect.widthAnchor constraintGreaterThanOrEqualToConstant:90],
        [scroll.topAnchor constraintEqualToAnchor:server.bottomAnchor constant:8],
        [scroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:8],
        [scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-8],
        [scroll.bottomAnchor constraintEqualToAnchor:load.topAnchor constant:-8],
        [load.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:8],
        [load.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-8],
        [load.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-8],
    ]];

    // Keep the controller alive with the view.
    objc_setAssociatedObject(root, "RedisPanelController", c,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return root;
}
