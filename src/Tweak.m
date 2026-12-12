#import <UIKit/UIKit.h>
#import <MediaPlayer/MediaPlayer.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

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
/* 文稿自带的元信息（插件写的 ep=章节标题、dur=该集时长秒）。
 * 只用来回答一个问题：这份文稿是不是正在播的这一集。
 * 两个信号（时长、标题）**都指向不同**才隐藏，任一像或判不了就放行。 */
static NSString *gScriptEp = nil;
static double gScriptDur = 0;    // 0 = 未知
static double gScriptOv = -1;    // 标题字符重叠度（诊断）
static int gScriptMatch = 0;     // 1 匹配 / 0 判不了（放行） / -1 明确不同（隐藏）
/* 文稿自带的 cid：插件每集落盘时都会写。用它代替 mtime 判「是不是这一曲的新稿」——
 * 插件是在 audio() 里取稿落盘的，那一刻一定早于播放开始（实测差 1~3 秒），
 * 拿 mtime 跟「换曲时刻」比几乎永远不成立，换曲 3 秒后必被误收起（实测就是这个 bug）。 */
static NSString *gScriptCid = nil;
static NSString *gWaitCid = nil;   // 换曲那一刻还在用的 cid（换了曲还没换稿时就等于它）
/* 按「当前播放的集」在缓存目录里另挑的稿。宿主自动进下一集 / 换剧时，
 * 插件不一定收到播放回调，script_current.json 可能还停在上一集；
 * 但预取时每集自己的 script_<cid>.json 早就落盘了，按集号找回来即可。 */
static NSString *gAltPath = nil;
static NSString *gAltKey = nil;    // 挑中它时的标题 key
static double gAltAt = 0;          // 这次挑选的时刻（找到/没找到都缓存 2 秒，别每帧探文件）
static NSArray *gScriptList = nil; // 最近一次扫描到的 script_*.json（按 mtime 降序）
/* 「不同」要持续一段时间才真隐藏：同书切集时新文稿通常 1 秒内就到，
 * 立刻藏会造成闪一下。1.5 秒还不同，才认定是切了源/换了书。 */
static double gBadSince = 0;
/* 换曲后等新稿：换集/换源时插件会写新的 script_current.json。
 * 换了内容却 3 秒都等不到新稿 → 这份文稿不属于现在放的东西。
 * 不依赖标题格式、时长、域名，任何字符串比对都做不到这么准。 */
static BOOL gWaitScript = NO;
static double gWaitAt = 0;
static double gWaitWall = 0;   // 换曲时刻的墙钟（秒），与文稿文件 mtime 比
static NSString *gSigTitle = nil;
static NSString *gSigCand = nil;    // 待确认的新标题（抖动过滤用）
static double gSigCandAt = 0;
static NSString *gNowTitle = nil;   // 诊断用
/* 没有任何播放器实例的起算时刻。App 重启后沙盒里的旧文稿还在，浮层会「无片而播」，
 * 连续 3 秒拿不到 AVPlayerItem 就收起来。 */
static double gNoPlaySince = 0;
static double gBase = 0;        // 上次采到的播放位置（秒）
static double gBaseAt = 0;      // 采集时刻（CACurrentMediaTime）
static double gRate = 1.0;
static double gDur = 0;
static double gLastElapsed = -1;   // 上一次见到的 elapsed，用来判断宿主有没有重推
static double gLastElapsedAt = 0;  // elapsed 上次变化的时刻
static NSString *gTrackKey = nil;  // 曲目标识（title|artist），变了就是换集/换书
static double gTrackKeyAt = 0;     // 标识上次变化的时刻（1 秒去抖，防抖掉进度）
static BOOL gForceScan = NO;       // 换集/换书时立刻重扫缓存
static NSInteger gCurIdx = -1;
static NSInteger gClockFixes = 0;  // 对表次数（只在诊断模式下显示）

/* 宿主播放器实例。nowPlayingInfo 靠不住（起播 rate 写 0、elapsed 不刷新），
 * 唯一可信的地面真值是播放器自己的 currentTime。
 * ⚠️ 纯音频播放**不会创建 AVPlayerLayer**，走视图树是找不到的（实测 pl=0），
 * 所以只能从 -[AVPlayer play] 这类调用上把实例抓下来。 */
static __weak AVPlayer *gPlayer = nil;
static __weak AVPlayerItem *gPlayerItem = nil;
static __weak AVAudioPlayer *gAPlayer = nil;

/* 「进度在走却没声」自愈用的状态（换集时清零，见 SDRender 的 trackChanged 分支） */
static double gAudChkAt = 0;      /* 上次检查时刻 */
static double gAudRateAt = 0;     /* rate>0 的起始时刻 */
static double gAudFixAt = 0;      /* 上次自愈时刻（冷却） */
static int    gAudFixes = 0;      /* 本集已自愈次数 */
static double gAudCT = -1;        /* 上次见到的播放器时间 */
static double gAudCTAt = 0;       /* 该时间上次推进的时刻 */
static NSString *gAudWhy = nil;   /* 最近一次自愈原因（诊断/dump 用） */

@interface AVPlayer (SDHook)
@end

@implementation AVPlayer (SDHook)
/* 交换实现后，[self sd_play] 调的就是 AVPlayer 原来的 -play */
- (void)sd_play { gPlayer = self; [self sd_play]; }
- (void)sd_pause { [self sd_pause]; }
- (void)sd_playImmediatelyAtRate:(float)r { gPlayer = self; [self sd_playImmediatelyAtRate:r]; }
- (void)sd_replaceCurrentItemWithPlayerItem:(AVPlayerItem *)item {
    gPlayer = self;
    [self sd_replaceCurrentItemWithPlayerItem:item];
}
@end

@interface AVAudioPlayer (SDHook)
@end

@implementation AVAudioPlayer (SDHook)
- (BOOL)sd_ap_play { gAPlayer = self; return [self sd_ap_play]; }
- (void)sd_ap_pause { [self sd_ap_pause]; }
@end

static void SDPatch(Class cls, SEL orig, SEL alt) {
    Method a = class_getInstanceMethod(cls, orig);
    Method b = class_getInstanceMethod(cls, alt);
    if (a && b) method_exchangeImplementations(a, b);
}

static void SDInstallHooks(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    Class ap = NSClassFromString(@"AVPlayer");
    if (ap) {
        SDPatch(ap, @selector(play), @selector(sd_play));
        SDPatch(ap, @selector(pause), @selector(sd_pause));
        SDPatch(ap, @selector(playImmediatelyAtRate:), @selector(sd_playImmediatelyAtRate:));
        SDPatch(ap, @selector(replaceCurrentItemWithPlayerItem:),
                   @selector(sd_replaceCurrentItemWithPlayerItem:));
    }
    Class a2 = NSClassFromString(@"AVAudioPlayer");
    if (a2) {
        SDPatch(a2, @selector(play), @selector(sd_ap_play));
        SDPatch(a2, @selector(pause), @selector(sd_ap_pause));
    }
}

/* 诊断行开关：只控制正文下面那几行字显不显示，**绝不参与显隐判定**。
 * 教训：以前它叫「常显诊断模式」，一旦打开就跳过 mismatch/noPlay 判断，
 * 切到没有文稿的源（如喜马）时旧稿永远挂着，看起来像"换曲检测没生效"。
 * 现在单击浮层切换，不持久化，重启即恢复默认隐藏。 */
static BOOL gShowDiag = NO;
static BOOL gGestureDone = NO;
static double gCacheMTime = 0;

/* 本版：不再画字幕浮层，入口改成播放页顶栏的「封面 / AI文稿」胶囊（实现见文件末尾） */
static void SDTabSetAvail(BOOL on);
static void SDDocSetTab(BOOL on);

/* 浮层位置（归一化中心点，0~1）。长按拖动后写进 NSUserDefaults，重启也保留。 */
static CGFloat gPosX = 0.5;
static CGFloat gPosY = 0.50;   // 默认摆在屏幕中线偏上，别压住下面那排播放按钮
static BOOL gDragging = NO;

/* 文稿提前量（秒）。ASR 的 start_time 是「这句开始发声中」的时刻，
 * 但人眼希望「马上要读到」就先亮起来，所以通常要往前推一点。
 * 双指在浮层上上下滑可调（±0.1s/次），会写进 NSUserDefaults，不用重新出包。 */
static double gLead = 0.2;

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
    /* 插件每次播放都会把「当前这一集」的文稿额外写一份 script_current.json。
     * 之所以不用「最新 mtime 的 script_<cid>.json」：重播以前听过的集时插件走缓存、
     * 不重写文件，mtime 反而是别的集更新 —— 于是浮层显示上一集的文稿（实测踩过）。 */
    NSString *cur = nil;
    NSDate *curDate = nil;
    /* 顺手把这一轮扫到的所有 script_<cid>.json 收下来（按 mtime 降序，留最新的 40 份）。
     * 「按当前集找稿」要用它，免得每次重新遍历沙盒（一次要几百毫秒）。 */
    NSMutableArray *all = [NSMutableArray array];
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
            if ([it isEqualToString:@"script_current.json"]) {
                if (!curDate || [d compare:curDate] == NSOrderedDescending) { curDate = d; cur = full; }
                continue;
            }
            if (!bestDate || [d compare:bestDate] == NSOrderedDescending) {
                bestDate = d; best = full;
            }
            [all addObject:@{@"p": full, @"d": (d ?: NSDate.distantPast)}];
        }
    }
    if (all.count) {
        [all sortUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
            return [(NSDate *)y[@"d"] compare:(NSDate *)x[@"d"]];      /* 新的排前面 */
        }];
        if (all.count > 40) [all removeObjectsInRange:NSMakeRange(40, all.count - 40)];
    }
    gScriptList = all.count ? all : nil;
    return cur ? cur : best;
}

static void SDLoadScript(NSString *path) {
    gScriptCid = nil;
    if (!path) { gLines = nil; return; }
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) { gLines = nil; return; }
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![obj isKindOfClass:NSDictionary.class]) { gLines = nil; return; }
    gScriptEp = SDStr(((NSDictionary *)obj)[@"ep"]);
    if (!gScriptEp.length) gScriptEp = SDStr(((NSDictionary *)obj)[@"title"]);
    gScriptDur = SDNum(((NSDictionary *)obj)[@"dur"]);
    gScriptCid = SDStr(((NSDictionary *)obj)[@"cid"]);
    id lines = ((NSDictionary *)obj)[@"lines"];
    if (![lines isKindOfClass:NSArray.class] || [lines count] == 0) { gLines = nil; return; }
    gLines = lines;
    gCurIdx = -1;
    /* 判「这是不是这一曲的新稿」不再看 mtime。
     * 插件是在 audio() 里取稿落盘的，那一刻必然早于播放开始（实测差 1~3 秒），
     * 旧规则「mtime 晚于换曲时刻 0.5 秒内」几乎永远不成立 → 等稿状态清不掉 →
     * 换曲 3 秒后必被误判成旧稿收起，表现就是「显示三秒就消失，点暂停再播才回来」。
     * 改看内容身份：文稿自带的 cid 跟换曲那一刻还在用的 cid 不同，就是新稿。 */
    NSDictionary *attr = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
    NSDate *md = attr[NSFileModificationDate];
    double mt = md ? [md timeIntervalSince1970] : 0;
    if (gWaitScript) {
        if (gScriptCid.length && gWaitCid && ![gScriptCid isEqualToString:gWaitCid]) {
            gWaitScript = NO;
        } else if (!gScriptCid.length && mt >= gWaitWall - 6.0) {
            gWaitScript = NO;      /* 老格式没有 cid：退回 mtime，但放宽到 6 秒 */
        }
    }
}

/* 比对用：去空格和常见分隔符，免得「第1集 刚下刑场」和「第1集刚下刑场」被判成两集。 */
static NSString *SDNorm(NSString *s) {
    if (!s.length) return @"";
    NSMutableString *m = [NSMutableString stringWithString:s];
    for (NSString *j in @[@" ", @"\u3000", @"\n", @"\t", @"·", @"-", @"—", @"_", @"|"]) {
        [m replaceOccurrencesOfString:j withString:@"" options:0 range:NSMakeRange(0, m.length)];
    }
    return m;
}

/* 标题归一：去掉括号（里面通常是时长/来源）、去掉 mm:ss 进度，只留「书名+集名」主体。
 * 宿主常把进度拼进 title，直接原样比会每帧都"换了曲"，所以必须先剥掉。 */
