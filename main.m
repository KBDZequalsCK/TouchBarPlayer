#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreText/CoreText.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <ImageIO/ImageIO.h>
#import <sys/stat.h>
#import <unistd.h>
#import <fcntl.h>
#import <string.h>
#import <float.h>
#import <signal.h>
#import <errno.h>
#import <stdatomic.h>
#include <zlib.h>

typedef void (^MRNowPlayingInfoBlock)(CFDictionaryRef information);
typedef void (*MRGetNowPlayingInfoFn)(dispatch_queue_t queue, MRNowPlayingInfoBlock block);
typedef void (*MRGetIsPlayingFn)(dispatch_queue_t queue, void (^block)(Boolean playing));
typedef Boolean (*MRSendCommandFn)(int command, NSDictionary *userInfo);

static NSString *const kPlayItem = @"player.play";
static NSString *const kPrevItem = @"player.prevepisode";
static NSString *const kBackItem = @"player.back10";
static NSString *const kForwardItem = @"player.forward10";
static NSString *const kNextItem = @"player.nextepisode";
static NSString *const kSpeedItem = @"player.speed";
static NSString *const kLyricsItem = @"player.lyrics";
static NSString *const kControlStripItem = @"local.touchbarplayer.tray";

static NSString *LogPath(void) {
    static NSString *path;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *directory = [@"~/Library/Logs" stringByExpandingTildeInPath];
        [[NSFileManager defaultManager] createDirectoryAtPath:directory
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        path = [directory stringByAppendingPathComponent:@"TouchBarPlayer.log"];
    });
    return path;
}

// 日志文件常驻打开，避免每行都 fopen/chmod/fclose；stdio 自带跨线程锁
static FILE *LogHandle(void) {
    static FILE *fp;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const char *path = LogPath().fileSystemRepresentation;
        fp = fopen(path, "a");
        if (fp) {
            // 日志里可能有视频标题和页面地址，只允许当前用户读取
            chmod(path, 0600);
        }
    });
    return fp;
}

static void Log(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], message];
    FILE *fp = LogHandle();
    // 含孤立 UTF-16 代理项时 UTF8String 会返回 NULL，fputs(NULL) 直接崩溃；用有损转换兜底
    NSData *bytes = [line dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
    if (!fp || !bytes.length) return;
    fwrite(bytes.bytes, 1, bytes.length, fp);
    fflush(fp);
}

// 系统符号图只在主线程使用；面板每次轮询都会换图标，缓存后不再反复创建
static NSImage *Symbol(NSString *name) {
    static NSMutableDictionary<NSString *, NSImage *> *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ cache = [NSMutableDictionary dictionary]; });
    NSImage *cached = cache[name];
    if (cached) return cached;
    NSImage *image = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil]
        ?: [NSImage imageNamed:@"NSActionTemplate"];
    if (image) cache[name] = image;
    return image;
}

static NSImage *SymbolSized(NSString *name, CGFloat pointSize) {
    static NSMutableDictionary<NSString *, NSImage *> *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ cache = [NSMutableDictionary dictionary]; });
    NSString *key = [NSString stringWithFormat:@"%@|%.1f", name, pointSize];
    NSImage *cached = cache[key];
    if (cached) return cached;
    NSImage *image = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    if (!image) return [NSImage imageNamed:@"NSActionTemplate"];
    NSImageSymbolConfiguration *config = [NSImageSymbolConfiguration configurationWithPointSize:pointSize
                                                                                        weight:NSFontWeightMedium];
    NSImage *sized = [image imageWithSymbolConfiguration:config] ?: image;
    cache[key] = sized;
    return sized;
}

static NSString *TimeText(double seconds) {
    if (!isfinite(seconds) || seconds < 0) seconds = 0;
    int total = (int)seconds;
    int h = total / 3600;
    int m = (total % 3600) / 60;
    int s = total % 60;
    if (h > 0) return [NSString stringWithFormat:@"%d:%02d:%02d", h, m, s];
    return [NSString stringWithFormat:@"%d:%02d", m, s];
}

// 显示器是否真的在休眠：用来兜底系统唤醒通知偶发漏送的情况
static BOOL DisplayIsAsleep(void) {
    return CGDisplayIsAsleep(CGMainDisplayID()) != 0;
}

// 各浏览器的页面 JS 通道：Safari 用 do JavaScript，Chromium 系用 execute javascript
typedef NS_ENUM(NSInteger, BrowserJSDialect) {
    BrowserJSDialectNone = 0,
    BrowserJSDialectSafari,
    BrowserJSDialectChromium,
};

static NSDictionary<NSString *, NSDictionary *> *BrowserCatalog(void) {
    static NSDictionary *catalog;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        catalog = @{
            @"com.apple.Safari": @{@"name": @"Safari", @"dialect": @(BrowserJSDialectSafari)},
            @"com.apple.SafariTechnologyPreview": @{@"name": @"Safari Technology Preview", @"dialect": @(BrowserJSDialectSafari)},
            @"com.google.Chrome": @{@"name": @"Google Chrome", @"dialect": @(BrowserJSDialectChromium)},
            @"com.google.Chrome.beta": @{@"name": @"Google Chrome Beta", @"dialect": @(BrowserJSDialectChromium)},
            @"com.google.Chrome.dev": @{@"name": @"Google Chrome Dev", @"dialect": @(BrowserJSDialectChromium)},
            @"com.google.Chrome.canary": @{@"name": @"Google Chrome Canary", @"dialect": @(BrowserJSDialectChromium)},
            @"com.microsoft.edgemac": @{@"name": @"Microsoft Edge", @"dialect": @(BrowserJSDialectChromium)},
            @"com.microsoft.edgemac.Beta": @{@"name": @"Microsoft Edge Beta", @"dialect": @(BrowserJSDialectChromium)},
            @"com.microsoft.edgemac.Dev": @{@"name": @"Microsoft Edge Dev", @"dialect": @(BrowserJSDialectChromium)},
            @"com.microsoft.edgemac.Canary": @{@"name": @"Microsoft Edge Canary", @"dialect": @(BrowserJSDialectChromium)},
            @"com.brave.Browser": @{@"name": @"Brave Browser", @"dialect": @(BrowserJSDialectChromium)},
            @"com.vivaldi.Vivaldi": @{@"name": @"Vivaldi", @"dialect": @(BrowserJSDialectChromium)},
            @"org.chromium.Chromium": @{@"name": @"Chromium", @"dialect": @(BrowserJSDialectChromium)},
            @"company.thebrowser.Browser": @{@"name": @"Arc", @"dialect": @(BrowserJSDialectChromium)},
            @"org.mozilla.firefox": @{@"name": @"Firefox", @"dialect": @(BrowserJSDialectNone)},
            @"org.mozilla.firefoxdeveloperedition": @{@"name": @"Firefox Developer Edition", @"dialect": @(BrowserJSDialectNone)},
            @"org.mozilla.nightly": @{@"name": @"Firefox Nightly", @"dialect": @(BrowserJSDialectNone)},
            @"com.operasoftware.Opera": @{@"name": @"Opera", @"dialect": @(BrowserJSDialectNone)},
            @"com.operasoftware.OperaGX": @{@"name": @"Opera GX", @"dialect": @(BrowserJSDialectNone)},
        };
    });
    return catalog;
}

static NSDictionary *BrowserInfo(NSString *bundleID) {
    return bundleID.length ? BrowserCatalog()[bundleID] : nil;
}

static BrowserJSDialect BrowserDialectFor(NSString *bundleID) {
    return (BrowserJSDialect)[BrowserInfo(bundleID)[@"dialect"] integerValue];
}

// Now Playing 来源：私有接口只在运行时查找，接口缺失时退回旧的“前台浏览器”逻辑
typedef void (*MRGetNowPlayingClientFn)(dispatch_queue_t, void (^)(id client));
typedef CFStringRef (*MRClientStringFn)(id client);

static void *MediaRemoteFrameworkHandle(void) {
    static void *handle;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote",
                        RTLD_LAZY | RTLD_LOCAL);
    });
    return handle;
}

static void *MediaRemoteSymbol(const char *name) {
    void *symbol = dlsym(RTLD_DEFAULT, name);
    if (!symbol) symbol = dlsym(MediaRemoteFrameworkHandle(), name);
    return symbol;
}

// 全部私有接口都在运行时解析：即使系统升级后框架缺失或改名，
// 应用仍能启动，只是失去对应的媒体功能。
static Boolean SendMediaCommand(int command, NSDictionary *userInfo) {
    MRSendCommandFn function = (MRSendCommandFn)MediaRemoteSymbol("MRMediaRemoteSendCommand");
    if (!function) return false;
    return function(command, userInfo);
}

static MRGetNowPlayingInfoFn NowPlayingInfoFunction(void) {
    return (MRGetNowPlayingInfoFn)MediaRemoteSymbol("MRMediaRemoteGetNowPlayingInfo");
}

// 系统维护的播放/暂停状态：部分播放器（如百度网盘）暂停后不刷新 Now Playing 快照，
// 快照里的倍速会一直停在暂停前的值，只有这个接口能反映真实状态
static MRGetIsPlayingFn NowPlayingIsPlayingFunction(void) {
    return (MRGetIsPlayingFn)MediaRemoteSymbol("MRMediaRemoteGetNowPlayingApplicationIsPlaying");
}

static NSString *PlaybackPositionOptionKey(void) {
    CFStringRef *symbol = (CFStringRef *)MediaRemoteSymbol("kMRMediaRemoteOptionPlaybackPosition");
    return symbol ? (__bridge NSString *)(*symbol) : @"kMRMediaRemoteOptionPlaybackPosition";
}

// Now Playing 变更通知：注册后由系统在指定队列回调，取代每秒拉取完整信息
typedef void (*MRRegisterNotificationsFn)(dispatch_queue_t);
typedef void (*MRUnregisterNotificationsFn)(void);

static NSString *MediaRemoteNotificationName(const char *name) {
    CFStringRef *symbol = (CFStringRef *)MediaRemoteSymbol(name);
    return symbol ? (__bridge NSString *)(*symbol) : nil;
}

static NSString *MRClientStringProperty(id client, const char *symbolName) {
    if (!client) return nil;
    MRClientStringFn function = (MRClientStringFn)MediaRemoteSymbol(symbolName);
    if (!function) return nil;
    CFStringRef value = function(client);
    if (!value) return nil;
    return [NSString stringWithString:(__bridge NSString *)value];
}

// DFRFoundation：把图标常驻到右侧 Control Strip，以及给系统模态条加关闭箱。
// 都是私有接口，运行时查找，缺失时静默退回原来的行为。
typedef void (*DFRSetControlStripPresenceFn)(CFStringRef identifier, BOOL present);
typedef void (*DFRSystemModalCloseBoxFn)(BOOL shows);

static void *DFRFoundationHandle(void) {
    static void *handle;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        handle = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation",
                        RTLD_LAZY | RTLD_LOCAL);
    });
    return handle;
}

static void *DFRSymbol(const char *name) {
    void *symbol = dlsym(RTLD_DEFAULT, name);
    if (!symbol) symbol = dlsym(DFRFoundationHandle(), name);
    return symbol;
}

static void SetControlStripPresence(NSString *identifier, BOOL present) {
    if (!identifier.length) return;
    DFRSetControlStripPresenceFn function =
        (DFRSetControlStripPresenceFn)DFRSymbol("DFRElementSetControlStripPresenceForIdentifier");
    if (function) function((__bridge CFStringRef)identifier, present);
}

static void ShowSystemModalCloseBox(BOOL shows) {
    DFRSystemModalCloseBoxFn function =
        (DFRSystemModalCloseBoxFn)DFRSymbol("DFRSystemModalShowsCloseBoxWhenFrontMost");
    if (function) function(shows);
}

// 固定按钮尺寸，扩大触摸区域，减少误触
static void SizeButton(NSButton *button, CGFloat width) {
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button.widthAnchor constraintEqualToConstant:width].active = YES;
    [button.heightAnchor constraintEqualToConstant:30].active = YES;
}

// 在页面中挑选最可能是"正在播放"的 video（含同源 iframe）的 JS 片段
static NSString *PickerScannerJS(void) {
    // 视口可见性权重最高：抖音 feed 上下预加载的 video 尺寸可能与主 video 相同但在视口外，
    // 不能让视口外正在播放/预加载的 video 压过用户当前正在看的主 video
    return @"function pick(){var best=null,bs=-1,seen=[];"
            "function consider(v){try{var r=v.getBoundingClientRect();var w=r.width||v.clientWidth||0,h=r.height||v.clientHeight||0;if(w<=0||h<=0)return;"
            "var win=(v.ownerDocument&&v.ownerDocument.defaultView)||window;var ww=win.innerWidth||1,wh=win.innerHeight||1;"
            "var ix=Math.max(0,Math.min(r.right,ww)-Math.max(r.left,0)),iy=Math.max(0,Math.min(r.bottom,wh)-Math.max(r.top,0));"
            "var vis=(w*h>0)?(ix*iy)/(w*h):0;"
            "var s=vis*200+(!v.paused&&!v.ended?100:0)+(v.readyState>2?20:0)+Math.min(w*h/10000,20);"
            "if(s>bs){bs=s;best=v;}}catch(e){}}"
            "function scan(d,depth){if(!d||depth>6)return;"
            "for(var k=0;k<seen.length;k++){if(seen[k]===d)return;}"
            "seen.push(d);"
            "try{var vs=d.querySelectorAll('video');for(var i=0;i<vs.length;i++)consider(vs[i]);"
            "var fs=d.querySelectorAll('iframe');for(var j=0;j<fs.length;j++){try{var cd=fs[j].contentDocument;if(cd)scan(cd,depth+1);}catch(e){}}}catch(e){}}"
            "scan(document,0);return best;}";
}

// 页面标题兜底：系统 Now Playing 元数据没有标题时（不少网页视频不上报），
// 依次取媒体会话标题、og:title、常见视频标题元素、网页标题
static NSString *PageTitleJS(void) {
    return @"function pageTitle(){var t='';"
            "try{var m=navigator.mediaSession&&navigator.mediaSession.metadata;"
            "if(m&&m.title)t=String(m.title);}catch(e){}"
            "if(!t){try{var og=document.querySelector('meta[property=\"og:title\"]');"
            "if(og&&og.content)t=String(og.content);}catch(e){}}"
            "if(!t){try{var h=document.querySelector('h1.video-title, h1[class*=\"video-title\"]');"
            "if(h&&h.textContent)t=String(h.textContent);}catch(e){}}"
            "if(!t){try{t=String(document.title||'');}catch(e){}}"
            "return (t||'').trim();}";
}

// B 站多 P / 合集的“视频选集”列表里，当前播放的那一集标题。
// 系统 Now Playing 标题常常是整个合集名，只有这个分集标题才是真实歌名。
// 兼容老版 .list-box 和新版 .video-pod / .video-episode-card 两套结构。
static NSString *PagePartTitleJS(void) {
    return @"function partTitle(){"
            "function txt(el){if(!el)return '';var s=String(el.textContent||'').trim();return s.replace(/\\|/g,' ');}"
            "try{var t=txt(document.querySelector("
            "'.video-pod__list .video-pod__item.active .title-txt,"
            ".video-pod__list .video-pod__item.active .title,"
            ".video-pod__item--active .title-txt,.video-pod__item--active .title,"
            ".video-pod__item.active .title-txt,.video-pod__item.active .title'));"
            "if(t)return t;}catch(e){}"
            "try{var mark=document.querySelector('.video-episode-card__info--playing');"
            "if(mark){var card=mark.closest('.video-episode-card')||mark.parentElement;"
            "var t=txt(card&&card.querySelector('.video-episode-card__title,.title-txt,.title'));"
            "if(t)return t;}}catch(e){}"
            "try{var t=txt(document.querySelector('.list-box li.active .title,.list-box li.on .title'));"
            "if(t)return t;}catch(e){}"
            "try{var t=txt(document.querySelector('.list-box li.active a,.list-box li.on a'));"
            "if(t)return t;}catch(e){}"
            "try{var s=window.__INITIAL_STATE__,vd=s&&s.videoData,ps=vd&&vd.pages;"
            "if(ps&&ps.length>1){var idx=0;"
            "var m=location.search.match(/[?&]p=(\\d+)/);"
            "if(m)idx=parseInt(m[1],10)-1;"
            "else if(typeof s.p==='number'&&s.p>0)idx=s.p-1;"
            "var pg=ps[idx]||ps[0];if(pg&&pg.part)return String(pg.part).replace(/\\|/g,' ');}}catch(e){}"
            "return '';}";
}

// 在页面中挑选最可能是"正在播放"的 video（含同源 iframe），返回 "倍速|播放状态|站点|页面标题"
static NSString *PickerJS(NSString *action) {
    return [NSString stringWithFormat:
        @"(function(){%@%@var v=pick();if(!v)return 'none';try{%@}catch(e){return 'none';}"
         "return String(v.playbackRate)+'|'+(v.paused?'paused':'playing')+'|'+location.host+'|'+pageTitle();})()",
        PickerScannerJS(), PageTitleJS(), action];
}

// 标签页匹配探查：返回 "状态|媒体标题"，状态为 playing / started / idle / none。
// 媒体标题取 navigator.mediaSession.metadata.title（B 站合集等场景与标签标题不同）
static NSString *FocusScanJS(void) {
    return [NSString stringWithFormat:
        @"(function(){%@"
         "var state='none',media='';"
         "try{var m=navigator.mediaSession&&navigator.mediaSession.metadata;"
         "if(m&&m.title)media=String(m.title);}catch(e){}"
         "try{var v=pick();if(v){"
         "if(!v.paused)state='playing';"
         "else if(isFinite(v.currentTime)&&v.currentTime>0.5&&isFinite(v.duration)&&v.duration>1"
         "&&v.clientWidth>=320&&v.clientHeight>=180)state='started';"
         "else state='idle';}}catch(e){}"
         "return state+'|'+media;})()",
        PickerScannerJS()];
}

// 封面判重：只采样长度和首尾字节，避免每秒哈希整块数据
static NSUInteger ArtworkFingerprint(NSData *data) {
    NSUInteger length = data.length;
    if (!length) return 0;
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger sample = MIN(length, (NSUInteger)64);
    NSUInteger hash = length;
    for (NSUInteger i = 0; i < sample; i++) {
        hash = (hash * 16777619u) ^ bytes[i];
        hash = (hash * 16777619u) ^ bytes[length - 1 - i];
    }
    return hash;
}

// Now Playing 会话快照：同一场会话（包括冻结的僵尸会话）每次轮询完全一致；
// 换集、暂停、seek、重新播放都会让快照变化，据此区分“同一场僵尸会话”和真实的新会话。
// 网页媒体可能没有标题：只要有标识或时长就生成键，避免无标题会话无法参与僵尸清理。
static NSString *NowPlayingSessionKey(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]] || !dict.count) return nil;
    NSString *title = [dict[@"kMRMediaRemoteNowPlayingInfoTitle"] isKindOfClass:[NSString class]]
        ? dict[@"kMRMediaRemoteNowPlayingInfoTitle"] : nil;
    double duration = [dict[@"kMRMediaRemoteNowPlayingInfoDuration"] doubleValue];
    NSString *uid = [dict[@"kMRMediaRemoteNowPlayingInfoUniqueIdentifier"] isKindOfClass:[NSString class]]
        ? dict[@"kMRMediaRemoteNowPlayingInfoUniqueIdentifier"] : @"";
    NSString *cid = [dict[@"kMRMediaRemoteNowPlayingInfoContentItemIdentifier"] isKindOfClass:[NSString class]]
        ? dict[@"kMRMediaRemoteNowPlayingInfoContentItemIdentifier"] : @"";
    if (!title.length && !uid.length && !cid.length && duration <= 0) return nil;
    return [NSString stringWithFormat:@"%@|%@|%@|%.3f|%.3f|%.6f|%@",
            title ?: @"", uid, cid, duration,
            [dict[@"kMRMediaRemoteNowPlayingInfoElapsedTime"] doubleValue],
            [dict[@"kMRMediaRemoteNowPlayingInfoPlaybackRate"] doubleValue],
            dict[@"kMRMediaRemoteNowPlayingInfoTimestamp"] ?: @""];
}

static NSString *NowPlayingMediaKey(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]] || !dict.count) return nil;
    NSString *title = [dict[@"kMRMediaRemoteNowPlayingInfoTitle"] isKindOfClass:[NSString class]]
        ? dict[@"kMRMediaRemoteNowPlayingInfoTitle"] : nil;
    double duration = [dict[@"kMRMediaRemoteNowPlayingInfoDuration"] doubleValue];
    NSString *uid = [dict[@"kMRMediaRemoteNowPlayingInfoUniqueIdentifier"] isKindOfClass:[NSString class]]
        ? dict[@"kMRMediaRemoteNowPlayingInfoUniqueIdentifier"] : @"";
    NSString *cid = [dict[@"kMRMediaRemoteNowPlayingInfoContentItemIdentifier"] isKindOfClass:[NSString class]]
        ? dict[@"kMRMediaRemoteNowPlayingInfoContentItemIdentifier"] : @"";
    if (!title.length && !uid.length && !cid.length && duration <= 0) return nil;
    NSString *artist = [dict[@"kMRMediaRemoteNowPlayingInfoArtist"] isKindOfClass:[NSString class]]
        ? dict[@"kMRMediaRemoteNowPlayingInfoArtist"] : nil;
    return [NSString stringWithFormat:@"%@|%@|%@|%.3f|%@",
            title ?: @"", uid, cid, duration, artist ?: @""];
}

// 面板只显示 64×64（2x 屏幕需要 128px），缩到 160px 足够清晰：
// 解码成本和常驻位图内存都只有原来的四成左右
static NSImage *ThumbnailImageFromData(NSData *data, CGFloat maxPixelSize) {
    if (!data.length || maxPixelSize <= 0) return nil;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return nil;
    NSDictionary *options = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(maxPixelSize),
    };
    CGImageRef thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    CFRelease(source);
    if (!thumbnail) return nil;
    NSImage *image = [[NSImage alloc] initWithCGImage:thumbnail
                                                 size:NSMakeSize(CGImageGetWidth(thumbnail),
                                                                 CGImageGetHeight(thumbnail))];
    CGImageRelease(thumbnail);
    return image;
}

// 封面兜底下载和歌词接口共用临时会话：不落盘、不带 Cookie，避免留下浏览痕迹
static NSURLSession *NetworkSession(void) {
    static NSURLSession *session;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.timeoutIntervalForRequest = 15.0;
        config.timeoutIntervalForResource = 30.0;
        config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        session = [NSURLSession sessionWithConfiguration:config];
    });
    return session;
}

// 歌词下载专用会话：边下边限长（超 2MB 立即取消），6 路并发后台回调避免慢源解析阻塞其他源
static const NSUInteger kLyricsMaxResponseBytes = 2 * 1024 * 1024;

// 每个歌词查找任务共享的原子标志：后台回调写、汇总 finish 读，不跨线程碰 self 的可变状态
@interface LyricsLookupState : NSObject
@property (atomic, assign) BOOL hadNetworkError;
@end
@implementation LyricsLookupState
@end

@interface LyricsTaskContext : NSObject
@property (nonatomic, strong) NSMutableData *data;
@property (nonatomic, weak) NSURLSessionTask *task;
@property (nonatomic, copy) void (^finish)(NSData *data, NSInteger status, NSError *error, BOOL tooLarge);
@end
@implementation LyricsTaskContext
@end

@interface LyricsSessionDelegate : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, LyricsTaskContext *> *contexts;
@end

@implementation LyricsSessionDelegate

- (instancetype)init {
    self = [super init];
    if (self) _contexts = [NSMutableDictionary dictionary];
    return self;
}

- (void)registerContext:(LyricsTaskContext *)context {
    @synchronized (self) {
        self.contexts[@(context.task.taskIdentifier)] = context;
    }
}

- (void)finishTask:(NSURLSessionTask *)task error:(NSError *)error tooLarge:(BOOL)tooLarge {
    LyricsTaskContext *context = nil;
    @synchronized (self) {
        context = self.contexts[@(task.taskIdentifier)];
        if (context) [self.contexts removeObjectForKey:@(task.taskIdentifier)];
    }
    if (!context || !context.finish) return;
    NSInteger status = [task.response isKindOfClass:[NSHTTPURLResponse class]]
        ? ((NSHTTPURLResponse *)task.response).statusCode : 0;
    void (^finish)(NSData *, NSInteger, NSError *, BOOL) = context.finish;
    context.finish = nil;
    NSData *data = context.data;
    context.data = nil;
    finish(data, status, error, tooLarge);
}

- (void)URLSession:(NSURLSession *)session
              dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveResponse:(NSURLResponse *)response
     completionHandler:(void (^)(NSURLSessionResponseDisposition disposition))completionHandler {
    if (response.expectedContentLength != NSURLResponseUnknownLength &&
        response.expectedContentLength > (int64_t)kLyricsMaxResponseBytes) {
        [self finishTask:dataTask error:nil tooLarge:YES];
        [dataTask cancel];
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    BOOL exceeded = NO;
    @synchronized (self) {
        LyricsTaskContext *context = self.contexts[@(dataTask.taskIdentifier)];
        if (!context) return;
        [context.data appendData:data];
        exceeded = context.data.length > kLyricsMaxResponseBytes;
    }
    if (exceeded) {
        [self finishTask:dataTask error:nil tooLarge:YES];
        [dataTask cancel];
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    [self finishTask:task error:error tooLarge:NO];
}

- (void)cancelAllTasks {
    NSArray<NSURLSessionTask *> *tasks = nil;
    @synchronized (self) {
        NSMutableArray<NSURLSessionTask *> *list = [NSMutableArray array];
        for (LyricsTaskContext *context in self.contexts.allValues) {
            if (context.task) [list addObject:context.task];
        }
        tasks = list;
    }
    // cancel 在锁外执行；NSURLSession 随后会在 didCompleteWithError 里清理 context 并释放回调块
    for (NSURLSessionTask *task in tasks) [task cancel];
}

@end

static LyricsSessionDelegate *LyricsSessionDelegateInstance(void) {
    static LyricsSessionDelegate *delegate;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        delegate = [[LyricsSessionDelegate alloc] init];
    });
    return delegate;
}

static NSURLSession *LyricsSession(void) {
    static NSURLSession *session;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.timeoutIntervalForRequest = 12.0;
        config.timeoutIntervalForResource = 30.0;
        config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        NSOperationQueue *queue = [[NSOperationQueue alloc] init];
        queue.maxConcurrentOperationCount = 6;
        session = [NSURLSession sessionWithConfiguration:config
                                                 delegate:LyricsSessionDelegateInstance()
                                             delegateQueue:queue];
    });
    return session;
}

static void LyricsSessionCancelAllTasks(void) {
    [LyricsSessionDelegateInstance() cancelAllTasks];
}

// 倍速循环动作；skipPaused 用于全标签页模式，先跳过暂停视频，避免改到别的标签
static NSString *SpeedCycleAction(BOOL skipPaused) {
    return [NSString stringWithFormat:
        @"%@var rates=[0.5,0.75,1,1.25,1.5,2],cur=v.playbackRate,idx=2;"
         "for(var i=0;i<rates.length;i++){"
         "if(Math.abs(rates[i]-cur)<0.01){idx=(i+1)%%rates.length;break;}}"
         "v.playbackRate=rates[idx];",
        skipPaused ? @"if(v.paused)return String(v.playbackRate)+'|paused|'+location.host;" : @""];
}

// 菜单里的倍速直选；skipPaused 语义同上
static NSString *SpeedSetAction(double rate, BOOL skipPaused) {
    return [NSString stringWithFormat:
        @"%@v.playbackRate=%g;",
        skipPaused ? @"if(v.paused)return String(v.playbackRate)+'|paused|'+location.host;" : @"",
        rate];
}

// 从页面取封面：优先 video.poster，其次 og:image；
// 返回 "来源 origin|图片地址"，来源用于下载时带正确的 Referer
static NSString *ArtworkJS(void) {
    return [NSString stringWithFormat:
        @"(function(){%@"
         "var v=pick();"
         "try{if(v&&v.poster)return location.origin+'|'+new URL(v.poster,location.href).href;}catch(e){}"
         "var m=document.querySelector('meta[property=\"og:image\"]');"
         "try{if(m&&m.content)return location.origin+'|'+new URL(m.content,location.href).href;}catch(e){}"
         "return '';})()",
        PickerScannerJS()];
}

// 读取当前视频的真实倍速、播放状态和播放位置快照，返回
// "倍速|playing/paused|站点|currentTime|Date.now()|页面标题|当前分集标题"。
// currentTime 和浏览器时间戳成对返回，主线程可以按真实流逝时间把位置补到“现在”
static NSString *PageStateJS(void) {
    // 字段：rate|playing|host|currentTime|duration|epochMs|pageTitle|partTitle（duration 用于核对系统快照绑定的 video）
    return [NSString stringWithFormat:
        @"(function(){%@%@%@var v=pick();if(!v)return 'none';"
         "return String(v.playbackRate)+'|'+(v.paused?'paused':'playing')+'|'+location.host+'|'"
         "+String(isFinite(v.currentTime)?v.currentTime:0)+'|'+String(isFinite(v.duration)?v.duration:0)+'|'"
         "+String(Date.now())+'|'+pageTitle()+'|'+partTitle();})()",
        PickerScannerJS(), PageTitleJS(), PagePartTitleJS()];
}

// 只在“属于当前 Now Playing 会话”的标签页里执行只读探测 JS，绝不激活窗口/切换标签。
// 归属顺序：1) 标签标题匹配；2) 系统原始时长匹配的 video（或唯一在播标签）；都没有则返回 "tab_closed"
static NSString *SessionTabScript(NSString *appName, BrowserJSDialect dialect,
                                  NSString *title, double targetDuration, NSString *actionJS) {
    NSString *safeTitle = [[[[title ?: @"" stringByReplacingOccurrencesOfString:@"\r" withString:@" "]
        stringByReplacingOccurrencesOfString:@"\n" withString:@" "]
        stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
        stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];

    NSString *durJS = [NSString stringWithFormat:
        @"(function(){var td=%.4f,m=false,u=false,p=false,any=false;"
         "var vs=document.querySelectorAll('video');"
         "for(var i=0;i<vs.length;i++){any=true;var d=vs[i].duration;"
         "if(td>0&&isFinite(d)&&Math.abs(d-td)<2.0)m=true;if(!isFinite(d))u=true;"
         "if(!vs[i].paused&&!vs[i].ended)p=true;}"
         "var au=document.querySelectorAll('audio');"
         "for(var j=0;j<au.length;j++){any=true;if(!au[j].paused)p=true;}"
         "if(m&&p)return 'M2P';if(m)return 'M2';if(u)return 'U';if(p)return 'P';if(any)return 'M';return 'N';})()",
        targetDuration];
    NSString *safeDur = [[[durJS stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
        stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""] copy];
    NSString *safeAction = [[[[actionJS ?: @"" stringByReplacingOccurrencesOfString:@"\r" withString:@" "]
        stringByReplacingOccurrencesOfString:@"\n" withString:@" "]
        stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
        stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];

    NSString *titleExpr = dialect == BrowserJSDialectSafari ? @"name of tab idx of w" : @"title of tab idx of w";
    NSString *durCall = dialect == BrowserJSDialectSafari
        ? @"do JavaScript durJS in tab idx of window id wid"
        : @"execute tab idx of window id wid javascript durJS";
    NSString *actionCall = dialect == BrowserJSDialectSafari
        ? @"do JavaScript actionJS in tab targetTab of window id targetWid"
        : @"execute tab targetTab of window id targetWid javascript actionJS";

    return [NSString stringWithFormat:
        @"set targetTitle to \"%@\"\n"
         "set durJS to \"%@\"\n"
         "set actionJS to \"%@\"\n"
         "tell application \"%@\"\n"
         "  with timeout of 12 seconds\n"
         "    set bestScore to 0\n"
         "    set targetWid to 0\n"
         "    set targetTab to 0\n"
         "    repeat with w in windows\n"
         "      set wid to id of w\n"
         "      try\n"
         "        repeat with idx from 1 to (count of tabs of w)\n"
         "          set tt to \"\"\n"
         "          try\n"
         "            set tt to (%@)\n"
         "          end try\n"
         "          set sc to 0\n"
         "          if targetTitle is not \"\" then\n"
         "            if tt is targetTitle then\n"
         "              set sc to 1000\n"
         "            else if tt contains targetTitle then\n"
         "              set sc to 500 + (length of targetTitle)\n"
         "            else if tt is not \"\" and (length of tt) >= 4 and targetTitle contains tt then\n"
         "              set sc to 100 + (length of tt)\n"
         "            end if\n"
         "          end if\n"
         "          if sc > bestScore then\n"
         "            set bestScore to sc\n"
         "            set targetWid to wid\n"
         "            set targetTab to idx\n"
         "          end if\n"
         "        end repeat\n"
         "      end try\n"
         "    end repeat\n"
         "    if targetTab is 0 then\n"
         "      set candScore to 0\n"
         "      repeat with w in windows\n"
         "        set wid to id of w\n"
         "        try\n"
         "          repeat with idx from 1 to (count of tabs of w)\n"
         "            set tabURL to \"\"\n"
         "            try\n"
         "              set tabURL to (URL of tab idx of w)\n"
         "            end try\n"
         "            if tabURL starts with \"http\" then\n"
         "              set r to \"N\"\n"
         "              try\n"
         "                with timeout of 1 second\n"
         "                  set r to (%@)\n"
         "                end timeout\n"
         "              end try\n"
         "              set sc2 to 0\n"
         "              if r is \"M2P\" then\n"
         "                set sc2 to 300\n"
         "              else if r is \"M2\" then\n"
         "                set sc2 to 250\n"
         "              else if r is \"U\" then\n"
         "                set sc2 to 150\n"
         "              else if r is \"P\" then\n"
         "                set sc2 to 120\n"
         "              end if\n"
         "              if sc2 > candScore then\n"
         "                set candScore to sc2\n"
         "                set targetWid to wid\n"
         "                set targetTab to idx\n"
         "              end if\n"
         "              if candScore >= 300 then exit repeat\n"
         "            end if\n"
         "          end repeat\n"
         "        end try\n"
         "        if candScore >= 300 then exit repeat\n"
         "      end repeat\n"
         "    end if\n"
         "    if targetTab is 0 then return \"tab_closed\"\n"
         "    try\n"
         "      with timeout of 4 seconds\n"
         "        return (%@)\n"
         "      end timeout\n"
         "    on error\n"
         "      return \"probe_error\"\n"
         "    end try\n"
         "  end timeout\n"
         "end tell",
        safeTitle, safeDur, safeAction, appName, titleExpr, durCall, actionCall];
}

// 站点自带选择器 + aria-label/文本兜底的“下一集/上一集”
static NSString *EpisodeJS(BOOL forward) {
    // 站点自带选择器：B 站、ArtPlayer（Vidhub）、XGPlayer（抖音）、YouTube、Netflix、Plyr 等
    NSString *siteSelectors = forward
        ? @"['.bpx-player-ctrl-next','.bilibili-player-video-btn-next','.player-next-btn',"
           "'.art-control-next','.xgplayer-playswitch-next','.ytp-next-button',"
           "'[data-uia=\"next-episode-seek\"]','[data-uia=\"control-next\"]',"
           "'[data-plyr=\"next\"]','.jw-icon-next','.vjs-next-button',"
           "'[data-qa-id=\"next-episode-button\"]']"
        : @"['.bpx-player-ctrl-prev','.bilibili-player-video-btn-prev','.player-prev-btn',"
           "'.art-control-prev','.xgplayer-playswitch-prev','.ytp-prev-button',"
           "'[data-uia=\"control-prev\"]','[data-plyr=\"previous\"]',"
           "'.jw-icon-prev','.vjs-prev-button']";
    // 通用兜底：按 aria-label / title / 文本找“下一集 / 上一集 / Next Episode”
    NSString *exactWords = forward ? @"['next','next up']" : @"['prev','previous']";
    NSString *phraseWords = forward
        ? @"['next episode','next video','next part','play next','next in playlist',"
           "'下一集','下集','下一期','下一话','下一話','下一节','下一節','下个视频','下個影片',"
           "'次のエピソード','次の動画','다음 에피소드','다음 동영상']"
        : @"['previous episode','prev episode','previous video','previous part',"
           "'上一集','上集','上一期','上一话','上一話','上一节','上一節','上个视频','上個影片',"
           "'前のエピソード','前の動画','이전 에피소드','이전 동영상']";

    return [NSString stringWithFormat:
        @"(function(){var sels=%@;var exact=%@;var phrases=%@;"
         "var docs=[document];try{var fs=document.querySelectorAll('iframe');"
         "for(var j=0;j<fs.length;j++){try{if(fs[j].contentDocument)docs.push(fs[j].contentDocument);}catch(e){}}}catch(e){}"
         "function disabled(el){var cls=(typeof el.className==='string'?el.className:'');"
         "return /disabled/.test(cls)||el.getAttribute('aria-disabled')==='true';}"
         "function visible(el,win){var r=el.getBoundingClientRect();if(r.width<=0||r.height<=0)return null;"
         "var cx=r.x+r.width/2,cy=r.y+r.height/2;"
         "if(cy<0||cy>win.innerHeight||cx<0||cx>win.innerWidth)return null;return r;}"
         "function inPlayer(el,doc,win){var v=mainVideo(doc);if(!v)return false;"
         "var pe=closestPlayer(el,doc),pv=closestPlayer(v,doc);"
         "if(pe&&pv&&pe===pv)return true;"
         "var vr=v.getBoundingClientRect(),r=el.getBoundingClientRect();"
         "if(r.width>0&&r.height>0&&r.width<vr.width*0.6&&vr.width>40"
         "&&Math.abs((r.top+r.height/2)-vr.bottom)<100"
         "&&r.left>=vr.left-40&&r.right<=vr.right+40)return true;"
         "try{if(doc.fullscreenElement&&doc.fullscreenElement.contains(el))return true;}catch(e){}return false;}"
         "function mainVideo(doc){var best=null,area=0;"
         "try{var vs=doc.querySelectorAll('video');for(var i=0;i<vs.length;i++){"
         "var r=vs[i].getBoundingClientRect(),a=r.width*r.height;"
         "if(r.width>0&&r.height>0&&a>area){area=a;best=vs[i];}}}catch(e){}return best;}"
         "function playerish(node){"
         "var s=((node.id||'')+' '+(typeof node.className==='string'?node.className:'')).toLowerCase();"
         "return /(player|video|media|watch|fullscreen|bpx|dplayer|artplayer|art-video|plyr|xgplayer|jwplayer|vjs)/.test(s);}"
         "function closestPlayer(node,doc){var n=node,d=0;"
         "while(n&&n!==doc.body&&d<12){if(playerish(n)){"
         "try{if(n.querySelector&&n.querySelector('video'))return n;}catch(e){}}"
         "n=n.parentElement;d++;}return null;}"
         "function matches(label){for(var i=0;i<exact.length;i++){if(label===exact[i])return true;}"
         "for(var j=0;j<phrases.length;j++){if(label.indexOf(phrases[j])>=0)return true;}return false;}"
         "var best=null,bestScore=0;"
         "for(var k=0;k<docs.length;k++){var doc=docs[k],win=doc.defaultView||window;"
         "for(var i=0;i<sels.length;i++){var list;"
         "try{list=doc.querySelectorAll(sels[i]);}catch(e){continue;}"
         "for(var m=0;m<list.length;m++){var el=list[m];"
         "if(disabled(el))continue;"
         "var r=visible(el,win);if(!r)continue;"
         "var score=r.width*r.height+(inPlayer(el,doc,win)?10000000:0);"
         "if(score>bestScore){bestScore=score;best=el;}}}}"
         "if(!best){for(var k2=0;k2<docs.length;k2++){var doc2=docs[k2],win2=doc2.defaultView||window;"
         "if(!mainVideo(doc2))continue;"
         "var cands=doc2.querySelectorAll('[aria-label],[title],button,[role=button],a');"
         "for(var n2=0;n2<cands.length;n2++){var el2=cands[n2];"
         "var tag=(el2.tagName||'').toLowerCase(),role=el2.getAttribute('role')||'';"
         "if(tag!=='button'&&tag!=='a'&&role!=='button'&&role!=='menuitem')continue;"
         "if(disabled(el2))continue;var rr=visible(el2,win2);if(!rr)continue;"
         "if(!inPlayer(el2,doc2,win2))continue;"
         "var raw=el2.getAttribute('aria-label')||el2.getAttribute('title')||el2.textContent||'';"
         "var label=raw.replace(/\\s+/g,' ').trim().toLowerCase();"
         "if(!label||label.length>64)continue;if(!matches(label))continue;"
         "var sc=rr.width*rr.height+20000000;"
         "if(sc>bestScore){bestScore=sc;best=el2;}}}}"
         "if(best){best.click();return 'clicked';}"
         "return 'none';})()",
        siteSelectors, exactWords, phraseWords];
}

// 自绘细进度条：外观接近系统「正在播放」，支持拖拽；直播时显示 LIVE 药丸
@interface ProgressBarView : NSView
@property (nonatomic, assign) double progress;
@property (nonatomic, assign) BOOL dragging;
@property (nonatomic, assign) BOOL live;
@property (nonatomic, copy) void (^onDrag)(double ratio);
@property (nonatomic, copy) void (^onSeek)(double ratio);
@end

@implementation ProgressBarView

- (void)setLive:(BOOL)live {
    if (_live == live) return;
    _live = live;
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    if (self.live) {
        NSString *text = @"LIVE";
        NSDictionary *attributes = @{
            NSFontAttributeName: [NSFont systemFontOfSize:10 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName: [NSColor secondaryLabelColor],
        };
        NSSize size = [text sizeWithAttributes:attributes];
        CGFloat pillWidth = size.width + 16;
        CGFloat pillHeight = 14;
        NSRect pill = NSMakeRect((self.bounds.size.width - pillWidth) / 2,
                                 (self.bounds.size.height - pillHeight) / 2,
                                 pillWidth, pillHeight);
        NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:pill
                                                             xRadius:pillHeight / 2
                                                             yRadius:pillHeight / 2];
        [[[NSColor labelColor] colorWithAlphaComponent:0.12] setFill];
        [path fill];
        [text drawAtPoint:NSMakePoint(NSMidX(pill) - size.width / 2, NSMidY(pill) - size.height / 2)
           withAttributes:attributes];
        return;
    }

    CGFloat height = 7.0;
    NSRect track = NSMakeRect(0, (self.bounds.size.height - height) / 2, self.bounds.size.width, height);
    NSBezierPath *trackPath = [NSBezierPath bezierPathWithRoundedRect:track xRadius:height / 2 yRadius:height / 2];
    [[[NSColor labelColor] colorWithAlphaComponent:0.3] setFill];
    [trackPath fill];

    CGFloat ratio = MAX(0, MIN(1, self.progress));
    CGFloat width = track.size.width * ratio;
    if (width > 0) {
        NSRect fillRect = NSMakeRect(0, track.origin.y, MAX(width, height), height);
        NSBezierPath *fillPath = [NSBezierPath bezierPathWithRoundedRect:fillRect xRadius:height / 2 yRadius:height / 2];
        [[NSColor labelColor] setFill];
        [fillPath fill];
    }
}

- (void)mouseDown:(NSEvent *)event {
    if (self.live) return;
    self.dragging = YES;
    [self updateWithEvent:event];
}

- (void)mouseDragged:(NSEvent *)event {
    if (self.live) return;
    [self updateWithEvent:event];
}

- (void)mouseUp:(NSEvent *)event {
    if (self.live) return;
    [self updateWithEvent:event];
    self.dragging = NO;
    if (self.onSeek) self.onSeek(self.progress);
}

- (void)updateWithEvent:(NSEvent *)event {
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    double ratio = self.bounds.size.width > 0 ? point.x / self.bounds.size.width : 0;
    self.progress = MAX(0, MIN(1, ratio));
    [self setNeedsDisplay:YES];
    if (self.onDrag) self.onDrag(self.progress);
}

@end

#pragma mark - Lyrics

// 参考 LyricsX 的做法：LRCLIB / 网易云等多源查找 + 按标题、歌手、时长打分，
// 解析 LRC 后按播放位置做卡拉OK式高亮；有逐词标签时跟随逐词时间。
@interface LyricsLine : NSObject
@property (nonatomic, assign) double time;
@property (nonatomic, copy) NSString *text;
// 该行自己的演唱时长（秒）；逐词源会带这个值，普通 LRC 为 0
@property (nonatomic, assign) double duration;
// 作词/作曲/制作等非歌词行：保留时间轴但不出现在歌词位
@property (nonatomic, assign) BOOL disabled;
// 增强型 LRC / 逐词源的词尾时间（相对行首，秒）与对应字符位置；没有逐词数据时为 nil
@property (nonatomic, copy) NSArray<NSNumber *> *wordTimes;
@property (nonatomic, copy) NSArray<NSNumber *> *wordIndices;
@end

@implementation LyricsLine
@end

static NSRegularExpression *LyricsTagRegex(void) {
    static NSRegularExpression *regex;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        regex = [NSRegularExpression regularExpressionWithPattern:@"\\[(\\d{1,3}):(\\d{1,2})(?:[\\.:](\\d{1,3}))?\\]"
                                                          options:0 error:nil];
    });
    return regex;
}

static NSRegularExpression *LyricsWordTagRegex(void) {
    static NSRegularExpression *regex;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 增强型 LRC 的逐字时间戳 <mm:ss.xx>，解析成逐词时间后从文本里去掉
        regex = [NSRegularExpression regularExpressionWithPattern:@"<(\\d{1,3}):(\\d{1,2})(?:[\\.:](\\d{1,3}))?>"
                                                          options:0 error:nil];
    });
    return regex;
}

// [mm:ss] / <mm:ss.xx> 等时间标签换算成秒
static double LyricsTagSeconds(NSString *source, NSTextCheckingResult *match) {
    NSString *minutes = [source substringWithRange:[match rangeAtIndex:1]];
    NSString *seconds = [source substringWithRange:[match rangeAtIndex:2]];
    NSRange fractionRange = [match numberOfRanges] > 3 ? [match rangeAtIndex:3] : NSMakeRange(NSNotFound, 0);
    double fraction = 0;
    if (fractionRange.location != NSNotFound) {
        NSString *digits = [source substringWithRange:fractionRange];
        double scale = 1.0;
        for (NSUInteger i = 0; i < digits.length; i++) scale *= 10.0;
        fraction = digits.doubleValue / scale;
    }
    return minutes.doubleValue * 60.0 + seconds.doubleValue + fraction;
}

static NSRegularExpression *LyricsOffsetRegex(void) {
    static NSRegularExpression *regex;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        regex = [NSRegularExpression regularExpressionWithPattern:@"^\\s*\\[offset:\\s*([+-]?\\d+)\\s*\\]"
                                                          options:NSRegularExpressionCaseInsensitive error:nil];
    });
    return regex;
}

// 默认把繁体歌词转成简体：LRCLIB 的华语歌词大量来自繁体条目
static BOOL LyricsSimplifyEnabled(void) {
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:@"LyricsSimplify"];
    return value == nil ? YES : [value boolValue];
}

static NSString *LyricsSimplifiedText(NSString *text) {
    if (!text.length) return text;
    NSMutableString *mutable = [text mutableCopy];
    BOOL changed = CFStringTransform((__bridge CFMutableStringRef)mutable, NULL,
                                     CFSTR("Traditional-Simplified"), false);
    return changed ? [mutable copy] : text;
}

// 没有逐词数据时给整行估一个演唱时长：中文按字、英文按词，避免把间奏也算进这一句
static double LyricsEstimatedLineDuration(NSString *text) {
    if (!text.length) return 0;
    NSUInteger cjk = 0;
    NSUInteger latinChars = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if ((c >= 0x2E80 && c <= 0x9FFF) || (c >= 0xF900 && c <= 0xFAFF)) {
            cjk++;
        } else if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) {
            latinChars++;
        }
    }
    double duration = 0.6 + 0.24 * (double)cjk + 0.07 * (double)latinChars;
    return MAX(1.0, MIN(9.0, duration));
}

// 作词/作曲/制作/混音等制作信息不是歌词：保留在时间轴上但不显示
static BOOL LyricsLineLooksLikeCredit(NSString *text) {
    NSString *trimmed = [(text ?: @"") stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!trimmed.length) return NO;
    static NSArray<NSString *> *chineseKeys;
    static NSArray<NSString *> *englishKeys;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 长词排在短词前面，避免「制作人」被「制作」抢先匹配后漏判分隔符
        chineseKeys = @[@"制作人", @"录音室", @"錄音室", @"录音师", @"錄音師", @"混音师", @"混音師",
                        @"母带工程师", @"母帶工程師", @"录音工程师", @"錄音工程師",
                        @"制作助理", @"製作助理", @"制作统筹", @"製作統籌",
                        @"和声编写", @"和聲編寫", @"合声编写", @"合聲編寫", @"弦乐编写", @"弦樂編寫",
                        @"人声编辑", @"人聲編輯", @"出品人", @"发行人", @"發行人", @"封面设计", @"封面設計",
                        @"作词", @"作詞", @"作曲", @"编曲", @"編曲", @"监制", @"監製",
                        @"混音", @"母带", @"母帶", @"录音", @"錄音", @"和声", @"和聲", @"合声", @"合聲",
                        @"编唱", @"編唱", @"监唱", @"監唱", @"配唱", @"人声", @"人聲",
                        @"演唱", @"原唱", @"出品", @"发行", @"發行", @"统筹", @"統籌",
                        @"企划", @"企劃", @"策划", @"策劃", @"封面", @"设计", @"設計",
                        @"校对", @"校對", @"翻译", @"翻譯", @"词曲", @"詞曲",
                        @"吉他", @"贝斯", @"貝斯", @"鼓", @"弦乐", @"弦樂",
                        @"制作", @"製作", @"词", @"詞", @"曲"];
        englishKeys = @[@"lyrics video", @"lyrics", @"lyric", @"music video",
                        @"composer", @"composed", @"arranger", @"arranged",
                        @"producer", @"produced", @"mixing", @"mixed", @"mastering", @"mastered",
                        @"recording", @"recorded", @"writer", @"written", @"vocals", @"vocal",
                        @"guitar", @"bass", @"drums", @"strings", @"publisher", @"label",
                        @"music", @"op", @"sp"];
    });
    NSCharacterSet *spaces = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    static NSCharacterSet *separators;
    static dispatch_once_t separatorToken;
    dispatch_once(&separatorToken, ^{
        separators = [NSCharacterSet characterSetWithCharactersInString:@":：·-—–"];
    });
    NSString *lower = trimmed.lowercaseString;
    for (NSString *key in chineseKeys) {
        if (![trimmed hasPrefix:key]) continue;
        if (trimmed.length == key.length) return YES;
        unichar next = [trimmed characterAtIndex:key.length];
        if ([spaces characterIsMember:next] || [separators characterIsMember:next]) {
            return YES;
        }
    }
    for (NSString *key in englishKeys) {
        if (![lower hasPrefix:key]) continue;
        if (lower.length == key.length) return YES;
        NSString *rest = [lower substringFromIndex:key.length];
        NSString *restTrimmed = [rest stringByTrimmingCharactersInSet:spaces];
        if ([restTrimmed hasPrefix:@":"] || [restTrimmed hasPrefix:@"："] ||
            [restTrimmed hasPrefix:@"by"] || [restTrimmed hasPrefix:@"at"] ||
            [restTrimmed hasPrefix:@"&"]) {
            return YES;
        }
        if ([rest containsString:@":"] || [rest containsString:@"："]) return YES;
    }
    // 「混音录音室 : X」「录音助理：X」这类前缀不完全是关键词，但冒号左边仍能看出是制作信息
    NSUInteger scanLength = MIN(trimmed.length, (NSUInteger)24);
    NSRange scan = NSMakeRange(0, scanLength);
    NSRange colon = [trimmed rangeOfString:@"：" options:0 range:scan];
    if (colon.location == NSNotFound) colon = [trimmed rangeOfString:@":" options:0 range:scan];
    if (colon.location != NSNotFound) {
        NSString *left = [trimmed substringToIndex:colon.location];
        for (NSString *key in chineseKeys) {
            // 单字「曲」「词」只认行首，避免「曲终人散：…」这类正文被误判
            if (key.length >= 2 && [left containsString:key]) return YES;
        }
    }
    return NO;
}

// 只有省略号/破折号/分隔符的行在 LRC 里通常表示间奏，按空行处理
static BOOL LyricsTextIsOnlyDecoration(NSString *text) {
    if (!text.length) return NO;
    static NSCharacterSet *allowed;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        allowed = [NSCharacterSet characterSetWithCharactersInString:@"…⋯.-—–·•~～、,，。.．:：/／|｜♪♫ 　\t"];
    });
    for (NSUInteger i = 0; i < text.length; i++) {
        if (![allowed characterIsMember:[text characterAtIndex:i]]) return NO;
    }
    return YES;
}

// 由逐词片段的「字符结束位置 + 相对时间」构造一行；自动去掉首尾空白并修正下标
static LyricsLine *LyricsLineFromSegments(NSString *rawText,
                                          NSArray<NSNumber *> *segmentEnds,
                                          NSArray<NSNumber *> *segmentTimes,
                                          double position,
                                          double duration) {
    NSString *source = rawText ?: @"";
    NSCharacterSet *spaces = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSUInteger lead = 0;
    while (lead < source.length && [spaces characterIsMember:[source characterAtIndex:lead]]) lead++;
    NSUInteger trail = source.length;
    while (trail > lead && [spaces characterIsMember:[source characterAtIndex:trail - 1]]) trail--;
    NSString *text = [source substringWithRange:NSMakeRange(lead, trail - lead)];
    if (LyricsTextIsOnlyDecoration(text)) text = @"";

    LyricsLine *entry = [[LyricsLine alloc] init];
    entry.time = position;
    entry.duration = duration > 0 && isfinite(duration) ? duration : 0;
    entry.text = text;
    if (!text.length) return entry;
    entry.disabled = LyricsLineLooksLikeCredit(text);

    if (segmentEnds.count >= 2 && segmentEnds.count == segmentTimes.count) {
        NSMutableArray<NSNumber *> *times = [NSMutableArray arrayWithCapacity:segmentEnds.count];
        NSMutableArray<NSNumber *> *indices = [NSMutableArray arrayWithCapacity:segmentEnds.count];
        double previous = 0;
        double limit = entry.duration > 0 ? entry.duration : CGFLOAT_MAX;
        for (NSUInteger i = 0; i < segmentEnds.count; i++) {
            NSInteger index = (NSInteger)segmentEnds[i].unsignedIntegerValue - (NSInteger)lead;
            index = MAX(0, MIN((NSInteger)text.length, index));
            double time = segmentTimes[i].doubleValue;
            if (!isfinite(time)) continue;
            time = MIN(MAX(time, previous), limit);
            previous = time;
            [indices addObject:@((NSUInteger)index)];
            [times addObject:@(MAX(0.0, time))];
        }
        if (times.count >= 2) {
            entry.wordTimes = times;
            entry.wordIndices = indices;
        }
    }
    return entry;
}

// QRC 解密结果是一段 XML，真正歌词在 LyricContent 属性里，且换行等被转义
static NSString *LyricsUnescapeXMLText(NSString *text) {
    if (!text.length) return text;
    NSMutableString *result = [text mutableCopy];
    NSArray<NSArray<NSString *> *> *pairs = @[
        @[@"&#10;", @"\n"], @[@"&#13;", @"\r"], @[@"&#32;", @" "], @[@"&#39;", @"'"],
        @[@"&#40;", @"("], @[@"&#41;", @")"], @[@"&#45;", @"-"], @[@"&#46;", @"."],
        @[@"&#58;", @":"], @[@"&#64;", @"@"], @[@"&#95;", @"_"], @[@"&#124;", @"|"],
        @[@"&quot;", @"\""], @[@"&apos;", @"'"], @[@"&lt;", @"<"], @[@"&gt;", @">"],
        @[@"&amp;", @"&"],
    ];
    for (NSArray<NSString *> *pair in pairs) {
        [result replaceOccurrencesOfString:pair[0] withString:pair[1]
                                   options:0 range:NSMakeRange(0, result.length)];
    }
    return result;
}

// QRC / YRC / KRC 的行头都是 [起始毫秒,时长毫秒]
static NSArray<NSTextCheckingResult *> *LyricsWordLineHeaders(NSString *content) {
    static NSRegularExpression *regex;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        regex = [NSRegularExpression regularExpressionWithPattern:@"\\[(\\d+),(\\d+)\\]" options:0 error:nil];
    });
    return [regex matchesInString:content options:0 range:NSMakeRange(0, content.length)];
}

// 同一时刻可能有空行/制作信息/正文：让正文排在最后，二分查找选中的就是正文
static NSArray<LyricsLine *> *LyricsSortedLines(NSMutableArray<LyricsLine *> *lines) {
    [lines sortUsingComparator:^NSComparisonResult(LyricsLine *a, LyricsLine *b) {
        if (a.time < b.time) return NSOrderedAscending;
        if (a.time > b.time) return NSOrderedDescending;
        BOOL aActive = !a.disabled && a.text.length > 0;
        BOOL bActive = !b.disabled && b.text.length > 0;
        if (aActive != bActive) return aActive ? NSOrderedDescending : NSOrderedAscending;
        return NSOrderedSame;
    }];
    return lines;
}

static BOOL LyricsLineDisplayable(LyricsLine *line) {
    return line && !line.disabled && line.text.length > 0;
}

static NSInteger LyricsPreviousDisplayableIndex(NSArray<LyricsLine *> *lines, NSInteger index) {
    NSInteger start = MIN(index, (NSInteger)lines.count - 1);
    for (NSInteger i = start; i >= 0; i--) {
        if (LyricsLineDisplayable(lines[i])) return i;
    }
    return -1;
}

static NSInteger LyricsNextDisplayableIndex(NSArray<LyricsLine *> *lines, NSInteger index) {
    for (NSInteger i = MAX(index, 0); i < (NSInteger)lines.count; i++) {
        if (LyricsLineDisplayable(lines[i])) return i;
    }
    return -1;
}

// 下一个会改变界面状态的行：空行也算，制作信息不算
static NSInteger LyricsNextActiveIndex(NSArray<LyricsLine *> *lines, NSInteger index) {
    for (NSInteger i = MAX(index, 0); i < (NSInteger)lines.count; i++) {
        if (!lines[i].disabled) return i;
    }
    return -1;
}

// 制作信息行的当前歌词要往回找；中途遇到空行说明已经进入间奏，不能再往回越
static NSInteger LyricsCurrentIndexByWalkingBack(NSArray<LyricsLine *> *lines, NSInteger index) {
    for (NSInteger i = index; i >= 0; i--) {
        LyricsLine *line = lines[i];
        if (line.disabled) continue;
        if (!line.text.length) return -1;
        return i;
    }
    return -1;
}

// 解析 LRC：支持一行多个时间标签、[offset] 校准、逐字标签；返回按时间排序的行
static NSArray<LyricsLine *> *ParseSyncedLyrics(NSString *content) {
    if (!content.length) return nil;
    if ([content hasPrefix:@"\uFEFF"]) content = [content substringFromIndex:1];
    NSMutableArray<LyricsLine *> *lines = [NSMutableArray array];
    __block double offset = 0;
    BOOL simplify = LyricsSimplifyEnabled();
    [content enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
        (void)stop;
        // 先转换再解析，保证逐词标签的字符位置和显示文本一致
        if (simplify) line = LyricsSimplifiedText(line);
        NSRange whole = NSMakeRange(0, line.length);
        NSTextCheckingResult *offsetMatch = [LyricsOffsetRegex() firstMatchInString:line options:0 range:whole];
        if (offsetMatch) {
            offset = [[line substringWithRange:[offsetMatch rangeAtIndex:1]] doubleValue] / 1000.0;
            return;
        }
        NSArray<NSTextCheckingResult *> *tags = [LyricsTagRegex() matchesInString:line options:0 range:whole];
        if (!tags.count) return;

        NSString *withoutLineTags = [LyricsTagRegex() stringByReplacingMatchesInString:line options:0
                                                                                range:whole withTemplate:@""];
        // 一行多个时间标签通常是副歌复用；逐词标签只属于第一次出现，不复用
        NSArray<NSTextCheckingResult *> *wordTags = tags.count == 1
            ? [LyricsWordTagRegex() matchesInString:withoutLineTags options:0
                                              range:NSMakeRange(0, withoutLineTags.length)]
            : @[];
        NSMutableArray<NSNumber *> *wordTimesAbs = [NSMutableArray array];
        NSMutableArray<NSNumber *> *wordIndices = [NSMutableArray array];
        NSMutableString *text = [NSMutableString string];
        if (wordTags.count) {
            NSUInteger cursor = 0;
            BOOL trimmedLeading = NO;
            for (NSTextCheckingResult *wordTag in wordTags) {
                NSString *segment = [withoutLineTags substringWithRange:NSMakeRange(cursor, wordTag.range.location - cursor)];
                if (!trimmedLeading) {
                    segment = [segment stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                    trimmedLeading = YES;
                }
                [text appendString:segment];
                [wordIndices addObject:@(text.length)];
                [wordTimesAbs addObject:@(LyricsTagSeconds(withoutLineTags, wordTag))];
                cursor = NSMaxRange(wordTag.range);
            }
            [text appendString:[withoutLineTags substringFromIndex:cursor]];
        } else {
            [text appendString:[LyricsWordTagRegex() stringByReplacingMatchesInString:withoutLineTags options:0
                                                                               range:NSMakeRange(0, withoutLineTags.length)
                                                                        withTemplate:@""]];
        }
        NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (LyricsTextIsOnlyDecoration(trimmed)) trimmed = @"";

        for (NSTextCheckingResult *tag in tags) {
            LyricsLine *entry = [[LyricsLine alloc] init];
            entry.time = LyricsTagSeconds(line, tag);
            entry.text = trimmed;
            if (trimmed.length) entry.disabled = LyricsLineLooksLikeCredit(trimmed);
            if (trimmed.length && wordTimesAbs.count >= 2) {
                NSMutableArray<NSNumber *> *relative = [NSMutableArray arrayWithCapacity:wordTimesAbs.count];
                NSMutableArray<NSNumber *> *indices = [NSMutableArray arrayWithCapacity:wordIndices.count];
                for (NSUInteger i = 0; i < wordTimesAbs.count; i++) {
                    NSUInteger index = MIN(wordIndices[i].unsignedIntegerValue, trimmed.length);
                    [indices addObject:@(index)];
                    [relative addObject:@(MAX(0.0, wordTimesAbs[i].doubleValue - entry.time))];
                }
                entry.wordTimes = relative;
                entry.wordIndices = indices;
                double last = relative.lastObject.doubleValue;
                if (last > 0) entry.duration = last + 0.3;
            }
            [lines addObject:entry];
        }
    }];
    if (!lines.count) return nil;
    if (offset != 0) {
        for (LyricsLine *line in lines) line.time += offset;
    }
    return LyricsSortedLines(lines);
}

// 逐词格式（网易云 YRC / 酷狗 KRC / QQ QRC）通用解析：
// 行头 [起始毫秒,时长毫秒]，行内标签带「词尾时间」和词尾前的文本。
// tagBeforeText：YRC/KRC 的标签在词前，QRC 的标签在词后。
// absoluteTagStart：YRC/QRC 的词起始是绝对毫秒，KRC 是相对行首。
// accumulateTagDuration：网易云 klyric 的标签是 (0,词长)，需要逐词累加。
static NSArray<LyricsLine *> *LyricsParseWordTimedContent(NSString *content,
                                                          NSString *tagPattern,
                                                          BOOL tagBeforeText,
                                                          BOOL absoluteTagStart,
                                                          BOOL accumulateTagDuration) {
    if (!content.length) return nil;
    if ([content hasPrefix:@"\uFEFF"]) content = [content substringFromIndex:1];
    // 一次解析只读一次开关，避免重复访问 NSUserDefaults
    BOOL simplify = LyricsSimplifyEnabled();
    if (simplify) content = LyricsSimplifiedText(content);
    NSArray<NSTextCheckingResult *> *headers = LyricsWordLineHeaders(content);
    if (!headers.count) return nil;
    NSRegularExpression *tagRegex = [NSRegularExpression regularExpressionWithPattern:tagPattern
                                                                             options:0 error:nil];
    if (!tagRegex) return nil;
    NSMutableArray<LyricsLine *> *lines = [NSMutableArray array];
    for (NSUInteger h = 0; h < headers.count; h++) {
        NSTextCheckingResult *header = headers[h];
        double lineStart = [[content substringWithRange:[header rangeAtIndex:1]] doubleValue] / 1000.0;
        double lineDuration = [[content substringWithRange:[header rangeAtIndex:2]] doubleValue] / 1000.0;
        NSUInteger bodyStart = NSMaxRange(header.range);
        NSUInteger bodyEnd = h + 1 < headers.count ? headers[h + 1].range.location : content.length;
        if (bodyEnd < bodyStart) continue;
        NSString *body = [content substringWithRange:NSMakeRange(bodyStart, bodyEnd - bodyStart)];
        NSArray<NSTextCheckingResult *> *tags = [tagRegex matchesInString:body options:0
                                                                   range:NSMakeRange(0, body.length)];
        NSMutableString *raw = [NSMutableString string];
        NSMutableArray<NSNumber *> *ends = [NSMutableArray array];
        NSMutableArray<NSNumber *> *times = [NSMutableArray array];

        if (!tags.count) {
            [raw appendString:body];
        } else if (tagBeforeText) {
            // 标签前的遗留文本（通常是空行/缩进）先算进正文，保持下标一致
            if (tags.firstObject.range.location > 0) {
                [raw appendString:[body substringToIndex:tags.firstObject.range.location]];
            }
            double accumulated = 0;
            for (NSUInteger i = 0; i < tags.count; i++) {
                NSTextCheckingResult *tag = tags[i];
                NSUInteger start = NSMaxRange(tag.range);
                NSUInteger end = i + 1 < tags.count ? tags[i + 1].range.location : body.length;
                if (end > start) [raw appendString:[body substringWithRange:NSMakeRange(start, end - start)]];
                double tagStart = [[body substringWithRange:[tag rangeAtIndex:1]] doubleValue] / 1000.0;
                double tagDuration = [[body substringWithRange:[tag rangeAtIndex:2]] doubleValue] / 1000.0;
                double relativeEnd;
                if (accumulateTagDuration) {
                    accumulated += tagDuration;
                    relativeEnd = accumulated;
                } else if (absoluteTagStart) {
                    relativeEnd = tagStart - lineStart + tagDuration;
                } else {
                    relativeEnd = tagStart + tagDuration;
                }
                [ends addObject:@(raw.length)];
                [times addObject:@(MAX(0.0, relativeEnd))];
            }
        } else {
            // QRC：文本在前、标签在后；标签时间是这段文本的结束时间
            NSUInteger cursor = 0;
            for (NSTextCheckingResult *tag in tags) {
                if (tag.range.location >= cursor) {
                    [raw appendString:[body substringWithRange:NSMakeRange(cursor, tag.range.location - cursor)]];
                }
                double tagStart = [[body substringWithRange:[tag rangeAtIndex:1]] doubleValue] / 1000.0;
                double tagDuration = [[body substringWithRange:[tag rangeAtIndex:2]] doubleValue] / 1000.0;
                [ends addObject:@(raw.length)];
                [times addObject:@(MAX(0.0, tagStart - lineStart + tagDuration))];
                cursor = NSMaxRange(tag.range);
            }
            if (cursor < body.length) {
                [raw appendString:[body substringFromIndex:cursor]];
                [ends addObject:@(raw.length)];
                [times addObject:@(MAX(0.0, lineDuration))];
            }
        }

        LyricsLine *line = LyricsLineFromSegments(raw, ends, times, lineStart, lineDuration);
        if (line) [lines addObject:line];
    }
    return lines.count ? LyricsSortedLines(lines) : nil;
}

static NSArray<LyricsLine *> *ParseNetEaseYRC(NSString *content) {
    return LyricsParseWordTimedContent(content, @"\\((\\d+),(\\d+),0\\)", YES, YES, NO);
}

static NSArray<LyricsLine *> *ParseNetEaseKLYRIC(NSString *content) {
    return LyricsParseWordTimedContent(content, @"\\((\\d+),(\\d+)\\)", YES, NO, YES);
}

static NSArray<LyricsLine *> *ParseKugouKRCContent(NSString *content) {
    return LyricsParseWordTimedContent(content, @"<(\\d+),(\\d+),0>", YES, NO, NO);
}

static NSArray<LyricsLine *> *ParseQQQRCContent(NSString *content) {
    return LyricsParseWordTimedContent(content, @"\\((\\d+),(\\d+)\\)", NO, YES, NO);
}

// QRC 解出来是带 XML 外壳的文本，歌词在 LyricContent 属性里
static NSString *LyricsQRCContentFromXML(NSString *xml) {
    if (!xml.length) return nil;
    NSString *content = xml;
    NSRange marker = [xml rangeOfString:@"LyricContent=\""];
    if (marker.location != NSNotFound) {
        NSUInteger start = NSMaxRange(marker);
        NSRange closing = [xml rangeOfString:@"\"" options:0
                                       range:NSMakeRange(start, xml.length - start)];
        if (closing.location != NSNotFound) {
            content = [xml substringWithRange:NSMakeRange(start, closing.location - start)];
        }
    }
    content = LyricsUnescapeXMLText(content);
    if ([content hasPrefix:@"\uFEFF"]) content = [content substringFromIndex:1];
    return content;
}

static BOOL LyricsLinesHaveWordTiming(NSArray<LyricsLine *> *lines) {
    for (LyricsLine *line in lines) {
        if (line.wordTimes.count >= 2) return YES;
    }
    return NO;
}

static BOOL LyricsLinesHaveDisplayableText(NSArray<LyricsLine *> *lines) {
    for (LyricsLine *line in lines) {
        if (LyricsLineDisplayable(line)) return YES;
    }
    return NO;
}

#pragma mark - QQ QRC decryption

// QQ QRC 用的是一套非标准 3DES（6 字节轮密钥），和 CommonCrypto 的 DES 不兼容。
// 下面是经过验证的最小实现，只服务于 QRC 解密。
static const uint8_t kQDESBox1[64] = {
    0x0e, 0x04, 0x0d, 0x01, 0x02, 0x0f, 0x0b, 0x08, 0x03, 0x0a, 0x06, 0x0c, 0x05, 0x09, 0x00, 0x07,
    0x00, 0x0f, 0x07, 0x04, 0x0e, 0x02, 0x0d, 0x01, 0x0a, 0x06, 0x0c, 0x0b, 0x09, 0x05, 0x03, 0x08,
    0x04, 0x01, 0x0e, 0x08, 0x0d, 0x06, 0x02, 0x0b, 0x0f, 0x0c, 0x09, 0x07, 0x03, 0x0a, 0x05, 0x00,
    0x0f, 0x0c, 0x08, 0x02, 0x04, 0x09, 0x01, 0x07, 0x05, 0x0b, 0x03, 0x0e, 0x0a, 0x00, 0x06, 0x0d,
};
static const uint8_t kQDESBox2[64] = {
    0x0f, 0x01, 0x08, 0x0e, 0x06, 0x0b, 0x03, 0x04, 0x09, 0x07, 0x02, 0x0d, 0x0c, 0x00, 0x05, 0x0a,
    0x03, 0x0d, 0x04, 0x07, 0x0f, 0x02, 0x08, 0x0f, 0x0c, 0x00, 0x01, 0x0a, 0x06, 0x09, 0x0b, 0x05,
    0x00, 0x0e, 0x07, 0x0b, 0x0a, 0x04, 0x0d, 0x01, 0x05, 0x08, 0x0c, 0x06, 0x09, 0x03, 0x02, 0x0f,
    0x0d, 0x08, 0x0a, 0x01, 0x03, 0x0f, 0x04, 0x02, 0x0b, 0x06, 0x07, 0x0c, 0x00, 0x05, 0x0e, 0x09,
};
static const uint8_t kQDESBox3[64] = {
    0x0a, 0x00, 0x09, 0x0e, 0x06, 0x03, 0x0f, 0x05, 0x01, 0x0d, 0x0c, 0x07, 0x0b, 0x04, 0x02, 0x08,
    0x0d, 0x07, 0x00, 0x09, 0x03, 0x04, 0x06, 0x0a, 0x02, 0x08, 0x05, 0x0e, 0x0c, 0x0b, 0x0f, 0x01,
    0x0d, 0x06, 0x04, 0x09, 0x08, 0x0f, 0x03, 0x00, 0x0b, 0x01, 0x02, 0x0c, 0x05, 0x0a, 0x0e, 0x07,
    0x01, 0x0a, 0x0d, 0x00, 0x06, 0x09, 0x08, 0x07, 0x04, 0x0f, 0x0e, 0x03, 0x0b, 0x05, 0x02, 0x0c,
};
static const uint8_t kQDESBox4[64] = {
    0x07, 0x0d, 0x0e, 0x03, 0x00, 0x06, 0x09, 0x0a, 0x01, 0x02, 0x08, 0x05, 0x0b, 0x0c, 0x04, 0x0f,
    0x0d, 0x08, 0x0b, 0x05, 0x06, 0x0f, 0x00, 0x03, 0x04, 0x07, 0x02, 0x0c, 0x01, 0x0a, 0x0e, 0x09,
    0x0a, 0x06, 0x09, 0x00, 0x0c, 0x0b, 0x07, 0x0d, 0x0f, 0x01, 0x03, 0x0e, 0x05, 0x02, 0x08, 0x04,
    0x03, 0x0f, 0x00, 0x06, 0x0a, 0x0a, 0x0d, 0x08, 0x09, 0x04, 0x05, 0x0b, 0x0c, 0x07, 0x02, 0x0e,
};
static const uint8_t kQDESBox5[64] = {
    0x02, 0x0c, 0x04, 0x01, 0x07, 0x0a, 0x0b, 0x06, 0x08, 0x05, 0x03, 0x0f, 0x0d, 0x00, 0x0e, 0x09,
    0x0e, 0x0b, 0x02, 0x0c, 0x04, 0x07, 0x0d, 0x01, 0x05, 0x00, 0x0f, 0x0a, 0x03, 0x09, 0x08, 0x06,
    0x04, 0x02, 0x01, 0x0b, 0x0a, 0x0d, 0x07, 0x08, 0x0f, 0x09, 0x0c, 0x05, 0x06, 0x03, 0x00, 0x0e,
    0x0b, 0x08, 0x0c, 0x07, 0x01, 0x0e, 0x02, 0x0d, 0x06, 0x0f, 0x00, 0x09, 0x0a, 0x04, 0x05, 0x03,
};
static const uint8_t kQDESBox6[64] = {
    0x0c, 0x01, 0x0a, 0x0f, 0x09, 0x02, 0x06, 0x08, 0x00, 0x0d, 0x03, 0x04, 0x0e, 0x07, 0x05, 0x0b,
    0x0a, 0x0f, 0x04, 0x02, 0x07, 0x0c, 0x09, 0x05, 0x06, 0x01, 0x0d, 0x0e, 0x00, 0x0b, 0x03, 0x08,
    0x09, 0x0e, 0x0f, 0x05, 0x02, 0x08, 0x0c, 0x03, 0x07, 0x00, 0x04, 0x0a, 0x01, 0x0d, 0x0b, 0x06,
    0x04, 0x03, 0x02, 0x0c, 0x09, 0x05, 0x0f, 0x0a, 0x0b, 0x0e, 0x01, 0x07, 0x06, 0x00, 0x08, 0x0d,
};
static const uint8_t kQDESBox7[64] = {
    0x04, 0x0b, 0x02, 0x0e, 0x0f, 0x00, 0x08, 0x0d, 0x03, 0x0c, 0x09, 0x07, 0x05, 0x0a, 0x06, 0x01,
    0x0d, 0x00, 0x0b, 0x07, 0x04, 0x09, 0x01, 0x0a, 0x0e, 0x03, 0x05, 0x0c, 0x02, 0x0f, 0x08, 0x06,
    0x01, 0x04, 0x0b, 0x0d, 0x0c, 0x03, 0x07, 0x0e, 0x0a, 0x0f, 0x06, 0x08, 0x00, 0x05, 0x09, 0x02,
    0x06, 0x0b, 0x0d, 0x08, 0x01, 0x04, 0x0a, 0x07, 0x09, 0x05, 0x00, 0x0f, 0x0e, 0x02, 0x03, 0x0c,
};
static const uint8_t kQDESBox8[64] = {
    0x0d, 0x02, 0x08, 0x04, 0x06, 0x0f, 0x0b, 0x01, 0x0a, 0x09, 0x03, 0x0e, 0x05, 0x00, 0x0c, 0x07,
    0x01, 0x0f, 0x0d, 0x08, 0x0a, 0x03, 0x07, 0x04, 0x0c, 0x05, 0x06, 0x0b, 0x00, 0x0e, 0x09, 0x02,
    0x07, 0x0b, 0x04, 0x01, 0x09, 0x0c, 0x0e, 0x02, 0x00, 0x06, 0x0a, 0x0d, 0x0f, 0x03, 0x05, 0x08,
    0x02, 0x01, 0x0e, 0x07, 0x04, 0x0a, 0x08, 0x0d, 0x0f, 0x0c, 0x09, 0x00, 0x03, 0x05, 0x06, 0x0b,
};
static const uint8_t kQDESKeyRndShift[16] = {
    0x01, 0x01, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02,
    0x01, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x01,
};
static const uint8_t kQDESKeyPermC[28] = {
    0x38, 0x30, 0x28, 0x20, 0x18, 0x10, 0x08, 0x00,
    0x39, 0x31, 0x29, 0x21, 0x19, 0x11, 0x09, 0x01,
    0x3a, 0x32, 0x2a, 0x22, 0x1a, 0x12, 0x0a, 0x02,
    0x3b, 0x33, 0x2b, 0x23,
};
static const uint8_t kQDESKeyPermD[28] = {
    0x3e, 0x36, 0x2e, 0x26, 0x1e, 0x16, 0x0e, 0x06,
    0x3d, 0x35, 0x2d, 0x25, 0x1d, 0x15, 0x0d, 0x05,
    0x3c, 0x34, 0x2c, 0x24, 0x1c, 0x14, 0x0c, 0x04,
    0x1b, 0x13, 0x0b, 0x03,
};
static const uint8_t kQDESKeyCompression[48] = {
    0x0d, 0x10, 0x0a, 0x17, 0x00, 0x04, 0x02, 0x1b, 0x0e, 0x05, 0x14, 0x09, 0x16, 0x12, 0x0b, 0x03,
    0x19, 0x07, 0x0f, 0x06, 0x1a, 0x13, 0x0c, 0x01, 0x28, 0x33, 0x1e, 0x24, 0x2e, 0x36, 0x1d, 0x27,
    0x32, 0x2c, 0x20, 0x2f, 0x2b, 0x30, 0x26, 0x37, 0x21, 0x34, 0x2d, 0x29, 0x31, 0x23, 0x1c, 0x1f,
};

static uint32_t LyricsQDESBitNum(const uint8_t *data, uint32_t bit, uint32_t shift) {
    return ((((uint32_t)data[bit / 32 * 4 + 3 - (bit % 32) / 8] >> (7 - (bit % 8))) & 1u) << shift);
}
static uint8_t LyricsQDESBitNumRight(uint32_t value, uint32_t bit, uint32_t shift) {
    return (uint8_t)(((value >> (31 - bit)) & 1u) << shift);
}
static uint32_t LyricsQDESBitNumLeft(uint32_t value, uint32_t bit, uint32_t shift) {
    return (((value << bit) & 0x80000000u) >> shift);
}
static uint8_t LyricsQDESBoxBit(uint8_t value) {
    return (uint8_t)((value & 0x20) | ((value & 0x1f) >> 1) | ((value & 0x01) << 4));
}

static void LyricsQDESIP(uint32_t state[2], const uint8_t *in) {
    state[0] = LyricsQDESBitNum(in,57,31)|LyricsQDESBitNum(in,49,30)|LyricsQDESBitNum(in,41,29)|LyricsQDESBitNum(in,33,28)|
        LyricsQDESBitNum(in,25,27)|LyricsQDESBitNum(in,17,26)|LyricsQDESBitNum(in,9,25)|LyricsQDESBitNum(in,1,24)|
        LyricsQDESBitNum(in,59,23)|LyricsQDESBitNum(in,51,22)|LyricsQDESBitNum(in,43,21)|LyricsQDESBitNum(in,35,20)|
        LyricsQDESBitNum(in,27,19)|LyricsQDESBitNum(in,19,18)|LyricsQDESBitNum(in,11,17)|LyricsQDESBitNum(in,3,16)|
        LyricsQDESBitNum(in,61,15)|LyricsQDESBitNum(in,53,14)|LyricsQDESBitNum(in,45,13)|LyricsQDESBitNum(in,37,12)|
        LyricsQDESBitNum(in,29,11)|LyricsQDESBitNum(in,21,10)|LyricsQDESBitNum(in,13,9)|LyricsQDESBitNum(in,5,8)|
        LyricsQDESBitNum(in,63,7)|LyricsQDESBitNum(in,55,6)|LyricsQDESBitNum(in,47,5)|LyricsQDESBitNum(in,39,4)|
        LyricsQDESBitNum(in,31,3)|LyricsQDESBitNum(in,23,2)|LyricsQDESBitNum(in,15,1)|LyricsQDESBitNum(in,7,0);
    state[1] = LyricsQDESBitNum(in,56,31)|LyricsQDESBitNum(in,48,30)|LyricsQDESBitNum(in,40,29)|LyricsQDESBitNum(in,32,28)|
        LyricsQDESBitNum(in,24,27)|LyricsQDESBitNum(in,16,26)|LyricsQDESBitNum(in,8,25)|LyricsQDESBitNum(in,0,24)|
        LyricsQDESBitNum(in,58,23)|LyricsQDESBitNum(in,50,22)|LyricsQDESBitNum(in,42,21)|LyricsQDESBitNum(in,34,20)|
        LyricsQDESBitNum(in,26,19)|LyricsQDESBitNum(in,18,18)|LyricsQDESBitNum(in,10,17)|LyricsQDESBitNum(in,2,16)|
        LyricsQDESBitNum(in,60,15)|LyricsQDESBitNum(in,52,14)|LyricsQDESBitNum(in,44,13)|LyricsQDESBitNum(in,36,12)|
        LyricsQDESBitNum(in,28,11)|LyricsQDESBitNum(in,20,10)|LyricsQDESBitNum(in,12,9)|LyricsQDESBitNum(in,4,8)|
        LyricsQDESBitNum(in,62,7)|LyricsQDESBitNum(in,54,6)|LyricsQDESBitNum(in,46,5)|LyricsQDESBitNum(in,38,4)|
        LyricsQDESBitNum(in,30,3)|LyricsQDESBitNum(in,22,2)|LyricsQDESBitNum(in,14,1)|LyricsQDESBitNum(in,6,0);
}

static void LyricsQDESInvIP(const uint32_t state[2], uint8_t *out) {
    memset(out, 0, 8);
    out[3] = LyricsQDESBitNumRight(state[1],7,7)|LyricsQDESBitNumRight(state[0],7,6)|
        LyricsQDESBitNumRight(state[1],15,5)|LyricsQDESBitNumRight(state[0],15,4)|
        LyricsQDESBitNumRight(state[1],23,3)|LyricsQDESBitNumRight(state[0],23,2)|
        LyricsQDESBitNumRight(state[1],31,1)|LyricsQDESBitNumRight(state[0],31,0);
    out[2] = LyricsQDESBitNumRight(state[1],6,7)|LyricsQDESBitNumRight(state[0],6,6)|
        LyricsQDESBitNumRight(state[1],14,5)|LyricsQDESBitNumRight(state[0],14,4)|
        LyricsQDESBitNumRight(state[1],22,3)|LyricsQDESBitNumRight(state[0],22,2)|
        LyricsQDESBitNumRight(state[1],30,1)|LyricsQDESBitNumRight(state[0],30,0);
    out[1] = LyricsQDESBitNumRight(state[1],5,7)|LyricsQDESBitNumRight(state[0],5,6)|
        LyricsQDESBitNumRight(state[1],13,5)|LyricsQDESBitNumRight(state[0],13,4)|
        LyricsQDESBitNumRight(state[1],21,3)|LyricsQDESBitNumRight(state[0],21,2)|
        LyricsQDESBitNumRight(state[1],29,1)|LyricsQDESBitNumRight(state[0],29,0);
    out[0] = LyricsQDESBitNumRight(state[1],4,7)|LyricsQDESBitNumRight(state[0],4,6)|
        LyricsQDESBitNumRight(state[1],12,5)|LyricsQDESBitNumRight(state[0],12,4)|
        LyricsQDESBitNumRight(state[1],20,3)|LyricsQDESBitNumRight(state[0],20,2)|
        LyricsQDESBitNumRight(state[1],28,1)|LyricsQDESBitNumRight(state[0],28,0);
    out[7] = LyricsQDESBitNumRight(state[1],3,7)|LyricsQDESBitNumRight(state[0],3,6)|
        LyricsQDESBitNumRight(state[1],11,5)|LyricsQDESBitNumRight(state[0],11,4)|
        LyricsQDESBitNumRight(state[1],19,3)|LyricsQDESBitNumRight(state[0],19,2)|
        LyricsQDESBitNumRight(state[1],27,1)|LyricsQDESBitNumRight(state[0],27,0);
    out[6] = LyricsQDESBitNumRight(state[1],2,7)|LyricsQDESBitNumRight(state[0],2,6)|
        LyricsQDESBitNumRight(state[1],10,5)|LyricsQDESBitNumRight(state[0],10,4)|
        LyricsQDESBitNumRight(state[1],18,3)|LyricsQDESBitNumRight(state[0],18,2)|
        LyricsQDESBitNumRight(state[1],26,1)|LyricsQDESBitNumRight(state[0],26,0);
    out[5] = LyricsQDESBitNumRight(state[1],1,7)|LyricsQDESBitNumRight(state[0],1,6)|
        LyricsQDESBitNumRight(state[1],9,5)|LyricsQDESBitNumRight(state[0],9,4)|
        LyricsQDESBitNumRight(state[1],17,3)|LyricsQDESBitNumRight(state[0],17,2)|
        LyricsQDESBitNumRight(state[1],25,1)|LyricsQDESBitNumRight(state[0],25,0);
    out[4] = LyricsQDESBitNumRight(state[1],0,7)|LyricsQDESBitNumRight(state[0],0,6)|
        LyricsQDESBitNumRight(state[1],8,5)|LyricsQDESBitNumRight(state[0],8,4)|
        LyricsQDESBitNumRight(state[1],16,3)|LyricsQDESBitNumRight(state[0],16,2)|
        LyricsQDESBitNumRight(state[1],24,1)|LyricsQDESBitNumRight(state[0],24,0);
}

static uint32_t LyricsQDESF(uint32_t state, const uint8_t key[6]) {
    uint8_t block[6];
    uint32_t t1 = LyricsQDESBitNumLeft(state,31,0)|((state&0xf0000000u)>>1)|LyricsQDESBitNumLeft(state,4,5)|
        LyricsQDESBitNumLeft(state,3,6)|((state&0x0f000000u)>>3)|LyricsQDESBitNumLeft(state,8,11)|
        LyricsQDESBitNumLeft(state,7,12)|((state&0x00f00000u)>>5)|LyricsQDESBitNumLeft(state,12,17)|
        LyricsQDESBitNumLeft(state,11,18)|((state&0x000f0000u)>>7)|LyricsQDESBitNumLeft(state,16,23);
    uint32_t t2 = LyricsQDESBitNumLeft(state,15,0)|((state&0x0000f000u)<<15)|LyricsQDESBitNumLeft(state,20,5)|
        LyricsQDESBitNumLeft(state,19,6)|((state&0x00000f00u)<<13)|LyricsQDESBitNumLeft(state,24,11)|
        LyricsQDESBitNumLeft(state,23,12)|((state&0x000000f0u)<<11)|LyricsQDESBitNumLeft(state,28,17)|
        LyricsQDESBitNumLeft(state,27,18)|((state&0x0000000fu)<<9)|LyricsQDESBitNumLeft(state,0,23);
    block[0] = (uint8_t)((t1 >> 24) & 0xff);
    block[1] = (uint8_t)((t1 >> 16) & 0xff);
    block[2] = (uint8_t)((t1 >> 8) & 0xff);
    block[3] = (uint8_t)((t2 >> 24) & 0xff);
    block[4] = (uint8_t)((t2 >> 16) & 0xff);
    block[5] = (uint8_t)((t2 >> 8) & 0xff);
    for (int i = 0; i < 6; i++) block[i] ^= key[i];
    state = ((uint32_t)kQDESBox1[LyricsQDESBoxBit(block[0] >> 2)] << 28) |
        ((uint32_t)kQDESBox2[LyricsQDESBoxBit(((block[0] & 0x03) << 4) | (block[1] >> 4))] << 24) |
        ((uint32_t)kQDESBox3[LyricsQDESBoxBit(((block[1] & 0x0f) << 2) | (block[2] >> 6))] << 20) |
        ((uint32_t)kQDESBox4[LyricsQDESBoxBit(block[2] & 0x3f)] << 16) |
        ((uint32_t)kQDESBox5[LyricsQDESBoxBit(block[3] >> 2)] << 12) |
        ((uint32_t)kQDESBox6[LyricsQDESBoxBit(((block[3] & 0x03) << 4) | (block[4] >> 4))] << 8) |
        ((uint32_t)kQDESBox7[LyricsQDESBoxBit(((block[4] & 0x0f) << 2) | (block[5] >> 6))] << 4) |
        (uint32_t)kQDESBox8[LyricsQDESBoxBit(block[5] & 0x3f)];
    return LyricsQDESBitNumLeft(state,15,0)|LyricsQDESBitNumLeft(state,6,1)|LyricsQDESBitNumLeft(state,19,2)|
        LyricsQDESBitNumLeft(state,20,3)|LyricsQDESBitNumLeft(state,28,4)|LyricsQDESBitNumLeft(state,11,5)|
        LyricsQDESBitNumLeft(state,27,6)|LyricsQDESBitNumLeft(state,16,7)|LyricsQDESBitNumLeft(state,0,8)|
        LyricsQDESBitNumLeft(state,14,9)|LyricsQDESBitNumLeft(state,22,10)|LyricsQDESBitNumLeft(state,25,11)|
        LyricsQDESBitNumLeft(state,4,12)|LyricsQDESBitNumLeft(state,17,13)|LyricsQDESBitNumLeft(state,30,14)|
        LyricsQDESBitNumLeft(state,9,15)|LyricsQDESBitNumLeft(state,1,16)|LyricsQDESBitNumLeft(state,7,17)|
        LyricsQDESBitNumLeft(state,23,18)|LyricsQDESBitNumLeft(state,13,19)|LyricsQDESBitNumLeft(state,31,20)|
        LyricsQDESBitNumLeft(state,26,21)|LyricsQDESBitNumLeft(state,2,22)|LyricsQDESBitNumLeft(state,8,23)|
        LyricsQDESBitNumLeft(state,18,24)|LyricsQDESBitNumLeft(state,12,25)|LyricsQDESBitNumLeft(state,29,26)|
        LyricsQDESBitNumLeft(state,5,27)|LyricsQDESBitNumLeft(state,21,28)|LyricsQDESBitNumLeft(state,10,29)|
        LyricsQDESBitNumLeft(state,3,30)|LyricsQDESBitNumLeft(state,24,31);
}

static void LyricsQDESKeySetup(const uint8_t *key, uint8_t schedule[16][6], BOOL decrypt) {
    uint32_t c = 0;
    uint32_t d = 0;
    for (uint32_t i = 0, j = 31; i < 28; i++, j--) c |= LyricsQDESBitNum(key, kQDESKeyPermC[i], j);
    for (uint32_t i = 0, j = 31; i < 28; i++, j--) d |= LyricsQDESBitNum(key, kQDESKeyPermD[i], j);
    for (uint32_t i = 0; i < 16; i++) {
        uint32_t shift = kQDESKeyRndShift[i];
        c = ((c << shift) | (c >> (28 - shift))) & 0xfffffff0u;
        d = ((d << shift) | (d >> (28 - shift))) & 0xfffffff0u;
        uint32_t target = decrypt ? 15 - i : i;
        memset(schedule[target], 0, 6);
        uint32_t j = 0;
        for (; j < 24; j++) schedule[target][j / 8] |= LyricsQDESBitNumRight(c, kQDESKeyCompression[j], 7 - (j % 8));
        for (; j < 48; j++) schedule[target][j / 8] |= LyricsQDESBitNumRight(d, kQDESKeyCompression[j] - 27, 7 - (j % 8));
    }
}

static void LyricsQDESCrypt(const uint8_t in[8], uint8_t out[8], uint8_t schedule[16][6]) {
    uint32_t state[2];
    LyricsQDESIP(state, in);
    for (int i = 0; i < 15; i++) {
        uint32_t temp = state[1];
        state[1] = LyricsQDESF(state[1], schedule[i]) ^ state[0];
        state[0] = temp;
    }
    state[0] = LyricsQDESF(state[1], schedule[15]) ^ state[0];
    LyricsQDESInvIP(state, out);
}

static void LyricsQDESTripleKeySetup(const uint8_t key[24], uint8_t schedule[3][16][6], BOOL decrypt) {
    if (decrypt) {
        LyricsQDESKeySetup(key + 16, schedule[0], YES);
        LyricsQDESKeySetup(key + 8, schedule[1], NO);
        LyricsQDESKeySetup(key, schedule[2], YES);
    } else {
        LyricsQDESKeySetup(key, schedule[0], NO);
        LyricsQDESKeySetup(key + 8, schedule[1], YES);
        LyricsQDESKeySetup(key + 16, schedule[2], NO);
    }
}

static void LyricsQDESTripleCrypt(const uint8_t *in, uint8_t *out, uint8_t schedule[3][16][6]) {
    LyricsQDESCrypt(in, out, schedule[0]);
    LyricsQDESCrypt(out, out, schedule[1]);
    LyricsQDESCrypt(out, out, schedule[2]);
}

// 十六进制文本 -> 字节；忽略空白和非十六进制字符
static NSData *LyricsDataFromHexString(NSString *hex) {
    if (!hex.length) return nil;
    NSMutableData *data = [NSMutableData dataWithCapacity:hex.length / 2];
    uint8_t pair[2];
    NSUInteger count = 0;
    for (NSUInteger i = 0; i < hex.length; i++) {
        unichar c = [hex characterAtIndex:i];
        int value = -1;
        if (c >= '0' && c <= '9') value = c - '0';
        else if (c >= 'a' && c <= 'f') value = c - 'a' + 10;
        else if (c >= 'A' && c <= 'F') value = c - 'A' + 10;
        else continue;
        pair[count++] = (uint8_t)value;
        if (count == 2) {
            uint8_t byte = (uint8_t)((pair[0] << 4) | pair[1]);
            [data appendBytes:&byte length:1];
            count = 0;
        }
    }
    return count == 0 && data.length ? data : nil;
}

// 原始 deflate（去掉 2 字节 zlib 头之后）流式解压，超过 maxOutput 立即中止，防止压缩炸弹耗尽内存
static NSData *LyricsInflateRawBounded(NSData *body, NSUInteger maxOutput) {
    if (!body.length || maxOutput == 0) return nil;
    const uint8_t *bytes = body.bytes;
    NSUInteger length = body.length;
    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    if (inflateInit2(&stream, -MAX_WBITS) != Z_OK) return nil;
    NSMutableData *output = [NSMutableData data];
    uint8_t buffer[65536];
    NSUInteger offset = 0;
    int status = Z_OK;
    while (status == Z_OK || status == Z_BUF_ERROR) {
        if (stream.avail_in == 0) {
            if (offset >= length) break;
            NSUInteger remaining = length - offset;
            NSUInteger chunk = MIN(remaining, (NSUInteger)32768);
            stream.next_in = (Bytef *)(bytes + offset);
            stream.avail_in = (uInt)chunk;
            offset += chunk;
        }
        stream.next_out = buffer;
        stream.avail_out = (uInt)sizeof(buffer);
        uInt beforeOut = stream.avail_out;
        status = inflate(&stream, Z_NO_FLUSH);
        NSUInteger produced = beforeOut - stream.avail_out;
        if (produced > 0) {
            if (output.length + produced > maxOutput) {
                inflateEnd(&stream);
                return nil;
            }
            [output appendBytes:buffer length:produced];
        }
        if (status == Z_STREAM_END) {
            inflateEnd(&stream);
            return output.length ? output : nil;
        }
        if (status != Z_OK && status != Z_BUF_ERROR) break;
        if (produced == 0 && stream.avail_in == 0 && offset >= length) break;
    }
    inflateEnd(&stream);
    return nil;
}

// QQ QRC 密文 -> XML/QRC 文本
static NSString *LyricsQRCContentFromEncryptedHex(NSString *hex) {
    NSData *encrypted = LyricsDataFromHexString(hex);
    if (!encrypted.length || encrypted.length % 8 != 0) return nil;
    static const uint8_t key[24] = {
        '!', '@', '#', ')', '(', '*', '$', '%',
        '1', '2', '3', 'Z', 'X', 'C', '!', '@',
        '!', '@', '#', ')', '(', 'N', 'H', 'L',
    };
    uint8_t schedule[3][16][6];
    LyricsQDESTripleKeySetup(key, schedule, YES);
    NSMutableData *decrypted = [NSMutableData dataWithLength:encrypted.length];
    const uint8_t *src = encrypted.bytes;
    uint8_t *dst = decrypted.mutableBytes;
    for (NSUInteger i = 0; i + 8 <= encrypted.length; i += 8) {
        LyricsQDESTripleCrypt(src + i, dst + i, schedule);
    }
    if (decrypted.length <= 2) return nil;
    NSData *body = [decrypted subdataWithRange:NSMakeRange(2, decrypted.length - 2)];
    NSData *inflated = LyricsInflateRawBounded(body, 16 * 1024 * 1024);
    if (!inflated.length) return nil;
    return [[NSString alloc] initWithData:inflated encoding:NSUTF8StringEncoding];
}

// 酷狗 KRC 的 base64 内容 -> 文本（跳过 krc1 头 + 16 字节循环异或 + 原始 deflate）
static NSString *LyricsKRCContentFromData(NSData *data) {
    if (data.length < 6) return nil;
    const uint8_t *bytes = data.bytes;
    if (!(bytes[0] == 'k' && bytes[1] == 'r' && bytes[2] == 'c' && bytes[3] == '1')) return nil;
    static const uint8_t key[16] = {
        64, 71, 97, 119, 94, 50, 116, 71, 81, 54, 49, 45, 206, 210, 110, 105,
    };
    NSMutableData *decrypted = [NSMutableData dataWithLength:data.length - 4];
    uint8_t *dst = decrypted.mutableBytes;
    for (NSUInteger i = 4; i < data.length; i++) dst[i - 4] = (uint8_t)(bytes[i] ^ key[(i - 4) & 15]);
    if (decrypted.length <= 2) return nil;
    NSData *body = [decrypted subdataWithRange:NSMakeRange(2, decrypted.length - 2)];
    NSData *inflated = LyricsInflateRawBounded(body, 16 * 1024 * 1024);
    if (!inflated.length) return nil;
    return [[NSString alloc] initWithData:inflated encoding:NSUTF8StringEncoding];
}

// 规范化：小写并只保留字母/数字/汉字，用于标题与歌手比对
static NSString *LyricsNormalized(NSString *text) {
    if (!text.length) return @"";
    NSString *lower = text.lowercaseString;
    NSMutableString *out = [NSMutableString stringWithCapacity:lower.length];
    NSCharacterSet *kept = [NSCharacterSet alphanumericCharacterSet];
    for (NSUInteger i = 0; i < lower.length; i++) {
        unichar c = [lower characterAtIndex:i];
        if ([kept characterIsMember:c]) [out appendFormat:@"%C", c];
    }
    return out;
}

static NSString *LyricsTrimSeparators(NSString *text) {
    NSMutableCharacterSet *set = [NSMutableCharacterSet whitespaceAndNewlineCharacterSet];
    [set addCharactersInString:@"-_|~·—–,，.。:："];
    return [(text ?: @"") stringByTrimmingCharactersInSet:set];
}

// 去掉视频标题里的清晰度、字幕、官方 MV 等噪声，尽量还原歌名
static NSString *LyricsCleanTitle(NSString *title) {
    if (!title.length) return @"";
    NSString *text = title;

    // B 站多 P 选集的标题常带 “001.” 这类分 P 序号，先去掉
    static NSRegularExpression *partPrefix;
    static dispatch_once_t partPrefixToken;
    dispatch_once(&partPrefixToken, ^{
        partPrefix = [NSRegularExpression regularExpressionWithPattern:@"^\\s*\\d{1,3}\\s*[.、．]\\s*"
                                                                options:0 error:nil];
    });
    text = [partPrefix stringByReplacingMatchesInString:text options:0
                                                  range:NSMakeRange(0, text.length)
                                           withTemplate:@""];

    // 《歌名》优先：视频标题里的书名号通常就是歌名
    NSMutableArray<NSString *> *bookTitles = [NSMutableArray array];
    NSRange search = NSMakeRange(0, text.length);
    while (search.length) {
        NSRange open = [text rangeOfString:@"《" options:0 range:search];
        if (open.location == NSNotFound) break;
        NSRange close = [text rangeOfString:@"》" options:0
                                      range:NSMakeRange(NSMaxRange(open), text.length - NSMaxRange(open))];
        if (close.location == NSNotFound) break;
        NSString *inner = [text substringWithRange:NSMakeRange(NSMaxRange(open), close.location - NSMaxRange(open))];
        inner = [inner stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (inner.length) [bookTitles addObject:inner];
        search = NSMakeRange(NSMaxRange(close), text.length - NSMaxRange(close));
    }
    if (bookTitles.count) {
        text = [bookTitles componentsJoinedByString:@" "];
    } else {
        static NSRegularExpression *bracketRegex;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            // 【技术标签】、「歌词片段」、“引用”都去掉，只留下可能含歌手/歌名的正文
            bracketRegex = [NSRegularExpression regularExpressionWithPattern:@"[【\\[（(「“][^】\\]）)」”]*[】\\]）)」”]"
                                                                     options:0 error:nil];
        });
        text = [bracketRegex stringByReplacingMatchesInString:text options:0
                                                       range:NSMakeRange(0, text.length)
                                                withTemplate:@" "];
    }

    static NSArray<NSString *> *chineseNoise;
    static NSRegularExpression *latinNoise;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        chineseNoise = @[@"官方", @"高清", @"超清", @"蓝光", @"完整版", @"无损", @"高音质", @"音质",
                         @"现场版", @"現場版", @"演唱会", @"字幕版", @"中文字幕", @"中英字幕",
                         @"中英雙語", @"双语字幕", @"雙語字幕",
                         @"动态歌词", @"動態歌詞", @"歌词版", @"歌詞版", @"歌词", @"歌詞", @"字幕",
                         @"修复版", @"修复", @"修復", @"重制版", @"重制", @"重製", @"复刻", @"複刻",
                         @"母带", @"母帶", @"珍藏版", @"mv版", @"哔哩哔哩"];
        // 用 ASCII 边界匹配英文噪声词，避免误伤 "Song About HD" 这类正常单词
        latinNoise = [NSRegularExpression regularExpressionWithPattern:
            @"(?i)(?<![a-z0-9])(4k|8k|1080p|720p|2160p|60fps|hdr|uhd|hd|mv|pv|op|ed|lyrics?video|"
             "lyrics?|lrc|official|remaster(?:ed)?|visuali[sz]er|hi[ -]?res|flac|bilibili)(?![a-z0-9])"
                                                          options:0 error:nil];
    });
    for (NSString *token in chineseNoise) {
        text = [text stringByReplacingOccurrencesOfString:token withString:@" "];
    }
    text = [latinNoise stringByReplacingMatchesInString:text options:0
                                                  range:NSMakeRange(0, text.length)
                                           withTemplate:@" "];
    // “1:1复刻”这类技术描述里的时间/比例数字也去掉
    static NSRegularExpression *ratioNoise;
    static dispatch_once_t ratioToken;
    dispatch_once(&ratioToken, ^{
        ratioNoise = [NSRegularExpression regularExpressionWithPattern:@"\\d+\\s*[:：]\\s*\\d+" options:0 error:nil];
    });
    text = [ratioNoise stringByReplacingMatchesInString:text options:0
                                                  range:NSMakeRange(0, text.length)
                                           withTemplate:@" "];

    static NSRegularExpression *spaces;
    static dispatch_once_t spacesToken;
    dispatch_once(&spacesToken, ^{
        spaces = [NSRegularExpression regularExpressionWithPattern:@"\\s+" options:0 error:nil];
    });
    text = [spaces stringByReplacingMatchesInString:text options:0
                                              range:NSMakeRange(0, text.length)
                                       withTemplate:@" "];
    text = LyricsTrimSeparators(text);
    if (!text.length) return LyricsTrimSeparators(title);
    return text;
}

// 参与匹配的标题候选：完整标题、清洗后的标题、"歌手 - 歌名" 拆分出的两段
static NSArray<NSString *> *LyricsTitleVariants(NSString *title) {
    NSMutableArray<NSString *> *variants = [NSMutableArray array];
    void (^add)(NSString *) = ^(NSString *value) {
        NSString *trimmed = LyricsTrimSeparators(value);
        if (trimmed.length && ![variants containsObject:trimmed]) [variants addObject:trimmed];
    };
    add(title);
    add(LyricsCleanTitle(title));
    for (NSString *separator in @[@" - ", @" – ", @" — ", @"－", @"-", @"–", @"—",
                                  @" | ", @"｜", @" / ", @"／"]) {
        NSRange range = [(title ?: @"") rangeOfString:separator];
        if (range.location == NSNotFound) continue;
        NSString *left = [title substringToIndex:range.location];
        NSString *right = [title substringFromIndex:NSMaxRange(range)];
        add(left);
        add(right);
        add(LyricsCleanTitle(left));
        add(LyricsCleanTitle(right));
    }
    // 括号里的别名也参与比对：视频标题常用「外语名(中文名)」，歌词库条目可能只收录其中一种
    static NSRegularExpression *bracketRegex;
    static dispatch_once_t bracketToken;
    dispatch_once(&bracketToken, ^{
        bracketRegex = [NSRegularExpression regularExpressionWithPattern:@"[【\\[（(]([^】\\]）)]*)[】\\]）)]"
                                                                 options:0 error:nil];
    });
    NSString *raw = title ?: @"";
    for (NSTextCheckingResult *match in [bracketRegex matchesInString:raw options:0
                                                               range:NSMakeRange(0, raw.length)]) {
        NSString *inner = [raw substringWithRange:[match rangeAtIndex:1]];
        add(inner);
        add(LyricsCleanTitle(inner));
    }
    return variants;
}

// 搜索词依次为「歌手 + 清洗标题」「仅清洗标题」「原始标题」（括号里常带别名）
static NSArray<NSString *> *LyricsSearchQueries(NSString *artist, NSString *title) {
    NSString *cleaned = LyricsCleanTitle(title);
    if (!cleaned.length) cleaned = LyricsTrimSeparators(title);
    NSMutableArray<NSString *> *queries = [NSMutableArray array];
    void (^add)(NSString *) = ^(NSString *value) {
        NSString *trimmed = LyricsTrimSeparators(value);
        if (trimmed.length && ![queries containsObject:trimmed]) [queries addObject:trimmed];
    };
    if (artist.length && cleaned.length) add([NSString stringWithFormat:@"%@ %@", artist, cleaned]);
    add(cleaned);
    add(title);
    return queries;
}

// 歌词源：LRCLIB / 网易云 / QQ 音乐 / 酷狗音乐。查找顺序与启停状态存 NSUserDefaults，
// 右键菜单的 Lyrics Sources 子菜单里调整
static NSString * const kLyricsSourceLRCLIB = @"LRCLIB";
static NSString * const kLyricsSourceNetEase = @"NetEase";
static NSString * const kLyricsSourceQQ = @"QQMusic";
static NSString * const kLyricsSourceKugou = @"Kugou";

static NSArray<NSString *> *LyricsAllSources(void) {
    return @[kLyricsSourceLRCLIB, kLyricsSourceNetEase, kLyricsSourceQQ, kLyricsSourceKugou];
}

static NSString *LyricsSourceName(NSString *identifier) {
    if ([identifier isEqualToString:kLyricsSourceQQ]) return @"QQ Music";
    if ([identifier isEqualToString:kLyricsSourceKugou]) return @"Kugou Music";
    return identifier ?: @"?";
}

// 完整顺序（含已停用的源）；没存过设置或数据损坏时补全为默认顺序
static NSArray<NSString *> *LyricsSourceOrder(void) {
    id stored = [[NSUserDefaults standardUserDefaults] objectForKey:@"LyricsSourceOrder"];
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    if ([stored isKindOfClass:[NSArray class]]) {
        for (id item in stored) {
            if ([item isKindOfClass:[NSString class]] &&
                [LyricsAllSources() containsObject:item] && ![order containsObject:item]) {
                [order addObject:item];
            }
        }
    }
    for (NSString *name in LyricsAllSources()) {
        if (![order containsObject:name]) [order addObject:name];
    }
    return order;
}

static BOOL LyricsSourceIsEnabled(NSString *identifier) {
    NSArray *disabled = [[NSUserDefaults standardUserDefaults] arrayForKey:@"LyricsSourceDisabled"];
    return ![disabled containsObject:identifier];
}

// 实际查找顺序：完整顺序里过滤掉停用的源
static NSArray<NSString *> *LyricsLookupSources(void) {
    NSMutableArray<NSString *> *sources = [NSMutableArray array];
    for (NSString *name in LyricsSourceOrder()) {
        if (LyricsSourceIsEnabled(name)) [sources addObject:name];
    }
    return sources;
}

// 当前曲目的身份：歌手 + 标题；标题为空时视为没有媒体
static NSString *LyricsTrackKey(NSString *artist, NSString *title) {
    NSString *trimmed = LyricsTrimSeparators(title);
    if (!trimmed.length) return nil;
    return [NSString stringWithFormat:@"%@|%@", (artist ?: @"").lowercaseString, trimmed.lowercaseString];
}

// Cache identity also includes rounded media duration so a live/remastered
// version with the same artist/title cannot reuse a different recording's
// lyrics. User-facing offsets/manual queries intentionally keep LyricsTrackKey.
static NSString *LyricsCacheKey(NSString *artist, NSString *title, double duration) {
    NSString *trackKey = LyricsTrackKey(artist, title);
    if (!trackKey.length) return nil;
    long long durationSeconds = isfinite(duration) && duration > 0 ? llround(duration) : 0;
    return [NSString stringWithFormat:@"%@|duration:%lld", trackKey, durationSeconds];
}

static double LyricsTitleSimilarity(NSString *candidate, NSString *wanted) {
    NSString *a = LyricsNormalized(candidate);
    NSString *b = LyricsNormalized(wanted);
    if (!a.length || !b.length) return 0;
    if ([a isEqualToString:b]) return 1.0;
    if (a.length >= 2 && b.length >= 2 && ([a containsString:b] || [b containsString:a])) {
        double ratio = (double)MIN(a.length, b.length) / (double)MAX(a.length, b.length);
        return 0.7 + 0.25 * ratio;
    }
    return 0;
}

// 歌词库条目的标题比视频标题长、且完整包含了它时，通常只是带了版本后缀
// （Live、伴奏版、Remix 等）；这种方向仍然可信，反向的“长视频标题里碰巧
// 出现一个短歌名”才需要歌手佐证
static BOOL LyricsCandidateExtendsWanted(NSString *candidateTitle, NSArray<NSString *> *wantedTitles) {
    NSString *candidate = LyricsNormalized(candidateTitle);
    if (candidate.length < 3) return NO;
    for (NSString *wanted in wantedTitles) {
        NSString *title = LyricsNormalized(wanted);
        if (title.length >= 2 && candidate.length > title.length && [candidate containsString:title]) {
            return YES;
        }
    }
    return NO;
}

// 标题必须匹配；歌手和时长只做加减分，时长差得离谱直接否决
// 音乐类 App：这些来源的媒体基本可以确定是歌曲
static BOOL LyricsBundleLooksLikeMusicApp(NSString *bundleID) {
    if (!bundleID.length) return NO;
    NSString *lower = bundleID.lowercaseString;
    for (NSString *needle in @[@"music", @"spotify", @"kugou", @"kuwo", @"netease"]) {
        if ([lower containsString:needle]) return YES;
    }
    return NO;
}

// 标题里的音乐线索。只用来决定“要不要查歌词”：误判最多多一次查询，
// 不会显示错歌词（还有歌手/标题匹配兜底）
static BOOL LyricsTitleLooksLikeMusic(NSString *title) {
    if (!title.length) return NO;
    if ([title containsString:@"《"] && [title containsString:@"》"]) return YES;
    if ([title containsString:@"「"] && [title containsString:@"」"]) return YES;
    static NSArray<NSString *> *tokens;
    static NSRegularExpression *latinTokens;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 实际音乐视频标题里高频出现的词：动态歌词、无损/高音质、修复重制、MV、
        // Live/翻唱、音乐可视化，以及音乐平台名
        tokens = @[@"歌词", @"歌詞", @"演唱会", @"演唱會", @"现场版", @"現場版", @"翻唱", @"伴奏",
                   @"纯音乐", @"純音樂", @"演奏", @"原唱", @"无损", @"無損", @"高音质", @"高音質",
                   @"纯享", @"純享", @"试听", @"試聽", @"音源", @"音乐可视化", @"音樂可視化",
                   @"母带", @"母帶", @"新歌", @"网易云", @"網易雲", @"酷狗", @"酷我",
                   @"qq音乐", @"qq音樂"];
        // YouTube 系的标准写法：Official Video / Lyrics Video / Official Audio / Visualiser / Live Session
        latinTokens = [NSRegularExpression regularExpressionWithPattern:
            @"(?i)(?<![a-z0-9])(mv|live|cover|lyrics?|lrc|music video|official video|official audio|"
             "visuali[sz]er|spotify|soundcloud|bandcamp|hi[ -]?res|flac|lossless|instrumental|"
             "remix|ost)(?![a-z0-9])"
                                                         options:0 error:nil];
    });
    NSString *lower = title.lowercaseString;
    for (NSString *token in tokens) {
        if ([lower containsString:token]) return YES;
    }
    if ([latinTokens firstMatchInString:title options:0 range:NSMakeRange(0, title.length)]) return YES;

    // “歌手 - 歌名”“歌手-歌名”是最主流的写法（B 站搬运/修复视频和 YouTube 官方视频都这样起名）。
    // 普通视频偶尔也会命中，只是多查一次歌词，是否显示仍由歌手/标题匹配决定
    for (NSString *separator in @[@" - ", @" – ", @" — ", @"－", @"-", @"–", @"—"]) {
        NSRange range = [title rangeOfString:separator];
        if (range.location == NSNotFound) continue;
        NSString *left = [title substringToIndex:range.location];
        NSString *right = [title substringFromIndex:NSMaxRange(range)];
        left = LyricsTrimSeparators(left);
        right = LyricsTrimSeparators(right);
        if (left.length >= 1 && left.length <= 24 && right.length >= 1 && right.length <= 24) {
            return YES;
        }
    }
    return NO;
}

static double LyricsMatchScore(NSString *candidateTitle, NSString *candidateArtist,
                               double candidateDuration,
                               NSArray<NSString *> *wantedTitles, NSString *wantedArtist,
                               double wantedDuration) {
    double titleScore = 0;
    for (NSString *wanted in wantedTitles) {
        if (wanted.length) titleScore = MAX(titleScore, LyricsTitleSimilarity(candidateTitle, wanted));
    }
    if (titleScore < 0.7) return 0;

    NSString *wantArtist = LyricsNormalized(wantedArtist);
    NSString *candArtist = LyricsNormalized(candidateArtist);
    double artistBonus = 0;
    if (wantArtist.length && candArtist.length) {
        if ([wantArtist isEqualToString:candArtist]) artistBonus = 0.2;
        else if ([wantArtist containsString:candArtist] || [candArtist containsString:wantArtist]) artistBonus = 0.1;
    }
    // 视频标题只是部分包含歌名（覆盖率不到 80%）时必须有歌手佐证：
    // 要么系统上报的歌手对得上，要么视频标题里明确提到了歌词库条目的歌手。
    // 普通视频标题里碰巧出现一个短歌名，再叠加“时长接近”的加分，
    // 就会把非音乐视频错配成某首歌；宁可没有歌词，也不显示错的
    BOOL artistInTitle = NO;
    if (candArtist.length >= 2) {
        for (NSString *wanted in wantedTitles) {
            if ([LyricsNormalized(wanted) containsString:candArtist]) {
                artistInTitle = YES;
                break;
            }
        }
    }
    if (titleScore < 0.9 && artistBonus <= 0 && !artistInTitle &&
        !LyricsCandidateExtendsWanted(candidateTitle, wantedTitles)) {
        return 0;
    }

    double score = titleScore + artistBonus;
    if (wantedDuration > 0 && candidateDuration > 0) {
        double diff = fabs(wantedDuration - candidateDuration);
        if (diff <= 3) score += 0.3;
        else if (diff <= 8) score += 0.15;
        else if (diff > 30) score -= 0.4;
        // 9–30 秒差得不多但可能是另一个版本：降权，让时长更接近的候选胜出
        else score -= 0.1;
    }
    return score;
}

// 并行查询后的候选比较：分数差距超过 0.1 时以分数为准；
// 分数接近时带逐词时间的版本优先；再相同则按 Lyrics Sources 的顺序（靠前优先）
static BOOL LyricsCandidateBetter(double score, BOOL wordTiming, NSUInteger index,
                                  double bestScore, BOOL bestWordTiming, NSUInteger bestIndex) {
    if (bestScore < 0) return YES;
    if (score > bestScore + 0.1) return YES;
    if (score < bestScore - 0.1) return NO;
    if (wordTiming != bestWordTiming) return wordTiming;
    return index < bestIndex;
}

// 手动搜索时视频标题通常和歌名完全不同，不能再用标题相似度否决；
// 只按歌手和时长做加减分，接受源返回的靠前候选
static double LyricsManualMatchScore(NSString *candidateArtist, double candidateDuration,
                                     NSString *wantedArtist, double wantedDuration) {
    double score = 0.5;
    NSString *wantArtist = LyricsNormalized(wantedArtist);
    NSString *candArtist = LyricsNormalized(candidateArtist);
    if (wantArtist.length && candArtist.length) {
        if ([wantArtist isEqualToString:candArtist]) score += 0.2;
        else if ([wantArtist containsString:candArtist] || [candArtist containsString:wantArtist]) score += 0.1;
    }
    if (wantedDuration > 0 && candidateDuration > 0) {
        double diff = fabs(wantedDuration - candidateDuration);
        if (diff <= 3) score += 0.3;
        else if (diff <= 8) score += 0.15;
        else if (diff > 30) score -= 0.2;
    }
    return score;
}

static NSURL *LyricsURL(NSString *host, NSString *path, NSArray<NSURLQueryItem *> *items) {
    NSURLComponents *components = [[NSURLComponents alloc] init];
    components.scheme = @"https";
    components.host = host;
    components.path = path;
    components.queryItems = items;
    return components.URL;
}

// 歌词接口标识，跟随应用版本，避免升级后仍上报旧版本号
static NSString *LyricsUserAgent(void) {
    static NSString *agent;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *version = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?";
        agent = [NSString stringWithFormat:@"TouchBarPlayer/%@ (macOS)", version];
    });
    return agent;
}

static NSString *LyricsFormEscape(NSString *text) {
    NSMutableCharacterSet *allowed = [[NSCharacterSet URLQueryAllowedCharacterSet] mutableCopy];
    [allowed removeCharactersInString:@"&+=#?"];
    return [(text ?: @"") stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: text;
}

// 逐字符时间表：优先跟随增强 LRC 的逐词标签，没有标签时按行时长均分。
// 返回长度 = 字符数 + 1，最后一项是行尾。
static NSArray<NSNumber *> *LyricsCharacterTimes(LyricsLine *line, double span) {
    NSString *text = line.text ?: @"";
    NSUInteger length = text.length;
    if (!length) return nil;
    if (!(span > 0.01)) span = 0.05;
    NSMutableArray<NSNumber *> *times = [NSMutableArray arrayWithCapacity:length + 1];

    NSArray<NSNumber *> *wordTimes = line.wordTimes;
    NSArray<NSNumber *> *wordIndices = line.wordIndices;
    if (wordTimes.count >= 2 && wordIndices.count == wordTimes.count) {
        NSMutableArray<NSNumber *> *anchorChars = [NSMutableArray arrayWithObject:@0];
        NSMutableArray<NSNumber *> *anchorTimes = [NSMutableArray arrayWithObject:@0];
        double previousTime = 0;
        for (NSUInteger i = 0; i < wordTimes.count; i++) {
            NSUInteger index = MIN(wordIndices[i].unsignedIntegerValue, length);
            double time = MIN(MAX(wordTimes[i].doubleValue, previousTime), span);
            previousTime = time;
            if (index == 0) {
                anchorTimes[0] = @(time);
                continue;
            }
            if (index == anchorChars.lastObject.unsignedIntegerValue) {
                anchorTimes[anchorTimes.count - 1] = @(time);
                continue;
            }
            [anchorChars addObject:@(index)];
            [anchorTimes addObject:@(time)];
        }
        if (anchorChars.lastObject.unsignedIntegerValue < length) {
            // 没有行尾标签：最后一个字补齐到行尾
            [anchorChars addObject:@(length)];
            [anchorTimes addObject:@(span)];
        }
        // 行尾标签（如 <t1>word<t2>）本身就是最后一个字的完成时间，保留它
        NSUInteger anchor = 0;
        for (NSUInteger i = 0; i <= length; i++) {
            while (anchor + 1 < anchorChars.count &&
                   anchorChars[anchor + 1].unsignedIntegerValue < i) {
                anchor++;
            }
            NSUInteger c0 = anchorChars[anchor].unsignedIntegerValue;
            NSUInteger c1 = anchor + 1 < anchorChars.count ? anchorChars[anchor + 1].unsignedIntegerValue : length;
            double t0 = anchorTimes[anchor].doubleValue;
            double t1 = anchor + 1 < anchorTimes.count ? anchorTimes[anchor + 1].doubleValue : span;
            double value;
            if (i <= c0 || c1 <= c0) value = t0;
            else value = t0 + (t1 - t0) * (double)(i - c0) / (double)(c1 - c0);
            [times addObject:@(MAX(0.0, MIN(value, span)))];
        }
        double previous = 0;
        for (NSUInteger i = 0; i <= length; i++) {
            double value = MAX(previous, times[i].doubleValue);
            times[i] = @(value);
            previous = value;
        }
        return times;
    }

    for (NSUInteger i = 0; i <= length; i++) {
        [times addObject:@(span * (double)i / (double)length)];
    }
    return times;
}

// 每个字符边界的横向位置：用 CoreText 一次排版后按索引取偏移，O(N) 完成；
// 组合字符（emoji 代理对）内部位置沿用簇起点宽度，不产生假字形宽度跳变。
static NSArray<NSNumber *> *LyricsCharacterWidths(NSString *text, NSDictionary *attributes) {
    NSUInteger length = text.length;
    if (!length) return @[@0];
    NSMutableArray<NSNumber *> *widths = [NSMutableArray arrayWithCapacity:length + 1];
    for (NSUInteger i = 0; i <= length; i++) [widths addObject:@0];

    CFAttributedStringRef attrString =
        CFAttributedStringCreate(NULL, (__bridge CFStringRef)text, (__bridge CFDictionaryRef)attributes);
    CTLineRef ctLine = attrString ? CTLineCreateWithAttributedString(attrString) : NULL;
    if (attrString) CFRelease(attrString);
    if (!ctLine) {
        CGFloat total = [text sizeWithAttributes:attributes].width;
        for (NSUInteger i = 0; i <= length; i++) {
            widths[i] = @(total * (double)i / (double)length);
        }
        return widths;
    }

    CGFloat lastX = 0;
    NSRange cursor = NSMakeRange(0, 0);
    while (cursor.location < length) {
        cursor = [text rangeOfComposedCharacterSequenceAtIndex:cursor.location];
        NSUInteger start = MIN(cursor.location, length);
        CGFloat x = (CGFloat)CTLineGetOffsetForStringIndex(ctLine, (CFIndex)start, NULL);
        if (x >= lastX) lastX = x;
        widths[start] = @(lastX);
        // 代理对/组合序列内部下标填同一宽度（单调不减），末尾边界由下一轮或行尾赋值
        for (NSUInteger k = start + 1; k < NSMaxRange(cursor) && k < length; k++) {
            widths[k] = @(lastX);
        }
        cursor.location = NSMaxRange(cursor);
        cursor.length = 0;
    }
    CGFloat endX = (CGFloat)CTLineGetOffsetForStringIndex(ctLine, (CFIndex)length, NULL);
    widths[length] = @(MAX(lastX, endX));
    CFRelease(ctLine);
    return widths;
}

static double LyricsWidthAtTime(NSArray<NSNumber *> *times, NSArray<NSNumber *> *widths, double time) {
    NSUInteger count = MIN(times.count, widths.count);
    if (count < 2) return 0;
    if (time <= times[0].doubleValue) return widths[0].doubleValue;
    for (NSUInteger i = 0; i + 1 < count; i++) {
        double start = times[i].doubleValue;
        double end = times[i + 1].doubleValue;
        if (time <= end) {
            if (end <= start) return widths[i + 1].doubleValue;
            double fraction = (time - start) / (end - start);
            return widths[i].doubleValue + (widths[i + 1].doubleValue - widths[i].doubleValue) * fraction;
        }
    }
    return widths[count - 1].doubleValue;
}

// 唱过部分的文字覆盖层：整行用高亮色绘制，由 progressMask 的宽度遮罩逐步露出
@interface LyricsSungView : NSView
@property (nonatomic, copy) NSString *text;
@property (nonatomic, strong) NSFont *font;
@end

@implementation LyricsSungView

- (BOOL)isFlipped { return YES; }
- (NSView *)hitTest:(NSPoint)point { return nil; }

- (void)setText:(NSString *)text {
    _text = [text copy];
    self.needsDisplay = YES;
}

- (void)setFont:(NSFont *)font {
    _font = font;
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    if (!self.text.length) return;
    NSDictionary *attributes = @{
        NSFontAttributeName: self.font ?: [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: [NSColor labelColor],
    };
    [self.text drawAtPoint:NSZeroPoint withAttributes:attributes];
}

@end

// 歌词显示：未唱部分半透明，唱过部分不透明；行内进度用 CALayer 关键帧动画驱动
// （LyricsX 的 KaraokeLabel 同款做法），由系统按屏幕刷新率插值，不再定时重绘。
@interface LyricsLineView : NSView
@property (nonatomic, copy) NSString *previousText;
@property (nonatomic, copy) NSString *nextText;
@property (nonatomic, assign) BOOL showsContextLines;
// 控制条上同一块区域兼作进度条：底部一条细线，横向拖动 seek
@property (nonatomic, assign) BOOL showsProgress;
@property (nonatomic, assign) double progress;
@property (nonatomic, assign) double mediaDuration;
@property (nonatomic, assign, readonly) BOOL scrubbing;
// 面板三行歌词各自的时间；< 0 表示该行不存在
@property (nonatomic, assign) double previousTime;
@property (nonatomic, assign) double currentTime;
@property (nonatomic, assign) double nextTime;
// 加载中/无歌词时的占位文案（只用于面板）
@property (nonatomic, copy) NSString *emptyText;
// 控制条没有媒体时的占位文案；为空时仍显示默认的 ♪
@property (nonatomic, copy) NSString *placeholderText;
@property (nonatomic, copy) void (^onSeekToTime)(double time);
- (void)beginScrubbingAtRatio:(double)ratio;
- (void)updateScrubbingToRatio:(double)ratio;
- (void)endScrubbing;
- (void)updateWithPrevious:(NSString *)previous next:(NSString *)next;
- (void)displayLine:(LyricsLine *)line
            lineEnd:(double)lineEnd
           position:(double)position
            playing:(BOOL)playing
               rate:(double)rate;
- (void)clearCurrentLine;
- (void)resetProgressAnimation;
@end

@interface LyricsLineView ()
@property (nonatomic, strong) LyricsLine *currentLine;
@property (nonatomic, strong) LyricsSungView *sungView;
@property (nonatomic, strong) CALayer *progressMask;
@property (nonatomic, strong) NSFont *karaokeFont;
@property (nonatomic, assign) NSPoint textPoint;
@property (nonatomic, assign) NSSize textSize;
@property (nonatomic, copy) NSArray<NSNumber *> *charTimes;
@property (nonatomic, copy) NSArray<NSNumber *> *charWidths;
@property (nonatomic, assign) double lineSpan;
@property (nonatomic, assign) NSTimeInterval anchorWallTime;
@property (nonatomic, assign) double anchorLyricTime;
@property (nonatomic, assign) double anchorRate;
@property (nonatomic, assign) BOOL progressScheduled;
@property (nonatomic, assign) BOOL pausedDisplay;
@property (nonatomic, assign, readwrite) BOOL scrubbing;
@property (nonatomic, assign) double scrubRatio;
@end

@implementation LyricsLineView

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        self.wantsLayer = YES;
        // 防止降到 10pt 仍超宽的长歌词向两侧溢出压到相邻控件
        self.layer.masksToBounds = YES;
        _sungView = [[LyricsSungView alloc] initWithFrame:NSZeroRect];
        _sungView.wantsLayer = YES;
        _sungView.hidden = YES;
        [self addSubview:_sungView];
        _progressMask = [CALayer layer];
        _progressMask.backgroundColor = [NSColor whiteColor].CGColor;
        _progressMask.anchorPoint = CGPointMake(0, 0);
        _progressMask.position = CGPointZero;
        _progressMask.bounds = CGRectZero;
        _sungView.layer.mask = _progressMask;
        _anchorRate = 1.0;
    }
    return self;
}

- (BOOL)isFlipped { return YES; }

static BOOL LyricsStringsEqual(NSString *a, NSString *b) {
    return a == b || (a && b && [a isEqualToString:b]);
}

- (void)setPreviousText:(NSString *)text {
    if (LyricsStringsEqual(_previousText, text)) return;
    _previousText = [text copy];
    self.needsDisplay = YES;
}

- (void)setNextText:(NSString *)text {
    if (LyricsStringsEqual(_nextText, text)) return;
    _nextText = [text copy];
    self.needsDisplay = YES;
}

- (void)setShowsContextLines:(BOOL)shows {
    _showsContextLines = shows;
    self.needsDisplay = YES;
    [self.window invalidateCursorRectsForView:self];
}

- (void)setShowsProgress:(BOOL)shows {
    if (_showsProgress == shows) return;
    _showsProgress = shows;
    self.needsDisplay = YES;
    [self.window invalidateCursorRectsForView:self];
}

- (void)setProgress:(double)progress {
    progress = MAX(0, MIN(1, progress));
    if (fabs(progress - _progress) < 0.000001) return;
    _progress = progress;
    if (self.showsProgress && !self.scrubbing) {
        // 只让底部进度线失效：每 0.5 秒一次的位置更新不再重排、重绘整行歌词文字
        [self setNeedsDisplayInRect:[self progressTrackRect]];
    }
}

- (void)setMediaDuration:(double)duration {
    if (fabs(duration - _mediaDuration) < 0.001) return;
    _mediaDuration = duration;
    // 时长从有到无（切到直播）时把旧进度线擦掉
    self.needsDisplay = YES;
    [self.window invalidateCursorRectsForView:self];
}

- (void)setEmptyText:(NSString *)text {
    if (LyricsStringsEqual(_emptyText, text)) return;
    _emptyText = [text copy];
    self.needsDisplay = YES;
}

- (void)setPlaceholderText:(NSString *)text {
    if (LyricsStringsEqual(_placeholderText, text)) return;
    _placeholderText = [text copy];
    self.needsDisplay = YES;
}

- (void)setPreviousTime:(double)time {
    if (fabs(time - _previousTime) < 0.001) return;
    _previousTime = time;
    [self.window invalidateCursorRectsForView:self];
}

- (void)setCurrentTime:(double)time {
    if (fabs(time - _currentTime) < 0.001) return;
    _currentTime = time;
    [self.window invalidateCursorRectsForView:self];
}

- (void)setNextTime:(double)time {
    if (fabs(time - _nextTime) < 0.001) return;
    _nextTime = time;
    [self.window invalidateCursorRectsForView:self];
}

- (void)updateWithPrevious:(NSString *)previous next:(NSString *)next {
    self.previousText = previous;
    self.nextText = next;
}

static void LyricsDrawContextLine(NSString *text, NSRect rect) {
    if (!text.length) return;
    NSMutableParagraphStyle *style = [[NSMutableParagraphStyle alloc] init];
    style.alignment = NSTextAlignmentCenter;
    style.lineBreakMode = NSLineBreakByTruncatingTail;
    NSDictionary *attributes = @{
        NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: [[NSColor labelColor] colorWithAlphaComponent:0.62],
        NSParagraphStyleAttributeName: style,
    };
    CGFloat height = ceil([text sizeWithAttributes:attributes].height) + 2;
    NSRect drawRect = NSMakeRect(rect.origin.x, rect.origin.y + (rect.size.height - height) / 2,
                                 rect.size.width, height);
    [text drawInRect:drawRect withAttributes:attributes];
}

- (NSRect)currentTextRect {
    if (self.showsContextLines) {
        return NSMakeRect(8, 28, self.bounds.size.width - 16, 56);
    }
    // 控制条底部留出进度线的空间
    CGFloat height = self.showsProgress ? MAX(self.bounds.size.height - 6, 0) : self.bounds.size.height;
    return NSMakeRect(6, 0, self.bounds.size.width - 12, height);
}

- (void)rebuildLayout {
    LyricsLine *line = self.currentLine;
    NSString *text = line.text;
    NSRect rect = [self currentTextRect];
    self.charTimes = nil;
    self.charWidths = nil;
    if (!text.length || rect.size.width <= 0 || rect.size.height <= 0) {
        self.sungView.hidden = YES;
        self.sungView.text = @"";
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self.progressMask.bounds = CGRectZero;
        [CATransaction commit];
        self.needsDisplay = YES;
        return;
    }

    CGFloat size = 15.0;
    NSFont *font = nil;
    NSSize textSize = NSZeroSize;
    while (YES) {
        font = [NSFont systemFontOfSize:size weight:NSFontWeightSemibold];
        textSize = [text sizeWithAttributes:@{NSFontAttributeName: font}];
        if (textSize.width <= rect.size.width || size <= 10.0) break;
        size -= 0.5;
    }
    self.karaokeFont = font;
    self.textSize = textSize;
    self.textPoint = NSMakePoint(rect.origin.x + (rect.size.width - textSize.width) / 2,
                                 rect.origin.y + (rect.size.height - textSize.height) / 2);
    self.sungView.font = font;
    self.sungView.text = text;
    self.sungView.frame = NSMakeRect(self.textPoint.x, self.textPoint.y, textSize.width, textSize.height);
    self.sungView.hidden = NO;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.progressMask.bounds = CGRectMake(0, 0, 0, textSize.height);
    [CATransaction commit];
    self.charWidths = LyricsCharacterWidths(text, @{NSFontAttributeName: font});
    self.charTimes = LyricsCharacterTimes(line, self.lineSpan);
    self.needsDisplay = YES;
}

- (NSRect)progressTrackRect {
    CGFloat width = self.bounds.size.width;
    CGFloat height = self.bounds.size.height;
    // 平时也保持足够粗，拖动时再明显加粗
    CGFloat trackHeight = self.scrubbing ? 6.0 : 3.5;
    CGFloat bottomInset = self.scrubbing ? 7.5 : 5.0;
    return NSMakeRect(8, height - bottomInset, MAX(width - 16, 0), trackHeight);
}

- (void)drawProgressLine {
    if (!self.showsProgress || self.mediaDuration <= 0) return;
    NSRect track = [self progressTrackRect];
    if (track.size.width <= 0) return;
    CGFloat radius = track.size.height / 2;
    NSBezierPath *background = [NSBezierPath bezierPathWithRoundedRect:track xRadius:radius yRadius:radius];
    [[[NSColor labelColor] colorWithAlphaComponent:self.scrubbing ? 0.35 : 0.25] setFill];
    [background fill];

    double ratio = self.scrubbing ? self.scrubRatio : self.progress;
    ratio = MAX(0, MIN(1, ratio));
    CGFloat fillWidth = track.size.width * ratio;
    if (fillWidth > 0.5) {
        NSRect fillRect = NSMakeRect(track.origin.x, track.origin.y, fillWidth, track.size.height);
        NSBezierPath *fill = [NSBezierPath bezierPathWithRoundedRect:fillRect xRadius:radius yRadius:radius];
        [[[NSColor labelColor] colorWithAlphaComponent:self.scrubbing ? 1.0 : 0.9] setFill];
        [fill fill];
    }
    if (self.scrubbing) {
        CGFloat centerX = track.origin.x + fillWidth;
        CGFloat centerY = NSMidY(track);
        CGFloat knobRadius = 4.5;
        NSBezierPath *knob = [NSBezierPath bezierPathWithOvalInRect:
                              NSMakeRect(centerX - knobRadius, centerY - knobRadius,
                                         knobRadius * 2, knobRadius * 2)];
        [[NSColor labelColor] setFill];
        [knob fill];
    }
}

- (void)drawScrubText {
    double ratio = MAX(0, MIN(1, self.scrubRatio));
    NSString *text = [NSString stringWithFormat:@"%@ / %@",
                      TimeText(ratio * self.mediaDuration), TimeText(self.mediaDuration)];
    NSDictionary *attributes = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:16 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: [NSColor labelColor],
    };
    NSSize size = [text sizeWithAttributes:attributes];
    NSRect rect = [self currentTextRect];
    [text drawAtPoint:NSMakePoint(rect.origin.x + (rect.size.width - size.width) / 2,
                                  rect.origin.y + (rect.size.height - size.height) / 2)
       withAttributes:attributes];
}

- (void)drawEmptyText {
    if (!self.emptyText.length) return;
    NSDictionary *attributes = @{
        NSFontAttributeName: [NSFont systemFontOfSize:12 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: [NSColor secondaryLabelColor],
    };
    NSSize size = [self.emptyText sizeWithAttributes:attributes];
    [self.emptyText drawAtPoint:NSMakePoint((self.bounds.size.width - size.width) / 2,
                                            (self.bounds.size.height - size.height) / 2)
                 withAttributes:attributes];
}

- (void)drawRect:(NSRect)dirtyRect {
    CGFloat width = self.bounds.size.width;
    CGFloat height = self.bounds.size.height;
    if (self.showsProgress && self.scrubbing) {
        [self drawScrubText];
        [self drawProgressLine];
        return;
    }
    // 进度线单独失效时（控制条每 0.5 秒一次）跳过文字绘制，只在换行或布局变化时重画文字
    BOOL drawsText = self.showsContextLines || NSIntersectsRect(dirtyRect, [self currentTextRect]);
    if (!self.currentLine.text.length) {
        if (self.showsContextLines) {
            // 面板里没有当前行时（前奏/加载中）画上下文或占位文案
            if (self.emptyText.length) {
                [self drawEmptyText];
            } else {
                LyricsDrawContextLine(self.previousText, NSMakeRect(8, 2, width - 16, 20));
                LyricsDrawContextLine(self.nextText, NSMakeRect(8, 88, width - 16, 20));
            }
            [self drawProgressLine];
            return;
        }
        if (drawsText) {
            // 控制条空闲时显示提示文案，前奏/无歌词时保留音符占位
            BOOL idle = self.placeholderText.length > 0;
            NSString *placeholder = idle ? self.placeholderText : @"♪";
            NSDictionary *attributes = @{
                NSFontAttributeName: [NSFont systemFontOfSize:idle ? 13.0 : 16.0 weight:NSFontWeightMedium],
                NSForegroundColorAttributeName: idle ? [NSColor secondaryLabelColor] : [NSColor tertiaryLabelColor],
            };
            NSSize size = [placeholder sizeWithAttributes:attributes];
            [placeholder drawAtPoint:NSMakePoint((width - size.width) / 2, (height - size.height) / 2)
                      withAttributes:attributes];
        }
        [self drawProgressLine];
        return;
    }
    if (self.showsContextLines) {
        LyricsDrawContextLine(self.previousText, NSMakeRect(8, 2, width - 16, 20));
        LyricsDrawContextLine(self.nextText, NSMakeRect(8, 88, width - 16, 20));
    }
    if (drawsText && self.karaokeFont) {
        NSDictionary *unsungAttributes = @{
            NSFontAttributeName: self.karaokeFont,
            NSForegroundColorAttributeName: [[NSColor labelColor] colorWithAlphaComponent:0.35],
        };
        [self.currentLine.text drawAtPoint:self.textPoint withAttributes:unsungAttributes];
    }
    [self drawProgressLine];
}

- (double)seekTimeForY:(CGFloat)y {
    if (y < 25) return self.previousTime;
    if (y < 86) return self.currentTime;
    return self.nextTime;
}

// 控制条：触摸由覆盖在歌词上的 NSSlider 接收，歌词只负责显示；
// 面板：点击三行歌词跳到对应时间
- (NSView *)hitTest:(NSPoint)point {
    if (self.showsProgress) return nil;
    return [super hitTest:point];
}

- (void)mouseUp:(NSEvent *)event {
    if (self.showsProgress) return;
    if (self.showsContextLines) {
        NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
        double time = [self seekTimeForY:point.y];
        if (time >= 0 && self.onSeekToTime) self.onSeekToTime(time);
    }
}

- (void)beginScrubbingAtRatio:(double)ratio {
    self.scrubbing = YES;
    self.scrubRatio = MAX(0, MIN(1, ratio));
    self.sungView.hidden = YES;
    self.needsDisplay = YES;
}

- (void)updateScrubbingToRatio:(double)ratio {
    if (!self.scrubbing) return;
    double value = MAX(0, MIN(1, ratio));
    if (fabs(value - self.scrubRatio) < 0.0005) return;
    self.scrubRatio = value;
    self.needsDisplay = YES;
}

- (void)endScrubbing {
    if (!self.scrubbing) return;
    self.scrubbing = NO;
    self.sungView.hidden = self.currentLine.text.length == 0;
    self.needsDisplay = YES;
}

- (void)resetCursorRects {
    [super resetCursorRects];
    if (self.showsProgress) {
        if (self.mediaDuration > 0) {
            [self addCursorRect:self.bounds cursor:NSCursor.resizeLeftRightCursor];
        }
        return;
    }
    if (!self.showsContextLines) return;
    CGFloat width = self.bounds.size.width;
    if (self.previousTime >= 0) {
        [self addCursorRect:NSMakeRect(8, 2, width - 16, 20) cursor:NSCursor.pointingHandCursor];
    }
    if (self.currentTime >= 0) {
        [self addCursorRect:NSMakeRect(8, 28, width - 16, 56) cursor:NSCursor.pointingHandCursor];
    }
    if (self.nextTime >= 0) {
        [self addCursorRect:NSMakeRect(8, 88, width - 16, 20) cursor:NSCursor.pointingHandCursor];
    }
}

// 触控栏和面板都希望第一次点击就生效，不需要先激活窗口
- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return self.showsProgress || self.showsContextLines;
}

- (void)showStaticProgressAtElapsed:(double)elapsed position:(double)position rate:(double)rate {
    [self.progressMask removeAnimationForKey:@"sweep"];
    double width = LyricsWidthAtTime(self.charTimes, self.charWidths, elapsed);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.progressMask.bounds = CGRectMake(0, 0, width, self.textSize.height);
    [CATransaction commit];
    self.anchorLyricTime = position;
    self.anchorWallTime = CACurrentMediaTime();
    self.anchorRate = rate > 0 ? rate : 1.0;
    self.progressScheduled = YES;
}

- (void)installSweepAtElapsed:(double)elapsed rate:(double)rate {
    [self.progressMask removeAnimationForKey:@"sweep"];
    self.progressScheduled = YES;
    self.pausedDisplay = NO;

    double span = self.lineSpan;
    double clamped = MIN(MAX(elapsed, 0), span);
    double rateClamped = rate > 0 ? rate : 1.0;
    CGFloat totalWidth = self.textSize.width;
    CGFloat startWidth = (CGFloat)LyricsWidthAtTime(self.charTimes, self.charWidths, clamped);
    double remaining = span - clamped;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (remaining <= 0.01 || totalWidth - startWidth < 0.5) {
        self.progressMask.bounds = CGRectMake(0, 0, totalWidth, self.textSize.height);
        // 句间空档锚点跟随真实 position（不截断到行尾），否则 expected 落后触发每 tick 重装
        self.anchorLyricTime = self.currentLine.time + elapsed;
        self.anchorWallTime = CACurrentMediaTime();
        self.anchorRate = rateClamped;
        [CATransaction commit];
        return;
    }

    self.progressMask.bounds = CGRectMake(0, 0, startWidth, self.textSize.height);
    [CATransaction commit];
    NSMutableArray<NSNumber *> *keyTimes = [NSMutableArray arrayWithObject:@0];
    NSMutableArray<NSNumber *> *values = [NSMutableArray arrayWithObject:@(startWidth)];
    for (NSUInteger i = 0; i < self.charTimes.count && i < self.charWidths.count; i++) {
        double time = self.charTimes[i].doubleValue;
        if (time <= clamped + 0.001) continue;
        double keyTime = MIN(MAX((time - clamped) / remaining, 0), 1);
        if (keyTime <= keyTimes.lastObject.doubleValue + 0.0005) continue;
        [keyTimes addObject:@(keyTime)];
        [values addObject:@(self.charWidths[i].doubleValue)];
    }
    if (keyTimes.count < 2) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self.progressMask.bounds = CGRectMake(0, 0, totalWidth, self.textSize.height);
        [CATransaction commit];
        self.anchorLyricTime = self.currentLine.time + elapsed;
        self.anchorWallTime = CACurrentMediaTime();
        self.anchorRate = rateClamped;
        return;
    }

    CAKeyframeAnimation *animation = [CAKeyframeAnimation animationWithKeyPath:@"bounds.size.width"];
    animation.values = values;
    animation.keyTimes = keyTimes;
    animation.duration = remaining / rateClamped;
    animation.calculationMode = kCAAnimationLinear;
    animation.fillMode = kCAFillModeForwards;
    animation.removedOnCompletion = NO;
    [self.progressMask addAnimation:animation forKey:@"sweep"];

    self.anchorLyricTime = self.currentLine.time + clamped;
    self.anchorWallTime = CACurrentMediaTime();
    self.anchorRate = rateClamped;
}

- (void)displayLine:(LyricsLine *)line
            lineEnd:(double)lineEnd
           position:(double)position
            playing:(BOOL)playing
               rate:(double)rate {
    // 正在拖动进度时不换行，避免歌词盖住拖动时间
    if (self.scrubbing) return;
    double span = MAX(lineEnd - line.time, 0.05);
    BOOL lineChanged = (line != self.currentLine);
    BOOL spanChanged = fabs(span - self.lineSpan) > 0.05;
    if (lineChanged || spanChanged) {
        self.currentLine = line;
        self.lineSpan = span;
        [self rebuildLayout];
        self.progressScheduled = NO;
        self.pausedDisplay = NO;
    }
    if (!self.charTimes.count) return;

    double elapsed = position - line.time;

    if (!playing) {
        // 暂停/seeking：停在当前进度，不再跟随系统时间
        if (self.pausedDisplay && !lineChanged && fabs(position - self.anchorLyricTime) < 0.05) return;
        [self showStaticProgressAtElapsed:elapsed position:position rate:rate];
        self.pausedDisplay = YES;
        return;
    }
    BOOL resumed = self.pausedDisplay;
    self.pausedDisplay = NO;

    NSTimeInterval now = CACurrentMediaTime();
    double expected = self.anchorLyricTime + (now - self.anchorWallTime) * self.anchorRate;
    // 0.3 秒：页面倍速/位置一有偏差就重装动画，宁可轻微跳一下也不让整句持续对不上
    BOOL needsReanchor = lineChanged || resumed || !self.progressScheduled ||
                         fabs(rate - self.anchorRate) > 0.001 ||
                         fabs(position - expected) > 0.3;
    if (!needsReanchor) return;
    [self installSweepAtElapsed:elapsed rate:rate];
}

- (void)clearCurrentLine {
    [self.progressMask removeAnimationForKey:@"sweep"];
    self.currentLine = nil;
    self.charTimes = nil;
    self.charWidths = nil;
    self.progressScheduled = NO;
    self.pausedDisplay = NO;
    self.scrubbing = NO;
    self.sungView.hidden = YES;
    self.sungView.text = @"";
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.progressMask.bounds = CGRectZero;
    [CATransaction commit];
    self.needsDisplay = YES;
}

- (void)resetProgressAnimation {
    [self.progressMask removeAnimationForKey:@"sweep"];
    self.progressScheduled = NO;
    self.pausedDisplay = NO;
}

@end

// 覆盖在歌词上的透明滑块。NSSliderCell 的 tracking 是可靠的拖动生命周期：
// 触控栏不一定派发 mouseDown/mouseUp，也不保证连续 action，但拖动一定走 cell tracking。
@interface ScrubSliderCell : NSSliderCell
@property (nonatomic, copy) void (^onBegin)(void);
@property (nonatomic, copy) void (^onChange)(double ratio);
@property (nonatomic, copy) void (^onEnd)(void);
@end

@implementation ScrubSliderCell

- (BOOL)startTrackingAt:(NSPoint)startPoint inView:(NSView *)controlView {
    BOOL result = [super startTrackingAt:startPoint inView:controlView];
    if (self.onBegin) self.onBegin();
    if (self.onChange) self.onChange(self.doubleValue);
    return result;
}

- (BOOL)continueTracking:(NSPoint)lastPoint at:(NSPoint)currentPoint inView:(NSView *)controlView {
    BOOL result = [super continueTracking:lastPoint at:currentPoint inView:controlView];
    if (self.onChange) self.onChange(self.doubleValue);
    return result;
}

- (void)stopTracking:(NSPoint)lastPoint at:(NSPoint)stopPoint inView:(NSView *)controlView mouseIsUp:(BOOL)flag {
    [super stopTracking:lastPoint at:stopPoint inView:controlView mouseIsUp:flag];
    if (self.onEnd) self.onEnd();
}

@end

@interface ScrubSlider : NSSlider
@end

@implementation ScrubSlider

+ (Class)cellClass { return [ScrubSliderCell class]; }

@end

@interface AppDelegate : NSObject <NSApplicationDelegate, NSTouchBarDelegate, NSMenuDelegate, NSPopoverDelegate>
@property (nonatomic, strong) NSTouchBar *bar;
@property (nonatomic, strong) NSCustomTouchBarItem *controlStripItem;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSCustomTouchBarItem *> *touchBarItems;
@property (nonatomic, strong) NSButton *playButton;
@property (nonatomic, strong) NSButton *speedButton;
@property (nonatomic, strong) NSButton *prevButton;
@property (nonatomic, strong) NSButton *backButton;
@property (nonatomic, strong) NSButton *forwardButton;
@property (nonatomic, strong) NSButton *nextButton;
@property (nonatomic, assign) double rate;
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSMenu *statusMenu;
@property (nonatomic, strong) NSPopover *popover;
@property (nonatomic, strong) NSRunningApplication *appBeforePopover;
@property (nonatomic, assign) BOOL suppressPopoverFocusRestore;
@property (nonatomic, strong) NSTextField *popoverTitle;
@property (nonatomic, strong) NSTextField *popoverArtist;
@property (nonatomic, strong) NSTextField *popoverTimeLeft;
@property (nonatomic, strong) NSTextField *popoverTimeRight;
@property (nonatomic, strong) NSImageView *popoverArtwork;
@property (nonatomic, strong) ProgressBarView *popoverProgress;
@property (nonatomic, strong) NSButton *popoverPlayButton;
@property (nonatomic, strong) NSButton *popoverSpeedButton;
@property (nonatomic, strong) NSButton *popoverPrevButton;
@property (nonatomic, strong) NSButton *popoverNextButton;
@property (nonatomic, strong) NSButton *popoverBackButton;
@property (nonatomic, strong) NSButton *popoverForwardButton;
@property (nonatomic, assign) BOOL popoverPlayingUI;
@property (nonatomic, assign) BOOL popoverLayoutReady;
@property (nonatomic, assign) BOOL popoverLyricsAreaShown;
@property (nonatomic, assign) NSUInteger artworkFingerprint;
@property (nonatomic, strong) NSImage *artworkImage;
@property (nonatomic, copy) NSString *artworkIdentifier;
@property (nonatomic, copy) NSString *lastContentItemIdentifier;
@property (nonatomic, copy) NSString *lastUniqueIdentifier;
@property (nonatomic, copy) NSString *fetchedArtworkTitle;
@property (nonatomic, assign) NSUInteger artworkGeneration;
@property (nonatomic, assign) NSUInteger artworkDecodeGeneration;
@property (nonatomic, assign) NSTimeInterval lastArtworkAttemptAt;
@property (nonatomic, copy) NSString *titleText;
// titleText 是否来自页面标题兜底：是则允许随页面更新或被新兜底替换，系统给的标题则不覆盖
@property (nonatomic, assign) BOOL titleIsPageFallback;
// 网页多 P / 合集里当前播放的分集标题：系统标题是整个合集时，歌词要用它来匹配
@property (nonatomic, copy) NSString *pagePartTitle;
// 分集刚切换、还没拿到页面回传的新分集标题：此时旧歌词已撤下，等页面结果再决定
@property (nonatomic, assign) BOOL pendingPartSwitch;
@property (nonatomic, strong) dispatch_queue_t artworkQueue;
@property (nonatomic, strong) NSTimer *timer;
// 已经排进 runloop 的轮询间隔：间隔没变时不重建定时器
@property (nonatomic, assign) NSTimeInterval scheduledPollInterval;
@property (nonatomic, strong) NSMenuItem *browserOnlyItem;
@property (nonatomic, strong) NSMenuItem *pageSyncItem;
@property (nonatomic, strong) NSMenu *speedPresetMenu;
@property (nonatomic, assign) BOOL presented;
// 触控栏此刻是否真的在屏幕上：presented 只表示本应用挂载过，
// 系统可能因 Fn、锁屏或其他应用接管而把控制条藏起来
@property (nonatomic, assign) BOOL barVisible;
// 显示器是否休眠：此时触控栏和状态栏都不可见，轮询只保留很低频的兜底
@property (nonatomic, assign) BOOL screenAsleep;
// 关闭箱只把控制条最小化到 Control Strip 图标；有媒体或点图标时恢复
@property (nonatomic, assign) BOOL userCollapsed;
@property (nonatomic, assign) BOOL dismissingBarInternally;
@property (nonatomic, assign) BOOL terminating;
@property (nonatomic, assign) NSTimeInterval lastPresentAt;
@property (nonatomic, assign) NSInteger missCount;
@property (nonatomic, assign) BOOL loggedKeys;
@property (nonatomic, assign) BOOL playing;
@property (nonatomic, assign) BOOL lastPlaying;
@property (nonatomic, assign) BOOL hasMedia;
@property (nonatomic, assign) double duration;
@property (nonatomic, assign) double position;
@property (nonatomic, assign) double seekTarget;
@property (nonatomic, assign) NSTimeInterval lastSeekAt;
@property (atomic, assign) NSUInteger seekRequestGeneration;
// MediaRemote may continue returning the pre-seek snapshot for more than one
// second. Keep the local seek target until the reported clock catches up.
@property (nonatomic, assign) BOOL awaitingSeekClockCatchup;
@property (nonatomic, assign) NSUInteger seekClockCatchupSamples;
@property (nonatomic, strong) NSDate *seekRequestedAt;
@property (nonatomic, strong) NSDate *lastNowPlayingTimestamp;
@property (nonatomic, assign) BOOL launchPositionRecoveryChecked;
@property (nonatomic, assign) double lastReportedElapsed;
@property (nonatomic, assign) BOOL hasLastReportedElapsed;
@property (nonatomic, assign) double pendingBackwardPosition;
@property (nonatomic, assign) NSTimeInterval pendingBackwardAt;
@property (nonatomic, strong) NSDate *pendingBackwardTimestamp;
@property (nonatomic, assign) BOOL hasPendingBackwardPosition;
@property (nonatomic, copy) NSString *projectBridgeDirectoryPath;
@property (nonatomic, assign) int projectBridgeDirectoryFD;
@property (nonatomic, strong) dispatch_source_t projectBridgeWatcher;
@property (nonatomic, copy) NSDictionary *projectBridgeState;
@property (nonatomic, assign) double projectBridgeLastAppliedUpdate;
// 显示器休眠前的墙钟毫秒：休眠期间进程不会推进播放，唤醒后忽略睡前旧锚点
@property (nonatomic, assign) double projectBridgeMinUpdatedAt;
@property (nonatomic, assign) NSTimeInterval lastPlayToggleAt;
// 触控栏播放键双击：跳到正在播放的页面；双击期间的状态用显式 Play/Pause 还原
@property (nonatomic, assign) NSUInteger playTapCount;
@property (nonatomic, assign) NSTimeInterval lastPlayTapAt;
@property (nonatomic, assign) BOOL playTapInitialPlaying;
@property (nonatomic, assign) NSTimeInterval lastPageSyncAt;
@property (atomic, assign) NSUInteger pageGeneration;
// 页面倍速反读的当前间隔：连续没变化时逐次退避，用户操作后回到 2 秒
@property (nonatomic, assign) NSTimeInterval pageSyncInterval;
@property (nonatomic, assign) BOOL pagePlaying;
// 页面播放状态的确认时间：系统恒报暂停/零速率（如抖音）时按页面状态保持稳定
@property (nonatomic, assign) NSTimeInterval pagePlayingUpdatedAt;
// 页面首次报暂停后的待确认时间戳：切集/换源瞬间的短暂 paused 不立即翻转按钮
@property (nonatomic, assign) NSTimeInterval pendingPagePauseAt;
// 系统连续报暂停的起始时间：区分“刚发生的暂停”与“持续误报的暂停”
@property (nonatomic, assign) NSTimeInterval systemPausedSince;
// 最近一次切集/换媒体时间：自动连播过渡期避免按钮闪跳
@property (nonatomic, assign) NSTimeInterval lastTrackSwitchAt;
@property (nonatomic, assign) NSTimeInterval lastClockResetAt;
@property (nonatomic, assign) double lastRawMRElapsed;
// 页面当前主 video 的观测缓存：用于识别系统 Now Playing 快照是否绑到了别的 <video>
@property (nonatomic, assign) double pageMainTime;
@property (nonatomic, assign) NSTimeInterval pageMainTimeAt;
@property (nonatomic, assign) double pageMainDuration;
@property (nonatomic, assign) BOOL pageMainPlaying;
@property (nonatomic, assign) double lastRawMRDuration;
@property (nonatomic, assign) BOOL currentMediaBridgeActive;
@property (nonatomic, assign) BOOL lastLoggedClockOverride;
@property (nonatomic, assign) NSInteger sessionTabClosedCount;
@property (nonatomic, assign) BOOL closedSessionProvenGone;
@property (nonatomic, copy) NSString *activeBrowserBundleID;
@property (nonatomic, strong) dispatch_queue_t browserJSQueue;
// 封面跳转独立排队：不和倍速同步等后台脚本抢队列
@property (nonatomic, strong) dispatch_queue_t focusTabQueue;
@property (nonatomic, strong) dispatch_queue_t mediaNotifyQueue;
@property (nonatomic, assign) BOOL pageStateSyncInFlight;
@property (nonatomic, assign) BOOL sourceQueryInFlight;
@property (nonatomic, assign) BOOL notificationsActive;
@property (nonatomic, assign) BOOL notificationPollPending;
@property (nonatomic, assign) BOOL sourceQueryRequested;
@property (nonatomic, assign) BOOL infoQueryInFlight;
@property (nonatomic, assign) NSTimeInterval infoQueryStartedAt;
@property (nonatomic, assign) NSUInteger infoQueryGeneration;
@property (nonatomic, assign) NSUInteger nowPlayingRevision;
@property (nonatomic, assign) NSTimeInterval sourceQueryStartedAt;
@property (nonatomic, assign) NSUInteger sourceQueryGeneration;
@property (nonatomic, assign) NSTimeInterval lastPollAt;
@property (nonatomic, assign) NSTimeInterval lastSourceQueryAt;
@property (nonatomic, copy) NSString *nowPlayingAppChangedNotificationName;
@property (nonatomic, assign) NSTimeInterval pausedProbeInterval;
@property (nonatomic, assign) BOOL browserControlsEnabled;
@property (nonatomic, assign) BOOL episodeControlsEnabled;
@property (nonatomic, assign) BOOL seekControlsEnabled;
@property (nonatomic, assign) NSTimeInterval lastRateScanAt;
@property (nonatomic, copy) NSString *lastRateScanKey;
// 后台的 focusTabQueue 会读取该值，atomic 避免跨线程读写竞争
@property (atomic, assign) NSUInteger focusRequestGeneration;
@property (nonatomic, assign) BOOL nowPlayingSourceKnown;
@property (nonatomic, copy) NSString *nowPlayingSourceBrowserBundleID;
@property (nonatomic, copy) NSString *nowPlayingSourceAppBundleID;
@property (nonatomic, assign) NSInteger nowPlayingSourceMissCount;
// 系统“正在播放”可能残留已经关闭的视频（Safari 关标签后不清理 Now Playing 会话）：
// 记下当前会话快照，确认是僵尸会话后按无媒体处理，直到系统上报一场新会话
@property (nonatomic, copy) NSString *currentSessionKey;
@property (nonatomic, copy) NSString *currentMediaKey;
@property (nonatomic, copy) NSString *loggedPositionSessionKey;
@property (nonatomic, copy) NSString *staleSessionKey;
// 系统报暂停但快照倍速仍是旧值的会话（百度网盘等暂停后不刷新快照）：
// 这场会话的时间戳不可信，进度改用本地时钟推进，日志也只记一次
@property (nonatomic, copy) NSString *staleClockSessionKey;
@property (nonatomic, assign) NSInteger clockOverrunCount;
@property (nonatomic, assign) NSInteger pageMissingProbeCount;
@property (nonatomic, assign) BOOL pageProbeInFlight;
@property (nonatomic, assign) NSTimeInterval lastPageProbeAt;
@property (nonatomic, strong) NSMutableSet<NSString *> *jsUnsupportedBrowsers;
@property (nonatomic, strong) NSMutableSet<NSString *> *warnedPermissionKeys;
// 运行中的应用列表缓存：一次 poll 会多次判断浏览器是否在运行，避免反复遍历
@property (nonatomic, strong) NSMutableSet<NSString *> *runningBundleIDs;
// 曾经确认在运行的来源 bundle：避免把从未出现在 GUI 列表的后台 helper 误判成“已退出”
@property (nonatomic, strong) NSMutableSet<NSString *> *seenRunningSourceBundles;
@property (nonatomic, assign) NSTimeInterval runningAppsCacheAt;
// 歌词：按曲目缓存查找结果；失败的曲目 10 分钟内不重复请求
@property (nonatomic, copy) NSString *artistText;
@property (nonatomic, strong) NSArray<LyricsLine *> *lyricsLines;
@property (nonatomic, copy) NSString *lyricsTrackKey;
@property (nonatomic, copy) NSString *lyricsCacheIdentity;
// 上次算 key 用的标题/歌手：内容没变时不再重复拼字符串
@property (nonatomic, copy) NSString *lyricsKeyTitle;
@property (nonatomic, copy) NSString *lyricsKeyArtist;
// NSCache 会在内存吃紧时自动淘汰，不用手工数条数
@property (nonatomic, strong) NSCache<NSString *, NSArray<LyricsLine *> *> *lyricsCache;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *lyricsFailures;
// 手动搜索词：按曲目记忆，覆盖默认的「歌手 + 标题」搜索
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *manualLyricsQueries;
@property (nonatomic, assign) BOOL lyricsLoading;
// 后台网络回调只读、主线程写入：atomic getter 消除跨线程数据竞争
@property (atomic, assign) NSUInteger lyricsGeneration;
// 精确换行的调度令牌：每次重新安排或状态变化都 +1，旧回调据此作废
@property (nonatomic, assign) NSUInteger lyricsTransitionToken;
// 已调度的目标行与触发时刻：tick 时同一行、时间一致就不重复排队
@property (nonatomic, assign) BOOL lyricsTransitionScheduled;
@property (nonatomic, assign) double lyricsTransitionTarget;
@property (nonatomic, assign) NSTimeInterval lyricsTransitionFireAt;
@property (nonatomic, strong) NSTimer *lyricsTimer;
@property (nonatomic, assign) NSTimeInterval lyricsTimerInterval;
// 歌词偏移缓存：高频刷新路径不再每次读 NSUserDefaults
@property (nonatomic, assign) double cachedGlobalOffset;
@property (nonatomic, assign) double cachedSongOffset;
@property (nonatomic, assign) BOOL lyricsOffsetDirty;
@property (nonatomic, assign) NSUInteger lyricsDelayEditToken;
@property (nonatomic, strong) LyricsLineView *popoverLyrics;
@property (nonatomic, strong) LyricsLineView *lyricsBarView;
@property (nonatomic, strong) ScrubSlider *lyricsBarSlider;
@property (nonatomic, assign) BOOL barScrubbing;
@property (nonatomic, strong) NSTimer *barScrubEndTimer;
@property (nonatomic, strong) NSMenuItem *lyricsBarMenuItem;
@property (nonatomic, strong) NSMenuItem *lyricsSimplifyItem;
@property (nonatomic, strong) NSMenuItem *lyricsSourcesItem;
// 歌词源管理内嵌在菜单里：视图里是复选框和上下箭头，点它们不会关闭菜单
@property (nonatomic, strong) NSView *lyricsSourcesRowView;
@property (nonatomic, strong) NSMenuItem *lyricsSearchItem;
@property (nonatomic, strong) NSMenu *lyricsMenu;
@property (nonatomic, copy) NSString *lastStatusSymbol;
// 状态栏 tooltip 只有标题/歌手变化时才重新拼接
@property (nonatomic, copy) NSString *lastStatusTitle;
@property (nonatomic, copy) NSString *lastStatusArtist;
@property (nonatomic, strong) NSMenuItem *lyricsDelayRowItem;
@property (nonatomic, strong) NSTextField *lyricsDelayField;
@property (nonatomic, strong) NSStepper *lyricsDelayStepper;
@property (nonatomic, strong) NSTextField *lyricsDelayTitleLabel;
@property (nonatomic, strong) NSMenuItem *globalOffsetRowItem;
@property (nonatomic, strong) NSTextField *globalOffsetField;
@property (nonatomic, strong) NSStepper *globalOffsetStepper;
// 位置插值锚点：两次轮询之间按倍速推进歌词进度
@property (nonatomic, assign) NSTimeInterval positionAnchorAt;
@property (nonatomic, assign) double mediaPlaybackRate;
// 播放器真实位置与系统 elapsed 的差值：MediaRemote 上报常晚几百毫秒，
// 用它把歌词对齐到真实播放位置（浏览器读页面 currentTime，Music/Spotify 读播放器位置；
// 只影响歌词，不影响进度条）
@property (nonatomic, assign) double externalClockOffset;
@property (nonatomic, assign) NSTimeInterval lastExternalClockCalibrationAt;
// 音乐 App 的位置校准：只在歌词界面可见且播放中时低频查询
@property (nonatomic, strong) NSMutableSet<NSString *> *musicClockUnavailableApps;
@property (nonatomic, assign) NSTimeInterval lastMusicClockAt;
// 连续几次校准都贴合已有偏差：稳定后把 Music/Spotify 的查询间隔放宽
@property (nonatomic, assign) NSInteger musicClockStableSamples;
@property (nonatomic, assign) BOOL musicClockInFlight;
@property (nonatomic, strong) dispatch_queue_t musicClockQueue;
@end

typedef NS_ENUM(NSInteger, PageControlProblem) {
    PageControlProblemJavaScript = 1,
    PageControlProblemAutomation,
    PageControlProblemUnsupported,
};

// 在系统 Now Playing 对应的标签页里执行封面跳转或页面动作（上一集/下一集）。
// actionJS 为空时执行封面跳转；非空时在匹配到的标签页执行动作，匹配失败则回退当前标签页。
static NSString *BrowserTabScript(NSString *appName, BrowserJSDialect dialect, NSString *title, NSString *actionJS,
                                  BOOL allowFrontFallback) {
    NSString *target = title ?: @"";
    target = [target stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    target = [target stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    target = [target stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    target = [target stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];

    NSString *focusJS = FocusScanJS();
    focusJS = [focusJS stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    focusJS = [focusJS stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];

    NSString *action = actionJS ?: @"";
    action = [action stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    action = [action stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    action = [action stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    action = [action stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];

    if (dialect == BrowserJSDialectSafari) {
        return [NSString stringWithFormat:
            @"set targetTitle to \"%@\"\n"
             "set focusJS to \"%@\"\n"
             "set actionJS to \"%@\"\n"
             "set allowFrontFallback to %@\n"
             "tell application \"%@\"\n"
             "  with timeout of 10 seconds\n"
             "    set bestScore to 0\n"
             "    set bestWindowID to missing value\n"
             "    set bestTabIndex to 0\n"
             "    set bestTitle to \"\"\n"
             "    set bestState to \"\"\n"
             "    set bestMedia to \"\"\n"
             "    set allTitles to \"\"\n"
             "    repeat with w in windows\n"
             "      repeat with t in tabs of w\n"
             "        try\n"
             "          set tt to (name of t)\n"
             "        on error\n"
             "          set tt to \"\"\n"
             "        end try\n"
             "        set allTitles to allTitles & tt & \" || \"\n"
             "        set score to 0\n"
             "        if targetTitle is not \"\" then\n"
             "          if tt is targetTitle then\n"
             "            set score to 1000\n"
             "          else if tt contains targetTitle then\n"
             "            set score to 500 + (length of targetTitle)\n"
             "          else if tt is not \"\" and (length of tt) >= 4 and targetTitle contains tt then\n"
             "            set score to 100 + (length of tt)\n"
             "          end if\n"
             "        end if\n"
             "        if score > bestScore then\n"
             "          set bestScore to score\n"
             "          set bestWindowID to (id of w)\n"
             "          set bestTabIndex to (index of t)\n"
             "          set bestTitle to tt\n"
             "        end if\n"
             "      end repeat\n"
             "    end repeat\n"
             "    set matchedBy to \"none\"\n"
             "    if bestTabIndex > 0 then\n"
             "      set matchedBy to \"title\"\n"
             "    else\n"
             "      repeat with w in windows\n"
             "        repeat with t in tabs of w\n"
             "          set tabURL to \"\"\n"
             "          try\n"
             "            set tabURL to (URL of t)\n"
             "          end try\n"
             "          if tabURL starts with \"http\" then\n"
             "          try\n"
             "            with timeout of 1 second\n"
             "              set r to (do JavaScript focusJS in t)\n"
             "            end timeout\n"
             "            set pipeOffset to offset of \"|\" in r\n"
             "            if pipeOffset > 1 then\n"
             "              set tabState to text 1 thru (pipeOffset - 1) of r\n"
             "              set mediaTitle to text (pipeOffset + 1) thru -1 of r\n"
             "              set score to 0\n"
             "              if targetTitle is not \"\" and mediaTitle is not \"\" then\n"
             "                if mediaTitle is targetTitle then\n"
             "                  set score to 1000\n"
             "                else if mediaTitle contains targetTitle then\n"
             "                  set score to 500 + (length of targetTitle)\n"
             "                else if targetTitle contains mediaTitle then\n"
             "                  set score to 100 + (length of mediaTitle)\n"
             "                end if\n"
             "              end if\n"
             "              if tabState is \"playing\" then\n"
             "                set score to score + 200\n"
             "              else if tabState is \"started\" then\n"
             "                set score to score + 100\n"
             "              end if\n"
             "              if score > bestScore then\n"
             "                set bestScore to score\n"
             "                set bestWindowID to (id of w)\n"
             "                set bestTabIndex to (index of t)\n"
             "                set bestState to tabState\n"
             "                set bestMedia to mediaTitle\n"
             "                try\n"
             "                  set bestTitle to (name of t)\n"
             "                on error\n"
             "                  set bestTitle to \"\"\n"
             "                end try\n"
             "              end if\n"
             "            end if\n"
             "          end try\n"
             "          end if\n"
             "        end repeat\n"
             "      end repeat\n"
             "      if bestScore > 0 then\n"
             "        if bestMedia is not \"\" and targetTitle is not \"\" and (bestMedia is targetTitle or bestMedia contains targetTitle or targetTitle contains bestMedia) then\n"
             "          set matchedBy to \"media\"\n"
             "        else if bestState is \"playing\" then\n"
             "          set matchedBy to \"playing\"\n"
             "        else\n"
             "          set matchedBy to \"started\"\n"
             "        end if\n"
             "      end if\n"
             "    end if\n"
             "    if matchedBy is not \"none\" then\n"
             "      if actionJS is not \"\" then\n"
             "        set actionResult to \"\"\n"
             "        try\n"
             "          with timeout of 3 seconds\n"
             "            set actionResult to (do JavaScript actionJS in tab bestTabIndex of window id bestWindowID)\n"
             "          end timeout\n"
             "        on error errmsg number errnum\n"
             "          set actionResult to \"error \" & errnum & \": \" & errmsg\n"
             "        end try\n"
             "        return \"match by=\" & matchedBy & \" score=\" & bestScore & \" window=\" & bestWindowID & \" tab=\" & bestTabIndex & \" action=\" & actionResult\n"
             "      end if\n"
             "      set raised to false\n"
             "      try\n"
             "        set miniaturized of window id bestWindowID to false\n"
             "        set index of window id bestWindowID to 1\n"
             "        set raised to true\n"
             "      end try\n"
             "      set selected to false\n"
             "      try\n"
             "        set current tab of window id bestWindowID to tab bestTabIndex of window id bestWindowID\n"
             "        set selected to true\n"
             "      end try\n"
             "      activate\n"
             "      return \"match by=\" & matchedBy & \" score=\" & bestScore & \" window=\" & bestWindowID & \" tab=\" & bestTabIndex & \" raised=\" & raised & \" selected=\" & selected & \" state=\" & bestState & \" media=\" & bestMedia & \" title=\" & bestTitle & \" tabs=\" & allTitles\n"
             "    end if\n"
             "    if allowFrontFallback and actionJS is not \"\" then\n"
             "      set actionResult to \"\"\n"
             "      try\n"
             "        with timeout of 3 seconds\n"
             "          set actionResult to (do JavaScript actionJS in current tab of front window)\n"
             "        end timeout\n"
             "      on error errmsg number errnum\n"
             "        set actionResult to \"error \" & errnum & \": \" & errmsg\n"
             "      end try\n"
             "      return \"nomatch target=\" & targetTitle & \" action=\" & actionResult\n"
             "    end if\n"
             "    activate\n"
             "    return \"nomatch target=\" & targetTitle & \" tabs=\" & allTitles\n"
             "  end timeout\n"
             "end tell", target, focusJS, action, allowFrontFallback ? @"true" : @"false", appName];
    }

    return [NSString stringWithFormat:
        @"set targetTitle to \"%@\"\n"
         "set focusJS to \"%@\"\n"
         "set actionJS to \"%@\"\n"
         "set allowFrontFallback to %@\n"
         "tell application \"%@\"\n"
         "  with timeout of 10 seconds\n"
         "    set bestScore to 0\n"
         "    set bestWindowID to missing value\n"
         "    set bestTabIndex to 0\n"
         "    set bestTitle to \"\"\n"
         "    set bestState to \"\"\n"
         "    set bestMedia to \"\"\n"
         "    set allTitles to \"\"\n"
         "    repeat with w in windows\n"
         "      set tabCount to count of tabs of w\n"
         "      if tabCount > 0 then\n"
         "        repeat with i from 1 to tabCount\n"
         "          try\n"
         "            set tt to (title of tab i of w)\n"
         "          on error\n"
         "            set tt to \"\"\n"
         "          end try\n"
         "          set allTitles to allTitles & tt & \" || \"\n"
         "          set score to 0\n"
         "          if targetTitle is not \"\" then\n"
         "            if tt is targetTitle then\n"
         "              set score to 1000\n"
         "            else if tt contains targetTitle then\n"
         "              set score to 500 + (length of targetTitle)\n"
         "            else if tt is not \"\" and (length of tt) >= 4 and targetTitle contains tt then\n"
         "              set score to 100 + (length of tt)\n"
         "            end if\n"
         "          end if\n"
         "          if score > bestScore then\n"
         "            set bestScore to score\n"
         "            set bestWindowID to (id of w)\n"
         "            set bestTabIndex to i\n"
         "            set bestTitle to tt\n"
         "          end if\n"
         "        end repeat\n"
         "      end if\n"
         "    end repeat\n"
         "    set matchedBy to \"none\"\n"
         "    if bestTabIndex > 0 then\n"
         "      set matchedBy to \"title\"\n"
         "    else\n"
         "      repeat with w in windows\n"
         "        set tabCount to count of tabs of w\n"
         "        if tabCount > 0 then\n"
         "          repeat with i from 1 to tabCount\n"
         "            set tabURL to \"\"\n"
         "            try\n"
         "              set tabURL to (URL of tab i of w)\n"
         "            end try\n"
         "            if tabURL starts with \"http\" then\n"
         "            try\n"
         "              with timeout of 1 second\n"
         "                set r to (execute tab i of w javascript focusJS)\n"
         "              end timeout\n"
         "              set pipeOffset to offset of \"|\" in r\n"
         "              if pipeOffset > 1 then\n"
         "                set tabState to text 1 thru (pipeOffset - 1) of r\n"
         "                set mediaTitle to text (pipeOffset + 1) thru -1 of r\n"
         "                set score to 0\n"
         "                if targetTitle is not \"\" and mediaTitle is not \"\" then\n"
         "                  if mediaTitle is targetTitle then\n"
         "                    set score to 1000\n"
         "                  else if mediaTitle contains targetTitle then\n"
         "                    set score to 500 + (length of targetTitle)\n"
         "                  else if targetTitle contains mediaTitle then\n"
         "                    set score to 100 + (length of mediaTitle)\n"
         "                  end if\n"
         "                end if\n"
         "                if tabState is \"playing\" then\n"
         "                  set score to score + 200\n"
         "                else if tabState is \"started\" then\n"
         "                  set score to score + 100\n"
         "                end if\n"
         "                if score > bestScore then\n"
         "                  set bestScore to score\n"
         "                  set bestWindowID to (id of w)\n"
         "                  set bestTabIndex to i\n"
         "                  set bestState to tabState\n"
         "                  set bestMedia to mediaTitle\n"
         "                  try\n"
         "                    set bestTitle to (title of tab i of w)\n"
         "                  on error\n"
         "                    set bestTitle to \"\"\n"
         "                  end try\n"
         "                end if\n"
         "              end if\n"
         "            end try\n"
         "            end if\n"
         "          end repeat\n"
         "        end if\n"
         "      end repeat\n"
         "      if bestScore > 0 then\n"
         "        if bestMedia is not \"\" and targetTitle is not \"\" and (bestMedia is targetTitle or bestMedia contains targetTitle or targetTitle contains bestMedia) then\n"
         "          set matchedBy to \"media\"\n"
         "        else if bestState is \"playing\" then\n"
         "          set matchedBy to \"playing\"\n"
         "        else\n"
         "          set matchedBy to \"started\"\n"
         "        end if\n"
         "      end if\n"
         "    end if\n"
         "    if matchedBy is not \"none\" then\n"
         "      if actionJS is not \"\" then\n"
         "        set actionResult to \"\"\n"
         "        try\n"
         "          with timeout of 3 seconds\n"
         "            set actionResult to (execute tab bestTabIndex of window id bestWindowID javascript actionJS)\n"
         "          end timeout\n"
         "        on error errmsg number errnum\n"
         "          set actionResult to \"error \" & errnum & \": \" & errmsg\n"
         "        end try\n"
         "        return \"match by=\" & matchedBy & \" score=\" & bestScore & \" window=\" & bestWindowID & \" tab=\" & bestTabIndex & \" action=\" & actionResult\n"
         "      end if\n"
         "      set raised to false\n"
         "      try\n"
         "        set minimized of window id bestWindowID to false\n"
         "        set index of window id bestWindowID to 1\n"
         "        set raised to true\n"
         "      end try\n"
         "      set selected to false\n"
         "      try\n"
         "        activate\n"
         "        repeat with attempt from 1 to 20\n"
         "          try\n"
         "            set active tab index of window id bestWindowID to bestTabIndex\n"
         "          end try\n"
         "          if (active tab index of window id bestWindowID) is bestTabIndex then\n"
         "            set selected to true\n"
         "            exit repeat\n"
         "          end if\n"
         "          delay 0.15\n"
         "        end repeat\n"
         "      end try\n"
         "      activate\n"
         "      return \"match by=\" & matchedBy & \" score=\" & bestScore & \" window=\" & bestWindowID & \" tab=\" & bestTabIndex & \" raised=\" & raised & \" selected=\" & selected & \" state=\" & bestState & \" media=\" & bestMedia & \" title=\" & bestTitle & \" tabs=\" & allTitles\n"
         "    end if\n"
         "    if allowFrontFallback and actionJS is not \"\" then\n"
         "      set actionResult to \"\"\n"
         "      try\n"
         "        with timeout of 3 seconds\n"
         "          set actionResult to (execute active tab of front window javascript actionJS)\n"
         "        end timeout\n"
         "      on error errmsg number errnum\n"
         "        set actionResult to \"error \" & errnum & \": \" & errmsg\n"
         "      end try\n"
         "      return \"nomatch target=\" & targetTitle & \" action=\" & actionResult\n"
         "    end if\n"
         "    activate\n"
         "    return \"nomatch target=\" & targetTitle & \" tabs=\" & allTitles\n"
         "  end timeout\n"
         "end tell", target, focusJS, action, allowFrontFallback ? @"true" : @"false", appName];
}

static BOOL BridgeNumberValid(id value, BOOL required) {
    if (!value) return !required;
    if (![value isKindOfClass:[NSNumber class]]) return NO;
    return isfinite([value doubleValue]);
}

// 桥接文件是外部输入：写入端可能把 NaN/Infinity 序列化成 null（NSNull），
// 在入口统一校验字段类型，避免下游 doubleValue / length 触发未捕获异常
static BOOL ProjectBridgeStateValid(NSDictionary *state) {
    if (![state isKindOfClass:[NSDictionary class]]) return NO;
    if (!BridgeNumberValid(state[@"updatedAt"], YES)) return NO;
    if (!BridgeNumberValid(state[@"processId"], YES)) return NO;
    if (!BridgeNumberValid(state[@"position"], NO)) return NO;
    if (!BridgeNumberValid(state[@"duration"], NO)) return NO;
    if (!BridgeNumberValid(state[@"playbackRate"], NO)) return NO;
    id playing = state[@"playing"];
    if (playing && ![playing isKindOfClass:[NSNumber class]]) return NO;
    id title = state[@"title"];
    if (title && ![title isKindOfClass:[NSString class]]) return NO;
    id artist = state[@"artist"];
    if (artist && ![artist isKindOfClass:[NSString class]]) return NO;
    id action = state[@"action"];
    if (action && ![action isKindOfClass:[NSString class]]) return NO;
    return YES;
}

@implementation AppDelegate

- (NSDictionary *)matchingProjectBridgeStateForTitle:(NSString *)title
                                                artist:(NSString *)artist
                                              duration:(double)duration {
    NSDictionary *state = self.projectBridgeState;
    if (![state isKindOfClass:[NSDictionary class]]) return nil;
    double updatedAt = [state[@"updatedAt"] doubleValue];
    NSTimeInterval age = (NSDate.date.timeIntervalSince1970 * 1000.0 - updatedAt) / 1000.0;
    if (!isfinite(age) || age < -0.5) return nil;
    pid_t processID = (pid_t)[state[@"processId"] intValue];
    NSRunningApplication *projectApplication =
        processID > 0 ? [NSRunningApplication runningApplicationWithProcessIdentifier:processID] : nil;
    if (!projectApplication) return nil;

    // A confirmed project source uses the latest play/pause/seek anchor until
    // the next action. Before MediaRemote identifies that source, only accept
    // a fresh snapshot so an old file cannot attach itself to unrelated media.
    NSString *sourceApp = self.nowPlayingSourceAppBundleID;
    BOOL confirmedProjectSource = NO;
    if ([sourceApp hasPrefix:@"FallbackIdentifier-"]) {
        NSString *pidText = [sourceApp substringFromIndex:@"FallbackIdentifier-".length];
        long long sourcePID = 0;
        NSScanner *scanner = [NSScanner scannerWithString:pidText];
        if (![scanner scanLongLong:&sourcePID] || !scanner.isAtEnd || sourcePID != processID) {
            return nil;
        }
        confirmedProjectSource = YES;
    } else if (sourceApp.length) {
        if (![sourceApp isEqualToString:projectApplication.bundleIdentifier]) return nil;
        confirmedProjectSource = YES;
    }
    if (!confirmedProjectSource && age > 2.5) return nil;

    NSString *bridgeTitle = [state[@"title"] isKindOfClass:[NSString class]] ? state[@"title"] : nil;
    NSString *bridgeArtist = [state[@"artist"] isKindOfClass:[NSString class]] ? state[@"artist"] : nil;
    if (title.length &&
        !LyricsStringsEqual(LyricsNormalized(bridgeTitle ?: @""), LyricsNormalized(title))) {
        return nil;
    }
    if (title.length && artist.length && bridgeArtist.length &&
        !LyricsStringsEqual(LyricsNormalized(bridgeArtist), LyricsNormalized(artist))) {
        return nil;
    }
    double bridgeDuration = [state[@"duration"] doubleValue];
    if (duration > 0 && bridgeDuration > 0 && fabs(duration - bridgeDuration) > 3.0) {
        return nil;
    }
    return state;
}

- (void)applyProjectBridgeStateIfMatchingCurrentMedia {
    [self applyProjectBridgeStateIfMatchingCurrentMediaForce:NO];
}

- (void)applyProjectBridgeStateIfMatchingCurrentMediaForce:(BOOL)force {
    NSDictionary *state = [self matchingProjectBridgeStateForTitle:self.titleText
                                                             artist:self.artistText
                                                           duration:self.duration];
    if (!state) return;
    double updatedAt = [state[@"updatedAt"] doubleValue];
    // 常规路径只在拿到新 updatedAt 时应用一次（避免每轮 poll 重放桥接覆盖 MR 状态与刷日志）；
    // 仅来源身份变化等场景用 force 强制重放一次，以恢复被清掉的标题/歌词或填 FallbackIdentifier
    if (!force && updatedAt <= self.projectBridgeLastAppliedUpdate) return;
    self.projectBridgeLastAppliedUpdate = updatedAt;
    NSTimeInterval age = MAX(0, NSDate.date.timeIntervalSince1970 * 1000.0 - updatedAt) / 1000.0;
    double rate = [state[@"playbackRate"] doubleValue];
    BOOL playing = [state[@"playing"] boolValue];
    double duration = [state[@"duration"] doubleValue];
    double position = [state[@"position"] doubleValue] + (playing ? age * MAX(rate, 0.0) : 0.0);
    if (duration > 0) position = MIN(position, duration);
    NSString *action = [state[@"action"] isKindOfClass:[NSString class]]
        ? state[@"action"] : @"state";
    if ([action isEqualToString:@"restore"] && position < 0.001 && self.position > 0.05) {
        position = self.position;
        NSMutableDictionary *preservedState = [state mutableCopy];
        preservedState[@"position"] = @(position);
        // 位置已锚定到当前时刻，同步更新 updatedAt，否则下次会多算一次 age 外推
        preservedState[@"updatedAt"] = @(NSDate.date.timeIntervalSince1970 * 1000.0);
        self.projectBridgeState = preservedState;
        Log(@"project bridge preserved restored position=%.3f", position);
    }
    self.position = MAX(position, 0);
    self.positionAnchorAt = [NSDate timeIntervalSinceReferenceDate];
    self.lastNowPlayingTimestamp = NSDate.date;
    self.duration = duration > 0 ? duration : self.duration;
    if (!self.titleText.length || !self.nowPlayingSourceAppBundleID.length) {
        self.titleText = [state[@"title"] isKindOfClass:[NSString class]]
            ? state[@"title"] : self.titleText;
        self.artistText = [state[@"artist"] isKindOfClass:[NSString class]]
            ? state[@"artist"] : self.artistText;
        if (!self.nowPlayingSourceAppBundleID.length) {
            self.nowPlayingSourceAppBundleID =
                [NSString stringWithFormat:@"FallbackIdentifier-%@", state[@"processId"]];
            self.nowPlayingSourceKnown = YES;
            self.nowPlayingSourceBrowserBundleID = nil;
        }
        self.hasMedia = self.titleText.length > 0;
        [self lyricsTrackDidChangeIfNeeded];
    }
    self.hasMedia = self.titleText.length > 0;
    self.missCount = 0;
    [self refreshControlAvailability];
    self.mediaPlaybackRate = playing ? (rate > 0 ? rate : 1.0) : 0;
    self.playing = playing;
    self.lastPlaying = playing;
    self.awaitingSeekClockCatchup = NO;
    self.seekClockCatchupSamples = 0;
    self.hasPendingBackwardPosition = NO;
    Log(@"project bridge accepted position=%.3f playing=%d", self.position, playing);
    [self updatePlayButtonState];
    [self updateLyricsDisplay];
    [self refreshFastTimer];
    if (self.popover.isShown) [self updatePopover];
}

- (void)readProjectBridgeState {
    if (self.terminating || !self.projectBridgeDirectoryPath.length) return;
    NSString *file = [self.projectBridgeDirectoryPath stringByAppendingPathComponent:@"project-playback.json"];
    NSData *data = [NSData dataWithContentsOfFile:file];
    if (!data.length || data.length > 8192) return;
    NSError *error = nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
    if (error || ![json isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *state = json;
    if (!ProjectBridgeStateValid(state)) return;
    double updatedAt = [state[@"updatedAt"] doubleValue];
    double nowMs = NSDate.date.timeIntervalSince1970 * 1000.0;
    // 拒绝明显超前的未来时间戳（>60s）：不能让它进入内存去重水位，否则后续真实写入全部被 < 挡住
    if (updatedAt > nowMs + 60000) return;
    if (updatedAt <= self.projectBridgeMinUpdatedAt) return;
    // Date.now() 只有毫秒精度：同毫秒内的后一次写入用 < 判断放行，避免丢掉新动作
    if (updatedAt < [self.projectBridgeState[@"updatedAt"] doubleValue]) return;
    self.projectBridgeState = [state copy];
    [self applyProjectBridgeStateIfMatchingCurrentMedia];
}

- (void)setupProjectBridgeWatcher {
    self.projectBridgeDirectoryPath =
        [@"~/Library/Application Support/TouchBarPlayer" stringByExpandingTildeInPath];
    [[NSFileManager defaultManager] createDirectoryAtPath:self.projectBridgeDirectoryPath
                              withIntermediateDirectories:YES
                                               attributes:@{ NSFilePosixPermissions: @0700 }
                                                    error:nil];
    self.projectBridgeDirectoryFD = open(self.projectBridgeDirectoryPath.fileSystemRepresentation, O_EVTONLY);
    if (self.projectBridgeDirectoryFD >= 0) {
        dispatch_source_t source = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_VNODE,
            (uintptr_t)self.projectBridgeDirectoryFD,
            DISPATCH_VNODE_WRITE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_DELETE,
            dispatch_get_main_queue()
        );
        self.projectBridgeWatcher = source;
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(source, ^{
            [weakSelf readProjectBridgeState];
        });
        int fd = self.projectBridgeDirectoryFD;
        dispatch_source_set_cancel_handler(source, ^{ close(fd); });
        dispatch_resume(source);
    } else {
        self.projectBridgeDirectoryFD = -1;
        Log(@"project playback bridge watcher unavailable");
    }
    [self readProjectBridgeState];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    // 单实例保护：两个进程会抢同一个 system modal 控制条和 Control Strip 图标
    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
    if (bundleID.length) {
        for (NSRunningApplication *app in [NSRunningApplication runningApplicationsWithBundleIdentifier:bundleID]) {
            if (app.processIdentifier != getpid()) {
                Log(@"another instance is already running; exiting");
                [NSApp terminate:nil];
                return;
            }
        }
    }

    [[NSFileManager defaultManager] removeItemAtPath:LogPath() error:nil];
    NSDictionary *bundleInfo = [[NSBundle mainBundle] infoDictionary];
    NSDate *builtAt = [[[NSFileManager defaultManager] attributesOfItemAtPath:NSBundle.mainBundle.executablePath
                                                                        error:nil] fileModificationDate];
    Log(@"launched %@ (%@)%@",
        bundleInfo[@"CFBundleShortVersionString"] ?: @"?",
        bundleInfo[@"CFBundleVersion"] ?: @"?",
        builtAt ? [NSString stringWithFormat:@" built %@", builtAt] : @"");

    self.jsUnsupportedBrowsers = [NSMutableSet set];
    self.warnedPermissionKeys = [NSMutableSet set];
    self.runningBundleIDs = [NSMutableSet set];
    self.seenRunningSourceBundles = [NSMutableSet set];
    self.touchBarItems = [NSMutableDictionary dictionary];
    self.musicClockUnavailableApps = [NSMutableSet set];
    self.lyricsCache = [[NSCache alloc] init];
    self.lyricsCache.countLimit = 8;
    self.lyricsCache.totalCostLimit = 16 * 1024 * 1024;
    self.lyricsFailures = [NSMutableDictionary dictionary];
    self.manualLyricsQueries = [NSMutableDictionary dictionary];
    NSDictionary *storedQueries = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"LyricsManualQueries"];
    for (id key in storedQueries) {
        if ([key isKindOfClass:[NSString class]] && [storedQueries[key] isKindOfClass:[NSString class]]) {
            self.manualLyricsQueries[key] = storedQueries[key];
        }
    }
    self.lyricsOffsetDirty = YES;
    self.positionAnchorAt = [NSDate timeIntervalSinceReferenceDate];
    self.browserJSQueue = dispatch_queue_create("local.touchbarplayer.browserscript", DISPATCH_QUEUE_SERIAL);
    self.focusTabQueue = dispatch_queue_create("local.touchbarplayer.focustab", DISPATCH_QUEUE_SERIAL);
    self.artworkQueue = dispatch_queue_create("local.touchbarplayer.artwork", DISPATCH_QUEUE_SERIAL);
    self.musicClockQueue = dispatch_queue_create("local.touchbarplayer.musicclock", DISPATCH_QUEUE_SERIAL);
    self.projectBridgeDirectoryFD = -1;
    self.activeBrowserBundleID = [self frontmostBrowserBundleID];
    self.pausedProbeInterval = 5.0;
    self.pageSyncInterval = 2.0;
    self.browserControlsEnabled = YES;
    self.episodeControlsEnabled = YES;
    self.seekControlsEnabled = YES;
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self
                                                           selector:@selector(workspaceApplicationActivated:)
                                                               name:NSWorkspaceDidActivateApplicationNotification
                                                             object:nil];
    // 浏览器退出时让运行列表缓存立即失效，避免把刚退出的浏览器用 AppleScript 拉起来
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self
                                                           selector:@selector(workspaceApplicationTerminated:)
                                                               name:NSWorkspaceDidTerminateApplicationNotification
                                                             object:nil];
    // 新启动的应用直接加进运行列表缓存，不必等下一次全量扫描
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self
                                                           selector:@selector(workspaceApplicationLaunched:)
                                                               name:NSWorkspaceDidLaunchApplicationNotification
                                                             object:nil];
    // 显示器休眠/唤醒：休眠期间没有任何可见界面，轮询降到最低
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self
                                                           selector:@selector(screensDidSleep:)
                                                               name:NSWorkspaceScreensDidSleepNotification
                                                             object:nil];
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self
                                                           selector:@selector(screensDidWake:)
                                                               name:NSWorkspaceScreensDidWakeNotification
                                                             object:nil];

    self.bar = [[NSTouchBar alloc] init];
    self.bar.delegate = self;
    [self syncBarIdentifiersRePresenting:NO];
    // 用户用系统关闭箱最小化控制条时，poll 不要立刻把它又弹回来
    [self.bar addObserver:self forKeyPath:@"visible" options:(NSKeyValueObservingOptionNew | NSKeyValueObservingOptionOld) context:nil];

    [self setupStatusItem];
    [self setupControlStripItem];
    [self setupNowPlayingNotifications];
    [self setupProjectBridgeWatcher];

    // 主定时器由 poll 按当前状态自行重排；歌词定时器只在需要时创建（见 refreshFastTimer）
    // 若应用是在熄屏状态下被拉起（登录项等），先按真实状态进入休眠，等唤醒信号再恢复
    self.screenAsleep = DisplayIsAsleep();
    // 空闲条先按“无媒体”置灰控件，等第一次 Now Playing 结果再更新
    [self refreshControlAvailability];
    // 控制条始终常驻：启动时先挂上空闲条，有媒体后再换成完整控件；
    // 用户可以用控制条上的关闭箱把它最小化到右侧图标
    if (!self.screenAsleep && (![self browserOnly] || [self browserIsFrontmost])) {
        [self presentBar];
    }
    [self poll];
}

- (void)setupStatusItem {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSImage *statusIcon = [NSImage imageWithSystemSymbolName:@"play.rectangle.fill" accessibilityDescription:@"Touch Bar Player"];
    statusIcon.template = YES;
    self.statusItem.button.image = statusIcon;
    self.statusItem.button.toolTip = @"Touch Bar Player";

    NSMenu *menu = [[NSMenu alloc] init];
    menu.delegate = self;
    self.browserOnlyItem = [menu addItemWithTitle:@"Only When Browser Is Frontmost" action:@selector(toggleBrowserOnly:) keyEquivalent:@""];
    self.browserOnlyItem.target = self;
    self.browserOnlyItem.state = [self browserOnly] ? NSControlStateValueOn : NSControlStateValueOff;
    self.pageSyncItem = [menu addItemWithTitle:@"Auto-Sync Speed from Page" action:@selector(togglePageSync:) keyEquivalent:@""];
    self.pageSyncItem.target = self;
    self.pageSyncItem.state = [self pageSyncEnabled] ? NSControlStateValueOn : NSControlStateValueOff;

    // 歌词相关设置收进子菜单，右键菜单不再被这些行撑满
    NSMenuItem *lyricsTopItem = [menu addItemWithTitle:@"Lyrics" action:nil keyEquivalent:@""];
    self.lyricsMenu = [[NSMenu alloc] initWithTitle:@"Lyrics"];
    lyricsTopItem.submenu = self.lyricsMenu;

    self.lyricsBarMenuItem = [self.lyricsMenu addItemWithTitle:@"Show Lyrics on Touch Bar" action:@selector(toggleLyricsBar:) keyEquivalent:@""];
    self.lyricsBarMenuItem.target = self;
    self.lyricsBarMenuItem.toolTip = @"Checked: the current lyric line appears on the Touch Bar when synced lyrics are found. Lyrics always appear in the menu bar panel.";
    self.lyricsBarMenuItem.state = [self lyricsBarEnabled] ? NSControlStateValueOn : NSControlStateValueOff;

    self.lyricsSimplifyItem = [self.lyricsMenu addItemWithTitle:@"Convert Lyrics to Simplified Chinese" action:@selector(toggleSimplifyLyrics:) keyEquivalent:@""];
    self.lyricsSimplifyItem.target = self;
    self.lyricsSimplifyItem.toolTip = @"Checked: traditional Chinese lyrics are converted to simplified before display. Applies to both LRCLIB and NetEase results.";
    self.lyricsSimplifyItem.state = [self lyricsSimplifyEnabled] ? NSControlStateValueOn : NSControlStateValueOff;

    self.lyricsSourcesItem = [[NSMenuItem alloc] initWithTitle:@"Lyrics Sources" action:nil keyEquivalent:@""];
    self.lyricsSourcesItem.toolTip = @"All enabled sources are queried in parallel; the closest match wins. The order here decides which source wins when matches are similar, and a word-timed version wins near ties. Changes re-look up the current song immediately.";
    self.lyricsSourcesItem.view = [self lyricsSourcesSettingsView];
    [self.lyricsMenu addItem:self.lyricsSourcesItem];

    // 歌词延迟直接内嵌在右键菜单里：文本框输入精确秒数，步进按钮每次 ±0.05 秒
    NSTextField *delayField = nil, *delayLabel = nil;
    NSStepper *delayStepper = nil;
    self.lyricsDelayRowItem = [self delayRowMenuItemWithTitle:@"Lyrics Delay (This Song)"
                                                        field:&delayField
                                                      stepper:&delayStepper
                                                   titleLabel:&delayLabel
                                                       action:@selector(lyricsDelayControlChanged:)];
    self.lyricsDelayField = delayField;
    self.lyricsDelayStepper = delayStepper;
    self.lyricsDelayTitleLabel = delayLabel;
    [self.lyricsMenu addItem:self.lyricsDelayRowItem];

    // 有些播放器每首歌只上报一次起点（之后 elapsed 恒为 0），上报时刻比实际
    // 出声晚约 1 秒，所有歌都系统性偏慢；全局偏移一次调好即可
    NSTextField *globalField = nil;
    NSStepper *globalStepper = nil;
    self.globalOffsetRowItem = [self delayRowMenuItemWithTitle:@"Global Offset (All Songs)"
                                                         field:&globalField
                                                       stepper:&globalStepper
                                                    titleLabel:NULL
                                                        action:@selector(globalOffsetControlChanged:)];
    self.globalOffsetField = globalField;
    self.globalOffsetStepper = globalStepper;
    [self.lyricsMenu addItem:self.globalOffsetRowItem];

    [self.lyricsMenu addItem:[NSMenuItem separatorItem]];
    self.lyricsSearchItem = [self.lyricsMenu addItemWithTitle:@"Search Lyrics…"
                                                       action:@selector(searchLyricsManually:)
                                                keyEquivalent:@""];
    self.lyricsSearchItem.target = self;
    self.lyricsSearchItem.toolTip = @"Search with a custom query. The query is remembered for this song; leave it empty to restore the default artist + title search.";

    NSMenuItem *speedItem = [menu addItemWithTitle:@"Playback Speed" action:nil keyEquivalent:@""];
    NSMenu *speedMenu = [[NSMenu alloc] initWithTitle:@"Playback Speed"];
    for (NSNumber *preset in @[@0.5, @0.75, @1.0, @1.25, @1.5, @2.0, @2.5]) {
        NSMenuItem *item = [speedMenu addItemWithTitle:[NSString stringWithFormat:@"%gx", preset.doubleValue]
                                                action:@selector(setSpeedPreset:)
                                         keyEquivalent:@""];
        item.target = self;
        item.tag = (NSInteger)lround(preset.doubleValue * 100);
    }
    speedItem.submenu = speedMenu;
    self.speedPresetMenu = speedMenu;

    [menu addItemWithTitle:@"Page Control Setup…" action:@selector(showPageControlSetup:) keyEquivalent:@""].target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Open Log" action:@selector(openLog:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"About Touch Bar Player" action:@selector(showAbout:) keyEquivalent:@""].target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Quit" action:@selector(quit) keyEquivalent:@"q"].target = self;
    self.statusMenu = menu;

    self.statusItem.button.target = self;
    self.statusItem.button.action = @selector(statusItemClicked:);
    [self.statusItem.button sendActionOn:(NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp)];
}

// 在右侧 Control Strip 常驻一个小图标：它是控制条的最小声量，也是手动唤回入口。
// 普通后台应用没有公开接口，这里沿用 Pock/TouchSwitcher 同款私有接口。
- (void)setupControlStripItem {
    SEL addSelector = NSSelectorFromString(@"addSystemTrayItem:");
    if (![NSTouchBarItem respondsToSelector:addSelector]) {
        Log(@"control strip item unavailable");
        return;
    }

    NSButton *button = [NSButton buttonWithImage:SymbolSized(@"play.rectangle.fill", 15)
                                          target:self
                                          action:@selector(controlStripItemTapped:)];
    button.bordered = NO;
    button.imageScaling = NSImageScaleProportionallyDown;
    button.frame = NSMakeRect(0, 0, 36, 30);
    button.accessibilityLabel = @"Show Touch Bar Player";
    button.toolTip = @"Show Touch Bar Player";

    NSCustomTouchBarItem *item = [[NSCustomTouchBarItem alloc] initWithIdentifier:kControlStripItem];
    item.view = button;
    self.controlStripItem = item;
    ((void (*)(id, SEL, NSTouchBarItem *))objc_msgSend)([NSTouchBarItem class], addSelector, item);
    // 图标常驻，与控制条是否展开、是否有媒体无关
    [self syncControlStripPresence];
    // 控制条显示时提供一个“×”，点它只做最小化
    ShowSystemModalCloseBox(YES);
    Log(@"control strip item registered");
}

- (void)controlStripItemTapped:(id)sender {
    Log(@"control strip item tapped");
    // 不管记录的状态如何都重新挂一次，避免系统把控制条藏起来后 presented 仍是旧值
    [self forceRefresh];
}

- (void)refreshMenuStates {
    self.lyricsBarMenuItem.state = [self lyricsBarEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
    self.lyricsSimplifyItem.state = [self lyricsSimplifyEnabled] ? NSControlStateValueOn : NSControlStateValueOff;

    NSInteger current = (NSInteger)lround(self.rate * 100);
    for (NSMenuItem *item in self.speedPresetMenu.itemArray) {
        item.state = item.tag == current ? NSControlStateValueOn : NSControlStateValueOff;
    }

    // 歌词延迟按曲目记忆：没有曲目键时逐曲输入禁用
    [self syncDelayControls];
    if (self.lyricsSearchItem) {
        self.lyricsSearchItem.enabled = self.hasMedia && self.lyricsTrackKey.length > 0;
    }
}

- (void)menuWillOpen:(NSMenu *)menu {
    if (menu == self.statusMenu) {
        // 源列表只在真正要显示时刷新一次；内嵌控件在菜单打开期间自己就地更新
        [self refreshLyricsSourcesSettingsView];
        [self refreshMenuStates];
    }
}

- (void)menuDidClose:(NSMenu *)menu {
    // 菜单打开时系统不会切换触控栏，收起后补一次轮询让控制条回到正确状态
    if (menu != self.statusMenu) return;
    [self poll];
}

- (void)statusItemClicked:(NSStatusBarButton *)sender {
    // 能点状态栏说明显示器已经点亮
    [self resumeAfterDisplayWake];
    NSEvent *event = [NSApp currentEvent];
    BOOL secondary = event.type == NSEventTypeRightMouseUp ||
                     (event.modifierFlags & NSEventModifierFlagControl);
    if (secondary) {
        [self refreshMenuStates];
        [self.statusMenu popUpMenuPositioningItem:nil
                                       atLocation:NSMakePoint(0, sender.bounds.size.height + 4)
                                           inView:sender];
    } else {
        // 左键只开/关媒体面板，不改变控制条的展开/收起状态；
        // 收起状态不会被左键意外重置
        [self togglePopover];
    }
}

- (NSButton *)popoverButton:(NSString *)symbol pointSize:(CGFloat)pointSize action:(SEL)action {
    NSButton *button = [NSButton buttonWithImage:SymbolSized(symbol, pointSize) target:self action:action];
    button.bordered = NO;
    button.imageScaling = NSImageScaleProportionallyDown;
    button.frame = NSMakeRect(0, 0, 46, 34);
    return button;
}

- (void)buildPopover {
    NSView *view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 340, 280)];
    __weak typeof(self) weakSelf = self;

    NSImageView *artwork = [[NSImageView alloc] initWithFrame:NSMakeRect(16, 88, 64, 64)];
    artwork.imageScaling = NSImageScaleProportionallyUpOrDown;
    artwork.wantsLayer = YES;
    artwork.layer.cornerRadius = 8;
    artwork.layer.masksToBounds = YES;
    artwork.layer.backgroundColor = [NSColor colorWithWhite:0.5 alpha:0.15].CGColor;
    artwork.contentTintColor = [NSColor secondaryLabelColor];
    artwork.image = SymbolSized(@"music.note", 24);
    artwork.toolTip = @"Show the app that's playing";
    NSClickGestureRecognizer *artworkClick =
        [[NSClickGestureRecognizer alloc] initWithTarget:self action:@selector(jumpToNowPlaying:)];
    [artwork addGestureRecognizer:artworkClick];
    [view addSubview:artwork];
    self.popoverArtwork = artwork;

    NSTextField *title = [NSTextField labelWithString:@"No media playing"];
    title.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    title.lineBreakMode = NSLineBreakByTruncatingTail;
    title.frame = NSMakeRect(92, 110, 232, 22);
    title.autoresizingMask = NSViewWidthSizable;
    [view addSubview:title];
    self.popoverTitle = title;

    NSTextField *artist = [NSTextField labelWithString:@""];
    artist.font = [NSFont systemFontOfSize:11 weight:NSFontWeightRegular];
    artist.lineBreakMode = NSLineBreakByTruncatingTail;
    artist.textColor = [NSColor secondaryLabelColor];
    artist.frame = NSMakeRect(92, 92, 232, 16);
    artist.autoresizingMask = NSViewWidthSizable;
    [view addSubview:artist];
    self.popoverArtist = artist;

    LyricsLineView *lyrics = [[LyricsLineView alloc] initWithFrame:NSMakeRect(12, 156, 316, 112)];
    lyrics.showsContextLines = YES;
    lyrics.onSeekToTime = ^(double time) {
        [weakSelf seekTo:time];
    };
    [view addSubview:lyrics];
    self.popoverLyrics = lyrics;

    ProgressBarView *progress = [[ProgressBarView alloc] initWithFrame:NSMakeRect(16, 64, 308, 20)];
    progress.progress = 0;
    progress.live = self.hasMedia && self.duration <= 0;
    progress.onDrag = ^(double ratio) {
        weakSelf.popoverTimeLeft.stringValue = TimeText(ratio * weakSelf.duration);
        weakSelf.popoverTimeRight.stringValue = (weakSelf.hasMedia && weakSelf.duration <= 0)
            ? @"LIVE" : TimeText(weakSelf.duration);
    };
    progress.onSeek = ^(double ratio) {
        [weakSelf seekTo:ratio * weakSelf.duration];
    };
    [view addSubview:progress];
    self.popoverProgress = progress;

    NSTextField *left = [NSTextField labelWithString:@"0:00"];
    left.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    left.textColor = [NSColor secondaryLabelColor];
    left.frame = NSMakeRect(16, 46, 90, 14);
    [view addSubview:left];
    self.popoverTimeLeft = left;

    NSTextField *right = [NSTextField labelWithString:@"0:00"];
    right.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    right.textColor = [NSColor secondaryLabelColor];
    right.alignment = NSTextAlignmentRight;
    right.frame = NSMakeRect(234, 46, 90, 14);
    right.autoresizingMask = NSViewMinXMargin;
    [view addSubview:right];
    self.popoverTimeRight = right;

    NSButton *prev = [self popoverButton:@"backward.end.fill" pointSize:20 action:@selector(switchEpisode:)];
    prev.tag = -1;
    prev.accessibilityLabel = @"Previous Episode";
    NSButton *back = [self popoverButton:@"gobackward.10" pointSize:20 action:@selector(skip10:)];
    back.tag = -1;
    back.accessibilityLabel = @"Skip Back 10 Seconds";
    NSButton *play = [self popoverButton:@"play.fill" pointSize:22 action:@selector(togglePlayPause:)];
    play.accessibilityLabel = @"Play";
    NSButton *forward = [self popoverButton:@"goforward.10" pointSize:20 action:@selector(skip10:)];
    forward.tag = 1;
    forward.accessibilityLabel = @"Skip Forward 10 Seconds";
    NSButton *next = [self popoverButton:@"forward.end.fill" pointSize:20 action:@selector(switchEpisode:)];
    next.tag = 1;
    next.accessibilityLabel = @"Next Episode";
    self.popoverPlayButton = play;
    self.popoverPrevButton = prev;
    self.popoverNextButton = next;
    self.popoverBackButton = back;
    self.popoverForwardButton = forward;
    prev.enabled = self.episodeControlsEnabled;
    next.enabled = self.episodeControlsEnabled;
    back.enabled = self.seekControlsEnabled;
    forward.enabled = self.seekControlsEnabled;
    play.enabled = self.hasMedia;

    NSButton *speed = [NSButton buttonWithTitle:[NSString stringWithFormat:@"%gx", self.rate > 0 ? self.rate : 1.0]
                                         target:self
                                         action:@selector(cycleSpeed:)];
    speed.bordered = NO;
    speed.accessibilityLabel = @"Playback Speed";
    speed.toolTip = @"Click to cycle playback speed";
    // 和两侧时间标签同一套等宽字体，放在时间行里不会显得突兀
    speed.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightSemibold];
    speed.enabled = self.browserControlsEnabled;
    self.popoverSpeedButton = speed;

    // 底部行只保留五个播放控制：播放键正好落在面板中线上
    CGFloat width = 44;
    CGFloat spacing = 8;
    NSArray *buttons = @[ prev, back, play, forward, next ];
    CGFloat totalWidth = width * buttons.count + spacing * (buttons.count - 1);
    CGFloat x = (340 - totalWidth) / 2;
    for (NSButton *button in buttons) {
        button.frame = NSMakeRect(x, 8, width, 34);
        [view addSubview:button];
        x += width + spacing;
    }

    // 倍速放在时间行中间（“0:24  1x  3:53”），两侧时间不会被挤到
    speed.frame = NSMakeRect((340 - 56) / 2, 42, 56, 22);
    [view addSubview:speed];

    NSViewController *controller = [[NSViewController alloc] init];
    controller.view = view;
    controller.preferredContentSize = NSMakeSize(340, 280);

    self.popover = [[NSPopover alloc] init];
    self.popover.behavior = NSPopoverBehaviorTransient;
    self.popover.contentViewController = controller;
    self.popover.delegate = self;
    // 初始图标是 play.fill；正在播放时让 updatePopover 再换一次
    self.popoverPlayingUI = NO;
    self.popoverLayoutReady = NO;
    self.popoverLyricsAreaShown = NO;
}

// 面板关闭后释放整棵视图树（约 6–8 MB），下次左键点击时按需重建。
// 延迟一点再释放，避免关闭动画期间又重新打开导致引用被清空。
- (void)popoverDidClose:(NSNotification *)notification {
    NSPopover *closed = notification.object;
    if (closed != self.popover) return;
    [self refreshFastTimer];
    ShowSystemModalCloseBox(YES);
    // 面板关闭后把焦点还给之前的应用；应用失活，系统才会恢复 Touch Bar 关闭箱。
    // 用户如果是点其他应用让面板自动关闭的，则不要抢回焦点。
    if (self.suppressPopoverFocusRestore) {
        self.suppressPopoverFocusRestore = NO;
    } else if ([NSApp isActive]) {
        NSRunningApplication *previous = self.appBeforePopover;
        self.appBeforePopover = nil;
        if (previous && previous.processIdentifier != getpid()) {
            if (![previous activateWithOptions:NSApplicationActivateIgnoringOtherApps]) {
                [NSApp deactivate];
            }
            Log(@"panel closed; focus restored to %@", previous.bundleIdentifier ?: @"?");
        } else {
            [NSApp deactivate];
            Log(@"panel closed; app deactivated");
        }
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self.popover != closed || self.popover.isShown) return;
        self.popover = nil;
        self.popoverTitle = nil;
        self.popoverArtist = nil;
        self.popoverTimeLeft = nil;
        self.popoverTimeRight = nil;
        self.popoverArtwork = nil;
        self.popoverProgress = nil;
        self.popoverPlayButton = nil;
        self.popoverSpeedButton = nil;
        self.popoverPrevButton = nil;
        self.popoverNextButton = nil;
        self.popoverBackButton = nil;
        self.popoverForwardButton = nil;
        self.popoverLyrics = nil;
    });
}

- (void)togglePopover {
    if (self.popover.isShown) {
        [self.popover close];
        [self refreshFastTimer];
        return;
    }
    if (!self.popover) {
        [self buildPopover];
    }
    // 先让面板出现，再异步反读页面倍速和封面，避免 AppleScript 阻塞打开动作
    [self updatePopover];
    // 记录打开面板前的应用，关闭面板后把焦点还回去；
    // 应用失活后系统才会重新显示 Touch Bar 的关闭箱
    NSRunningApplication *front = [NSWorkspace sharedWorkspace].frontmostApplication;
    if (front && front.processIdentifier != getpid()) {
        self.appBeforePopover = front;
    }
    self.suppressPopoverFocusRestore = NO;
    // 激活应用，让点击其他窗口时 popover 能按 transient 行为自动关闭
    [NSApp activateIgnoringOtherApps:YES];
    [self.popover showRelativeToRect:self.statusItem.button.bounds
                              ofView:self.statusItem.button
                       preferredEdge:NSRectEdgeMinY];
    self.pageSyncInterval = 2.0;
    // 面板打开后立即按 0.5 秒节奏轮询，别沿用空闲时的 5 秒间隔；
    // 下一次 poll 会按真实的播放/暂停状态重新计算间隔
    [self poll];
    [self scheduleMainTimerWithInterval:0.5];
    // 没有媒体时不对浏览器发 AppleScript，避免无关的自动化授权提示
    if (self.hasMedia) {
        [self syncRateFromPage];
        [self fetchArtworkIfNeeded];
    }
}

// 点击封面：切到系统 Now Playing 对应的应用；浏览器再按媒体标题定位到具体标签页
- (void)jumpToNowPlaying:(id)sender {
    if (!self.hasMedia) return;

    NSString *browser = [self pageControlBundleID];
    NSString *appBundle = browser.length ? browser : self.nowPlayingSourceAppBundleID;
    if (!appBundle.length) return;

    if (self.popover.isShown) {
        // 这是主动跳到别的应用，不要再把焦点还给打开面板前的应用
        self.suppressPopoverFocusRestore = YES;
        [self.popover close];
    }

    NSRunningApplication *app =
        [NSRunningApplication runningApplicationsWithBundleIdentifier:appBundle].firstObject;
    if (!app && [appBundle hasPrefix:@"FallbackIdentifier-"]) {
        NSString *pidText = [appBundle substringFromIndex:@"FallbackIdentifier-".length];
        NSScanner *scanner = [NSScanner scannerWithString:pidText];
        long long processID = 0;
        if ([scanner scanLongLong:&processID] && scanner.isAtEnd && processID > 0) {
            app = [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)processID];
            if (app) Log(@"jump target resolved from Electron fallback PID");
        }
    }
    if (!app) {
        Log(@"jump target application unavailable");
        return;
    }
    [app activateWithOptions:NSApplicationActivateIgnoringOtherApps];

    if (!browser.length) return;
    BrowserJSDialect dialect = BrowserDialectFor(browser);
    if (dialect == BrowserJSDialectNone) return;

    NSString *appName = BrowserInfo(browser)[@"name"];
    NSString *targetTitle = self.titleText ?: @"";
    NSString *source = BrowserTabScript(appName, dialect, targetTitle, @"", YES);
    // 连点封面只保留最后一次请求；已经开始的脚本无法取消，但排队中的旧请求直接丢弃
    self.focusRequestGeneration += 1;
    NSUInteger generation = self.focusRequestGeneration;
    // 查询/切换标签页也走 AppleScript，放到独立后台队列，
    // 避免排在倍速同步等全标签页脚本后面而延迟切标签
    dispatch_async(self.focusTabQueue, ^{
        if (generation != self.focusRequestGeneration) {
            Log(@"focus tab request superseded (target=%@)", targetTitle);
            return;
        }
        NSAppleScript *script = [[NSAppleScript alloc] initWithSource:source];
        NSDictionary *error = nil;
        NSAppleEventDescriptor *result = [script executeAndReturnError:&error];
        NSString *value = result.stringValue;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) {
                Log(@"focus tab failed in %@ (target=%@): %@", appName, targetTitle,
                    error[NSAppleScriptErrorMessage] ?: error);
            } else if ([value hasPrefix:@"nomatch"]) {
                Log(@"focus tab: no matching tab in %@ (target=%@) %@", appName, targetTitle, value);
            } else if ([value hasPrefix:@"match"]) {
                Log(@"focus tab %@ (target=%@): %@", appName, targetTitle, value);
            } else {
                Log(@"focus tab %@ unexpected result: %@", appName, value ?: @"(nil)");
            }
        });
    });
}

- (void)updatePlayButtonState {
    NSString *symbol = self.playing ? @"pause.fill" : @"play.fill";
    NSString *label = self.playing ? @"Pause" : @"Play";
    self.playButton.image = Symbol(symbol);
    self.playButton.accessibilityLabel = label;
    if (self.popoverPlayButton) {
        self.popoverPlayButton.image = SymbolSized(symbol, 22);
        self.popoverPlayButton.accessibilityLabel = label;
    }
    [self updateStatusItemAppearance];
}

// 状态栏图标跟随播放状态，tooltip 显示当前标题/歌手，面板关着也能看到
- (void)updateStatusItemAppearance {
    NSStatusBarButton *button = self.statusItem.button;
    if (!button) return;
    NSString *symbol = self.playing ? @"pause.rectangle.fill" : @"play.rectangle.fill";
    if (![symbol isEqualToString:self.lastStatusSymbol]) {
        // 复用全局符号缓存，播放/暂停来回切换时不再重复创建位图
        NSImage *icon = Symbol(symbol);
        if (icon) {
            icon.template = YES;
            button.image = icon;
            self.lastStatusSymbol = symbol;
        }
    }
    NSString *title = self.titleText.length ? self.titleText : @"Touch Bar Player";
    NSString *artist = self.hasMedia ? (self.artistText ?: @"") : @"";
    // 每轮 poll 都会调到这里：标题/歌手没变就不再拼 tooltip、不再写按钮
    if (LyricsStringsEqual(self.lastStatusTitle, title) &&
        LyricsStringsEqual(self.lastStatusArtist, artist)) {
        return;
    }
    self.lastStatusTitle = title;
    self.lastStatusArtist = artist;
    NSString *tooltip = artist.length ? [NSString stringWithFormat:@"%@ — %@", title, artist] : title;
    if (![button.toolTip isEqualToString:tooltip]) {
        button.toolTip = tooltip;
        button.accessibilityLabel = tooltip;
    }
}

- (void)updatePopoverProgress {
    if (!self.popoverProgress || self.popoverProgress.dragging) return;
    double duration = self.duration;
    double position = [self interpolatedPosition];
    double ratio = duration > 0 ? MIN(MAX(position / duration, 0), 1) : 0;
    BOOL live = self.hasMedia && duration <= 0;
    self.popoverProgress.live = live;
    // 暂停时位置不变，值相同就不再重绘；时间文本也只在秒数变化时才写
    if (fabs(ratio - self.popoverProgress.progress) > 1e-7) {
        self.popoverProgress.progress = ratio;
        [self.popoverProgress setNeedsDisplay:YES];
    }
    NSString *left = TimeText(position);
    if (![left isEqualToString:self.popoverTimeLeft.stringValue]) {
        self.popoverTimeLeft.stringValue = left;
    }
    // 直播时进度条位置已经是 LIVE 药丸，右侧不再重复
    NSString *right = live ? @"" : TimeText(duration);
    if (![right isEqualToString:self.popoverTimeRight.stringValue]) {
        self.popoverTimeRight.stringValue = right;
    }
}

- (void)updatePopover {
    if (!self.popoverTitle) return;
    // hasMedia 为 YES 时绝不显示 No media playing（页面兜底标题到达前只短暂显示 Media playing）
    NSString *title = self.titleText.length ? self.titleText
        : (self.hasMedia ? @"Media playing" : @"No media playing");
    if (![self.popoverTitle.stringValue isEqualToString:title]) {
        self.popoverTitle.stringValue = title;
        self.popoverTitle.toolTip = self.titleText.length ? self.titleText : nil;
    }
    NSString *artist = self.hasMedia ? (self.artistText ?: @"") : @"";
    if (![self.popoverArtist.stringValue isEqualToString:artist]) {
        self.popoverArtist.stringValue = artist;
        self.popoverArtist.toolTip = artist.length ? artist : nil;
    }
    self.popoverArtist.hidden = artist.length == 0;
    if (self.popoverPlayingUI != self.playing) {
        self.popoverPlayingUI = self.playing;
        self.popoverPlayButton.image = SymbolSized(self.playing ? @"pause.fill" : @"play.fill", 22);
        self.popoverPlayButton.accessibilityLabel = self.playing ? @"Pause" : @"Play";
    }
    if (self.popoverSpeedButton) {
        NSString *speed = [NSString stringWithFormat:@"%gx", self.rate > 0 ? self.rate : 1.0];
        if (![self.popoverSpeedButton.title isEqualToString:speed]) {
            self.popoverSpeedButton.title = speed;
        }
    }

    [self updatePopoverProgress];

    // 缩略图在后台生成并缓存，这里只换引用；没有封面时显示音符占位
    NSImage *artworkImage = self.artworkImage ?: SymbolSized(@"music.note", 24);
    if (self.popoverArtwork.image != artworkImage) {
        self.popoverArtwork.image = artworkImage;
    }

    [self updateLyricsDisplay];
}

- (BOOL)browserOnly {
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"BrowserOnly"];
}

- (void)toggleBrowserOnly:(NSMenuItem *)item {
    BOOL value = ![[NSUserDefaults standardUserDefaults] boolForKey:@"BrowserOnly"];
    [[NSUserDefaults standardUserDefaults] setBool:value forKey:@"BrowserOnly"];
    item.state = value ? NSControlStateValueOn : NSControlStateValueOff;
    [self poll];
}

- (BOOL)pageSyncEnabled {
    return ![[NSUserDefaults standardUserDefaults] boolForKey:@"PageSyncDisabled"];
}

- (void)togglePageSync:(NSMenuItem *)item {
    BOOL enabled = ![self pageSyncEnabled];
    [[NSUserDefaults standardUserDefaults] setBool:!enabled forKey:@"PageSyncDisabled"];
    item.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.lastPageSyncAt = 0;
    self.pausedProbeInterval = 5.0;
    self.pageSyncInterval = 2.0;
    self.lastRateScanAt = 0;
}

- (void)forceRefresh {
    // 点 Control Strip 图标说明显示器已经点亮
    [self resumeAfterDisplayWake];
    // 点 Control Strip 图标 = 从最小化恢复；没有媒体时也展开空闲控制条。
    // 已经展开时只刷新数据，避免闪一下；恢复时直接 present，不背靠背 dismiss+present
    self.userCollapsed = NO;
    BOOL visible = [[self.bar valueForKey:@"visible"] boolValue];
    if (!self.presented || !visible) {
        [self presentBar];
    }
    [self poll];
    // 用户点图标说明正要操作：先确认系统会话不是已经关掉的视频
    [self verifyNowPlayingSessionAgainstPageForce:YES];
}

- (void)quit {
    // 清理统一交给 applicationWillTerminate，避免重复 dismiss
    [NSApp terminate:nil];
}

- (void)openLog:(id)sender {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:LogPath()]];
}

- (void)showAbout:(id)sender {
    NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
    NSString *version = info[@"CFBundleShortVersionString"] ?: @"?";
    NSString *build = info[@"CFBundleVersion"] ?: @"?";
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Touch Bar Player";
    alert.informativeText = [NSString stringWithFormat:
        @"Version %@ (%@)\n\n"
         "Controls web video from the Touch Bar. Uses private MediaRemote, NSTouchBar and "
         "DFRFoundation APIs, so it is meant for local use only.",
        version, build];
    if (NSApp.applicationIconImage) alert.icon = NSApp.applicationIconImage;
    [alert addButtonWithTitle:@"OK"];
    [NSApp activateIgnoringOtherApps:YES];
    [alert runModal];
}

#pragma mark - Touch Bar

- (NSTouchBarItem *)touchBar:(NSTouchBar *)touchBar makeItemForIdentifier:(NSTouchBarItemIdentifier)identifier {
    // 按 identifier 缓存并复用 item，保证 self.playButton 等引用永远指向屏幕上的实例
    NSCustomTouchBarItem *cached = self.touchBarItems[identifier];
    if (cached) return cached;
    if ([identifier isEqualToString:kPlayItem]) {
        NSButton *button = [NSButton buttonWithImage:Symbol(@"play.fill") target:self action:@selector(togglePlayPause:)];
        button.bordered = NO;
        button.accessibilityLabel = @"Play";
        SizeButton(button, 36);
        button.enabled = self.hasMedia;
        NSCustomTouchBarItem *item = [[NSCustomTouchBarItem alloc] initWithIdentifier:identifier];
        item.view = button;
        item.customizationLabel = @"Play/Pause";
        self.playButton = button;
        self.touchBarItems[identifier] = item;
        return item;
    }

    if ([identifier isEqualToString:kPrevItem] || [identifier isEqualToString:kNextItem]) {
        BOOL forward = [identifier isEqualToString:kNextItem];
        NSButton *button = [NSButton buttonWithImage:Symbol(forward ? @"forward.end.fill" : @"backward.end.fill")
                                              target:self
                                              action:@selector(switchEpisode:)];
        button.bordered = NO;
        button.accessibilityLabel = forward ? @"Next Episode" : @"Previous Episode";
        SizeButton(button, 36);
        button.tag = forward ? 1 : -1;
        button.enabled = self.episodeControlsEnabled;
        NSCustomTouchBarItem *item = [[NSCustomTouchBarItem alloc] initWithIdentifier:identifier];
        item.view = button;
        item.customizationLabel = forward ? @"Next Episode" : @"Previous Episode";
        if (forward) self.nextButton = button; else self.prevButton = button;
        self.touchBarItems[identifier] = item;
        return item;
    }

    if ([identifier isEqualToString:kBackItem] || [identifier isEqualToString:kForwardItem]) {
        BOOL forward = [identifier isEqualToString:kForwardItem];
        NSButton *button = [NSButton buttonWithImage:Symbol(forward ? @"goforward.10" : @"gobackward.10")
                                              target:self
                                              action:@selector(skip10:)];
        button.bordered = NO;
        button.accessibilityLabel = forward ? @"Skip Forward 10 Seconds" : @"Skip Back 10 Seconds";
        SizeButton(button, 36);
        button.tag = forward ? 1 : -1;
        button.enabled = self.seekControlsEnabled;
        NSCustomTouchBarItem *item = [[NSCustomTouchBarItem alloc] initWithIdentifier:identifier];
        item.view = button;
        item.customizationLabel = forward ? @"Forward 10 Seconds" : @"Back 10 Seconds";
        if (forward) self.forwardButton = button; else self.backButton = button;
        self.touchBarItems[identifier] = item;
        return item;
    }

    if ([identifier isEqualToString:kSpeedItem]) {
        NSButton *button = [NSButton buttonWithTitle:@"1.0x" target:self action:@selector(cycleSpeed:)];
        button.bordered = NO;
        button.accessibilityLabel = @"Playback Speed";
        // 只放倍速文字：宽度收到刚好够 "0.75x"，右侧不会空出一大截；
        // 拖动时的时间改到歌词位区域显示
        button.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightSemibold];
        SizeButton(button, 52);
        button.enabled = self.browserControlsEnabled;
        NSCustomTouchBarItem *item = [[NSCustomTouchBarItem alloc] initWithIdentifier:identifier];
        item.view = button;
        item.customizationLabel = @"Speed";
        self.speedButton = button;
        self.touchBarItems[identifier] = item;
        return item;
    }

    if ([identifier isEqualToString:kLyricsItem]) {
        // 歌词位加宽：进度条更长，右侧紧接只占文字宽度的倍速按钮
        NSView *container = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 286, 30)];
        container.translatesAutoresizingMaskIntoConstraints = NO;
        [container.widthAnchor constraintEqualToConstant:286].active = YES;
        [container.heightAnchor constraintEqualToConstant:30].active = YES;

        // 标准 NSSlider 负责接收触控栏上的触摸；歌词画在它上面但不参与命中测试
        ScrubSlider *slider = [[ScrubSlider alloc] initWithFrame:NSMakeRect(0, 0, 286, 30)];
        slider.minValue = 0;
        slider.maxValue = 1;
        slider.doubleValue = 0;
        slider.continuous = YES;
        slider.focusRingType = NSFocusRingTypeNone;
        slider.alphaValue = 0.01;
        slider.accessibilityLabel = @"Playback Progress";
        // action 作为 cell tracking 之外的兜底；两者都触发时靠 barScrubbing 去重
        slider.target = self;
        slider.action = @selector(barSliderChanged:);
        [container addSubview:slider];

        LyricsLineView *view = [[LyricsLineView alloc] initWithFrame:NSMakeRect(0, 0, 286, 30)];
        view.showsContextLines = NO;
        view.showsProgress = YES;
        view.accessibilityLabel = @"Lyrics and playback progress";
        [container addSubview:view];

        __weak typeof(self) weakSelf = self;
        if ([slider.cell isKindOfClass:[ScrubSliderCell class]]) {
            ScrubSliderCell *cell = (ScrubSliderCell *)slider.cell;
            cell.onBegin = ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf barScrubBegan];
            };
            cell.onChange = ^(double ratio) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf barScrubToRatio:ratio];
            };
            cell.onEnd = ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf barScrubEnded];
            };
        }

        NSCustomTouchBarItem *item = [[NSCustomTouchBarItem alloc] initWithIdentifier:identifier];
        item.view = container;
        item.customizationLabel = @"Lyrics";
        self.lyricsBarView = view;
        self.lyricsBarSlider = slider;
        self.touchBarItems[identifier] = item;
        return item;
    }

    return nil;
}

- (void)syncControlStripPresence {
    // 控制条常驻，图标也跟着常驻：最小化后靠它恢复，与是否有媒体无关
    SetControlStripPresence(kControlStripItem, YES);
}

- (void)presentBar {
    if (self.terminating) return;
    SEL selector = NSSelectorFromString(@"presentSystemModalTouchBar:placement:systemTrayItemIdentifier:");
    if (![NSTouchBar respondsToSelector:selector]) return;
    // 歌词栏是否参与在这期间可能已经变化，只在变化时重设 identifiers，避免重建视图树
    NSArray<NSTouchBarItemIdentifier> *identifiers = [self barIdentifiers];
    if (![self.bar.defaultItemIdentifiers isEqualToArray:identifiers]) {
        self.bar.defaultItemIdentifiers = identifiers;
    }
    // 托盘标识和 Control Strip 图标对应
    ((void (*)(id, SEL, NSTouchBar *, NSInteger, NSTouchBarItemIdentifier))objc_msgSend)([NSTouchBar class], selector, self.bar, 0, kControlStripItem);
    self.presented = YES;
    // 先乐观地当作可见，KVO 随后按系统真实状态修正
    self.barVisible = YES;
    self.userCollapsed = NO;
    self.lastPresentAt = [NSDate timeIntervalSinceReferenceDate];
    [self syncControlStripPresence];
    [self refreshFastTimer];
    // 每次重新挂载后系统可能把关闭箱状态重置，重新声明一次
    ShowSystemModalCloseBox(YES);
    // 歌词项目可能刚被创建，补一次进度和歌词，避免出现空白的 0%
    [self updateLyricsDisplay];
}

- (void)dismissBar {
    // 系统模态条已经不可见时不再重复调用私有接口；
    // 用 KVC 读 visible，覆盖 presented 状态和实际可见性不同步的情况
    BOOL visible = [[self.bar valueForKey:@"visible"] boolValue];
    self.barVisible = NO;
    if (!self.presented && !visible) {
        [self refreshFastTimer];
        return;
    }

    self.dismissingBarInternally = YES;
    SEL selector = NSSelectorFromString(@"dismissSystemModalTouchBar:");
    if ([NSTouchBar respondsToSelector:selector]) {
        ((void (*)(id, SEL, NSTouchBar *))objc_msgSend)([NSTouchBar class], selector, self.bar);
    }
    if (self.presented) Log(@"bar dismissed by app");
    self.presented = NO;
    self.dismissingBarInternally = NO;
    // 系统收起模态条时可能顺带移除图标，重新声明一次保证最小化入口还在；退出时不再声明
    if (!self.terminating) [self syncControlStripPresence];
    [self refreshFastTimer];
}

// 用户点系统关闭箱（或按 Esc）只做“最小化”：控制条隐藏，右侧图标保持不变
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (object == self.bar && [keyPath isEqualToString:@"visible"]) {
        BOOL visible = [change[NSKeyValueChangeNewKey] boolValue];
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        Log(@"bar visible=%d (presented=%d)", visible, self.presented);
        if (visible) {
            // 屏幕上有这条 bar：presented/barVisible 必须同步为真，避免状态失同步导致后续不再刷新
            self.presented = YES;
            self.userCollapsed = NO;
            // 触控栏能显示说明显示器已经点亮：作为唤醒通知的兜底
            [self resumeAfterDisplayWake];
        }
        BOOL visibilityChanged = self.barVisible != visible;
        self.barVisible = visible;
        if (visibilityChanged) {
            // 触控栏被系统藏起来（Fn 切到功能键、锁屏、别的应用接管）时，
            // 没有界面需要刷新：停掉快速定时器，轮询也回到后台节奏
            [self refreshFastTimer];
            [self scheduleMainTimerWithInterval:[self desiredPollInterval]];
            if (visible && self.presented) {
                // 重新出现时先把歌词/进度画对，再补一次数据
                [self updateLyricsDisplay];
                if (!self.terminating) [self poll];
            }
            if (visible) {
                // 系统重新显示控制条时顺手恢复关闭箱（只在可见性变化时调用，减少 DFR IPC）
                ShowSystemModalCloseBox(YES);
            }
        }
        if (!visible && self.presented && !self.dismissingBarInternally &&
            !self.terminating && [NSApp isActive] && now - self.lastPresentAt > 1.0) {
            // 只有本应用在前台时才可能是用户点了关闭箱；
            // 切到别的应用、按 Fn、锁屏等导致的隐藏不算
            self.presented = NO;
            self.userCollapsed = YES;
            // 图标常驻；空闲或有媒体时点图标都能恢复
            [self syncControlStripPresence];
            [self refreshFastTimer];
            Log(@"bar minimized by user");
        }
        return;
    }
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
}

#pragma mark - Now Playing

- (NSString *)frontmostBrowserBundleID {
    NSString *bundleID = [[NSWorkspace sharedWorkspace] frontmostApplication].bundleIdentifier ?: @"";
    return BrowserInfo(bundleID) ? bundleID : nil;
}

- (BOOL)browserIsFrontmost {
    return [self frontmostBrowserBundleID] != nil;
}

- (BOOL)appIsRunningWithBundleID:(NSString *)bundleID {
    if (!bundleID.length) return NO;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    // 全量扫描只做兜底：启动/激活/退出通知会实时维护这份集合
    if (now - self.runningAppsCacheAt > 10.0) {
        NSMutableSet<NSString *> *running = [NSMutableSet set];
        for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
            NSString *identifier = app.bundleIdentifier;
            if (identifier.length) [running addObject:identifier];
        }
        self.runningBundleIDs = running;
        self.runningAppsCacheAt = now;
    }
    return [self.runningBundleIDs containsObject:bundleID];
}

- (void)workspaceApplicationActivated:(NSNotification *)notification {
    NSRunningApplication *app = notification.userInfo[NSWorkspaceApplicationKey];
    NSString *bundleID = app.bundleIdentifier;
    // 刚激活的应用肯定在运行：补进缓存，下一次判断不必全量扫描
    if (bundleID.length) [self.runningBundleIDs addObject:bundleID];
    // 音乐 App 重新激活时也恢复歌词位置校准（用户可能刚补了 Automation 权限）
    if ([self.musicClockUnavailableApps containsObject:bundleID]) {
        [self.musicClockUnavailableApps removeObject:bundleID];
    }
    // 浏览器重新激活时给它一次自愈机会（用户刚打开 JS 权限或上次只是瞬态报错），不必重启 TouchBarPlayer
    if ([self.jsUnsupportedBrowsers containsObject:bundleID]) {
        [self.jsUnsupportedBrowsers removeObject:bundleID];
        Log(@"cleared transient jsUnsupported flag for %@", bundleID);
    }
    if (!BrowserInfo(bundleID)) return;
    // browserOnly 模式下控制条会随浏览器失焦收起，回到浏览器时尽快重新挂上
    if ([self browserOnly]) [self poll];
    // 回到浏览器就重置页面同步退避：多 P 分集标题、倍速都能尽快读到
    self.lastPageSyncAt = 0;
    self.pageSyncInterval = 2.0;
    // 回到系统 Now Playing 的来源浏览器：校验会话是否还真的存在（关标签后的僵尸会话）
    if ([bundleID isEqualToString:self.nowPlayingSourceBrowserBundleID ?: @""]) {
        [self verifyNowPlayingSessionAgainstPageForce:YES];
    }
    if ([bundleID isEqualToString:self.activeBrowserBundleID]) return;
    self.activeBrowserBundleID = bundleID;
    Log(@"active browser: %@", BrowserInfo(bundleID)[@"name"]);
}

- (void)workspaceApplicationLaunched:(NSNotification *)notification {
    NSString *bundleID = [notification.userInfo[NSWorkspaceApplicationKey] bundleIdentifier];
    if (bundleID.length) [self.runningBundleIDs addObject:bundleID];
}

- (void)workspaceApplicationTerminated:(NSNotification *)notification {
    NSRunningApplication *terminatedApp = notification.userInfo[NSWorkspaceApplicationKey];
    NSString *bundleID = terminatedApp.bundleIdentifier;
    if (bundleID.length) {
        // 让下一次判断重新拉取运行列表；同时在当前缓存里立刻移除
        [self.runningBundleIDs removeObject:bundleID];
        self.runningAppsCacheAt = 0;
    }
    if (self.screenAsleep) return;
    // 当前媒体来源或桥接播放器进程退出：立刻重查来源与播放状态，不等下一轮慢轮询
    pid_t terminatedPID = terminatedApp.processIdentifier;
    BOOL bridgeSourceExited = NO;
    if (terminatedPID > 0 && self.projectBridgeState) {
        pid_t bridgePID = (pid_t)[self.projectBridgeState[@"processId"] intValue];
        bridgeSourceExited = bridgePID > 0 && bridgePID == terminatedPID;
    }
    BOOL sourceExited =
        (bundleID.length && ([bundleID isEqualToString:self.nowPlayingSourceAppBundleID ?: @""] ||
                             [bundleID isEqualToString:self.nowPlayingSourceBrowserBundleID ?: @""])) ||
        bridgeSourceExited;
    if (!sourceExited) return;
    Log(@"now playing source app terminated: %@", bundleID ?: @"unknown");
    self.sourceQueryRequested = YES;
    self.lastSourceQueryAt = 0;
    self.sourceQueryInFlight = NO;
    self.sourceQueryGeneration += 1;
    [self poll];
    // MediaRemote 清理退出进程会话可能稍慢，补一次延迟确认避免残留
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!self.screenAsleep) [self poll];
    });
}

- (BOOL)currentMediaSourceIsRunning {
    NSString *sourceApp = self.nowPlayingSourceAppBundleID;
    if (!sourceApp.length) return YES;
    long long fallbackPID = [self fallbackProcessIDFromIdentifier:sourceApp];
    if (fallbackPID > 0) {
        // NSRunningApplication 只覆盖 GUI App，对 helper/渲染进程会返回 nil；kill(pid,0) 覆盖所有进程
        return kill((pid_t)fallbackPID, 0) == 0 || errno == EPERM;
    }
    // 对从未在 GUI 运行列表出现过的 bundle（如后台 helper）不按退出处理，避免误判活着的媒体
    if (![self.seenRunningSourceBundles containsObject:sourceApp]) {
        if ([self appIsRunningWithBundleID:sourceApp]) {
            [self.seenRunningSourceBundles addObject:sourceApp];
            return YES;
        }
        return YES;
    }
    return [self appIsRunningWithBundleID:sourceApp];
}

// 显示器休眠时触控栏、状态栏都不可见：直接停表，熄屏期间一次轮询都不做。
// 恢复有三路独立信号：系统唤醒通知、触控栏重新可见、用户操作应用，
// 任何一路先到都会立刻补一次数据，不依赖唤醒通知一定送达
- (void)screensDidSleep:(NSNotification *)notification {
    if (self.screenAsleep) return;
    self.screenAsleep = YES;
    // 休眠期间音频不推进但墙钟会走：作废旧桥接锚点，唤醒后等播放器下一次真实写入再采用
    self.projectBridgeMinUpdatedAt = NSDate.date.timeIntervalSince1970 * 1000.0;
    self.projectBridgeState = nil;
    self.projectBridgeLastAppliedUpdate = 0;
    [self.timer invalidate];
    self.timer = nil;
    self.scheduledPollInterval = 0;
    [self refreshFastTimer];
    Log(@"screens slept; polling stopped");
}

- (void)screensDidWake:(NSNotification *)notification {
    [self resumeAfterDisplayWake];
}

// 显示器重新点亮：恢复轮询并立即补一次状态，避免状态栏/歌词停在睡前
- (void)resumeAfterDisplayWake {
    if (!self.screenAsleep) return;
    self.screenAsleep = NO;
    Log(@"display active; polling resumed");
    [self poll];
    // 熄屏期间浏览器可能已经关掉了视频：唤醒后立即校验一次，别让僵尸会话留在控制条上
    [self verifyNowPlayingSessionAgainstPageForce:YES];
    [self updateLyricsDisplay];
    [self refreshFastTimer];
}

- (void)refreshNowPlayingSource {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (self.sourceQueryInFlight) {
        if (now - self.sourceQueryStartedAt < 2.0) return;
        Log(@"now playing source query timed out; retrying");
    }
    MRGetNowPlayingClientFn getClient =
        (MRGetNowPlayingClientFn)MediaRemoteSymbol("MRMediaRemoteGetNowPlayingClient");
    if (!getClient) return; // 接口不可用：继续沿用旧的“前台浏览器”逻辑

    // 只有在真正发起查询时才消费 sourceQueryRequested / 更新时间，避免 2s 在飞早退吞掉变更请求
    self.sourceQueryRequested = NO;
    self.lastSourceQueryAt = now;
    self.sourceQueryInFlight = YES;
    self.sourceQueryStartedAt = now;
    self.sourceQueryGeneration += 1;
    NSUInteger generation = self.sourceQueryGeneration;
    getClient(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(id client) {
        NSString *bundle = MRClientStringProperty(client, "MRNowPlayingClientGetBundleIdentifier");
        NSString *parent = MRClientStringProperty(client, "MRNowPlayingClientGetParentAppBundleIdentifier");
        dispatch_async(dispatch_get_main_queue(), ^{
            // 超时后已经发起新查询：旧回调直接丢弃
            if (generation != self.sourceQueryGeneration) return;
            self.sourceQueryInFlight = NO;
            [self applyNowPlayingSourceBundle:bundle parent:parent];
        });
    });
}

- (void)applyNowPlayingSourceBundle:(NSString *)bundle parent:(NSString *)parent {
    if (bundle.length || parent.length) {
        NSString *browser = [self browserBundleIDForSourceBundle:bundle parent:parent];
        // 点击封面时用这个 bundle 激活应用；Safari 等来源是子系统，需要回到宿主应用
        NSString *appBundle = browser.length ? browser : (parent.length ? parent : bundle);
        BOOL rawAppChanged = self.nowPlayingSourceKnown &&
                             self.nowPlayingSourceAppBundleID.length > 0 &&
                             ![self.nowPlayingSourceAppBundleID isEqualToString:appBundle];
        // FallbackIdentifier-<pid> 与真实 bundleIdentifier 指向同一进程时不算换应用，避免清标题/歌词抖动
        BOOL sameProcess = NO;
        long long oldPid = [self fallbackProcessIDFromIdentifier:self.nowPlayingSourceAppBundleID];
        long long newPid = [self fallbackProcessIDFromIdentifier:appBundle];
        if (oldPid > 0 && newPid == 0) {
            NSRunningApplication *ra = [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)oldPid];
            sameProcess = ra.bundleIdentifier.length && [ra.bundleIdentifier isEqualToString:appBundle];
        } else if (newPid > 0 && oldPid == 0) {
            NSRunningApplication *ra = [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)newPid];
            sameProcess = ra.bundleIdentifier.length && [ra.bundleIdentifier isEqualToString:self.nowPlayingSourceAppBundleID];
        }
        BOOL appChanged = rawAppChanged && !sameProcess;
        if (appChanged) {
            // 系统「正在播放」换到了另一个应用：旧应用的标题、歌手和歌词不再有效。
            // 新会话（常见于网页视频）可能暂时不上报标题，不能把上一首歌的信息留在界面上。
            Log(@"now playing app changed: %@ -> %@ (clearing stale metadata)",
                self.nowPlayingSourceAppBundleID, appBundle);
            self.titleText = nil;
            self.titleIsPageFallback = NO;
            self.artistText = nil;
            self.rate = 0;
            self.pageGeneration += 1;
            self.externalClockOffset = 0;
            self.lastExternalClockCalibrationAt = 0;
            if (self.speedButton && !self.barScrubbing) self.speedButton.title = @"1x";
            [self clearLyricsStateRePresenting:YES];
            [self updateStatusItemAppearance];
            if (self.popover.isShown) {
                [self updatePopover];
            }
        }
        NSString *previousSourceApp = self.nowPlayingSourceAppBundleID;
        BOOL changed = !self.nowPlayingSourceKnown ||
                       !LyricsStringsEqual(self.nowPlayingSourceBrowserBundleID, browser);
        self.nowPlayingSourceMissCount = 0;
        self.nowPlayingSourceKnown = YES;
        self.nowPlayingSourceBrowserBundleID = browser;
        self.nowPlayingSourceAppBundleID = appBundle;
        if (changed) {
            Log(@"now playing source: %@ (bundle=%@ parent=%@ app=%@)",
                browser ?: @"non-browser", bundle ?: @"-", parent ?: @"-", appBundle ?: @"-");
        }
        // 仅在来源 bundle 变化时强制重放一次桥接，避免 Fallback -> 真实 bundle 切换时身份/歌词卡住
        BOOL sourceBundleChanged = ![previousSourceApp isEqualToString:appBundle];
        [self applyProjectBridgeStateIfMatchingCurrentMediaForce:sourceBundleChanged];
        [self refreshControlAvailability];
        // 切到浏览器新媒体后立刻读一次页面标题/状态（含 Safari 不上报 title 的情况），不用等页面轮询退避
        if (sourceBundleChanged && browser.length && self.hasMedia &&
            [self pageSyncEnabled] && [self pageControlIsFrontmost]) {
            self.lastPageSyncAt = [NSDate timeIntervalSinceReferenceDate];
            [self syncPageStateFromCurrentTab:YES];
        }
        return;
    }

    // 暂停/换曲瞬间可能拿不到 client，连续多次失败才清掉来源
    self.nowPlayingSourceMissCount += 1;
    if (self.nowPlayingSourceMissCount >= 5 && (self.nowPlayingSourceKnown || self.nowPlayingSourceBrowserBundleID)) {
        self.nowPlayingSourceKnown = NO;
        self.nowPlayingSourceBrowserBundleID = nil;
        self.nowPlayingSourceAppBundleID = nil;
        Log(@"now playing source unknown");
        [self refreshControlAvailability];
    }
}

- (long long)fallbackProcessIDFromIdentifier:(NSString *)identifier {
    NSString *prefix = @"FallbackIdentifier-";
    if (![identifier hasPrefix:prefix]) return 0;
    NSScanner *scanner = [NSScanner scannerWithString:[identifier substringFromIndex:prefix.length]];
    long long pid = 0;
    if ([scanner scanLongLong:&pid] && scanner.isAtEnd && pid > 0) return pid;
    return 0;
}

- (BOOL)browserMediaSource {
    if (self.nowPlayingSourceKnown) return self.nowPlayingSourceBrowserBundleID.length > 0;
    return [self frontmostBrowserBundleID] != nil;
}

// 非浏览器媒体（音乐、播客）不让倍速误导用户，但上一曲/下一曲走系统媒体命令对任何来源都有效；
// 直播等无时长媒体禁用快进快退
- (void)refreshControlAvailability {
    BOOL browser = self.hasMedia && [self browserMediaSource];
    BOOL episode = self.hasMedia;
    BOOL seek = self.hasMedia && self.duration > 0;
    BOOL changed = browser != self.browserControlsEnabled ||
                   episode != self.episodeControlsEnabled ||
                   seek != self.seekControlsEnabled;

    self.browserControlsEnabled = browser;
    self.episodeControlsEnabled = episode;
    self.seekControlsEnabled = seek;
    if (changed) {
        self.prevButton.enabled = episode;
        self.nextButton.enabled = episode;
        self.speedButton.enabled = browser;
        self.backButton.enabled = seek;
        self.forwardButton.enabled = seek;
        self.popoverPrevButton.enabled = episode;
        self.popoverNextButton.enabled = episode;
        self.popoverSpeedButton.enabled = browser;
        self.popoverBackButton.enabled = seek;
        self.popoverForwardButton.enabled = seek;
        Log(@"controls: browser=%d episode=%d seek=%d", browser, episode, seek);
    }
    // 播放按钮只跟随有无媒体，每次调用都更新，避免直播等 browser/seek 状态不变时漏掉
    self.playButton.enabled = self.hasMedia;
    self.popoverPlayButton.enabled = self.hasMedia;
}

- (NSString *)browserBundleIDForSourceBundle:(NSString *)bundle parent:(NSString *)parent {
    if (BrowserInfo(bundle)) return bundle;
    // Safari 的 Now Playing 来自 WebKit.GPU，需要靠 parent 回到 Safari 本体
    if (BrowserInfo(parent)) return parent;
    return nil;
}

// 页面控制目标：优先跟随系统 Now Playing 的真实来源；来源未知时退回旧逻辑
- (NSString *)pageControlBundleID {
    if (self.nowPlayingSourceKnown) {
        NSString *browser = self.nowPlayingSourceBrowserBundleID;
        if (browser.length && [self appIsRunningWithBundleID:browser]) return browser;
        return nil; // 音乐/播客等非浏览器来源：不误控后台浏览器
    }

    NSString *frontmost = [self frontmostBrowserBundleID];
    if (frontmost) {
        self.activeBrowserBundleID = frontmost;
        return frontmost;
    }
    if (BrowserInfo(self.activeBrowserBundleID) && [self appIsRunningWithBundleID:self.activeBrowserBundleID]) {
        return self.activeBrowserBundleID;
    }
    if ([self appIsRunningWithBundleID:@"com.apple.Safari"]) {
        return @"com.apple.Safari";
    }
    NSArray<NSString *> *preferred = @[@"com.google.Chrome", @"com.microsoft.edgemac",
                                       @"company.thebrowser.Browser", @"com.brave.Browser",
                                       @"com.vivaldi.Vivaldi", @"org.chromium.Chromium"];
    for (NSString *bundleID in preferred) {
        if ([self appIsRunningWithBundleID:bundleID]) return bundleID;
    }
    return nil;
}

- (BOOL)pageControlIsFrontmost {
    NSString *target = [self pageControlBundleID];
    if (!target.length) return NO;
    // 后台倍速同步只认目标浏览器真的在前台；面板打开只是本应用在前台，
    // 不能因此让浏览器在后台也每 2 秒跑一次 AppleScript
    NSString *frontmost = [[NSWorkspace sharedWorkspace] frontmostApplication].bundleIdentifier ?: @"";
    return [frontmost isEqualToString:target];
}

- (void)poll {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    self.lastPollAt = now;
    [self readProjectBridgeState];
    [self requestNowPlayingInfo];

    // 来源变化很少：有通知时应用变更会立刻触发查询，这里只做很慢的兜底；
    // 有查询挂起超过 2s 时也进 refreshNowPlayingSource 走超时重试，不让 sourceQueryInFlight 卡 300 秒
    NSTimeInterval sourceInterval = self.notificationsActive ? 60.0 : (self.hasMedia ? 5.0 : 10.0);
    if (self.sourceQueryRequested || now - self.lastSourceQueryAt >= sourceInterval ||
        (self.sourceQueryInFlight && now - self.sourceQueryStartedAt >= 2.0)) {
        [self refreshNowPlayingSource];
    }

    // 每次轮询都可能改变播放/面板/歌词可见状态，顺便按新状态重排定时器
    [self scheduleMainTimerWithInterval:[self desiredPollInterval]];
    [self refreshFastTimer];
}

- (void)requestNowPlayingInfo {
    MRGetNowPlayingInfoFn getInfo = NowPlayingInfoFunction();
    if (!getInfo) {
        static BOOL logged;
        if (!logged) {
            logged = YES;
            Log(@"MediaRemote info API unavailable; now playing disabled");
        }
        self.infoQueryInFlight = NO;
        return;
    }

    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (self.infoQueryInFlight) {
        if (now - self.infoQueryStartedAt < 2.0) return;
        // MediaRemote 偶发不回调：超时后允许重试，旧回调按 generation 丢弃
        Log(@"now playing info query timed out; retrying");
    }
    self.infoQueryInFlight = YES;
    self.infoQueryStartedAt = now;
    self.infoQueryGeneration += 1;
    NSUInteger generation = self.infoQueryGeneration;
    NSUInteger revision = self.nowPlayingRevision;
    dispatch_queue_t queue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
    getInfo(queue, ^(CFDictionaryRef info) {
        // 回调返回后框架可能立刻释放字典；跨队列使用前复制一份持有
        NSDictionary *dict = info ? [(__bridge NSDictionary *)info copy] : nil;
        // 快照里的倍速可能已经过期：再问一次系统真实的播放/暂停状态，
        // 两路结果一起交给主线程，避免用陈旧快照覆盖正确状态
        MRGetIsPlayingFn getIsPlaying = NowPlayingIsPlayingFunction();
        if (!getIsPlaying) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self finishNowPlayingQuery:dict
                              systemPlaying:nil
                                 generation:generation
                                   revision:revision];
            });
            return;
        }
        getIsPlaying(queue, ^(Boolean playing) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self finishNowPlayingQuery:dict
                              systemPlaying:@(playing)
                                 generation:generation
                                   revision:revision];
            });
        });
    });
}

- (void)finishNowPlayingQuery:(NSDictionary *)dict
                systemPlaying:(NSNumber *)systemPlaying
                   generation:(NSUInteger)generation
                     revision:(NSUInteger)revision {
    if (generation != self.infoQueryGeneration) return;
    self.infoQueryInFlight = NO;
    // 系统媒体信息查到即用：即使配对期间又有新通知，也先把这份快照应用上屏，再立即补查更新的，
    // 不因 revision 变化整份丢弃，避免高频通知下进度/状态迟迟不刷新
    [self applyNowPlaying:dict systemPlaying:systemPlaying];
    if (revision != self.nowPlayingRevision && !self.screenAsleep && !self.terminating) {
        [self requestNowPlayingInfo];
    }
}

- (void)setupNowPlayingNotifications {
    MRRegisterNotificationsFn registerFn =
        (MRRegisterNotificationsFn)MediaRemoteSymbol("MRMediaRemoteRegisterForNowPlayingNotifications");
    NSString *infoName = MediaRemoteNotificationName("kMRMediaRemoteNowPlayingInfoDidChangeNotification");
    NSString *appName = MediaRemoteNotificationName("kMRMediaRemoteNowPlayingApplicationDidChangeNotification");
    NSString *playingName = MediaRemoteNotificationName("kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification");
    if (!registerFn || !infoName || !appName || !playingName) {
        // 接口缺失时保持自适应轮询兜底
        Log(@"now playing notifications unavailable; polling only");
        return;
    }
    self.mediaNotifyQueue = dispatch_queue_create("local.touchbarplayer.medianotify", DISPATCH_QUEUE_SERIAL);
    self.nowPlayingAppChangedNotificationName = appName;
    for (NSString *name in @[ infoName, appName, playingName ]) {
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(nowPlayingDidChange:)
                                                     name:name
                                                   object:nil];
    }
    registerFn(self.mediaNotifyQueue);
    self.notificationsActive = YES;
    Log(@"now playing notifications registered");
}

- (void)nowPlayingDidChange:(NSNotification *)notification {
    BOOL sourceMayHaveChanged =
        [notification.name isEqualToString:self.nowPlayingAppChangedNotificationName];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.terminating) return;
        self.nowPlayingRevision += 1;
        if (self.closedSessionProvenGone && !self.pageStateSyncInFlight) {
            // 关标签后系统又推残留快照：用页面探测确认是否真开了新标签；未恢复前保持空闲
            self.lastPageSyncAt = [NSDate timeIntervalSinceReferenceDate];
            [self syncPageStateFromCurrentTab:YES];
        }
        // 只递增 revision 让在途结果作废后自动补查，不在这里强行重置 infoQueryInFlight 导致并发堆积
        if (sourceMayHaveChanged) {
            self.sourceQueryRequested = YES;
        } else if (self.hasMedia || self.lastSourceQueryAt > 0) {
            // 系统有时不换 appName 通知只换 infoName（例如从旧会话切到标题为空的网页媒体）：
            // 媒体信息/播放状态变化也请求重查来源，节流为最多 1 秒一次（GetNowPlayingClient 很轻量）
            NSTimeInterval nowMono = [NSDate timeIntervalSinceReferenceDate];
            if (nowMono - self.lastSourceQueryAt >= 1.0) self.sourceQueryRequested = YES;
        }
        // 熄屏期间不做任何查询；若唤醒通知漏送而显示器其实已经点亮，这里顺手纠正
        if (self.screenAsleep) {
            if (DisplayIsAsleep()) return;
            [self resumeAfterDisplayWake];
            return;
        }
        // 媒体状态变化后立即恢复暂停探测频率
        self.pausedProbeInterval = 5.0;
        // 关标签等系统会话变化（含残留快照不清理的情况）：按 3 秒节流做一次会话归属探测，及时清掉残留
        NSTimeInterval nowTs = [NSDate timeIntervalSinceReferenceDate];
        if (!self.closedSessionProvenGone && self.hasMedia && [self browserMediaSource] &&
            nowTs - self.lastPageSyncAt >= 3.0) {
            self.lastPageSyncAt = nowTs;
            [self syncPageStateFromCurrentTab:YES];
        }
        if (self.notificationPollPending) return;
        self.notificationPollPending = YES;
        NSTimeInterval since = [NSDate timeIntervalSinceReferenceDate] - self.lastPollAt;
        NSTimeInterval delay = MAX(0.12, 0.5 - since);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            self.notificationPollPending = NO;
            if (self.screenAsleep || self.terminating) return;
            [self poll];
        });
    });
}

- (NSTimeInterval)desiredPollInterval {
    // 面板打开时盯得更紧：外部 seek（例如在播放器里点歌词行）能更快反映到歌词；
    // 暂停时进度和歌词都不动，没必要继续 2 Hz 轮询
    // 空快照待确认期间 hasMedia 仍为 YES，必须放在 hasMedia 判断之前，避免退化到 4s/10s 慢轮询
    if (self.missCount > 0 && self.missCount < 3) return 0.8;
    if (self.popover.isShown) return self.playing ? 0.5 : 1.5;
    if (!self.hasMedia) {
        // 真正空闲：新媒体出现时有系统通知负责唤醒，兜底轮询放宽到 30 秒
        return self.notificationsActive ? 30.0 : 5.0;
    }
    if (self.presented && self.barVisible) return self.playing ? 2.0 : 4.0;
    // 控制条不在屏幕上（被系统隐藏或用户最小化）：没有界面在等刷新，放慢
    if (self.notificationsActive) return self.playing ? 5.0 : 10.0;
    return self.playing ? 3.0 : 5.0;
}

// 一次性定时器：按"距离下次该轮询还有多久"重排，空闲时不再固定 2 Hz 唤醒
- (void)scheduleMainTimerWithInterval:(NSTimeInterval)interval {
    // 熄屏或退出期间不排任何轮询：恢复由 resumeAfterDisplayWake 负责
    if (self.screenAsleep || self.terminating) {
        [self.timer invalidate];
        self.timer = nil;
        self.scheduledPollInterval = 0;
        return;
    }
    if (!(interval > 0.0)) interval = 5.0;
    interval = MAX(interval, 0.02);
    // 间隔没变就沿用已排队的定时器，poll 和 Now Playing 回调不再反复重建
    if (self.timer.valid && fabs(self.scheduledPollInterval - interval) < 0.01) return;
    [self.timer invalidate];
    NSTimer *timer = [NSTimer timerWithTimeInterval:interval
                                             target:self
                                           selector:@selector(timerTick)
                                           userInfo:nil
                                            repeats:NO];
    timer.tolerance = MIN(MAX(interval * 0.25, 0.02), 0.5);
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSDefaultRunLoopMode];
    self.timer = timer;
    self.scheduledPollInterval = interval;
}

- (void)timerTick {
    // 一次性定时器回调返回后就会失效（回调期间 valid 仍为 YES）：
    // 先清掉引用，避免重排时被“间隔未变”判断跳过，导致轮询链彻底中断
    self.timer = nil;
    self.scheduledPollInterval = 0;
    NSTimeInterval since = [NSDate timeIntervalSinceReferenceDate] - self.lastPollAt;
    NSTimeInterval desired = [self desiredPollInterval];
    if (since + 0.02 >= desired) {
        [self poll];
    } else {
        [self scheduleMainTimerWithInterval:desired - since];
    }
}

// 快速定时器按需存在：面板或控制条歌词位可见且播放中才运行。
// 面板刷新频率按“每个 tick 进度条最多移动约一个像素”反推：
// 长视频 2 Hz 就足够，短视频最快 4 Hz（0.25s）更新细进度线即可。
// 暂停、无歌词、界面不可见时直接销毁，空闲时不留高频定时器唤醒。
- (void)refreshFastTimer {
    BOOL popoverVisible = self.popover.isShown;
    // 控制条歌词位现在自带进度线，所以即使还没找到歌词也要按 2 Hz 更新；
    // 控制条被系统藏起来（或显示器休眠）时没有可见界面，直接销毁快速定时器
    BOOL barItemVisible = self.presented && self.barVisible && self.hasMedia && [self lyricsBarEnabled];
    BOOL needed = !self.screenAsleep && self.playing && (popoverVisible || barItemVisible);
    NSTimeInterval interval = 0.5;
    if (popoverVisible) {
        // 面板进度条约 300 pt 宽；直播没有时长时按 10 分钟估
        double secondsPerPixel = (self.duration > 0 ? self.duration : 600.0) / 300.0;
        interval = MIN(0.5, MAX(0.1, secondsPerPixel));
    }
    if (!needed) {
        [self.lyricsTimer invalidate];
        self.lyricsTimer = nil;
        self.lyricsTimerInterval = 0;
        return;
    }
    if (self.lyricsTimer.valid && fabs(self.lyricsTimerInterval - interval) < 0.001) return;
    [self.lyricsTimer invalidate];
    self.lyricsTimerInterval = interval;
    NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:interval
                                                      target:self
                                                    selector:@selector(lyricsTick)
                                                    userInfo:nil
                                                     repeats:YES];
    timer.tolerance = interval * 0.2;
    self.lyricsTimer = timer;
}

// 清空当前显示的媒体状态到空闲外观（保留 hasMedia/missCount 等由调用方控制）
- (void)clearDisplayedMediaState {
    self.rate = 0;
    if (self.speedButton) self.speedButton.title = @"1x";
    self.titleText = nil;
    self.artistText = nil;
    self.artworkImage = nil;
    self.artworkFingerprint = 0;
    self.artworkIdentifier = nil;
    self.lastContentItemIdentifier = nil;
    self.lastUniqueIdentifier = nil;
    self.titleIsPageFallback = NO;
    self.fetchedArtworkTitle = nil;
    self.lastArtworkAttemptAt = 0;
    self.artworkGeneration += 1;
    self.pagePlaying = NO;
    self.pagePlayingUpdatedAt = 0;
    self.pendingPagePauseAt = 0;
    self.pageMainTimeAt = 0;
    self.pageMainDuration = 0;
    self.lastClockResetAt = 0;
    self.hasPendingBackwardPosition = NO;
    self.duration = 0;
    self.position = 0;
    self.positionAnchorAt = [NSDate timeIntervalSinceReferenceDate];
    self.externalClockOffset = 0;
    self.lastExternalClockCalibrationAt = 0;
    [self clearLyricsStateRePresenting:NO];
    self.playing = NO;
    self.lastPlaying = NO;
    [self updatePlayButtonState];
    [self refreshControlAvailability];
    [self updateBarProgress];
    [self updateStatusItemAppearance];
    if (self.popover.isShown) {
        [self updatePopover];
    }
}

// 判断是否需要用页面当前主 video 的时钟纠正系统快照：
// 平时系统绑定正确时返回 NO（完全直读系统）；抖音切集后系统绑到别的 <video> 或快照冻结时返回 YES
- (BOOL)shouldUsePageMainClockAt:(NSTimeInterval)now {
    if (self.currentMediaBridgeActive || !self.hasMedia || ![self browserMediaSource]) return NO;
    if (!(self.pageMainTimeAt > 0 && (now - self.pageMainTimeAt) < 5.0)) return NO;
    if (self.pageMainDuration > 0 && self.lastRawMRDuration > 0 &&
        fabs(self.pageMainDuration - self.lastRawMRDuration) >= 1.5) {
        return YES;
    }
    double pageNow = self.pageMainTime +
        (self.pageMainPlaying ? (now - self.pageMainTimeAt) * (self.rate > 0 ? self.rate : 1.0) : 0);
    return fabs(self.lastRawMRElapsed - pageNow) > 4.0;
}

// 页面探测回来发现系统仍绑错时立即按页面主 video 纠正显示，不等下一次轮询
- (void)applyPageMainClockNow {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (![self shouldUsePageMainClockAt:now]) return;
    if (self.lastSeekAt > 0 && now - self.lastSeekAt < 1.0) return;
    if (self.lastPlayToggleAt > 0 && now - self.lastPlayToggleAt < 1.5 && !self.pageMainPlaying) return;
    self.position = self.pageMainTime +
        (self.pageMainPlaying ? (now - self.pageMainTimeAt) * (self.rate > 0 ? self.rate : 1.0) : 0);
    self.positionAnchorAt = now;
    if (self.pageMainDuration > 0) self.duration = self.pageMainDuration;
    [self updateBarProgress];
    if (self.popover.isShown) [self updatePopoverProgress];
}

// 切集/换媒体时只清掉上一集的 seek 保护残留与时间戳基准，不本地造位置：进度立即跟随系统快照
- (void)resetClockForTrackSwitchAt:(NSTimeInterval)now {
    if (self.lastClockResetAt > 0 && now - self.lastClockResetAt < 2.0) return;
    self.lastClockResetAt = now;
    self.lastTrackSwitchAt = now;
    self.lastSeekAt = 0;
    self.seekRequestedAt = nil;
    self.seekTarget = 0;
    self.awaitingSeekClockCatchup = NO;
    self.seekClockCatchupSamples = 0;
    self.hasPendingBackwardPosition = NO;
    self.lastNowPlayingTimestamp = nil;
    self.hasLastReportedElapsed = NO;
    self.externalClockOffset = 0;
    self.lastExternalClockCalibrationAt = 0;
    // 切集时取消尚未完成的旧进度条拖动，避免松手把旧目标 seek 到新媒体
    if (self.barScrubbing) {
        [self.barScrubEndTimer invalidate];
        self.barScrubEndTimer = nil;
        self.barScrubbing = NO;
        [self.lyricsBarView endScrubbing];
    }
}

- (void)applyNowPlaying:(NSDictionary *)dict systemPlaying:(NSNumber *)systemPlaying {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    double duration = [dict[@"kMRMediaRemoteNowPlayingInfoDuration"] doubleValue];
    double elapsed = [dict[@"kMRMediaRemoteNowPlayingInfoElapsedTime"] doubleValue];
    double rate = [dict[@"kMRMediaRemoteNowPlayingInfoPlaybackRate"] doubleValue];
    NSDate *timestamp = dict[@"kMRMediaRemoteNowPlayingInfoTimestamp"];
    NSString *title = dict[@"kMRMediaRemoteNowPlayingInfoTitle"];
    NSString *artist = dict[@"kMRMediaRemoteNowPlayingInfoArtist"];
    if (!isfinite(duration) || duration < 0) duration = 0;
    if (!isfinite(elapsed) || elapsed < 0) elapsed = 0;
    if (!isfinite(rate)) rate = 0;
    double mrElapsed = elapsed;
    double mrDuration = duration;
    double mrRate = rate;
    NSDate *mrTimestamp = timestamp;
    NSDictionary *projectBridge = [self matchingProjectBridgeStateForTitle:title
                                                                     artist:artist
                                                                   duration:duration];
    BOOL projectBridgeActive = projectBridge != nil;
    BOOL projectBridgePlaying = [projectBridge[@"playing"] boolValue];
    if (projectBridgeActive) {
        if (!title.length && [projectBridge[@"title"] isKindOfClass:[NSString class]]) {
            title = projectBridge[@"title"];
        }
        if (!artist.length && [projectBridge[@"artist"] isKindOfClass:[NSString class]]) {
            artist = projectBridge[@"artist"];
        }
        if (duration <= 0) duration = [projectBridge[@"duration"] doubleValue];
        double updatedAt = [projectBridge[@"updatedAt"] doubleValue];
        NSTimeInterval age = MAX(0, NSDate.date.timeIntervalSince1970 * 1000.0 - updatedAt) / 1000.0;
        rate = projectBridgePlaying ? MAX([projectBridge[@"playbackRate"] doubleValue], 0.0) : 0;
        elapsed = [projectBridge[@"position"] doubleValue] + (projectBridgePlaying ? age * rate : 0.0);
        if (duration > 0 && elapsed > duration) elapsed = duration;
        timestamp = NSDate.date;
        self.projectBridgeLastAppliedUpdate = updatedAt;
    }
    if (title.length && ![title isEqualToString:self.titleText]) {
        self.lastNowPlayingTimestamp = nil;
        self.hasLastReportedElapsed = NO;
        self.hasPendingBackwardPosition = NO;
        // 换曲立即清掉上一首的页面倍速，避免后台播放按旧倍速外推（必须在 clockRate 计算之前）
        self.rate = 0;
        if (self.speedButton && !self.barScrubbing) self.speedButton.title = @"1x";
    }
    // 系统层维护的播放/暂停状态才权威：百度网盘等播放器暂停后不刷新快照，
    // 快照里的倍速会一直停留在暂停前的值
    BOOL systemPaused = projectBridgeActive
        ? !projectBridgePlaying
        : (systemPlaying != nil && ![systemPlaying boolValue]);
    if (systemPaused) {
        if (self.systemPausedSince <= 0) self.systemPausedSince = now;
    } else {
        self.systemPausedSince = 0;
    }
    // 时间戳倒退拦截仅用于桥接时钟；直接读系统的媒体源始终接受最新快照
    BOOL outOfOrderTimestamp =
        projectBridgeActive && !systemPaused && self.playing && timestamp && self.lastNowPlayingTimestamp &&
        [timestamp timeIntervalSinceDate:self.lastNowPlayingTimestamp] < -0.05;
    BOOL timestampAdvanced = timestamp &&
        (!self.lastNowPlayingTimestamp ||
         [timestamp compare:self.lastNowPlayingTimestamp] == NSOrderedDescending);
    BOOL locallyPaused = systemPaused && !self.playing && self.lastPlayToggleAt > 0 &&
                         now - self.lastPlayToggleAt < 1.5;
    BOOL elapsedRegressed = self.hasLastReportedElapsed && self.playing && !systemPaused &&
                            elapsed < self.lastReportedElapsed - 0.12;
    if (elapsedRegressed) {
        Log(@"observed backward elapsed old=%.3f new=%.3f", self.lastReportedElapsed, elapsed);
    }
    if (!systemPaused) {
        self.lastReportedElapsed = elapsed;
        self.hasLastReportedElapsed = YES;
    }

    // 浏览器关闭标签后可能不清理 Now Playing：会话时间轴冻结却仍报“播放中”。
    // 已经确认过的僵尸会话快照直接按无媒体处理，否则每次轮询都会把它重新捡回来
    NSString *sessionKey = NowPlayingSessionKey(dict);
    BOOL staleSession = sessionKey.length > 0 && [sessionKey isEqualToString:self.staleSessionKey];
    BOOL overrun = NO;
    // 越界判定只用 MediaRemote 原始快照时钟（mrElapsed/mrTimestamp/mrRate），不用桥接外推值，
    // 避免桥接时钟误差把 MR 的 sessionKey 误标成 staleSessionKey 清掉真会话
    // 浏览器源不用越界外推清空会话（多 video 下 elapsed 与 duration 可能短暂错配）；
    // 浏览器僵尸会话由 verifyNowPlayingSessionAgainstPageForce 按实际标签页校验
    if (!staleSession && !systemPaused && duration > 0 && mrRate > 0.001 && mrTimestamp &&
        ![self browserMediaSource]) {
        // 推算位置早已越过片尾：真实播放不可能停在片尾之外，连续两次确认就认定会话已结束。
        // 刚 seek 过的结果不可信，跳过这一轮判断；暂停时快照时间戳本来就不动，不能按越界处理
        BOOL justSought = self.lastSeekAt > 0 && (now - self.lastSeekAt) < 1.0;
        double rawPosition = mrElapsed + -[mrTimestamp timeIntervalSinceNow] * mrRate;
        overrun = !justSought && rawPosition > duration + 2.0;
    }
    self.clockOverrunCount = overrun ? self.clockOverrunCount + 1 : 0;
    if (!staleSession && self.clockOverrunCount >= 2) {
        self.clockOverrunCount = 0;
        staleSession = YES;
        self.staleSessionKey = sessionKey;
        Log(@"stale now playing session: clock passed the end (\"%@\")", title ?: @"");
    }
    self.currentSessionKey = sessionKey;
    self.currentMediaKey = NowPlayingMediaKey(dict);

    // 快照冻结判定：系统报暂停、快照倍速却还是暂停前的值，说明这场会话不再刷新快照。
    // 记下会话键，之后进度不再用它的时间戳推算，改用本地时钟（暂停时冻结、恢复后继续）
    BOOL staleClock = sessionKey.length > 0 && [sessionKey isEqualToString:self.staleClockSessionKey];
    // Only freeze a clock that this process has already observed playing.
    // On launch the local position is zero and MediaRemote can briefly pair a
    // paused state with the previous positive rate; treating that first
    // snapshot as stale would replace a real mid-track elapsed value with 0.
    BOOL hadEstablishedPlaybackClock = self.hasMedia && self.playing && self.positionAnchorAt > 0;
    BOOL seekTransitionNow = self.lastSeekAt > 0 && (now - self.lastSeekAt) < 1.5;
    if (projectBridgeActive && !staleClock && hadEstablishedPlaybackClock && systemPaused && !seekTransitionNow &&
        rate > 0.001 && sessionKey.length > 0) {
        staleClock = YES;
        self.staleClockSessionKey = sessionKey;
        Log(@"system paused while snapshot rate=%.2f; keeping local clock (\"%@\")", rate, title ?: @"");
    } else if (self.staleClockSessionKey.length) {
        // 清除条件不能要求 sessionKey 仍等于 staleClockSessionKey（键内含 rate>0，原条件互斥不可达）
        if ((!systemPaused && rate <= 0.001) || (sessionKey.length && !staleClock)) {
            self.staleClockSessionKey = nil;
        }
    }

    // 直播和部分站点不给时长：只要有标题就保留控制条，避免把正在播放的会话当成已结束。
    // 但来源进程已退出（有效桥接除外）时不可能是活跃媒体，立即按无媒体清理。
    // 不用 || 短路跳过 currentMediaSourceIsRunning：让它每轮都跑，及时把运行中的来源 bundle 记入
    // seenRunningSourceBundles，进程退出那一轮才能立即识别为已退出（不用多等 3 次 miss）
    BOOL mediaSourceProcessRunning = [self currentMediaSourceIsRunning];
    BOOL sourceRunning = projectBridgeActive || mediaSourceProcessRunning;
    BOOL hasMedia = (duration > 0 || title.length > 0) && !staleSession && sourceRunning;
    if (self.closedSessionProvenGone && !projectBridgeActive) {
        // 已确认会话对应的页面标签不存在：不把 MediaRemote 残留快照重新捡回，直到页面探测重新找到媒体
        hasMedia = NO;
        staleSession = YES;
    }
    BOOL wasHasMedia = self.hasMedia;
    BOOL browserAllows = ![self browserOnly] || [self browserIsFrontmost];

    if (!hasMedia) {
        self.missCount += 1;
        // miss 1/2 宽限内只计数和快速确认，不改 playing/不碰 pageSyncInterval：
        // 避免瞬态空快照造成播放图标闪跳、歌词动画停走和页面退避被重置
        if (!sourceRunning) {
            Log(@"now playing source app is no longer running; clearing media");
            if (sessionKey.length) self.staleSessionKey = sessionKey;
            self.nowPlayingSourceKnown = NO;
            self.nowPlayingSourceAppBundleID = nil;
            self.nowPlayingSourceBrowserBundleID = nil;
            self.nowPlayingSourceMissCount = 0;
            self.sourceQueryRequested = YES;
            self.lastSourceQueryAt = 0;
            self.sourceQueryInFlight = NO;
            self.sourceQueryGeneration += 1;
            [self refreshNowPlayingSource];
        }
        if (self.missCount < 3 && !staleSession && sourceRunning) {
            Log(@"Now Playing miss %ld; preserving current media", (long)self.missCount);
            [self refreshFastTimer];
            [self scheduleMainTimerWithInterval:0.8];
            return;
        }

        self.hasMedia = NO;
        // 已进入空闲态：归位 missCount，让 desiredPollInterval 直接回到空闲慢轮询
        self.missCount = 3;
        self.pageSyncInterval = 2.0;
        self.pageGeneration += 1;
        // 来源进程仍在时连续三次确认才清空；僵尸会话或来源已退出立即清理。
        if (wasHasMedia || self.titleText.length || self.playing) {
            [self clearDisplayedMediaState];
        }
        // 控制条不撤下，改为空闲外观（按钮置灰、歌词位提示 No media playing），
        // 用户用关闭箱最小化过则只保留右侧图标
        if (self.missCount >= 3 || !sourceRunning) {
            if (!browserAllows || self.userCollapsed) {
                [self dismissBar];
            } else if (!self.presented) {
                [self presentBar];
                Log(@"idle bar presented");
            }
        }
        [self refreshFastTimer];
        return;
    }

    self.hasMedia = YES;
    self.missCount = 0;
    if (!browserAllows) {
        // browserOnly 隐藏期间只收控制条，不跳过位置/播放状态同步（否则 missCount 卡 1/2 永久 0.8s 轮询）
        if (self.presented || [[self.bar valueForKey:@"visible"] boolValue]) [self dismissBar];
    }

    // 新视频开始：重置最小化状态，控制条自动展开（关闭箱只影响当前视频）
    if (browserAllows && !wasHasMedia) {
        if (self.userCollapsed) Log(@"minimized state reset (media started)");
        self.userCollapsed = NO;
        // 控制条可能在应用失焦时被关闭箱收起（当时 KVO 没记成最小化）：
        // 按真实可见性纠正一次，保证新视频开始时控制条重新出现
        if (self.presented && ![[self.bar valueForKey:@"visible"] boolValue]) {
            [self dismissBar];
        }
    }
    if (browserAllows && !self.presented && !self.userCollapsed) {
        [self presentBar];
        Log(@"bar presented");
    }

    // 进度与时长：非桥接源直接读系统媒体快照，不做本地插值替代或长窗口保持；桥接源走桥接专用保护
    BOOL browserSource = [self browserMediaSource];
    BOOL rawElapsedDropped = self.lastRawMRElapsed > 5.0 && mrElapsed < self.lastRawMRElapsed - 5.0;
    self.lastRawMRElapsed = mrElapsed;
    if (browserSource && rawElapsedDropped) {
        [self resetClockForTrackSwitchAt:now];
    }
    self.currentMediaBridgeActive = projectBridgeActive;
    self.lastRawMRDuration = mrDuration;
    BOOL usePageMainClock = !projectBridgeActive && [self shouldUsePageMainClockAt:now];
    if (usePageMainClock && self.pageMainDuration > 0) {
        duration = self.pageMainDuration;
    }
    if (!projectBridgeActive && usePageMainClock != self.lastLoggedClockOverride) {
        self.lastLoggedClockOverride = usePageMainClock;
        Log(@"progress clock source: %@ (mrElapsed=%.2f mrDur=%.1f pageTime=%.2f pageDur=%.1f)",
            usePageMainClock ? @"page-main-video (system bound to another element)" : @"system-media",
            mrElapsed, mrDuration, self.pageMainTime, self.pageMainDuration);
    }
    double clockRate = rate;
    if (systemPaused) {
        clockRate = 0;
    } else if (browserSource && self.rate > 0 && (self.playing || self.pagePlaying)) {
        clockRate = self.rate;
    }
    double reportedPosition = elapsed;
    if (clockRate > 0 && timestamp) {
        reportedPosition += -[timestamp timeIntervalSinceNow] * clockRate;
    }
    BOOL justSought = self.lastSeekAt > 0 && (now - self.lastSeekAt) < 1.0;
    double position;
    if (!projectBridgeActive) {
        // 平时直读系统快照；仅当校验出系统快照绑到了别的 <video>（或冻结偏离）时用当前主 video 真实时钟
        if (locallyPaused) {
            position = self.position;
        } else if (justSought) {
            position = self.seekTarget + (clockRate > 0 ? (now - self.lastSeekAt) * clockRate : 0);
        } else if (usePageMainClock) {
            position = self.pageMainTime +
                (self.pageMainPlaying ? (now - self.pageMainTimeAt) * (self.rate > 0 ? self.rate : 1.0) : 0);
        } else {
            position = reportedPosition;
        }
        self.awaitingSeekClockCatchup = NO;
        self.hasPendingBackwardPosition = NO;
    } else if (locallyPaused) {
        position = self.position;
    } else if (justSought) {
        position = self.seekTarget + (clockRate > 0 ? (now - self.lastSeekAt) * clockRate : 0);
    } else if (staleClock) {
        double advance = 0;
        if (!systemPaused && clockRate > 0 && self.positionAnchorAt > 0) {
            advance = (now - self.positionAnchorAt) * clockRate;
        }
        position = (systemPaused && self.playing) ? [self interpolatedPosition] : (self.position + advance);
    } else if (outOfOrderTimestamp) {
        position = [self interpolatedPosition];
        Log(@"ignored out-of-order Now Playing timestamp");
    } else if (self.awaitingSeekClockCatchup && !staleClock && duration > 0) {
        double expected = [self interpolatedPosition];
        double delta = fabs(reportedPosition - expected);
        BOOL closeEnough = delta < 0.12;
        if (!closeEnough || self.seekClockCatchupSamples < 2) {
            position = expected;
            justSought = YES;
            if (closeEnough) self.seekClockCatchupSamples += 1;
        } else {
            self.awaitingSeekClockCatchup = NO;
            self.seekClockCatchupSamples = 0;
            position = reportedPosition;
        }
    } else {
        position = reportedPosition;
    }
    if (duration > 0 && position > duration) position = duration;
    if (position < 0) position = 0;
    if (!self.launchPositionRecoveryChecked && title.length) {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSDictionary *saved = [defaults dictionaryForKey:@"LastNowPlayingPosition"];
        NSString *mediaKey = NowPlayingMediaKey(dict);
        NSDate *savedAt = [saved[@"savedAt"] isKindOfClass:[NSDate class]] ? saved[@"savedAt"] : nil;
        NSDate *savedSystemTimestamp = [saved[@"systemTimestamp"] isKindOfClass:[NSDate class]]
            ? saved[@"systemTimestamp"] : nil;
        NSTimeInterval age = savedAt ? [[NSDate date] timeIntervalSinceDate:savedAt] : DBL_MAX;
        BOOL sameMedia = [mediaKey isEqualToString:saved[@"mediaKey"]];
        BOOL snapshotDidNotAdvance = !timestamp || !savedSystemTimestamp ||
            [timestamp timeIntervalSinceDate:savedSystemTimestamp] <= 0.05;
        double savedPosition = [saved[@"position"] doubleValue];
        double savedRate = [saved[@"rate"] doubleValue];
        BOOL savedWasPlaying = [saved[@"playing"] boolValue];
        BOOL savedAnchorStillFresh = savedAt && age >= 0 && age <= 20.0;
        if (savedAnchorStillFresh && !sameMedia) {
            // The first snapshot after relaunch can still belong to the old
            // Now Playing source. Keep the short-lived anchor until the
            // actual media identity arrives, rather than consuming it here.
            Log(@"deferred recent position recovery until matching media");
        } else {
            self.launchPositionRecoveryChecked = YES;
        }
        if (sameMedia && age >= 0 && age <= 20.0 && snapshotDidNotAdvance &&
            isfinite(savedPosition) && savedPosition >= 0 &&
            fabs(position - savedPosition) > 0.8) {
            double restored = savedPosition +
                (savedWasPlaying ? age * MAX(savedRate, 0.0) : 0.0);
            position = duration > 0 ? MIN(restored, duration) : restored;
            self.seekTarget = position;
            self.lastSeekAt = now;
            self.awaitingSeekClockCatchup = YES;
            self.seekClockCatchupSamples = 0;
            Log(@"restored recent local position age=%.2f system=%.3f restored=%.3f",
                age, [saved[@"position"] doubleValue], position);
        }
        if (self.launchPositionRecoveryChecked) {
            [defaults removeObjectForKey:@"LastNowPlayingPosition"];
        }
    }
    if (sessionKey.length && ![sessionKey isEqualToString:self.loggedPositionSessionKey]) {
        self.loggedPositionSessionKey = sessionKey;
        Log(@"initial media clock elapsed=%.3f rate=%.3f system_paused=%d adopted=%.3f stale_clock=%d",
            elapsed, rate, systemPaused, position, staleClock);
    }
    // 系统每次轮询的 elapsed 可能因上报延迟来回抖几十毫秒；
    // 倍速和时长都没变时，误差在容差内就沿用本地插值位置，避免歌词高亮来回跳。
    // 本地插值容差与回退确认只用于桥接时钟；直读系统媒体的源 position 不被 estimated 覆盖
    BOOL sameClock = projectBridgeActive && !justSought && self.playing && self.positionAnchorAt > 0 &&
                     rate > 0 && fabs(rate - self.mediaPlaybackRate) < 1e-6 &&
                     fabs(duration - self.duration) < 1e-6;
    BOOL clockJumped = NO;
    if (sameClock) {
        double estimated = [self interpolatedPosition];
        double delta = fabs(position - estimated);
        // Project-side seeks update MediaSession immediately, but MediaRemote
        // can still deliver the previous snapshot afterward. A large backward
        // jump is therefore a stale report, not a real user seek; keep the
        // locally interpolated clock until the system catches up. Forward
        // jumps remain genuine external seeks and reset lyric animation.
        BOOL freshBackwardSeek = position < estimated - 0.12 &&
            elapsedRegressed && timestampAdvanced && !outOfOrderTimestamp;
        if (freshBackwardSeek) {
            // Project-side seeks arrive as a fresh MediaRemote timestamp with
            // a lower elapsed value. Accept that target immediately, then keep
            // it as the local anchor while any post-seek old snapshot catches up.
            self.seekTarget = position;
            self.lastSeekAt = now;
            self.seekRequestedAt = [NSDate date];
            self.awaitingSeekClockCatchup = YES;
            self.seekClockCatchupSamples = 0;
            self.hasPendingBackwardPosition = NO;
            justSought = YES;
            clockJumped = YES;
            Log(@"accepted fresh backward seek position=%.3f", position);
        } else if (position < estimated - 0.12) {
            NSTimeInterval pendingAge = now - self.pendingBackwardAt;
            BOOL pendingTimestampIsOrdered =
                (!timestamp && !self.pendingBackwardTimestamp) ||
                (timestamp && self.pendingBackwardTimestamp &&
                 [timestamp compare:self.pendingBackwardTimestamp] != NSOrderedAscending);
            double expectedPendingPosition = self.pendingBackwardPosition +
                MAX(pendingAge, 0.0) * MAX(clockRate, 0.0);
            BOOL confirmsBackwardSeek = self.hasPendingBackwardPosition &&
                pendingAge >= 0.08 && pendingAge <= 2.0 && pendingTimestampIsOrdered &&
                fabs(position - expectedPendingPosition) <= 0.35;
            if (confirmsBackwardSeek) {
                self.hasPendingBackwardPosition = NO;
                clockJumped = YES;
                Log(@"confirmed backward seek after stable MediaRemote samples");
            } else {
                BOOL pendingExpired = !self.hasPendingBackwardPosition || pendingAge > 2.0;
                if (pendingAge > 2.0 && !elapsedRegressed) {
                    self.hasPendingBackwardPosition = NO;
                }
                if ((pendingExpired || elapsedRegressed) && elapsedRegressed && !outOfOrderTimestamp) {
                    self.hasPendingBackwardPosition = YES;
                    self.pendingBackwardPosition = position;
                    self.pendingBackwardAt = now;
                    self.pendingBackwardTimestamp = timestamp;
                    Log(@"held backward position candidate delta=%.3f", estimated - position);
                }
                position = estimated;
            }
        } else if (self.hasPendingBackwardPosition) {
            self.hasPendingBackwardPosition = NO;
        }
        if (!self.hasPendingBackwardPosition && delta > 0.8) {
            clockJumped = YES;
            if (timestampAdvanced && !outOfOrderTimestamp) {
                // Forward project seeks need the same catch-up protection as
                // backward ones; a delayed pre-seek sample must not undo them.
                self.seekTarget = position;
                self.lastSeekAt = now;
                self.seekRequestedAt = [NSDate date];
                self.awaitingSeekClockCatchup = YES;
                self.seekClockCatchupSamples = 0;
            }
        } else if (!self.hasPendingBackwardPosition && delta < 0.35) {
            position = estimated;
        }
    }
    double previousPosition = self.position;
    double previousDuration = self.duration;
    if (wasHasMedia && previousDuration > 0 && duration > 0 &&
        fabs(duration - previousDuration) > 0.5) {
        self.lastTrackSwitchAt = now;
    }
    // 多 P 合集自动切下一集：时长会变，旧歌词已经属于上一首
    BOOL partSwitch = wasHasMedia && hasMedia && self.pagePartTitle.length > 0 &&
                      previousDuration > 0 && duration > 0 &&
                      fabs(duration - previousDuration) > 1.0;
    self.position = position;
    self.duration = duration;
    self.positionAnchorAt = now;
    if (timestamp && !outOfOrderTimestamp &&
        (!self.lastNowPlayingTimestamp ||
         [timestamp compare:self.lastNowPlayingTimestamp] != NSOrderedAscending)) {
        self.lastNowPlayingTimestamp = timestamp;
    }
    if (self.seekRequestedAt && timestamp && self.playing) {
        NSTimeInterval age = [[NSDate date] timeIntervalSinceDate:self.seekRequestedAt];
        if (age >= 3.0 && !self.awaitingSeekClockCatchup) {
            self.seekRequestedAt = nil;
        }
    }
    if (partSwitch) {
        Log(@"page part switch (%.0fs -> %.0fs); clearing stale lyrics", previousDuration, duration);
        self.pendingPartSwitch = YES;
        self.lyricsGeneration += 1;
        LyricsSessionCancelAllTasks();
        self.lyricsLines = nil;
        self.lyricsLoading = NO;
        [self updateLyricsDisplay];
        [self refreshFastTimer];
        // 立即读一次页面状态，尽快拿到新的分集标题
        self.lastPageSyncAt = 0;
        self.pageSyncInterval = 2.0;
        if (self.presented && [self pageSyncEnabled] && [self pageControlIsFrontmost]) {
            [self syncPageStateFromCurrentTab:YES];
        }
    }
    // 浏览器刚暂停时系统速率会从 >0 掉到 0；
    // 这时不能用上一次的 pagePlaying（往往是陈旧的 true），否则按钮要等页面同步才更新
    BOOL rateDropped = self.mediaPlaybackRate > 0.001 && rate <= 0.001;
    // 系统倍速发生变化：页面里可能刚改过倍速，立刻反读一次，别等退避到 10 秒
    BOOL systemRateChanged = self.mediaPlaybackRate > 0.001 && rate > 0.001 &&
                             fabs(rate - self.mediaPlaybackRate) > 0.01;
    self.mediaPlaybackRate = rate;
    [self refreshControlAvailability];
    BOOL wasPlaying = self.playing;
    // 用户刚点过播放/暂停：1.5 秒内保留乐观状态，等系统回传后再修正；
    // seek 后系统也会短暂报 0，同样不要在这段时间翻转播放按钮
    BOOL justToggled = self.lastPlayToggleAt > 0 && (now - self.lastPlayToggleAt) < 1.5;
    // playing 同步只让位于短 seek 窗口，不能复用 catch-up 里改写的 justSought（否则冻结最长 8s）
    BOOL justSeekTransition = self.lastSeekAt > 0 && (now - self.lastSeekAt) < 0.8;
    BOOL trackTransition = self.lastTrackSwitchAt > 0 && (now - self.lastTrackSwitchAt) < 4.0;
    // 页面在系统报暂停之后仍确认在播（或切集过渡期内刚确认在播）时以页面为准：
    // 抖音等站点播放中系统恒报 rate=0 / isPlaying=NO，不能用 systemPaused 把按钮打回暂停
    BOOL pageConfirmsPlaying =
        browserSource && self.pagePlaying && self.pagePlayingUpdatedAt > 0 &&
        (now - self.pagePlayingUpdatedAt) < 8.0 &&
        (trackTransition || self.systemPausedSince <= 0 ||
         self.pagePlayingUpdatedAt >= self.systemPausedSince);
    if (!justToggled && !justSeekTransition) {
        if (pageConfirmsPlaying) {
            self.playing = YES;
        } else if (systemPaused) {
            // 系统报暂停且页面未确认在播：立即信系统，保留正常站点暂停的即时响应
            self.playing = NO;
        } else if (rate > 0) {
            self.playing = YES;
        } else if (rateDropped) {
            // 刚掉到 0：先信系统的暂停状态，页面状态随后再兜底
            self.playing = NO;
        } else if (browserSource) {
            // 部分网站（如抖音自动播放）系统会一直报 0，先用页面状态兜底
            self.playing = self.pagePlaying;
        } else {
            // 音乐类 App 拒绝播放（例如会员歌曲）时系统保持 0：
            // 以系统为准，避免播放按钮和歌词停留在乐观的“播放中”状态
            self.playing = NO;
        }
    }
    if (wasPlaying != self.playing) {
        self.pausedProbeInterval = 5.0;
        // 开始/暂停后回到最积极的同步频率，方便尽快跟上页面状态
        self.pageSyncInterval = 2.0;
        // 暂停瞬间正好跨过行边界时，定时换行会因为 !playing 直接作废；
        // 这里补一次刷新，让控制条停在正确的一句上
        [self updateLyricsDisplay];
        [self refreshFastTimer];
    } else if (!self.playing && fabs(position - previousPosition) > 0.05) {
        // 暂停时在页面里拖了进度条：快速定时器没运行，靠这次轮询把歌词跳到新位置
        [self updateLyricsDisplay];
    }

    // 播放中定时反读页面倍速，让触控栏显示跟页面同步；
    // rate == 0 的站点同一份页面状态也用来修正播放/暂停。
    // 只在目标浏览器真的在前台时执行，避免查询无关的后台页面
    BOOL switchPageBoost = self.lastTrackSwitchAt > 0 && (now - self.lastTrackSwitchAt) < 6.0;
    if (self.presented && [self pageSyncEnabled] && [self pageControlIsFrontmost] && browserSource) {
        NSTimeInterval interval;
        if (switchPageBoost) {
            // 切集后 6 秒内每 0.7 秒读一次当前主 video：尽快识别系统是否绑错 video 并校准进度/时长
            interval = 0.7;
        } else if (rate == 0) {
            interval = self.playing ? 3.0 : self.pausedProbeInterval;
        } else {
            interval = self.pageSyncInterval;
        }
        BOOL stateMismatch = self.pagePlayingUpdatedAt > 0 &&
            (now - self.pagePlayingUpdatedAt) < 8.0 &&
            ((systemPaused && self.pagePlaying) ||
             (!systemPaused && rate > 0 && !self.pagePlaying));
        BOOL mismatchDue = stateMismatch && now - self.lastPageSyncAt >= 2.0;
        if ((switchPageBoost && now - self.lastPageSyncAt >= 0.7) ||
            systemRateChanged || mismatchDue || now - self.lastPageSyncAt > interval) {
            self.lastPageSyncAt = now;
            [self syncPageStateFromCurrentTab:YES];
        }
    } else if (self.presented && [self pageSyncEnabled] && browserSource &&
               (self.hasMedia || self.closedSessionProvenGone) &&
               (rate == 0 || systemPaused || switchPageBoost || self.closedSessionProvenGone)) {
        // 浏览器在后台：平时低频只读播放状态，切集后 6 秒内加密到 0.7s 以便纠正系统错绑快照
        NSTimeInterval backgroundInterval = switchPageBoost ? 0.7 : (self.playing ? 4.0 : 12.0);
        if (now - self.lastPageSyncAt >= backgroundInterval) {
            self.lastPageSyncAt = now;
            [self syncPageStateFromCurrentTab:YES];
        }
    }

    NSString *artworkId = dict[@"kMRMediaRemoteNowPlayingInfoArtworkIdentifier"];
    NSString *contentItemId = [dict[@"kMRMediaRemoteNowPlayingInfoContentItemIdentifier"] isKindOfClass:[NSString class]]
        ? dict[@"kMRMediaRemoteNowPlayingInfoContentItemIdentifier"] : nil;
    // 只在媒体唯一标识前后都非空且变化时判定切到新媒体；首次异步补齐 contentItemId/artworkId 不算换媒体
    NSString *uniqueId = [dict[@"kMRMediaRemoteNowPlayingInfoUniqueIdentifier"] isKindOfClass:[NSString class]]
        ? dict[@"kMRMediaRemoteNowPlayingInfoUniqueIdentifier"] : nil;
    BOOL mediaIdentityChanged =
        (contentItemId.length && self.lastContentItemIdentifier.length &&
         ![contentItemId isEqualToString:self.lastContentItemIdentifier]) ||
        (uniqueId.length && self.lastUniqueIdentifier.length &&
         ![uniqueId isEqualToString:self.lastUniqueIdentifier]);
    BOOL switchedToUntitled = mediaIdentityChanged && !title.length && self.titleText.length > 0;
    BOOL mediaChanged = (title.length && ![title isEqualToString:self.titleText]) || mediaIdentityChanged ||
                        (artworkId.length && ![artworkId isEqualToString:self.artworkIdentifier]);
    if (switchedToUntitled) {
        self.titleText = nil;
        self.titleIsPageFallback = NO;
        self.artistText = artist.length ? artist : nil;
        self.lyricsTrackKey = nil;
    }
    // 换到新视频时也解除最小化，避免一次最小化后整场会话都不再出现
    if (browserAllows && self.userCollapsed && title.length && self.titleText.length &&
        ![title isEqualToString:self.titleText]) {
        self.userCollapsed = NO;
        Log(@"minimized state reset (new media)");
        if (!self.presented) {
            [self presentBar];
            if (self.presented) Log(@"bar presented (new media)");
        }
    }
    if (mediaChanged) {
        // 换了视频：先清掉旧封面，避免新站点没封面时继续显示上一个视频的图
        self.artworkImage = nil;
        self.artworkFingerprint = 0;
        self.fetchedArtworkTitle = nil;
        self.lastArtworkAttemptAt = 0;
        self.artworkGeneration += 1;
        self.pageGeneration += 1;
        self.rate = 0;
        if (self.speedButton && !self.barScrubbing) self.speedButton.title = @"1x";
        self.pausedProbeInterval = 5.0;
        self.pageSyncInterval = 2.0;
        self.lastTrackSwitchAt = now;
        if (browserSource) [self resetClockForTrackSwitchAt:now];
        self.popoverArtwork.image = nil;
        // 新视频的页面时钟还没重新校准，先清掉旧偏差
        self.externalClockOffset = 0;
        self.lastExternalClockCalibrationAt = 0;
        self.musicClockStableSamples = 0;
        self.awaitingSeekClockCatchup = NO;
    }
    if (title.length) {
        BOOL titleChanged = ![title isEqualToString:self.titleText];
        // 换曲时歌手可能为空（网页视频常见），不要让上一首的歌手残留在键里
        if (titleChanged) {
            self.artistText = artist.length ? artist : nil;
            // 系统标题换了视频：上一页的分集标题立即作废，等页面脚本回传新的
            if (self.pagePartTitle) Log(@"page part title cleared (new media)");
            self.pagePartTitle = nil;
            self.pendingPartSwitch = NO;
        } else if (artist.length) {
            self.artistText = artist;
        }
        self.titleText = title;
        self.titleIsPageFallback = NO;
    }
    [self lyricsTrackDidChangeIfNeeded];
    if (self.hasMedia && !self.titleText.length && !title.length) {
        // 系统快照无标题且本地也没标题：用一次全标签 PickerJS 找正在播/媒体标签拿页面标题，
        // 不激活浏览器不抢焦点（syncRateFromPage 自带 5s 同键节流），暂停态也能兜底
        [self syncRateFromPage];
    }
    if (switchedToUntitled && browserAllows && [self pageSyncEnabled] && [self pageControlIsFrontmost]) {
        // 切到另一段不上报标题的视频：立即读一次页面标题/状态填上
        self.lastPageSyncAt = [NSDate timeIntervalSinceReferenceDate];
        [self syncPageStateFromCurrentTab:YES];
    }
    [self updateStatusItemAppearance];
    if (!projectBridgeActive && !justSought && self.positionAnchorAt > 0 && self.playing &&
        fabs(position - [self interpolatedPosition]) > 1.0) {
        // 系统进度外部跳变：位置已用系统新值，仅标记歌词动画立即重锚
        clockJumped = YES;
    }
    // 系统数据每轮到达立即刷新进度条，不等 0.5s 定时器
    [self updateBarProgress];
    if (self.popover.isShown) [self updatePopoverProgress];
    if (clockJumped) {
        // 外部 seek（例如在播放器里点后面一句歌词）：两处歌词立即跳到新位置
        [self.popoverLyrics resetProgressAnimation];
        [self.lyricsBarView resetProgressAnimation];
        [self updateLyricsDisplay];
    }
    if (artworkId.length) {
        self.artworkIdentifier = artworkId;
    }
    if (contentItemId.length) {
        self.lastContentItemIdentifier = contentItemId;
    }
    if (uniqueId.length) {
        self.lastUniqueIdentifier = uniqueId;
    }
    NSData *artwork = dict[@"kMRMediaRemoteNowPlayingInfoArtworkData"];
    if (artwork.length) {
        NSUInteger fingerprint = ArtworkFingerprint(artwork);
        if (fingerprint != self.artworkFingerprint) {
            self.artworkFingerprint = fingerprint;
            [self decodeArtworkData:artwork];
        }
    }
    if (!self.loggedKeys && dict) {
        self.loggedKeys = YES;
        Log(@"keys=%@", [dict.allKeys componentsJoinedByString:@","]);
    }

    if (self.playing != self.lastPlaying &&
        [NSDate timeIntervalSinceReferenceDate] - self.lastPlayToggleAt > 1.5) {
        self.lastPlaying = self.playing;
        [self updatePlayButtonState];
    }
    [self refreshFastTimer];
    // 播放状态变化后轮询节奏也会变（如 5 秒 → 2 秒），立即按新间隔重排
    [self scheduleMainTimerWithInterval:[self desiredPollInterval]];
    if (self.popover.isShown) {
        [self fetchArtworkIfNeeded];
        [self updatePopover];
    }
    // Music/Spotify 等播放器的系统上报也可能晚半秒以上，用播放器自己的位置校准歌词
    [self maybeCalibrateMusicClock];
}

#pragma mark - Lyrics

- (BOOL)lyricsBarEnabled {
    return ![[NSUserDefaults standardUserDefaults] boolForKey:@"LyricsBarDisabled"];
}

- (void)toggleLyricsBar:(NSMenuItem *)item {
    BOOL enabled = ![self lyricsBarEnabled];
    [[NSUserDefaults standardUserDefaults] setBool:!enabled forKey:@"LyricsBarDisabled"];
    item.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    [self syncBarIdentifiersRePresenting:YES];
    [self updateLyricsDisplay];
    [self refreshFastTimer];
    Log(@"touch bar lyrics %@", enabled ? @"enabled" : @"disabled");
}

- (BOOL)lyricsSimplifyEnabled {
    return LyricsSimplifyEnabled();
}

- (void)toggleSimplifyLyrics:(NSMenuItem *)item {
    BOOL enabled = ![self lyricsSimplifyEnabled];
    [[NSUserDefaults standardUserDefaults] setObject:@(enabled) forKey:@"LyricsSimplify"];
    item.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    // 缓存里是按旧设置解析过的行，清掉并重新查找当前曲目
    [self.lyricsCache removeAllObjects];
    [self.lyricsFailures removeAllObjects];
    self.lyricsTrackKey = nil;
    [self lyricsTrackDidChangeIfNeeded];
    Log(@"lyrics simplified conversion %@", enabled ? @"enabled" : @"disabled");
}

// 歌词源设置内嵌在菜单里：复选框启停，上下箭头调序。
// 点击这些内嵌控件不会关闭菜单，可以连续调整多个源
- (NSView *)lyricsSourcesSettingsView {
    NSUInteger rows = MAX(LyricsAllSources().count, (NSUInteger)1);
    CGFloat height = 30 + (CGFloat)rows * 24;
    NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 302, height)];
    self.lyricsSourcesRowView = row;
    [self refreshLyricsSourcesSettingsView];
    return row;
}

- (void)refreshLyricsSourcesSettingsView {
    NSView *row = self.lyricsSourcesRowView;
    if (!row) return;
    for (NSView *subview in row.subviews.copy) [subview removeFromSuperview];

    // 并行查询，顺序只决定“匹配相近时谁优先”
    CGFloat captionY = NSHeight(row.bounds) - 20;
    NSTextField *caption = [NSTextField labelWithString:@"Lyrics Sources — top wins close matches"];
    caption.font = [NSFont menuFontOfSize:11];
    caption.textColor = [NSColor secondaryLabelColor];
    caption.frame = NSMakeRect(22, captionY, 260, 14);
    [row addSubview:caption];

    NSArray<NSString *> *order = LyricsSourceOrder();
    NSArray<NSString *> *active = LyricsLookupSources();
    CGFloat rowTop = captionY - 2;
    for (NSUInteger i = 0; i < order.count; i++) {
        NSString *identifier = order[i];
        BOOL enabled = [active containsObject:identifier];
        CGFloat y = rowTop - (CGFloat)(i + 1) * 24;

        NSButton *check = [NSButton buttonWithTitle:LyricsSourceName(identifier)
                                             target:self
                                             action:@selector(toggleLyricsSourceControl:)];
        [check setButtonType:NSButtonTypeSwitch];
        check.font = [NSFont menuFontOfSize:0];
        check.identifier = identifier;
        check.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
        check.frame = NSMakeRect(18, y + 2, 200, 20);
        check.toolTip = enabled ? @"Enabled" : @"Disabled";
        [row addSubview:check];

        NSButton *up = [NSButton buttonWithImage:SymbolSized(@"chevron.up", 11)
                                          target:self
                                          action:@selector(moveLyricsSourceControlUp:)];
        up.bordered = NO;
        up.identifier = identifier;
        up.enabled = i > 0;
        up.accessibilityLabel = [NSString stringWithFormat:@"Move %@ up", LyricsSourceName(identifier)];
        up.toolTip = @"Try earlier";
        up.frame = NSMakeRect(240, y + 2, 24, 20);
        [row addSubview:up];

        NSButton *down = [NSButton buttonWithImage:SymbolSized(@"chevron.down", 11)
                                            target:self
                                            action:@selector(moveLyricsSourceControlDown:)];
        down.bordered = NO;
        down.identifier = identifier;
        down.enabled = i + 1 < order.count;
        down.accessibilityLabel = [NSString stringWithFormat:@"Move %@ down", LyricsSourceName(identifier)];
        down.toolTip = @"Try later";
        down.frame = NSMakeRect(268, y + 2, 24, 20);
        [row addSubview:down];
    }
}

// 内嵌复选框：启用/停用某个源，菜单保持打开
- (void)toggleLyricsSourceControl:(NSButton *)sender {
    NSString *identifier = sender.identifier;
    if (!identifier.length || ![LyricsAllSources() containsObject:identifier]) return;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableArray<NSString *> *disabled = [NSMutableArray array];
    for (id item in [defaults arrayForKey:@"LyricsSourceDisabled"]) {
        if ([item isKindOfClass:[NSString class]]) [disabled addObject:item];
    }
    BOOL nowEnabled;
    if ([disabled containsObject:identifier]) {
        [disabled removeObject:identifier];
        nowEnabled = YES;
    } else {
        [disabled addObject:identifier];
        nowEnabled = NO;
    }
    [defaults setObject:disabled forKey:@"LyricsSourceDisabled"];
    Log(@"lyrics source %@ %@", LyricsSourceName(identifier), nowEnabled ? @"enabled" : @"disabled");
    [self lyricsSettingsChanged];
}

- (void)moveLyricsSourceControlUp:(NSButton *)sender {
    [self moveLyricsSource:sender.identifier by:-1];
}

- (void)moveLyricsSourceControlDown:(NSButton *)sender {
    [self moveLyricsSource:sender.identifier by:1];
}

- (void)moveLyricsSource:(NSString *)identifier by:(NSInteger)delta {
    if (![identifier isKindOfClass:[NSString class]]) return;
    NSMutableArray<NSString *> *order = [LyricsSourceOrder() mutableCopy];
    NSUInteger index = [order indexOfObject:identifier];
    if (index == NSNotFound) return;
    NSInteger target = (NSInteger)index + delta;
    if (target < 0 || target >= (NSInteger)order.count) return;
    [order exchangeObjectAtIndex:index withObjectAtIndex:(NSUInteger)target];
    [[NSUserDefaults standardUserDefaults] setObject:order forKey:@"LyricsSourceOrder"];
    Log(@"lyrics source order: %@", [order componentsJoinedByString:@" → "]);
    [self lyricsSettingsChanged];
}

// 源顺序或启停变了：清掉当前曲目的失败标记与缓存，稍后按新顺序重新查找
- (void)lyricsSettingsChanged {
    // 菜单可能还开着：就地刷新内嵌控件，让勾选和顺序立刻反映出来
    [self refreshLyricsSourcesSettingsView];
    [self refreshMenuStates];
    if (!self.lyricsTrackKey.length) return;
    [self.lyricsFailures removeObjectForKey:self.lyricsCacheIdentity];
    [self.lyricsCache removeObjectForKey:self.lyricsCacheIdentity];
    self.lyricsGeneration += 1;
    LyricsSessionCancelAllTasks();
    NSUInteger generation = self.lyricsGeneration;
    // 清掉旧源歌词，避免禁用来源后新查询未命中时旧源歌词仍无限期挂在当前曲目上
    self.lyricsLines = nil;
    self.lyricsLoading = YES;
    [self updateLyricsDisplay];
    // 菜单收起需要一点时间，稍等再查
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (generation != self.lyricsGeneration) return;
        [self startLyricsFetchForGeneration:generation];
    });
}

- (NSArray<NSTouchBarItemIdentifier> *)barIdentifiers {
    NSMutableArray<NSTouchBarItemIdentifier> *identifiers = [NSMutableArray array];
    // 最左边留弹性空隙：系统关闭箱显隐只改变这段空白，
    // 后面的按钮、歌词、倍速整组钉在右侧，不会移动，也不需要重新挂载。
    [identifiers addObject:NSTouchBarItemIdentifierFlexibleSpace];
    // 歌词位常驻（空闲时显示 No media playing），有无媒体都保持同一套控件，
    // 换视频时不需要重新挂载控制条
    if ([self lyricsBarEnabled]) {
        [identifiers addObjectsFromArray:@[
            kPrevItem, NSTouchBarItemIdentifierFixedSpaceSmall,
            kBackItem, NSTouchBarItemIdentifierFixedSpaceSmall,
            kPlayItem, NSTouchBarItemIdentifierFixedSpaceSmall,
            kForwardItem, NSTouchBarItemIdentifierFixedSpaceSmall,
            kNextItem, NSTouchBarItemIdentifierFixedSpaceSmall
        ]];
        [identifiers addObject:kLyricsItem];
        [identifiers addObject:kSpeedItem];
        return identifiers;
    }
    // 关闭歌词时按钮和倍速整组靠右
    for (NSString *identifier in @[ kPrevItem, kBackItem, kPlayItem, kForwardItem, kNextItem ]) {
        [identifiers addObject:identifier];
        [identifiers addObject:NSTouchBarItemIdentifierFixedSpaceSmall];
    }
    [identifiers addObject:kSpeedItem];
    return identifiers;
}

- (void)syncBarIdentifiersRePresenting:(BOOL)rePresent {
    NSArray<NSTouchBarItemIdentifier> *identifiers = [self barIdentifiers];
    if ([identifiers isEqualToArray:self.bar.defaultItemIdentifiers]) return;
    self.bar.defaultItemIdentifiers = identifiers;
    if (!rePresent || self.terminating) return;
    // identifiers 变化时直接更新并重挂一次（不做背靠背 dismiss+present）
    if (self.presented) {
        [self presentBar];
    }
}

// 两次轮询之间按实际倍速推进位置，歌词高亮不再只靠 1 秒一跳
- (double)interpolatedPosition {
    double position = self.position;
    if (self.playing) {
        double rate = self.mediaPlaybackRate > 0 ? self.mediaPlaybackRate : 1.0;
        if ([self browserMediaSource] && self.rate > 0) rate = self.rate;
        if (self.positionAnchorAt > 0) {
            position += ([NSDate timeIntervalSinceReferenceDate] - self.positionAnchorAt) * rate;
        }
    }
    if (self.duration > 0) position = MIN(position, self.duration);
    return MAX(position, 0);
}

// 合集/歌单/连播标题本身不是一首歌：先不要拿它去查歌词，
// 等多 P 页面回传当前分集标题后再查，省掉一整轮注定失败的请求
static BOOL LyricsTitleLooksLikeCompilation(NSString *title) {
    if (!title.length) return NO;
    NSString *lower = title.lowercaseString;
    for (NSString *token in @[@"合集", @"精选", @"精選", @"歌单", @"歌單", @"播放列表", @"连播", @"連播",
                              @"后台播放", @"後台播放", @"选集", @"選集", @"playlist", @"compilation"]) {
        if ([lower containsString:token]) return YES;
    }
    return NO;
}

// 匹配歌词用的标题：网页多 P / 合集用当前分集标题，其余情况就是系统标题
- (NSString *)lyricsTitle {
    if (self.pagePartTitle.length) return self.pagePartTitle;
    return self.titleText;
}

// 页面脚本回传当前分集标题：变化时重新判断是否要查歌词
- (void)applyPagePartTitle:(NSString *)title {
    NSString *trimmed = [title stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!trimmed.length) trimmed = nil;
    BOOL changed = !LyricsStringsEqual(self.pagePartTitle, trimmed);
    self.pagePartTitle = trimmed;
    BOOL pending = self.pendingPartSwitch;
    self.pendingPartSwitch = NO;
    if (changed) Log(@"page part title: %@", trimmed ?: @"(none)");
    if (!changed && !pending) return;
    if (pending) {
        // 分集切换后强制重新评估一次：即使页面回传的标题没变（例如误判），
        // 也把上一首的歌词按缓存恢复，避免歌词一直空着
        self.lyricsTrackKey = nil;
        self.lyricsCacheIdentity = nil;
        self.lyricsKeyTitle = nil;
        self.lyricsKeyArtist = nil;
        self.lyricsOffsetDirty = YES;
    }
    [self lyricsTrackDidChangeIfNeeded];
}

// 只有像音乐的媒体才自动查歌词：普通视频的标题拿去做歌曲匹配没有意义。
// 音乐 App、带歌手信息的媒体，以及标题带明确音乐标记的视频都算音乐；
// 手动 Search Lyrics… 不经过这个判断，随时可以强制查。
- (BOOL)currentMediaLooksLikeMusic {
    if (!self.hasMedia) return NO;
    if (LyricsBundleLooksLikeMusicApp(self.nowPlayingSourceAppBundleID)) return YES;
    NSString *title = [self lyricsTitle];
    // 多 P 合集的分集标题未知时先不查，页面脚本随后会回传真实分集
    if (!self.pagePartTitle.length && LyricsTitleLooksLikeCompilation(title)) return NO;
    if (self.artistText.length) return YES;
    return LyricsTitleLooksLikeMusic(title);
}

- (void)lyricsTrackDidChangeIfNeeded {
    NSString *title = [self lyricsTitle];
    NSString *artist = self.artistText;
    NSString *key = LyricsTrackKey(artist, title);
    NSString *cacheKey = LyricsCacheKey(artist, title, self.duration);
    // Duration is part of cache identity: the same title/artist can refer to
    // a different recording even when the visible metadata did not change.
    // 用非 nil 的 lyricsKeyTitle 作为“已评估过”标记，空标题（key 为 nil）也只评估一次，不每次 poll 重跑
    if ((self.lyricsTrackKey.length || self.lyricsKeyTitle != nil) &&
        LyricsStringsEqual(self.lyricsKeyTitle, title ?: @"") &&
        LyricsStringsEqual(self.lyricsKeyArtist, artist ?: @"") &&
        LyricsStringsEqual(self.lyricsCacheIdentity, cacheKey)) {
        return;
    }
    self.lyricsKeyTitle = title ?: @"";
    self.lyricsKeyArtist = artist ?: @"";
    self.lyricsTrackKey = key;
    self.lyricsCacheIdentity = cacheKey;
    self.lyricsOffsetDirty = YES;
    self.lyricsGeneration += 1;
    LyricsSessionCancelAllTasks();

    // 普通视频不自动查歌词：清掉上一首的歌词，歌词位回到占位状态
    if (![self currentMediaLooksLikeMusic]) {
        BOOL hadLines = self.lyricsLines.count > 0;
        self.lyricsLines = nil;
        self.lyricsLoading = NO;
        if (hadLines) [self syncBarIdentifiersRePresenting:YES];
        [self updateLyricsDisplay];
        [self refreshFastTimer];
        Log(@"lyrics: skip \"%@\" (not music)", title ?: @"");
        return;
    }

    NSUInteger generation = self.lyricsGeneration;

    BOOL hadLines = self.lyricsLines.count > 0;
    NSArray<LyricsLine *> *cached = cacheKey.length ? [self.lyricsCache objectForKey:cacheKey] : nil;
    self.lyricsLines = cached;

    NSNumber *failedAt = cacheKey.length ? self.lyricsFailures[cacheKey] : nil;
    BOOL recentlyFailed = failedAt &&
        [NSDate timeIntervalSinceReferenceDate] - failedAt.doubleValue < 600;
    // 加载中也保留面板的歌词区，避免歌词到达时面板高度突然跳一截
    self.lyricsLoading = cacheKey.length > 0 && cached.count == 0 && !recentlyFailed;

    if (hadLines || cached.count) {
        [self syncBarIdentifiersRePresenting:YES];
    }
    [self updateLyricsDisplay];
    [self refreshFastTimer];

    if (!key.length || cached.count) return;
    if (recentlyFailed) {
        Log(@"lyrics: skip \"%@\" (recently tried, no match)", title ?: @"");
        return;
    }
    // 稍等再查：切换视频时标题往往会连续变化，等它稳定后只发一次请求
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (generation != self.lyricsGeneration) return;
        [self startLyricsFetchForGeneration:generation];
    });
}

- (void)clearLyricsStateRePresenting:(BOOL)rePresent {
    self.lyricsGeneration += 1;
    LyricsSessionCancelAllTasks();
    self.lyricsTrackKey = nil;
    self.lyricsKeyTitle = nil;
    self.lyricsKeyArtist = nil;
    self.lyricsCacheIdentity = nil;
    self.lyricsOffsetDirty = YES;
    self.lyricsLoading = NO;
    BOOL hadLines = self.lyricsLines.count > 0;
    self.lyricsLines = nil;
    [self updateLyricsDisplay];
    [self refreshFastTimer];
    if (hadLines) [self syncBarIdentifiersRePresenting:rePresent];
}

- (void)applyLyricsLines:(NSArray<LyricsLine *> *)lines source:(NSString *)source {
    if (!lines.count) return;
    if (self.lyricsCacheIdentity.length) {
        NSUInteger cost = 1024;
        for (LyricsLine *line in lines) {
            cost += line.text.length * 16 + line.wordTimes.count * 48 + 256;
        }
        [self.lyricsCache setObject:lines forKey:self.lyricsCacheIdentity cost:cost];
        [self.lyricsFailures removeObjectForKey:self.lyricsCacheIdentity];
    }
    self.lyricsLoading = NO;
    BOOL hadLines = self.lyricsLines.count > 0;
    self.lyricsLines = lines;
    Log(@"lyrics: matched \"%@\" via %@ (%lu lines)", [self lyricsTitle] ?: @"", source ?: @"?",
        (unsigned long)lines.count);
    if (!hadLines) [self syncBarIdentifiersRePresenting:YES];
    [self updateLyricsDisplay];
    [self refreshFastTimer];
}

// 浏览器源优先用页面倍速，其余媒体用系统报告的倍速
- (double)effectivePlaybackRate {
    if ([self browserMediaSource] && self.rate > 0) return self.rate;
    if (self.mediaPlaybackRate > 0) return self.mediaPlaybackRate;
    return 1.0;
}

// 歌词延迟按曲目记忆（正数 = 歌词更晚出现），保存在 NSUserDefaults
- (double)lyricsDelayForCurrentTrack {
    NSString *key = self.lyricsTrackKey;
    if (!key.length) return 0;
    NSDictionary *offsets = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"LyricsSongOffsets"];
    id value = offsets[key];
    return [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : 0;
}

// 当前曲目的总偏移：高频刷新路径用它，避免每次都读两遍 NSUserDefaults
- (double)currentLyricsOffset {
    if (self.lyricsOffsetDirty) {
        self.cachedGlobalOffset = [self lyricsGlobalOffset];
        self.cachedSongOffset = [self lyricsDelayForCurrentTrack];
        self.lyricsOffsetDirty = NO;
    }
    return self.cachedGlobalOffset + self.cachedSongOffset;
}

- (void)storeLyricsDelay:(double)delay forTrack:(NSString *)key {
    if (!key.length) return;
    delay = MAX(-30.0, MIN(30.0, delay));
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSDictionary *stored = [defaults dictionaryForKey:@"LyricsSongOffsets"];
    NSMutableDictionary *offsets = stored ? [stored mutableCopy] : [NSMutableDictionary dictionary];
    if (fabs(delay) < 0.001) {
        [offsets removeObjectForKey:key];
    } else {
        offsets[key] = @(delay);
    }
    [defaults setObject:offsets forKey:@"LyricsSongOffsets"];
    self.lyricsOffsetDirty = YES;
}

// 全局偏移对所有歌曲生效，逐曲偏移叠加在它上面（与 LyricsX 的 GlobalLyricsOffset 一致）
- (double)lyricsGlobalOffset {
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:@"LyricsGlobalOffset"];
    if (![value isKindOfClass:[NSNumber class]]) return 0;
    return MAX(-30.0, MIN(30.0, [value doubleValue]));
}

- (void)storeLyricsGlobalOffset:(double)offset {
    offset = MAX(-30.0, MIN(30.0, offset));
    double previous = [self lyricsGlobalOffset];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    double delta = offset - previous;
    // 改写全局偏移时同步回填逐曲偏移，保持每首歌当前听到的效果不变
    if (fabs(delta) > 0.0005) {
        NSDictionary *stored = [defaults dictionaryForKey:@"LyricsSongOffsets"];
        if (stored.count) {
            NSMutableDictionary *rebased = [NSMutableDictionary dictionary];
            for (NSString *key in stored) {
                id value = stored[key];
                if (![value isKindOfClass:[NSNumber class]]) continue;
                double adjusted = MAX(-30.0, MIN(30.0, [value doubleValue] - delta));
                if (fabs(adjusted) >= 0.001) rebased[key] = @(adjusted);
            }
            [defaults setObject:rebased forKey:@"LyricsSongOffsets"];
        }
    }
    if (fabs(offset) < 0.001) {
        [defaults removeObjectForKey:@"LyricsGlobalOffset"];
    } else {
        [defaults setObject:@(offset) forKey:@"LyricsGlobalOffset"];
    }
    self.lyricsOffsetDirty = YES;
}

// 偏移变了：两处歌词都从新位置重新安装动画
- (void)applyCurrentLyricsDelay {
    [self.popoverLyrics resetProgressAnimation];
    [self.lyricsBarView resetProgressAnimation];
    [self refreshMenuStates];
    [self updateLyricsDisplay];
}

// 手动搜索词按曲目记忆；存在时覆盖默认的「歌手 + 标题」查询
- (NSString *)manualLyricsQueryForCurrentTrack {
    NSString *key = self.lyricsTrackKey;
    if (!key.length) return nil;
    return self.manualLyricsQueries[key];
}

- (void)storeManualLyricsQuery:(NSString *)query {
    NSString *key = self.lyricsTrackKey;
    if (!key.length) return;
    NSString *trimmed = [(query ?: @"") stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length) self.manualLyricsQueries[key] = trimmed;
    else [self.manualLyricsQueries removeObjectForKey:key];
    [[NSUserDefaults standardUserDefaults] setObject:self.manualLyricsQueries
                                              forKey:@"LyricsManualQueries"];
}

- (NSArray<NSString *> *)lyricsSearchQueriesForArtist:(NSString *)artist title:(NSString *)title manualQuery:(NSString *)manualQuery {
    if (manualQuery.length) return @[ manualQuery ];
    return LyricsSearchQueries(artist, title);
}

// 手动搜索：预填当前曲目，允许改成任意搜索词；留空恢复默认查询
- (void)searchLyricsManually:(id)sender {
    NSString *currentTitle = [self lyricsTitle] ?: @"";
    if (!self.lyricsTrackKey.length || !currentTitle.length) {
        NSBeep();
        return;
    }
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Search Lyrics";
    alert.informativeText = @"Enter a search query for this song. Leave it empty to use the default artist + title search.";
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 320, 24)];
    field.font = [NSFont systemFontOfSize:13];
    NSString *existing = [self manualLyricsQueryForCurrentTrack];
    if (existing.length) {
        field.stringValue = existing;
    } else {
        NSString *artist = self.artistText ?: @"";
        field.stringValue = artist.length
            ? [NSString stringWithFormat:@"%@ %@", artist, currentTitle]
            : currentTitle;
    }
    alert.accessoryView = field;
    [alert addButtonWithTitle:@"Search"];
    [alert addButtonWithTitle:@"Cancel"];
    [alert.window setInitialFirstResponder:field];
    [NSApp activateIgnoringOtherApps:YES];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;

    [self storeManualLyricsQuery:field.stringValue];
    [self.lyricsFailures removeObjectForKey:self.lyricsCacheIdentity];
    [self.lyricsCache removeObjectForKey:self.lyricsCacheIdentity];
    self.lyricsGeneration += 1;
    LyricsSessionCancelAllTasks();
    NSUInteger generation = self.lyricsGeneration;
    // 先收起旧歌词，面板会显示「正在查找歌词…」而不是继续展示错误的匹配
    self.lyricsLines = nil;
    self.lyricsLoading = YES;
    [self updateLyricsDisplay];
    [self startLyricsFetchForGeneration:generation];
}

// 右键菜单里内嵌一行：标题 + 秒数输入框 + 步进按钮 + 单位。
// 行高与系统菜单项同为 22pt，标题左缘对齐系统绘制的位置（22pt），视觉上与其他项成列
- (NSMenuItem *)delayRowMenuItemWithTitle:(NSString *)title
                                    field:(NSTextField **)outField
                                  stepper:(NSStepper **)outStepper
                               titleLabel:(NSTextField **)outLabel
                                   action:(SEL)action {
    NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 302, 22)];
    NSTextField *label = [NSTextField labelWithString:title];
    label.font = [NSFont menuFontOfSize:0];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.frame = NSMakeRect(22, 3, 154, 16);
    [row addSubview:label];

    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(184, 1, 76, 20)];
    field.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    field.alignment = NSTextAlignmentRight;
    field.bezeled = YES;
    field.bezelStyle = NSTextFieldRoundedBezel;
    field.controlSize = NSControlSizeSmall;
    field.stringValue = @"+0.00";
    field.target = self;
    field.action = action;
    [row addSubview:field];

    NSStepper *stepper = [[NSStepper alloc] initWithFrame:NSMakeRect(266, 1, 17, 20)];
    stepper.controlSize = NSControlSizeSmall;
    stepper.minValue = -30.0;
    stepper.maxValue = 30.0;
    stepper.increment = 0.05;
    stepper.valueWraps = NO;
    stepper.autorepeat = YES;
    stepper.target = self;
    stepper.action = action;
    [row addSubview:stepper];

    NSTextField *unit = [NSTextField labelWithString:@"s"];
    unit.font = [NSFont menuFontOfSize:12];
    unit.textColor = [NSColor secondaryLabelColor];
    unit.frame = NSMakeRect(289, 3, 12, 16);
    [row addSubview:unit];

    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
    item.view = row;
    if (outField) *outField = field;
    if (outStepper) *outStepper = stepper;
    if (outLabel) *outLabel = label;
    return item;
}

// 输入框/步进按钮共用：步进按钮直接取值，文本框解析失败时回退并提示
- (BOOL)delayControlValueFromSender:(id)sender field:(NSTextField *)field stepper:(NSStepper *)stepper value:(double *)outValue {
    if (sender == stepper) {
        *outValue = stepper.doubleValue;
        return YES;
    }
    NSScanner *scanner = [NSScanner scannerWithString:field.stringValue];
    double parsed = 0;
    if (![scanner scanDouble:&parsed] || !isfinite(parsed)) {
        NSBeep();
        return NO;
    }
    *outValue = parsed;
    return YES;
}

- (void)lyricsDelayControlChanged:(id)sender {
    if (!self.lyricsTrackKey.length) {
        [self syncDelayControls];
        return;
    }
    double value = 0;
    if (![self delayControlValueFromSender:sender field:self.lyricsDelayField stepper:self.lyricsDelayStepper value:&value]) {
        [self syncDelayControls];
        return;
    }
    value = MAX(-30.0, MIN(30.0, value));
    NSString *trackKey = [self.lyricsTrackKey copy];
    self.lyricsDelayEditToken += 1;
    NSUInteger token = self.lyricsDelayEditToken;
    // 步进器 autorepeat 每秒几十次：文本立即更新，持久化 / 日志 / 动画重装防抖合并为 0.25s 一次
    self.lyricsDelayField.stringValue = [NSString stringWithFormat:@"%+.2f", value];
    void (^apply)(void) = ^{
        if (token != self.lyricsDelayEditToken) return;
        if (!LyricsStringsEqual(trackKey, self.lyricsTrackKey)) return;
        [self storeLyricsDelay:value forTrack:trackKey];
        Log(@"lyrics delay: %+.2fs", value);
        [self syncDelayControls];
        [self applyCurrentLyricsDelay];
    };
    if (sender == self.lyricsDelayStepper) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), apply);
    } else {
        apply();
    }
}

- (void)globalOffsetControlChanged:(id)sender {
    double value = 0;
    if (![self delayControlValueFromSender:sender field:self.globalOffsetField stepper:self.globalOffsetStepper value:&value]) {
        [self syncDelayControls];
        return;
    }
    value = MAX(-30.0, MIN(30.0, value));
    self.lyricsDelayEditToken += 1;
    NSUInteger token = self.lyricsDelayEditToken;
    self.globalOffsetField.stringValue = [NSString stringWithFormat:@"%+.2f", value];
    void (^apply)(void) = ^{
        if (token != self.lyricsDelayEditToken) return;
        [self storeLyricsGlobalOffset:value];
        Log(@"global lyrics offset: %+.2fs", value);
        [self syncDelayControls];
        [self applyCurrentLyricsDelay];
    };
    if (sender == self.globalOffsetStepper) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), apply);
    } else {
        apply();
    }
}

// 把存储值写回菜单内的控件；没有歌词曲目时禁用逐曲输入
- (void)syncDelayControls {
    BOOL hasTrack = self.lyricsTrackKey.length > 0;
    double songDelay = [self lyricsDelayForCurrentTrack];
    self.lyricsDelayField.stringValue = hasTrack ? [NSString stringWithFormat:@"%+.2f", songDelay] : @"";
    self.lyricsDelayField.enabled = hasTrack;
    self.lyricsDelayStepper.doubleValue = hasTrack ? songDelay : 0;
    self.lyricsDelayStepper.enabled = hasTrack;
    self.lyricsDelayTitleLabel.textColor = hasTrack ? [NSColor labelColor] : [NSColor disabledControlTextColor];

    double globalDelay = [self lyricsGlobalOffset];
    self.globalOffsetField.stringValue = [NSString stringWithFormat:@"%+.2f", globalDelay];
    self.globalOffsetStepper.doubleValue = globalDelay;
}

// 精确换行：同一目标行、预计触发时刻一致时不重复排队。
// 快速定时器降到 2 Hz 后，仍由这里保证换行落在正确时刻。
- (void)scheduleLyricsTransitionTo:(double)targetTime after:(double)remaining {
    NSTimeInterval fireAt = CACurrentMediaTime() + remaining;
    if (self.lyricsTransitionScheduled &&
        fabs(targetTime - self.lyricsTransitionTarget) < 0.001 &&
        fabs(fireAt - self.lyricsTransitionFireAt) < 0.2) {
        return;
    }
    self.lyricsTransitionToken += 1;
    NSUInteger token = self.lyricsTransitionToken;
    self.lyricsTransitionScheduled = YES;
    self.lyricsTransitionTarget = targetTime;
    self.lyricsTransitionFireAt = fireAt;
    if (remaining > 3600) return;
    if (remaining <= 0.005) {
        // 已经在行边界上：立刻补一次刷新，避免低频率 tick 晚半拍
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.01 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (token != self.lyricsTransitionToken) return;
            if (!self.playing || !self.lyricsLines.count) return;
            [self updateLyricsDisplay];
        });
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(remaining * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || token != self.lyricsTransitionToken) return;
        if (!self.playing || !self.lyricsLines.count) return;
        [self updateLyricsDisplay];
    });
}

- (void)invalidateLyricsTransition {
    self.lyricsTransitionToken += 1;
    self.lyricsTransitionScheduled = NO;
}

// 没有歌词时收起面板的歌词区，避免顶部留一大片空白
- (void)updatePopoverLyricsLayout {
    if (!self.popover || !self.popoverLyrics) return;
    BOOL hasLyrics = self.lyricsLines.count > 0;
    BOOL loading = self.lyricsLoading && self.lyricsTrackKey.length > 0 && !hasLyrics;
    BOOL showsArea = hasLyrics || loading;
    self.popoverLyrics.emptyText = loading ? @"正在查找歌词…" : nil;
    [self layoutPopoverForLyricsArea:showsArea];
}

// 有歌词时：封面/标题/歌手在最上，歌词居中，进度和按钮在下；
// 没有歌词时回到紧凑布局，避免中间留空
- (void)layoutPopoverForLyricsArea:(BOOL)full {
    if (self.popoverLayoutReady && self.popoverLyricsAreaShown == full) return;
    self.popoverLayoutReady = YES;
    self.popoverLyricsAreaShown = full;
    if (full) {
        self.popoverArtwork.frame = NSMakeRect(16, 208, 56, 56);
        self.popoverTitle.frame = NSMakeRect(84, 232, 240, 22);
        self.popoverArtist.frame = NSMakeRect(84, 214, 240, 16);
        self.popoverLyrics.frame = NSMakeRect(12, 88, 316, 112);
        self.popoverLyrics.hidden = NO;
    } else {
        self.popoverArtwork.frame = NSMakeRect(16, 88, 64, 64);
        self.popoverTitle.frame = NSMakeRect(92, 110, 232, 22);
        self.popoverArtist.frame = NSMakeRect(92, 92, 232, 16);
        self.popoverLyrics.frame = NSMakeRect(12, 156, 316, 112);
        self.popoverLyrics.hidden = YES;
    }
    NSSize size = NSMakeSize(340, full ? 280 : 160);
    if (!NSEqualSizes(self.popover.contentSize, size)) {
        self.popover.contentViewController.preferredContentSize = size;
        self.popover.contentSize = size;
    }
}

- (void)updateLyricsDisplay {
    // 显示器休眠时没有任何可见界面：不重建布局、不安排换行，唤醒后统一补一次
    if (self.screenAsleep) {
        [self invalidateLyricsTransition];
        return;
    }
    // 没有媒体时歌词位只是提示文案，不接受拖动
    self.lyricsBarView.placeholderText = self.hasMedia ? @"" : @"No media playing";
    // 面板已构建（含刚构建、尚未弹出）或控制条歌词位真的在屏幕上时，才有可见的歌词界面。
    // 两者都没有时直接退出：否则播放中仍会为每一句歌词安排换行定时器，白白唤醒
    BOOL popoverExists = self.popover != nil;
    BOOL barItemOnScreen = self.presented && self.barVisible && [self lyricsBarEnabled];
    if (!popoverExists && !barItemOnScreen) {
        [self invalidateLyricsTransition];
        return;
    }
    [self updatePopoverLyricsLayout];
    [self updateBarProgress];
    NSArray<LyricsLine *> *lines = self.lyricsLines;
    if (!lines.count) {
        [self invalidateLyricsTransition];
        self.popoverLyrics.previousTime = -1;
        self.popoverLyrics.currentTime = -1;
        self.popoverLyrics.nextTime = -1;
        [self.popoverLyrics updateWithPrevious:nil next:nil];
        [self.popoverLyrics clearCurrentLine];
        if (barItemOnScreen) {
            [self.lyricsBarView updateWithPrevious:nil next:nil];
            [self.lyricsBarView clearCurrentLine];
        }
        return;
    }

    double position = [self interpolatedPosition];
    // 页面校准出的系统偏差只叠加到歌词：系统 elapsed 晚几百毫秒时歌词提前对齐；
    // 超过 30 秒没校准就回到系统时间轴
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (self.lastExternalClockCalibrationAt > 0 && now - self.lastExternalClockCalibrationAt < 30.0) {
        position += self.externalClockOffset;
    }
    double delay = [self currentLyricsOffset];
    double lyricPosition = MAX(position - delay, 0);
    double rate = [self effectivePlaybackRate];
    BOOL playing = self.playing;

    NSInteger index = -1;
    NSInteger low = 0;
    NSInteger high = (NSInteger)lines.count - 1;
    while (low <= high) {
        NSInteger mid = (low + high) / 2;
        if (lines[mid].time <= lyricPosition + 0.001) {
            index = mid;
            low = mid + 1;
        } else {
            high = mid - 1;
        }
    }
    if (index < 0) {
        // 前奏：还没有到第一句
        NSInteger nextIndex = LyricsNextDisplayableIndex(lines, 0);
        self.popoverLyrics.previousTime = -1;
        self.popoverLyrics.currentTime = -1;
        self.popoverLyrics.nextTime = nextIndex >= 0 ? lines[nextIndex].time : -1;
        [self.popoverLyrics updateWithPrevious:nil
                                          next:nextIndex >= 0 ? lines[nextIndex].text : nil];
        [self.popoverLyrics clearCurrentLine];
        if (barItemOnScreen) {
            [self.lyricsBarView updateWithPrevious:nil next:nil];
            [self.lyricsBarView clearCurrentLine];
        }
        NSInteger boundary = LyricsNextActiveIndex(lines, 0);
        if (playing && boundary >= 0) {
            [self scheduleLyricsTransitionTo:lines[boundary].time
                                       after:(lines[boundary].time - lyricPosition) / rate];
        } else {
            [self invalidateLyricsTransition];
        }
        return;
    }

    LyricsLine *boundaryLine = lines[index];
    NSInteger currentIndex = -1;
    if (!boundaryLine.disabled) {
        // 空行是显式的间奏边界；有正文就是当前句
        currentIndex = boundaryLine.text.length > 0 ? index : -1;
    } else {
        // 作词/作曲等制作信息：不显示，当前句仍停在上一条正文
        currentIndex = LyricsCurrentIndexByWalkingBack(lines, index);
    }

    NSInteger previousIndex = currentIndex >= 0
        ? LyricsPreviousDisplayableIndex(lines, currentIndex - 1)
        : LyricsPreviousDisplayableIndex(lines, index - 1);
    NSInteger nextIndex = currentIndex >= 0
        ? LyricsNextDisplayableIndex(lines, currentIndex + 1)
        : LyricsNextDisplayableIndex(lines, index + 1);

    if (currentIndex < 0) {
        // 间奏：清空当前句，保留上/下句作为上下文
        self.popoverLyrics.previousTime = previousIndex >= 0 ? lines[previousIndex].time : -1;
        self.popoverLyrics.currentTime = -1;
        self.popoverLyrics.nextTime = nextIndex >= 0 ? lines[nextIndex].time : -1;
        [self.popoverLyrics updateWithPrevious:previousIndex >= 0 ? lines[previousIndex].text : nil
                                          next:nextIndex >= 0 ? lines[nextIndex].text : nil];
        [self.popoverLyrics clearCurrentLine];
        if (barItemOnScreen) {
            [self.lyricsBarView updateWithPrevious:nil next:nil];
            [self.lyricsBarView clearCurrentLine];
        }
        NSInteger boundary = LyricsNextActiveIndex(lines, index + 1);
        if (playing && boundary >= 0) {
            [self scheduleLyricsTransitionTo:lines[boundary].time
                                       after:(lines[boundary].time - lyricPosition) / rate];
        } else {
            [self invalidateLyricsTransition];
        }
        return;
    }

    LyricsLine *current = lines[currentIndex];
    double lineStart = current.time;
    NSInteger nextActive = LyricsNextActiveIndex(lines, currentIndex + 1);
    double nextBoundary = nextActive >= 0 ? lines[nextActive].time : 0;

    // 行时长优先用歌词自带的 duration；没有就按字数估一个更短的值，
    // 不再把「下一句开始」当成这一句的结尾，间奏时进度条不会继续爬
    double lineEnd;
    if (current.duration > 0.05) {
        lineEnd = lineStart + current.duration;
    } else if (current.wordTimes.count >= 2) {
        double lastWord = current.wordTimes.lastObject.doubleValue;
        lineEnd = lineStart + MAX(0.8, lastWord + 0.3);
    } else {
        lineEnd = lineStart + LyricsEstimatedLineDuration(current.text);
    }
    if (nextBoundary > lineStart + 0.05) lineEnd = MIN(lineEnd, nextBoundary);
    if (!(lineEnd > lineStart + 0.05)) lineEnd = lineStart + 0.8;

    NSString *previous = previousIndex >= 0 ? lines[previousIndex].text : nil;
    NSString *next = nextIndex >= 0 ? lines[nextIndex].text : nil;

    self.popoverLyrics.previousTime = previousIndex >= 0 ? lines[previousIndex].time : -1;
    self.popoverLyrics.currentTime = current.time;
    self.popoverLyrics.nextTime = nextIndex >= 0 ? lines[nextIndex].time : -1;
    [self.popoverLyrics updateWithPrevious:previous next:next];
    [self.popoverLyrics displayLine:current lineEnd:lineEnd position:lyricPosition playing:playing rate:rate];
    if (barItemOnScreen) {
        [self.lyricsBarView updateWithPrevious:nil next:nil];
        [self.lyricsBarView displayLine:current lineEnd:lineEnd position:lyricPosition playing:playing rate:rate];
    }

    if (playing && nextActive >= 0) {
        [self scheduleLyricsTransitionTo:lines[nextActive].time
                                   after:(lines[nextActive].time - lyricPosition) / rate];
    } else {
        [self invalidateLyricsTransition];
    }
}

- (void)lyricsTick {
    BOOL popoverVisible = self.popover.isShown;
    // 面板打开时用插值位置驱动进度条和时间，不再等系统每 1–2 秒的轮询跳一下
    if (popoverVisible) [self updatePopoverProgress];
    [self updateBarProgress];
    if (!self.lyricsLines.count) return;
    // 面板和控制条歌词位都不可见时不需要计算选行
    if (!popoverVisible && !(self.presented && self.barVisible && [self lyricsBarEnabled])) return;
    [self updateLyricsDisplay];
}

// 控制条歌词条底部的进度线：每 0.5 秒跟随一次插值位置
- (void)updateBarProgress {
    LyricsLineView *bar = self.lyricsBarView;
    if (!bar) return;
    // 控制条不在屏幕上时不必写滑块和视图：面板打开时这里每秒会被调用 10 次
    if (!self.presented || !self.barVisible || ![self lyricsBarEnabled]) return;
    // 无媒体空闲态不画旧进度线、不更新滑块位置，避免“提示无媒体但进度条有值”
    double duration = self.hasMedia ? self.duration : 0;
    bar.mediaDuration = duration;
    double progress = duration > 0 ? MIN(MAX([self interpolatedPosition] / duration, 0), 1) : 0;
    bar.progress = progress;
    // 拖动中不要用轮询位置覆盖滑块值
    if (self.lyricsBarSlider && !self.barScrubbing) {
        self.lyricsBarSlider.doubleValue = progress;
    }
}

// NSSliderCell tracking 回调：开始/更新/结束都可靠，不再依赖 action 流
- (void)barScrubBegan {
    [self.barScrubEndTimer invalidate];
    self.barScrubEndTimer = nil;
    if (self.barScrubbing) return;
    // 空闲控制条没有可跳转的媒体，拖动只当作误触
    if (!self.hasMedia) return;
    self.barScrubbing = YES;
    // 歌词视图保留：拖动时由它画加粗的进度线和居中的「当前 / 总时长」
    [self.lyricsBarView beginScrubbingAtRatio:self.lyricsBarSlider.doubleValue];
    Log(@"bar scrub begin");
}

- (void)barScrubToRatio:(double)ratio {
    ratio = MAX(0, MIN(1, ratio));
    [self.lyricsBarView updateScrubbingToRatio:ratio];
    // 拖动过程中只更新时间/进度线，不连续 seek，避免播放器反复暂停再恢复；
    // 真正的 seek 在结束拖动时做一次
}

// 只有真正抬手（stopTracking）才会走到这里。留 0.15 秒合并触控栏可能拆出的
// 相邻触点：新手势一开始就会取消它；按住不动不会触发，松手后也不会明显等待
- (void)barScrubEnded {
    [self.barScrubEndTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.barScrubEndTimer = [NSTimer scheduledTimerWithTimeInterval:0.15
                                                             repeats:NO
                                                               block:^(NSTimer *timer) {
        (void)timer;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf finishBarScrub];
    }];
}

- (void)finishBarScrub {
    self.barScrubEndTimer = nil;
    if (!self.barScrubbing) return;
    self.barScrubbing = NO;
    // 拖动期间页面倍速可能变过，但拖动中不覆盖按钮文字；这里补回最新的倍速
    if (self.speedButton) {
        self.speedButton.title = [NSString stringWithFormat:@"%gx", self.rate > 0 ? self.rate : 1.0];
    }
    [self.lyricsBarView endScrubbing];
    // 真正松手后才 seek，避免按住不动时视频提前跳走
    [self seekTo:self.lyricsBarSlider.doubleValue * self.duration];
    Log(@"bar scrub end");
}

// action 兜底：只更新拖动比例；结束仍由 cell tracking 的 stopTracking 负责，
// 否则 NSSlider 连续发 action 会在按住不动时误判为松手
- (void)barSliderChanged:(NSSlider *)slider {
    if (!self.barScrubbing) [self barScrubBegan];
    [self barScrubToRatio:slider.doubleValue];
}

- (void)startLyricsFetchForGeneration:(NSUInteger)generation {
    if (generation != self.lyricsGeneration) return;
    // 多 P / 合集要用当前分集标题（如 001.周杰伦-晴天），不能用整个合集名
    NSString *title = [self lyricsTitle] ?: @"";
    if (!title.length) return;
    NSString *artist = self.artistText ?: @"";
    double duration = self.duration;
    // 在主线程一次性取出手动搜索词并复制，后台回调不再碰 self.manualLyricsQueries / lyricsTrackKey
    NSString *manualQuery = [[self manualLyricsQueryForCurrentTrack] copy] ?: @"";
    BOOL manualLookup = manualQuery.length > 0;
    NSArray<NSString *> *variants = LyricsTitleVariants(title);
    NSString *cleanedTitle = LyricsCleanTitle(title);
    if (!cleanedTitle.length) cleanedTitle = title;
    NSArray<NSString *> *sources = LyricsLookupSources();
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSString *identifier in sources) [names addObject:LyricsSourceName(identifier)];
    Log(@"lyrics: looking up \"%@\" / \"%@\" (%.0fs) via %@", cleanedTitle, artist, duration,
        names.count ? [names componentsJoinedByString:@" → "] : @"(all sources disabled)");
    if (!sources.count) {
        self.lyricsLoading = NO;
        [self updateLyricsDisplay];
        return;
    }

    // 所有启用的源并行查询：先收口 0.45 秒，按“匹配分 > 逐词 > 源优先级”选最优再上屏；
    // 更慢但明显更好的结果（例如酷狗 KRC）到达后仍会替换，慢源不会阻塞首屏
    __block double bestScore = -1;
    __block BOOL bestWordTiming = NO;
    __block NSUInteger bestIndex = NSUIntegerMax;
    __block NSArray<LyricsLine *> *bestLines = nil;
    __block NSString *bestName = nil;
    __block BOOL applied = NO;
    __block BOOL failed = NO;
    __block BOOL deadlinePassed = NO;
    __block NSUInteger finished = 0;
    __block NSUInteger networkFailedCount = 0;
    NSUInteger sourceCount = sources.count;

    void (^applyBest)(void) = ^{
        if (applied || !bestLines) return;
        applied = YES;
        [self applyLyricsLines:bestLines source:bestName];
    };

    void (^evaluate)(NSArray<LyricsLine *> *, NSString *, double, NSUInteger, BOOL) =
        ^(NSArray<LyricsLine *> *lines, NSString *name, double score, NSUInteger index, BOOL networkFailed) {
        if (generation != self.lyricsGeneration) return;
        finished += 1;
        if (networkFailed && !lines.count) networkFailedCount += 1;
        BOOL usable = lines.count > 0 && LyricsLinesHaveDisplayableText(lines) &&
                      (manualLookup || score >= 0.9);
        if (usable) {
            BOOL wordTiming = LyricsLinesHaveWordTiming(lines);
            if (LyricsCandidateBetter(score, wordTiming, index, bestScore, bestWordTiming, bestIndex)) {
                bestScore = score;
                bestWordTiming = wordTiming;
                bestIndex = index;
                bestLines = lines;
                bestName = name;
                if (applied) [self applyLyricsLines:lines source:name];
            }
        }
        if (!applied && deadlinePassed) applyBest();
        if (!failed && finished >= sourceCount && !applied && !bestLines) {
            failed = YES;
            [self markLyricsLookupFailedWithNetworkError:networkFailedCount > 0];
        }
    };

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation != self.lyricsGeneration) return;
        deadlinePassed = YES;
        applyBest();
    });
    // 兜底：极端情况下所有源都长时间不回调，也不能让面板一直停在“正在查找”；超时不写 10 分钟失败黑名单
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation != self.lyricsGeneration) return;
        if (!applied && !bestLines && !failed) {
            failed = YES;
            [self markLyricsLookupFailedWithNetworkError:YES];
        }
    });

    for (NSUInteger index = 0; index < sources.count; index++) {
        NSString *source = sources[index];
        [self startLyricsSource:source
                          title:cleanedTitle
                         artist:artist
                       duration:duration
                       variants:variants
                       rawTitle:title
                    manualQuery:manualQuery
                     generation:generation
                     completion:^(NSArray<LyricsLine *> *lines, NSString *name, double score, BOOL networkFailed) {
            evaluate(lines, name, score, index, networkFailed);
        }];
    }
}

- (void)markLyricsLookupFailedWithNetworkError:(BOOL)networkError {
    // 只有来源正常响应但确实没匹配才记 10 分钟冷却；断网/超时/5xx 不写黑名单，网络恢复后切回即可重查
    if (!networkError && self.lyricsCacheIdentity.length) {
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        if (self.lyricsFailures.count > 300) {
            for (NSString *key in [self.lyricsFailures allKeys]) {
                if (now - [self.lyricsFailures[key] doubleValue] > 600) {
                    [self.lyricsFailures removeObjectForKey:key];
                }
            }
        }
        self.lyricsFailures[self.lyricsCacheIdentity] = @(now);
    }
    self.lyricsLoading = NO;
    [self updateLyricsDisplay];
    if (networkError) Log(@"lyrics: network/timeout failure for \"%@\"", [self lyricsTitle] ?: @"");
    else Log(@"lyrics: no match for \"%@\"", [self lyricsTitle] ?: @"");
}

// 启动单个源的查询；结果统一通过 completion(lines, source, score, networkFailed) 在主线程回调
- (void)startLyricsSource:(NSString *)source
                    title:(NSString *)title
                   artist:(NSString *)artist
                 duration:(double)duration
                 variants:(NSArray<NSString *> *)variants
                 rawTitle:(NSString *)rawTitle
              manualQuery:(NSString *)manualQuery
               generation:(NSUInteger)generation
               completion:(void (^)(NSArray<LyricsLine *> *, NSString *, double, BOOL))completion {
    Log(@"lyrics: trying %@", LyricsSourceName(source));
    if ([source isEqualToString:kLyricsSourceLRCLIB]) {
        [self lrclibLookupTitle:title artist:artist duration:duration variants:variants
                       rawTitle:rawTitle manualQuery:manualQuery generation:generation completion:completion];
    } else if ([source isEqualToString:kLyricsSourceNetEase]) {
        [self neteaseLookupTitle:title artist:artist duration:duration variants:variants
                        rawTitle:rawTitle manualQuery:manualQuery generation:generation completion:completion];
    } else if ([source isEqualToString:kLyricsSourceQQ]) {
        [self qqLookupTitle:title artist:artist duration:duration variants:variants
                   rawTitle:rawTitle manualQuery:manualQuery generation:generation completion:completion];
    } else if ([source isEqualToString:kLyricsSourceKugou]) {
        [self kugouLookupTitle:title artist:artist duration:duration variants:variants
                      rawTitle:rawTitle manualQuery:manualQuery generation:generation completion:completion];
    } else {
        completion(nil, LyricsSourceName(source), 0, NO);
    }
}

// 歌词专用 JSON 请求：结果在并发后台队列回调，由 finish 切回主线程；
// generation 过期时直接丢弃，不再回调也不再解析。完成块里收到 status 非 2xx 时区分网络类失败。
- (void)lyricsJSONRequest:(NSURLRequest *)request
               generation:(NSUInteger)generation
               completion:(void (^)(id json, NSInteger status, BOOL networkFailed))completion {
    LyricsTaskContext *context = [[LyricsTaskContext alloc] init];
    context.data = [NSMutableData dataWithCapacity:65536];
    NSURLSessionDataTask *task = [LyricsSession() dataTaskWithRequest:request];
    context.task = task;
    context.finish = ^(NSData *data, NSInteger status, NSError *error, BOOL tooLarge) {
        if (generation != self.lyricsGeneration) return;
        BOOL networkFailed = (error != nil || tooLarge || status == 0 || status == 408 || status == 429 || status >= 500);
        if (error || tooLarge || status < 200 || status >= 400 || !data.length ||
            data.length > kLyricsMaxResponseBytes) {
            completion(nil, status, networkFailed);
            return;
        }
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        completion(json, status, networkFailed);
    };
    [LyricsSessionDelegateInstance() registerContext:context];
    [task resume];
}

// 逐个尝试搜索词：attempt 中命中就调用 finish，未命中调用 next 换下一个词；全部用完走 completion。
// generation 变了（换曲）就整条链停住，不再为已经切走的视频继续发请求
- (void)tryLyricsQueries:(NSArray<NSString *> *)queries
                   index:(NSUInteger)index
              generation:(NSUInteger)generation
                 attempt:(void (^)(NSString *query, void (^next)(void)))attempt
              completion:(void (^)(void))completion {
    if (generation != self.lyricsGeneration) return;
    if (index >= queries.count) {
        completion();
        return;
    }
    attempt(queries[index], ^{
        [self tryLyricsQueries:queries index:index + 1 generation:generation
                       attempt:attempt completion:completion];
    });
}

// LRCLIB：先按精确参数查；再按多个搜索词查，按标题/歌手/时长打分
- (void)lrclibLookupTitle:(NSString *)title
                   artist:(NSString *)artist
                 duration:(double)duration
                 variants:(NSArray<NSString *> *)variants
                 rawTitle:(NSString *)rawTitle
              manualQuery:(NSString *)manualQuery
               generation:(NSUInteger)generation
               completion:(void (^)(NSArray<LyricsLine *> *, NSString *source, double score, BOOL networkFailed))completion {
    LyricsLookupState *state = [[LyricsLookupState alloc] init];
    BOOL manual = manualQuery.length > 0;
    __block BOOL finishCalled = NO;
    void (^finish)(NSArray *, NSString *, double) = ^(NSArray<LyricsLine *> *lines, NSString *source, double score) {
        BOOL netFailed = state.hadNetworkError;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (finishCalled) return;
            finishCalled = YES;
            completion(lines, source, score, netFailed);
        });
    };

    void (^searchAll)(void) = ^{
        [self tryLyricsQueries:[self lyricsSearchQueriesForArtist:artist title:rawTitle manualQuery:manualQuery]
                         index:0
                    generation:generation
                       attempt:^(NSString *query, void (^next)(void)) {
            NSURL *url = LyricsURL(@"lrclib.net", @"/api/search",
                                   @[ [NSURLQueryItem queryItemWithName:@"q" value:query] ]);
            if (!url) {
                next();
                return;
            }
            NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
            request.timeoutInterval = 12;
            [request setValue:LyricsUserAgent() forHTTPHeaderField:@"User-Agent"];
            [self lyricsJSONRequest:request generation:generation completion:^(id json, NSInteger status, BOOL networkFailed) {
                (void)status;
                if (generation != self.lyricsGeneration) return;
                if (networkFailed) state.hadNetworkError = YES;
                if (![json isKindOfClass:[NSArray class]]) {
                    // 网络错误与本地解析失败都继续尝试剩余搜索词，不因第一个请求抖动放弃整源
                    next();
                    return;
                }
                double bestScore = 0;
                NSString *bestLyrics = nil;
                NSString *bestName = nil;
                for (id item in (NSArray *)json) {
                    if (![item isKindOfClass:[NSDictionary class]]) continue;
                    NSDictionary *entry = item;
                    id instrumental = entry[@"instrumental"];
                    if ([instrumental isKindOfClass:[NSNumber class]] && [instrumental boolValue]) continue;
                    NSString *synced = entry[@"syncedLyrics"];
                    if (![synced isKindOfClass:[NSString class]] || !synced.length) continue;
                    NSString *candidateTitle = entry[@"trackName"] ?: entry[@"name"];
                    if (![candidateTitle isKindOfClass:[NSString class]]) continue;
                    NSString *candidateArtist = entry[@"artistName"];
                    if (![candidateArtist isKindOfClass:[NSString class]]) candidateArtist = nil;
                    id durationValue = entry[@"duration"];
                    double candidateDuration =
                        [durationValue isKindOfClass:[NSNumber class]] ? [durationValue doubleValue] : 0;
                    double score = manual
                        ? LyricsManualMatchScore(candidateArtist, candidateDuration, artist, duration)
                        : LyricsMatchScore(candidateTitle, candidateArtist, candidateDuration,
                                           variants, artist, duration);
                    if (score > bestScore) {
                        bestScore = score;
                        bestLyrics = synced;
                        bestName = candidateTitle;
                    }
                }
                // 0.9：宁可没有歌词，也不显示对不上的内容；手动搜索不再要求标题匹配
                if (!bestLyrics || (!manual && bestScore < 0.9)) {
                    next();
                    return;
                }
                NSArray<LyricsLine *> *lines = ParseSyncedLyrics(bestLyrics);
                if (LyricsLinesHaveDisplayableText(lines)) {
                    Log(@"lyrics: LRCLIB search hit \"%@\" (score %.2f)", bestName, bestScore);
                    finish(lines, @"LRCLIB", bestScore);
                } else {
                    next();
                }
            }];
        } completion:^{
            finish(nil, @"LRCLIB", 0);
        }];
    };

    // 精确接口要求 artist_name 非空；网页视频通常没有歌手，直接走搜索。
    // 手动搜索时也跳过精确接口，避免又用系统标题/歌手把用户指定的查询覆盖掉
    if (!artist.length || !title.length || manual) {
        searchAll();
        return;
    }
    NSMutableArray<NSURLQueryItem *> *items = [NSMutableArray arrayWithArray:@[
        [NSURLQueryItem queryItemWithName:@"artist_name" value:artist],
        [NSURLQueryItem queryItemWithName:@"track_name" value:title],
    ]];
    if (duration > 0) {
        [items addObject:[NSURLQueryItem queryItemWithName:@"duration"
                                                     value:[NSString stringWithFormat:@"%ld", (long)lround(duration)]]];
    }
    NSURL *url = LyricsURL(@"lrclib.net", @"/api/get", items);
    if (!url) {
        searchAll();
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 12;
    [request setValue:LyricsUserAgent() forHTTPHeaderField:@"User-Agent"];
    [self lyricsJSONRequest:request generation:generation completion:^(id json, NSInteger status, BOOL networkFailed) {
        if (generation != self.lyricsGeneration) return;
        if (networkFailed) state.hadNetworkError = YES;
        if (status == 200 && [json isKindOfClass:[NSDictionary class]]) {
            NSDictionary *dict = json;
            NSString *synced = dict[@"syncedLyrics"];
            id instrumental = dict[@"instrumental"];
            BOOL isInstrumental = [instrumental isKindOfClass:[NSNumber class]] && [instrumental boolValue];
            if ([synced isKindOfClass:[NSString class]] && synced.length && !isInstrumental) {
                NSArray<LyricsLine *> *lines = ParseSyncedLyrics(synced);
                NSString *hitTitle = [dict[@"trackName"] isKindOfClass:[NSString class]] ? dict[@"trackName"] : title;
                NSString *hitArtist = [dict[@"artistName"] isKindOfClass:[NSString class]] ? dict[@"artistName"] : artist;
                double candidateDuration = [dict[@"duration"] isKindOfClass:[NSNumber class]]
                    ? [dict[@"duration"] doubleValue] : duration;
                double hitScore = LyricsMatchScore(hitTitle, hitArtist, candidateDuration,
                                                   variants, artist, duration);
                if (LyricsLinesHaveDisplayableText(lines) && (manual || hitScore >= 0.9)) {
                    Log(@"lyrics: LRCLIB get hit \"%@\" (score %.2f)", hitTitle ?: title, hitScore);
                    finish(lines, @"LRCLIB", hitScore);
                    return;
                }
            }
        }
        searchAll();
    }];
}

// 网易云：搜索歌曲后取 LRC 歌词；接口和 LyricsX 用的是同一套公开接口
- (void)neteaseLookupTitle:(NSString *)title
                    artist:(NSString *)artist
                  duration:(double)duration
                  variants:(NSArray<NSString *> *)variants
                  rawTitle:(NSString *)rawTitle
               manualQuery:(NSString *)manualQuery
                generation:(NSUInteger)generation
                completion:(void (^)(NSArray<LyricsLine *> *, NSString *source, double score, BOOL networkFailed))completion {
    LyricsLookupState *state = [[LyricsLookupState alloc] init];
    BOOL manual = manualQuery.length > 0;
    __block BOOL finishCalled = NO;
    void (^finish)(NSArray *, NSString *, double) = ^(NSArray<LyricsLine *> *lines, NSString *source, double score) {
        BOOL netFailed = state.hadNetworkError;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (finishCalled) return;
            finishCalled = YES;
            completion(lines, source, score, netFailed);
        });
    };

    [self tryLyricsQueries:[self lyricsSearchQueriesForArtist:artist title:rawTitle manualQuery:manualQuery]
                     index:0
                generation:generation
                   attempt:^(NSString *query, void (^next)(void)) {
        NSURL *url = [NSURL URLWithString:@"https://music.163.com/api/search/get/web"];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 12;
        [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
        [request setValue:@"https://music.163.com/" forHTTPHeaderField:@"Referer"];
        [request setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)"
       forHTTPHeaderField:@"User-Agent"];
        NSString *body = [NSString stringWithFormat:@"s=%@&type=1&offset=0&total=true&limit=10",
                          LyricsFormEscape(query)];
        request.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];

        [self lyricsJSONRequest:request generation:generation completion:^(id json, NSInteger status, BOOL networkFailed) {
            (void)status;
            if (generation != self.lyricsGeneration) return;
            if (networkFailed) state.hadNetworkError = YES;
            NSArray *songs = nil;
            if ([json isKindOfClass:[NSDictionary class]]) {
                id result = json[@"result"];
                if ([result isKindOfClass:[NSDictionary class]]) {
                    id list = result[@"songs"];
                    if ([list isKindOfClass:[NSArray class]]) songs = list;
                }
            }
            if (!songs.count) {
                next();
                return;
            }

            double bestScore = 0;
            NSNumber *bestID = nil;
            NSString *bestName = nil;
            for (id item in songs) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *song = item;
                id songID = song[@"id"];
                NSString *name = song[@"name"];
                if (![songID isKindOfClass:[NSNumber class]] || ![name isKindOfClass:[NSString class]]) continue;
                NSMutableArray<NSString *> *artistNames = [NSMutableArray array];
                id artists = song[@"artists"];
                if ([artists isKindOfClass:[NSArray class]]) {
                    for (id entry in artists) {
                        if ([entry isKindOfClass:[NSDictionary class]] &&
                            [entry[@"name"] isKindOfClass:[NSString class]]) {
                            [artistNames addObject:entry[@"name"]];
                        }
                    }
                }
                id durationValue = song[@"duration"];
                double candidateDuration =
                    ([durationValue isKindOfClass:[NSNumber class]] ? [durationValue doubleValue] : 0) / 1000.0;
                NSString *candidateArtist = [artistNames componentsJoinedByString:@"/"];
                double score = manual
                    ? LyricsManualMatchScore(candidateArtist, candidateDuration, artist, duration)
                    : LyricsMatchScore(name, candidateArtist, candidateDuration, variants, artist, duration);
                if (score > bestScore) {
                    bestScore = score;
                    bestID = songID;
                    bestName = name;
                }
            }
            if (!bestID || (!manual && bestScore < 0.9)) {
                next();
                return;
            }
            // 换曲后别再为旧视频请求歌词详情
            if (generation != self.lyricsGeneration) return;

            NSURLComponents *components = [[NSURLComponents alloc] init];
            components.scheme = @"https";
            components.host = @"music.163.com";
            components.path = @"/api/song/lyric";
            components.queryItems = @[
                [NSURLQueryItem queryItemWithName:@"id" value:bestID.stringValue],
                [NSURLQueryItem queryItemWithName:@"lv" value:@"-1"],
                [NSURLQueryItem queryItemWithName:@"kv" value:@"-1"],
                [NSURLQueryItem queryItemWithName:@"tv" value:@"-1"],
                [NSURLQueryItem queryItemWithName:@"rv" value:@"-1"],
                [NSURLQueryItem queryItemWithName:@"yv" value:@"-1"],
            ];
            NSMutableURLRequest *lyricRequest = [NSMutableURLRequest requestWithURL:components.URL];
            lyricRequest.timeoutInterval = 12;
            [lyricRequest setValue:@"https://music.163.com/" forHTTPHeaderField:@"Referer"];
            [lyricRequest setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)"
           forHTTPHeaderField:@"User-Agent"];
            [self lyricsJSONRequest:lyricRequest generation:generation completion:^(id lyricJSON, NSInteger lyricStatus, BOOL networkFailed) {
                (void)lyricStatus;
                if (generation != self.lyricsGeneration) return;
                if (networkFailed) state.hadNetworkError = YES;
                NSString *yrc = nil;
                NSString *klyric = nil;
                NSString *lrc = nil;
                if ([lyricJSON isKindOfClass:[NSDictionary class]]) {
                    id yrcDict = lyricJSON[@"yrc"];
                    if ([yrcDict isKindOfClass:[NSDictionary class]] &&
                        [yrcDict[@"lyric"] isKindOfClass:[NSString class]]) {
                        yrc = yrcDict[@"lyric"];
                    }
                    id kDict = lyricJSON[@"klyric"];
                    if ([kDict isKindOfClass:[NSDictionary class]] &&
                        [kDict[@"lyric"] isKindOfClass:[NSString class]]) {
                        klyric = kDict[@"lyric"];
                    }
                    id lrcDict = lyricJSON[@"lrc"];
                    if ([lrcDict isKindOfClass:[NSDictionary class]] &&
                        [lrcDict[@"lyric"] isKindOfClass:[NSString class]]) {
                        lrc = lrcDict[@"lyric"];
                    }
                }
                NSArray<LyricsLine *> *lines = ParseNetEaseYRC(yrc);
                NSString *format = @"YRC";
                if (!LyricsLinesHaveDisplayableText(lines)) {
                    lines = ParseNetEaseKLYRIC(klyric);
                    format = @"KLYRIC";
                }
                if (!LyricsLinesHaveDisplayableText(lines)) {
                    lines = ParseSyncedLyrics(lrc);
                    format = @"LRC";
                }
                if (LyricsLinesHaveDisplayableText(lines)) {
                    Log(@"lyrics: NetEase hit \"%@\" (score %.2f, %@)", bestName, bestScore, format);
                    finish(lines, @"NetEase", bestScore);
                } else {
                    next();
                }
            }];
        }];
    } completion:^{
        finish(nil, @"NetEase", 0);
    }];
}

// QQ 音乐：搜索拿 songmid，再取 LRC；和网易云一样走公开接口
- (void)qqLookupTitle:(NSString *)title
               artist:(NSString *)artist
             duration:(double)duration
             variants:(NSArray<NSString *> *)variants
             rawTitle:(NSString *)rawTitle
          manualQuery:(NSString *)manualQuery
           generation:(NSUInteger)generation
           completion:(void (^)(NSArray<LyricsLine *> *, NSString *source, double score, BOOL networkFailed))completion {
    LyricsLookupState *state = [[LyricsLookupState alloc] init];
    BOOL manual = manualQuery.length > 0;
    __block BOOL finishCalled = NO;
    void (^finish)(NSArray *, NSString *, double) = ^(NSArray<LyricsLine *> *lines, NSString *source, double score) {
        BOOL netFailed = state.hadNetworkError;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (finishCalled) return;
            finishCalled = YES;
            completion(lines, source, score, netFailed);
        });
    };

    [self tryLyricsQueries:[self lyricsSearchQueriesForArtist:artist title:rawTitle manualQuery:manualQuery]
                     index:0
                generation:generation
                   attempt:^(NSString *query, void (^next)(void)) {
        NSURL *url = LyricsURL(@"c.y.qq.com", @"/soso/fcgi-bin/client_search_cp", @[
            [NSURLQueryItem queryItemWithName:@"format" value:@"json"],
            [NSURLQueryItem queryItemWithName:@"n" value:@"10"],
            [NSURLQueryItem queryItemWithName:@"p" value:@"1"],
            [NSURLQueryItem queryItemWithName:@"w" value:query],
        ]);
        if (!url) {
            finish(nil, @"QQ Music", 0);
            return;
        }
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        request.timeoutInterval = 12;
        [request setValue:@"https://y.qq.com/" forHTTPHeaderField:@"Referer"];
        [request setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)"
       forHTTPHeaderField:@"User-Agent"];
        [self lyricsJSONRequest:request generation:generation completion:^(id json, NSInteger status, BOOL networkFailed) {
            (void)status;
            if (generation != self.lyricsGeneration) return;
            if (networkFailed) state.hadNetworkError = YES;
            NSArray *songs = nil;
            if ([json isKindOfClass:[NSDictionary class]]) {
                id data = json[@"data"];
                if ([data isKindOfClass:[NSDictionary class]]) {
                    id song = data[@"song"];
                    if ([song isKindOfClass:[NSDictionary class]]) {
                        id list = song[@"list"];
                        if ([list isKindOfClass:[NSArray class]]) songs = list;
                    }
                }
            }
            if (!songs.count) {
                next();
                return;
            }

            double bestScore = 0;
            NSString *bestMID = nil;
            NSString *bestSongID = nil;
            NSString *bestName = nil;
            for (id item in songs) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *song = item;
                NSString *mid = song[@"songmid"];
                NSString *name = song[@"songname"];
                if (![mid isKindOfClass:[NSString class]] || !mid.length) continue;
                if (![name isKindOfClass:[NSString class]]) continue;
                id songIDValue = song[@"songid"];
                NSString *songID = nil;
                if ([songIDValue isKindOfClass:[NSNumber class]]) {
                    songID = [songIDValue stringValue];
                } else if ([songIDValue isKindOfClass:[NSString class]]) {
                    songID = songIDValue;
                }
                NSMutableArray<NSString *> *artistNames = [NSMutableArray array];
                id singers = song[@"singer"];
                if ([singers isKindOfClass:[NSArray class]]) {
                    for (id entry in singers) {
                        if ([entry isKindOfClass:[NSDictionary class]] &&
                            [entry[@"name"] isKindOfClass:[NSString class]]) {
                            [artistNames addObject:entry[@"name"]];
                        }
                    }
                }
                id intervalValue = song[@"interval"];
                double candidateDuration =
                    [intervalValue isKindOfClass:[NSNumber class]] ? [intervalValue doubleValue] : 0;
                NSString *candidateArtist = [artistNames componentsJoinedByString:@"/"];
                double score = manual
                    ? LyricsManualMatchScore(candidateArtist, candidateDuration, artist, duration)
                    : LyricsMatchScore(name, candidateArtist, candidateDuration, variants, artist, duration);
                if (score > bestScore) {
                    bestScore = score;
                    bestMID = mid;
                    bestSongID = songID;
                    bestName = name;
                }
            }
            if (!bestMID || (!manual && bestScore < 0.9)) {
                next();
                return;
            }
            // 换曲后别再为旧视频请求歌词详情
            if (generation != self.lyricsGeneration) return;

            void (^fetchLRC)(void) = ^{
                NSURL *lyricURL = LyricsURL(@"c.y.qq.com", @"/lyric/fcgi-bin/fcg_query_lyric_new.fcg", @[
                    [NSURLQueryItem queryItemWithName:@"songmid" value:bestMID],
                    [NSURLQueryItem queryItemWithName:@"format" value:@"json"],
                    [NSURLQueryItem queryItemWithName:@"nobase64" value:@"1"],
                    [NSURLQueryItem queryItemWithName:@"g_tk" value:@"5381"],
                ]);
                if (!lyricURL) {
                    next();
                    return;
                }
                NSMutableURLRequest *lyricRequest = [NSMutableURLRequest requestWithURL:lyricURL];
                lyricRequest.timeoutInterval = 12;
                [lyricRequest setValue:@"https://y.qq.com/" forHTTPHeaderField:@"Referer"];
                [lyricRequest setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)"
               forHTTPHeaderField:@"User-Agent"];
                [self lyricsJSONRequest:lyricRequest generation:generation completion:^(id lyricJSON, NSInteger lyricStatus, BOOL networkFailed) {
                    (void)lyricStatus;
                    if (generation != self.lyricsGeneration) return;
                    if (networkFailed) state.hadNetworkError = YES;
                    NSString *lrc = nil;
                    if ([lyricJSON isKindOfClass:[NSDictionary class]] &&
                        [lyricJSON[@"lyric"] isKindOfClass:[NSString class]]) {
                        lrc = lyricJSON[@"lyric"];
                    }
                    NSArray<LyricsLine *> *lines = ParseSyncedLyrics(lrc);
                    if (LyricsLinesHaveDisplayableText(lines)) {
                        Log(@"lyrics: QQ Music hit \"%@\" (score %.2f, LRC)", bestName, bestScore);
                        finish(lines, @"QQ Music", bestScore);
                    } else {
                        next();
                    }
                }];
            };

            // 先试 QRC：带逐词时间和行时长；失败再退回普通 LRC
            NSString *songID = bestSongID.length ? bestSongID : @"0";
            NSDictionary *payload = @{
                @"comm": @{@"ct": @11, @"cv": @"1003006", @"v": @"1003006"},
                @"req": @{
                    @"module": @"music.musichallSong.PlayLyricInfo",
                    @"method": @"GetPlayLyricInfo",
                    @"param": @{
                        @"songMid": bestMID,
                        @"songID": @([songID longLongValue]),
                        @"trans": @1,
                        @"roma": @1,
                        @"qrc": @1,
                        @"type": @0,
                    },
                },
            };
            NSData *payloadData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
            NSMutableURLRequest *qrcRequest = [NSMutableURLRequest requestWithURL:
                [NSURL URLWithString:@"https://u.y.qq.com/cgi-bin/musicu.fcg"]];
            qrcRequest.HTTPMethod = @"POST";
            qrcRequest.timeoutInterval = 12;
            qrcRequest.HTTPBody = payloadData;
            [qrcRequest setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
            [qrcRequest setValue:@"https://y.qq.com/" forHTTPHeaderField:@"Referer"];
            [qrcRequest setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)"
           forHTTPHeaderField:@"User-Agent"];
            [self lyricsJSONRequest:qrcRequest generation:generation completion:^(id qrcJSON, NSInteger qrcStatus, BOOL networkFailed) {
                (void)qrcStatus;
                if (generation != self.lyricsGeneration) return;
                if (networkFailed) state.hadNetworkError = YES;
                NSString *hex = nil;
                if ([qrcJSON isKindOfClass:[NSDictionary class]]) {
                    id req = qrcJSON[@"req"];
                    if ([req isKindOfClass:[NSDictionary class]]) {
                        id data = req[@"data"];
                        if ([data isKindOfClass:[NSDictionary class]] &&
                            [data[@"lyric"] isKindOfClass:[NSString class]]) {
                            hex = data[@"lyric"];
                        }
                    }
                }
                NSArray<LyricsLine *> *lines = nil;
                if (hex.length) {
                    NSString *decrypted = LyricsQRCContentFromEncryptedHex(hex);
                    if (decrypted.length) {
                        lines = ParseQQQRCContent(LyricsQRCContentFromXML(decrypted));
                    }
                }
                if (lines.count && LyricsLinesHaveDisplayableText(lines)) {
                    Log(@"lyrics: QQ Music QRC hit \"%@\" (score %.2f)", bestName, bestScore);
                    finish(lines, @"QQ Music", bestScore);
                } else {
                    Log(@"lyrics: QQ Music QRC unavailable for \"%@\", falling back to LRC", bestName);
                    fetchLRC();
                }
            }];
        }];
    } completion:^{
        finish(nil, @"QQ Music", 0);
    }];
}

// 酷狗音乐：先搜歌曲拿 FileHash / AlbumID，再查歌词候选，最后下载 base64 编码的 LRC
- (void)kugouLookupTitle:(NSString *)title
                  artist:(NSString *)artist
                duration:(double)duration
                variants:(NSArray<NSString *> *)variants
                rawTitle:(NSString *)rawTitle
             manualQuery:(NSString *)manualQuery
              generation:(NSUInteger)generation
              completion:(void (^)(NSArray<LyricsLine *> *, NSString *source, double score, BOOL networkFailed))completion {
    LyricsLookupState *state = [[LyricsLookupState alloc] init];
    BOOL manual = manualQuery.length > 0;
    __block BOOL finishCalled = NO;
    void (^finish)(NSArray *, NSString *, double) = ^(NSArray<LyricsLine *> *lines, NSString *source, double score) {
        BOOL netFailed = state.hadNetworkError;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (finishCalled) return;
            finishCalled = YES;
            completion(lines, source, score, netFailed);
        });
    };

    [self tryLyricsQueries:[self lyricsSearchQueriesForArtist:artist title:rawTitle manualQuery:manualQuery]
                     index:0
                generation:generation
                   attempt:^(NSString *query, void (^next)(void)) {
        NSURL *url = LyricsURL(@"songsearch.kugou.com", @"/song_search_v2", @[
            [NSURLQueryItem queryItemWithName:@"keyword" value:query],
            [NSURLQueryItem queryItemWithName:@"page" value:@"1"],
            [NSURLQueryItem queryItemWithName:@"pagesize" value:@"10"],
            [NSURLQueryItem queryItemWithName:@"platform" value:@"WebFilter"],
            [NSURLQueryItem queryItemWithName:@"userid" value:@"-1"],
            [NSURLQueryItem queryItemWithName:@"filter" value:@"2"],
            [NSURLQueryItem queryItemWithName:@"iscorrection" value:@"1"],
            [NSURLQueryItem queryItemWithName:@"privilege_filter" value:@"0"],
        ]);
        if (!url) {
            next();
            return;
        }
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        request.timeoutInterval = 12;
        [request setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)"
       forHTTPHeaderField:@"User-Agent"];
        [request setValue:@"https://www.kugou.com/" forHTTPHeaderField:@"Referer"];
        [self lyricsJSONRequest:request generation:generation completion:^(id json, NSInteger status, BOOL networkFailed) {
            (void)status;
            if (generation != self.lyricsGeneration) return;
            if (networkFailed) state.hadNetworkError = YES;
            NSArray *songs = nil;
            if ([json isKindOfClass:[NSDictionary class]]) {
                id data = json[@"data"];
                if ([data isKindOfClass:[NSDictionary class]] &&
                    [data[@"lists"] isKindOfClass:[NSArray class]]) {
                    songs = data[@"lists"];
                }
            }
            if (!songs.count) {
                next();
                return;
            }

            double bestScore = 0;
            NSDictionary *bestSong = nil;
            NSString *bestName = nil;
            for (id item in songs) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *song = item;
                NSString *hash = song[@"FileHash"];
                NSString *name = song[@"SongName"];
                NSString *singer = song[@"SingerName"];
                if (![hash isKindOfClass:[NSString class]] || !hash.length) continue;
                if (![name isKindOfClass:[NSString class]]) continue;
                if (![singer isKindOfClass:[NSString class]]) singer = nil;
                id durationValue = song[@"Duration"];
                double candidateDuration = [durationValue isKindOfClass:[NSNumber class]]
                    ? [durationValue doubleValue] : 0;
                double score = manual
                    ? LyricsManualMatchScore(singer, candidateDuration, artist, duration)
                    : LyricsMatchScore(name, singer, candidateDuration, variants, artist, duration);
                if (score > bestScore) {
                    bestScore = score;
                    bestSong = song;
                    bestName = name;
                }
            }
            // 0.9：宁可没有歌词，也不显示对不上的内容；手动搜索不再要求标题匹配
            if (!bestSong || (!manual && bestScore < 0.9)) {
                next();
                return;
            }
            // 换曲后别再为旧视频请求歌词详情
            if (generation != self.lyricsGeneration) return;

            NSString *albumID = [bestSong[@"AlbumID"] isKindOfClass:[NSString class]] ? bestSong[@"AlbumID"] : @"";
            id songDuration = bestSong[@"Duration"];
            double seconds = [songDuration isKindOfClass:[NSNumber class]] ? [songDuration doubleValue] : duration;
            [self kugouLyricsForHash:bestSong[@"FileHash"]
                             albumID:albumID
                            duration:seconds
                               title:bestName
                              artist:artist
                            variants:variants
                              manual:manual
                              state:state
                          generation:generation
                              finish:finish
                                next:next];
        }];
    } completion:^{
        finish(nil, @"Kugou Music", 0);
    }];
}

// 用 FileHash 查歌词候选：优先标题/歌手匹配且时长接近的条目，再下载 LRC
- (void)kugouLyricsForHash:(NSString *)hash
                   albumID:(NSString *)albumID
                  duration:(double)songDuration
                     title:(NSString *)title
                    artist:(NSString *)artist
                  variants:(NSArray<NSString *> *)variants
                    manual:(BOOL)manual
                     state:(LyricsLookupState *)state
                generation:(NSUInteger)generation
                    finish:(void (^)(NSArray<LyricsLine *> *, NSString *, double))finish
                      next:(void (^)(void))next {
    NSMutableArray<NSURLQueryItem *> *items = [NSMutableArray arrayWithArray:@[
        [NSURLQueryItem queryItemWithName:@"ver" value:@"1"],
        [NSURLQueryItem queryItemWithName:@"man" value:@"yes"],
        [NSURLQueryItem queryItemWithName:@"client" value:@"mobi"],
        [NSURLQueryItem queryItemWithName:@"keyword" value:@""],
        [NSURLQueryItem queryItemWithName:@"hash" value:hash ?: @""],
        [NSURLQueryItem queryItemWithName:@"album_id" value:albumID ?: @""],
    ]];
    if (songDuration > 0) {
        [items addObject:[NSURLQueryItem queryItemWithName:@"duration"
                                                     value:[NSString stringWithFormat:@"%ld", (long)lround(songDuration)]]];
    }
    NSURL *url = LyricsURL(@"krcs.kugou.com", @"/search", items);
    if (!url) {
        next();
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 12;
    [request setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)"
   forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"https://www.kugou.com/" forHTTPHeaderField:@"Referer"];
    [self lyricsJSONRequest:request generation:generation completion:^(id json, NSInteger status, BOOL networkFailed) {
        (void)status;
        if (generation != self.lyricsGeneration) return;
        if (networkFailed) state.hadNetworkError = YES;
        NSArray *candidates = nil;
        if ([json isKindOfClass:[NSDictionary class]] &&
            [json[@"candidates"] isKindOfClass:[NSArray class]]) {
            candidates = json[@"candidates"];
        }
        if (!candidates.count) {
            next();
            return;
        }

        double wantedDuration = songDuration > 0 ? songDuration : 0;
        double bestScore = 0;
        NSString *bestID = nil;
        NSString *bestAccesskey = nil;
        for (id item in candidates) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *candidate = item;
            NSString *identifier = candidate[@"id"];
            NSString *accesskey = candidate[@"accesskey"];
            if (![identifier isKindOfClass:[NSString class]] || !identifier.length) continue;
            if (![accesskey isKindOfClass:[NSString class]] || !accesskey.length) continue;
            NSString *songName = candidate[@"song"];
            NSString *singer = candidate[@"singer"];
            if (![songName isKindOfClass:[NSString class]]) songName = title;
            if (![singer isKindOfClass:[NSString class]]) singer = nil;
            id durationValue = candidate[@"duration"];
            double candidateDuration =
                ([durationValue isKindOfClass:[NSNumber class]] ? [durationValue doubleValue] : 0) / 1000.0;
            double score = manual
                ? LyricsManualMatchScore(singer, candidateDuration, artist, wantedDuration)
                : LyricsMatchScore(songName, singer, candidateDuration, variants, artist, wantedDuration);
            if (score > bestScore) {
                bestScore = score;
                bestID = identifier;
                bestAccesskey = accesskey;
            }
        }
        if (!bestID || (!manual && bestScore < 0.9)) {
            next();
            return;
        }
        // 换曲后别再为旧视频请求歌词详情
        if (generation != self.lyricsGeneration) return;

        NSURL *lyricURL = LyricsURL(@"lyrics.kugou.com", @"/download", @[
            [NSURLQueryItem queryItemWithName:@"ver" value:@"1"],
            [NSURLQueryItem queryItemWithName:@"client" value:@"pc"],
            [NSURLQueryItem queryItemWithName:@"id" value:bestID],
            [NSURLQueryItem queryItemWithName:@"accesskey" value:bestAccesskey],
            [NSURLQueryItem queryItemWithName:@"fmt" value:@"krc"],
            [NSURLQueryItem queryItemWithName:@"charset" value:@"utf8"],
        ]);
        if (!lyricURL) {
            next();
            return;
        }
        NSMutableURLRequest *lyricRequest = [NSMutableURLRequest requestWithURL:lyricURL];
        lyricRequest.timeoutInterval = 12;
        [lyricRequest setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)"
       forHTTPHeaderField:@"User-Agent"];
        [lyricRequest setValue:@"https://www.kugou.com/" forHTTPHeaderField:@"Referer"];
        void (^fetchLRC)(void) = ^{
            NSURL *lrcURL = LyricsURL(@"lyrics.kugou.com", @"/download", @[
                [NSURLQueryItem queryItemWithName:@"ver" value:@"1"],
                [NSURLQueryItem queryItemWithName:@"client" value:@"pc"],
                [NSURLQueryItem queryItemWithName:@"id" value:bestID],
                [NSURLQueryItem queryItemWithName:@"accesskey" value:bestAccesskey],
                [NSURLQueryItem queryItemWithName:@"fmt" value:@"lrc"],
                [NSURLQueryItem queryItemWithName:@"charset" value:@"utf8"],
            ]);
            if (!lrcURL) {
                next();
                return;
            }
            NSMutableURLRequest *lrcRequest = [NSMutableURLRequest requestWithURL:lrcURL];
            lrcRequest.timeoutInterval = 12;
            [lrcRequest setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)"
           forHTTPHeaderField:@"User-Agent"];
            [lrcRequest setValue:@"https://www.kugou.com/" forHTTPHeaderField:@"Referer"];
            [self lyricsJSONRequest:lrcRequest generation:generation completion:^(id lyricJSON, NSInteger lyricStatus, BOOL networkFailed) {
                (void)lyricStatus;
                if (generation != self.lyricsGeneration) return;
                if (networkFailed) state.hadNetworkError = YES;
                NSString *content = nil;
                if ([lyricJSON isKindOfClass:[NSDictionary class]] &&
                    [lyricJSON[@"content"] isKindOfClass:[NSString class]]) {
                    content = lyricJSON[@"content"];
                }
                NSData *decoded = content.length
                    ? [[NSData alloc] initWithBase64EncodedString:content
                                                          options:NSDataBase64DecodingIgnoreUnknownCharacters]
                    : nil;
                NSString *lrc = decoded.length
                    ? [[NSString alloc] initWithData:decoded encoding:NSUTF8StringEncoding]
                    : nil;
                if (!lrc.length && decoded.length) {
                    NSStringEncoding encoding =
                        CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
                    lrc = [[NSString alloc] initWithData:decoded encoding:encoding];
                }
                NSArray<LyricsLine *> *lines = ParseSyncedLyrics(lrc);
                if (lines.count && LyricsLinesHaveDisplayableText(lines)) {
                    Log(@"lyrics: Kugou Music hit \"%@\" (score %.2f, LRC)", title, bestScore);
                    finish(lines, @"Kugou Music", bestScore);
                } else {
                    next();
                }
            }];
        };

        [self lyricsJSONRequest:lyricRequest generation:generation completion:^(id lyricJSON, NSInteger lyricStatus, BOOL networkFailed) {
            (void)lyricStatus;
            if (generation != self.lyricsGeneration) return;
            if (networkFailed) state.hadNetworkError = YES;
            NSString *content = nil;
            if ([lyricJSON isKindOfClass:[NSDictionary class]] &&
                [lyricJSON[@"content"] isKindOfClass:[NSString class]]) {
                content = lyricJSON[@"content"];
            }
            NSData *decoded = content.length
                ? [[NSData alloc] initWithBase64EncodedString:content
                                                      options:NSDataBase64DecodingIgnoreUnknownCharacters]
                : nil;
            NSString *krc = LyricsKRCContentFromData(decoded);
            NSArray<LyricsLine *> *lines = ParseKugouKRCContent(krc);
            if (lines.count && LyricsLinesHaveDisplayableText(lines)) {
                Log(@"lyrics: Kugou Music KRC hit \"%@\" (score %.2f)", title, bestScore);
                finish(lines, @"Kugou Music", bestScore);
                return;
            }
            // 接口在无 KRC 时可能直接回普通 LRC
            NSString *lrc = decoded.length
                ? [[NSString alloc] initWithData:decoded encoding:NSUTF8StringEncoding]
                : nil;
            if (!lrc.length && decoded.length) {
                NSStringEncoding encoding =
                    CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
                lrc = [[NSString alloc] initWithData:decoded encoding:encoding];
            }
            lines = ParseSyncedLyrics(lrc);
            if (lines.count && LyricsLinesHaveDisplayableText(lines)) {
                Log(@"lyrics: Kugou Music hit \"%@\" (score %.2f, LRC)", title, bestScore);
                finish(lines, @"Kugou Music", bestScore);
            } else {
                fetchLRC();
            }
        }];
    }];
}

#pragma mark - Actions

- (void)togglePlayPause:(id)sender {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    // 触控栏播放键双击：跳到系统「正在播放」对应的页面/应用。
    // 单击照常播放/暂停；双击期间的状态在最后用显式 Play/Pause 还原
    BOOL doubleTap = NO;
    if (sender == self.playButton) {
        if (now - self.lastPlayTapAt > 0.4) {
            self.playTapCount = 0;
            self.playTapInitialPlaying = self.playing;
        }
        self.playTapCount += 1;
        self.lastPlayTapAt = now;
        if (self.playTapCount >= 2) {
            self.playTapCount = 0;
            doubleTap = YES;
        }
    }
    // 以当前插值位置为准重新锚定，避免暂停瞬间歌词进度跳到旧轮询点
    self.position = [self interpolatedPosition];
    self.positionAnchorAt = now;
    // 保留验证可用的 Toggle 命令与乐观状态路径
    SendMediaCommand(2, nil);
    self.playing = !self.playing;
    self.pagePlaying = self.playing;
    self.pagePlayingUpdatedAt = now;
    self.pendingPagePauseAt = 0;
    self.lastPlaying = self.playing;
    self.lastPlayToggleAt = now;
    self.pausedProbeInterval = 5.0;
    self.pageSyncInterval = 2.0;
    [self updatePlayButtonState];
    [self updateLyricsDisplay];
    [self refreshFastTimer];
    if (self.popover.isShown) {
        [self updatePopover];
    }
    if (doubleTap) {
        // 双击产生的两次 toggle 可能被系统合并，显式恢复到双击前的状态再跳转
        BOOL initial = self.playTapInitialPlaying;
        int restore = initial ? 0 : 1;
        SendMediaCommand(restore, nil);
        self.playing = initial;
        self.pagePlaying = initial;
        self.pagePlayingUpdatedAt = now;
        self.pendingPagePauseAt = 0;
        self.lastPlaying = initial;
        self.lastPlayToggleAt = now;
        [self updatePlayButtonState];
        [self updateLyricsDisplay];
        [self refreshFastTimer];
        NSTimeInterval toggleMark = self.lastPlayToggleAt;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (self.lastPlayToggleAt != toggleMark) return;
            SendMediaCommand(restore, nil);
        });
        Log(@"double play tap; restore %@ and jump", initial ? @"playing" : @"paused");
        [self jumpToNowPlaying:sender];
    } else {
        // 0.5s 后补查一次系统真实状态：若 Toggle 被吞掉（无状态通知），不必等到 4s 轮询才纠正
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (self.screenAsleep || self.terminating) return;
            [self poll];
        });
    }
}

- (void)skip10:(NSButton *)sender {
    // 按插值后的实时位置计算，避免使用上次轮询的旧位置导致跳转偏差
    double target = [self interpolatedPosition] + sender.tag * 10.0;
    if (target < 0) target = 0;
    if (target > self.duration) target = self.duration;
    [self seekTo:target];
}

- (void)seekTo:(double)target {
    // 直播等没有时长的媒体不能快进快退，避免跳到 0
    if (self.duration <= 0) return;
    target = MAX(0, MIN(target, self.duration));

    // 保持原版页面 seek 路径（当前标签 PickerJS + 0.5s MR 兜底），速度、目标标签和手感不变；
    // 仅增加代次与原子互斥：已超时兜底或已被新 seek 取代的排队脚本不再执行 v.currentTime= 回跳进度
    BOOL tryPageSeek = [self browserMediaSource] && [self pageControlBundleID].length > 0;
    if (tryPageSeek) {
        self.seekRequestGeneration += 1;
        NSUInteger seekGeneration = self.seekRequestGeneration;
        NSString *action = [NSString stringWithFormat:@"v.currentTime=%g;", target];
        __block _Atomic BOOL handled = NO;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (seekGeneration != self.seekRequestGeneration) return;
            if (!atomic_exchange(&handled, YES)) {
                SendMediaCommand(24, @{ PlaybackPositionOptionKey(): @(target) });
            }
        });
        [self runBrowserJS:PickerJS(action)
                   allTabs:NO
             userInitiated:NO
             shouldExecute:^BOOL {
                 return !atomic_load(&handled) && seekGeneration == self.seekRequestGeneration;
             }
                completion:^(NSString *result) {
            if (seekGeneration != self.seekRequestGeneration) return;
            if (atomic_exchange(&handled, YES)) return;
            if (!result.length || [result isEqualToString:@"none"]) {
                NSString *key = PlaybackPositionOptionKey();
                SendMediaCommand(24, @{ key: @(target) });
            }
        }];
    } else {
        NSString *key = PlaybackPositionOptionKey();
        SendMediaCommand(24, @{ key: @(target) });
    }

    self.position = target;
    self.seekTarget = target;
    self.lastSeekAt = [NSDate timeIntervalSinceReferenceDate];
    self.awaitingSeekClockCatchup = YES;
    self.seekClockCatchupSamples = 0;
    self.hasPendingBackwardPosition = NO;
    self.seekRequestedAt = [NSDate date];
    self.positionAnchorAt = self.lastSeekAt;
    // seek 后旧偏差作废，重新密集校准几次再退避
    self.musicClockStableSamples = 0;
    [self updateLyricsDisplay];
    if (self.popover.isShown) {
        [self updatePopover];
    }
}

- (void)cycleSpeed:(id)sender {
    // 用户主动改了倍速：后台反读恢复到最积极的频率
    self.pageSyncInterval = 2.0;
    // 全标签页模式先跳过暂停的视频，只改正在播放的那个；都没有播放时再回退当前标签
    [self runBrowserJS:PickerJS(SpeedCycleAction(YES)) allTabs:YES userInitiated:YES completion:^(NSString *result) {
        Log(@"cycleSpeed -> %@", result ?: @"(nil)");
        // result == nil 说明 AppleScript 已报错并走了 handleBrowserJSError（含权限弹窗）；
        // 全标签内层 try 会吞掉权限/JS 开关错误返回 "none"：回退到不吞错的当前标签脚本让错误显形并触发提示
        if (!result.length) return;
        if ([result isEqualToString:@"none"]) {
            [self runBrowserJS:PickerJS(SpeedCycleAction(NO)) allTabs:NO userInitiated:YES completion:^(NSString *frontResult) {
                Log(@"cycleSpeed front fallback -> %@", frontResult ?: @"(nil)");
                if (frontResult.length && ![frontResult isEqualToString:@"none"]) {
                    [self updateRateFromResult:frontResult];
                }
            }];
            return;
        }

        NSArray<NSString *> *parts = [result componentsSeparatedByString:@"|"];
        BOOL paused = parts.count >= 2 && [parts[1] isEqualToString:@"paused"];
        if (!paused) {
            [self updateRateFromResult:result];
            return;
        }

        [self runBrowserJS:PickerJS(SpeedCycleAction(NO)) allTabs:NO userInitiated:YES completion:^(NSString *forced) {
            Log(@"cycleSpeed paused fallback -> %@", forced ?: @"(nil)");
            [self updateRateFromResult:forced];
        }];
    }];
}

- (void)setSpeedPreset:(NSMenuItem *)item {
    double rate = item.tag / 100.0;
    if (rate <= 0) return;
    self.pageSyncInterval = 2.0;
    [self runBrowserJS:PickerJS(SpeedSetAction(rate, YES)) allTabs:YES userInitiated:YES completion:^(NSString *result) {
        Log(@"setSpeedPreset %g -> %@", rate, result ?: @"(nil)");
        if (!result.length) return;
        if ([result isEqualToString:@"none"]) {
            [self runBrowserJS:PickerJS(SpeedSetAction(rate, NO)) allTabs:NO userInitiated:YES completion:^(NSString *frontResult) {
                Log(@"setSpeedPreset front fallback -> %@", frontResult ?: @"(nil)");
                if (frontResult.length && ![frontResult isEqualToString:@"none"]) {
                    [self updateRateFromResult:frontResult];
                }
            }];
            return;
        }

        NSArray<NSString *> *parts = [result componentsSeparatedByString:@"|"];
        BOOL paused = parts.count >= 2 && [parts[1] isEqualToString:@"paused"];
        if (!paused) {
            [self updateRateFromResult:result];
            return;
        }

        [self runBrowserJS:PickerJS(SpeedSetAction(rate, NO)) allTabs:NO userInitiated:YES completion:^(NSString *forced) {
            Log(@"setSpeedPreset paused fallback -> %@", forced ?: @"(nil)");
            [self updateRateFromResult:forced];
        }];
    }];
}

- (NSString *)browserScriptSourceForJavaScript:(NSString *)js
                                       appName:(NSString *)appName
                                       dialect:(BrowserJSDialect)dialect
                                       allTabs:(BOOL)allTabs {
    NSString *escaped = [js stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];

    if (dialect == BrowserJSDialectSafari) {
        if (allTabs) {
            // 先试当前标签；没有正在播放的视频时记住第一个结果，
            // 继续找 playing 的标签，优先操作正在播放的那一个
            return [NSString stringWithFormat:
                @"set fallbackResult to \"\"\n"
                 "tell application \"%@\"\n"
                 "  with timeout of 8 seconds\n"
                 "    if (count of windows) > 0 then\n"
                 "      try\n"
                 "        with timeout of 1 second\n"
                 "          set r to (do JavaScript \"%@\" in current tab of front window)\n"
                 "        end timeout\n"
                 "        if r is not \"none\" and r is not \"\" then\n"
                 "          if r is \"media\" then return \"media\"\n          if r contains \"|playing|\" then return r\n"
                 "          set fallbackResult to r\n"
                 "        end if\n"
                 "      end try\n"
                 "    end if\n"
                 "    repeat with w in windows\n"
                 "      repeat with t in tabs of w\n"
                 "        set tabURL to \"\"\n"
                 "        try\n"
                 "          set tabURL to (URL of t)\n"
                 "        end try\n"
                 "        if tabURL starts with \"http\" or tabURL starts with \"file\" then\n"
                 "          try\n"
                 "            with timeout of 1 second\n"
                 "              set r to (do JavaScript \"%@\" in t)\n"
                 "            end timeout\n"
                 "            if r is not \"none\" and r is not \"\" then\n"
                 "              if r is \"media\" then return \"media\"\n          if r contains \"|playing|\" then return r\n"
                 "              if fallbackResult is \"\" then set fallbackResult to r\n"
                 "            end if\n"
                 "          end try\n"
                 "        end if\n"
                 "      end repeat\n"
                 "    end repeat\n"
                 "    if fallbackResult is not \"\" then return fallbackResult\n"
                 "    return \"none\"\n"
                 "  end timeout\n"
                 "end tell", appName, escaped, escaped];
        }
        return [NSString stringWithFormat:
            @"tell application \"%@\"\n"
             "  with timeout of 3 seconds\n"
             "    if (count of windows) is 0 then return \"\"\n"
             "    return do JavaScript \"%@\" in current tab of front window\n"
             "  end timeout\n"
             "end tell", appName, escaped];
    }

    if (allTabs) {
        return [NSString stringWithFormat:
            @"set fallbackResult to \"\"\n"
             "tell application \"%@\"\n"
             "  with timeout of 8 seconds\n"
             "    if (count of windows) > 0 then\n"
             "      try\n"
             "        with timeout of 1 second\n"
             "          set r to (execute active tab of front window javascript \"%@\")\n"
             "        end timeout\n"
             "        if r is not \"none\" and r is not \"\" then\n"
             "          if r is \"media\" then return \"media\"\n          if r contains \"|playing|\" then return r\n"
             "          set fallbackResult to r\n"
             "        end if\n"
             "      end try\n"
             "    end if\n"
             "    repeat with w in windows\n"
             "      repeat with t in tabs of w\n"
             "        set tabURL to \"\"\n"
             "        try\n"
             "          set tabURL to (URL of t)\n"
             "        end try\n"
             "        if tabURL starts with \"http\" or tabURL starts with \"file\" then\n"
             "          try\n"
             "            with timeout of 1 second\n"
             "              set r to (execute t javascript \"%@\")\n"
             "            end timeout\n"
             "            if r is not \"none\" and r is not \"\" then\n"
             "              if r is \"media\" then return \"media\"\n          if r contains \"|playing|\" then return r\n"
             "              if fallbackResult is \"\" then set fallbackResult to r\n"
             "            end if\n"
             "          end try\n"
             "        end if\n"
             "      end repeat\n"
             "    end repeat\n"
             "    if fallbackResult is not \"\" then return fallbackResult\n"
             "    return \"none\"\n"
             "  end timeout\n"
             "end tell", appName, escaped, escaped];
    }
    return [NSString stringWithFormat:
        @"tell application \"%@\"\n"
         "  with timeout of 3 seconds\n"
         "    if (count of windows) is 0 then return \"\"\n"
         "    set r to (execute active tab of front window javascript \"%@\")\n"
         "    return r\n"
         "  end timeout\n"
         "end tell", appName, escaped];
}

// 后台轮询用的 AppleScript 源码只有几种，缓存编译结果，
// 避免每 2 秒重新解析几 KB 脚本。浏览器脚本只在 browserJSQueue 上执行；
// Music/Spotify 的位置查询是独立源码、只在 musicClockQueue 上执行，各自串行安全。
- (NSAppleScript *)compiledScriptForSource:(NSString *)source {
    static NSCache<NSString *, NSAppleScript *> *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 8;
    });
    NSAppleScript *script = [cache objectForKey:source];
    if (!script) {
        script = [[NSAppleScript alloc] initWithSource:source];
        if (script) [cache setObject:script forKey:source];
    }
    return script;
}

- (void)runBrowserJS:(NSString *)js
             allTabs:(BOOL)allTabs
       userInitiated:(BOOL)userInitiated
          completion:(void (^)(NSString *result))completion {
    [self runBrowserJS:js allTabs:allTabs userInitiated:userInitiated shouldExecute:nil completion:completion];
}

// shouldExecute 在 browserJSQueue 上、真正 executeAndReturnError: 之前调用（只读原子状态），
// 返回 NO 时脚本不落地执行，直接回 completion(nil)；nil 表示不做执行前拦截（原有所有调用行为不变）
- (void)runBrowserJS:(NSString *)js
             allTabs:(BOOL)allTabs
       userInitiated:(BOOL)userInitiated
       shouldExecute:(BOOL (^)(void))shouldExecute
          completion:(void (^)(NSString *result))completion {
    NSString *bundleID = [self pageControlBundleID];
    NSDictionary *info = BrowserInfo(bundleID);
    if (!info) {
        if (completion) completion(nil);
        return;
    }

    NSString *appName = info[@"name"];
    BrowserJSDialect dialect = BrowserDialectFor(bundleID);
    if (dialect == BrowserJSDialectNone || [self.jsUnsupportedBrowsers containsObject:bundleID]) {
        if (userInitiated) {
            [self showPageControlAlertForBundleID:bundleID kind:PageControlProblemUnsupported];
        }
        if (completion) completion(nil);
        return;
    }
    // 浏览器没运行时不发 Apple 事件，否则 AppleScript 会把浏览器启动起来
    if (![self appIsRunningWithBundleID:bundleID]) {
        if (completion) completion(nil);
        return;
    }

    NSString *source = [self browserScriptSourceForJavaScript:js
                                                      appName:appName
                                                      dialect:dialect
                                                      allTabs:allTabs];
    if (!source.length) {
        if (completion) completion(nil);
        return;
    }

    // NSAppleScript 只能串行使用；统一放到后台队列，避免卡住主线程和轮询
    dispatch_async(self.browserJSQueue, ^{
        if (shouldExecute && !shouldExecute()) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(nil);
            });
            return;
        }
        NSAppleScript *script = [self compiledScriptForSource:source];
        NSDictionary *error = nil;
        NSAppleEventDescriptor *result = [script executeAndReturnError:&error];
        NSString *value = result.stringValue;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!result) {
                [self handleBrowserJSError:error bundleID:bundleID userInitiated:userInitiated];
                if (completion) completion(nil);
                return;
            }
            if (completion) completion(value ?: @"");
        });
    });
}

- (void)handleBrowserJSError:(NSDictionary *)error bundleID:(NSString *)bundleID userInitiated:(BOOL)userInitiated {
    NSInteger code = [error[NSAppleScriptErrorNumber] integerValue];
    NSString *message = error[NSAppleScriptErrorMessage] ?: @"";
    NSString *lower = message.lowercaseString;
    NSString *name = BrowserInfo(bundleID)[@"name"] ?: bundleID;

    // -1743：用户未授权发送 Apple 事件；-1744：需要用户同意但无法征询。
    // 文案关键词同时覆盖中文（简/繁），中文系统的报错不带英文关键字。
    BOOL automationDenied = code == -1743 || code == -1744 ||
        [lower containsString:@"not authorized"] || [lower containsString:@"not permitted"] ||
        [lower containsString:@"automation"] || [lower containsString:@"自动化"] ||
        [lower containsString:@"自動化"];
    if (automationDenied) {
        Log(@"%@ page control: Automation permission denied", name);
        if (userInitiated) {
            [self showPageControlAlertForBundleID:bundleID kind:PageControlProblemAutomation];
        }
        return;
    }

    BOOL mentionsJS = [lower containsString:@"javascript"];
    BOOL jsGate = mentionsJS && ([lower containsString:@"disabled"] || [lower containsString:@"turned off"] ||
                                 [lower containsString:@"not enabled"] || [lower containsString:@"enable"] ||
                                 [lower containsString:@"allow"] || [lower containsString:@"关闭"] ||
                                 [lower containsString:@"關閉"] || [lower containsString:@"停用"] ||
                                 [lower containsString:@"禁用"] || [lower containsString:@"未启用"] ||
                                 [lower containsString:@"未啟用"] || [lower containsString:@"没有启用"] ||
                                 [lower containsString:@"沒有啟用"] || [lower containsString:@"开启"] ||
                                 [lower containsString:@"開啟"] || [lower containsString:@"启用"] ||
                                 [lower containsString:@"啟用"] || [lower containsString:@"允许"] ||
                                 [lower containsString:@"允許"]);
    if (jsGate) {
        Log(@"%@ page control: JavaScript from Apple Events is off", name);
        if (userInitiated) {
            [self showPageControlAlertForBundleID:bundleID kind:PageControlProblemJavaScript];
        }
        return;
    }

    // 中文系统的自动化拒绝信息通常写“不允许向…发送 Apple 事件”，且不一定带 -1743
    BOOL mentionsAppleEvents = [lower containsString:@"apple 事件"] || [lower containsString:@"apple事件"];
    BOOL deniedWord = [lower containsString:@"不允许"] || [lower containsString:@"不允許"] ||
        [lower containsString:@"未允许"] || [lower containsString:@"未允許"] ||
        [lower containsString:@"未获授权"] || [lower containsString:@"未獲授權"] ||
        [lower containsString:@"拒绝"] || [lower containsString:@"拒絕"] ||
        [lower containsString:@"禁止"];
    if (mentionsAppleEvents && deniedWord) {
        Log(@"%@ page control: Automation permission denied", name);
        if (userInitiated) {
            [self showPageControlAlertForBundleID:bundleID kind:PageControlProblemAutomation];
        }
        return;
    }

    // 只有明确的“不理解 do JavaScript / execute javascript 命令”（-1708）才判定浏览器没有 JS 桥。
    // 去掉 expected（会误中 Unexpected）、can't get（关标签瞬间 -1728）、syntax error 等宽泛词，
    // 防止一次普通 DOM 报错把浏览器永久拉黑到重启
    BOOL bridgeMissing = (code == -1708 &&
        ([lower containsString:@"javascript"] || [lower containsString:@"execute"] ||
         [lower containsString:@"understand"] || [lower containsString:@"不理解"])) ||
        [lower containsString:@"doesn't understand the message"] ||
        [lower containsString:@"doesn’t understand the message"];
    if (bridgeMissing) {
        [self.jsUnsupportedBrowsers addObject:bundleID];
        Log(@"%@ has no AppleScript JS bridge; page control disabled for it", name);
        return;
    }

    Log(@"JS failed in %@ (%ld): %@", name, (long)code, message.length ? message : error);
}

- (void)showPageControlAlertForBundleID:(NSString *)bundleID kind:(PageControlProblem)kind {
    NSString *key = [NSString stringWithFormat:@"%@|%ld", bundleID, (long)kind];
    if ([self.warnedPermissionKeys containsObject:key]) return;
    [self.warnedPermissionKeys addObject:key];

    NSString *name = BrowserInfo(bundleID)[@"name"] ?: bundleID;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleInformational;
    if (kind == PageControlProblemUnsupported) {
        alert.messageText = [NSString stringWithFormat:@"Page control isn't available in %@", name];
    } else if (kind == PageControlProblemAutomation) {
        alert.messageText = [NSString stringWithFormat:@"Page control needs Automation access to %@", name];
    } else {
        alert.messageText = [NSString stringWithFormat:@"Page control needs JavaScript access in %@", name];
    }

    if (kind == PageControlProblemJavaScript) {
        if ([bundleID isEqualToString:@"com.apple.Safari"]) {
            alert.informativeText = @"Safari → Settings → Advanced: turn on “Show features for web developers”. Then in the menu bar choose Develop → Allow JavaScript from Apple Events.";
        } else {
            alert.informativeText = [NSString stringWithFormat:
                @"In %@, open View → Developer and enable “Allow JavaScript from Apple Events”, then try again.\n\n"
                 "If macOS asks whether TouchBarPlayer may control %@, click Allow.", name, name];
        }
    } else if (kind == PageControlProblemAutomation) {
        alert.informativeText = [NSString stringWithFormat:
            @"Go to System Settings → Privacy & Security → Automation and allow TouchBarPlayer to control %@.", name];
    } else {
        alert.informativeText = [NSString stringWithFormat:
            @"%@ does not offer an AppleScript JavaScript bridge. Play, pause and seeking still work through system media controls.\n\n"
             "For speed and previous/next episode, use Safari, Chrome or Edge.", name];
    }

    [alert addButtonWithTitle:@"OK"];
    [NSApp activateIgnoringOtherApps:YES];
    [alert runModal];
}

- (void)showPageControlSetup:(id)sender {
    NSString *bundleID = [self pageControlBundleID];
    if (!bundleID) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"No supported browser running";
        alert.informativeText = @"Open Safari, Chrome or Edge to control web video from the Touch Bar.";
        [alert addButtonWithTitle:@"OK"];
        [NSApp activateIgnoringOtherApps:YES];
        [alert runModal];
        return;
    }
    PageControlProblem kind = BrowserDialectFor(bundleID) == BrowserJSDialectNone
        ? PageControlProblemUnsupported
        : PageControlProblemJavaScript;
    // 用户可能刚刚在浏览器里打开了 JS 通道，清掉上次的不可用缓存重新尝试
    [self.jsUnsupportedBrowsers removeObject:bundleID];
    // 从菜单主动打开时总是显示，不受之前自动提示的去重影响
    NSString *key = [NSString stringWithFormat:@"%@|%ld", bundleID, (long)kind];
    [self.warnedPermissionKeys removeObject:key];
    [self showPageControlAlertForBundleID:bundleID kind:kind];
}

// 系统封面和网页封面共用：后台缩略图，过期结果按 generation/token 丢弃
- (void)decodeArtworkData:(NSData *)data {
    self.artworkDecodeGeneration += 1;
    NSUInteger token = self.artworkDecodeGeneration;
    NSUInteger mediaGeneration = self.artworkGeneration;
    dispatch_async(self.artworkQueue, ^{
        NSImage *image = ThumbnailImageFromData(data, 160);
        if (!image) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (token != self.artworkDecodeGeneration) return;
            if (mediaGeneration != self.artworkGeneration) return;
            self.artworkImage = image;
            if (self.popover.isShown) {
                [self updatePopover];
            }
        });
    });
}

// 系统媒体信息没带封面时，从页面取 video.poster 或 og:image 兜底
- (void)fetchArtworkIfNeeded {
    if (self.artworkImage || self.titleText.length == 0) return;
    if ([self.fetchedArtworkTitle isEqualToString:self.titleText]) return;
    // 失败后 30 秒再试，避免每次 poll 都跑 JS、反复下载
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - self.lastArtworkAttemptAt < 30.0) return;
    self.lastArtworkAttemptAt = now;

    NSString *requestedTitle = self.titleText;
    NSUInteger generation = self.artworkGeneration;
    [self runBrowserJS:ArtworkJS() allTabs:NO userInitiated:NO completion:^(NSString *url) {
        // JS 执行期间已切换视频，丢弃这次结果
        if (generation != self.artworkGeneration) return;
        if (!url.length || url.length > 2048) return;

        // JS 返回 "origin|图片地址"，origin 用来设置正确的 Referer
        NSString *origin = @"";
        NSRange pipe = [url rangeOfString:@"|"];
        if (pipe.location != NSNotFound) {
            origin = [url substringToIndex:pipe.location];
            url = [url substringFromIndex:NSMaxRange(pipe)];
        }
        if ([url hasPrefix:@"//"]) {
            url = [@"https:" stringByAppendingString:url];
        }
        if (![url hasPrefix:@"http"]) return;

        Log(@"fetch artwork: %@", url);
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
        if ([origin hasPrefix:@"http"]) {
            [request setValue:origin forHTTPHeaderField:@"Referer"];
        }
        [NetworkSession() downloadTaskWithRequest:request completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
            if (error || !location) return;
            if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
                NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
                NSInteger status = http.statusCode;
                if (status < 200 || status >= 400) return;
                NSString *contentType = [http.allHeaderFields[@"Content-Type"] lowercaseString];
                if (contentType.length && ![contentType hasPrefix:@"image/"]) return;
            }
            // 限制 5 MB，避免 og:image 指向超大原图时占用内存
            NSNumber *size = [[NSFileManager defaultManager] attributesOfItemAtPath:location.path
                                                                             error:nil][NSFileSize];
            if (size.unsignedLongLongValue > 5 * 1024 * 1024) return;
            NSData *data = [NSData dataWithContentsOfURL:location options:0 error:nil];
            if (data.length == 0) return;
            NSImage *image = ThumbnailImageFromData(data, 160);
            if (!image) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                // 下载期间已切换视频，丢弃这张过期封面
                if (generation != self.artworkGeneration) return;
                if (![self.titleText isEqualToString:requestedTitle]) return;
                // 系统在这期间给了封面，优先用系统的
                if (self.artworkImage) return;
                self.artworkImage = image;
                self.artworkFingerprint = ArtworkFingerprint(data);
                self.fetchedArtworkTitle = requestedTitle;
                if (self.popover.isShown) {
                    [self updatePopover];
                }
            });
        }];
    }];
}

// 在 Now Playing 对应的会话标签里执行 PageStateJS（按标题/系统时长归属，不读无关当前标签，不抢焦点）
- (void)runSessionPageProbeWithCompletion:(void (^)(NSString *result))completion {
    NSString *bundleID = [self pageControlBundleID];
    NSDictionary *info = BrowserInfo(bundleID);
    BrowserJSDialect dialect = BrowserDialectFor(bundleID);
    if (!info || dialect == BrowserJSDialectNone || [self.jsUnsupportedBrowsers containsObject:bundleID] ||
        ![self appIsRunningWithBundleID:bundleID]) {
        if (completion) completion(nil);
        return;
    }
    NSString *appName = info[@"name"];
    double dur = self.lastRawMRDuration > 0 ? self.lastRawMRDuration : self.duration;
    NSString *source = SessionTabScript(appName, dialect, self.titleText ?: @"", dur, PageStateJS());
    dispatch_async(self.browserJSQueue, ^{
        // 不占用 compiledScriptForSource 的小缓存（源码含动态标题与时长），与 switchEpisode 一致独立编译
        NSAppleScript *script = [[NSAppleScript alloc] initWithSource:source];
        NSDictionary *error = nil;
        NSAppleEventDescriptor *desc = [script executeAndReturnError:&error];
        NSString *value = desc.stringValue;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error || !desc) {
                if (completion) completion(nil);
                return;
            }
            if (completion) completion(value ?: @"");
        });
    });
}

// 会话页面探测与页面状态同步（仅作用于归属匹配的会话标签）
- (void)syncPageStateFromCurrentTab:(BOOL)usePagePlaying {
    if (self.pageStateSyncInFlight) return;
    self.pageStateSyncInFlight = YES;
    NSUInteger generation = self.pageGeneration;
    [self runSessionPageProbeWithCompletion:^(NSString *result) {
        self.pageStateSyncInFlight = NO;
        if (!result || [result isEqualToString:@"probe_error"]) {
            self.sessionTabClosedCount = 0;
            self.pageSyncInterval = MIN(self.pageSyncInterval * 1.5, 15.0);
            return;
        }
        if ([result isEqualToString:@"ambiguous"]) {
            // 多个无关标签都在播且无法归属：不改标题/时长/状态，也不误清
            self.sessionTabClosedCount = 0;
            return;
        }
        if (generation != self.pageGeneration) {
            self.sessionTabClosedCount = 0;
            return;
        }
        if ([result isEqualToString:@"tab_closed"]) {
            self.sessionTabClosedCount += 1;
            if (self.sessionTabClosedCount < 2) {
                // 隔 1 秒复查第二次，排除切集换源时 video 时长尚未就绪的瞬态
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (self.terminating || self.closedSessionProvenGone || !self.hasMedia) return;
                    self.lastPageSyncAt = [NSDate timeIntervalSinceReferenceDate];
                    [self syncPageStateFromCurrentTab:YES];
                });
                return;
            }
            self.sessionTabClosedCount = 0;
            self.closedSessionProvenGone = YES;
            Log(@"session tab closed: clearing stale Now Playing (\"%@\")", self.titleText ?: @"");
            self.hasMedia = NO;
            self.missCount = 3;
            self.pageGeneration += 1;
            [self clearDisplayedMediaState];
            [self refreshFastTimer];
            [self scheduleMainTimerWithInterval:[self desiredPollInterval]];
            return;
        }

        self.sessionTabClosedCount = 0;
        if (self.closedSessionProvenGone) {
            // 页面探测重新找到了会话标签（用户新开了视频）：解除抑制并立即重查系统媒体
            self.closedSessionProvenGone = NO;
            [self poll];
        }
        if (!result.length || [result isEqualToString:@"none"]) {
            if (!usePagePlaying && !self.popover.isShown) {
                self.pageSyncInterval = MIN(self.pageSyncInterval * 1.5, 10.0);
            }
            if (usePagePlaying) {
                self.pausedProbeInterval = MIN(self.pausedProbeInterval * 2.0, 30.0);
            }
            return;
        }
        self.pageMissingProbeCount = 0;
        BOOL changed = [self applyPageStateResult:result usePagePlaying:usePagePlaying];
        if (usePagePlaying) {
            self.pausedProbeInterval = changed ? 5.0 : MIN(self.pausedProbeInterval * 2.0, 30.0);
        } else if (changed) {
            self.pageSyncInterval = 2.0;
        } else if (!self.popover.isShown) {
            self.pageSyncInterval = MIN(self.pageSyncInterval * 1.5, 10.0);
        }
    }];
}

// 校验系统 Now Playing 是否是一场僵尸会话：浏览器关闭标签后可能不清理会话，
// 时间轴冻结却仍报“播放中”。这类会话在目标浏览器的所有标签页里都已经没有任何媒体。
// 只在浏览器前台、熄屏唤醒、应用/浏览器重新激活时校验，不新增后台轮询
- (void)verifyNowPlayingSessionAgainstPageForce:(BOOL)force {
    if (!self.hasMedia || self.pageStateSyncInFlight) return;
    if (![self browserMediaSource]) return;
    NSString *bundleID = [self pageControlBundleID];
    if (!bundleID.length || ![self appIsRunningWithBundleID:bundleID]) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - self.lastPageProbeAt < (force ? 1.5 : 5.0)) return;
    if (!force && ![self pageControlIsFrontmost]) return;
    self.lastPageProbeAt = now;
    self.lastPageSyncAt = now;
    // 统一走按会话归属标签的精准探测（不再用“任意标签有 video 标签就算存活”的粗判）
    [self syncPageStateFromCurrentTab:YES];
}

// 系统元数据没有标题时用页面标题兜底：当前标题为空，或当前标题本身也是页面兜底时可更新；系统标题不覆盖
- (void)adoptPageTitle:(NSString *)rawTitle {
    if (self.titleText.length && !self.titleIsPageFallback) return;
    NSString *title = [rawTitle stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!title.length) return;
    if (self.titleIsPageFallback && LyricsStringsEqual(self.titleText, title)) return;
    self.titleText = title;
    self.titleIsPageFallback = YES;
    self.artistText = nil;
    Log(@"title fallback from page: %@", title);
    [self lyricsTrackDidChangeIfNeeded];
    [self updateStatusItemAppearance];
    if (self.popover.isShown) {
        [self updatePopover];
    }
}

- (void)adoptPageTitleFromResult:(NSString *)result fieldIndex:(NSUInteger)fieldIndex {
    NSArray<NSString *> *parts = [result componentsSeparatedByString:@"|"];
    if (parts.count <= fieldIndex) return;
    NSString *title = [[parts subarrayWithRange:NSMakeRange(fieldIndex, parts.count - fieldIndex)]
                          componentsJoinedByString:@"|"];
    [self adoptPageTitle:title];
}

- (BOOL)applyPageStateResult:(NSString *)result usePagePlaying:(BOOL)usePagePlaying {
    // PageStateJS 格式：rate|playing|host|currentTime|duration|epochMs|pageTitle|partTitle
    NSArray<NSString *> *parts = [result componentsSeparatedByString:@"|"];
    if (parts.count < 8) return NO;
    NSUInteger titleEnd = parts.count - 1;
    [self applyPagePartTitle:parts.lastObject];

    if (titleEnd > 6) {
        NSString *pageTitle = [[parts subarrayWithRange:NSMakeRange(6, titleEnd - 6)]
                                  componentsJoinedByString:@"|"];
        [self adoptPageTitle:pageTitle];
    }

    BOOL changed = NO;
    double value = [parts[0] doubleValue];
    if (value > 0 && fabs(value - self.rate) >= 0.01) {
        Log(@"rate sync: %@", result);
        [self updateRateFromResult:result];
        changed = YES;
    }

    // 缓存当前主 video 的真实位置/时长（用于核对系统快照是否绑到了别的 <video>）；不直接在这里改播放位置
    double pageTime = [parts[3] doubleValue];
    double pageDuration = [parts[4] doubleValue];
    double pageEpochMs = [parts[5] doubleValue];
    NSTimeInterval sampleNow = [NSDate timeIntervalSinceReferenceDate];
    if (isfinite(pageTime) && pageTime >= 0 &&
        !(self.lastSeekAt > 0 && sampleNow - self.lastSeekAt < 1.5)) {
        self.pageMainTime = pageTime;
        self.pageMainTimeAt = sampleNow;
        self.pageMainPlaying = [parts[1] isEqualToString:@"playing"];
        if (isfinite(pageDuration) && pageDuration > 0) self.pageMainDuration = pageDuration;
    } else if (isfinite(pageDuration) && pageDuration > 0) {
        self.pageMainDuration = pageDuration;
    }
    [self applyPageMainClockNow];
    if (isfinite(pageTime) && pageEpochMs > 0) {
        double since = ([[NSDate date] timeIntervalSince1970] * 1000.0 - pageEpochMs) / 1000.0;
        if (since >= -1.0 && since < 30.0) {
            BOOL pagePlayingNow = [parts[1] isEqualToString:@"playing"];
            double pageRate = [parts[0] doubleValue];
            double advance = pagePlayingNow ? (pageRate > 0 ? pageRate : 1.0) : 0;
            [self updateExternalClockOffsetForPosition:pageTime + MAX(since, 0.0) * advance];
        }
    }

    if (!usePagePlaying) return changed;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    // 用户刚点过播放/暂停，先保留乐观图标，避免页面状态回传慢造成闪烁；
    // seek 后播放器通常短暂报告 paused，也不要在 1.5 秒内跟着翻转
    if (now - self.lastPlayToggleAt < 1.5) return changed;
    if (now - self.lastSeekAt < 1.5) return changed;

    BOOL playing = [parts[1] isEqualToString:@"playing"];
    if (!playing && self.pagePlaying && self.playing) {
        // 自动连播/切集间隙页面可能短暂全部 video paused：隔 0.8s 复查一次，
        // 连续两次都是 paused 才翻成暂停，避免抖音切下一集时按钮闪成暂停
        if (self.pendingPagePauseAt <= 0 || now - self.pendingPagePauseAt >= 5.0) {
            self.pendingPagePauseAt = now;
            NSUInteger generation = self.pageGeneration;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (self.terminating || self.pendingPagePauseAt <= 0) return;
                if (generation != self.pageGeneration) {
                    self.pendingPagePauseAt = 0;
                    return;
                }
                if (!self.hasMedia || ![self browserMediaSource]) return;
                self.lastPageSyncAt = [NSDate timeIntervalSinceReferenceDate];
                [self syncPageStateFromCurrentTab:YES];
            });
            return changed;
        }
    }
    self.pendingPagePauseAt = 0;
    BOOL firstPagePlayingSample = self.pagePlayingUpdatedAt <= 0;
    self.pagePlaying = playing;
    self.pagePlayingUpdatedAt = now;
    if (playing == self.playing) {
        if (firstPagePlayingSample) {
            Log(@"page playing=%@ (initial)", playing ? @"yes" : @"no");
        }
        return changed;
    }

    self.playing = playing;
    self.lastPlaying = playing;
    self.pausedProbeInterval = 5.0;
    [self updatePlayButtonState];
    [self updateLyricsDisplay];
    [self refreshFastTimer];
    if (self.popover.isShown) {
        [self updatePopover];
    }
    Log(@"page playing=%@", playing ? @"yes" : @"no");
    return YES;
}

// 用播放器真实位置估算系统时间轴的固定偏差（MediaRemote elapsed 常晚几百毫秒）。
// 偏差只叠加到歌词位置，进度条和时间标签仍跟系统走，seek 时两个时钟不会打架
- (void)updateExternalClockOffsetForPosition:(double)playerPosition {
    if (!self.hasMedia || !self.positionAnchorAt) return;
    if (!isfinite(playerPosition) || playerPosition < 0) return;
    double current = [self interpolatedPosition];
    double offset = playerPosition - current;
    // 偏差过大说明对比的不是同一个媒体，宁可不校准
    if (!isfinite(offset) || fabs(offset) > 2.0) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (self.lastExternalClockCalibrationAt > 0 && now - self.lastExternalClockCalibrationAt < 30.0) {
        double delta = offset - self.externalClockOffset;
        // 多次采样做低通，避免取整/往返误差让歌词来回跳
        self.externalClockOffset = self.externalClockOffset * 0.7 + offset * 0.3;
        // 连续几次采样都贴合已有偏差，说明时钟已经对齐
        self.musicClockStableSamples = fabs(delta) < 0.08 ? self.musicClockStableSamples + 1 : 0;
    } else {
        self.externalClockOffset = offset;
        self.musicClockStableSamples = 1;
    }
    self.lastExternalClockCalibrationAt = now;
    if (fabs(self.externalClockOffset) >= 0.05) {
        // 校准值平滑调整时静默更新界面，避免每 2 秒一次 fflush 写日志
        [self updateLyricsDisplay];
    }
}

// Music / Spotify 这类能读到 player position 的播放器：MediaRemote 的 elapsed
// 可能晚近 1 秒，直接读播放器位置来校准歌词。只在歌词界面可见且播放中时低频执行
- (void)maybeCalibrateMusicClock {
    if (!self.playing || !self.hasMedia || self.musicClockInFlight) return;
    BOOL lyricsVisible = (self.presented && self.barVisible && [self lyricsBarEnabled]) || self.popover.isShown;
    if (!lyricsVisible || self.lyricsLines.count == 0) return;
    NSString *bundleID = self.nowPlayingSourceAppBundleID;
    NSString *appName = [self musicAppNameForBundleID:bundleID];
    if (!appName.length) return;
    if ([self.musicClockUnavailableApps containsObject:bundleID]) return;
    if (![self appIsRunningWithBundleID:bundleID]) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    // 偏差收敛后没必要每 2 秒问一次播放器：前几次密集采样，稳定后降到 15 秒一问，
    // 每次查询都是一次 Apple event，会唤醒播放器进程
    NSTimeInterval interval = self.musicClockStableSamples >= 3 ? 15.0 : 2.0;
    if (now - self.lastMusicClockAt < interval) return;
    self.lastMusicClockAt = now;
    self.musicClockInFlight = YES;
    NSString *requestedKey = self.lyricsTrackKey;
    NSString *requestedBundle = bundleID;

    NSString *source = [NSString stringWithFormat:
        @"tell application \"%@\"\n  with timeout of 3 seconds\n"
         "    return ((player position) as string) & \"|\" & (player state as string)\n"
         "  end timeout\n"
         "end tell", appName];
    dispatch_async(self.musicClockQueue, ^{
        NSAppleScript *script = [self compiledScriptForSource:source];
        NSDictionary *error = nil;
        NSAppleEventDescriptor *result = script ? [script executeAndReturnError:&error] : nil;
        NSString *value = result.stringValue;
        dispatch_async(dispatch_get_main_queue(), ^{
            self.musicClockInFlight = NO;
            if (!result) {
                [self handleMusicClockError:error bundleID:bundleID];
                return;
            }
            // 查询期间换了曲目/来源：旧位置不能套到新歌上
            if (!requestedKey.length || ![requestedKey isEqualToString:self.lyricsTrackKey ?: @""]) return;
            if (![requestedBundle isEqualToString:self.nowPlayingSourceAppBundleID ?: @""]) return;
            NSArray<NSString *> *parts = [value componentsSeparatedByString:@"|"];
            if (parts.count < 2 || ![parts[1] isEqualToString:@"playing"]) return;
            // 部分区域设置会把小数点写成逗号
            NSString *raw = [parts[0] stringByReplacingOccurrencesOfString:@"," withString:@"."];
            double position = raw.doubleValue;
            if (!isfinite(position) || position < 0) return;
            [self updateExternalClockOffsetForPosition:position];
        });
    });
}

- (NSString *)musicAppNameForBundleID:(NSString *)bundleID {
    if ([bundleID isEqualToString:@"com.apple.Music"]) return @"Music";
    if ([bundleID isEqualToString:@"com.spotify.client"]) return @"Spotify";
    return nil;
}

- (void)handleMusicClockError:(NSDictionary *)error bundleID:(NSString *)bundleID {
    NSInteger code = [error[NSAppleScriptErrorNumber] integerValue];
    // 只有明确权限拒绝才暂停对该播放器的校时（且 App 重新激活时恢复）；
    // -1728 切歌间隙无 player position、-1708 启动/退出瞬态不可处理都只是临时情况
    if (code == -1743 || code == -1744) {
        [self.musicClockUnavailableApps addObject:bundleID];
        Log(@"music clock permission unavailable for %@ (%ld)", bundleID, (long)code);
        return;
    }
    // 瞬态错误退避约 12 秒再试，避免每 2 秒刷一条失败日志
    self.lastMusicClockAt = [NSDate timeIntervalSinceReferenceDate] + 10.0;
    Log(@"music clock query failed for %@ (%ld): %@", bundleID, (long)code,
        error[NSAppleScriptErrorMessage] ?: @"?");
}

// 从页面读取真实播放倍速，修正手动调整后组件显示不同步的问题
- (void)syncRateFromPage {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSString *key = [NSString stringWithFormat:@"%@|%@", self.titleText ?: @"",
                     self.nowPlayingSourceBrowserBundleID ?: @""];
    if (now - self.lastRateScanAt < 5.0 && [key isEqualToString:self.lastRateScanKey]) return;
    self.lastRateScanAt = now;
    self.lastRateScanKey = key;

    NSUInteger generation = self.pageGeneration;
    [self runBrowserJS:PickerJS(@"") allTabs:YES userInitiated:NO completion:^(NSString *result) {
        if (generation != self.pageGeneration) return;
        if (!result.length || [result isEqualToString:@"none"]) return;
        NSArray<NSString *> *parts = [result componentsSeparatedByString:@"|"];
        double value = [parts.firstObject doubleValue];
        if (value <= 0) return;
        // 系统元数据缺标题时用页面标题兜底：播放或暂停都有效
        if (parts.count >= 4) {
            [self adoptPageTitleFromResult:result fieldIndex:3];
        }
        Log(@"rate sync: %@", result);
        if (fabs(value - self.rate) < 0.01) return;

        [self updateRateFromResult:result];
    }];
}

- (void)updateRateFromResult:(NSString *)result {
    double value = [[result componentsSeparatedByString:@"|"].firstObject doubleValue];
    if (value <= 0) return;
    if (fabs(value - self.rate) >= 0.001) {
        // 换倍速前先用旧倍速把插值位置推进到此刻，再从新倍速继续；
        // 否则锚点会按新倍速重算，歌词位置会瞬间跳一段
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        self.position = [self interpolatedPosition];
        self.positionAnchorAt = now;
    }
    NSString *text = [NSString stringWithFormat:@"%gx", value];
    self.rate = value;
    self.pageSyncInterval = 2.0;
    self.lastRateScanAt = [NSDate timeIntervalSinceReferenceDate];
    self.lastRateScanKey = [NSString stringWithFormat:@"%@|%@", self.titleText ?: @"",
                            self.nowPlayingSourceBrowserBundleID ?: @""];
    // 拖动中这个位置显示的是目标时间，不要被倍速回写覆盖
    if (self.speedButton && !self.barScrubbing) {
        self.speedButton.title = text;
    }
    if (self.popover.isShown) {
        [self updatePopover];
    } else {
        // 面板关着时也要立刻按新倍速重装歌词动画、重排换行
        [self updateLyricsDisplay];
    }
}

- (void)switchEpisode:(NSButton *)sender {
    BOOL forward = sender.tag > 0;
    NSTimeInterval switchNow = [NSDate timeIntervalSinceReferenceDate];
    self.lastTrackSwitchAt = switchNow;
    if ([self browserMediaSource]) {
        // 用户主动连点切集：每次都强制进入过渡重置，不被自动信号的去抖拦截
        self.lastClockResetAt = 0;
        [self resetClockForTrackSwitchAt:switchNow];
    }
    NSString *js = EpisodeJS(forward);

    // 在系统 Now Playing 对应的标签页里点按钮，而不是浏览器当前标签页；
    // 匹配失败时 AppleScript 内部回退到当前标签页，仍失败再用系统媒体命令
    NSString *bundleID = [self pageControlBundleID];
    NSDictionary *info = BrowserInfo(bundleID);
    BrowserJSDialect dialect = BrowserDialectFor(bundleID);
    BOOL pageControlUnavailable = !info || dialect == BrowserJSDialectNone ||
        [self.jsUnsupportedBrowsers containsObject:bundleID] ||
        ![self appIsRunningWithBundleID:bundleID];
    if (pageControlUnavailable) {
        if (info && [self appIsRunningWithBundleID:bundleID] &&
            (dialect == BrowserJSDialectNone || [self.jsUnsupportedBrowsers containsObject:bundleID])) {
            [self showPageControlAlertForBundleID:bundleID kind:PageControlProblemUnsupported];
        }
        Log(@"switchEpisode %@ -> system command (page control unavailable in %@)",
            forward ? @"next" : @"prev", bundleID ?: @"-");
        SendMediaCommand(forward ? 4 : 5, nil);
        return;
    }

    NSString *appName = info[@"name"];
    // allowFrontFallback = NO：匹配不到源标签时绝不点前台无关标签里的按钮，直接回退系统媒体命令
    NSString *source = BrowserTabScript(appName, dialect, self.titleText ?: @"", js, NO);
    dispatch_async(self.focusTabQueue, ^{
        // 每一次点击都是一次独立意图，排队请求不丢弃（连点两下下一集 = 跳两集）
        NSAppleScript *script = [[NSAppleScript alloc] initWithSource:source];
        NSDictionary *error = nil;
        NSAppleEventDescriptor *result = [script executeAndReturnError:&error];
        NSString *value = result.stringValue;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) {
                Log(@"switchEpisode %@ failed in %@: %@", forward ? @"next" : @"prev", appName,
                    error[NSAppleScriptErrorMessage] ?: error);
                [self handleBrowserJSError:error bundleID:bundleID userInitiated:YES];
                SendMediaCommand(forward ? 4 : 5, nil);
                return;
            }
            BOOL clicked = [value containsString:@"action=clicked"];
            Log(@"switchEpisode %@ (matched tab) -> %@", forward ? @"next" : @"prev", value ?: @"(nil)");
            // BrowserTabScript 内层 try 会把 JS 权限错误包成 action=error N: msg，解析出来触发对应提示
            NSRange errRange = [value rangeOfString:@"action=error "];
            if (errRange.location != NSNotFound) {
                NSString *detail = [value substringFromIndex:NSMaxRange(errRange)];
                NSScanner *scanner = [NSScanner scannerWithString:detail];
                NSInteger errNum = 0;
                if ([scanner scanInteger:&errNum]) {
                    NSString *msg = [scanner.string substringFromIndex:MIN(scanner.scanLocation, scanner.string.length)];
                    NSDictionary *errDict = @{
                        NSAppleScriptErrorNumber: @(errNum),
                        NSAppleScriptErrorMessage: msg,
                    };
                    [self handleBrowserJSError:errDict bundleID:bundleID userInitiated:YES];
                }
            }
            if (!clicked) {
                SendMediaCommand(forward ? 4 : 5, nil);
            }
        });
    });
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    Log(@"app became active (minimized=%d presented=%d)", self.userCollapsed, self.presented);
    // 应用被激活说明显示器已经点亮：兜底恢复熄屏时停掉的轮询
    [self resumeAfterDisplayWake];
    // 熄屏或激活期间视频标签可能已经被关掉：激活时按会话归属校验一次僵尸会话
    [self verifyNowPlayingSessionAgainstPageForce:YES];
    self.pausedProbeInterval = 5.0;
    self.pageSyncInterval = 2.0;
    // 前后台切换后系统可能隐藏关闭箱，重新声明一次
    ShowSystemModalCloseBox(YES);
    // 激活应用时系统可能把已经 dismiss 的系统模态条重新挂回来；
    // 用户已最小化时再压一次，保证左键开面板不会带出控制条
    if (self.userCollapsed) {
        [self dismissBar];
    }
}

- (void)applicationDidResignActive:(NSNotification *)notification {
    Log(@"app resigned active");
    ShowSystemModalCloseBox(YES);
    // 面板关闭、焦点回到浏览器时再压一次，避免系统模态条在失焦瞬间残留
    if (self.userCollapsed) {
        [self dismissBar];
    }
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    self.terminating = YES;
    [self.timer invalidate];
    self.timer = nil;
    [self.lyricsTimer invalidate];
    self.lyricsTimer = nil;
    [self.barScrubEndTimer invalidate];
    self.barScrubEndTimer = nil;
    @try {
        [self.bar removeObserver:self forKeyPath:@"visible"];
    } @catch (__unused NSException *exception) {
        // 单实例早退路径尚未注册 KVO，忽略移除异常
    }
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:self];
    if (self.projectBridgeWatcher) {
        dispatch_source_cancel(self.projectBridgeWatcher);
        self.projectBridgeWatcher = nil;
    }
    LyricsSessionCancelAllTasks();
    if (self.hasMedia && self.currentMediaKey.length) {
        NSMutableDictionary *saved = [@{
            @"mediaKey": self.currentMediaKey,
            @"position": @([self interpolatedPosition]),
            @"rate": @(self.mediaPlaybackRate > 0 ? self.mediaPlaybackRate : 1.0),
            @"playing": @(self.playing),
            @"savedAt": [NSDate date],
        } mutableCopy];
        if (self.lastNowPlayingTimestamp) {
            saved[@"systemTimestamp"] = self.lastNowPlayingTimestamp;
        }
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setObject:saved forKey:@"LastNowPlayingPosition"];
        [defaults synchronize];
        Log(@"saved local media position for short restart");
    }
    if (self.notificationsActive) {
        MRUnregisterNotificationsFn unregisterFn =
            (MRUnregisterNotificationsFn)MediaRemoteSymbol("MRMediaRemoteUnregisterForNowPlayingNotifications");
        if (unregisterFn) unregisterFn();
        self.notificationsActive = NO;
    }
    // terminating 已置 YES：dismissBar 不会再把 Control Strip 图标设回 YES
    [self dismissBar];
    if (self.controlStripItem) {
        // 先清 presence 再移除 tray item，避免系统留下空槽
        SetControlStripPresence(kControlStripItem, NO);
        SEL removeSelector = NSSelectorFromString(@"removeSystemTrayItem:");
        if ([NSTouchBarItem respondsToSelector:removeSelector]) {
            ((void (*)(id, SEL, NSTouchBarItem *))objc_msgSend)([NSTouchBarItem class], removeSelector, self.controlStripItem);
        }
        self.controlStripItem = nil;
    }
}

@end

int main(void) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        AppDelegate *delegate = [[AppDelegate alloc] init];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
