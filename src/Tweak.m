#import <UIKit/UIKit.h>
#import <MediaPlayer/MediaPlayer.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>

/*
 * ssts 文稿浮层（自签 dylib，非越狱）
 * 设计原则：零 swizzle。只用公开 API 轮询，最大程度抗 App 升级。
 *   1) MPNowPlayingInfoCenter.nowPlayingInfo —— 同进程可读，App 为后台播放必然设置
 *   2) 插件写下的 script_<itemId>.json   —— 文稿数据源
 * 浮层自身不参与 hitTest，绝不遮挡宿主按钮。
 */

static UIWindow *gWindow = nil;
static UILabel *gLabel = nil;
static NSTimer *gTimer = nil;
static NSArray<NSDictionary *> *gLines = nil;   // @[@{@"t": ms, @"x": text}]
static NSString *gCachePath = nil;

static double gBase = 0;        // 上次采到的播放位置（秒）
static double gBaseAt = 0;      // 采集时刻（CACurrentMediaTime）
static double gRate = 1.0;
static double gDur = 0;
static double gLastElapsed = -1;   // 上一次见到的 elapsed，用来判断宿主有没有重推
static double gLastElapsedAt = 0;  // elapsed 上次变化的时刻
static NSString *gTrackKey = nil;  // 曲目标识（title|artist|dur），变了就是换集/换书
static BOOL gForceScan = NO;       // 换集/换书时立刻重扫缓存
static NSInteger gCurIdx = -1;
static NSInteger gClockFixes = 0;  // 对表次数（只在诊断模式下显示）

/* 显示策略：默认「没有文稿就彻底不显示」。三指双击切到常显诊断模式，
 * 状态写进 NSUserDefaults，杀掉 App 也保留。 */
static BOOL gAlwaysShow = NO;
static BOOL gGestureDone = NO;
static double gCacheMTime = 0;

/* 浮层位置（归一化中心点，0~1）。长按拖动后写进 NSUserDefaults，重启也保留。 */
static CGFloat gPosX = 0.5;
static CGFloat gPosY = 0.50;   // 默认摆在屏幕中线偏上，别压住下面那排播放按钮
static BOOL gDragging = NO;

/* 带内边距的 UILabel：直接给 UILabel 设背景色时文字会贴边，圆角也不好看。
 * UIEdgeInsets 是 4 个独立标量，必须平铺写，用 {{a,b},{c,d}} 会被当成两个标量
 * 的越界初始化，只有 top/left 生效，左右边距会变成 0。 */
static const UIEdgeInsets kSDPad = {14.0, 18.0, 16.0, 18.0};   /* top, left, bottom, right */

@interface SDPaddedLabel : UILabel
@end

@implementation SDPaddedLabel
- (void)drawTextInRect:(CGRect)rect {
    CGRect r = UIEdgeInsetsInsetRect(rect, UIEdgeInsetsMake(kSDPad.top, kSDPad.left,
                                                            kSDPad.bottom, kSDPad.right));
    [super drawTextInRect:r];
}
- (CGRect)textRectForBounds:(CGRect)bounds limitedToNumberOfLines:(NSInteger)lines {
    UIEdgeInsets in = UIEdgeInsetsMake(kSDPad.top, kSDPad.left, kSDPad.bottom, kSDPad.right);
    CGRect inner = UIEdgeInsetsInsetRect(bounds, in);
    CGRect r = [super textRectForBounds:inner limitedToNumberOfLines:lines];
    r.origin.x -= in.left;
    r.origin.y -= in.top;
    r.size.width += in.left + in.right;
    r.size.height += in.top + in.bottom;
    return r;
}
@end

static NSString *SDStr(id v) {
    if (!v) return @"";
    if ([v isKindOfClass:NSString.class]) return (NSString *)v;
    return [v description] ?: @"";
}

/* NSDictionary 的 subscript 返回 id，直接发 doubleValue 会让 clang 以为返回 id
 * （指针转 double 报错），必须显式当成 NSNumber。 */