static NSString *SDTitleKey(NSString *s) {
    if (!s.length) return @"";
    NSMutableString *m = [NSMutableString stringWithString:s];
    static NSRegularExpression *reParen = nil, *reTime = nil;
    if (!reParen) reParen = [NSRegularExpression regularExpressionWithPattern:@"[（(][^）)]*[）)]"
                                                                    options:0 error:NULL];
    if (!reTime) reTime = [NSRegularExpression regularExpressionWithPattern:@"\\d{1,2}:\\d{2}(:\\d{2})?"
                                                                   options:0 error:NULL];
    [reParen replaceMatchesInString:m options:0 range:NSMakeRange(0, m.length) withTemplate:@""];
    [reTime replaceMatchesInString:m options:0 range:NSMakeRange(0, m.length) withTemplate:@""];
    return [m stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

/* 抽集号，抽不到返回 0。两种格式：
 *   ①「第 21 集 / 章 / 回」——番茄等；
 *   ②「平凡的世界21 | 润叶表白」——喜马的章节名没有「第N集」，集号就贴在书名后面、竖线前面。
 *     不认这种的话，同一本书相邻两集的有效字符重合度能到 0.87（书名一样、集名用字也常撞），
 *     会被当成同一集，本集末尾就会挂着下一集的文字。 */
static NSInteger SDEpNum(NSString *s) {
    if (!s.length) return 0;
    static NSRegularExpression *re = nil, *re2 = nil;
    if (!re) {
        re = [NSRegularExpression regularExpressionWithPattern:@"第\\s*(\\d+)\\s*[集章回节话期]"
                                                      options:0 error:NULL];
        re2 = [NSRegularExpression regularExpressionWithPattern:@"(\\d{1,4})\\s*[|｜]"
                                                       options:0 error:NULL];
    }
    NSTextCheckingResult *m = [re firstMatchInString:s options:0 range:NSMakeRange(0, s.length)];
    if (m && m.numberOfRanges >= 2) return [s substringWithRange:[m rangeAtIndex:1]].integerValue;
    /* 第二种：先把 mm:ss 剥掉，免得把「世界 21:30」当成第 21 集 */
    NSString *t = SDTitleKey(s);
    m = [re2 firstMatchInString:t options:0 range:NSMakeRange(0, t.length)];
    if (m && m.numberOfRanges >= 2) return [t substringWithRange:[m rangeAtIndex:1]].integerValue;
    return 0;
}

/* 「第、集、的、我」这类字哪个标题都有，算重叠度时必须剔掉。 */
static BOOL SDStopChar(unichar c) {
    static NSString *stop = @"第集章回节话期的了是我你他她它们在有和与就都也还把被让给对从到这那个上下中小一二三四五六七八九十零百千万";
    return [stop rangeOfString:[NSString stringWithCharacters:&c length:1]].location != NSNotFound;
}

/* 标题相似度 = 有效字符集合的交集 ÷ 较小那边的大小。
 * 用集合不用子串包含：宿主常把「书名+集名+时长」拼成一个 title，
 * 包含判断会把同一集判成不相关（上一版就是因此把浮层全藏了）。 */
static double SDOverlap(NSString *a, NSString *b) {
    if (!a.length || !b.length) return 0;
    NSMutableSet *sa = [NSMutableSet set], *sb = [NSMutableSet set];
    for (NSUInteger i = 0; i < a.length; i++) {
        unichar c = [a characterAtIndex:i];
        if (c < 0x80 && !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'))) continue;
        if (SDStopChar(c)) continue;
        [sa addObject:@(c)];
    }
    for (NSUInteger i = 0; i < b.length; i++) {
        unichar c = [b characterAtIndex:i];
        if (c < 0x80 && !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'))) continue;
        if (SDStopChar(c)) continue;
        [sb addObject:@(c)];
    }
    if (!sa.count || !sb.count) return 0;
    NSMutableSet *in = [NSMutableSet setWithSet:sa];
    [in intersectSet:sb];
    return (double)in.count / (double)MIN(sa.count, sb.count);
}

/* 按「正在播的集」在缓存里找一份属于它的稿。
 * 宿主自动进入下一集、或者从别的剧切过来时，插件不一定收到 playing 回调，
 * script_current.json 就还停在上一集；但每集自己的 script_<cid>.json 在预取时就落盘了。
 * 判定沿用 SDScriptMatch 的规则：先比集号，集号相同还要求书名有共同字，避免「都是第5集」误配。 */
static NSString *SDScriptPathForTitle(NSString *nowTitle) {
    if (!gScriptList.count || !nowTitle.length) return nil;
    NSString *b = SDNorm(nowTitle);
    NSString *bk = SDNorm(SDTitleKey(nowTitle));
    if (!b.length) return nil;
    NSInteger eb = SDEpNum(nowTitle);
    NSString *bestPath = nil;
    int bestScore = 0;
    int probe = 0;
    for (NSDictionary *f in gScriptList) {
        if (probe++ >= 20) break;      /* 只探最新的 20 份，控制开销 */
        NSString *p = f[@"p"];
        NSData *data = [NSData dataWithContentsOfFile:p];
        if (!data) continue;
        id o = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if (![o isKindOfClass:NSDictionary.class]) continue;
        NSString *ep = SDStr(((NSDictionary *)o)[@"ep"]);
        if (!ep.length) ep = SDStr(((NSDictionary *)o)[@"title"]);
        if (!ep.length) continue;
        NSString *a = SDNorm(ep);
        NSString *ak = SDNorm(SDTitleKey(ep));
        int score = 0;
        /* 逐字相同最硬：插件写的就是目录里那一行，宿主播放信息里的标题也是它。
         * 喜马 / 番茄的集名经常不带「第N集」，光比集号抽不出来，靠这条兜底。 */
        if (ak.length >= 4 && bk.length >= 4 && [ak isEqualToString:bk]) score = 3;
        else if (a.length >= 4 && b.length >= 4 && [a isEqualToString:b]) score = 3;
        else if (eb > 0 && SDEpNum(ep) == eb && SDOverlap(a, b) >= 0.15) score = 2;
        else if (SDOverlap(a, b) >= 0.6) score = 1;
        if (score > bestScore) { bestScore = score; bestPath = p; }
        if (bestScore >= 3) break;     /* 已经逐字命中，不用再找 */
    }
    return bestPath;
}

/* 判定这份文稿是否属于正在播的曲目。
 * 返回 1 匹配、-1 明确不是这一集（隐藏）、0 判不了（放行）。
 * 原则：集号能比就比集号，集号比不了才退回时长；都判不了就放行（0）。
 *   1) 集号优先：两边都抽得到时，不同即不同（时长再接近也不认），相同则再要求标题有共同字。
 *   2) 集号抽不到才看时长，门槛 ±3s —— 实测两部不同书的单集时长都接近 10 分钟，
 *      ±5s 太松会让它们互相冒充。
 *   3) 宿主只给书名 / 什么都没给 → 放行，剩下的事交给「换曲后 3 秒必须见到新稿」这条硬规则。
 *   4) 老稿没有 ep/dur → 放行。 */
static int SDScriptMatch(NSDictionary *info) {
    gScriptOv = -1;
    BOOL hasEp = (gScriptEp.length > 0);
    double sd = gScriptDur;
    if (!hasEp && sd <= 0) return 0;

    double nd = SDNum(info[MPMediaItemPropertyPlaybackDuration]);
    BOOL durCmp = (sd > 30 && nd > 30);
    NSString *now = SDStr(info[MPMediaItemPropertyTitle]);

    NSString *a = hasEp ? SDNorm(gScriptEp) : @"";
    NSString *b = now.length ? SDNorm(now) : @"";
    /* 逐字相同：宿主播放信息里的标题就是目录里那一行，插件写稿用的也是它。
     * 喜马 / 番茄的集名经常是「平凡的世界21 | 润叶表白」这种，压根没有「第N集」，
     * 抽不到集号就会一路判成「判不了」，然后被「换曲 3 秒没新稿就收起」的规则误杀
     * —— 实测就是这个原因（显示三秒消失、点暂停再播才回来）。 */
    if (a.length >= 4 && b.length >= 4) {
        NSString *ak = SDNorm(SDTitleKey(a));
        NSString *bk = SDNorm(SDTitleKey(b));
        if ([a isEqualToString:b] || (ak.length >= 4 && bk.length >= 4 && [ak isEqualToString:bk])) {
            gScriptOv = 1.0;
            return 2;
        }
    }
    double ov = 0;
    NSInteger ea = 0, eb = 0;
    if (a.length && b.length) {
        ov = SDOverlap(a, b);
        gScriptOv = ov;
        /* 注意：集号从**原始标题**抽。SDNorm 会把竖线一起剥掉，
         * 「平凡的世界21 | 润叶表白」那种格式就再也认不出 21 了。 */
        ea = SDEpNum(gScriptEp ?: @"");
        eb = SDEpNum(now ?: @"");
    }

    /* ① 集号优先于时长。这是踩过的坑：宿主没给标题（实测 tt= 为空）时只剩时长一条判据，
     *    「步步沦陷第4集」的 10 分钟和「我不是天才刑警第2集」的 10 分钟差不到 5 秒，
     *    于是时长先返回「同一集」，集号 4≠2 根本没被检查 → 浮层挂着上一本书的稿。
     *    只要两边都能抽到集号，就按集号定生死，时长不参与。 */
    if (ea > 0 && eb > 0) {
        /* 集号不同就是不同集，哪怕书名一模一样。
         * 以前这里留了个 `ov >= 0.9 就当同一集` 的逃生口，结果同一本书切集时书名占满字数、
         * 重叠度必然接近 1.0，把 4≠108 这个铁证直接盖掉 —— 这正是「同一本书换集后浮层挂旧稿」的主因。 */
        if (ea != eb) return -1;
        return (ov >= 0.15) ? 2 : -1;                /* 集号相同且有共同字 = 强证据 */
    }

    /* ② 判不出集号才退回时长，且门槛收紧到 ±3s（不同书的单集时长很容易都在 9~11 分钟） */
    if (durCmp) return (fabs(sd - nd) <= 3.0) ? 1 : -1;

    if (!hasEp) return 0;                         /* 没有集名又没时长，判不了 */
    if (!b.length) return 0;                      /* 拿不到标题，别猜 */
    if (eb == 0) return 0;                        /* 现在只有书名：不敢靠字符判 */
    return (ov < 0.15) ? -1 : 1;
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

/* 在 layer 树里找 AVPlayerLayer。AVPlayerLayer 是公开类，player 是公开属性，
 * 拿到的就是宿主真正在播的那个 AVPlayer —— 用它读 currentTime 不需要任何 hook。 */
static void SDScanLayer(CALayer *layer, AVPlayer **out, int depth) {
    if (!layer || *out || depth > 40) return;
    if ([layer isKindOfClass:AVPlayerLayer.class]) {
        AVPlayer *p = ((AVPlayerLayer *)layer).player;
        if (p && p.currentItem) { *out = p; return; }
    }
    for (CALayer *sub in layer.sublayers) {
        SDScanLayer(sub, out, depth + 1);
        if (*out) return;
    }
}

static AVPlayer *SDFindPlayer(void) {
    if (gPlayer && gPlayer.currentItem) return gPlayer;
    AVPlayer *found = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) {
            SDScanLayer(w.layer, &found, 0);
            if (found) break;
        }
        if (found) break;
    }
    if (found) gPlayer = found;
    return found;
}

/* 播放器时间（秒）。找不到播放器返回 -1，调用方退回 nowPlayingInfo 推算。 */
static double SDPlayerTime(BOOL *playing, AVPlayer **outPlayer) {
    AVPlayer *p = gPlayer;
    if (!p || !p.currentItem) p = SDFindPlayer();      /* hook 没抓到就退回 layer 扫描 */
    if (p) {
        double t = CMTimeGetSeconds(p.currentTime);
        if (isfinite(t) && t >= 0) {
            if (outPlayer) *outPlayer = p;
            if (playing) *playing = (p.rate > 0.01f);
            return t;
        }
    }
    AVAudioPlayer *ap = gAPlayer;
    if (ap) {
        double t = ap.currentTime;
        if (isfinite(t) && t >= 0) {
            if (outPlayer) *outPlayer = nil;
            if (playing) *playing = ap.isPlaying;
            return t;
        }
    }
    return -1;
}

static void SDRender(void) {
    if (!gLabel) return;

    NSDictionary *info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo ?: @{};

    /* ① 换曲检测：AVPlayerItem 换了、或 nowPlayingInfo 的标题变了，就是换了内容。
     *    插件会在 1 秒内写新的 script_current.json（SDLoadScript 里清 gWaitScript）；
     *    3 秒还没等到新稿 → 旧稿，直接判不同。首次进入不算换曲，否则一启动就误判。 */
    AVPlayer *pp0 = SDFindPlayer();
    AVPlayerItem *ci = pp0 ? pp0.currentItem : nil;
    gNowTitle = SDStr(info[MPMediaItemPropertyTitle]);
    BOOL trackChanged = NO;
    double nowT0 = CACurrentMediaTime();

    /* item 变了：最硬的判据，立刻认。 */
    if (ci && (!gPlayerItem || ci != gPlayerItem)) trackChanged = YES;
    if (ci) gPlayerItem = ci;

    /* 标题也参与判定：有些源切集时复用同一个 AVPlayerItem，只看 item 会漏；
     * 但宿主会把进度/时长拼进 title，所以先归一化（SDTitleKey 剥掉括号和 mm:ss），
     * 再要求新标题稳定 0.8 秒才认 —— 否则抖动会让换曲无限触发，等稿永远等不满 3 秒。 */
    NSString *tk = SDTitleKey(gNowTitle);
    if (tk.length && ![tk isEqualToString:(gSigTitle ?: @"")]) {
        if (![tk isEqualToString:(gSigCand ?: @"")]) {
            gSigCand = tk;
            gSigCandAt = nowT0;
        } else if (nowT0 - gSigCandAt >= 0.8) {
            trackChanged = YES;
            gSigTitle = tk;
            gSigCand = nil;
        }
    } else {
        gSigCand = nil;
        if (tk.length) gSigTitle = tk;
    }

    double nowT = CACurrentMediaTime();
    if (trackChanged) {
        gWaitScript = YES;
        gWaitAt = nowT;
        gWaitWall = [[NSDate date] timeIntervalSince1970];
        gWaitCid = gScriptCid;      /* 记住换曲前那份稿的身份，cid 一变就说明新稿到了 */
        gAltPath = nil;             /* 换曲后按新标题重新挑稿 */
        gAltKey = nil;
        gAudFixes = 0;              /* 换集后允许新的自愈次数 */
        gAudWhy = nil;
        gAudCT = -1;
        gAudRateAt = 0;
        /* 切集后 1.2 秒补一次激活（幂等，没有副作用）：宿主换集时偶尔忘了
           setActive:YES，就会出现「进度在走却没声」。先手把它补上，
           补上了就听不到异常；补不上还有 SDAudioWatch 那套 pause/play 兜底。 */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            AVPlayer *pp = gPlayer;
            if (pp && pp.rate > 0.05f) {
                NSError *e = nil;
                [AVAudioSession.sharedInstance setActive:YES error:&e];
            }
        });
    }

    /* 一个播放器都没有：App 重启后没点播，沙盒里的旧稿不该继续走字幕。给 3 秒宽限，
     * 免得切集换 item 的那一下被误判。 */
    BOOL hasPlayer = (ci != nil);
    if (!hasPlayer) { if (gNoPlaySince <= 0) gNoPlaySince = nowT; } else gNoPlaySince = 0;
    BOOL noPlay = (gNoPlaySince > 0 && nowT - gNoPlaySince >= 3.0);

    /* ② 有文稿才谈归属；判不了就放行，只有证据够硬才藏（见 SDScriptMatch）。 */
    BOOL waited = (gWaitScript && nowT - gWaitAt >= 3.0);
    gScriptMatch = SDScriptMatch(info);       /* 2 强（集号+标题） / 1 弱 / 0 判不了 / -1 不同 */
    /* ③ 一判成「不是这一集」就先别收起：去缓存目录里按「当前集」另找一份稿。
     *    宿主自动进下一集 / 从别的剧切过来时，插件不一定收到 playing 回调，
     *    script_current.json 可能还停在上一集，但那一集自己的 script_<cid>.json 预取时就落盘了。
     *    「找过没有」按标题 key 缓存 2 秒，免得每帧都去读文件。 */
    if (hasPlayer && gScriptMatch != 2) {   /* 没在播就别去读文件 */
        NSString *tk2 = SDTitleKey(gNowTitle);
        if (tk2.length && (!gAltKey || ![gAltKey isEqualToString:tk2] || nowT - gAltAt >= 2.0)) {
            gAltPath = SDScriptPathForTitle(gNowTitle);
            gAltKey = tk2;
            gAltAt = nowT;
        }
        NSString *alt = (gAltPath && [NSFileManager.defaultManager fileExistsAtPath:gAltPath]) ? gAltPath : nil;
        if (alt && ![alt isEqualToString:gCachePath]) {
            NSString *keepPath = gCachePath;
            SDLoadScript(alt);                  /* 覆盖 gLines / gScriptEp / gScriptCid */
            int m2 = gLines.count ? SDScriptMatch(info) : -1;
            if (m2 >= 1) {
                gCachePath = alt;
                gCacheMTime = 0;                /* 交给 SDTick：同一个路径不再重载 */
                gScriptMatch = m2;
                gWaitScript = NO;               /* 身份已由集号确认，不必再等 */
                gBadSince = 0;
                NSLog(@"[sstsdoc] 换集没等到插件切稿，按集名找回 %@（匹配 %d）",
                      alt.lastPathComponent, m2);
            } else {
                gCachePath = keepPath;          /* 不像这一集：退回原来的，照常收起 */
                SDLoadScript(keepPath);
                gAltPath = nil;                 /* 别再钉住它，否则插件之后写对了也读不到 */
            }
        }
    }
    /* ③' 真的等不到：除非集号+标题都确认是同一集，否则认定这份稿属于上一曲。
     *     但标题重合度很高（≥0.75，通常就是同一集、只是宿主给标题加了后缀）时别杀，
     *     否则又回到「明明对得上却在 3 秒后收起」。 */
    BOOL noEpNum = (SDEpNum(gScriptEp ?: @"") == 0 && SDEpNum(gNowTitle ?: @"") == 0);
    if (waited && gScriptMatch != 2 && !(noEpNum && gScriptOv >= 0.75)) gScriptMatch = -1;

    /* ④ 判成「不是这一集」后不立刻藏：同书切集时新文稿约 1 秒内到，立刻藏会闪一下。
     *    已经等满 3 秒的（换曲没新稿）不用再等这 1.5 秒。 */
    if (gScriptMatch < 0) {
        if (gBadSince <= 0) gBadSince = nowT;
    } else {
        gBadSince = 0;
    }
    BOOL mismatch = (gScriptMatch < 0 && gBadSince > 0 &&
                     (waited || nowT - gBadSince >= 2.0));

    /* 显隐只看三件事：有没有文稿、是否判成别的集、是否根本没在播。
     * 诊断开关不参与 —— 否则排查时一开就把隐藏逻辑废掉。 */
    if (gLines.count == 0 || mismatch || noPlay) {
        if (!gWindow.hidden) gWindow.hidden = YES;
        SDTabSetAvail(NO);
        return;
    }
    /* 字幕浮层停用：有稿就只把播放页那个「文稿」按钮点亮，界面交给正文页自己去画 */
    if (!gWindow.hidden) gWindow.hidden = YES;
    SDTabSetAvail(YES);

    double dur = SDNum(info[MPMediaItemPropertyPlaybackDuration]);
    double elapsed = SDNum(info[MPNowPlayingInfoPropertyElapsedPlaybackTime]);
    id rateObj = info[MPNowPlayingInfoPropertyPlaybackRate];
    BOOL rateKnown = (rateObj != nil);
    double npRate = rateKnown ? SDNum(rateObj) : -1.0;
    MPNowPlayingPlaybackState ps = MPNowPlayingInfoCenter.defaultCenter.playbackState;
    if (dur > 0) gDur = dur;

    double now = CACurrentMediaTime();
    BOOL eChanged = (fabs(elapsed - gLastElapsed) > 0.001);
    if (eChanged) { gLastElapsed = elapsed; gLastElapsedAt = now; }

    double t = 0;
    BOOL playing = NO;
    BOOL fromPlayer = NO;
    AVPlayer *pl = nil;

    /* 首选：直接读宿主播放器实例的 currentTime。
     * nowPlayingInfo 这条路已经证伪 —— 宿主起播时把 PlaybackRate 写成 0，elapsed 又不刷新，
     * 推算出来的时间恒等于基准，文稿冻在开头，暂停时才补对。 */
    double pt = SDPlayerTime(&playing, &pl);
    if (pt >= 0) {
        fromPlayer = YES;
        t = pt;
        gRate = playing ? 1.0 : 0.0;
        if (pl.rate > 0.01f) gRate = (double)pl.rate;
        gClockFixes = 0;                       /* 直读不需要对表 */
        /* 用自己的变量记录，绝不碰 gPlayerItem —— 那个归 SDRender 的换曲检测所有。
         * 这里先赋值会让 SDRender 里的「item 变了」永远判不出来（踩过）。 */
        static __weak AVPlayerItem *clockItem = nil;
        if (clockItem && pl.currentItem && pl.currentItem != clockItem) gForceScan = YES;
        clockItem = pl.currentItem;
    } else {
        /* 兜底：hook 也没抓到播放器时才用 nowPlayingInfo 推算。
         * 重要教训：宿主在播放中**几乎不刷新 elapsed**，只在暂停 / 拖动 / 换集时推一次。
         * 所以「elapsed 变了」就是真变化（包括倒退的拖动），一律采纳；
         * 反过来，绝不能按周期或按曲目标识频繁重置基准 —— 那会把进度反复打回 0。 */
        BOOL psKnown = (ps != MPNowPlayingPlaybackStateUnknown);
        if (psKnown) {
            playing = (ps == MPNowPlayingPlaybackStatePlaying);
        } else if (rateKnown && npRate > 0.01) {
            playing = YES;
        } else {
            playing = (now - gLastElapsedAt < 20.0) || eChanged;
        }

        if (eChanged) { gBase = elapsed; gBaseAt = now; gClockFixes++; }

        /* 曲目标识只用来触发缓存重扫，并且加 1 秒去抖：
         * 之前无脑重置基准，而标识里的时长 / 演出者会在刷新中抖动，导致每帧都把进度打回起点，
         * 表现就是「起播后时间一直是 0，暂停才对」。 */
        NSString *key = [NSString stringWithFormat:@"%@|%@",
                         SDStr(info[MPMediaItemPropertyTitle]),
                         SDStr(info[MPMediaItemPropertyArtist])];
        if (![key isEqualToString:gTrackKey]) {
            if (now - gTrackKeyAt > 1.0) {
                BOOL sameTrackName = (gTrackKey != nil &&
                                      [key hasPrefix:[gTrackKey componentsSeparatedByString:@"|"].firstObject ?: @""]);
                gTrackKey = key;
                gTrackKeyAt = now;
                gForceScan = YES;
                if (!sameTrackName) { gBase = (elapsed > 0.5 ? elapsed : 0); gBaseAt = now; }
            }
        }

        gRate = playing ? (npRate > 0.01 ? npRate : 1.0) : 0.0;
        t = SDCurrentTime();
    }
    CGRect b = UIScreen.mainScreen.bounds;
    CGFloat maxW = b.size.width - 28;

    /* 只画正文：标题、集名、时间、条数一概不显示。
     * 当前句用亮橙 + 加粗 + 大一号，前后句压暗，一眼就能分开。 */
    if (gLines.count == 0) {
        NSString *msg = info.count ? @"等待文稿…" : @"等待播放信息…";
        if (gShowDiag) {
            msg = [msg stringByAppendingFormat:@"\npl=%d  e=%.1f  r=%.2f%@  m=%d  %lu 行  %@\nep=%@\ntt=%@",
                   (int)fromPlayer, elapsed, gRate, rateKnown ? @"" : @"(缺)",
                   gScriptMatch, (unsigned long)gLines.count,
                   [gCachePath lastPathComponent] ?: @"无缓存", gScriptEp ?: @"无",
                   gNowTitle.length > 18 ? [gNowTitle substringToIndex:18] : (gNowTitle ?: @"")];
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

    NSInteger idx = SDIndexAt(t + gLead);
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
    /* 诊断行只由「单击浮层」控制，默认不显示。
     * 以前是异常时自动冒出来，结果切源后每屏都挂着一堆参数，正常阅读很碍事。 */
    if (gShowDiag) {
        NSString *fn = [gCachePath lastPathComponent] ?: @"无缓存";
        if (fn.length > 14) fn = [fn substringFromIndex:fn.length - 14];
        double bd = (gBadSince > 0) ? (CACurrentMediaTime() - gBadSince) : 0;
        NSString *tts = (gNowTitle.length > 12) ? [gNowTitle substringToIndex:12] : (gNowTitle ?: @"");
        NSString *eps = (gScriptEp.length > 14) ? [gScriptEp substringToIndex:14] : (gScriptEp ?: @"无");
        NSString *dbg = [NSString stringWithFormat:
                         @"\nt=%.1f pl=%d np=%d lead=%+.1f r=%.2f ps=%ld 播放=%d m=%d w=%d bd=%.1f ov=%.2f sd=%.0f/%.0f %ld/%ld %@\ntt=%@\nep=%@",
                         t, (int)fromPlayer, (int)hasPlayer, gLead, gRate, (long)ps, (int)playing,
                         gScriptMatch, (int)gWaitScript, bd, gScriptOv, gScriptDur, dur,
                         (long)(idx + 1), (long)cnt, fn, tts, eps];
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
static double gDragLead0 = 0;           // 起手时的提前量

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

/* 双指上下滑：调文稿提前量。不用重新出包就能把「文稿和声音」对齐 ——
 * 每滑 30 点算 0.1 秒，范围 -1.0 ~ +3.0。调完会写 NSUserDefaults 并在诊断行显示。 */
- (void)sdLead:(UIPanGestureRecognizer *)g {
    UIGestureRecognizerState st = g.state;
    if (st == UIGestureRecognizerStateBegan) {
        gDragLead0 = gLead;
        return;
    }
    if (st == UIGestureRecognizerStateChanged) {
        CGPoint d = [g translationInView:g.view];
        double v = gDragLead0 - d.y / 300.0;     /* 往上滑 = 提前更多 */
        gLead = MAX(-1.0, MIN(3.0, v));
        SDRender();
        return;
    }
    if (st == UIGestureRecognizerStateEnded || st == UIGestureRecognizerStateCancelled) {
        [NSUserDefaults.standardUserDefaults setDouble:gLead forKey:@"sstsdocLead"];
        SDRender();
    }
}
@end

static SDDragTarget *gDragTarget = nil;

/* 单击浮层切换「诊断行显示」。只是把正文下面那几行参数显示/隐藏，
 * 不影响浮层本身的显隐判断。不写 NSUserDefaults —— 重启即回到干净状态。
 * 手势挂在**浮层自己的窗口**里 —— 之前挂在宿主 keyWindow 上，被 SwiftUI 的手势竞技场吃掉。 */
@interface SDGestureTarget : NSObject
@end

@implementation SDGestureTarget
- (void)sdToggle:(UITapGestureRecognizer *)g {
    gShowDiag = !gShowDiag;
    if (gWindow) gWindow.hidden = NO;
    SDRender();
}
@end

static SDGestureTarget *gGestureTarget = nil;

static void SDInstallGesture(void) {
    UIView *root = gWindow.rootViewController.view;
    if (!root) return;
    if (!gGestureTarget) gGestureTarget = [SDGestureTarget new];
    UITapGestureRecognizer *t = [[UITapGestureRecognizer alloc] initWithTarget:gGestureTarget
                                                                      action:@selector(sdToggle:)];
    t.numberOfTapsRequired = 1;
    t.numberOfTouchesRequired = 1;
    t.cancelsTouchesInView = NO;
    [root addGestureRecognizer:t];
    gGestureDone = YES;
}

/* 插件给每一集写一份 script_<itemId>.json（外加一份 script_current.json）。
 * 一本几百集的书就会堆出上千个小文件、几十 MB，沙盒里没人清。
 * 插件侧没有 list/delete 接口，所以只能由浮层顺手清：按 mtime 保留最近 150 份、
 * 总量不超过 24MB，多出来的直接删。删掉不影响播放 —— 插件下次播到那一集会重新抓（约 1 秒）。 */
static const NSInteger kSDKeepFiles = 150;
static const NSInteger kSDKeepMaps = 8;
static const long long kSDKeepBytes = 24LL * 1024 * 1024;

static void SDTrimCache(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *home = NSHomeDirectory();
    NSMutableArray<NSString *> *stack = [NSMutableArray array];
    for (NSString *sub in @[@"Documents", @"Library", @"tmp"]) {
        NSString *p = [home stringByAppendingPathComponent:sub];
        if ([fm fileExistsAtPath:p]) [stack addObject:p];
    }
    NSMutableArray<NSDictionary *> *found = [NSMutableArray array];
    int guard = 0;
    while (stack.count && guard++ < 3000) {
        NSString *dir = stack.lastObject;
        [stack removeLastObject];
        for (NSString *it in [fm contentsOfDirectoryAtPath:dir error:NULL]) {
            if ([it hasPrefix:@"."]) continue;
            NSString *full = [dir stringByAppendingPathComponent:it];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:full isDirectory:&isDir]) continue;
            if (isDir) {
                if ([it isEqualToString:@"lite_new_player_cache"]) continue;
                if ([it isEqualToString:@"com.apple.nsurlsessiond"]) continue;
                if (full.pathComponents.count < 12) [stack addObject:full];
                continue;
            }
            /* 只动我们自己的文件：script_<id>.json 与 epmap_<bid>.json，绝不碰 current */
            BOOL isScript = ([it hasPrefix:@"script_"] && ![it isEqualToString:@"script_current.json"]);
            BOOL isMap = [it hasPrefix:@"epmap_"];
            if ((!isScript && !isMap) || ![it hasSuffix:@".json"]) continue;
            NSDictionary *attr = [fm attributesOfItemAtPath:full error:NULL];
            NSDate *d = attr[NSFileModificationDate];
            if (!d) continue;
            [found addObject:@{@"p": full, @"d": d, @"m": @(isMap),
                               @"s": @([(NSNumber *)attr[NSFileSize] longLongValue])}];
        }
    }
    NSInteger nScript = 0, nMap = 0;
    long long total = 0;
    for (NSDictionary *f in found) {
        total += [(NSNumber *)f[@"s"] longLongValue];
        if ([(NSNumber *)f[@"m"] boolValue]) nMap++; else nScript++;
    }
    if (nScript <= kSDKeepFiles && nMap <= kSDKeepMaps && total <= kSDKeepBytes) return;
    [found sortUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
        return [(NSDate *)y[@"d"] compare:(NSDate *)x[@"d"]];      /* 新的排前面 */
    }];
    NSInteger keep = 0, keepMap = 0, removed = 0;
    long long kept = 0;
    for (NSDictionary *f in found) {
        long long sz = [(NSNumber *)f[@"s"] longLongValue];
        BOOL isMap = [(NSNumber *)f[@"m"] boolValue];
        if (isMap ? (keepMap < kSDKeepMaps)
                  : (keep < kSDKeepFiles && kept + sz <= kSDKeepBytes)) {
            if (isMap) keepMap++; else { keep++; kept += sz; }
            continue;
        }
        if ([fm removeItemAtPath:f[@"p"] error:NULL]) removed++;
    }
    if (removed) {
        NSLog(@"[sstsdoc] 清理旧文稿 %ld 份，保留文稿 %ld 份 / %.1f MB、章节表 %ld 份",
              (long)removed, (long)keep, kept / 1048576.0, (long)keepMap);
    }
}

/* ---------------- 播放「进度在走却没声」自愈 ---------------- */
/* 宿主自己的毛病（原版也一样）：一集放完自动进下一集、或手动点下一集时，
   新起的播放器在跑（rate>0、进度照走），但 AVAudioSession 没被重新激活，
   于是没有任何输出；用户手动「暂停再播放」就会重走一次激活，声音回来。
   这里把那个动作自动化：确认「在播 + 无 session 或播放器时间停住」才动手，
   冷却 12 秒、每集最多 5 次，绝不会把正常播放打断。 */
static void SDAudioWatch(void) {
    double now = CACurrentMediaTime();
    if (now - gAudChkAt < 1.0) return;
    gAudChkAt = now;

    /* 两种播放器都看：宿主有些源走 AVPlayer、有些走 AVAudioPlayer，
       只在「确实在播」时才谈有没有声音。 */
    AVPlayer *p = (gPlayer && gPlayer.currentItem) ? gPlayer : nil;
    AVAudioPlayer *ap = p ? nil : gAPlayer;
    BOOL playing = p ? (p.rate > 0.05f) : (ap ? ap.isPlaying : NO);
    double t = p ? CMTimeGetSeconds(p.currentTime) : (ap ? ap.currentTime : -1);
    if (!playing || !isfinite(t) || t < 0) { gAudRateAt = 0; gAudCT = -1; return; }
    if (gAudRateAt <= 0) { gAudRateAt = now; return; }
    if (now - gAudRateAt < 0.8) return;    /* 起播 0.8 秒内不判，免得开局就误动 */

    /* 「有没有接上输出」只能侧面看：AVAudioSession 没有公开的 isActive，
       但未激活时 currentRoute.outputs 是空的 —— 这就是「在播却没声」最硬的证据。
       另一条证据是播放器时间停住（rate>0 却不走），那是线路卡死。 */
    AVAudioSession *se = AVAudioSession.sharedInstance;
    BOOL noRoute = (se.currentRoute.outputs.count == 0);

    BOOL frozen = NO;
    if (gAudCT >= 0 && fabs(t - gAudCT) < 0.08) {
        if (now - gAudCTAt > 4.0) frozen = YES;
    } else {
        gAudCT = t;
        gAudCTAt = now;
    }

    if (!noRoute && !frozen) return;       /* 一切正常，什么都不做 */

    if (now - gAudFixAt < 12.0 || gAudFixes >= 5) return;
    gAudFixAt = now;
    gAudFixes++;
    gAudWhy = [NSString stringWithFormat:@"%@%@/%@",
               noRoute ? @"noroute" : @"", frozen ? @"frozen" : @"",
               se.currentRoute.outputs.firstObject.portType ?: @"-"];

    /* 先补激活（幂等），再走一次「暂停 → 播放」—— 就是用户手点的那两下 */
    NSError *sErr = nil;
    [se setActive:YES error:&sErr];
    if (p) {
        [p pause];
        AVPlayer *pp = p;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [pp play]; });
    } else if (ap) {
        [ap pause];
        [ap play];
    }
    gAudCT = -1;
}

