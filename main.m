#import <Cocoa/Cocoa.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <ImageIO/ImageIO.h>
#import <sys/stat.h>
#import <unistd.h>

typedef void (^MRNowPlayingInfoBlock)(CFDictionaryRef information);
typedef void (*MRGetNowPlayingInfoFn)(dispatch_queue_t queue, MRNowPlayingInfoBlock block);
typedef Boolean (*MRSendCommandFn)(int command, NSDictionary *userInfo);

static NSString *const kPlayItem = @"player.play";
static NSString *const kPrevItem = @"player.prevepisode";
static NSString *const kBackItem = @"player.back10";
static NSString *const kForwardItem = @"player.forward10";
static NSString *const kNextItem = @"player.nextepisode";
static NSString *const kSpeedItem = @"player.speed";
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
    if (!fp) return;
    fputs(line.UTF8String, fp);
    fflush(fp);
}

static NSImage *Symbol(NSString *name) {
    NSImage *image = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    return image ?: [NSImage imageNamed:@"NSActionTemplate"];
}

static NSImage *SymbolSized(NSString *name, CGFloat pointSize) {
    NSImage *image = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    if (!image) return [NSImage imageNamed:@"NSActionTemplate"];
    NSImageSymbolConfiguration *config = [NSImageSymbolConfiguration configurationWithPointSize:pointSize
                                                                                        weight:NSFontWeightMedium];
    return [image imageWithSymbolConfiguration:config] ?: image;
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
    return @"function pick(){var best=null,bs=-1,seen=[];"
            "function consider(v){var s=(v.paused?0:100)+(v.readyState>2?20:0)+Math.min(v.clientWidth*v.clientHeight/10000,50);if(s>bs){bs=s;best=v;}}"
            "function scan(d,depth){if(!d||depth>6)return;"
            "for(var k=0;k<seen.length;k++){if(seen[k]===d)return;}"
            "seen.push(d);"
            "try{var vs=d.querySelectorAll('video');for(var i=0;i<vs.length;i++)consider(vs[i]);"
            "var fs=d.querySelectorAll('iframe');for(var j=0;j<fs.length;j++){try{var cd=fs[j].contentDocument;if(cd)scan(cd,depth+1);}catch(e){}}}catch(e){}}"
            "scan(document,0);return best;}";
}

