// RedisPlugin.macos — macOS port of the Notepad++ Redis plugin
// (original Windows plugin by bakingam1983,
// https://github.com/bakingam1983/Notepad.plus.plus-RedisPlugin — C#/WinForms
// on Npp.DotNet.Plugin + StackExchange.Redis; this port is a native rewrite
// against the Nextpad++ macOS plugin API with a built-in RESP2 client).
//
// Menu parity with Main.cs: "Show dialog", separator, "About",
// "Open settings file". Differences from Windows, both deliberate:
//  - No default keyboard shortcuts. Upstream used Alt+F10 / Alt+F5, and this
//    host ignores Option-only chords by design; users can bind their own in
//    the Shortcut Mapper.
//  - The menu checkmark tracks the "Show dialog" item itself (upstream
//    pointed its DockingForm at index 1 — the separator — so the check never
//    showed on Windows).

#import <Cocoa/Cocoa.h>

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"

#import "RedisPanel.h"

#include <cstring>

#define PLUGIN_NAME "RedisPlugin"
static const int NB_FUNC = 4;

static NppData nppData;
static FuncItem funcItem[NB_FUNC];

static uint64_t gPanelHandle = 0;
static NSView *sPanelView = nil;

static intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(nppData._nppHandle, msg, w, l);
}

static bool panelIsShown() {
    return sPanelView && sPanelView.window != nil &&
           !sPanelView.hiddenOrHasHiddenAncestor;
}

// Main.ToggleDialog
static void cmdShowDialog() {
    if (gPanelHandle == 0) {
        sPanelView = redisPanelView(nppData);
        if (!sPanelView) return;
        intptr_t h = npp(NPPM_DMM_REGISTERPANEL,
                         (uintptr_t)(__bridge void *)sPanelView,
                         (intptr_t)"Redis Plugin");
        if (h > 0) {
            gPanelHandle = (uint64_t)h;
            // Panel restore across restarts (host >= 1.1.0; older hosts
            // return 0 — ignored): FuncItem 0 re-opens it.
            NppPanelInfo info = {PLUGIN_NAME, 0};
            npp(NPPM_DMM_SETPANELINFO, (uintptr_t)gPanelHandle, (intptr_t)&info);
        }
        if (gPanelHandle == 0) return;
        npp(NPPM_DMM_SHOWPANEL, (uintptr_t)gPanelHandle, 0);
        npp(NPPM_SETMENUITEMCHECK, (uintptr_t)funcItem[0]._cmdID, 1);
        return;
    }
    bool show = !panelIsShown();
    npp(show ? NPPM_DMM_SHOWPANEL : NPPM_DMM_HIDEPANEL, (uintptr_t)gPanelHandle, 0);
    npp(NPPM_SETMENUITEMCHECK, (uintptr_t)funcItem[0]._cmdID, show ? 1 : 0);
}

static void cmdAbout() {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Redis Plugin";
    alert.informativeText =
        @"Version 1.0.0\n\n"
        @"View your keys and data from Redis.\n\n"
        @"Original Windows plugin by bakingam1983\n"
        @"github.com/bakingam1983/Notepad.plus.plus-RedisPlugin\n\n"
        @"macOS port for Nextpad++.";
    [alert addButtonWithTitle:@"OK"];
    [alert addButtonWithTitle:@"Open project page"];
    if ([alert runModal] == NSAlertSecondButtonReturn) {
        [[NSWorkspace sharedWorkspace]
            openURL:[NSURL URLWithString:
                               @"https://github.com/bakingam1983/"
                               @"Notepad.plus.plus-RedisPlugin"]];
    }
}

// IniFile.OpenFile
static void cmdOpenSettingsFile() {
    redisEnsureSettingsFile(nppData);
    NSString *path = redisSettingsFilePath(nppData);
    if (path) npp(NPPM_DOOPEN, 0, (intptr_t)path.UTF8String);
}

// ── plugin exports ──────────────────────────────────────────────────────────

extern "C" {

NPP_EXPORT void setInfo(struct NppData data) { nppData = data; }

NPP_EXPORT const char *getName() { return "Redis"; }

NPP_EXPORT FuncItem *getFuncsArray(int *count) {
    auto setItem = [](int i, const char *name, PFUNCPLUGINCMD fn) {
        std::strncpy(funcItem[i]._itemName, name, sizeof(funcItem[i]._itemName) - 1);
        funcItem[i]._pFunc = fn;
        funcItem[i]._init2Check = false;
        funcItem[i]._pShKey = nullptr;
    };
    setItem(0, "Show dialog", &cmdShowDialog);
    setItem(1, "-", nullptr);  // separator: the host requires _pFunc == NULL
    setItem(2, "About", &cmdAbout);
    setItem(3, "Open settings file", &cmdOpenSettingsFile);
    *count = NB_FUNC;
    return funcItem;
}

NPP_EXPORT void beNotified(SCNotification *notification) {
    if (!notification) return;
    switch (notification->nmhdr.code) {
        case NPPN_SHUTDOWN:
            if (gPanelHandle) {
                npp(NPPM_DMM_UNREGISTERPANEL, (uintptr_t)gPanelHandle, 0);
                gPanelHandle = 0;
            }
            break;
        default:
            break;
    }
}

NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) { return 1; }

NPP_EXPORT int isUnicode() { return 1; }

}  // extern "C"