static void SDTick(void) {
    /* 每 1 秒重扫一次：换集后插件会写新的 script_<itemId>.json。
     * 路径变了、mtime 变了、或宿主刚换了曲目（gForceScan）才重新解析。 */
    static double lastScan = 0;
    static int trimTick = 0;
    double now = CACurrentMediaTime();
    if (now - lastScan > 1.0) {
        BOOL force = gForceScan;
        gForceScan = NO;
        lastScan = now;
        NSString *p = SDFindLatestScript();
        /* 按集名另挑过稿时，别被 script_current.json 立刻拉回去：
         * 那份稿还是上一集的，拉回去就又要等 3 秒、然后收起。标题换了才重新交给 SDFindLatestScript。 */
        NSString *tkNow = SDTitleKey(gNowTitle);
        if (gAltPath && gAltKey && tkNow.length && [gAltKey isEqualToString:tkNow] &&
            gCachePath && [gAltPath isEqualToString:gCachePath] &&
            [NSFileManager.defaultManager fileExistsAtPath:gAltPath]) {
            p = gAltPath;
        }
        double mt = 0;
        if (p) {
            NSDate *d = [NSFileManager.defaultManager attributesOfItemAtPath:p error:NULL][NSFileModificationDate];
            if (d) mt = d.timeIntervalSince1970;
        }
        if (!p) {
            if (gCachePath) { gCachePath = nil; gCacheMTime = 0; gLines = nil; gScriptEp = nil; gScriptDur = 0; }
        } else if (force || ![p isEqualToString:gCachePath] || fabs(mt - gCacheMTime) > 0.05) {
            gCachePath = p;
            gCacheMTime = mt;
            SDLoadScript(p);
        }
        /* 启动 10 秒后先清一次，之后每 60 秒一次（遍历沙盒要几百毫秒，别太频繁） */
        trimTick++;
        if (trimTick == 10 || trimTick >= 70) {
            if (trimTick >= 70) trimTick = 0;
            SDTrimCache();
        }
    }
    if (!gGestureDone) SDInstallGesture();
    SDRender();
    SDAudioWatch();
}

static void SDSetup(void) {
    if (gWindow) return;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    /* 旧版本把「常显诊断」写进了 defaults，导致一开就永不隐藏。
     * 现在不再读它，并主动清掉，免得老用户升级后还带着这个坑。 */
    [ud removeObjectForKey:@"sstsdocOverlayAlways"];
    gShowDiag = NO;
    /* 位置版本：老版本存的是「全屏窗口里的坐标」，语义变了，读到旧值就丢掉重来 */
    if ([ud integerForKey:@"sstsdocPosVer"] >= 2 && [ud objectForKey:@"sstsdocCy"]) {
        gPosX = [ud doubleForKey:@"sstsdocCx"];
        gPosY = [ud doubleForKey:@"sstsdocCy"];
    }
    if ([ud objectForKey:@"sstsdocLead"]) gLead = [ud doubleForKey:@"sstsdocLead"];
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

    /* 双指上下滑 = 调提前量（单指拖位置，双指调同步，互不干扰） */
    UIPanGestureRecognizer *lead =
        [[UIPanGestureRecognizer alloc] initWithTarget:gDragTarget action:@selector(sdLead:)];
    lead.minimumNumberOfTouches = 2;
    lead.maximumNumberOfTouches = 2;
    [root addGestureRecognizer:lead];
    vc.view = root;
    gWindow.rootViewController = vc;
    /* 本版不画字幕条：窗口只留着挂调试信息，入口交给顶栏那个「文稿」按钮 */
    gWindow.hidden = YES;

    gLabel = [[SDPaddedLabel alloc] initWithFrame:CGRectZero];
    gLabel.numberOfLines = 0;
    gLabel.font = [UIFont systemFontOfSize:20];
    gLabel.textColor = UIColor.whiteColor;
    gLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.82];
    gLabel.layer.cornerRadius = 14;
    gLabel.clipsToBounds = YES;
    gLabel.textAlignment = NSTextAlignmentLeft;
    gLabel.text = @"文稿浮层已挂载";
    [vc.view addSubview:gLabel];

    /* 0.2 秒刷新：0.5 秒的节拍最多会晚半句，切句看起来就是「慢半拍」 */
    gTimer = [NSTimer scheduledTimerWithTimeInterval:0.2 repeats:YES block:^(NSTimer *t) {
        SDTick();
    }];
    [[NSRunLoop mainRunLoop] addTimer:gTimer forMode:NSRunLoopCommonModes];
}

__attribute__((constructor)) static void SDEntry(void) {
    /* hook 必须尽早装：播放器实例是在 -[AVPlayer play] 那一刻抓到的，
     * 装晚了就拿不到（纯音频没有 AVPlayerLayer，没别的地方能找到它）。 */
    SDInstallHooks();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ SDSetup(); });
}

/* ======================================================================
 * 播放页「封面 / AI文稿」+ 跟读页
 * ----------------------------------------------------------------------
 * 浮层那条老路的问题：它是盖在 App 上的一层字，永远不像 App 自己的界面。
 * 现在分两层：
 *   1) 就地文稿（默认）：入口是播放页顶栏正中的「封面 / AI文稿」胶囊，
 *      选 AI文稿 就在封面那块区域里铺开整集文稿，App 自己的进度条、上下集、
 *      加入书架、倍速、定时 全部照常可见可点 —— 详见文件末尾；
 *   2) 全屏跟读页（长按胶囊）：整集逐句排版、可调字号、自带进度条。
 * 数据、时间戳、集归属判定全部复用上面那套（gLines / SDIndexAt / gScriptCid）。
 * ====================================================================== */

/* 文稿页要「按 App 自己的播放/暂停按钮」，实现在文件后面，这里先声明 */
static UIView *SDFindAppPlayControl(UIView *root, UIView *skip, int depth);
static BOOL SDActivateControl(UIView *v);
static id gReaderVC = nil;
static CGFloat gDocFont = 17.5;

/* App 自己的窗口（排除我们自己的浮层窗口） */
static UIWindow *SDAppWindow(void) {
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        if (ws.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *w in ws.windows) {
            if (w == gWindow) continue;
            if (w.isKeyWindow) return w;
        }
        for (UIWindow *w in ws.windows) {
            if (w == gWindow) continue;
            if (!w.isHidden && w.windowLevel <= UIWindowLevelNormal + 0.1) return w;
        }
    }
    return nil;
}

static UIViewController *SDTopViewController(void) {
    UIViewController *vc = SDAppWindow().rootViewController;
    if (!vc) return nil;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if ([vc isKindOfClass:[UINavigationController class]])
        vc = ((UINavigationController *)vc).topViewController ?: vc;
    if ([vc isKindOfClass:[UITabBarController class]])
        vc = ((UITabBarController *)vc).selectedViewController ?: vc;
    return vc;
}

/* ---------------- 每一句一行 ---------------- */
@interface SDLineCell : UITableViewCell
@property (nonatomic, strong) UILabel *lab;
@end

@implementation SDLineCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid {
    self = [super initWithStyle:style reuseIdentifier:rid];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.contentView.backgroundColor = UIColor.clearColor;
        /* 行高由外部精确算出，文本一旦算多就会溢出到相邻行（表现为拖影/文字重叠），
           所以这里必须裁掉，绝不能让 UILabel 往 cell 外面画。 */
        self.contentView.clipsToBounds = YES;
        self.clipsToBounds = YES;
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        _lab = [[UILabel alloc] initWithFrame:CGRectZero];
        _lab.numberOfLines = 0;
        /* 默认是 TruncatingTail，行高不够就会把整段压成「赵主任一定要第一时间出现在…」，
           长句必须按词换行。 */
        _lab.lineBreakMode = NSLineBreakByWordWrapping;
        _lab.clipsToBounds = YES;
        [self.contentView addSubview:_lab];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize s = self.contentView.bounds.size;
    self.lab.frame = CGRectMake(18.0, 7.0, MAX(0.0, s.width - 36.0), MAX(0.0, s.height - 14.0));
}
@end

/* ---------------- 全屏跟读页（顶部栏 + 正文 + 底部播放条） ---------------- */
/* 句内进度 f（0~1）→ 滚动份额。
   以前是整句线性推进，结果当前句从「正中」一路飘到屏幕上方 1~1.5 行处（段落越长飘得越远），
   一眼看去像是文稿跑到读音前面去了。现在让它大段时间钉在中间，只在句子末尾 22% 里
   用缓入缓出把下一句带上来：既没有跳行，也不会一直往上飘。 */