static double SDNum(id v) {
    if ([v isKindOfClass:NSNumber.class]) return [(NSNumber *)v doubleValue];
    if ([v isKindOfClass:NSString.class]) return [(NSString *)v doubleValue];
    return 0;
}

/* 浮层窗口只做「和浮层一样大」的一小块，不再全屏：
 * 全屏透明窗口一旦可交互就会吞掉整个 App 的触摸，缩成小块后只有浮层这一片收触摸，
 * 其余区域完全碰不到我们，宿主怎么点都不受影响。 */
static void SDKPlace(CGFloat w, CGFloat h) {
    if (gDragging || !gLabel || !gWindow) return;
    CGRect b = UIScreen.mainScreen.bounds;
    CGFloat cx = gPosX * b.size.width;
    CGFloat cy = gPosY * b.size.height;
    cx = MAX(w / 2.0 + 8.0, MIN(b.size.width - w / 2.0 - 8.0, cx));
    cy = MAX(h / 2.0 + 8.0, MIN(b.size.height - h / 2.0 - 8.0, cy));
    gWindow.frame = CGRectMake(cx - w / 2.0, cy - h / 2.0, w, h);
    gLabel.frame = CGRectMake(0, 0, w, h);
}

/* 在 App 沙箱里找插件写下的最新文稿缓存。
 * 宿主不公开缓存路径，只能扫；起点限定 Documents / Library，深度限 10，避免扫到音频缓存。 */
static NSString *SDFindLatestScript(void) {
    NSString *home = NSHomeDirectory();
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray *stack = [NSMutableArray array];
    for (NSString *sub in @[@"Documents", @"Library", @"tmp"]) {
        NSString *p = [home stringByAppendingPathComponent:sub];
        if ([fm fileExistsAtPath:p]) [stack addObject:p];
    }
    if (!stack.count) [stack addObject:home];

    NSString *best = nil;
    NSDate *bestDate = nil;
    int guard = 0;

    while (stack.count && guard++ < 3000) {
        NSString *dir = stack.lastObject;
        [stack removeLastObject];
        NSArray *items = [fm contentsOfDirectoryAtPath:dir error:NULL];
        for (NSString *it in items) {
            if ([it hasPrefix:@"."]) continue;
            NSString *full = [dir stringByAppendingPathComponent:it];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:full isDirectory:&isDir]) continue;
            if (isDir) {
                /* 音频分块缓存目录会有上万个条目，直接跳过 */
                if ([it isEqualToString:@"lite_new_player_cache"]) continue;
                if ([it isEqualToString:@"com.apple.nsurlsessiond"]) continue;
                if (full.pathComponents.count < 12) [stack addObject:full];
                continue;
            }
            if (![it hasPrefix:@"script_"] || ![it hasSuffix:@".json"]) continue;
            NSDate *d = [fm attributesOfItemAtPath:full error:NULL][NSFileModificationDate];
            if (!bestDate || [d compare:bestDate] == NSOrderedDescending) {
                bestDate = d; best = full;
            }
        }
    }
    return best;
}

static void SDLoadScript(NSString *path) {
    if (!path) { gLines = nil; return; }
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) { gLines = nil; return; }
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![obj isKindOfClass:NSDictionary.class]) { gLines = nil; return; }
    id lines = ((NSDictionary *)obj)[@"lines"];
    if (![lines isKindOfClass:NSArray.class] || [lines count] == 0) { gLines = nil; return; }
    gLines = lines;
    gCurIdx = -1;
}

/* 当前播放位置：nowPlayingInfo 只在状态变化时刷新，暂停时不走，
 * 所以要用 base + 经过时间 * rate 自己推。 */
static double SDCurrentTime(void) {
    double now = CACurrentMediaTime();
    return gBase + (now - gBaseAt) * (gRate > 0 ? gRate : 0);
}

