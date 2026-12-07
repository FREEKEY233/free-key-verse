#import "Support.h"
#import <ApplicationServices/ApplicationServices.h>
#import <CommonCrypto/CommonCryptor.h>
#import <CoreAudio/CoreAudio.h>
#import <AudioToolbox/AudioHardwareService.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/hidsystem/ev_keymap.h>
#import <ScriptingBridge/ScriptingBridge.h>
#import <dlfcn.h>

#if __has_include("NetEaseLocal.h")
#import "NetEaseLocal.h"
#endif

@interface NSTouchBar (LyricsSystemModal)
+ (void)presentSystemModalTouchBar:(NSTouchBar *)bar placement:(NSInteger)placement
           systemTrayItemIdentifier:(nullable NSTouchBarItemIdentifier)identifier;
+ (void)dismissSystemModalTouchBar:(NSTouchBar *)bar;
@end
BOOL LyricsShowBar(NSTouchBar *bar) {
    if (![NSTouchBar respondsToSelector:@selector(presentSystemModalTouchBar:placement:systemTrayItemIdentifier:)] ||
        ![NSTouchBar respondsToSelector:@selector(dismissSystemModalTouchBar:)])
        return NO;
    [NSTouchBar presentSystemModalTouchBar:bar placement:1 systemTrayItemIdentifier:nil];
    return YES;
}

void LyricsHideBar(NSTouchBar *bar) {
    [NSTouchBar dismissSystemModalTouchBar:bar];
}

// Selectors defined in Music.app's scripting dictionary, using Scripting Bridge.
@interface SBApplication (LyricsMusic)
- (OSType)playerState;
- (double)playerPosition;
- (void)setPlayerPosition:(double)position;
- (SBObject *)currentTrack;
- (BOOL)shuffleEnabled;
- (void)setShuffleEnabled:(BOOL)enabled;
- (OSType)songRepeat;
- (void)setSongRepeat:(OSType)mode;
- (void)playpause;
- (void)nextTrack;
- (void)previousTrack;
@end

static NSString * const musicID = @"com.apple.Music";

static NSString *musicTrackText(SBObject *track, AEKeyword property) {
    id value = [[track propertyWithCode:property] get];
    return [value isKindOfClass:NSString.class] ? value : @"";
}

static NSNumber *musicTrackNumber(SBObject *track, AEKeyword property) {
    id value = [[track propertyWithCode:property] get];
    return [value isKindOfClass:NSNumber.class] ? value : @0;
}

static SBApplication *runningMusic(void) {
    // Music calls are serialized on the player's command queue.
    static SBApplication *bridge;
    static pid_t connectedPID;
    NSRunningApplication *running = [NSRunningApplication runningApplicationsWithBundleIdentifier:musicID].firstObject;
    if (!running || running.isTerminated) {
        bridge = nil;
        connectedPID = 0;
        return nil;
    }
    if (!bridge || connectedPID != running.processIdentifier) {
        connectedPID = running.processIdentifier;
        bridge = [SBApplication applicationWithProcessIdentifier:connectedPID];
        bridge.timeout = 60; // Apple event timeout in ticks.
    }
    return bridge;
}

OSStatus LyricsMusicPermission(BOOL prompt) {
    const char *identifier = musicID.UTF8String;
    AEDesc target = {typeNull, NULL};
    OSStatus result = AECreateDesc(typeApplicationBundleID, identifier, (Size)strlen(identifier), &target);
    if (result != noErr) return result;
    result = AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, prompt);
    AEDisposeDesc(&target);
    return result;
}