static double SDGlide(double f) {
    const double start = 0.78;
    if (f <= start) return 0.0;
    double u = (f - start) / (1.0 - start);
    if (u > 1.0) u = 1.0;
    if (u < 0.0) u = 0.0;
    return u * u * (3.0 - 2.0 * u);   // smoothstep：起止速度为 0，没有顿挫
}

static NSString *SDTimeStr(double t) {
    if (!isfinite(t) || t < 0) t = 0;
    int s = (int)(t + 0.5);
    return [NSString stringWithFormat:@"%d:%02d", s / 60, s % 60];
}

/* 墨色：亮底用近黑、暗底用近白。播放页的背景是封面氛围色，两种都可能出现，
   写死白色在浅色封面 / 浅色主题下就是「白字看不见」。 */
static BOOL gDocOnLight = NO;
static UIColor *SDInk(CGFloat alpha) {
    UIColor *base = gDocOnLight ? [UIColor colorWithWhite:0.06 alpha:1.0]
                                : [UIColor colorWithWhite:1.00 alpha:1.0];
    return [base colorWithAlphaComponent:alpha];
}

@interface SDReaderViewController : UIViewController <UITableViewDataSource, UITableViewDelegate>
/* embedded = 作为播放页里的一块就地显示（不建顶栏和底部播放条，不自带进度条），
   正文、滚动、高亮、点句跳转这些和全屏页完全同一套代码。 */
@property (nonatomic, assign) BOOL embedded;
@property (nonatomic, strong) UIView *bar;
@property (nonatomic, strong) UILabel *epLab;
@property (nonatomic, strong) UIButton *jumpBtn;
@property (nonatomic, strong) UIButton *fontDown;
@property (nonatomic, strong) UIButton *fontUp;
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) UIView *playBar;
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) UILabel *tLab;
@property (nonatomic, strong) UILabel *dLab;
@property (nonatomic, strong) UIButton *playBtn;
@property (nonatomic, strong) NSArray *lines;
@property (nonatomic, strong) NSMutableDictionary *heights;
@property (nonatomic, copy) NSString *cid;
@property (nonatomic, assign) NSInteger cur;
@property (nonatomic, assign) BOOL follow;
@property (nonatomic, assign) BOOL scrubbing;
@property (nonatomic, assign) double scrubUntil;   // scrubbing 的自动过期时刻（CACurrentMediaTime）
@property (nonatomic, assign) double seekTarget;   // 待确认落地的 seek 目标，<0 表示没有
@property (nonatomic, assign) double verifyAt;     // 上次几何自检/重建的时刻（冷却用）
@property (nonatomic, assign) CGFloat anchorA;     // 当前句行中线（表格真实坐标）
@property (nonatomic, assign) CGFloat anchorB;     // 下一句行中线
@property (nonatomic, assign) NSInteger anchorRow; // 锚点对应的行号，-1 表示不可用
@property (nonatomic, strong) UILabel *dbgLab;     // 诊断条：点一下隐藏，点原位再叫回来
@property (nonatomic, assign) BOOL hudOn;          // 诊断条是否显示（记住上次选择）
@property (nonatomic, assign) BOOL idleSaved;      // 是否已记下 App 原来的熄屏设定
@property (nonatomic, assign) BOOL idlePrev;       // 记下的原值（离开文稿页时还回去）
@property (nonatomic, assign) NSInteger tickN;
@property (nonatomic, assign) CGFloat barH;
@property (nonatomic, assign) CGFloat lastW;
@property (nonatomic, assign) CGFloat lastH;
@property (nonatomic, assign) double lastJump;   // 上次「重新钉回中线」的时刻（节流用）
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic, strong) NSMutableArray *mids;   // 每行中线的 content-y
@property (nonatomic, assign) CGFloat contentH;
@property (nonatomic, strong) NSTimer *tick;
@end

/* 前置声明：类内部方法互相调用，避免「定义在后、调用在前」的隐式声明告警 */
@interface SDReaderViewController ()
- (UIButton *)sdBarButton:(NSString *)symbol action:(SEL)sel size:(CGFloat)sz;
- (void)sdClose;
- (void)sdFontDown;
- (void)sdFontUp;
- (void)sdFontStep:(CGFloat)d;
- (void)sdJumpNow;
- (void)sdReloadScript;
- (NSInteger)sdIndexNow;
- (CGFloat)sdHeightForRow:(NSInteger)row;
- (void)sdDropHeights;
- (void)sdBuildMids;
- (double)sdPosAtTime:(double)t;
- (double)sdPosNow;
- (void)sdShowPos:(double)pos;
- (CGFloat)sdOffsetForPos:(double)pos;
- (void)sdFrame:(CADisplayLink *)link;
- (double)sdDuration;
- (void)sdApplyIndex:(NSInteger)idx animated:(BOOL)animated;
- (void)sdTick;
- (void)sdSlide;
- (void)sdSlideEnd;
- (void)sdUnlockIfExpired;
- (void)sdVerifyGeom;
- (void)sdUpdateAnchor;
- (CGFloat)sdRowMid:(NSInteger)row fallback:(CGFloat)fb;
- (void)sdSeekToTime:(double)t;
- (void)sdTogglePlay;
- (void)sdSyncPlayIcon;
- (void)sdHudTap;
@end

@implementation SDReaderViewController

- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleLightContent; }

- (UIButton *)sdBarButton:(NSString *)symbol action:(SEL)sel size:(CGFloat)sz {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:sz weight:UIImageSymbolWeightRegular];
    [b setImage:[UIImage systemImageNamed:symbol withConfiguration:cfg] forState:UIControlStateNormal];
    b.tintColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.08 alpha:1.0];
    self.lines = gLines ?: @[];
    self.cid = gScriptCid;
    self.follow = YES;
    self.cur = -1;

    _bar = [[UIView alloc] initWithFrame:CGRectZero];
    _bar.backgroundColor = [UIColor colorWithWhite:0.07 alpha:1.0];
    [self.view addSubview:_bar];

    UIButton *close = [self sdBarButton:@"chevron.down" action:@selector(sdClose) size:17.0];
    close.tag = 101;
    [_bar addSubview:close];

    _epLab = [[UILabel alloc] initWithFrame:CGRectZero];
    _epLab.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    _epLab.textColor = [UIColor colorWithWhite:1.0 alpha:0.92];
    _epLab.lineBreakMode = NSLineBreakByTruncatingTail;
    [_bar addSubview:_epLab];

    _fontDown = [self sdBarButton:@"textformat.size.smaller" action:@selector(sdFontDown) size:15.0];
    _fontUp = [self sdBarButton:@"textformat.size.larger" action:@selector(sdFontUp) size:15.0];
    _jumpBtn = [self sdBarButton:@"arrow.down.to.line" action:@selector(sdJumpNow) size:15.0];
    [_bar addSubview:_fontDown];
    [_bar addSubview:_fontUp];
    [_bar addSubview:_jumpBtn];

    _table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    _table.dataSource = self;
    _table.delegate = self;
    _table.separatorStyle = UITableViewCellSeparatorStyleNone;
    _table.backgroundColor = UIColor.clearColor;
    _table.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    /* 之前用 UITableViewAutomaticDimension + estimatedRowHeight，但 SDLineCell 是纯
       frame 布局、没有 Auto Layout 约束，系统算不出真实高度 → 全部退回估算的 40pt，
       长句被压成一行并截成「…」。现在改成下面 heightForRow 自己量文本。 */
    _table.rowHeight = 44.0;
    self.heights = [NSMutableDictionary dictionary];
    [self.view addSubview:_table];

    /* 底部播放条：进度、时间、播放/暂停（点进度可拖动定位） */
    _playBar = [[UIView alloc] initWithFrame:CGRectZero];
    _playBar.backgroundColor = [UIColor colorWithWhite:0.07 alpha:1.0];
    [self.view addSubview:_playBar];

    _slider = [[UISlider alloc] initWithFrame:CGRectZero];
    _slider.minimumValue = 0.0;
    _slider.maximumValue = 1.0;
    _slider.minimumTrackTintColor = [UIColor colorWithRed:1.0 green:0.42 blue:0.28 alpha:1.0];
    _slider.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.22];
    _slider.thumbTintColor = UIColor.whiteColor;
    [_slider addTarget:self action:@selector(sdSlide) forControlEvents:UIControlEventValueChanged];
    [_slider addTarget:self action:@selector(sdSlideEnd) forControlEvents:UIControlEventTouchUpInside |
                                                             UIControlEventTouchUpOutside |
                                                             UIControlEventTouchCancel];
    [_playBar addSubview:_slider];

    _tLab = [[UILabel alloc] initWithFrame:CGRectZero];
    _tLab.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightRegular];
    _tLab.textColor = [UIColor colorWithWhite:1.0 alpha:0.65];
    [_playBar addSubview:_tLab];

    _dLab = [[UILabel alloc] initWithFrame:CGRectZero];
    _dLab.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightRegular];
    _dLab.textColor = [UIColor colorWithWhite:1.0 alpha:0.65];
    _dLab.textAlignment = NSTextAlignmentRight;
    [_playBar addSubview:_dLab];

    _playBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *pcfg =
        [UIImageSymbolConfiguration configurationWithPointSize:26.0 weight:UIImageSymbolWeightMedium];
    [_playBtn setImage:[UIImage systemImageNamed:@"pause.fill" withConfiguration:pcfg]
              forState:UIControlStateNormal];
    _playBtn.tintColor = [UIColor colorWithRed:1.0 green:0.42 blue:0.28 alpha:1.0];
    [_playBtn addTarget:self action:@selector(sdTogglePlay) forControlEvents:UIControlEventTouchUpInside];
    [_playBar addSubview:_playBtn];

    /* 诊断条（调试用，平时可以点掉）：点它一下就地隐藏，再点同一位置叫回来。
       隐藏后只剩一条 44×30 的透明热区留在原位，所以「点原位」仍然有效。 */
    self.hudOn = [NSUserDefaults.standardUserDefaults objectForKey:@"sdHudOn"]
                     ? [NSUserDefaults.standardUserDefaults boolForKey:@"sdHudOn"]
                     : YES;
    _dbgLab = [[UILabel alloc] initWithFrame:CGRectZero];
    _dbgLab.numberOfLines = 2;
    _dbgLab.font = [UIFont monospacedSystemFontOfSize:10.0 weight:UIFontWeightRegular];
    _dbgLab.userInteractionEnabled = YES;
    [_dbgLab addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self
                                                                        action:@selector(sdHudTap)]];
    [self.view addSubview:_dbgLab];

    /* 就地模式（播放页里那一块）：只留正文。顶栏、底部播放条、诊断条整套摘掉，
       背景交给外层容器画（页面氛围图），播放控制继续用 App 自己的。 */
    if (self.embedded) {
        [_bar removeFromSuperview];
        _bar = nil;
        [_playBar removeFromSuperview];
        _playBar = nil;
        _slider = nil;
        _tLab = nil;
        _dLab = nil;
        _playBtn = nil;
        [_dbgLab removeFromSuperview];
        _dbgLab = nil;
        self.hudOn = NO;
        self.view.backgroundColor = UIColor.clearColor;
        _table.backgroundColor = UIColor.clearColor;
        _table.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    /* 看稿时别自动熄屏：先记下 App 原来的设定，离开文稿页时原样还回去。
       idleTimerDisabled 是本 App 自己的标记（不是系统设置），不需要任何权限，
       也不改「设置-显示-自动锁定」；App 自己要是本来就常亮（prev=YES），还原后照样常亮。 */
    if (!self.idleSaved) {
        self.idleSaved = YES;
        self.idlePrev = UIApplication.sharedApplication.idleTimerDisabled;
    }
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    [self sdReloadScript];
    [self sdJumpNow];
    __weak SDReaderViewController *weakSelf = self;
    self.tick = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) {
        [weakSelf sdTick];
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.tick forMode:NSRunLoopCommonModes];

    /* 逐帧跟随：把「当前播放时间」换算成小数的行号，再换算成偏移量，屏幕上就是
       匀速的线性滚动。之前靠 0.25s 定时器 + scrollToRow，一跳一行，看起来在抖。 */
    self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(sdFrame:)];
    [self.link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

/* viewWillAppear 里表格还没布局（bounds 为 0），这时 reloadData 会让 UITableView 把
   每行高度按「兜底宽度」量一遍并缓存下来；布局完成后我们自己的 mids 是按真实宽度算的，
   两者从一开始就不一致，而且误差会随行号累积 —— 表现为从播放页回到文稿页后高亮
   越来越偏上、偏到看不见。所以真正布局完再清一次缓存、重载。 */
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    /* 再压一次：宿主切集/切页时偶尔会把它自己的 idle 状态写回来，这里补上 */
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    [self sdDropHeights];
    [_table reloadData];
    [self sdBuildMids];
    self.anchorRow = -1;
    [self sdJumpNow];
    self.verifyAt = 0.0;
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    /* 文稿页收起 → 自动熄屏恢复原设定（关闭/下滑关闭/被宿主收回都走这里） */
    if (self.idleSaved) {
        self.idleSaved = NO;
        UIApplication.sharedApplication.idleTimerDisabled = self.idlePrev;
    }
    [self.tick invalidate];
    self.tick = nil;
    [self.link invalidate];
    self.link = nil;
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    gReaderVC = nil;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGSize s = self.view.bounds.size;

    /* 就地模式：表格铺满整块，上下各留半屏内边距 —— 这样第一句和最后一句
       都能滚到中线，和全屏页的手感一致（否则末尾几句永远到不了中间）。 */
    if (self.embedded) {
        _barH = 0.0;
        _table.frame = CGRectMake(0, 0, s.width, s.height);
        CGFloat pad = MAX(24.0, s.height / 2.0 - 30.0);
        UIEdgeInsets in0 = _table.contentInset;
        in0.top = pad;
        in0.bottom = pad;
        _table.contentInset = in0;
        _table.scrollIndicatorInsets = UIEdgeInsetsMake(4.0, 0, 4.0, 0);
        if (self.lastW > 1.0 && fabs(self.lastW - s.width) > 0.5) {
            [self sdDropHeights];
            self.anchorRow = -1;
            self.lines = gLines ?: @[];
            __weak SDReaderViewController *ws = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                [ws.table reloadData];
            });
        }
        self.lastW = s.width;

        /* 高度变了（首次铺开 / 窗口尺寸变化）中线就变了，得把当前句重新钉回中间；
           否则会一直停在旧的中线位置，看起来永远是偏上的。
           阈值 2pt + 0.4 秒节流：亚像素级别的尺寸变化不能每次都重定位，
           否则表格会被反复拽回中线，看着就是在抖。 */
        if (fabs(self.lastH - s.height) > 2.0) {
            self.lastH = s.height;
            self.anchorRow = -1;
            double t = CACurrentMediaTime();
            if (t - self.lastJump > 0.4) {
                self.lastJump = t;
                __weak SDReaderViewController *ws = self;
                dispatch_async(dispatch_get_main_queue(), ^{
                    [ws sdJumpNow];
                });
            }
        }
        return;
    }

    CGFloat top = self.view.safeAreaInsets.top;
    CGFloat bottom = self.view.safeAreaInsets.bottom;
    _barH = top + 46.0;
    _bar.frame = CGRectMake(0, 0, s.width, _barH);
    UIButton *close = (UIButton *)[_bar viewWithTag:101];
    close.frame = CGRectMake(4.0, top, 44.0, 46.0);
    _jumpBtn.frame = CGRectMake(s.width - 44.0, top, 44.0, 46.0);
    _fontUp.frame = CGRectMake(s.width - 86.0, top, 42.0, 46.0);
    _fontDown.frame = CGRectMake(s.width - 126.0, top, 42.0, 46.0);
    _epLab.frame = CGRectMake(50.0, top, MAX(0.0, s.width - 50.0 - 130.0), 46.0);

    CGFloat pbH = 92.0 + bottom;
    _playBar.frame = CGRectMake(0, s.height - pbH, s.width, pbH);
    _slider.frame = CGRectMake(16.0, 4.0, s.width - 32.0, 28.0);
    _tLab.frame = CGRectMake(16.0, 30.0, 60.0, 16.0);
    _dLab.frame = CGRectMake(s.width - 76.0, 30.0, 60.0, 16.0);
    _playBtn.frame = CGRectMake((s.width - 52.0) / 2.0, 44.0, 52.0, 44.0);

    _table.frame = CGRectMake(0, _barH, s.width, MAX(0.0, s.height - _barH - pbH));
    if (self.hudOn) {
        _dbgLab.frame = CGRectMake(0, s.height - pbH - 30.0, s.width, 30.0);
        _dbgLab.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.62];
        _dbgLab.textColor = [UIColor colorWithRed:0.55 green:0.78 blue:1.0 alpha:0.95];
    } else {
        _dbgLab.frame = CGRectMake(0, s.height - pbH - 30.0, 44.0, 30.0);
        _dbgLab.backgroundColor = UIColor.clearColor;
        _dbgLab.text = nil;
    }
    [self.view bringSubviewToFront:_dbgLab];
    UIEdgeInsets in = _table.contentInset;
    in.top = 6.0;
    in.bottom = 140.0;
    _table.contentInset = in;
    _table.scrollIndicatorInsets = UIEdgeInsetsMake(0, 0, 60.0, 0);

    /* 宽度变了（转屏）行高就得重算，否则按旧宽度换的行会留白或被裁 */
    if (self.lastW > 1.0 && fabs(self.lastW - s.width) > 0.5) {
        [self sdDropHeights];
        self.anchorRow = -1;
        __weak SDReaderViewController *ws = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [ws.table reloadData];
        });
    }
    self.lastW = s.width;
}

- (void)sdClose {
    [self.tick invalidate];
    self.tick = nil;
    [self.link invalidate];
    self.link = nil;
    /* 就地模式没有自己的关闭按钮；被调用时按「切回封面」处理 */
    if (self.embedded) {
        SDDocSetTab(NO);
        return;
    }
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)sdFontDown { [self sdFontStep:-1.5]; }
- (void)sdFontUp { [self sdFontStep:+1.5]; }
- (void)sdFontStep:(CGFloat)d {
    gDocFont = MAX(14.0, MIN(26.0, gDocFont + d));
    [NSUserDefaults.standardUserDefaults setDouble:(double)gDocFont forKey:@"sdDocFont"];
    [self sdDropHeights];
    [_table reloadData];
    self.anchorRow = -1;
    [self sdJumpNow];
}

- (void)sdJumpNow {
    self.follow = YES;
    NSInteger idx = [self sdIndexNow];
    if (idx < 0) return;
    [self sdApplyIndex:idx animated:YES];
}

