#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN
BOOL LyricsShowBar(NSTouchBar *bar);
void LyricsHideBar(NSTouchBar *bar);
BOOL LyricsControlStripIsExpanded(void);
BOOL LyricsExpandControlStrip(void);
typedef NS_ENUM(NSInteger, LyricsPlayerCommand) {
    LyricsPlayerCommandPrevious, LyricsPlayerCommandTogglePlayback, LyricsPlayerCommandNext, LyricsPlayerCommandLike,
    LyricsPlayerCommandOrder, LyricsPlayerCommandRepeatAll, LyricsPlayerCommandRepeatOne, LyricsPlayerCommandShuffle
};
BOOL LyricsSendPlayerCommand(LyricsPlayerCommand command);
typedef NS_ENUM(NSInteger, LyricsPlayerMenuValue) {
    LyricsPlayerMenuValueUnknown, LyricsPlayerMenuValueOff, LyricsPlayerMenuValueOn
};
typedef struct {
    LyricsPlayerMenuValue playing;
    LyricsPlayerMenuValue liked;
} LyricsPlayerMenuState;
LyricsPlayerMenuState LyricsReadPlayerMenuState(void);
float LyricsReadBrightness(void);
BOOL LyricsSetBrightness(float value);
CGDirectDisplayID LyricsBuiltInScreen(void);
BOOL LyricsCanSwitchBuiltInScreen(void);
BOOL LyricsSetBuiltInScreenEnabled(CGDirectDisplayID display, BOOL enabled);
NSArray<NSNumber *> *LyricsExternalScreens(void);
BOOL LyricsSetExternalScreensEnabled(NSArray<NSNumber *> *displays, BOOL enabled);
float LyricsReadKeyboardBrightness(void);
BOOL LyricsSetKeyboardBrightness(float value);
int LyricsReadKeyboardBacklightAutomatic(void);
BOOL LyricsSetKeyboardBacklightAutomatic(BOOL enabled);
BOOL LyricsKeyboardBacklightIsSuppressed(void);
float LyricsReadVolume(void);
BOOL LyricsSetVolume(float value);
BOOL LyricsPostVolumeKey(BOOL increase);
BOOL LyricsReadMute(BOOL *muted);
BOOL LyricsSetMute(BOOL muted);
NSData * _Nullable LyricsDecodeState(NSData *encrypted);
BOOL LyricsAudioIsPlaying(void);
OSStatus LyricsMusicPermission(BOOL prompt);
NSDictionary<NSString *, id> * _Nullable LyricsReadMusicState(NSString * _Nullable knownTrack);
BOOL LyricsSendMusicCommand(LyricsPlayerCommand command);
BOOL LyricsSetMusicFavorite(BOOL favorited, NSString *trackID);
BOOL LyricsSeekMusic(double position, NSString *trackID);
NS_ASSUME_NONNULL_END
