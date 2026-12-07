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
static NSMutableDictionary *gCacheStamp = nil;  // path -> mtime

static double gBase = 0;        // 上次采到的播放位置（秒）
static double gBaseAt = 0;      // 采集时刻（CACurrentMediaTime）
static double gRate = 1.0;
static double gDur = 0;
static NSInteger gCurIdx = -1;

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

    NSDictionary *info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo ?: @{};
    NSString *title = SDStr(info[MPMediaItemPropertyTitle]);
    NSString *artist = SDStr(info[MPMediaItemPropertyArtist]);
    double dur = SDNum(info[MPMediaItemPropertyPlaybackDuration]);
    double elapsed = SDNum(info[MPNowPlayingInfoPropertyElapsedPlaybackTime]);
    double rate = SDNum(info[MPNowPlayingInfoPropertyPlaybackRate]);

    /* 校准基准：宿主每次推送 nowPlayingInfo 都重新对表 */
    if (dur > 0) gDur = dur;
    double now = CACurrentMediaTime();
    if (fabs(now - gBaseAt) > 3.0 || fabs(elapsed - gBase) > 2.5) {
        gBase = elapsed; gBaseAt = now;
    }
    gRate = rate;

    double t = SDCurrentTime();

    NSMutableString *s = [NSMutableString string];
    if (!info.count) {
        [s appendString:@"等待播放信息…\n(nowPlayingInfo 为空)"];
    } else {
        [s appendFormat:@"%@\n%@\n", title.length ? title : @"(无书名)", artist.length ? artist : @"(无集名)"];
        [s appendFormat:@"%.1f / %.1f s  rate=%.2f", t, gDur, gRate];
    }

    if (gLines.count) {
        NSInteger idx = SDIndexAt(t);
        gCurIdx = idx;
        [s appendFormat:@"\n— 文稿 %ld/%lu —", (long)(idx + 1), (unsigned long)gLines.count];
        for (NSInteger i = MAX(0, idx - 1); i <= MIN((NSInteger)gLines.count - 1, idx + 1); i++) {
            NSString *x = SDStr(gLines[i][@"x"]);
            [s appendFormat:@"\n%@%@", (i == idx ? @"▶ " : @"   "), x];
        }
    } else {
        [s appendString:@"\n\n文稿：未就绪"];
    }

    gLabel.text = s;
    CGRect b = UIScreen.mainScreen.bounds;
    CGFloat w = b.size.width - 32;
    CGSize fit = [gLabel sizeThatFits:CGSizeMake(w - 16, CGFLOAT_MAX)];
    gLabel.frame = CGRectMake(16, b.size.height * 0.60, w, fit.height + 16);
}

static void SDTick(void) {
    /* 每 5 秒重扫一次：换集后插件会写新的 script_<itemId>.json，
     * 只有路径变了才重新解析，避免同一集反复读盘。 */
    static double lastScan = 0;
    double now = CACurrentMediaTime();
    if (now - lastScan > 5.0) {
        lastScan = now;
        NSString *p = SDFindLatestScript();
        if (p && ![p isEqualToString:gCachePath]) {
            gCachePath = p;
            SDLoadScript(p);
        }
    }
    SDRender();
}

static void SDSetup(void) {
    if (gWindow) return;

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
    gWindow.userInteractionEnabled = NO;    // 窗口本身也不吃触摸，事件直接落到宿主窗口

    UIViewController *vc = [UIViewController new];
    vc.view.backgroundColor = UIColor.clearColor;
    vc.view.userInteractionEnabled = NO;   // 整个浮层不吃触摸，事件穿透到宿主
    gWindow.rootViewController = vc;
    gWindow.hidden = NO;

    gLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    gLabel.numberOfLines = 0;
    gLabel.font = [UIFont systemFontOfSize:15];
    gLabel.textColor = UIColor.whiteColor;
    gLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    gLabel.layer.cornerRadius = 10;
    gLabel.clipsToBounds = YES;
    gLabel.textAlignment = NSTextAlignmentCenter;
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