static NSInteger SDIndexAt(double t) {
    if (!gLines.count) return -1;
    double ms = t * 1000.0;
    NSInteger idx = 0;
    for (NSInteger i = 0; i < (NSInteger)gLines.count; i++) {
        double st = SDNum(gLines[i][@"t"]);
        if (st <= ms) idx = i; else break;
    }
    return idx;
}

static void SDRender(void) {
    if (!gLabel) return;

    /* 没有文稿就彻底隐藏：不占位、不显示「未就绪」，平时完全看不到这个浮层。
     * 三指双击可切到常显诊断模式（那时没文稿也显示，方便排查）。 */
    if (gLines.count == 0 && !gAlwaysShow) {
        if (!gWindow.hidden) gWindow.hidden = YES;
        return;
    }
    if (gWindow.hidden) gWindow.hidden = NO;

    NSDictionary *info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo ?: @{};
    double dur = SDNum(info[MPMediaItemPropertyPlaybackDuration]);
    double elapsed = SDNum(info[MPNowPlayingInfoPropertyElapsedPlaybackTime]);

    /* 截图实测：宿主在**起播时把 PlaybackRate 写成 0**，只有暂停/恢复之后才补成 1.0。
     * 所以不能拿 rate 当唯一依据，依次看：playbackState → rate → elapsed 是否在动。 */
    MPNowPlayingPlaybackState ps = MPNowPlayingInfoCenter.defaultCenter.playbackState;
    BOOL psKnown = (ps != MPNowPlayingPlaybackStateUnknown);
    id rateObj = info[MPNowPlayingInfoPropertyPlaybackRate];
    BOOL rateKnown = (rateObj != nil);
    double rate = rateKnown ? SDNum(rateObj) : 0.0;

    double now = CACurrentMediaTime();
    BOOL eChanged = (fabs(elapsed - gLastElapsed) > 0.001);
    if (eChanged) { gLastElapsed = elapsed; gLastElapsedAt = now; }

    BOOL playing;
    if (psKnown) {
        playing = (ps == MPNowPlayingPlaybackStatePlaying);
    } else if (rateKnown && rate > 0.01) {
        playing = YES;
    } else {
        /* 两个信号都没有：用「elapsed 在 20 秒内动过」当在播（播放时宿主约 10~15 秒推一次） */
        playing = (now - gLastElapsedAt < 20.0) || eChanged;
    }

    /* 换集 / 换书：宿主会换 elapsed 与曲目标识。标识变了就立刻重扫缓存并重新对表，
     * 解决「从最近播放切另一本书，文稿还停在上一本」。 */
    NSString *key = [NSString stringWithFormat:@"%@|%@|%.1f",
                     SDStr(info[MPMediaItemPropertyTitle]),
                     SDStr(info[MPMediaItemPropertyArtist]), dur];
    if (![key isEqualToString:gTrackKey]) {
        gTrackKey = key;
        gForceScan = YES;
        gLastElapsed = -1;         // 让下面的 fresh 判定成立
        gBase = elapsed; gBaseAt = now;
    }

    /* 校准基准。宿主只在暂停 / 拖动 / 换集时重推 elapsed，
     * 用「elapsed 变了」判断有没有新数据，不能按时间周期强行对表。 */
    if (dur > 0) gDur = dur;
    BOOL fresh = (rate != gRate) || eChanged;
    if (fresh) {
        double guess = SDCurrentTime();          /* 用旧基准推出的当前位置 */
        /* 明显落后的值说明宿主给的是陈旧数据，丢弃继续自推；
         * 暂停、前跳、以及基本吻合的更新都采纳。 */
        if (!playing || elapsed >= guess - 2.0) {
            gBase = elapsed;
            gBaseAt = now;
            gClockFixes++;
        }
    }
    gRate = playing ? (rate > 0.01 ? rate : 1.0) : 0.0;

    double t = SDCurrentTime();
    CGRect b = UIScreen.mainScreen.bounds;
    CGFloat maxW = b.size.width - 28;

    /* 只画正文：标题、集名、时间、条数一概不显示。
     * 当前句用亮橙 + 加粗 + 大一号，前后句压暗，一眼就能分开。 */
    if (gLines.count == 0) {
        NSString *msg = info.count ? @"等待文稿…" : @"等待播放信息…";
        if (gAlwaysShow) {
            msg = [msg stringByAppendingFormat:@"\ne=%.1f  r=%.2f%@  fix=%ld  %lu 行  %@",
                   elapsed, rate, rateKnown ? @"" : @"(缺)", (long)gClockFixes,
                   (unsigned long)gLines.count, [gCachePath lastPathComponent] ?: @"无缓存"];
        }
        gLabel.attributedText = [[NSAttributedString alloc] initWithString:msg attributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:15 weight:UIFontWeightMedium],
            NSForegroundColorAttributeName: [UIColor colorWithWhite:1.0 alpha:0.70]
        }];
        CGSize f0 = [gLabel sizeThatFits:CGSizeMake(maxW, CGFLOAT_MAX)];
        CGFloat w0 = MIN(maxW, f0.width);
        SDKPlace(w0, f0.height);
        return;
    }

    NSInteger idx = SDIndexAt(t);
    gCurIdx = idx;
    NSInteger cnt = (NSInteger)gLines.count;
    /* 显示 5 行（当前句 + 前后各 2 句），字号压小，一屏能读到的上下文更多 */
    NSInteger from = MAX(0, idx - 2), to = MIN(cnt - 1, idx + 2);

    NSMutableAttributedString *as = [[NSMutableAttributedString alloc] init];
    for (NSInteger i = from; i <= to; i++) {
        BOOL cur = (i == idx);
        NSMutableParagraphStyle *pstyle = [[NSMutableParagraphStyle alloc] init];
        pstyle.lineSpacing = 4;
        pstyle.paragraphSpacing = cur ? 5 : 1;
        pstyle.alignment = NSTextAlignmentLeft;
        NSDictionary *a = @{
            NSFontAttributeName: cur ? [UIFont systemFontOfSize:19 weight:UIFontWeightBold]
                                     : [UIFont systemFontOfSize:16 weight:UIFontWeightRegular],
            NSForegroundColorAttributeName: cur
                ? [UIColor colorWithRed:1.0 green:0.78 blue:0.26 alpha:1.0]
                : [UIColor colorWithWhite:1.0 alpha:0.42],
            NSParagraphStyleAttributeName: pstyle
        };
        [as appendAttributedString:[[NSAttributedString alloc] initWithString:SDStr(gLines[i][@"x"])
                                                                  attributes:a]];
        if (i < to) {
            [as appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:a]];
        }
    }
    /* 诊断模式下在底部加一行小字：t=自推位置 e=宿主给的 elapsed r=倍速 ps=播放状态
     * fix=对表次数 行=当前行/总行 缓存=文件名尾号（对不上就是读了别的集）。 */
    if (gAlwaysShow) {
        NSString *fn = [gCachePath lastPathComponent] ?: @"无缓存";
        if (fn.length > 14) fn = [fn substringFromIndex:fn.length - 14];
        NSString *dbg = [NSString stringWithFormat:
                         @"\nt=%.1f e=%.1f r=%.2f%@ ps=%ld 播放=%d fix=%ld %ld/%ld %@",
                         t, elapsed, rate, rateKnown ? @"" : @"缺", (long)ps, (int)playing,
                         (long)gClockFixes, (long)(idx + 1), (long)cnt, fn];
        [as appendAttributedString:[[NSAttributedString alloc] initWithString:dbg attributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:10],
            NSForegroundColorAttributeName: [UIColor colorWithWhite:1.0 alpha:0.55]
        }]];
    }
    gLabel.attributedText = as;

    /* 宽度固定成 maxW 再量高度：如果按 fit.width 收窄，文字会按更窄的宽度重排，
     * 行数变多、高度算少，最后一句会被裁掉。 */
    CGSize fit = [gLabel sizeThatFits:CGSizeMake(maxW, CGFLOAT_MAX)];
    SDKPlace(maxW, fit.height);
}