NSDictionary<NSString *, id> *LyricsReadMusicState(NSString *knownTrack) {
    static NSDictionary<NSString *, id> *metadata;
    SBApplication *music = runningMusic();
    if (!music) return nil;
    OSType state = music.playerState;
    if (state != 'kPSP' && state != 'kPSp') return nil;
    SBObject *track = music.currentTrack;
    NSString *persistentID = musicTrackText(track, 'pPIS');
    BOOL hasID = [persistentID stringByTrimmingCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@"0"]].length > 0;
    if (!hasID || ![persistentID isEqualToString:metadata[@"persistentID"]] || !knownTrack) {
        NSString *title = musicTrackText(track, 'pnam');
        if (!title.length) return nil;
        NSString *artist = musicTrackText(track, 'pArt');
        NSString *album = musicTrackText(track, 'pAlb');
        NSNumber *duration = musicTrackNumber(track, 'pDur');
        // Music can assign a different persistent ID when a catalog track is added to the library.
        NSString *identifier = [NSString stringWithFormat:@"%@\n%@\n%@\n%.1f",
                                title, artist, album, duration.doubleValue];
        metadata = @{@"id": identifier, @"title": title, @"artist": artist, @"album": album,
                     @"persistentID": persistentID, @"duration": duration};
    }
    OSType repeatMode = music.songRepeat;
    NSMutableDictionary *data = [metadata mutableCopy];
    data[@"playing"] = @(state == 'kPSP');
    id favorite = [[track propertyWithCode:'pLov'] get];
    if ([favorite isKindOfClass:NSNumber.class]) data[@"liked"] = favorite;
    data[@"mode"] = music.shuffleEnabled ? @"playRandom" :
        repeatMode == 'kAll' ? @"playCycle" : repeatMode == 'kRp1' ? @"playOneCycle" : @"playOrder";
    if (![metadata[@"id"] isEqualToString:knownTrack]) data[@"lyrics"] = musicTrackText(track, 'pLyr');
    data[@"position"] = @(music.playerPosition);
    return data;
}

BOOL LyricsSendMusicCommand(LyricsPlayerCommand command) {
    SBApplication *music = runningMusic();
    if (!music) return NO;
    switch (command) {
        case LyricsPlayerCommandPrevious: [music previousTrack]; break;
        case LyricsPlayerCommandTogglePlayback: [music playpause]; break;
        case LyricsPlayerCommandNext: [music nextTrack]; break;
        case LyricsPlayerCommandLike: {
            SBObject *track = music.currentTrack;
            if (!track) return NO;
            SBObject *favorite = [track propertyWithCode:'pLov'];
            id value = [favorite get];
            if (![value isKindOfClass:NSNumber.class]) return NO;
            [favorite setTo:@(![value boolValue])];
            return favorite.lastError == nil;
        }
        case LyricsPlayerCommandOrder: music.shuffleEnabled = NO; music.songRepeat = 'kRpO'; break;
        case LyricsPlayerCommandRepeatAll: music.shuffleEnabled = NO; music.songRepeat = 'kAll'; break;
        case LyricsPlayerCommandRepeatOne: music.shuffleEnabled = NO; music.songRepeat = 'kRp1'; break;
        case LyricsPlayerCommandShuffle: music.songRepeat = 'kRpO'; music.shuffleEnabled = YES; break;
    }
    return music.lastError == nil;
}

static SBObject *matchingMusicTrack(SBApplication *music, NSString *trackID) {
    if (!music) return nil;
    SBObject *track = [music.currentTrack get];
    if (![track isKindOfClass:SBObject.class]) return nil;
    NSString *identity = [NSString stringWithFormat:@"%@\n%@\n%@\n%.1f",
                          musicTrackText(track, 'pnam'), musicTrackText(track, 'pArt'),
                          musicTrackText(track, 'pAlb'), musicTrackNumber(track, 'pDur').doubleValue];
    return [identity isEqualToString:trackID] ? track : nil;
}

BOOL LyricsSetMusicFavorite(BOOL favorited, NSString *trackID) {
    SBObject *track = matchingMusicTrack(runningMusic(), trackID);
    if (!track) return NO;
    SBObject *favorite = [track propertyWithCode:'pLov'];
    [favorite setTo:@(favorited)];
    return favorite.lastError == nil;
}

BOOL LyricsSeekMusic(double position, NSString *trackID) {
    SBApplication *music = runningMusic();
    SBObject *track = matchingMusicTrack(music, trackID);
    if (!track || !isfinite(position)) return NO;
    double duration = musicTrackNumber(track, 'pDur').doubleValue;
    if (duration <= 0 || position < 0 || position > duration) return NO;
    music.playerPosition = position;
    return music.lastError == nil;
}

static void *touchBarFramework(void) {
    static void *library;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        library = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_LAZY);
    });
    return library;
}

BOOL LyricsControlStripIsExpanded(void) {
    void *library = touchBarFramework();
    if (!library) return NO;
    bool (*isVisible)(NSInteger) = dlsym(library, "DFRPlacementIsVisible");
    return isVisible && isVisible(4);
}