// 在页面中挑选最可能是"正在播放"的 video（含同源 iframe），返回 "倍速|播放状态|站点"
static NSString *PickerJS(NSString *action) {
    return [NSString stringWithFormat:
        @"(function(){%@var v=pick();if(!v)return 'none';%@;"
         "return String(v.playbackRate)+'|'+(v.paused?'paused':'playing')+'|'+location.host;})()",
        PickerScannerJS(), action];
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

// 面板只显示 64×64，先缩到 256px：内存和解码成本都降下来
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

// 封面兜底下载使用临时会话：不落盘、不带 Cookie，避免留下浏览痕迹
static NSURLSession *ArtworkSession(void) {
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

// 读取当前视频的真实倍速和播放状态，返回 "倍速|playing/paused|站点"
static NSString *PageStateJS(void) {
    return [NSString stringWithFormat:
        @"(function(){%@var v=pick();if(!v)return 'none';"
         "return String(v.playbackRate)+'|'+(v.paused?'paused':'playing')+'|'+location.host;})()",
        PickerScannerJS()];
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
         "var best=null,bestScore=0,fallback=null;"
         "for(var k=0;k<docs.length;k++){var doc=docs[k],win=doc.defaultView||window;"
         "for(var i=0;i<sels.length;i++){var list;"
         "try{list=doc.querySelectorAll(sels[i]);}catch(e){continue;}"
         "for(var m=0;m<list.length;m++){var el=list[m];"
         "if(disabled(el))continue;if(!fallback)fallback=el;"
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
         "if(!best)best=fallback;"
         "if(best){best.click();return 'clicked';}"
         "return 'none';})()",
        siteSelectors, exactWords, phraseWords];
}

// 自绘细进度条：外观接近系统「正在播放」，支持拖拽
@interface ProgressBarView : NSView
@property (nonatomic, assign) double progress;
@property (nonatomic, assign) BOOL dragging;
@property (nonatomic, copy) void (^onDrag)(double ratio);
@property (nonatomic, copy) void (^onSeek)(double ratio);
@end

@implementation ProgressBarView

- (void)drawRect:(NSRect)dirtyRect {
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
    self.dragging = YES;
    [self updateWithEvent:event];
}

- (void)mouseDragged:(NSEvent *)event {
    [self updateWithEvent:event];
}

- (void)mouseUp:(NSEvent *)event {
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

@interface AppDelegate : NSObject <NSApplicationDelegate, NSTouchBarDelegate, NSMenuDelegate>
@property (nonatomic, strong) NSTouchBar *bar;
@property (nonatomic, strong) NSCustomTouchBarItem *controlStripItem;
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
@property (nonatomic, strong) NSTextField *popoverTitle;
@property (nonatomic, strong) NSTextField *popoverTimeLeft;
@property (nonatomic, strong) NSTextField *popoverTimeRight;
@property (nonatomic, strong) NSImageView *popoverArtwork;
@property (nonatomic, strong) ProgressBarView *popoverProgress;
@property (nonatomic, strong) NSButton *popoverPlayButton;
@property (nonatomic, strong) NSButton *popoverSpeedButton;
@property (nonatomic, strong) NSButton *popoverPrevButton;
@property (nonatomic, strong) NSButton *popoverNextButton;
@property (nonatomic, assign) NSUInteger artworkFingerprint;
@property (nonatomic, strong) NSImage *artworkImage;
@property (nonatomic, copy) NSString *artworkIdentifier;
@property (nonatomic, copy) NSString *fetchedArtworkTitle;
@property (nonatomic, assign) NSUInteger artworkGeneration;
@property (nonatomic, assign) NSUInteger artworkDecodeGeneration;
@property (nonatomic, assign) NSTimeInterval lastArtworkAttemptAt;
@property (nonatomic, copy) NSString *titleText;
@property (nonatomic, strong) dispatch_queue_t artworkQueue;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) NSMenuItem *browserOnlyItem;
@property (nonatomic, strong) NSMenuItem *pageSyncItem;
@property (nonatomic, strong) NSMenuItem *showBarItem;
@property (nonatomic, strong) NSMenu *speedPresetMenu;
@property (nonatomic, assign) BOOL presented;
// 关闭箱只把控制条最小化到 Control Strip 图标，不影响 Show Control Bar 主开关
@property (nonatomic, assign) BOOL userCollapsed;
@property (nonatomic, assign) BOOL pendingBarPresent;
@property (nonatomic, assign) BOOL dismissingBarInternally;
@property (nonatomic, assign) NSTimeInterval lastPresentAt;
@property (nonatomic, assign) NSInteger missCount;
@property (nonatomic, assign) BOOL loggedKeys;
@property (nonatomic, assign) BOOL playing;
@property (nonatomic, assign) BOOL lastPlaying;
@property (nonatomic, assign) BOOL hasMedia;
@property (nonatomic, strong) NSString *speedText;
@property (nonatomic, assign) double duration;
@property (nonatomic, assign) double position;
@property (nonatomic, assign) double seekTarget;
@property (nonatomic, assign) NSTimeInterval lastSeekAt;
@property (nonatomic, assign) NSTimeInterval lastPlayToggleAt;
@property (nonatomic, assign) NSTimeInterval lastPageSyncAt;
@property (nonatomic, assign) BOOL pagePlaying;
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
@property (nonatomic, assign) NSTimeInterval sourceQueryStartedAt;
@property (nonatomic, assign) NSUInteger sourceQueryGeneration;
@property (nonatomic, assign) NSTimeInterval lastPollAt;
@property (nonatomic, assign) NSTimeInterval lastSourceQueryAt;
@property (nonatomic, copy) NSString *nowPlayingAppChangedNotificationName;
@property (nonatomic, assign) NSTimeInterval pausedProbeInterval;
@property (nonatomic, assign) BOOL browserControlsEnabled;
@property (nonatomic, assign) BOOL seekControlsEnabled;
@property (nonatomic, assign) NSTimeInterval lastRateScanAt;
@property (nonatomic, copy) NSString *lastRateScanKey;
// 后台的 focusTabQueue 会读取该值，atomic 避免跨线程读写竞争
@property (atomic, assign) NSUInteger focusRequestGeneration;
@property (nonatomic, assign) BOOL nowPlayingSourceKnown;
@property (nonatomic, copy) NSString *nowPlayingSourceBrowserBundleID;
@property (nonatomic, copy) NSString *nowPlayingSourceAppBundleID;
@property (nonatomic, assign) NSInteger nowPlayingSourceMissCount;
@property (nonatomic, strong) NSMutableSet<NSString *> *jsUnsupportedBrowsers;
@property (nonatomic, strong) NSMutableSet<NSString *> *warnedPermissionKeys;
@end

typedef NS_ENUM(NSInteger, PageControlProblem) {
    PageControlProblemJavaScript = 1,
    PageControlProblemAutomation,
    PageControlProblemUnsupported,
};

// 在系统 Now Playing 对应的标签页里执行封面跳转或页面动作（上一集/下一集）。
// actionJS 为空时执行封面跳转；非空时在匹配到的标签页执行动作，匹配失败则回退当前标签页。
static NSString *BrowserTabScript(NSString *appName, BrowserJSDialect dialect, NSString *title, NSString *actionJS) {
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
             "          else if tt is not \"\" and targetTitle contains tt then\n"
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
             "          set actionResult to \"error \" & errnum\n"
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
             "    if actionJS is not \"\" then\n"
             "      set actionResult to \"\"\n"
             "      try\n"
             "        with timeout of 3 seconds\n"
             "          set actionResult to (do JavaScript actionJS in current tab of front window)\n"
             "        end timeout\n"
             "      on error errmsg number errnum\n"
             "        set actionResult to \"error \" & errnum\n"
             "      end try\n"
             "      return \"nomatch target=\" & targetTitle & \" action=\" & actionResult\n"
             "    end if\n"
             "    activate\n"
             "    return \"nomatch target=\" & targetTitle & \" tabs=\" & allTitles\n"
             "  end timeout\n"
             "end tell", target, focusJS, action, appName];
    }

    return [NSString stringWithFormat:
        @"set targetTitle to \"%@\"\n"
         "set focusJS to \"%@\"\n"
         "set actionJS to \"%@\"\n"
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
         "            else if tt is not \"\" and targetTitle contains tt then\n"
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
         "          set actionResult to \"error \" & errnum\n"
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
         "    if actionJS is not \"\" then\n"
         "      set actionResult to \"\"\n"
         "      try\n"
         "        with timeout of 3 seconds\n"
         "          set actionResult to (execute active tab of front window javascript actionJS)\n"
         "        end timeout\n"
         "      on error errmsg number errnum\n"
         "        set actionResult to \"error \" & errnum\n"
         "      end try\n"
         "      return \"nomatch target=\" & targetTitle & \" action=\" & actionResult\n"
         "    end if\n"
         "    activate\n"
         "    return \"nomatch target=\" & targetTitle & \" tabs=\" & allTitles\n"
         "  end timeout\n"
         "end tell", target, focusJS, action, appName];
}