/* 拖动：浮层窗口和浮层一样大，所以直接在窗口里 pan 就是在拖浮层。
 * 不需要长按，按住就能拖 —— 手指落点本来就在浮层上，抢不到别人的触摸。 */
static CGPoint gDragCenter0 = {0, 0};   // 起手时窗口中心

@interface SDDragTarget : NSObject
@end

@implementation SDDragTarget
- (void)sdPan:(UIPanGestureRecognizer *)g {
    if (!gWindow) return;
    UIGestureRecognizerState st = g.state;
    if (st == UIGestureRecognizerStateBegan) {
        gDragging = YES;
        gDragCenter0 = gWindow.center;
        return;
    }
    if (st == UIGestureRecognizerStateChanged) {
        CGPoint d = [g translationInView:g.view];
        gWindow.center = CGPointMake(gDragCenter0.x + d.x, gDragCenter0.y + d.y);
        return;
    }
    if (st == UIGestureRecognizerStateEnded || st == UIGestureRecognizerStateCancelled) {
        gDragging = NO;
        CGRect b = UIScreen.mainScreen.bounds;
        gPosX = gWindow.center.x / MAX(1.0, b.size.width);
        gPosY = gWindow.center.y / MAX(1.0, b.size.height);
        NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
        [u setDouble:gPosX forKey:@"sstsdocCx"];
        [u setDouble:gPosY forKey:@"sstsdocCy"];
        SDRender();     // 收手后按新位置重摆（顺便触发边界夹取）
    }
}
@end