BOOL LyricsExpandControlStrip(void) {
    void *library = touchBarFramework();
    if (!library) return NO;
    bool (*isVisible)(NSInteger) = dlsym(library, "DFRPlacementIsVisible");
    CGRect (*rectForPlacement)(NSInteger) = dlsym(library, "DFRGetScreenRectForPlacement");
    void (*post)(NSEventType, CGPoint) = dlsym(library, "DFRFoundationPostEventWithMouseActivity");
    if (!isVisible || !rectForPlacement || !post || !isVisible(1) || isVisible(4)) return NO;

    // A customized compact strip can be wider. Its expand button stays at the leading edge.
    CGRect compact = rectForPlacement(1);
    CGRect full = rectForPlacement(4);
    if (CGRectIsEmpty(compact) || CGRectIsEmpty(full) || !CGRectContainsRect(full, compact) ||
        CGRectGetMaxX(compact) != CGRectGetMaxX(full) || CGRectGetHeight(compact) != CGRectGetHeight(full) ||
        CGRectGetWidth(compact) < 46 || CGRectGetWidth(compact) >= CGRectGetWidth(full)) return NO;
    CGPoint arrow = CGPointMake(CGRectGetMinX(compact) + 23, CGRectGetMidY(compact));
    post(NSEventTypeLeftMouseDown, arrow);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        post(NSEventTypeLeftMouseUp, arrow);
    });
    return YES;
}

static id accessibilityValue(AXUIElementRef element, CFStringRef attribute) {
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue(element, attribute, &value) != kAXErrorSuccess) return nil;
    return CFBridgingRelease(value);
}

static NSArray *playerControlItems(NSBundle **bundle) {
    if (!AXIsProcessTrusted()) return nil;
    NSRunningApplication *player = [NSRunningApplication
        runningApplicationsWithBundleIdentifier:@"com.netease.163music"].firstObject;
    if (!player.bundleURL) return nil;
    *bundle = [NSBundle bundleWithURL:player.bundleURL];
    AXUIElementRef application = AXUIElementCreateApplication(player.processIdentifier);
    AXUIElementSetMessagingTimeout(application, 1.0f);
    id menuBar = accessibilityValue(application, kAXMenuBarAttribute);
    CFRelease(application);
    if (!menuBar) return nil;
    for (id item in accessibilityValue((__bridge AXUIElementRef)menuBar, kAXChildrenAttribute)) {
        AXUIElementRef menuItem = (__bridge AXUIElementRef)item;
        NSString *title = accessibilityValue(menuItem, kAXTitleAttribute);
        if (![title isEqualToString:@"控制"] && ![title isEqualToString:@"Control"] &&
            ![title isEqualToString:@"Controls"]) continue;
        for (id menu in accessibilityValue(menuItem, kAXChildrenAttribute)) {
            return accessibilityValue((__bridge AXUIElementRef)menu, kAXChildrenAttribute);
        }
        break;
    }
    return nil;
}

static NSDictionary<NSString *, NSString *> *playerMenuKeys(NSBundle *bundle) {
    static NSBundle *cachedBundle;
    static NSDictionary *cachedKeys;
    NSArray<NSString *> *keys = @[@"Previous", @"Next", @"Play", @"Pause", @"Play/Pause", @"Like", @"Dislike",
                                 @"Repeat", @"Off", @"One", @"All", @"Shuffle"];
    if (cachedKeys && [cachedBundle.bundleURL isEqual:bundle.bundleURL]) return cachedKeys;
    NSMutableDictionary *titles = [NSMutableDictionary dictionary];
    for (NSString *language in bundle.localizations) {
        NSString *path = [bundle pathForResource:language ofType:@"lproj"];
        NSBundle *localized = path ? [NSBundle bundleWithPath:path] : nil;
        for (NSString *key in keys) {
            titles[key] = key;
            NSString *title = [localized localizedStringForKey:key value:key table:nil];
            if (title) titles[title] = key;
        }
    }
    cachedBundle = bundle;
    cachedKeys = [titles copy];
    return cachedKeys;
}

static NSString *playerMenuKey(id entry, NSDictionary *keys) {
    NSString *title = accessibilityValue((__bridge AXUIElementRef)entry, kAXTitleAttribute);
    return title ? keys[title] : nil;
}