@implementation AppDelegate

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
    self.browserJSQueue = dispatch_queue_create("local.touchbarplayer.browserscript", DISPATCH_QUEUE_SERIAL);
    self.focusTabQueue = dispatch_queue_create("local.touchbarplayer.focustab", DISPATCH_QUEUE_SERIAL);
    self.artworkQueue = dispatch_queue_create("local.touchbarplayer.artwork", DISPATCH_QUEUE_SERIAL);
    self.activeBrowserBundleID = [self frontmostBrowserBundleID];
    self.pausedProbeInterval = 5.0;
    self.browserControlsEnabled = YES;
    self.seekControlsEnabled = YES;
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self
                                                           selector:@selector(workspaceApplicationActivated:)
                                                               name:NSWorkspaceDidActivateApplicationNotification
                                                             object:nil];

    self.bar = [[NSTouchBar alloc] init];
    self.bar.delegate = self;
    self.bar.defaultItemIdentifiers = @[
        NSTouchBarItemIdentifierFlexibleSpace,
        kPrevItem, NSTouchBarItemIdentifierFixedSpaceLarge,
        kBackItem, NSTouchBarItemIdentifierFixedSpaceLarge,
        kPlayItem, NSTouchBarItemIdentifierFixedSpaceLarge,
        kForwardItem, NSTouchBarItemIdentifierFixedSpaceLarge,
        kNextItem,
        NSTouchBarItemIdentifierFlexibleSpace,
        kSpeedItem
    ];
    // 用户用系统关闭箱最小化控制条时，poll 不要立刻把它又弹回来
    [self.bar addObserver:self forKeyPath:@"visible" options:(NSKeyValueObservingOptionNew | NSKeyValueObservingOptionOld) context:nil];

    [self setupStatusItem];
    [self setupControlStripItem];
    [self setupNowPlayingNotifications];

    self.timer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(timerTick) userInfo:nil repeats:YES];
    // 允许系统把 1 秒定时器延后一点再合并唤醒，省电且不影响界面响应
    self.timer.tolerance = 0.3;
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
    self.showBarItem = [menu addItemWithTitle:@"Show Control Bar on Touch Bar" action:@selector(toggleBarEnabled:) keyEquivalent:@""];
    self.showBarItem.target = self;
    self.showBarItem.toolTip = @"Checked: the control bar and the Control Strip icon appear on the Touch Bar. Unchecked: both are removed.";
    self.browserOnlyItem = [menu addItemWithTitle:@"Only When Browser Is Frontmost" action:@selector(toggleBrowserOnly:) keyEquivalent:@""];
    self.browserOnlyItem.target = self;
    self.browserOnlyItem.state = [self browserOnly] ? NSControlStateValueOn : NSControlStateValueOff;
    self.pageSyncItem = [menu addItemWithTitle:@"Auto-Sync Speed from Page" action:@selector(togglePageSync:) keyEquivalent:@""];
    self.pageSyncItem.target = self;
    self.pageSyncItem.state = [self pageSyncEnabled] ? NSControlStateValueOn : NSControlStateValueOff;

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
    // Show Control Bar 勾选期间图标常驻，与控制条是否展开无关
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

- (BOOL)barEnabled {
    // 默认开启；取消勾选后连下次启动也不再往触控栏放东西
    return ![[NSUserDefaults standardUserDefaults] boolForKey:@"BarDisabled"];
}

- (void)refreshMenuStates {
    // 勾选表示“允许占用触控栏”，不是“此刻是否展开”：
    // 关闭箱最小化后仍然保持勾选，右侧图标也继续常驻
    self.showBarItem.state = [self barEnabled] ? NSControlStateValueOn : NSControlStateValueOff;

    NSInteger current = (NSInteger)lround(self.rate * 100);
    for (NSMenuItem *item in self.speedPresetMenu.itemArray) {
        item.state = item.tag == current ? NSControlStateValueOn : NSControlStateValueOff;
    }
}

- (void)menuWillOpen:(NSMenu *)menu {
    if (menu == self.statusMenu) {
        [self refreshMenuStates];
    }
}

- (void)menuDidClose:(NSMenu *)menu {
    // 菜单打开时系统不会切换触控栏，等菜单收起后再展开
    if (menu != self.statusMenu || !self.pendingBarPresent) return;
    self.pendingBarPresent = NO;
    if (![self barEnabled]) return;
    self.userCollapsed = NO;
    Log(@"menu closed; presenting pending bar");
    [self poll];
}

- (void)toggleBarEnabled:(id)sender {
    BOOL enabled = ![self barEnabled];
    [[NSUserDefaults standardUserDefaults] setBool:!enabled forKey:@"BarDisabled"];
    self.userCollapsed = NO;

    if (enabled) {
        // 图标先恢复常驻；控制条等菜单关闭后由 poll 展开，避免菜单抢占触控栏
        self.pendingBarPresent = YES;
        [self syncControlStripPresence];
    } else {
        self.pendingBarPresent = NO;
        [self dismissBar];
        [self syncControlStripPresence];
    }

    // 立即刷新，防止菜单还开着时显示旧勾选
    [self refreshMenuStates];
    Log(@"bar %@", enabled ? @"enabled" : @"disabled");
}