- (void)sdReloadScript {
    self.lines = gLines ?: @[];
    self.cid = gScriptCid;
    self.cur = -1;
    self.anchorRow = -1;
    [self sdDropHeights];
    [_table reloadData];
    /* 让 contentSize 立刻跟着新行高刷新，否则紧跟其后的逐帧定位会被旧的
       contentSize 夹住，表现为开页瞬间位置偏一下 */
    [_table layoutIfNeeded];
    self.epLab.text = (gScriptEp.length ? gScriptEp : @"文稿");
}

- (NSInteger)sdIndexNow {
    double t = SDCurrentTime() + gLead;
    AVPlayer *pl = gPlayer;
    if (!pl || !pl.currentItem) pl = SDFindPlayer();
    if (pl && pl.currentItem) {
        double pt = CMTimeGetSeconds(pl.currentTime);
        if (isfinite(pt) && pt >= 0) t = pt + gLead;
    }
    return SDIndexAt(t);
}

- (double)sdDuration {
    AVPlayer *pl = gPlayer;
    if (pl && pl.currentItem) {
        double d = CMTimeGetSeconds(pl.currentItem.duration);
        if (isfinite(d) && d > 1) return d;
    }
    return gDur;
}

/* 每行中线（content 坐标）预扫一遍：60fps 里绝不调用 rectForRowAtIndexPath，
   那个接口会触发表格内部几何重算，逐帧调用就是抖动的来源之一。 */
- (void)sdBuildMids {
    /* 宽度还没就绪就量，会把整页按兜底宽度算错；此时宁可让 mids 空着，
       等 sdShowPos 下次（宽度正常时）重建。 */
    if (_table.bounds.size.width < 80.0) {
        [self.mids removeAllObjects];
        self.contentH = 0.0;
        return;
    }
    NSInteger n = (NSInteger)self.lines.count;
    NSMutableArray *a = [NSMutableArray arrayWithCapacity:(NSUInteger)MAX(0, n)];
    CGFloat y = 0.0;
    for (NSInteger i = 0; i < n; i++) {
        CGFloat h = [self sdHeightForRow:i];
        [a addObject:@(y + h / 2.0)];
        y += h;
    }
    self.mids = a;
    self.contentH = y;
}

/* 某个时刻 → 小数行号。与播放器无关：拖动进度条时就用它做实时预览，
   所以「拖动进度」和「实际播放」算出来的位置一定是同一套逻辑。 */
- (double)sdPosAtTime:(double)t {
    NSInteger n = (NSInteger)self.lines.count;
    if (n == 0) return -1.0;
    t += gLead;
    NSInteger idx = SDIndexAt(t);
    if (idx < 0) return -1.0;
    double t0 = SDNum(self.lines[(NSUInteger)idx][@"t"]) / 1000.0;
    double t1 = (idx + 1 < n) ? SDNum(self.lines[(NSUInteger)(idx + 1)][@"t"]) / 1000.0 : t0;
    double f = 0.0;
    /* 两句间隔太短（<0.6s）时不做插值，免得瞬移 */
    if (t1 > t0 + 0.6) f = (t - t0) / (t1 - t0);
    if (f < 0.0) f = 0.0;
    if (f > 1.0) f = 1.0;
    return (double)idx + f;
}

- (double)sdPosNow {
    AVPlayer *pl = gPlayer;
    if (!pl || !pl.currentItem) pl = SDFindPlayer();
    double t = -1.0;
    if (pl && pl.currentItem) {
        double pt = CMTimeGetSeconds(pl.currentTime);
        if (isfinite(pt) && pt >= 0) t = pt;
    }
    if (t < 0.0) t = SDCurrentTime();
    return [self sdPosAtTime:t];
}

/* 小数行号 → 让「那一行」停在表格正中的 contentOffset.y */
/* 锚点：当前句和下一句在表格里的**真实**中线。以前是拿我们自己累加的行高算出来的
   （mids），和 UITableView 实际排出来的位置差了 0.6pt/行 —— 一百多行之后就是 76pt，
   高亮直接偏上两三行、再往后整屏跑掉。改成直接问表格要坐标，差异归零。
   只在换句时问一次（两次 rectForRow），逐帧仍然只做插值，不会拖慢滚动。 */
- (CGFloat)sdRowMid:(NSInteger)row fallback:(CGFloat)fb {
    if (row < 0 || row >= (NSInteger)self.lines.count) return fb;
    CGRect r = [_table rectForRowAtIndexPath:[NSIndexPath indexPathForRow:row inSection:0]];
    if (CGRectIsEmpty(r) || r.size.height < 1.0) return fb;
    return r.origin.y + r.size.height / 2.0;
}

- (void)sdUpdateAnchor {
    NSInteger n = (NSInteger)self.lines.count;
    NSInteger i = self.cur;
    if (n == 0 || i < 0 || i >= n) {
        self.anchorRow = -1;
        return;
    }
    NSIndexPath *ip = [NSIndexPath indexPathForRow:i inSection:0];
    CGRect r = [_table rectForRowAtIndexPath:ip];
    if (CGRectIsEmpty(r) || r.size.height < 1.0) {
        /* 该行还没被表格排版（大跨度跳转时）：先让表格自己滚过去，逼它把行排出来 */
        [_table scrollToRowAtIndexPath:ip atScrollPosition:UITableViewScrollPositionMiddle animated:NO];
        r = [_table rectForRowAtIndexPath:ip];
        if (CGRectIsEmpty(r) || r.size.height < 1.0) {
            self.anchorRow = -1;
            return;
        }
    }
    self.anchorA = r.origin.y + r.size.height / 2.0;
    self.anchorB = [self sdRowMid:i + 1 fallback:self.anchorA + r.size.height];
    self.anchorRow = i;
}

- (CGFloat)sdOffsetForPos:(double)pos {
    NSInteger n = (NSInteger)self.lines.count;
    if (n == 0) return _table.contentOffset.y;
    if (pos < 0.0) pos = 0.0;
    NSInteger i = (NSInteger)floor(pos);
    if (i > n - 1) i = n - 1;
    if (i < 0) i = 0;
    double f = pos - i;
    if (f < 0.0) f = 0.0;
    if (f > 1.0) f = 1.0;

    CGFloat mid;
    if (self.anchorRow == i) {
        CGFloat a = self.anchorA, b = self.anchorB;
        if (i + 1 < n) mid = a + (CGFloat)SDGlide(f) * (b - a);
        else mid = a;
    } else {
        /* 锚点还没跟上（换句瞬间）：先用自己累加的中线兜一下，下一个 tick 就换成真实值 */
        NSInteger m = (NSInteger)self.mids.count;
        if (m == 0) return _table.contentOffset.y;
        NSInteger k = (i > m - 1) ? m - 1 : i;
        mid = [self.mids[(NSUInteger)k] doubleValue];
        if (k + 1 < m) mid += (CGFloat)SDGlide(f) * ([self.mids[(NSUInteger)(k + 1)] doubleValue] - mid);
    }

    CGFloat h = _table.bounds.size.height;
    CGFloat minY = -_table.contentInset.top;
    CGFloat ch = _table.contentSize.height;
    if (ch < 1.0) ch = self.contentH;
    CGFloat maxY = ch + _table.contentInset.bottom - h;
    if (maxY < minY) maxY = minY;
    return MAX(minY, MIN(maxY, mid - h / 2.0));
}

/* 把「某个小数行号」落到屏幕上：换高亮 + 把它摆到正中。
   逐帧跟随和拖动进度条预览都走这一个入口，两条路径不会各算一套。 */
- (void)sdShowPos:(double)pos {
    if (pos < 0.0 || self.lines.count == 0) return;
    if ((NSInteger)self.mids.count != (NSInteger)self.lines.count) {
        if (_table.bounds.size.width < 80.0) return;
        [self sdBuildMids];
    }
    NSInteger idx = (NSInteger)floor(pos);
    if (idx != self.cur) [self sdApplyIndex:idx animated:NO];
    CGFloat y = [self sdOffsetForPos:pos];
    if (fabs(_table.contentOffset.y - y) < 0.3) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _table.contentOffset = CGPointMake(_table.contentOffset.x, y);
    [CATransaction commit];
}

- (void)sdFrame:(CADisplayLink *)link {
    [self sdUnlockIfExpired];
    if (!self.follow || self.scrubbing) return;
    if (self.lines.count == 0) return;
    [self sdShowPos:[self sdPosNow]];
}

- (void)sdApplyIndex:(NSInteger)idx animated:(BOOL)animated {
    if (idx < 0 || idx >= (NSInteger)self.lines.count) return;
    NSInteger old = self.cur;
    if (old == idx) return;
    self.cur = idx;
    NSMutableArray *paths = [NSMutableArray array];
    if (old >= 0 && old < (NSInteger)self.lines.count)
        [paths addObject:[NSIndexPath indexPathForRow:old inSection:0]];
    [paths addObject:[NSIndexPath indexPathForRow:idx inSection:0]];
    [_table reloadRowsAtIndexPaths:paths withRowAnimation:UITableViewRowAnimationNone];
    [self sdUpdateAnchor];
    /* 滚动交给 sdFrame 逐帧做，这里不再自己滚（两套滚动源打架就是抖动的根源） */
}

- (void)sdTick {
    if ((gScriptCid && ![gScriptCid isEqualToString:(self.cid ?: @"")]) ||
        (self.lines.count == 0 && gLines.count > 0)) {
        [self sdReloadScript];
        [self sdJumpNow];
    }
    [self sdUnlockIfExpired];
    [self sdVerifyGeom];
    NSInteger idx = [self sdIndexNow];
    /* 拖动进度条期间以滑块为准，别让播放器的旧时间把高亮抢回去 */
    if (!self.scrubbing && idx >= 0 && idx != self.cur) [self sdApplyIndex:idx animated:NO];

    double dur = [self sdDuration];
    /* 时间/时长文字无论是否在拖动都要刷新：之前整块被 scrubbing 挡住，
       一旦锁没解开，松开手指后时间就「停住不走」了。 */
    if (!self.scrubbing) {
        double t = SDCurrentTime();
        AVPlayer *pl = gPlayer;
        if (pl && pl.currentItem) {
            double pt = CMTimeGetSeconds(pl.currentTime);
            if (isfinite(pt) && pt >= 0) t = pt;
        }
        if (dur > 1) _slider.value = (float)MAX(0.0, MIN(1.0, t / dur));
        _tLab.text = SDTimeStr(t);
    }
    _dLab.text = (dur > 0) ? SDTimeStr(dur) : @"--:--";

    /* 诊断条：点一下隐藏后就不再刷文字（省点事），点原位再叫回来 */
    if (self.hudOn) {
        self.tickN++;
        if (self.tickN % 4 == 0) {
            double dbgT = SDCurrentTime();
            AVPlayer *dp = gPlayer;
            if (!dp || !dp.currentItem) dp = SDFindPlayer();
            if (dp && dp.currentItem) {
                double pt = CMTimeGetSeconds(dp.currentTime);
                if (isfinite(pt) && pt >= 0) dbgT = pt;
            }
            NSInteger ci = (self.cur >= 0 && self.cur < (NSInteger)self.lines.count) ? self.cur : 0;
            double rectMid = [self sdRowMid:ci fallback:-1.0];
            _dbgLab.text = [NSString stringWithFormat:
                @"t=%.1f i=%ld n=%ld w=%.0f ar=%ld\na=%.0f b=%.0f r=%.0f off=%.0f cs=%.0f cH=%.0f f=%d s=%d\nau=%d %@",
                dbgT, (long)ci, (long)self.lines.count, _table.bounds.size.width,
                (long)self.anchorRow, self.anchorA, self.anchorB, rectMid,
                _table.contentOffset.y, _table.contentSize.height, self.contentH,
                (int)self.follow, (int)self.scrubbing,
                gAudFixes, gAudWhy ?: @"-"];
        }
    }

    if (_playBtn) {
        AVPlayer *pl2 = gPlayer;
        BOOL playing = (pl2 && pl2.rate > 0.01f);
        NSString *img = playing ? @"pause.fill" : @"play.fill";
        UIImageSymbolConfiguration *pcfg =
            [UIImageSymbolConfiguration configurationWithPointSize:26.0 weight:UIImageSymbolWeightMedium];
        if (![[_playBtn imageForState:UIControlStateNormal] isEqual:[UIImage systemImageNamed:img withConfiguration:pcfg]]) {
            [_playBtn setImage:[UIImage systemImageNamed:img withConfiguration:pcfg] forState:UIControlStateNormal];
        }
    }
}

/* 诊断条：点一下隐藏、再点一下打开（隐藏时留一条 44×30 的透明热区在原位，
   和以前浮层「点一下收起、点原位再现」的手感一致），状态记进 NSUserDefaults。 */
- (void)sdHudTap {
    self.hudOn = !self.hudOn;
    [NSUserDefaults.standardUserDefaults setBool:self.hudOn forKey:@"sdHudOn"];
    if (!self.hudOn) {
        _dbgLab.text = nil;
    }
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
}

/* 拖动中只做预览：文稿实时跟着滑块走，音频等松手才 seek。
   以前拖动时文稿不动、松手后又立刻把滑块弹回旧进度，看着就是「乱了」。 */
- (void)sdSlide {
    self.scrubbing = YES;
    self.follow = YES;
    self.seekTarget = -1.0;
    /* 手指按住期间由 sdUnlockIfExpired 里的 _slider.isTracking 续命；
       手指不在滑块上（点一下轨道那种）只锁 0.35s，别让文稿白停一拍 */
    self.scrubUntil = CACurrentMediaTime() + (_slider.isTracking ? 1.5 : 0.35);
    double dur = [self sdDuration];
    if (dur <= 1.0) return;
    double t = dur * MAX(0.0, MIN(1.0, (double)_slider.value));
    _tLab.text = SDTimeStr(t);
    [self sdShowPos:[self sdPosAtTime:t]];
}

- (void)sdSlideEnd {
    double dur = [self sdDuration];
    if (dur <= 1.0) {
        self.scrubbing = NO;
        self.seekTarget = -1.0;
        return;
    }
    double t = dur * MAX(0.0, MIN(1.0, (double)_slider.value));
    _tLab.text = SDTimeStr(t);
    [self sdSeekToTime:t];
}

/* 几何自检：预扫出来的 mids 必须和表格真实行位置一致。只要差超过 1pt（行高缓存/布局
   时机不一致造成的），就整体重建并重载 —— 这种偏差会按行号累积，最后整屏错位、
   高亮直接跑到屏幕外。冷却 2s，避免反复重载。 */
/* 几何自检：锚点必须和表格真实行位置一致。行高/宽度任何一次变动之后锚点都可能过期，
   这里每 0.25s 比一次，差超过 1pt 就重新取锚点（只重取坐标，不重载表格，成本可忽略）。 */
- (void)sdVerifyGeom {
    NSInteger n = (NSInteger)self.lines.count;
    if (n == 0 || _table.bounds.size.width < 80.0) return;
    if (self.cur < 0 || self.cur >= n) return;
    if (self.anchorRow != self.cur) { [self sdUpdateAnchor]; return; }
    CGFloat want = [self sdRowMid:self.cur fallback:self.anchorA];
    if (fabs(want - self.anchorA) > 1.0) [self sdUpdateAnchor];
}

/* scrubbing 只应该覆盖「手指按住」和「seek 还没落地」这两段时间。
   旧实现只靠 seek 回调清除，回调一旦被后续 valueChanged 作的代次废掉就永远停在 YES：
   时间不走、文稿不动、音频自己照播 —— 正是「松开后时间显示不走了」这个现象。
   现在改成自动过期 + seek 落地即解，任何异常都不会再卡住。 */
- (void)sdUnlockIfExpired {
    double now = CACurrentMediaTime();
    /* 手指还按在滑块上：保持预览，并把过期时刻往后推 */
    if (_slider.isTracking) {
        self.scrubbing = YES;
        self.scrubUntil = now + 1.5;
        return;
    }
    if (!self.scrubbing) return;
    if (self.seekTarget >= 0.0) {
        AVPlayer *pl = gPlayer;
        if (!pl || !pl.currentItem) pl = SDFindPlayer();
        if (pl && pl.currentItem) {
            double pt = CMTimeGetSeconds(pl.currentTime);
            /* 播放器时间已经到目标附近 = seek 真的落地了，立刻恢复跟随 */
            if (isfinite(pt) && fabs(pt - self.seekTarget) < 0.8) {
                self.scrubbing = NO;
                self.seekTarget = -1.0;
                return;
            }
        }
    }
    if (now >= self.scrubUntil) {
        self.scrubbing = NO;
        self.seekTarget = -1.0;
    }
}

/* 统一的「跳到某个时间」：先按目标时间把文稿摆好，再等 seek 真正生效才放开逐帧跟随。
   否则播放器还停在旧时间，逐帧跟随会立刻把文稿拉回原处（拖进度条/点句子都踩这个坑）。 */
- (void)sdSeekToTime:(double)t {
    AVPlayer *pl = gPlayer;
    if (!pl || !pl.currentItem) pl = SDFindPlayer();
    self.follow = YES;
    [self sdShowPos:[self sdPosAtTime:t]];
    if (!pl) {
        self.scrubbing = NO;
        self.seekTarget = -1.0;
        _tLab.text = SDTimeStr(t);
        return;
    }
    self.scrubbing = YES;
    self.seekTarget = t;
    self.scrubUntil = CACurrentMediaTime() + 2.5;
    _tLab.text = SDTimeStr(t);
    __weak SDReaderViewController *ws = self;
    /* 网络流上用零容差 seek 会强制从精确字节位置重新下载，慢到卡住；
       给 0.25s 容差，落到附近就够准，文稿是按句对齐的。 */
    [pl seekToTime:CMTimeMakeWithSeconds(t, 600)
   toleranceBefore:CMTimeMake(1, 4)
    toleranceAfter:CMTimeMake(1, 4)
  completionHandler:^(BOOL finished) {
        dispatch_async(dispatch_get_main_queue(), ^{ [ws sdUnlockIfExpired]; });
    }];
    /* 回调万一不来，2.5s 后由 sdUnlockIfExpired 的期限兜底，不会再卡死 */
}

- (void)sdTogglePlay {
    AVPlayer *pl = gPlayer;
    if (!pl || !pl.currentItem) pl = SDFindPlayer();
    if (!pl) return;
    BOOL wasPlaying = (pl.rate > 0.01f);

    /* 先按 App 自己的播放/暂停按钮：App 内部状态（图标、下一集判断）才会跟着变。
       直接 pause() 只停音频，回到播放页按钮还是「播放中」的图标 —— 用户看到的不同步就是这个。
       按不到（比如被我们的整屏页挡住、找不到控件）再退回直接控播放器。 */
    UIWindow *w = SDAppWindow();
    UIView *btn = w ? SDFindAppPlayControl(w, self.view, 0) : nil;
    if (btn && SDActivateControl(btn)) {
        __weak SDReaderViewController *ws = self;
        AVPlayer *target = pl;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            BOOL nowPlaying = (target.rate > 0.01f);
            if (nowPlaying != wasPlaying) { [ws sdSyncPlayIcon]; return; }
            /* 按了但状态没动：说明点到的不是那个按钮，退回直接控制，保证能停/能播 */
            if (wasPlaying) [target pause]; else [target play];
        });
        return;
    }
    if (wasPlaying) [pl pause]; else [pl play];
}