static SDDragTarget *gDragTarget = nil;

/* 三指双击切换「常显诊断模式」。手势挂在宿主 keyWindow 上：
 * 浮层只有自己那一块吃触摸，其余全部点穿，所以这个手势和宿主操作不冲突。 */
@interface SDGestureTarget : NSObject
@end

@implementation SDGestureTarget
- (void)sdToggle:(UITapGestureRecognizer *)g {
    gAlwaysShow = !gAlwaysShow;
    [NSUserDefaults.standardUserDefaults setBool:gAlwaysShow forKey:@"sstsdocOverlayAlways"];
    if (gWindow) gWindow.hidden = (!gAlwaysShow && gLines.count == 0);
    SDRender();
}
@end

static SDGestureTarget *gGestureTarget = nil;

static void SDInstallGesture(void) {
    UIWindow *kw = nil;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.isKeyWindow) { kw = w; break; }
    }
    if (!kw) return;

    /* 三指双击：切常显诊断模式 */
    BOOL hasTap = NO;
    for (UIGestureRecognizer *gr in kw.gestureRecognizers) {
        if ([gr isKindOfClass:UITapGestureRecognizer.class]) {
            UITapGestureRecognizer *t = (UITapGestureRecognizer *)gr;
            if (t.numberOfTouchesRequired == 3 && t.numberOfTapsRequired == 2) { hasTap = YES; break; }
        }
    }
    if (!hasTap) {
        if (!gGestureTarget) gGestureTarget = [SDGestureTarget new];
        UITapGestureRecognizer *t = [[UITapGestureRecognizer alloc] initWithTarget:gGestureTarget
                                                                          action:@selector(sdToggle:)];
        t.numberOfTouchesRequired = 3;
        t.numberOfTapsRequired = 2;
        t.cancelsTouchesInView = NO;      /* 不影响宿主原有手势识别 */
        [kw addGestureRecognizer:t];
    }
    gGestureDone = YES;
}