- (void)statusItemClicked:(NSStatusBarButton *)sender {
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
    NSView *view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 340, 160)];

    NSImageView *artwork = [[NSImageView alloc] initWithFrame:NSMakeRect(16, 84, 64, 64)];
    artwork.imageScaling = NSImageScaleProportionallyUpOrDown;
    artwork.wantsLayer = YES;
    artwork.layer.cornerRadius = 8;
    artwork.layer.masksToBounds = YES;
    artwork.layer.backgroundColor = [NSColor colorWithWhite:0.5 alpha:0.15].CGColor;
    artwork.toolTip = @"Show the app that's playing";
    NSClickGestureRecognizer *artworkClick =
        [[NSClickGestureRecognizer alloc] initWithTarget:self action:@selector(jumpToNowPlaying:)];
    [artwork addGestureRecognizer:artworkClick];
    [view addSubview:artwork];
    self.popoverArtwork = artwork;

    NSTextField *title = [NSTextField labelWithString:@"No media playing"];
    title.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    title.lineBreakMode = NSLineBreakByTruncatingTail;
    title.frame = NSMakeRect(92, 112, 232, 22);
    title.autoresizingMask = NSViewWidthSizable;
    [view addSubview:title];
    self.popoverTitle = title;

    ProgressBarView *progress = [[ProgressBarView alloc] initWithFrame:NSMakeRect(16, 68, 308, 14)];
    progress.progress = 0;
    __weak typeof(self) weakSelf = self;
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
    left.frame = NSMakeRect(16, 50, 90, 14);
    [view addSubview:left];
    self.popoverTimeLeft = left;

    NSTextField *right = [NSTextField labelWithString:@"0:00"];
    right.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    right.textColor = [NSColor secondaryLabelColor];
    right.alignment = NSTextAlignmentRight;
    right.frame = NSMakeRect(234, 50, 90, 14);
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
    prev.enabled = self.browserControlsEnabled;
    next.enabled = self.browserControlsEnabled;
    back.enabled = self.seekControlsEnabled;
    forward.enabled = self.seekControlsEnabled;
    play.enabled = self.hasMedia;

    NSButton *speed = [NSButton buttonWithTitle:[NSString stringWithFormat:@"%gx", self.rate > 0 ? self.rate : 1.0]
                                         target:self
                                         action:@selector(cycleSpeed:)];
    speed.bordered = NO;
    speed.accessibilityLabel = @"Playback Speed";
    speed.font = [NSFont systemFontOfSize:14 weight:NSFontWeightSemibold];
    speed.frame = NSMakeRect(136, 86, 68, 26);
    speed.enabled = self.browserControlsEnabled;
    [view addSubview:speed];
    self.popoverSpeedButton = speed;

    CGFloat width = 46;
    CGFloat spacing = 12;
    NSArray *buttons = @[ prev, back, play, forward, next ];
    CGFloat totalWidth = width * buttons.count + spacing * (buttons.count - 1);
    CGFloat x = (340 - totalWidth) / 2;
    for (NSButton *button in buttons) {
        button.frame = NSMakeRect(x, 10, width, 34);
        [view addSubview:button];
        x += width + spacing;
    }

    NSViewController *controller = [[NSViewController alloc] init];
    controller.view = view;
    controller.preferredContentSize = NSMakeSize(340, 160);

    self.popover = [[NSPopover alloc] init];
    self.popover.behavior = NSPopoverBehaviorTransient;
    self.popover.contentViewController = controller;
}

- (void)togglePopover {
    if (self.popover.isShown) {
        [self.popover close];
        return;
    }
    if (!self.popover) {
        [self buildPopover];
    }
    // 先让面板出现，再异步反读页面倍速和封面，避免 AppleScript 阻塞打开动作
    [self updatePopover];
    // 激活应用，让点击其他窗口时 popover 能按 transient 行为自动关闭
    [NSApp activateIgnoringOtherApps:YES];
    [self.popover showRelativeToRect:self.statusItem.button.bounds
                              ofView:self.statusItem.button
                       preferredEdge:NSRectEdgeMinY];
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
        [self.popover close];
    }

    NSRunningApplication *app =
        [NSRunningApplication runningApplicationsWithBundleIdentifier:appBundle].firstObject;
    [app activateWithOptions:NSApplicationActivateIgnoringOtherApps];

    if (!browser.length) return;
    BrowserJSDialect dialect = BrowserDialectFor(browser);
    if (dialect == BrowserJSDialectNone) return;

    NSString *appName = BrowserInfo(browser)[@"name"];
    NSString *targetTitle = self.titleText ?: @"";
    NSString *source = BrowserTabScript(appName, dialect, targetTitle, @"");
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
}

- (void)updatePopover {
    if (!self.popoverTitle) return;
    self.popoverTitle.stringValue = self.titleText.length ? self.titleText : @"No media playing";
    self.popoverPlayButton.image = SymbolSized(self.playing ? @"pause.fill" : @"play.fill", 22);
    self.popoverPlayButton.accessibilityLabel = self.playing ? @"Pause" : @"Play";
    if (self.popoverSpeedButton) {
        self.popoverSpeedButton.title = [NSString stringWithFormat:@"%gx", self.rate > 0 ? self.rate : 1.0];
    }

    double duration = self.duration;
    if (!self.popoverProgress.dragging) {
        self.popoverProgress.progress = duration > 0 ? MIN(MAX(self.position / duration, 0), 1) : 0;
        [self.popoverProgress setNeedsDisplay:YES];
        self.popoverTimeLeft.stringValue = TimeText(self.position);
        self.popoverTimeRight.stringValue = (self.hasMedia && duration <= 0) ? @"LIVE" : TimeText(duration);
    }

    // 缩略图在后台生成并缓存，这里只换引用，不再重复解码或哈希原始数据
    if (self.popoverArtwork.image != self.artworkImage) {
        self.popoverArtwork.image = self.artworkImage;
    }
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
    self.lastRateScanAt = 0;
}

- (void)forceRefresh {
    if (![self barEnabled]) {
        [self poll];
        return;
    }
    // 点 Control Strip 图标 = 从最小化恢复；已经展开时只刷新数据，避免闪一下
    self.userCollapsed = NO;
    BOOL visible = [[self.bar valueForKey:@"visible"] boolValue];
    if (self.hasMedia && (!self.presented || !visible)) {
        [self dismissBar];
        [self presentBar];
    }
    [self poll];
}