/* 按钮图标跟着真实播放状态走（App 那边有时会晚一拍） */
- (void)sdSyncPlayIcon {
    [self sdTick];
}

#pragma mark - table

/* 量一行的真实高度并缓存：长句按词换行后可能三四行，绝不能截断成「…」。
   用 semibold（当前句的字重）量，保证普通行与高亮行高度一致 —— 高亮/取消高亮时
   行高不会跳变，滚动也就不会出现残影。 */
- (CGFloat)sdHeightForRow:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)self.lines.count) return 44.0;
    NSNumber *hit = self.heights[@(row)];
    if (hit) return (CGFloat)hit.doubleValue;
    NSString *txt = SDStr([self.lines[(NSUInteger)row] objectForKey:@"x"]);
    /* 布局还没跑完时 table 宽度是 0，此时量出来的行高全是错的，绝不能写进缓存
       （否则整页都会按 60pt 宽换行）。宽度没就绪就只给个临时值。 */
    CGFloat vw = _table.bounds.size.width - 36.0;
    BOOL measurable = (vw >= 80.0);
    CGFloat w = measurable ? vw : 284.0;
    UIFont *f = [UIFont systemFontOfSize:gDocFont weight:UIFontWeightSemibold];
    CGRect r = [txt boundingRectWithSize:CGSizeMake(w, CGFLOAT_MAX)
                                 options:(NSStringDrawingUsesLineFragmentOrigin |
                                          NSStringDrawingUsesFontLeading)
                              attributes:@{NSFontAttributeName : f}
                                 context:nil];
    CGFloat h = MAX(44.0, ceil(r.size.height) + 14.0);
    if (measurable) self.heights[@(row)] = @(h);
    return h;
}

- (void)sdDropHeights {
    [self.heights removeAllObjects];
    [self.mids removeAllObjects];
    self.contentH = 0.0;
    self.anchorRow = -1;
}

- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.lines.count;
}

- (CGFloat)tableView:(UITableView *)t heightForRowAtIndexPath:(NSIndexPath *)ip {
    return [self sdHeightForRow:ip.row];
}

- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)ip {
    static NSString *rid = @"sdline";
    SDLineCell *c = [t dequeueReusableCellWithIdentifier:rid];
    if (!c) c = [[SDLineCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:rid];
    if (ip.row >= (NSInteger)self.lines.count) return c;
    NSDictionary *ln = self.lines[ip.row];
    BOOL isCur = (ip.row == self.cur);
    c.lab.text = SDStr(ln[@"x"]);
    c.lab.font = [UIFont systemFontOfSize:gDocFont
                                  weight:(isCur ? UIFontWeightSemibold : UIFontWeightRegular)];
    /* 当前句用柔和的淡蓝（#8CC0FF 一档），比原来的橙红柔和、久看不刺眼；
       浅色氛围页改用深蓝，白字在米色背景上根本看不清。 */
    c.lab.textColor = isCur ? (gDocOnLight ? [UIColor colorWithRed:0.10 green:0.35 blue:0.72 alpha:1.0]
                                           : [UIColor colorWithRed:0.55 green:0.78 blue:1.0 alpha:1.0])
                            : SDInk(0.72);
    c.contentView.backgroundColor = UIColor.clearColor;
    return c;
}

- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.row >= (NSInteger)self.lines.count) return;
    NSDictionary *ln = self.lines[ip.row];
    /* 点句跳转也走统一入口：先摆文稿、等 seek 生效再放开跟随 */
    [self sdSeekToTime:SDNum(ln[@"t"]) / 1000.0];
}

- (void)scrollViewWillBeginDragging:(UIScrollView *)sv {
    self.follow = NO;
}
@end

/* ---------------- 打开文稿页 ---------------- */

/* 找 App 自己的播放/暂停控件。SwiftUI 的图标按钮一般带无障碍标签，
   文稿页要「暂停」时优先去按它 —— App 内部状态（图标、下一集判断）才会跟着变；
   直接调 AVPlayer pause() 只会停音频，App 的按钮不知道，回到播放页就还是「暂停中」的图标。 */
static UIView *SDFindAppPlayControl(UIView *root, UIView *skip, int depth) {
    if (!root || root == skip || depth > 24) return nil;
    NSString *lbl = [root accessibilityLabel] ?: @"";
    NSString *val = [root accessibilityValue] ?: @"";
    NSString *idf = [root accessibilityIdentifier] ?: @"";
    NSString *all = [[NSString stringWithFormat:@"%@|%@|%@", lbl, val, idf] lowercaseString];
    NSArray *keys = @[ @"播放", @"暂停", @"继续", @"play", @"pause", @"resume" ];
    for (NSString *k in keys) {
        if ([all rangeOfString:k].location != NSNotFound) {
            if (CGRectGetWidth(root.bounds) > 1.0 && CGRectGetHeight(root.bounds) > 1.0) return root;
            break;
        }
    }
    for (UIView *v in root.subviews) {
        UIView *r = SDFindAppPlayControl(v, skip, depth + 1);
        if (r) return r;
    }
    return nil;
}

static BOOL SDActivateControl(UIView *v) {
    if (!v) return NO;
    if ([v isKindOfClass:UIControl.class]) {
        [(UIControl *)v sendActionsForControlEvents:UIControlEventTouchUpInside];
        return YES;
    }
    UIView *cur = v;
    for (int i = 0; i < 5 && cur; i++) {
        if ([cur respondsToSelector:@selector(accessibilityActivate)] && [cur accessibilityActivate]) return YES;
        cur = cur.superview;
    }
    return NO;
}

static void SDOpenDocPage(void) {
    if (gReaderVC) return;
    UIViewController *top = SDTopViewController();
    if (!top) return;
    SDReaderViewController *r = [[SDReaderViewController alloc] initWithNibName:nil bundle:nil];
    /* OverFullScreen：App 自己的界面留在视图层级里（视觉上一样是整屏覆盖），
       这样文稿页才能去按 App 的播放/暂停按钮，让两边状态同步。 */
    r.modalPresentationStyle = UIModalPresentationOverFullScreen;
    r.modalTransitionStyle = UIModalTransitionStyleCoverVertical;
    gReaderVC = r;
    [top presentViewController:r animated:YES completion:nil];
}

/* ======================================================================
 *  播放页「封面 / AI文稿」胶囊 + 就地文稿
 * ----------------------------------------------------------------------
 * 老方案是「窗口上挂一个能拖的小圆按钮，点开一个盖住整页的模态页」，
 * 视觉上永远像外挂。这一版把入口放回 App 自己的播放页：
 *   · 顶栏正中一枚「封面 / AI文稿」胶囊（盖住那里的来源名，别处一概不动）；
 *   · 选「AI文稿」时，就在封面 + 标题这块区域里就地铺开整集文稿，下面的
 *     进度条、上/下一集、加入书架、倍速、定时 全是 App 自己的控件，照常能按；
 *   · 长按胶囊 = 进全屏跟读页（原模态页，带字号和独立进度条）。
 * 位置不写死：每次刷新都在视图树里找播放页独有的无障碍标签（加入书架 /
 * 第 N/M 集·目录），拿它的上沿当文稿区下边界；顶栏底边从 safeTop+44 起算，
 * 再用书签 / 目录图标的下沿修正。找不到就什么都不画 —— 绝不硬贴到别的页。
 * ====================================================================== */

typedef struct {
    BOOL ok;
    __unsafe_unretained UIView *host;
    CGRect panel;
    CGRect pill;
} SDGeom;

static UIView *gTabPill = nil;
static UILabel *gTabLblCover = nil;
static UILabel *gTabLblDoc = nil;
static UIView *gTabSel = nil;
static __unsafe_unretained UIView *gTabHost = nil;

static UIView *gDocBox = nil;
static UIImageView *gDocBackdrop = nil;
static UIView *gDocWash = nil;
static UIButton *gDocJumpBtn = nil;
static SDReaderViewController *gDocInline = nil;
static BOOL gInlineUp = NO;

static BOOL gTabOn = NO;
static BOOL gTabAvail = NO;
static BOOL gStyleDirty = YES;
static SDGeom gGeom;
static double gGeomAt = 0;
static double gShotAt = 0;
static NSString *gShotCid = nil;
static UIImage *gPageShot = nil;
static UIColor *gPillFill = nil;
static BOOL gPillOnLight = NO;      /* 胶囊底色深浅，独立于文稿明暗：两处取色区域不同，不能共用一套字色 */
static UIColor *gPanelFill = nil;   /* 文稿底衬：面板那一块的平均色（纯色，不带图案） */
static UIColor *gCtrlFill = nil;    /* 控件区（进度条以下）的底色：文稿底衬向下过渡到它 */
static CAGradientLayer *gDocGrad = nil;   /* 文稿底衬渐变（顶栏色 → 面板色 → 控件区色） */
static CGRect gDocLastFrame = {0, 0, 0, 0};
static CAGradientLayer *gDocFade = nil;   /* 文稿上下渐隐（首末句不再被面板边缘切成半行） */

static void SDDocSetTab(BOOL on);
static void SDTabTick(void);
static void SDShowDump(void);

/* ---------------- 页面底色 ---------------- */

/* 播放页的背景是「封面氛围色」，每个源、每本书都不一样，写死黑或白都会错。
   所以每次进播放页抓一张 12px 宽的全页缩略图：它既当文稿区的背景（拉大后
   就是那层柔和渐变），也用来判断「该配深色字还是浅色字」。 */
static UIImage *SDTinyShot(UIView *v) {
    CGSize bs = v.bounds.size;
    if (bs.width < 120.0 || bs.height < 240.0) return nil;
    CGFloat scale = 12.0 / bs.width;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *ren =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(12.0, MAX(24.0, round(bs.height * scale)))
                                               format:fmt];
    return [ren imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        CGContextScaleCTM(c, scale, scale);
        [v drawViewHierarchyInRect:v.bounds afterScreenUpdates:NO];
    }];
}

/* 缩略图里纵向 [y0,y1] 这一段（0~1）的平均色 */
static UIColor *SDShotColor(UIImage *img, CGFloat y0, CGFloat y1) {
    CGImageRef cg = img.CGImage;
    if (!cg) return nil;
    CGFloat w = (CGFloat)CGImageGetWidth(cg), h = (CGFloat)CGImageGetHeight(cg);
    if (w < 1.0 || h < 1.0) return nil;
    CGRect cr = CGRectMake(0, y0 * h, w, MAX(1.0, (y1 - y0) * h));
    CGImageRef sub = CGImageCreateWithImageInRect(cg, cr);
    if (!sub) return nil;
    unsigned char px[16 * 4] = {0};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef c = CGBitmapContextCreate(px, 4, 4, 8, 16, cs,
                                           kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (c) {
        CGContextDrawImage(c, CGRectMake(0, 0, 4, 4), sub);
        CGContextRelease(c);
    }
    CGColorSpaceRelease(cs);
    CGImageRelease(sub);
    CGFloat r = 0, g = 0, b = 0;
    for (int i = 0; i < 16; i++) {
        r += px[i * 4];
        g += px[i * 4 + 1];
        b += px[i * 4 + 2];
    }
    return [UIColor colorWithRed:r / 16.0 / 255.0
                           green:g / 16.0 / 255.0
                            blue:b / 16.0 / 255.0
                           alpha:1.0];
}

static CGFloat SDLuma(UIColor *c) {
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (!c || ![c getRed:&r green:&g blue:&b alpha:&a]) return 0.5;
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

/* 自检里打印取样色用 */
static NSString *SDHex(UIColor *c) {
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (!c || ![c getRed:&r green:&g blue:&b alpha:&a]) return @"-";
    return [NSString stringWithFormat:@"%02X%02X%02X",
            (int)lround(r * 255.0), (int)lround(g * 255.0), (int)lround(b * 255.0)];
}

/* t=0 取 a，t=1 取 b。用来算「洗色」后的等效色，不能直接叠半透明层 ——
   渐变图层里必须是实色，否则过渡段会透出底下的封面。 */
static UIColor *SDMixColor(UIColor *a, UIColor *b, CGFloat t) {
    CGFloat r1 = 0, g1 = 0, b1 = 0, a1 = 1, r2 = 0, g2 = 0, b2 = 0, a2 = 1;
    if (!a) return b;
    if (!b) return a;
    [a getRed:&r1 green:&g1 blue:&b1 alpha:&a1];
    [b getRed:&r2 green:&g2 blue:&b2 alpha:&a2];
    if (t < 0.0) t = 0.0;
    if (t > 1.0) t = 1.0;
    return [UIColor colorWithRed:r1 + (r2 - r1) * t
                           green:g1 + (g2 - g1) * t
                            blue:b1 + (b2 - b1) * t
                           alpha:1.0];
}

/* ---------------- 无障碍元素收集 ---------------- */

/* SwiftUI 的界面没有可用的 UIView 结构，唯一稳定的抓手是无障碍标签。
   播放页上「加入书架」「第 42 / 226 集 · 目录」这些串是它独有的，拿它们的
   坐标就能反推出文稿区该占哪一块。

   注意：这些文本**不在 subviews 里**。SwiftUI 把文本/按钮摊在容器的
   accessibilityElements（UIAccessibilityElement）上，只翻视图树会一个都看不到
   —— 上一版就是这样拿到 host=(null) 的。所以两条通道一起走：
   视图树（带 label 的 UIView）+ 无障碍容器（真正的文本元素）。
   坐标统一换到 window 坐标（屏幕点），由调用方再转成 host 坐标。 */
static void SDGatherNode(id node, NSMutableArray *out, NSInteger *budget) {
    if (!node || *budget <= 0) return;
    *budget -= 1;

    if ([node isKindOfClass:[UIAccessibilityElement class]]) {
        UIAccessibilityElement *el = (UIAccessibilityElement *)node;
        NSString *lab = el.accessibilityLabel;
        if (lab.length == 0) lab = el.accessibilityIdentifier;
        CGRect f = el.accessibilityFrame;   /* 屏幕坐标 */
        if (lab.length > 0 && f.size.width >= 6.0 && f.size.height >= 6.0) {
            [out addObject:@{ @"l" : lab,
                              @"r" : [NSValue valueWithCGRect:f],
                              @"c" : NSStringFromClass(el.class),
                              @"a" : @YES }];
        }
        NSInteger n = 0;
        if ([el respondsToSelector:@selector(accessibilityElementCount)])
            n = el.accessibilityElementCount;
        if (n > 0 && n < 4096) {
            for (NSInteger i = 0; i < n; i++)
                SDGatherNode([el accessibilityElementAtIndex:i], out, budget);
        }
        return;
    }

    if (![node isKindOfClass:[UIView class]]) return;
    UIView *v = (UIView *)node;
    if (v.hidden || v.alpha < 0.02) return;

    NSString *lab = v.accessibilityLabel;
    if (lab.length == 0) lab = v.accessibilityIdentifier;
    if (lab.length > 0 && v.bounds.size.width >= 6.0 && v.bounds.size.height >= 6.0) {
        [out addObject:@{ @"v" : v, @"l" : lab,
                          @"r" : [NSValue valueWithCGRect:[v convertRect:v.bounds toView:nil]],
                          @"c" : NSStringFromClass(v.class) }];
    }

    NSInteger n = 0;
    if ([v respondsToSelector:@selector(accessibilityElementCount)])
        n = v.accessibilityElementCount;
    if (n > 0 && n < 4096) {
        for (NSInteger i = 0; i < n; i++)
            SDGatherNode([v accessibilityElementAtIndex:i], out, budget);
    }
    NSArray *subs = v.subviews;
    for (NSInteger i = (NSInteger)subs.count - 1; i >= 0; i--)
        SDGatherNode(subs[(NSUInteger)i], out, budget);
}

static NSArray *SDGather(UIView *root) {
    NSMutableArray *out = [NSMutableArray array];
    if (!root) return out;
    NSInteger budget = 8000;
    SDGatherNode(root, out, &budget);
    return out;
}

static BOOL SDHas(NSString *lab, NSString *key) {
    return [lab rangeOfString:key].location != NSNotFound;
}

/* ---------------- 找播放页 + 算几何 ---------------- */

/* 进度条是播放页最稳的地标：SwiftUI 把它落成真的 UISlider（实测
   (4,481,312,34)），紧贴它上方那一行就是「第 N / M 集 · 加入书架」，
   再往上才是封面。这些文字是宿主自绘的，视图树里没有对应 UIView，
   无障碍树在 iOS 27 上又是空的（dump 实测 0 条），所以只能按结构找。 */
static BOOL SDFindSeekRow(UIView *host, CGRect *sliderRect, CGFloat *rowTop) {
    if (!host) return NO;
    UIWindow *win = host.window;
    CGFloat hostW = host.bounds.size.width;
    if (hostW < 200.0) return NO;

    UISlider *best = nil;
    CGRect bestR = CGRectZero;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:host];
    NSInteger budget = 6000;
    while (stack.count > 0 && budget-- > 0) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if (!v || v.hidden || v.alpha < 0.02) continue;
        if ([v isKindOfClass:[UISlider class]]) {
            CGRect wr = [v convertRect:v.bounds toView:nil];
            CGRect r = win ? [host convertRect:wr fromView:win] : wr;
            if (r.size.width >= hostW * 0.5 && r.size.height > 4.0 && r.size.height <= 80.0) {
                /* 页面里可能有多个（音量 / 倍速），取最靠下的那条 */
                if (!best || r.origin.y > bestR.origin.y) {
                    best = (UISlider *)v;
                    bestR = r;
                }
            }
        }
        NSArray *subs = v.subviews;
        for (NSInteger i = (NSInteger)subs.count - 1; i >= 0; i--)
            [stack addObject:subs[(NSUInteger)i]];
    }
    if (!best) return NO;
    *sliderRect = bestR;

    /* 紧贴进度条上方、横向占大半屏、高度像「一行」的那一层。
       这个窗口尺寸会变（实测 320x693 → 320x664），行与进度条的间距也随之变，
       所以取「最靠下的那个候选」，宁可取窄一点，也不能压到那一行。 */
    CGFloat row = -1.0;
    stack = [NSMutableArray arrayWithObject:host];
    budget = 6000;
    while (stack.count > 0 && budget-- > 0) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if (!v || v.hidden || v.alpha < 0.02) continue;
        CGRect wr = [v convertRect:v.bounds toView:nil];
        CGRect r = win ? [host convertRect:wr fromView:win] : wr;
        CGFloat near = bestR.origin.y - CGRectGetMaxY(r);
        if (r.size.width >= hostW * 0.55 && r.size.height >= 16.0 && r.size.height <= 64.0 &&
            near > -12.0 && near < 70.0) {
            if (row < 0.0 || r.origin.y > row) row = r.origin.y;
        }
        NSArray *subs = v.subviews;
        for (NSInteger i = (NSInteger)subs.count - 1; i >= 0; i--)
            [stack addObject:subs[(NSUInteger)i]];
    }
    if (row < 0.0) row = bestR.origin.y - 44.0;   /* 兜底：行高 + 间距 ≈ 44pt */
    *rowTop = row;
    return YES;
}

