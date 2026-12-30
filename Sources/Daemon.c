#include <Carbon/Carbon.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

static EventHotKeyRef g_hotKeyRef = NULL;
static pid_t g_capturePid = -1;
static char g_captureExecPath[PATH_MAX];
static int g_lockFd = -1;

static void get_pref_path(char *buf, size_t size) {
    const char *home = getenv("HOME");
    if (!home) home = "/tmp";
    snprintf(buf, size, "%s/Library/Preferences/com.litesnip.app.hotkey", home);
}

static void get_lock_path(char *buf, size_t size) {
    snprintf(buf, size, "/tmp/com.litesnip.app.%d.lock", (int)getuid());
}

static void resolve_capture_binary(void) {
    char selfPath[PATH_MAX];
    uint32_t sz = sizeof(selfPath);
    if (_NSGetExecutablePath(selfPath, &sz) == 0) {
        char realBuf[PATH_MAX];
        if (realpath(selfPath, realBuf)) {
            char *dir = dirname(realBuf);
            snprintf(g_captureExecPath, sizeof(g_captureExecPath), "%s/LiteSnipCapture", dir);
            return;
        }
    }
    snprintf(g_captureExecPath, sizeof(g_captureExecPath), "/Applications/LiteSnip.app/Contents/MacOS/LiteSnipCapture");
}

static void parse_hotkey_preset(const char *name, UInt32 *keyCode, UInt32 *modifiers) {
    if (strcmp(name, "ctrl_cmd_a") == 0) {
        *keyCode = kVK_ANSI_A;
        *modifiers = controlKey | cmdKey;
    } else if (strcmp(name, "alt_s") == 0) {
        *keyCode = kVK_ANSI_S;
        *modifiers = optionKey;
    } else if (strcmp(name, "shift_cmd_a") == 0) {
        *keyCode = kVK_ANSI_A;
        *modifiers = shiftKey | cmdKey;
    } else if (strcmp(name, "f1") == 0) {
        *keyCode = kVK_F1;
        *modifiers = 0;
    } else {
        // Default: Alt + A (Option + A, Windows keyboard WeChat style)
        *keyCode = kVK_ANSI_A;
        *modifiers = optionKey;
    }
}

static void register_configured_hotkey(void) {
    if (g_hotKeyRef) {
        UnregisterEventHotKey(g_hotKeyRef);
        g_hotKeyRef = NULL;
    }

    char preset[64] = "alt_a";
    char prefPath[PATH_MAX];
    get_pref_path(prefPath, sizeof(prefPath));
    FILE *f = fopen(prefPath, "r");
    if (f) {
        if (fgets(preset, sizeof(preset), f)) {
            preset[strcspn(preset, "\r\n \t")] = '\0';
        }
        fclose(f);
    }

    UInt32 keyCode = kVK_ANSI_A;
    UInt32 modifiers = optionKey;
    parse_hotkey_preset(preset, &keyCode, &modifiers);

    EventHotKeyID hotKeyID = { 'LSNP', 1 };
    RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &g_hotKeyRef);
}

static void reap_children(void) {
    int status = 0;
    pid_t pid;
    while ((pid = waitpid(-1, &status, WNOHANG)) > 0) {
        if (pid == g_capturePid) {
            g_capturePid = -1;
        }
    }
}

static void trigger_capture(void) {
    reap_children();

    // If an overlay capture session is already active, dismiss it instead of stacking.
    if (g_capturePid > 0) {
        if (kill(g_capturePid, 0) == 0) {
            kill(g_capturePid, SIGTERM);
            g_capturePid = -1;
            return;
        }
        g_capturePid = -1;
    }

    char daemonPidArg[32];
    snprintf(daemonPidArg, sizeof(daemonPidArg), "%d", (int)getpid());
    char *argv[] = { g_captureExecPath, "--daemon-pid", daemonPidArg, NULL };

    // Ignored signals are inherited across spawn; restore the defaults so that the
    // SIGTERM sent above can actually dismiss the worker.
    sigset_t defaults;
    sigemptyset(&defaults);
    sigaddset(&defaults, SIGTERM);
    sigaddset(&defaults, SIGINT);
    sigaddset(&defaults, SIGCHLD);
    sigaddset(&defaults, SIGUSR1);
    sigaddset(&defaults, SIGUSR2);
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setsigdefault(&attr, &defaults);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGDEF);

    pid_t pid = -1;
    if (posix_spawn(&pid, g_captureExecPath, NULL, &attr, argv, environ) == 0) {
        g_capturePid = pid;
    }
    posix_spawnattr_destroy(&attr);
}

static OSStatus hotkey_handler(EventHandlerCallRef next, EventRef event, void *userData) {
    (void)next;
    (void)userData;
    EventHotKeyID hotKeyID;
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof(hotKeyID), NULL, &hotKeyID) == noErr) {
        if (hotKeyID.id == 1) {
            trigger_capture();
        }
    }
    return noErr;
}