- (void)quit {
    [self dismissBar];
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
    if ([identifier isEqualToString:kPlayItem]) {
        NSButton *button = [NSButton buttonWithImage:Symbol(@"play.fill") target:self action:@selector(togglePlayPause:)];
        button.bordered = NO;
        button.accessibilityLabel = @"Play";
        SizeButton(button, 40);
        button.enabled = self.hasMedia;
        NSCustomTouchBarItem *item = [[NSCustomTouchBarItem alloc] initWithIdentifier:identifier];
        item.view = button;
        item.customizationLabel = @"Play/Pause";
        self.playButton = button;
        return item;
    }

    if ([identifier isEqualToString:kPrevItem] || [identifier isEqualToString:kNextItem]) {
        BOOL forward = [identifier isEqualToString:kNextItem];
        NSButton *button = [NSButton buttonWithImage:Symbol(forward ? @"forward.end.fill" : @"backward.end.fill")
                                              target:self
                                              action:@selector(switchEpisode:)];
        button.bordered = NO;
        button.accessibilityLabel = forward ? @"Next Episode" : @"Previous Episode";
        SizeButton(button, 40);
        button.tag = forward ? 1 : -1;
        button.enabled = self.browserControlsEnabled;
        NSCustomTouchBarItem *item = [[NSCustomTouchBarItem alloc] initWithIdentifier:identifier];
        item.view = button;
        item.customizationLabel = forward ? @"Next Episode" : @"Previous Episode";
        if (forward) self.nextButton = button; else self.prevButton = button;
        return item;
    }

    if ([identifier isEqualToString:kBackItem] || [identifier isEqualToString:kForwardItem]) {
        BOOL forward = [identifier isEqualToString:kForwardItem];
        NSButton *button = [NSButton buttonWithImage:Symbol(forward ? @"goforward.10" : @"gobackward.10")
                                              target:self
                                              action:@selector(skip10:)];
        button.bordered = NO;
        button.accessibilityLabel = forward ? @"Skip Forward 10 Seconds" : @"Skip Back 10 Seconds";
        SizeButton(button, 40);
        button.tag = forward ? 1 : -1;
        button.enabled = self.seekControlsEnabled;
        NSCustomTouchBarItem *item = [[NSCustomTouchBarItem alloc] initWithIdentifier:identifier];
        item.view = button;
        item.customizationLabel = forward ? @"Forward 10 Seconds" : @"Back 10 Seconds";
        if (forward) self.forwardButton = button; else self.backButton = button;
        return item;
    }

    if ([identifier isEqualToString:kSpeedItem]) {
        NSButton *button = [NSButton buttonWithTitle:@"1.0x" target:self action:@selector(cycleSpeed:)];
        button.bordered = NO;
        button.accessibilityLabel = @"Playback Speed";
        SizeButton(button, 58);
        button.enabled = self.browserControlsEnabled;
        NSCustomTouchBarItem *item = [[NSCustomTouchBarItem alloc] initWithIdentifier:identifier];
        item.view = button;
        item.customizationLabel = @"Speed";
        self.speedButton = button;
        return item;
    }

    return nil;
}

- (void)syncControlStripPresence {
    // Show Control Bar 勾选期间图标常驻，与控制条是否展开、是否有媒体无关
    BOOL show = [self barEnabled];
    SetControlStripPresence(kControlStripItem, show);
    Log(@"control strip icon %@", show ? @"shown" : @"hidden");
}

- (void)presentBar {
    if (![self barEnabled]) return;
    SEL selector = NSSelectorFromString(@"presentSystemModalTouchBar:placement:systemTrayItemIdentifier:");
    if (![NSTouchBar respondsToSelector:selector]) return;
    // 托盘标识和 Control Strip 图标对应
    ((void (*)(id, SEL, NSTouchBar *, NSInteger, NSTouchBarItemIdentifier))objc_msgSend)([NSTouchBar class], selector, self.bar, 0, kControlStripItem);
    self.presented = YES;
    self.userCollapsed = NO;
    self.lastPresentAt = [NSDate timeIntervalSinceReferenceDate];
    [self syncControlStripPresence];
}

- (void)dismissBar {
    // 系统模态条已经不可见时不再重复调用私有接口；
    // 用 KVC 读 visible，覆盖 presented 状态和实际可见性不同步的情况
    BOOL visible = [[self.bar valueForKey:@"visible"] boolValue];
    if (!self.presented && !visible) return;

    self.dismissingBarInternally = YES;
    SEL selector = NSSelectorFromString(@"dismissSystemModalTouchBar:");
    if ([NSTouchBar respondsToSelector:selector]) {
        ((void (*)(id, SEL, NSTouchBar *))objc_msgSend)([NSTouchBar class], selector, self.bar);
    }
    if (self.presented) Log(@"bar dismissed by app");
    self.presented = NO;
    self.dismissingBarInternally = NO;
}

// 用户点系统关闭箱（或按 Esc）只做“最小化”：控制条隐藏，主开关和右侧图标保持不变
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (object == self.bar && [keyPath isEqualToString:@"visible"]) {
        BOOL visible = [change[NSKeyValueChangeNewKey] boolValue];
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        Log(@"bar visible=%d (presented=%d)", visible, self.presented);
        if (!visible && self.presented && !self.dismissingBarInternally && self.hasMedia &&
            [NSApp isActive] && now - self.lastPresentAt > 1.0) {
            // 只有本应用在前台时才可能是用户点了关闭箱；
            // 切到别的应用、按 Fn、锁屏等导致的隐藏不算
            self.presented = NO;
            self.userCollapsed = YES;
            // 主开关仍是勾选状态，图标常驻；点图标即可恢复
            [self syncControlStripPresence];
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
    for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
        if ([app.bundleIdentifier isEqualToString:bundleID]) {
            return YES;
        }
    }
    return NO;
}

