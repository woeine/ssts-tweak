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
static NSInteger gCurIdx = -1;
static NSInteger gClockFixes = 0;  // 对表次数（只在诊断模式下显示）

/* 显示策略：默认「没有文稿就彻底不显示」。三指双击切到常显诊断模式，
 * 状态写进 NSUserDefaults，杀掉 App 也保留。 */
static BOOL gAlwaysShow = NO;
static BOOL gGestureDone = NO;
static double gCacheMTime = 0;

/* 浮层位置（归一化中心点，0~1）。长按拖动后写进 NSUserDefaults，重启也保留。 */
static CGFloat gPosX = 0.5;
static CGFloat gPosY = 0.58;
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

/* 浮层窗口的根视图：空白处 hitTest 返回 nil，事件直接落到下面的宿主窗口，
 * 只有浮层本身那一块吃触摸（长按拖动要用）。这样既不影响播放按钮，又能拖动。 */
@interface SDPassView : UIView
@end

@implementation SDPassView
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e {
    UIView *v = [super hitTest:p withEvent:e];
    return (v == self) ? nil : v;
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

/* 按归一化中心点摆浮层。拖动过程中不重摆 —— 否则每 0.5 秒一次的渲染会把它拽回去。 */
static void SDKPlace(CGFloat w, CGFloat h) {
    if (gDragging || !gLabel) return;
    CGRect b = UIScreen.mainScreen.bounds;
    CGFloat cx = gPosX * b.size.width;
    CGFloat cy = gPosY * b.size.height;
    cx = MAX(w / 2.0 + 8.0, MIN(b.size.width - w / 2.0 - 8.0, cx));
    cy = MAX(h / 2.0 + 8.0, MIN(b.size.height - h / 2.0 - 8.0, cy));
    gLabel.frame = CGRectMake(cx - w / 2.0, cy - h / 2.0, w, h);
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
    double rate = SDNum(info[MPNowPlayingInfoPropertyPlaybackRate]);

    /* 校准基准。宿主在播放过程中不会持续刷新 elapsed（它只在暂停 / 拖动 / 换集时重推），
     * 所以只能用「elapsed 的值变了」或「rate 变了」来判断有没有新数据；
     * 绝对不能按时间周期强行对表 —— 那会拿一个过期的 elapsed 把进度反复拉回原位，
     * 表现就是文稿不跟随、暂停一下才跳到正确位置。 */
    if (dur > 0) gDur = dur;
    double now = CACurrentMediaTime();
    BOOL fresh = (rate != gRate) || (fabs(elapsed - gLastElapsed) > 0.001);
    if (fresh) {
        double guess = SDCurrentTime();          /* 用旧基准推出的当前位置 */
        /* 明显落后的值说明宿主给的是陈旧数据，丢弃继续自推；
         * 暂停（rate<=0）、前跳、以及基本吻合的更新都采纳。 */
        if (rate <= 0 || elapsed >= guess - 2.0) {
            gBase = elapsed;
            gBaseAt = now;
            gClockFixes++;
        }
        gLastElapsed = elapsed;
    }
    gRate = rate;

    double t = SDCurrentTime();
    CGRect b = UIScreen.mainScreen.bounds;
    CGFloat maxW = b.size.width - 28;

    /* 只画正文：标题、集名、时间、条数一概不显示。
     * 当前句用亮橙 + 加粗 + 大一号，前后句压暗，一眼就能分开。 */
    if (gLines.count == 0) {
        NSString *msg = info.count ? @"等待文稿…" : @"等待播放信息…";
        if (gAlwaysShow) msg = [msg stringByAppendingFormat:@"  fix%ld", (long)gClockFixes];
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
    NSInteger from = MAX(0, idx - 1), to = MIN(cnt - 1, idx + 1);

    NSMutableAttributedString *as = [[NSMutableAttributedString alloc] init];
    for (NSInteger i = from; i <= to; i++) {
        BOOL cur = (i == idx);
        NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
        ps.lineSpacing = 5;
        ps.paragraphSpacing = cur ? 6 : 2;
        ps.alignment = NSTextAlignmentLeft;
        NSDictionary *a = @{
            NSFontAttributeName: cur ? [UIFont systemFontOfSize:23 weight:UIFontWeightBold]
                                     : [UIFont systemFontOfSize:18 weight:UIFontWeightRegular],
            NSForegroundColorAttributeName: cur
                ? [UIColor colorWithRed:1.0 green:0.78 blue:0.26 alpha:1.0]
                : [UIColor colorWithWhite:1.0 alpha:0.42],
            NSParagraphStyleAttributeName: ps
        };
        [as appendAttributedString:[[NSAttributedString alloc] initWithString:SDStr(gLines[i][@"x"])
                                                                  attributes:a]];
        if (i < to) {
            [as appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:a]];
        }
    }
    gLabel.attributedText = as;

    /* 宽度固定成 maxW 再量高度：如果按 fit.width 收窄，文字会按更窄的宽度重排，
     * 行数变多、高度算少，最后一句会被裁掉。 */
    CGSize fit = [gLabel sizeThatFits:CGSizeMake(maxW, CGFLOAT_MAX)];
    SDKPlace(maxW, fit.height);
}

/* 长按浮层拖动。只动浮层自己那一块，浮层以外的区域照旧点穿给宿主。 */
@interface SDDragTarget : NSObject
@end

@implementation SDDragTarget
- (void)sdDrag:(UILongPressGestureRecognizer *)g {
    UIView *v = g.view;
    UIView *sup = v.superview;
    if (!v || !sup) return;
    UIGestureRecognizerState st = g.state;
    if (st == UIGestureRecognizerStateBegan || st == UIGestureRecognizerStateChanged) {
        gDragging = YES;
        CGPoint p = [g locationInView:sup];
        v.center = p;
        CGRect b = UIScreen.mainScreen.bounds;
        gPosX = p.x / MAX(1.0, b.size.width);
        gPosY = p.y / MAX(1.0, b.size.height);
    } else if (st == UIGestureRecognizerStateEnded || st == UIGestureRecognizerStateCancelled) {
        gDragging = NO;
        NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
        [u setDouble:gPosX forKey:@"sstsdocCx"];
        [u setDouble:gPosY forKey:@"sstsdocCy"];
        SDRender();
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
    for (UIGestureRecognizer *gr in kw.gestureRecognizers) {
        if ([gr isKindOfClass:UITapGestureRecognizer.class]) {
            UITapGestureRecognizer *t = (UITapGestureRecognizer *)gr;
            if (t.numberOfTouchesRequired == 3 && t.numberOfTapsRequired == 2) {
                gGestureDone = YES;
                return;
            }
        }
    }
    if (!gGestureTarget) gGestureTarget = [SDGestureTarget new];
    UITapGestureRecognizer *t = [[UITapGestureRecognizer alloc] initWithTarget:gGestureTarget
                                                                      action:@selector(sdToggle:)];
    t.numberOfTouchesRequired = 3;
    t.numberOfTapsRequired = 2;
    t.cancelsTouchesInView = NO;      /* 不影响宿主原有手势识别 */
    [kw addGestureRecognizer:t];
    gGestureDone = YES;
}

static void SDTick(void) {
    /* 每 2 秒重扫一次：换集后插件会写新的 script_<itemId>.json。
     * 路径变了、或同一路径但 mtime 变了才重新解析，避免反复读盘。 */
    static double lastScan = 0;
    double now = CACurrentMediaTime();
    if (now - lastScan > 2.0) {
        lastScan = now;
        NSString *p = SDFindLatestScript();
        double mt = 0;
        if (p) {
            NSDate *d = [NSFileManager.defaultManager attributesOfItemAtPath:p error:NULL][NSFileModificationDate];
            if (d) mt = d.timeIntervalSince1970;
        }
        if (!p) {
            if (gCachePath) { gCachePath = nil; gCacheMTime = 0; gLines = nil; }
        } else if (![p isEqualToString:gCachePath] || fabs(mt - gCacheMTime) > 0.5) {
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
    if ([ud objectForKey:@"sstsdocCy"]) {   // 上次拖动过的位置
        gPosX = [ud doubleForKey:@"sstsdocCx"];
        gPosY = [ud doubleForKey:@"sstsdocCy"];
    }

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
    gWindow.userInteractionEnabled = YES;   // 窗口要能收触摸（长按拖动），但根视图只放行浮层自己

    UIViewController *vc = [UIViewController new];
    SDPassView *root = [SDPassView new];    // 空白处 hitTest 返回 nil，事件穿透到宿主
    root.backgroundColor = UIColor.clearColor;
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
    gLabel.userInteractionEnabled = YES;   // 只有这一块吃触摸，用来长按拖动
    if (!gDragTarget) gDragTarget = [SDDragTarget new];
    UILongPressGestureRecognizer *lp =
        [[UILongPressGestureRecognizer alloc] initWithTarget:gDragTarget action:@selector(sdDrag:)];
    lp.minimumPressDuration = 0.30;
    lp.cancelsTouchesInView = NO;
    [gLabel addGestureRecognizer:lp];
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