BOOL LyricsSendPlayerCommand(LyricsPlayerCommand command) {
    NSBundle *bundle = nil;
    NSArray *items = playerControlItems(&bundle);
    if (!items.count) return NO;
    NSArray<NSString *> *keys;
    NSString *submenu = nil;
    switch (command) {
        case LyricsPlayerCommandPrevious: keys = @[@"Previous"]; break;
        case LyricsPlayerCommandTogglePlayback: keys = @[@"Play", @"Pause", @"Play/Pause"]; break;
        case LyricsPlayerCommandNext: keys = @[@"Next"]; break;
        case LyricsPlayerCommandLike: keys = @[@"Like", @"Dislike"]; break;
        case LyricsPlayerCommandOrder: keys = @[@"Off"]; submenu = @"Repeat"; break;
        case LyricsPlayerCommandRepeatAll: keys = @[@"All"]; submenu = @"Repeat"; break;
        case LyricsPlayerCommandRepeatOne: keys = @[@"One"]; submenu = @"Repeat"; break;
        case LyricsPlayerCommandShuffle: keys = @[@"Shuffle"]; break;
        default: return NO;
    }
    NSDictionary *menuKeys = playerMenuKeys(bundle);
    if (submenu) {
        for (id entry in items) {
            if (![playerMenuKey(entry, menuKeys) isEqualToString:submenu]) continue;
            id menu = [accessibilityValue((__bridge AXUIElementRef)entry, kAXChildrenAttribute) firstObject];
            items = menu ? accessibilityValue((__bridge AXUIElementRef)menu, kAXChildrenAttribute) : nil;
            break;
        }
    }
    for (id entry in items) {
        AXUIElementRef button = (__bridge AXUIElementRef)entry;
        NSString *key = playerMenuKey(entry, menuKeys);
        if (key && [keys containsObject:key] && [accessibilityValue(button, kAXEnabledAttribute) boolValue]) {
            return AXUIElementPerformAction(button, kAXPressAction) == kAXErrorSuccess;
        }
    }
    return NO;
}

LyricsPlayerMenuState LyricsReadPlayerMenuState(void) {
    LyricsPlayerMenuState state = {LyricsPlayerMenuValueUnknown, LyricsPlayerMenuValueUnknown};
    NSBundle *bundle = nil;
    NSArray *items = playerControlItems(&bundle);
    if (!items.count) return state;
    NSDictionary *keys = playerMenuKeys(bundle);
    for (id entry in items) {
        NSString *key = playerMenuKey(entry, keys);
        if ([key isEqualToString:@"Play"]) state.playing = LyricsPlayerMenuValueOff;
        if ([key isEqualToString:@"Pause"]) state.playing = LyricsPlayerMenuValueOn;
        if ([key isEqualToString:@"Like"]) state.liked = LyricsPlayerMenuValueOff;
        if ([key isEqualToString:@"Dislike"]) state.liked = LyricsPlayerMenuValueOn;
        if (state.playing != LyricsPlayerMenuValueUnknown && state.liked != LyricsPlayerMenuValueUnknown) break;
    }
    return state;
}

static CGDirectDisplayID builtInDisplay(void) {
    CGDirectDisplayID displays[16];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(16, displays, &count) != kCGErrorSuccess) return 0;
    for (uint32_t i = 0; i < count; i++) {
        if (CGDisplayIsBuiltin(displays[i])) return displays[i];
    }
    return 0;
}

static void *displayServices(void) {
    static void *library;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        library = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY);
    });
    return library;
}

float LyricsReadBrightness(void) {
    void *library = displayServices();
    CGDirectDisplayID display = builtInDisplay();
    if (!library || !display) return -1;
    int (*get)(CGDirectDisplayID, float *) = dlsym(library, "DisplayServicesGetBrightness");
    float level = -1;
    return get && get(display, &level) == 0 ? level : -1;
}

BOOL LyricsSetBrightness(float value) {
    void *library = displayServices();
    CGDirectDisplayID display = builtInDisplay();
    if (!library || !display) return NO;
    int (*set)(CGDirectDisplayID, float) = dlsym(library, "DisplayServicesSetBrightness");
    return set && set(display, value) == 0;
}

typedef CGError (*ConfigureDisplayEnabled)(CGDisplayConfigRef, CGDirectDisplayID, bool);