- (void)workspaceApplicationActivated:(NSNotification *)notification {
    NSRunningApplication *app = notification.userInfo[NSWorkspaceApplicationKey];
    NSString *bundleID = app.bundleIdentifier;
    if (!BrowserInfo(bundleID)) return;
    if ([bundleID isEqualToString:self.activeBrowserBundleID]) return;
    self.activeBrowserBundleID = bundleID;
    self.lastPageSyncAt = 0;
    Log(@"active browser: %@", BrowserInfo(bundleID)[@"name"]);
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
        BOOL changed = !self.nowPlayingSourceKnown ||
                       ![self.nowPlayingSourceBrowserBundleID isEqualToString:browser];
        self.nowPlayingSourceMissCount = 0;
        self.nowPlayingSourceKnown = YES;
        self.nowPlayingSourceBrowserBundleID = browser;
        self.nowPlayingSourceAppBundleID = appBundle;
        if (changed) {
            Log(@"now playing source: %@ (bundle=%@ parent=%@ app=%@)",
                browser ?: @"non-browser", bundle ?: @"-", parent ?: @"-", appBundle ?: @"-");
        }
        [self refreshControlAvailability];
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

- (BOOL)browserMediaSource {
    if (self.nowPlayingSourceKnown) return self.nowPlayingSourceBrowserBundleID.length > 0;
    return [self frontmostBrowserBundleID] != nil;
}

// 非浏览器媒体（音乐、播客）不让倍速/上下集误导用户；直播等无时长媒体禁用快进快退
- (void)refreshControlAvailability {
    BOOL browser = self.hasMedia && [self browserMediaSource];
    BOOL seek = self.hasMedia && self.duration > 0;
    BOOL changed = browser != self.browserControlsEnabled || seek != self.seekControlsEnabled;

    self.browserControlsEnabled = browser;
    self.seekControlsEnabled = seek;
    if (changed) {
        self.prevButton.enabled = browser;
        self.nextButton.enabled = browser;
        self.speedButton.enabled = browser;
        self.backButton.enabled = seek;
        self.forwardButton.enabled = seek;
        self.popoverPrevButton.enabled = browser;
        self.popoverNextButton.enabled = browser;
        self.popoverSpeedButton.enabled = browser;
        Log(@"controls: browser=%d seek=%d", browser, seek);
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
    NSString *frontmost = [[NSWorkspace sharedWorkspace] frontmostApplication].bundleIdentifier ?: @"";
    if ([frontmost isEqualToString:target]) return YES;
    // 打开菜单栏面板时本应用会成为前台，这时仍应读取目标浏览器的当前标签页
    return self.popover.isShown && [frontmost isEqualToString:NSBundle.mainBundle.bundleIdentifier];
}

- (void)poll {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    self.lastPollAt = now;
    [self requestNowPlayingInfo];

    // 来源变化很少：有通知时只在应用变更后或兜底超时后查询
    NSTimeInterval sourceInterval = self.notificationsActive ? 20.0 : (self.hasMedia ? 5.0 : 10.0);
    if (self.sourceQueryRequested || now - self.lastSourceQueryAt >= sourceInterval) {
        self.sourceQueryRequested = NO;
        self.lastSourceQueryAt = now;
        [self refreshNowPlayingSource];
    }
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
    getInfo(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^(CFDictionaryRef info) {
        NSDictionary *dict = info ? (__bridge NSDictionary *)info : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.infoQueryGeneration) return;
            self.infoQueryInFlight = NO;
            [self applyNowPlaying:dict];
        });
    });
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
        // 媒体状态变化后立即恢复暂停探测频率
        self.pausedProbeInterval = 5.0;
        if (sourceMayHaveChanged) self.sourceQueryRequested = YES;
        if (self.notificationPollPending) return;
        self.notificationPollPending = YES;
        NSTimeInterval since = [NSDate timeIntervalSinceReferenceDate] - self.lastPollAt;
        NSTimeInterval delay = MAX(0.12, 0.5 - since);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            self.notificationPollPending = NO;
            [self poll];
        });
    });
}

- (NSTimeInterval)desiredPollInterval {
    if (self.popover.isShown) return 1.0;
    if (self.presented && self.hasMedia) return self.playing ? 2.0 : 4.0;
    return 5.0;
}

- (void)timerTick {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - self.lastPollAt >= [self desiredPollInterval]) {
        [self poll];
    }
}