// Opening the app while the daemon is already running makes LaunchServices send it a "reopen"
// Apple event. Without a receiver macOS reports that LiteSnip "is not open anymore".
static OSErr reopen_handler(const AppleEvent *event, AppleEvent *reply, SRefCon refCon) {
    (void)event;
    (void)reply;
    (void)refCon;
    // Defer so the reply goes out before the worker is spawned.
    dispatch_async(dispatch_get_main_queue(), ^{
        trigger_capture();
    });
    return noErr;
}

static OSErr open_handler(const AppleEvent *event, AppleEvent *reply, SRefCon refCon) {
    (void)event;
    (void)reply;
    (void)refCon;
    return noErr;
}

static OSErr quit_handler(const AppleEvent *event, AppleEvent *reply, SRefCon refCon) {
    (void)event;
    (void)reply;
    (void)refCon;
    kill(getpid(), SIGTERM); // Handled by the SIGTERM source, which unregisters the hotkey.
    return noErr;
}

static OSStatus apple_event_dispatcher(EventHandlerCallRef next, EventRef event, void *userData) {
    (void)next;
    (void)userData;
    AEProcessEvent(event);
    return noErr;
}

static void install_apple_event_handlers(void) {
    AEInstallEventHandler(kCoreEventClass, kAEOpenApplication, NewAEEventHandlerUPP(open_handler), 0, false);
    AEInstallEventHandler(kCoreEventClass, kAEReopenApplication, NewAEEventHandlerUPP(reopen_handler), 0, false);
    AEInstallEventHandler(kCoreEventClass, kAEQuitApplication, NewAEEventHandlerUPP(quit_handler), 0, false);
    EventTypeSpec spec = { kEventClassAppleEvent, kEventAppleEvent };
    InstallEventHandler(GetApplicationEventTarget(), &apple_event_dispatcher, 1, &spec, NULL, NULL);

    // Called for its side effect: it registers this process with LaunchServices. The Apple event
    // port must be created after that, or it is not associated with the app and events never
    // arrive. The result is ignored: it is an error when already a UI element (LSUIElement).
    ProcessSerialNumber psn = { 0, kCurrentProcess };
    (void)TransformProcessType(&psn, kProcessTransformToUIElementApplication);
    (void)AEGetRegisteredMachPort();
}

static bool acquire_single_instance_or_signal_existing(void) {
    char lockPath[PATH_MAX];
    get_lock_path(lockPath, sizeof(lockPath));

    g_lockFd = open(lockPath, O_CREAT | O_RDWR, 0600);
    if (g_lockFd < 0) {
        return true;
    }

    if (flock(g_lockFd, LOCK_EX | LOCK_NB) != 0) {
        // Another LiteSnip daemon is already running — ask it to trigger a capture!
        char pidBuf[32] = {0};
        ssize_t n = pread(g_lockFd, pidBuf, sizeof(pidBuf) - 1, 0);
        if (n > 0) {
            pid_t existing = (pid_t)atoi(pidBuf);
            if (existing > 1 && kill(existing, 0) == 0) {
                kill(existing, SIGUSR2);
            }
        }
        close(g_lockFd);
        g_lockFd = -1;
        return false;
    }

    char pidBuf[32];
    int len = snprintf(pidBuf, sizeof(pidBuf), "%d\n", (int)getpid());
    if (ftruncate(g_lockFd, 0) == 0) {
        (void)pwrite(g_lockFd, pidBuf, (size_t)len, 0);
    }
    return true;
}

static void setup_signal_sources(void) {
    signal(SIGUSR1, SIG_IGN);
    signal(SIGUSR2, SIG_IGN);
    signal(SIGCHLD, SIG_IGN);
    signal(SIGTERM, SIG_IGN);
    signal(SIGINT, SIG_IGN);

    static dispatch_source_t sigUsr1;
    sigUsr1 = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGUSR1, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(sigUsr1, ^{
        register_configured_hotkey();
    });
    dispatch_resume(sigUsr1);

    static dispatch_source_t sigUsr2;
    sigUsr2 = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGUSR2, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(sigUsr2, ^{
        trigger_capture();
    });
    dispatch_resume(sigUsr2);

    static dispatch_source_t sigChld;
    sigChld = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGCHLD, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(sigChld, ^{
        reap_children();
    });
    dispatch_resume(sigChld);

    static dispatch_source_t sigTerm;
    sigTerm = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(sigTerm, ^{
        if (g_hotKeyRef) UnregisterEventHotKey(g_hotKeyRef);
        _exit(0);
    });
    dispatch_resume(sigTerm);
}

int main(void) {
    if (!acquire_single_instance_or_signal_existing()) {
        return 0;
    }

    resolve_capture_binary();
    setup_signal_sources();

    EventTypeSpec spec = { kEventClassKeyboard, kEventHotKeyPressed };
    InstallEventHandler(GetApplicationEventTarget(), &hotkey_handler, 1, &spec, NULL, NULL);
    register_configured_hotkey();
    install_apple_event_handlers();

    EventRef event = NULL;
    while (ReceiveNextEvent(0, NULL, kEventDurationForever, true, &event) == noErr) {
        SendEventToEventTarget(event, GetEventDispatcherTarget());
        ReleaseEvent(event);
    }

    if (g_hotKeyRef) {
        UnregisterEventHotKey(g_hotKeyRef);
    }
    return 0;
}