static void *screenConfigurationLibrary(void) {
    static void *library;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
    });
    return library;
}

CGDirectDisplayID LyricsBuiltInScreen(void) {
    CGDirectDisplayID online = builtInDisplay();
    if (online) return online;

    void *library = screenConfigurationLibrary();
    if (!library) return 0;
    CGError (*list)(uint32_t, CGDirectDisplayID *, uint32_t *) = dlsym(library, "SLSGetDisplayList");
    CGDirectDisplayID displays[16];
    uint32_t count = 0;
    if (!list || list(16, displays, &count) != kCGErrorSuccess) return 0;
    for (uint32_t i = 0; i < count; i++) {
        if (CGDisplayIsBuiltin(displays[i]) == 1) return displays[i];
    }
    return 0;
}

BOOL LyricsCanSwitchBuiltInScreen(void) {
    void *library = screenConfigurationLibrary();
    return library && dlsym(library, "SLSConfigureDisplayEnabled");
}

static BOOL configureScreens(NSArray<NSNumber *> *displays, BOOL enabled) {
    void *library = screenConfigurationLibrary();
    if (!library) return NO;
    ConfigureDisplayEnabled configure = dlsym(library, "SLSConfigureDisplayEnabled");
    CGDisplayConfigRef config;
    if (!configure || CGBeginDisplayConfiguration(&config) != kCGErrorSuccess) return NO;
    for (NSNumber *display in displays) {
        CGDirectDisplayID identifier = display.unsignedIntValue;
        if (CGDisplayIsOnline(identifier) == (enabled ? 1 : 0)) continue;
        if (configure(config, identifier, enabled) != kCGErrorSuccess) {
            CGCancelDisplayConfiguration(config);
            return NO;
        }
    }
    return CGCompleteDisplayConfiguration(config, kCGConfigureForSession) == kCGErrorSuccess;
}

BOOL LyricsSetBuiltInScreenEnabled(CGDirectDisplayID display, BOOL enabled) {
    if (!display || CGDisplayIsBuiltin(display) != 1) return NO;
    if (CGDisplayIsOnline(display) == (enabled ? 1 : 0)) return YES;
    return configureScreens(@[@(display)], enabled);
}

static BOOL isPhysicalExternalScreen(CGDirectDisplayID display) {
    if (!display || CGDisplayIsBuiltin(display) != 0) return NO;

    typedef CFDictionaryRef (*CreateDisplayInfo)(CGDirectDisplayID);
    static CreateDisplayInfo createInfo;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *library = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY);
        if (library) createInfo = dlsym(library, "CoreDisplay_DisplayCreateInfoDictionary");
    });
    if (!createInfo) return NO;
    NSDictionary *info = CFBridgingRelease(createInfo(display));
    NSNumber *isVirtual = info[@"kCGDisplayIsVirtualDevice"];
    NSNumber *isAirPlay = info[@"kCGDisplayIsAirPlay"];
    return [isVirtual isEqualToNumber:@NO] && !isAirPlay.boolValue;
}

NSArray<NSNumber *> *LyricsExternalScreens(void) {
    CGDirectDisplayID displays[32];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(32, displays, &count) != kCGErrorSuccess) return @[];
    NSMutableArray<NSNumber *> *external = [NSMutableArray array];
    for (uint32_t i = 0; i < count; i++) {
        if (isPhysicalExternalScreen(displays[i])) [external addObject:@(displays[i])];
    }
    return external;
}

BOOL LyricsSetExternalScreensEnabled(NSArray<NSNumber *> *displays, BOOL enabled) {
    if (displays.count == 0) return NO;
    for (NSNumber *display in displays) {
        if (!isPhysicalExternalScreen(display.unsignedIntValue)) return NO;
    }
    return configureScreens(displays, enabled);
}

// CoreBrightness exposes the built-in keyboard independently of display brightness.
@interface NSObject (LyricsKeyboardBacklight)
- (NSArray<NSNumber *> *)copyKeyboardBacklightIDs;
- (BOOL)isKeyboardBuiltIn:(uint64_t)keyboard;
- (float)brightnessForKeyboard:(uint64_t)keyboard;
- (BOOL)setBrightness:(float)value forKeyboard:(uint64_t)keyboard;
- (BOOL)isAutoBrightnessEnabledForKeyboard:(uint64_t)keyboard;
- (BOOL)enableAutoBrightness:(BOOL)enabled forKeyboard:(uint64_t)keyboard;
- (BOOL)isBacklightSuppressedOnKeyboard:(uint64_t)keyboard;
@end