- (void)applyNowPlaying:(NSDictionary *)dict {
    double duration = [dict[@"kMRMediaRemoteNowPlayingInfoDuration"] doubleValue];
    double elapsed = [dict[@"kMRMediaRemoteNowPlayingInfoElapsedTime"] doubleValue];
    double rate = [dict[@"kMRMediaRemoteNowPlayingInfoPlaybackRate"] doubleValue];
    NSDate *timestamp = dict[@"kMRMediaRemoteNowPlayingInfoTimestamp"];
    NSString *title = dict[@"kMRMediaRemoteNowPlayingInfoTitle"];
    if (!isfinite(duration) || duration < 0) duration = 0;
    if (!isfinite(elapsed) || elapsed < 0) elapsed = 0;
    if (!isfinite(rate)) rate = 0;

    // 直播和部分站点不给时长：只要有标题就保留控制条，避免把正在播放的会话当成已结束
    BOOL hasMedia = duration > 0 || title.length > 0;
    self.hasMedia = hasMedia;
    BOOL browserAllows = ![self browserOnly] || [self browserIsFrontmost];

    if (!hasMedia) {
        // 播放结束或浏览器已退出：立即清掉缓存，避免面板继续显示上一个视频
        self.titleText = nil;
        self.artworkImage = nil;
        self.artworkFingerprint = 0;
        self.artworkIdentifier = nil;
        self.fetchedArtworkTitle = nil;
        self.lastArtworkAttemptAt = 0;
        self.artworkGeneration += 1;
        self.pagePlaying = NO;
        self.duration = 0;
        self.position = 0;
        // 没有媒体时播放按钮应回到 play 图标，避免保留上一个视频的暂停状态
        self.playing = NO;
        self.lastPlaying = NO;
        [self updatePlayButtonState];
        [self refreshControlAvailability];
        if (self.popover.isShown) {
            [self updatePopover];
        }
        // 偶发一次拿不到媒体信息不撤下，连续 3 次才认为播放结束
        self.missCount += 1;
        if (self.missCount >= 3) {
            [self dismissBar];
            // 播放结束后清掉最小化状态，下一个视频还能自动展开
            if (self.userCollapsed) Log(@"minimized state reset (media ended)");
            self.userCollapsed = NO;
        }
        return;
    }

    if (!browserAllows) {
        [self dismissBar];
        return;
    }
    self.missCount = 0;

    if (![self barEnabled]) {
        // 主开关关闭：触控栏保持干净，但面板数据继续更新
        [self dismissBar];
    } else if (!self.presented && !self.userCollapsed) {
        [self presentBar];
        Log(@"bar presented");
    }

    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    BOOL justSought = self.lastSeekAt > 0 && (now - self.lastSeekAt) < 1.0;
    double position;
    if (justSought) {
        // 刚 seek 过：系统可能还回传旧 elapsed，先用本地目标位置平滑推进
        position = self.seekTarget + (rate > 0 ? (now - self.lastSeekAt) * rate : 0);
    } else {
        position = elapsed;
        if (rate > 0 && timestamp) {
            position += -[timestamp timeIntervalSinceNow] * rate;
        }
    }
    if (duration > 0 && position > duration) position = duration;
    if (position < 0) position = 0;
    self.position = position;
    self.duration = duration;
    [self refreshControlAvailability];
    BOOL wasPlaying = self.playing;
    // 用户刚点过播放/暂停：1.5 秒内保留乐观状态，等系统回传后再修正
    BOOL justToggled = self.lastPlayToggleAt > 0 && (now - self.lastPlayToggleAt) < 1.5;
    if (!justToggled) {
        if (rate > 0) {
            self.playing = YES;
        } else {
            // 部分网站（如抖音自动播放）系统会一直报 0，先用页面状态兜底
            self.playing = self.pagePlaying;
        }
    }
    if (wasPlaying != self.playing) self.pausedProbeInterval = 5.0;

    // 播放中定时反读页面倍速，让触控栏显示跟页面同步；
    // rate == 0 的站点同一份页面状态也用来修正播放/暂停。
    // 只在目标浏览器前台（或本应用面板打开）时执行，避免查询无关的后台页面
    if (self.presented && [self pageSyncEnabled] && [self pageControlIsFrontmost] && (self.playing || rate == 0)) {
        NSTimeInterval interval;
        if (rate == 0) {
            // 抖音类站点系统恒报 0：播放中用 3 秒确认状态，暂停后逐次退避到 30 秒
            interval = self.playing ? 3.0 : self.pausedProbeInterval;
        } else {
            interval = 2.0;
        }
        if (now - self.lastPageSyncAt > interval) {
            self.lastPageSyncAt = now;
            [self syncPageStateFromCurrentTab:(rate == 0)];
        }
    }

    NSString *artworkId = dict[@"kMRMediaRemoteNowPlayingInfoArtworkIdentifier"];
    BOOL mediaChanged = (title.length && ![title isEqualToString:self.titleText]) ||
                        (artworkId.length && ![artworkId isEqualToString:self.artworkIdentifier]);
    // 换到新视频时也解除最小化，避免一次最小化后整场会话都不再出现
    if (self.userCollapsed && title.length && self.titleText.length &&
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
        self.pausedProbeInterval = 5.0;
        self.popoverArtwork.image = nil;
    }
    if (title.length) {
        self.titleText = title;
    }
    if (artworkId.length) {
        self.artworkIdentifier = artworkId;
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
    if (self.popover.isShown) {
        [self fetchArtworkIfNeeded];
        [self updatePopover];
    }
}

#pragma mark - Actions

- (void)togglePlayPause:(id)sender {
    SendMediaCommand(2, nil);
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    // 立刻本地翻转图标，避免等系统回传状态造成延迟
    self.playing = !self.playing;
    self.pagePlaying = self.playing;
    self.lastPlaying = self.playing;
    self.lastPlayToggleAt = now;
    self.pausedProbeInterval = 5.0;
    [self updatePlayButtonState];
    if (self.popover.isShown) {
        [self updatePopover];
    }
}

- (void)skip10:(NSButton *)sender {
    double target = self.position + sender.tag * 10.0;
    if (target < 0) target = 0;
    if (target > self.duration) target = self.duration;
    [self seekTo:target];
}

- (void)seekTo:(double)target {
    // 直播等没有时长的媒体不能快进快退，避免跳到 0
    if (self.duration <= 0) return;
    NSString *key = PlaybackPositionOptionKey();
    SendMediaCommand(24, @{ key: @(target) });
    self.position = target;
    self.seekTarget = target;
    self.lastSeekAt = [NSDate timeIntervalSinceReferenceDate];
    if (self.popover.isShown) {
        [self updatePopover];
    }
}

- (void)cycleSpeed:(id)sender {
    // 全标签页模式先跳过暂停的视频，只改正在播放的那个；都没有播放时再回退当前标签
    [self runBrowserJS:PickerJS(SpeedCycleAction(YES)) allTabs:YES userInitiated:YES completion:^(NSString *result) {
        Log(@"cycleSpeed -> %@", result ?: @"(nil)");
        if (!result.length || [result isEqualToString:@"none"]) return;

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
    [self runBrowserJS:PickerJS(SpeedSetAction(rate, YES)) allTabs:YES userInitiated:YES completion:^(NSString *result) {
        Log(@"setSpeedPreset %g -> %@", rate, result ?: @"(nil)");
        if (!result.length || [result isEqualToString:@"none"]) return;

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
                 "          if r contains \"|playing|\" then return r\n"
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
                 "              if r contains \"|playing|\" then return r\n"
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
             "          if r contains \"|playing|\" then return r\n"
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
             "              if r contains \"|playing|\" then return r\n"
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

- (void)runBrowserJS:(NSString *)js
             allTabs:(BOOL)allTabs
       userInitiated:(BOOL)userInitiated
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
        NSAppleScript *script = [[NSAppleScript alloc] initWithSource:source];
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

    // 浏览器没有 AppleScript JavaScript 通道：记下来，之后只走系统媒体命令
    if ([lower containsString:@"expected"] || [lower containsString:@"doesn’t understand"] ||
        [lower containsString:@"doesn't understand"] || [lower containsString:@"can’t get"] ||
        [lower containsString:@"can't get"] || [lower containsString:@"syntax error"] ||
        [lower containsString:@"not supported"] || [lower containsString:@"unsupported"] ||
        [lower containsString:@"预期"] || [lower containsString:@"預期"] ||
        [lower containsString:@"不理解"] || [lower containsString:@"不能获得"] ||
        [lower containsString:@"不能獲得"] || [lower containsString:@"无法获得"] ||
        [lower containsString:@"無法獲得"] || [lower containsString:@"无法取得"] ||
        [lower containsString:@"無法取得"] || [lower containsString:@"语法错误"] ||
        [lower containsString:@"語法錯誤"] || [lower containsString:@"不支持"] ||
        [lower containsString:@"不支援"]) {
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
        NSImage *image = ThumbnailImageFromData(data, 256);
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
        [ArtworkSession() downloadTaskWithRequest:request completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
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
            NSImage *image = ThumbnailImageFromData(data, 256);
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

// 反读当前标签页的倍速和播放状态；rate == 0 的站点靠它修正播放/暂停
- (void)syncPageStateFromCurrentTab:(BOOL)usePagePlaying {
    if (self.pageStateSyncInFlight) return;
    self.pageStateSyncInFlight = YES;
    NSUInteger generation = self.artworkGeneration;
    [self runBrowserJS:PageStateJS() allTabs:NO userInitiated:NO completion:^(NSString *result) {
        self.pageStateSyncInFlight = NO;
        if (generation != self.artworkGeneration) return;
        if (!result) {
            // JS 通道不可用（如未允许 Apple 事件 JS）：降低重试频率，避免日志刷屏
            self.lastPageSyncAt = [NSDate timeIntervalSinceReferenceDate] + 30.0;
            return;
        }
        if (!result.length || [result isEqualToString:@"none"]) return;
        BOOL changed = [self applyPageStateResult:result usePagePlaying:usePagePlaying];
        if (usePagePlaying) {
            // 暂停探测没有变化就逐次退避，最多 30 秒；有变化立即恢复 5 秒
            self.pausedProbeInterval = changed ? 5.0 : MIN(self.pausedProbeInterval * 2.0, 30.0);
        }
    }];
}

- (BOOL)applyPageStateResult:(NSString *)result usePagePlaying:(BOOL)usePagePlaying {
    NSArray<NSString *> *parts = [result componentsSeparatedByString:@"|"];
    if (parts.count < 3) return NO;

    BOOL changed = NO;
    double value = [parts[0] doubleValue];
    if (value > 0 && fabs(value - self.rate) >= 0.01) {
        Log(@"rate sync: %@", result);
        [self updateRateFromResult:result];
        changed = YES;
    }

    if (!usePagePlaying) return changed;
    BOOL playing = [parts[1] isEqualToString:@"playing"];
    if (playing == self.pagePlaying) return changed;
    // 用户刚点过播放/暂停，先保留乐观图标，避免页面状态回传慢造成闪烁
    if ([NSDate timeIntervalSinceReferenceDate] - self.lastPlayToggleAt < 1.5) return changed;

    self.pagePlaying = playing;
    self.playing = playing;
    self.lastPlaying = playing;
    [self updatePlayButtonState];
    if (self.popover.isShown) {
        [self updatePopover];
    }
    Log(@"page playing=%@", playing ? @"yes" : @"no");
    return YES;
}

// 从页面读取真实播放倍速，修正手动调整后组件显示不同步的问题
- (void)syncRateFromPage {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSString *key = [NSString stringWithFormat:@"%@|%@", self.titleText ?: @"",
                     self.nowPlayingSourceBrowserBundleID ?: @""];
    if (now - self.lastRateScanAt < 5.0 && [key isEqualToString:self.lastRateScanKey]) return;
    self.lastRateScanAt = now;
    self.lastRateScanKey = key;

    NSUInteger generation = self.artworkGeneration;
    [self runBrowserJS:PickerJS(@"") allTabs:YES userInitiated:NO completion:^(NSString *result) {
        if (generation != self.artworkGeneration) return;
        if (!result.length || [result isEqualToString:@"none"]) return;
        double value = [[result componentsSeparatedByString:@"|"].firstObject doubleValue];
        if (value <= 0) return;
        Log(@"rate sync: %@", result);
        if (fabs(value - self.rate) < 0.01) return;

        [self updateRateFromResult:result];
    }];
}

- (void)updateRateFromResult:(NSString *)result {
    double value = [[result componentsSeparatedByString:@"|"].firstObject doubleValue];
    if (value <= 0) return;
    NSString *text = [NSString stringWithFormat:@"%gx", value];
    self.rate = value;
    self.speedText = text;
    self.lastRateScanAt = [NSDate timeIntervalSinceReferenceDate];
    self.lastRateScanKey = [NSString stringWithFormat:@"%@|%@", self.titleText ?: @"",
                            self.nowPlayingSourceBrowserBundleID ?: @""];
    if (self.speedButton) {
        self.speedButton.title = text;
    }
    if (self.popover.isShown) {
        [self updatePopover];
    }
}

- (void)switchEpisode:(NSButton *)sender {
    BOOL forward = sender.tag > 0;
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
    NSString *source = BrowserTabScript(appName, dialect, self.titleText ?: @"", js);
    dispatch_async(self.focusTabQueue, ^{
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
            if (!clicked) {
                SendMediaCommand(forward ? 4 : 5, nil);
            }
        });
    });
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    Log(@"app became active (enabled=%d minimized=%d presented=%d)",
        [self barEnabled], self.userCollapsed, self.presented);
    self.pausedProbeInterval = 5.0;
    // 激活应用时系统可能把已经 dismiss 的系统模态条重新挂回来；
    // 主开关关闭或用户已最小化时再压一次，保证左键开面板不会带出控制条
    if (![self barEnabled] || self.userCollapsed) {
        [self dismissBar];
    }
}

- (void)applicationDidResignActive:(NSNotification *)notification {
    // 面板关闭、焦点回到浏览器时再压一次，避免系统模态条在失焦瞬间残留
    if (![self barEnabled] || self.userCollapsed) {
        [self dismissBar];
    }
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    if (self.notificationsActive) {
        MRUnregisterNotificationsFn unregisterFn =
            (MRUnregisterNotificationsFn)MediaRemoteSymbol("MRMediaRemoteUnregisterForNowPlayingNotifications");
        if (unregisterFn) unregisterFn();
        [[NSNotificationCenter defaultCenter] removeObserver:self];
        self.notificationsActive = NO;
    }
    [self dismissBar];
    if (self.controlStripItem) {
        SEL removeSelector = NSSelectorFromString(@"removeSystemTrayItem:");
        if ([NSTouchBarItem respondsToSelector:removeSelector]) {
            ((void (*)(id, SEL, NSTouchBarItem *))objc_msgSend)([NSTouchBarItem class], removeSelector, self.controlStripItem);
        }
        SetControlStripPresence(kControlStripItem, NO);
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