static SDGeom SDComputeGeom(void) {
    SDGeom g;
    memset(&g, 0, sizeof(g));
    UIWindow *w = SDAppWindow();
    if (!w) return g;
    UIView *rootView = w.rootViewController.view;
    if (!rootView || rootView.window != w) return g;

    /* ---- 一、按结构算：进度条 + 它上面那一行（这台机器的实际路径） ---- */
    CGRect srect = CGRectZero;
    CGFloat rowTop = -1.0;
    if (SDFindSeekRow(rootView, &srect, &rowTop)) {
        CGFloat RW = rootView.bounds.size.width, RH = rootView.bounds.size.height;
        CGFloat safeTop = rootView.safeAreaInsets.top;
        CGFloat top = safeTop + 38.0;      /* 胶囊 = safeTop+6，高 32 → 下沿 safeTop+38，正好贴住 */
        /* 底边直接切到进度条上方 8pt：参考稿里 AI文稿 页就是「胶囊 → 整屏文稿 →
           进度条」，中间那行「第 N/M 集 · 加入书架 · 目录」本来就该被文稿顶掉。
           之前想保住它，结果只能半盖 —— 文字压在控件上，比盖掉难看得多。
           进度条是唯一稳定地标（UISlider 实测 481），这样也不受页面滚动影响。 */
        CGFloat bottom = srect.origin.y - 8.0;
        if (RW >= 200.0 && RH >= 400.0 && bottom - top >= 140.0) {
            /* 胶囊放在「收起」和右侧三个图标之间的空档里。
               这两侧的宽度拿不到标签就只能按比例取，左右各留足余量。 */
            CGFloat gapL = RW * 0.21, gapR = RW * 0.75;
            CGFloat pillW = MIN(164.0, MAX(120.0, gapR - gapL - 8.0));
            CGFloat cx = (gapL + gapR) / 2.0;
            g.ok = YES;
            g.host = rootView;
            /* 取整：底边原本是 480.67-8=472.67 这种带小数的值，面板与表格每秒
               按小数重排就是「抖」的残余来源，整数化后彻底稳定。 */
            CGFloat ph = round(bottom) - round(top);
            g.panel = CGRectMake(0.0, round(top), round(RW), ph);
            g.pill = CGRectMake(round(MAX(gapL, MIN(gapR - pillW, cx - pillW / 2.0))),
                                round(safeTop + 6.0), pillW, 32.0);
            return g;
        }
    }

    /* ---- 二、退回无障碍标签（现在的 iOS 拿不到，留着以防系统以后放开） ---- */
    /* 从根控制器一路往下，找第一个「视图树里带播放页标签」的控制器 */
    NSMutableArray *chain = [NSMutableArray array];
    UIViewController *vc = w.rootViewController;
    while (vc) {
        [chain addObject:vc];
        vc = vc.presentedViewController;
    }
    NSArray *items = nil;
    UIView *host = nil;
    for (UIViewController *c in [chain reverseObjectEnumerator]) {
        UIView *v = c.view;
        if (!v || v.window != w) continue;
        NSArray *tmp = SDGather(v);
        BOOL hit = NO;
        for (NSDictionary *d in tmp) {
            NSString *l = d[@"l"];
            /* 播放页的独有串。SwiftUI 拼出来的标签可能带空格/斜杠，
               所以只认关键词，不认整句。 */
            if (SDHas(l, @"加入书架") || SDHas(l, @"跳过片头") ||
                SDHas(l, @"书架") || SDHas(l, @"倍速") || SDHas(l, @"定时") ||
                (SDHas(l, @"集") && SDHas(l, @"目录"))) {
                hit = YES;
                break;
            }
        }
        if (hit) {
            host = v;
            items = tmp;
            break;
        }
    }
    if (!host) return g;

    CGRect hb = host.bounds;
    CGFloat W = hb.size.width, H = hb.size.height;
    if (W < 200.0 || H < 400.0) return g;

    CGFloat safeTop = host.safeAreaInsets.top;
    CGFloat barBottom = safeTop + 44.0;   /* iOS 标准导航条高度，宿主顶栏也是这个规格 */
    CGFloat barLeft = 62.0;               /* 左边那颗「收起」占掉的宽度 */
    CGFloat barRight = W - 150.0;         /* 右边三个图标（目录 / 书签 / 章节） */
    CGFloat rowY = -1.0;    /* 文稿区下边界（「加入书架」那一行的上沿） */
    CGFloat faRow = -1.0;   /* 兜底：底部「倍速 / 定时」那一行的上沿 */

    for (NSDictionary *d in items) {
        UIView *v = d[@"v"];
        NSString *l = d[@"l"];
        /* items 里的坐标是 window 坐标（视图通道 convert toView:nil、
           无障碍通道是屏幕坐标），统一折回 host 坐标再比。 */
        CGRect r = [host convertRect:[d[@"r"] CGRectValue] fromView:host.window];
        if (CGRectIsEmpty(r) || r.size.width < 4.0) continue;

        if (SDHas(l, @"加入书架")) {
            rowY = (rowY < 0.0) ? r.origin.y : MIN(rowY, r.origin.y);
        }
        if (rowY < 0.0 && r.origin.y > safeTop + 120.0 && SDHas(l, @"集") && SDHas(l, @"目录")) {
            rowY = r.origin.y;
        }
        if (faRow < 0.0 && r.origin.y > safeTop + 200.0 &&
            (SDHas(l, @"倍速") || SDHas(l, @"定时") || SDHas(l, @"音量"))) {
            faRow = r.origin.y;
        }

        /* 顶栏：只认贴着顶边那一排元素。它们的左右边界决定胶囊能占多宽 ——
           胶囊要盖住正中的来源名，但绝不能压到「收起」和右边三个图标。
           高度落在 34~50 之间的下沿才是顶栏真正的底边；44pt 的整行热区不算。 */
        if (r.origin.y < safeTop + 70.0 && r.size.height > 4.0) {
            if (r.origin.x < W * 0.5) barLeft = MAX(barLeft, CGRectGetMaxX(r) + 6.0);
            else barRight = MIN(barRight, r.origin.x - 6.0);
            CGFloat mb = CGRectGetMaxY(r);
            if (mb > safeTop + 34.0 && mb < safeTop + 50.0 && mb + 6.0 > barBottom)
                barBottom = mb + 6.0;
        }
    }
    if (rowY < 0.0 && faRow > 0.0) rowY = faRow - 56.0;
    if (rowY <= barBottom + 140.0) return g;

    CGFloat panelTop = MAX(safeTop + 30.0, barBottom - 2.0);

    /* 胶囊居中在「收起」和右侧图标之间的空档里，而不是死磕屏幕中线 */
    CGFloat pillW = 164.0;
    CGFloat gapL = barLeft, gapR = barRight;
    if (gapR - gapL < pillW + 8.0) {
        pillW = MAX(120.0, gapR - gapL - 8.0);
        gapL = MAX(8.0, (W - pillW) / 2.0);
        gapR = gapL + pillW;
    }
    CGFloat pillX = (gapL + gapR) / 2.0 - pillW / 2.0;
    pillX = MAX(gapL, MIN(gapR - pillW, pillX));

    g.ok = YES;
    g.host = host;
    g.panel = CGRectMake(0.0, panelTop, W, MAX(120.0, rowY - 10.0 - panelTop));
    g.pill = CGRectMake(pillX, safeTop + 6.0, pillW, 32.0);
    return g;
}

/* ---------------- 胶囊 ---------------- */

@interface SDTabTarget : NSObject
@end

@implementation SDTabTarget
- (void)sdTapCover:(id)s { SDDocSetTab(NO); }
- (void)sdTapDoc:(id)s { SDDocSetTab(YES); }
- (void)sdJumpTap:(id)s {
    if (gDocInline) [gDocInline sdJumpNow];
}
- (void)sdLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) SDOpenDocPage();
}
- (void)sdTripleTap:(UITapGestureRecognizer *)t {
    if (t.state == UIGestureRecognizerStateEnded) SDShowDump();
}
@end

static SDTabTarget *gTabTarget = nil;

static UILabel *SDTabMakeLabel(NSString *text, CGRect frame) {
    UILabel *l = [[UILabel alloc] initWithFrame:frame];
    l.text = text;
    l.textAlignment = NSTextAlignmentCenter;
    l.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular];
    l.userInteractionEnabled = YES;
    l.backgroundColor = UIColor.clearColor;
    return l;
}

static void SDTabBuildPill(void) {
    if (gTabPill) return;
    /* 上次停在「AI文稿」这一页的话，这次进播放页还停在那儿 */
    static BOOL restored = NO;
    if (!restored) {
        restored = YES;
        gTabOn = [NSUserDefaults.standardUserDefaults boolForKey:@"sdDocTabOn"];
    }
    if (!gTabTarget) gTabTarget = [[SDTabTarget alloc] init];

    UIView *p = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 164, 32)];
    p.layer.cornerRadius = 16.0;
    p.layer.cornerCurve = kCACornerCurveContinuous;
    p.layer.borderWidth = 0.5;
    p.clipsToBounds = YES;

    /* 选中格：跟着当前 tab 滑动，比「两个按钮各自反色」更像原生分段控件 */
    gTabSel = [[UIView alloc] initWithFrame:CGRectMake(3, 3, 79, 26)];
    gTabSel.layer.cornerRadius = 13.0;
    gTabSel.layer.cornerCurve = kCACornerCurveContinuous;
    gTabSel.userInteractionEnabled = NO;
    [p addSubview:gTabSel];

    gTabLblCover = SDTabMakeLabel(@"封面", CGRectMake(3, 3, 79, 26));
    gTabLblDoc = SDTabMakeLabel(@"AI文稿", CGRectMake(82, 3, 79, 26));
    [p addSubview:gTabLblCover];
    [p addSubview:gTabLblDoc];

    [gTabLblCover addGestureRecognizer:
        [[UITapGestureRecognizer alloc] initWithTarget:gTabTarget action:@selector(sdTapCover:)]];
    [gTabLblDoc addGestureRecognizer:
        [[UITapGestureRecognizer alloc] initWithTarget:gTabTarget action:@selector(sdTapDoc:)]];

    /* 长按胶囊 = 全屏跟读页；连点三下 = 布局自检（把识别到的元素坐标列出来） */
    UILongPressGestureRecognizer *lp =
        [[UILongPressGestureRecognizer alloc] initWithTarget:gTabTarget action:@selector(sdLongPress:)];
    lp.minimumPressDuration = 0.7;
    [p addGestureRecognizer:lp];
    UITapGestureRecognizer *tt =
        [[UITapGestureRecognizer alloc] initWithTarget:gTabTarget action:@selector(sdTripleTap:)];
    tt.numberOfTapsRequired = 3;
    [p addGestureRecognizer:tt];

    gTabPill = p;
}

static void SDTabUpdatePillStyle(void) {
    if (!gTabPill) return;
    /* 胶囊宽度跟着顶栏空档走（右边有三个图标，不一定能占满 164），
       两格宽度每次按实际宽度重算。 */
    CGFloat w = gTabPill.bounds.size.width;
    if (w < 80.0) w = 164.0;
    CGFloat half = (w - 6.0) / 2.0;
    gTabLblCover.frame = CGRectMake(3.0, 3.0, half, 26.0);
    gTabLblDoc.frame = CGRectMake(3.0 + half, 3.0, half, 26.0);

    gTabPill.backgroundColor = gPillFill ?: [UIColor colorWithWhite:0.10 alpha:1.0];
    /* 胶囊的字/边/选中块按「胶囊自己的底色」决定深浅。之前借用文稿那套 SDInk，
       遇到顶栏和封面亮度相反的书（深顶栏 + 浅封面）就会变成深底深字，直接看不见。 */
    UIColor *ink = gPillOnLight ? [UIColor colorWithWhite:0.06 alpha:1.0]
                                : [UIColor colorWithWhite:1.00 alpha:1.0];
    gTabPill.layer.borderColor = [ink colorWithAlphaComponent:(gPillOnLight ? 0.14 : 0.12)].CGColor;
    gTabSel.backgroundColor = [ink colorWithAlphaComponent:(gTabOn ? 0.18 : 0.14)];
    gTabLblCover.textColor = [ink colorWithAlphaComponent:(gTabOn ? 0.62 : 1.0)];
    gTabLblDoc.textColor = [ink colorWithAlphaComponent:(gTabOn ? 1.0 : 0.62)];
    gTabLblCover.font = [UIFont systemFontOfSize:13.0
                                         weight:(gTabOn ? UIFontWeightRegular : UIFontWeightSemibold)];
    gTabLblDoc.font = [UIFont systemFontOfSize:13.0
                                       weight:(gTabOn ? UIFontWeightSemibold : UIFontWeightRegular)];
    CGRect r = CGRectMake(gTabOn ? 3.0 + half : 3.0, 3.0, half, 26.0);
    if (!CGRectEqualToRect(gTabSel.frame, r)) {
        [UIView animateWithDuration:0.18
                              delay:0.0
                            options:UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
                             gTabSel.frame = r;
                         }
                         completion:nil];
    }
}

/* ---------------- 就地文稿 ---------------- */

static void SDDocBuildBox(void) {
    if (gDocBox) return;
    if (!gTabTarget) gTabTarget = [[SDTabTarget alloc] init];

    UIView *b = [[UIView alloc] initWithFrame:CGRectZero];
    b.clipsToBounds = YES;
    b.backgroundColor = UIColor.clearColor;

    gDocBackdrop = [[UIImageView alloc] initWithFrame:CGRectZero];
    gDocBackdrop.contentMode = UIViewContentModeScaleToFill;
    gDocBackdrop.userInteractionEnabled = NO;
    [b addSubview:gDocBackdrop];

    gDocWash = [[UIView alloc] initWithFrame:CGRectZero];
    gDocWash.userInteractionEnabled = NO;
    gDocWash.backgroundColor = UIColor.clearColor;
    /* 底色不再是一整块纯色：从顶栏色 → 面板色 → 控件区色，一路渐变下来，
       文稿和进度条那一片之间就没有一条硬分界线了。 */
    gDocGrad = [CAGradientLayer layer];
    gDocGrad.startPoint = CGPointMake(0.5, 0.0);
    gDocGrad.endPoint = CGPointMake(0.5, 1.0);
    [gDocWash.layer addSublayer:gDocGrad];
    [b addSubview:gDocWash];

    /* 正文直接复用全屏跟读页那套排字 / 逐帧跟随 / 点句跳转，只是不建它自己的
       顶栏和底部播放条（embedded），滚动和校正逻辑不必再写一遍。 */
    gDocInline = [[SDReaderViewController alloc] initWithNibName:nil bundle:nil];
    gDocInline.embedded = YES;
    [gDocInline loadViewIfNeeded];
    gDocInline.view.frame = b.bounds;
    gDocInline.view.backgroundColor = UIColor.clearColor;
    gDocInline.view.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [b addSubview:gDocInline.view];

    gDocJumpBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [gDocJumpBtn setTitle:@"回到当前" forState:UIControlStateNormal];
    gDocJumpBtn.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
    gDocJumpBtn.layer.cornerRadius = 13.0;
    gDocJumpBtn.clipsToBounds = YES;
    gDocJumpBtn.hidden = YES;
    [gDocJumpBtn addTarget:gTabTarget
                    action:@selector(sdJumpTap:)
          forControlEvents:UIControlEventTouchUpInside];
    [b addSubview:gDocJumpBtn];

    gDocBox = b;
    gDocLastFrame = CGRectZero;
}

/* 把三块取样色拼成一条纵向渐变。纯色块的问题是：文稿区是一种灰、进度条那片是
   另一种灰（常常是纯黑），两者一碰就是一道硬缝，看起来像贴上去的一张纸。
   渐变起于顶栏色（面板顶正好压在顶栏底沿）、中间铺面板色，最后 25% 收到控件区色 ——
   收到头时颜色和下面的 App 底色完全一样，缝就没了。 */
static void SDDocTint(void) {
    if (!gDocGrad) return;
    UIColor *panel = gPanelFill ?: [UIColor colorWithWhite:(gDocOnLight ? 0.97 : 0.07) alpha:1.0];
    /* 原先那层「洗色」的等效结果：浅底提亮、暗底压暗，保证字始终挑得出来 */
    UIColor *base = gDocOnLight ? SDMixColor(panel, UIColor.whiteColor, 0.42)
                                : SDMixColor(panel, UIColor.blackColor, 0.30);
    UIColor *bar  = gPillFill ?: base;
    UIColor *ctrl = gCtrlFill ?: base;
    /* 底部再往控件区那边多收一点，避免缩略图取样带进了滑块/按钮的亮像素 */
    ctrl = gDocOnLight ? SDMixColor(ctrl, UIColor.whiteColor, 0.10)
                       : SDMixColor(ctrl, UIColor.blackColor, 0.12);
    UIColor *mid1 = SDMixColor(base, ctrl, 0.34);
    UIColor *mid2 = SDMixColor(base, ctrl, 0.72);
    gDocGrad.colors = @[ (id)bar.CGColor,
                         (id)base.CGColor,
                         (id)base.CGColor,
                         (id)mid1.CGColor,
                         (id)mid2.CGColor,
                         (id)ctrl.CGColor ];
    gDocGrad.locations = @[ @0.0, @0.055, @0.60, @0.78, @0.91, @1.0 ];
}