static id keyboardBacklightClient(void) {
    static id client;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (!dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY)) return;
        id candidate = [[NSClassFromString(@"KeyboardBrightnessClient") alloc] init];
        if ([candidate respondsToSelector:@selector(copyKeyboardBacklightIDs)] &&
            [candidate respondsToSelector:@selector(isKeyboardBuiltIn:)] &&
            [candidate respondsToSelector:@selector(brightnessForKeyboard:)] &&
            [candidate respondsToSelector:@selector(setBrightness:forKeyboard:)]) client = candidate;
    });
    return client;
}

static NSNumber *builtInKeyboard(id client) {
    for (NSNumber *keyboard in [client copyKeyboardBacklightIDs]) {
        if ([client isKeyboardBuiltIn:keyboard.unsignedLongLongValue]) return keyboard;
    }
    return nil;
}

float LyricsReadKeyboardBrightness(void) {
    id client = keyboardBacklightClient();
    NSNumber *keyboard = builtInKeyboard(client);
    return keyboard ? [client brightnessForKeyboard:keyboard.unsignedLongLongValue] : -1;
}

BOOL LyricsSetKeyboardBrightness(float value) {
    id client = keyboardBacklightClient();
    NSNumber *keyboard = builtInKeyboard(client);
    return keyboard && [client setBrightness:value forKeyboard:keyboard.unsignedLongLongValue];
}

int LyricsReadKeyboardBacklightAutomatic(void) {
    id client = keyboardBacklightClient();
    NSNumber *keyboard = builtInKeyboard(client);
    if (!keyboard || ![client respondsToSelector:@selector(isAutoBrightnessEnabledForKeyboard:)] ||
        ![client respondsToSelector:@selector(enableAutoBrightness:forKeyboard:)]) return -1;
    return [client isAutoBrightnessEnabledForKeyboard:keyboard.unsignedLongLongValue];
}

BOOL LyricsSetKeyboardBacklightAutomatic(BOOL enabled) {
    id client = keyboardBacklightClient();
    NSNumber *keyboard = builtInKeyboard(client);
    return keyboard && [client respondsToSelector:@selector(enableAutoBrightness:forKeyboard:)] &&
        [client enableAutoBrightness:enabled forKeyboard:keyboard.unsignedLongLongValue];
}

BOOL LyricsKeyboardBacklightIsSuppressed(void) {
    id client = keyboardBacklightClient();
    NSNumber *keyboard = builtInKeyboard(client);
    return keyboard && [client respondsToSelector:@selector(isBacklightSuppressedOnKeyboard:)] &&
        [client isBacklightSuppressedOnKeyboard:keyboard.unsignedLongLongValue];
}

static AudioDeviceID outputDevice(void) {
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, &device))
        return kAudioObjectUnknown;
    return device;
}

static AudioObjectPropertyAddress volumeAddress(AudioDeviceID device) {
    AudioObjectPropertyAddress address = {kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain};
    if (!AudioObjectHasProperty(device, &address)) address.mSelector = kAudioDevicePropertyVolumeScalar;
    return address;
}

float LyricsReadVolume(void) {
    AudioDeviceID device = outputDevice();
    if (device == kAudioObjectUnknown) return -1;
    AudioObjectPropertyAddress address = volumeAddress(device);
    Float32 volume = -1;
    UInt32 size = sizeof(volume);
    return AudioObjectGetPropertyData(device, &address, 0, NULL, &size, &volume) == 0 ? volume : -1;
}

BOOL LyricsSetVolume(float value) {
    AudioDeviceID device = outputDevice();
    if (device == kAudioObjectUnknown) return NO;
    AudioObjectPropertyAddress address = volumeAddress(device);
    return AudioObjectSetPropertyData(device, &address, 0, NULL, sizeof(value), &value) == 0;
}