static void SDTick(void) {
    /* 每 1 秒重扫一次：换集后插件会写新的 script_<itemId>.json。
     * 路径变了、mtime 变了、或宿主刚换了曲目（gForceScan）才重新解析。 */
    static double lastScan = 0;
    double now = CACurrentMediaTime();
    if (now - lastScan > 1.0) {
        BOOL force = gForceScan;
        gForceScan = NO;
        lastScan = now;
        NSString *p = SDFindLatestScript();
        double mt = 0;
        if (p) {
            NSDate *d = [NSFileManager.defaultManager attributesOfItemAtPath:p error:NULL][NSFileModificationDate];
            if (d) mt = d.timeIntervalSince1970;
        }
        if (!p) {
            if (gCachePath) { gCachePath = nil; gCacheMTime = 0; gLines = nil; }
        } else if (force || ![p isEqualToString:gCachePath] || fabs(mt - gCacheMTime) > 0.05) {
            gCachePath = p;
            gCacheMTime = mt;
            SDLoadScript(p);
        }
    }
    if (!gGestureDone) SDInstallGesture();
    SDRender();
}

static void SDSetup(void) {
    if (gWindow) return;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    gAlwaysShow = [ud boolForKey:@"sstsdocOverlayAlways"];
    /* 位置版本：老版本存的是「全屏窗口里的坐标」，语义变了，读到旧值就丢掉重来 */
    if ([ud integerForKey:@"sstsdocPosVer"] >= 2 && [ud objectForKey:@"sstsdocCy"]) {
        gPosX = [ud doubleForKey:@"sstsdocCx"];
        gPosY = [ud doubleForKey:@"sstsdocCy"];
    }
    [ud setInteger:2 forKey:@"sstsdocPosVer"];

    UIWindowScene *scene = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:UIWindowScene.class] &&
            s.activationState == UISceneActivationStateForegroundActive) {
            scene = (UIWindowScene *)s;
            break;
        }
    }
    if (!scene) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ SDSetup(); });
        return;
    }

    gWindow = [[UIWindow alloc] initWithWindowScene:scene];
    gWindow.windowLevel = UIWindowLevelNormal + 1;
    gWindow.backgroundColor = UIColor.clearColor;
    /* 关键：窗口尺寸 = 浮层尺寸（在 SDKPlace 里同步）。
     * 全屏透明窗口一旦可交互就会吞掉整个 App 的触摸，缩成一小块后只有浮层这一片收触摸，
     * 其余区域根本碰不到我们。拖动就是在这个小窗口里 pan。 */
    gWindow.userInteractionEnabled = YES;

    UIViewController *vc = [UIViewController new];
    UIView *root = [UIView new];
    root.frame = gWindow.bounds;
    root.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    root.backgroundColor = UIColor.clearColor;
    root.userInteractionEnabled = YES;
    if (!gDragTarget) gDragTarget = [SDDragTarget new];
    UIPanGestureRecognizer *pan =
        [[UIPanGestureRecognizer alloc] initWithTarget:gDragTarget action:@selector(sdPan:)];
    pan.maximumNumberOfTouches = 1;
    [root addGestureRecognizer:pan];
    vc.view = root;
    gWindow.rootViewController = vc;
    /* 一开始没有文稿就先不亮出来，等 SDTick 扫到 script_*.json 再显示 */
    gWindow.hidden = (gLines.count == 0 && !gAlwaysShow);

    gLabel = [[SDPaddedLabel alloc] initWithFrame:CGRectZero];
    gLabel.numberOfLines = 0;
    gLabel.font = [UIFont systemFontOfSize:20];
    gLabel.textColor = UIColor.whiteColor;
    gLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    gLabel.layer.cornerRadius = 14;
    gLabel.clipsToBounds = YES;
    gLabel.textAlignment = NSTextAlignmentLeft;
    gLabel.text = @"文稿浮层已挂载";
    [vc.view addSubview:gLabel];

    gTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) {
        SDTick();
    }];
    [[NSRunLoop mainRunLoop] addTimer:gTimer forMode:NSRunLoopCommonModes];
}

__attribute__((constructor)) static void SDEntry(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ SDSetup(); });
}