static void SDDocLayout(void) {
    if (!gDocBox) return;
    /* 取整：subpixel 差异会让表格每秒重建一次 contentInset，表现出来就是整块字上下抖 */
    CGRect raw = gDocBox.bounds;
    CGRect bs = CGRectMake(0.0, 0.0, round(raw.size.width), round(raw.size.height));
    if (CGRectEqualToRect(bs, gDocLastFrame)) return;
    gDocLastFrame = bs;
    gDocBackdrop.frame = bs;
    gDocWash.frame = bs;
    gDocGrad.frame = bs;
    SDDocTint();
    gDocInline.view.frame = bs;
    /* 只做底部淡出：面板顶被胶囊压着，没有硬边暴露；顶部再淡一次反而让首行发灰。
       底部 6% 的高度刚好让「被切到的那半行」化掉，又不至于把整行吃掉。 */
    if (!gDocFade) {
        CAGradientLayer *g = [CAGradientLayer layer];
        g.colors = @[ (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
                      (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor,
                      (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor,
                      (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor ];
        g.locations = @[ @0.0, @0.0, @0.940, @1.0 ];
        g.startPoint = CGPointMake(0.5, 0.0);
        g.endPoint = CGPointMake(0.5, 1.0);
        gDocFade = g;
    }
    gDocFade.frame = bs;
    if (gDocInline.view.layer.mask != gDocFade) gDocInline.view.layer.mask = gDocFade;
    gDocJumpBtn.frame = CGRectMake((bs.size.width - 96.0) / 2.0, bs.size.height - 52.0, 96.0, 26.0);
    [gDocBox bringSubviewToFront:gDocJumpBtn];
    [gDocInline.view setNeedsLayout];
}

static void SDDocShow(UIView *host, CGRect rect) {
    SDDocBuildBox();
    BOOL fresh = (gDocBox.superview != host);
    if (fresh) {
        [gDocBox removeFromSuperview];
        gDocBox.alpha = 1.0;
        [host addSubview:gDocBox];
    }
    gDocBox.frame = rect;
    /* 底衬用面板区域的平均色（纯色），不再把整页缩略图拉大 ——
       拉大后封面上的图案和亮斑会顶在字后面，而且顶端会多一条亮边。 */
    gDocBackdrop.image = nil;
    gDocBackdrop.backgroundColor =
        gPanelFill ?: [UIColor colorWithWhite:(gDocOnLight ? 0.97 : 0.07) alpha:1.0];
    /* 渐变层铺在底衬之上（底衬只在渐变色解析失败时露出来当兜底） */
    SDDocTint();
    SDDocLayout();
    gDocBox.hidden = NO;

    if (!gInlineUp) {
        gInlineUp = YES;
        [gDocInline viewWillAppear:NO];
        [gDocInline viewDidAppear:NO];
    }
    if (fresh) {
        gDocBox.alpha = 0.0;
        [UIView animateWithDuration:0.16
                         animations:^{
                             gDocBox.alpha = 1.0;
                         }];
    }
    gDocJumpBtn.hidden = gDocInline.follow;
}

static void SDDocHide(void) {
    if (gInlineUp) {
        gInlineUp = NO;
        if (gDocInline.isViewLoaded) {
            [gDocInline viewWillDisappear:NO];
            [gDocInline viewDidDisappear:NO];
        }
    }
    if (gDocBox && gDocBox.superview) [gDocBox removeFromSuperview];
    gDocLastFrame = CGRectZero;
}

static void SDDocSetTab(BOOL on) {
    gTabOn = on;
    [NSUserDefaults.standardUserDefaults setBool:on forKey:@"sdDocTabOn"];
    SDTabUpdatePillStyle();
    if (!on) {
        SDDocHide();
        gStyleDirty = YES;   /* 下次进文稿重新抓一次氛围图 */
    }
    SDTabTick();
}

/* ---------------- 每次刷新 ---------------- */

static void SDTabTick(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ SDTabTick(); });
        return;
    }
    if (!gTabAvail || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        if (gTabPill && !gTabPill.hidden) gTabPill.hidden = YES;
        SDDocHide();
        return;
    }

    double now = CACurrentMediaTime();
    /* 视图树 + 无障碍标签的遍历不便宜，0.6 秒一次足够（换页/换集的滞后最多半秒），
       但文稿的滚动完全不受影响 —— 那是 CADisplayLink 在跑。 */
    if (now - gGeomAt > 1.0) {
        gGeomAt = now;
        SDGeom ng = SDComputeGeom();
        /* 迟滞：窗口尺寸、页面滚动会让探测结果每轮差零点几个点，
           直接套用就会让文稿面板和表格每秒抖一下（「不断跳动」的主因）。
           小于 1.5pt 的差异一律沿用上一轮的值。 */
        if (ng.ok && gGeom.ok && ng.host == gGeom.host &&
            fabs(ng.panel.origin.y - gGeom.panel.origin.y) < 1.5 &&
            fabs(ng.panel.size.height - gGeom.panel.size.height) < 1.5 &&
            fabs(ng.pill.origin.x - gGeom.pill.origin.x) < 1.5) {
            ng.panel = gGeom.panel;
            ng.pill = gGeom.pill;
        }
        gGeom = ng;
    }
    if (!gGeom.ok || !gGeom.host) {
        if (gTabPill && !gTabPill.hidden) gTabPill.hidden = YES;
        SDDocHide();
        return;
    }

    UIView *host = gGeom.host;
    BOOL docUp = (gDocBox.superview != nil);

    /* 氛围图：换了集 / 换了书 / 刚从文稿退回封面才重抓（一次几毫秒）。
       文稿开着的时候绝不抓 —— 否则抓到的就是文稿自己。 */
    BOOL needShot = (gPageShot == nil) || gStyleDirty ||
                    ![gShotCid isEqualToString:(gScriptCid ?: @"")] ||
                    (!docUp && now - gShotAt > 4.0);
    if (needShot && !docUp) {
        UIImage *shot = SDTinyShot(host);
        if (shot) {
            gPageShot = shot;
            gPillFill = SDShotColor(shot, 0.0, 0.09);
            gPillOnLight = (SDLuma(gPillFill) > 0.55);
            gDocOnLight = (SDLuma(SDShotColor(shot, 0.20, 0.45)) > 0.58);
            /* 文稿底衬取「面板这一块」的平均色：纯色、没有封面图案和亮斑，
               和 App 自己的底色同一个色系，盖上去才像页面本来就这样。 */
            CGFloat fy0 = 0.10, fy1 = 0.70;
            CGFloat fh = host.bounds.size.height;
            if (gGeom.ok && fh > 1.0) {
                fy0 = MAX(0.0, gGeom.panel.origin.y / fh);
                fy1 = MIN(1.0, CGRectGetMaxY(gGeom.panel) / fh);
            }
            gPanelFill = SDShotColor(shot, fy0, MAX(fy0 + 0.05, fy1));
            /* 控件区底色取最下面那一条：那里只有背景、没有滑块和按钮的亮像素。
               文稿底衬最后要收成这个颜色，跟进度条那片接上才没有缝。 */
            CGFloat cy0 = MIN(0.982, MAX(fy1 + 0.02, 0.93));
            gCtrlFill = SDShotColor(shot, cy0, MIN(1.0, cy0 + 0.055)) ?: gPanelFill;
            gShotAt = now;
            gShotCid = gScriptCid;
            gStyleDirty = NO;
        }
    }

    SDTabBuildPill();
    if (gTabPill.superview != host) {
        [gTabPill removeFromSuperview];
        [host addSubview:gTabPill];
        SDTabUpdatePillStyle();
    }
    if (!CGRectEqualToRect(gTabPill.frame, gGeom.pill)) {
        gTabPill.frame = gGeom.pill;
        SDTabUpdatePillStyle();
    }
    if (gTabPill.hidden) gTabPill.hidden = NO;
    [host bringSubviewToFront:gTabPill];

    if (gTabOn) {
        SDDocShow(host, gGeom.panel);
        [host bringSubviewToFront:gTabPill];
        gTabHost = host;
    } else if (docUp) {
        SDDocHide();
    }
}

static void SDTabSetAvail(BOOL on) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ SDTabSetAvail(on); });
        return;
    }
    gTabAvail = on;

    /* 兜底入口：万一几何没算出来（胶囊不出现），还能用「双指连点三下」
       把布局自检叫出来 —— 不然在真机上就完全瞎了。 */
    static BOOL gestureDone = NO;
    if (on && !gestureDone) {
        UIWindow *w = SDAppWindow();
        if (w) {
            gestureDone = YES;
            if (!gTabTarget) gTabTarget = [[SDTabTarget alloc] init];
            UITapGestureRecognizer *t =
                [[UITapGestureRecognizer alloc] initWithTarget:gTabTarget
                                                        action:@selector(sdTripleTap:)];
            t.numberOfTapsRequired = 3;
            t.numberOfTouchesRequired = 2;
            [w addGestureRecognizer:t];
        }
    }
    SDTabTick();
}

/* ---------------- 布局自检（连点胶囊三下） ---------------- */

@interface SDDumpViewController : UIViewController
@property (nonatomic, copy) NSString *text;
@end

@implementation SDDumpViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.08 alpha:1.0];

    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectZero];
    tv.editable = NO;
    tv.backgroundColor = UIColor.clearColor;
    tv.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    tv.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
    tv.text = self.text;
    tv.tag = 201;
    [self.view addSubview:tv];

    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:@"复制" forState:UIControlStateNormal];
    b.tag = 202;
    [b addTarget:self action:@selector(sdCopy) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:b];

    UIButton *x = [UIButton buttonWithType:UIButtonTypeSystem];
    [x setTitle:@"关闭" forState:UIControlStateNormal];
    x.tag = 203;
    [x addTarget:self action:@selector(sdClose) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:x];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGSize s = self.view.bounds.size;
    CGFloat top = self.view.safeAreaInsets.top;
    UITextView *tv = (UITextView *)[self.view viewWithTag:201];
    tv.frame = CGRectMake(8, top + 44, s.width - 16, s.height - top - 44 - 60);
    [(UIButton *)[self.view viewWithTag:202] setFrame:CGRectMake(8, top, 80, 40)];
    [(UIButton *)[self.view viewWithTag:203] setFrame:CGRectMake(s.width - 88, top, 80, 40)];
}

- (void)sdCopy {
    UIPasteboard.generalPasteboard.string = self.text;
}
- (void)sdClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

static NSString *SDShortCls(NSString *c) {
    if (c.length <= 44) return c;
    return [NSString stringWithFormat:@"%@…%@", [c substringToIndex:24],
                                      [c substringFromIndex:c.length - 16]];
}

/* 视图类名清单：SwiftUI 的布局全是 _TtGC… 之类的巨长类名，但尺寸和坐标
   是唯一不会骗人的东西。dump 出来能直接看出顶栏、封面、进度条各在哪。 */
static void SDCollectViews(UIView *v, NSMutableArray *out, NSInteger *budget) {
    if (!v || *budget <= 0) return;
    *budget -= 1;
    if (v.hidden || v.alpha < 0.02) return;
    CGRect wr = [v convertRect:v.bounds toView:nil];
    if (wr.size.width >= 60.0 && wr.size.height >= 12.0) {
        [out addObject:@{ @"c" : SDShortCls(NSStringFromClass(v.class)),
                          @"r" : [NSValue valueWithCGRect:wr],
                          @"l" : (v.accessibilityLabel ?: @"") }];
    }
    for (UIView *s in v.subviews) SDCollectViews(s, out, budget);
}

/* 顶栏里的可交互控件（输入框、按钮）。胶囊就压在这一带，
   如果顶栏中部是能点的控件，胶囊会把它盖掉 —— 这份清单用来判断要不要让位。 */
static void SDCollectTopCtrls(UIView *v, CGFloat topY, NSMutableArray *out, NSInteger *budget) {
    if (!v || *budget <= 0 || v.hidden || v.alpha < 0.02) return;
    *budget -= 1;
    if ([v isKindOfClass:[UIControl class]]) {
        CGRect wr = [v convertRect:v.bounds toView:nil];
        if (wr.size.width >= 12.0 && wr.size.height >= 8.0 && wr.origin.y < topY)
            [out addObject:@{ @"c" : SDShortCls(NSStringFromClass(v.class)),
                              @"r" : [NSValue valueWithCGRect:wr] }];
    }
    for (UIView *c in v.subviews) SDCollectTopCtrls(c, topY, out, budget);
}

static void SDShowDump(void) {
    UIViewController *top = SDTopViewController();
    if (!top) return;
    NSMutableString *s = [NSMutableString string];
    UIWindow *w = SDAppWindow();
    SDGeom g = SDComputeGeom();

    UIDevice *dev = UIDevice.currentDevice;
    [s appendFormat:@"dev=%@ ios=%@ idiom=%ld native=%.0fx%.0f scale=%.2f\n",
                   dev.model, dev.systemVersion, (long)dev.userInterfaceIdiom,
                   UIScreen.mainScreen.nativeBounds.size.width,
                   UIScreen.mainScreen.nativeBounds.size.height,
                   UIScreen.mainScreen.scale];
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *x in ((UIWindowScene *)sc).windows) {
            [s appendFormat:@"  win %@ lvl=%.0f %.0fx%.0f hid=%d key=%d\n",
                           SDShortCls(NSStringFromClass(x.class)), x.windowLevel,
                           x.bounds.size.width, x.bounds.size.height,
                           (int)x.hidden, (int)x.isKeyWindow];
        }
    }
    [s appendFormat:@"win=%@ %.0fx%.0f safe=%.0f\n", NSStringFromClass(w.class),
                   w.bounds.size.width, w.bounds.size.height, w.safeAreaInsets.top];
    [s appendFormat:@"geom ok=%d host=%@\npanel=%@\npill=%@\n",
                   (int)g.ok, g.host ? SDShortCls(NSStringFromClass(g.host.class)) : @"(null)",
                   NSStringFromCGRect(g.panel), NSStringFromCGRect(g.pill)];
    [s appendFormat:@"lines=%lu cid=%@ ep=%@ light=%d pillLight=%d font=%.1f\n",
                   (unsigned long)gLines.count, gScriptCid ?: @"", gScriptEp ?: @"",
                   (int)gDocOnLight, (int)gPillOnLight, gDocFont];
    [s appendFormat:@"aud fixes=%d why=%@\n", gAudFixes, gAudWhy ?: @"-"];
    [s appendFormat:@"fill bar=%@ panel=%@ ctrl=%@ grad=%lu\n",
                   SDHex(gPillFill), SDHex(gPanelFill), SDHex(gCtrlFill),
                   (unsigned long)gDocGrad.colors.count];
    CGRect srect = CGRectZero;
    CGFloat rowTop = -1.0;
    UIView *rv = w.rootViewController.view;
    if (rv && SDFindSeekRow(rv, &srect, &rowTop))
        [s appendFormat:@"seek=%@ rowTop=%.0f\n", NSStringFromCGRect(srect), rowTop];
    else
        [s appendString:@"seek=(none)\n"];
    UIViewController *vc = w.rootViewController;
    while (vc) {
        [s appendFormat:@"vc: %@\n", SDShortCls(NSStringFromClass(vc.class))];
        vc = vc.presentedViewController;
    }

    /* 找不到 host 时也要 dump：把根视图的无障碍元素和视图清单都摊开，
       这样一次截图就能看清 App 到底暴露了哪些标签、都落在哪。 */
    UIView *root = g.host ?: w.rootViewController.view;

    /* 顶栏可交互控件 —— 胶囊（window 坐标）压到谁就在哪一行标 hit=1 */
    CGRect pillW0 = CGRectZero;
    if (g.ok && g.host) pillW0 = [g.host convertRect:g.pill toView:nil];
    NSMutableArray *ctrls = [NSMutableArray array];
    NSInteger cb = 5000;
    SDCollectTopCtrls(root, w.safeAreaInsets.top + 50.0, ctrls, &cb);
    [s appendFormat:@"---- topctrl (%lu) ----\n", (unsigned long)ctrls.count];
    for (NSDictionary *d in ctrls) {
        CGRect r = [d[@"r"] CGRectValue];
        BOOL hit = !CGRectIsEmpty(pillW0) && CGRectIntersectsRect(r, pillW0);
        [s appendFormat:@"%@ (%.0f,%.0f,%.0f,%.0f)%@\n", d[@"c"],
                       r.origin.x, r.origin.y, r.size.width, r.size.height,
                       hit ? @"  <-- pill" : @""];
    }

    NSArray *els = SDGather(root);
    NSMutableArray *rows = [NSMutableArray array];
    for (NSDictionary *d in els) {
        NSString *l = d[@"l"];
        if (l.length == 0) continue;
        if (l.length > 36) l = [[l substringToIndex:36] stringByAppendingString:@"…"];
        [rows addObject:@{ @"s" : [NSString stringWithFormat:@"%@ %@",
                                    d[@"a"] ? @"[a11y]" : @"[view]", l],
                           @"r" : d[@"r"] }];
    }
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        CGRect ra = [a[@"r"] CGRectValue], rb = [b[@"r"] CGRectValue];
        if (fabs(ra.origin.y - rb.origin.y) > 4.0)
            return ra.origin.y < rb.origin.y ? NSOrderedAscending : NSOrderedDescending;
        return ra.origin.x < rb.origin.x ? NSOrderedAscending : NSOrderedDescending;
    }];
    [s appendFormat:@"---- a11y (%lu, %@) ----\n", (unsigned long)rows.count,
                   g.host ? @"host" : @"root"];
    NSInteger shown = 0;
    for (NSDictionary *d in rows) {
        if (shown++ >= 160) { [s appendString:@"…(略)\n"]; break; }
        CGRect r = [d[@"r"] CGRectValue];
        [s appendFormat:@"(%.0f,%.0f,%.0f,%.0f) %@\n", r.origin.x, r.origin.y,
                       r.size.width, r.size.height, d[@"s"]];
    }

    NSMutableArray *vs = [NSMutableArray array];
    NSInteger vb = 6000;
    SDCollectViews(root, vs, &vb);
    [vs sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        CGRect ra = [a[@"r"] CGRectValue], rb = [b[@"r"] CGRectValue];
        if (fabs(ra.origin.y - rb.origin.y) > 4.0)
            return ra.origin.y < rb.origin.y ? NSOrderedAscending : NSOrderedDescending;
        return ra.origin.x < rb.origin.x ? NSOrderedAscending : NSOrderedDescending;
    }];
    [s appendFormat:@"---- views (%lu) ----\n", (unsigned long)vs.count];
    shown = 0;
    for (NSDictionary *d in vs) {
        if (shown++ >= 140) { [s appendString:@"…(略)\n"]; break; }
        CGRect r = [d[@"r"] CGRectValue];
        [s appendFormat:@"(%.0f,%.0f,%.0f,%.0f) %@\n", r.origin.x, r.origin.y,
                       r.size.width, r.size.height, d[@"c"]];
    }

    SDDumpViewController *d = [[SDDumpViewController alloc] initWithNibName:nil bundle:nil];
    d.text = s;
    d.modalPresentationStyle = UIModalPresentationOverFullScreen;
    [top presentViewController:d animated:YES completion:nil];
}
