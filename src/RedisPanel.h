// RedisPlugin.macos — docked panel (port of Forms/Form1.cs).
#pragma once

#import <Cocoa/Cocoa.h>

#include "NppPluginInterfaceMac.h"

// The key grid gets a dedicated class name so in-app probes can find it.
@interface RedisKeyTableView : NSTableView
@end

// Builds (once) and returns the panel content view. nppData is used for
// FILE_NEW + SCI_ADDTEXT when loading a key into a tab.
NSView *redisPanelView(const NppData &nppData);

// Reloads the server field from the ini (panel creation reads it itself;
// exposed for "Open settings file" round trips if ever needed).
NSString *redisSettingsFilePath(const NppData &nppData);
NSString *redisLoadDefaultServer(const NppData &nppData);
void redisEnsureSettingsFile(const NppData &nppData);