BOOL LyricsPostVolumeKey(BOOL increase) {
    if (!CGPreflightPostEventAccess()) return NO;
    int key = increase ? NX_KEYTYPE_SOUND_UP : NX_KEYTYPE_SOUND_DOWN;
    NSTimeInterval timestamp = NSProcessInfo.processInfo.systemUptime;
    // A system media key lets macOS change the volume and present its own HUD.
    NSEvent *down = [NSEvent otherEventWithType:NSEventTypeSystemDefined location:NSZeroPoint
        modifierFlags:0xA00 timestamp:timestamp windowNumber:0 context:nil
        subtype:8 data1:(key << 16) | 0xA00 data2:-1];
    NSEvent *up = [NSEvent otherEventWithType:NSEventTypeSystemDefined location:NSZeroPoint
        modifierFlags:0xB00 timestamp:timestamp windowNumber:0 context:nil
        subtype:8 data1:(key << 16) | 0xB00 data2:-1];
    CGEventRef downEvent = down.CGEvent;
    CGEventRef upEvent = up.CGEvent;
    if (!downEvent || !upEvent) return NO;
    CGEventPost(kCGHIDEventTap, downEvent);
    CGEventPost(kCGHIDEventTap, upEvent);
    return YES;
}

BOOL LyricsReadMute(BOOL *muted) {
    AudioDeviceID device = outputDevice();
    if (device == kAudioObjectUnknown) return NO;
    AudioObjectPropertyAddress address = {kAudioDevicePropertyMute,
        kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain};
    UInt32 value = 0, size = sizeof(value);
    if (AudioObjectGetPropertyData(device, &address, 0, NULL, &size, &value)) return NO;
    *muted = value != 0;
    return YES;
}

BOOL LyricsSetMute(BOOL muted) {
    AudioDeviceID device = outputDevice();
    if (device == kAudioObjectUnknown) return NO;
    AudioObjectPropertyAddress address = {kAudioDevicePropertyMute,
        kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain};
    UInt32 value = muted ? 1 : 0;
    return AudioObjectSetPropertyData(device, &address, 0, NULL, sizeof(value), &value) == 0;
}

NSData *LyricsDecodeState(NSData *encrypted) {
#if defined(VERSE_NETEASE_STATE_KEY)
    _Static_assert(sizeof(VERSE_NETEASE_STATE_KEY) == kCCKeySizeAES128 + 1, "NetEase key must be 16 bytes");
    if (!encrypted.length || encrypted.length % kCCBlockSizeAES128 || encrypted.length > 65536) return nil;
    const char key[] = VERSE_NETEASE_STATE_KEY;
    NSMutableData *output = [NSMutableData dataWithLength:encrypted.length + kCCBlockSizeAES128];
    size_t length = 0;
    CCCryptorStatus status = CCCrypt(kCCDecrypt, kCCAlgorithmAES,
        kCCOptionPKCS7Padding | kCCOptionECBMode, key, kCCKeySizeAES128, NULL,
        encrypted.bytes, encrypted.length, output.mutableBytes, output.length, &length);
    if (status != kCCSuccess) return nil;
    output.length = length;
    return output;
#else
    (void)encrypted;
    return nil;
#endif
}

BOOL LyricsAudioIsPlaying(void) {
    AudioObjectPropertyAddress property = {kAudioHardwarePropertyProcessObjectList,
        kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 length = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &property, 0, NULL, &length) ||
        !length || length > 65536) return NO;
    AudioObjectID *objects = malloc(length);
    if (!objects) return NO;
    BOOL playing = NO;
    if (!AudioObjectGetPropertyData(kAudioObjectSystemObject, &property, 0, NULL, &length, objects)) {
        for (UInt32 i = 0; i < length / sizeof(AudioObjectID); i++) {
            AudioObjectPropertyAddress runningProperty = {kAudioProcessPropertyIsRunningOutput,
                kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
            UInt32 running = 0, size = sizeof(running);
            if (AudioObjectGetPropertyData(objects[i], &runningProperty, 0, NULL, &size, &running) ||
                !running) continue;
            AudioObjectPropertyAddress bundleProperty = {kAudioProcessPropertyBundleID,
                kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
            CFStringRef bundle = NULL;
            size = sizeof(bundle);
            if (!AudioObjectGetPropertyData(objects[i], &bundleProperty, 0, NULL, &size, &bundle) && bundle) {
                NSString *name = CFBridgingRelease(bundle);
                if ([name isEqualToString:@"com.netease.163music"] ||
                    [name hasPrefix:@"com.netease.163music."]) { playing = YES; break; }
            }
        }
    }
    free(objects);
    return playing;
}
