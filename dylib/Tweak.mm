// Tweak.mm —— 企业微信 5.0.16 自动抢红包注入 dylib（非越狱自签可用）
// 适配验证版本：com.tencent.ww 5.0.16 (Build 243893)
// 功能：
//   1. 自动监听新到达的红包消息（支持会话内与首页消息列表，自动过滤历史消息并去重）
//   2. 自动触发拆红包（支持延迟配置、抢/跳过自己发的红包）
//   3. 静默模式（不弹拆包窗、不弹手慢了窗、不播音效、不跳详情页；手动点红包不受影响）
//   4. 悬浮控制球（可拖动、可隐藏；隐藏后三指双击屏幕随时呼出设置与实时日志）

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <stdlib.h>
#import <time.h>

#pragma mark - Settings Keys

static NSString *const kPrefEnabled   = @"Snatch_Enabled";
static NSString *const kPrefSilent    = @"Snatch_Silent";
static NSString *const kPrefGrabSelf  = @"Snatch_GrabSelf";
static NSString *const kPrefDelayMs   = @"Snatch_DelayMs";
static NSString *const kPrefShowFab   = @"Snatch_ShowFab";
static NSString *const kPrefSeenIDs   = @"Snatch_SeenIDs";

#pragma mark - Global State

static CFAbsoluteTime gLaunchTime = 0;
static CFAbsoluteTime gLastEnterConvTime = 0;
static CFAbsoluteTime gLastAutoTriggerTime = 0;
static __weak id gCurrentConvVC = nil;

static NSMutableSet<NSString *> *gSeenHongBaoIDs = nil;
static NSMutableSet<NSString *> *gSnatchingHongBaoIDs = nil;
static NSMutableDictionary<NSString *, id> *gHeldBubbleViews = nil;
static NSMutableArray<NSString *> *gLogLines = nil;
static NSInteger gSnatchedCount = 0;

static UIButton *gFabButton = nil;
static UIView *gFabDot = nil;

#pragma mark - Preferences Helpers

static BOOL prefBool(NSString *key, BOOL defVal) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:key] == nil) return defVal;
    return [ud boolForKey:key];
}

static void setPrefBool(NSString *key, BOOL val) {
    [[NSUserDefaults standardUserDefaults] setBool:val forKey:key];
}

static NSInteger prefDelayMs(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:kPrefDelayMs] == nil) return 0;
    return [ud integerForKey:kPrefDelayMs];
}

static void setPrefDelayMs(NSInteger ms) {
    [[NSUserDefaults standardUserDefaults] setInteger:ms forKey:kPrefDelayMs];
}

static BOOL isEnabled(void)  { return prefBool(kPrefEnabled, YES); }
static BOOL isSilent(void)   { return prefBool(kPrefSilent, YES); }
static BOOL isGrabSelf(void) { return prefBool(kPrefGrabSelf, YES); }
static BOOL isShowFab(void)  { return prefBool(kPrefShowFab, YES); }

static BOOL isInAutoSnatchWindow(double seconds) {
    if (gLastAutoTriggerTime <= 0) return NO;
    return (CFAbsoluteTimeGetCurrent() - gLastAutoTriggerTime) < seconds;
}

#pragma mark - Logger

static void slog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);

    static NSDateFormatter *df = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss.SSS";
    });
    NSString *line = [NSString stringWithFormat:@"[%@] %@", [df stringFromDate:[NSDate date]], msg];
    NSLog(@"[Snatch] %@", line);

    @synchronized(gLogLines) {
        [gLogLines addObject:line];
        if (gLogLines.count > 80) {
            [gLogLines removeObjectAtIndex:0];
        }
    }
}

static NSString *recentLogsText(void) {
    @synchronized(gLogLines) {
        if (gLogLines.count == 0) return @"(暂无日志)";
        NSUInteger count = gLogLines.count;
        NSUInteger start = count > 25 ? count - 25 : 0;
        return [[gLogLines subarrayWithRange:NSMakeRange(start, count - start)] componentsJoinedByString:@"\n"];
    }
}

static NSString *allLogsText(void) {
    @synchronized(gLogLines) {
        if (gLogLines.count == 0) return @"(暂无日志)";
        return [gLogLines componentsJoinedByString:@"\n"];
    }
}

#pragma mark - Seen IDs Persistence

static void persistSeenIDs(void) {
    @synchronized(gSeenHongBaoIDs) {
        NSArray *arr = [gSeenHongBaoIDs allObjects];
        if (arr.count > 400) {
            arr = [arr subarrayWithRange:NSMakeRange(arr.count - 400, 400)];
        }
        [[NSUserDefaults standardUserDefaults] setObject:arr forKey:kPrefSeenIDs];
    }
}

#pragma mark - Safe ObjC Hook Helper

static BOOL hookInstanceMethod(Class cls, SEL sel, IMP newIMP, IMP *outOrigIMP) {
    if (!cls || !sel || !newIMP || !outOrigIMP) return NO;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        slog(@"Hook 跳过：未找到 [%@ %@]", NSStringFromClass(cls), NSStringFromSelector(sel));
        return NO;
    }
    const char *types = method_getTypeEncoding(m);
    IMP orig = method_getImplementation(m);
    // 先尝试添加到目标类自身，避免修改父类（如 UIWindow / UINavigationController）的全局实现
    if (class_addMethod(cls, sel, newIMP, types)) {
        *outOrigIMP = orig;
    } else {
        *outOrigIMP = method_setImplementation(m, newIMP);
    }
    return YES;
}

#pragma mark - UI Helpers

static UIWindow *mainAppWindow(void) {
    id<UIApplicationDelegate> delegate = [UIApplication sharedApplication].delegate;
    if ([delegate respondsToSelector:@selector(window)]) {
        UIWindow *w = delegate.window;
        if (w) return w;
    }
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (scene.activationState != UISceneActivationStateForegroundActive) continue;
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow && !w.hidden) return w;
            }
            if (ws.windows.firstObject) return ws.windows.firstObject;
        }
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.isKeyWindow && !w.hidden) return w;
    }
    return [UIApplication sharedApplication].windows.firstObject;
#pragma clang diagnostic pop
}

static UIViewController *topViewController(void) {
    UIWindow *w = mainAppWindow();
    UIViewController *top = w.rootViewController;
    while (top.presentedViewController) {
        top = top.presentedViewController;
    }
    return top;
}

static void updateFabAppearance(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gFabButton) return;
        gFabButton.hidden = !isShowFab();
        gFabDot.backgroundColor = isEnabled()
            ? [UIColor colorWithRed:0.18 green:0.80 blue:0.44 alpha:1.0]
            : [UIColor colorWithWhite:0.6 alpha:1.0];
    });
}

#pragma mark - Core Red Envelope Trigger

static void triggerSnatchForMessage(id wkMessage, NSString *hbID, NSString *wishing) {
    if (!wkMessage || hbID.length == 0) return;

    // 延迟 50ms 到主线程，确保 WWKMessage 完整构造完毕后再访问其底层 model::Message
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        @try {
            Class bubbleCls = NSClassFromString(@"WWKConversationRedEnvelopesBubbleView");
            if (!bubbleCls) {
                slog(@"错误：WWKConversationRedEnvelopesBubbleView 不存在");
                return;
            }
            id bubbleView = [[bubbleCls alloc] init];
            if (!bubbleView) return;

            SEL setMsgSel = sel_registerName("setMessage:");
            SEL setDelSel = sel_registerName("setDelegate:");
            SEL clickSel  = sel_registerName("tony_onClickHongbaoMessage");

            if ([bubbleView respondsToSelector:setMsgSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(bubbleView, setMsgSel, wkMessage);
            }
            id convVC = gCurrentConvVC;
            if (convVC && [bubbleView respondsToSelector:setDelSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(bubbleView, setDelSel, convVC);
            }

            // 持有 bubbleView，防止异步网络回调前被 ARC 释放
            @synchronized(gHeldBubbleViews) {
                gHeldBubbleViews[hbID] = bubbleView;
            }
            gLastAutoTriggerTime = CFAbsoluteTimeGetCurrent();

            slog(@"触发抢包 id=%@ wishing=%@ convVC=%@", hbID, wishing ?: @"", convVC ? @"有" : @"无");

            if ([bubbleView respondsToSelector:clickSel]) {
                ((void (*)(id, SEL))objc_msgSend)(bubbleView, clickSel);
            }

            // 30 秒兜底释放，避免网络超时导致内存泄漏
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                @synchronized(gHeldBubbleViews) {
                    [gHeldBubbleViews removeObjectForKey:hbID];
                }
                @synchronized(gSnatchingHongBaoIDs) {
                    [gSnatchingHongBaoIDs removeObject:hbID];
                }
            });
        } @catch (NSException *e) {
            slog(@"triggerSnatch 异常: %@", e);
        }
    });
}

#pragma mark - Hook 1: WWKConversationNewViewController

static void (*orig_convVC_viewWillAppear)(id, SEL, BOOL) = NULL;
static void hook_convVC_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    gCurrentConvVC = self;
    gLastEnterConvTime = CFAbsoluteTimeGetCurrent();
    if (orig_convVC_viewWillAppear) {
        orig_convVC_viewWillAppear(self, _cmd, animated);
    }
}

#pragma mark - Hook 2: WWKMessage -p_parseHongBaoMessage: & -setIsNewAdded:

static void handleRedEnvelopeMessage(id wkMsg, BOOL forceNew) {
    @try {
        if (!wkMsg || !isEnabled()) return;

        // 启动前 4 秒为消息列表初始化期，跳过历史消息
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (!forceNew && (now - gLaunchTime < 4.0)) return;

        // 检查是否包含 WWKMessageRedEnvelopes
        SEL itemsSel = sel_registerName("messageItems");
        if (![wkMsg respondsToSelector:itemsSel]) return;
        NSArray *items = ((id (*)(id, SEL))objc_msgSend)(wkMsg, itemsSel);
        if (![items isKindOfClass:[NSArray class]] || items.count == 0) return;

        id firstItem = items.firstObject;
        Class hbItemCls = NSClassFromString(@"WWKMessageRedEnvelopes");
        if (!hbItemCls || ![firstItem isKindOfClass:hbItemCls]) return;

        // 读取 hongbaoID
        SEL hbIdSel = sel_registerName("hongbaoID");
        NSString *hbID = [firstItem respondsToSelector:hbIdSel]
            ? ((id (*)(id, SEL))objc_msgSend)(firstItem, hbIdSel)
            : nil;
        if (![hbID isKindOfClass:[NSString class]] || hbID.length == 0) return;

        // 去重检查
        BOOL alreadySeen = NO;
        @synchronized(gSeenHongBaoIDs) {
            alreadySeen = [gSeenHongBaoIDs containsObject:hbID];
        }
        if (alreadySeen) return;

        // 刚点进聊天的前 1.2 秒是加载本地历史消息窗口，除非明确标记 isNewAdded，否则跳过并记入已见
        BOOL isNew = forceNew;
        SEL newSel = sel_registerName("isNewAdded");
        if (!isNew && [wkMsg respondsToSelector:newSel]) {
            isNew = ((BOOL (*)(id, SEL))objc_msgSend)(wkMsg, newSel);
        }
        if (!isNew && gLastEnterConvTime > 0 && (now - gLastEnterConvTime < 1.2)) {
            @synchronized(gSeenHongBaoIDs) {
                [gSeenHongBaoIDs addObject:hbID];
            }
            slog(@"跳过刚进会话的历史红包 id=%@", hbID);
            return;
        }

        BOOL sentByMe = NO;
        SEL sentSel = sel_registerName("isSentByMe");
        if ([wkMsg respondsToSelector:sentSel]) {
            sentByMe = ((BOOL (*)(id, SEL))objc_msgSend)(wkMsg, sentSel);
        }

        NSString *wishing = nil;
        SEL wishSel = sel_registerName("wishingWording");
        if ([firstItem respondsToSelector:wishSel]) {
            wishing = ((id (*)(id, SEL))objc_msgSend)(firstItem, wishSel);
        }

        if (sentByMe && !isGrabSelf()) {
            @synchronized(gSeenHongBaoIDs) {
                [gSeenHongBaoIDs addObject:hbID];
            }
            slog(@"跳过自己发的红包 id=%@", hbID);
            return;
        }

        // 标记为已见 & 正在自动抢
        @synchronized(gSeenHongBaoIDs) {
            [gSeenHongBaoIDs addObject:hbID];
        }
        @synchronized(gSnatchingHongBaoIDs) {
            [gSnatchingHongBaoIDs addObject:hbID];
        }
        persistSeenIDs();

        slog(@"发现新红包 id=%@ self=%d new=%d wishing=%@", hbID, sentByMe, isNew, wishing ?: @"");
        triggerSnatchForMessage(wkMsg, hbID, wishing);
    } @catch (NSException *e) {
        slog(@"handleRedEnvelopeMessage 异常: %@", e);
    }
}

typedef void (*ParseHBIMP)(id, SEL, const void *);
static ParseHBIMP orig_parse_hb = NULL;

static void hook_parse_hb(id self, SEL _cmd, const void *msg) {
    if (orig_parse_hb) {
        orig_parse_hb(self, _cmd, msg);
    }
    handleRedEnvelopeMessage(self, NO);
}

static void (*orig_msg_setIsNewAdded)(id, SEL, BOOL) = NULL;
static void hook_msg_setIsNewAdded(id self, SEL _cmd, BOOL isNew) {
    if (orig_msg_setIsNewAdded) {
        orig_msg_setIsNewAdded(self, _cmd, isNew);
    }
    if (isNew) {
        handleRedEnvelopeMessage(self, YES);
    }
}

#pragma mark - Hook 3: WWRedEnvOpenHongBaoWindow

static const void *kOpenedAssocKey = &kOpenedAssocKey;

static void (*orig_openWin_makeKeyWindow)(id, SEL) = NULL;
static void hook_openWin_makeKeyWindow(id self, SEL _cmd) {
    if (isEnabled() && isSilent() && isInAutoSnatchWindow(10.0)) {
        UIWindow *w = (UIWindow *)self;
        w.alpha = 0.0;
        w.hidden = YES;
        return;
    }
    if (orig_openWin_makeKeyWindow) orig_openWin_makeKeyWindow(self, _cmd);
}

static void (*orig_openWin_makeKeyAndVisible)(id, SEL) = NULL;
static void hook_openWin_makeKeyAndVisible(id self, SEL _cmd) {
    if (isEnabled() && isSilent() && isInAutoSnatchWindow(10.0)) {
        UIWindow *w = (UIWindow *)self;
        w.alpha = 0.0;
        w.hidden = YES;
        return;
    }
    if (orig_openWin_makeKeyAndVisible) orig_openWin_makeKeyAndVisible(self, _cmd);
}

static void (*orig_openWin_playVoice)(id, SEL) = NULL;
static void hook_openWin_playVoice(id self, SEL _cmd) {
    if (isEnabled() && isSilent() && isInAutoSnatchWindow(15.0)) {
        return;
    }
    if (orig_openWin_playVoice) orig_openWin_playVoice(self, _cmd);
}

static void (*orig_openWin_setQyhbSubType)(id, SEL, unsigned int) = NULL;
static void hook_openWin_setQyhbSubType(id self, SEL _cmd, unsigned int subType) {
    if (orig_openWin_setQyhbSubType) {
        orig_openWin_setQyhbSubType(self, _cmd, subType);
    }

    if (!isEnabled()) return;

    unsigned int status = 0;
    SEL statusSel = sel_registerName("mHongbaoStatus");
    if ([self respondsToSelector:statusSel]) {
        status = ((unsigned int (*)(id, SEL))objc_msgSend)(self, statusSel);
    }

    NSString *hbID = nil;
    SEL idSel = sel_registerName("mHongBaoID");
    if ([self respondsToSelector:idSel]) {
        hbID = ((id (*)(id, SEL))objc_msgSend)(self, idSel);
    }

    BOOL isAutoTarget = isInAutoSnatchWindow(12.0);
    if (hbID.length > 0) {
        @synchronized(gSnatchingHongBaoIDs) {
            if ([gSnatchingHongBaoIDs containsObject:hbID]) isAutoTarget = YES;
        }
    }

    slog(@"拆包窗就绪 id=%@ status=%u subType=%u auto=%d", hbID ?: @"", status, subType, isAutoTarget);

    if (!isAutoTarget) return;

    // 防止同一窗口重复触发
    if ([objc_getAssociatedObject(self, kOpenedAssocKey) boolValue]) return;

    if (status == 2) {
        objc_setAssociatedObject(self, kOpenedAssocKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSInteger delayMs = prefDelayMs();
        dispatch_block_t doOpen = ^{
            id openBtn = nil;
            SEL btnSel = sel_registerName("mOpenBtn");
            if ([self respondsToSelector:btnSel]) {
                openBtn = ((id (*)(id, SEL))objc_msgSend)(self, btnSel);
            }
            SEL clickSel = sel_registerName("onOpenBtnClick:");
            if ([self respondsToSelector:clickSel]) {
                slog(@"执行拆包 onOpenBtnClick: id=%@ delay=%ldms", hbID ?: @"", (long)delayMs);
                @try {
                    ((void (*)(id, SEL, id))objc_msgSend)(self, clickSel, openBtn);
                } @catch (NSException *e) {
                    slog(@"onOpenBtnClick 异常: %@", e);
                }
            }
        };
        if (delayMs > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delayMs * NSEC_PER_MSEC)), dispatch_get_main_queue(), doOpen);
        } else {
            doOpen();
        }
    } else if (isSilent()) {
        // 状态非 2（已领过/已抢完/过期），静默模式下顺手关闭隐藏窗口
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            SEL closeSel = sel_registerName("_closeRedEnvWindow");
            if ([self respondsToSelector:closeSel]) {
                ((void (*)(id, SEL))objc_msgSend)(self, closeSel);
            }
        });
    }
}

#pragma mark - Hook 4: WWRedEnvOpenResultWindow (手慢了 / 已抢完弹窗静默)

static void (*orig_resWin_makeKeyWindow)(id, SEL) = NULL;
static void hook_resWin_makeKeyWindow(id self, SEL _cmd) {
    if (isEnabled() && isSilent() && isInAutoSnatchWindow(10.0)) {
        UIWindow *w = (UIWindow *)self;
        w.alpha = 0.0;
        w.hidden = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            SEL closeSel = sel_registerName("_closeRedEnvWindow");
            if ([self respondsToSelector:closeSel]) {
                ((void (*)(id, SEL))objc_msgSend)(self, closeSel);
            }
        });
        return;
    }
    if (orig_resWin_makeKeyWindow) orig_resWin_makeKeyWindow(self, _cmd);
}

static void (*orig_resWin_makeKeyAndVisible)(id, SEL) = NULL;
static void hook_resWin_makeKeyAndVisible(id self, SEL _cmd) {
    if (isEnabled() && isSilent() && isInAutoSnatchWindow(10.0)) {
        UIWindow *w = (UIWindow *)self;
        w.alpha = 0.0;
        w.hidden = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            SEL closeSel = sel_registerName("_closeRedEnvWindow");
            if ([self respondsToSelector:closeSel]) {
                ((void (*)(id, SEL))objc_msgSend)(self, closeSel);
            }
        });
        return;
    }
    if (orig_resWin_makeKeyAndVisible) orig_resWin_makeKeyAndVisible(self, _cmd);
}

#pragma mark - Hook 5: WWKNavigationController (拦截自动抢包后的详情页跳转)

static void (*orig_nav_pushVC)(id, SEL, UIViewController *, BOOL) = NULL;
static void hook_nav_pushVC(id self, SEL _cmd, UIViewController *vc, BOOL animated) {
    Class detailCls = NSClassFromString(@"WWRedEnvDetailViewController");
    if (detailCls && [vc isKindOfClass:detailCls]) {
        NSString *hbID = nil;
        SEL idSel = sel_registerName("mHongBaoID");
        if ([vc respondsToSelector:idSel]) {
            hbID = ((id (*)(id, SEL))objc_msgSend)(vc, idSel);
        }

        BOOL wasAutoSnatched = NO;
        if (hbID.length > 0) {
            @synchronized(gHeldBubbleViews) {
                [gHeldBubbleViews removeObjectForKey:hbID];
            }
            @synchronized(gSnatchingHongBaoIDs) {
                if ([gSnatchingHongBaoIDs containsObject:hbID]) {
                    wasAutoSnatched = YES;
                    [gSnatchingHongBaoIDs removeObject:hbID];
                }
            }
        }

        if (wasAutoSnatched) {
            gSnatchedCount += 1;
            slog(@"抢包成功并到达详情页 id=%@ (本次累计 %ld)", hbID ?: @"", (long)gSnatchedCount);
            if (isSilent()) {
                // 静默模式不跳转详情页，同时关闭后台拆包窗
                Class mgrCls = NSClassFromString(@"WWRedEnvelopesMgr");
                SEL shareSel = sel_registerName("shareInstance");
                SEL closeSel = sel_registerName("closeHongBaoWindow");
                if (mgrCls && [mgrCls respondsToSelector:shareSel]) {
                    id mgr = ((id (*)(id, SEL))objc_msgSend)(mgrCls, shareSel);
                    if (mgr && [mgr respondsToSelector:closeSel]) {
                        ((void (*)(id, SEL))objc_msgSend)(mgr, closeSel);
                    }
                }
                return;
            }
        }
    }
    if (orig_nav_pushVC) orig_nav_pushVC(self, _cmd, vc, animated);
}

#pragma mark - Settings UI & Floating Button

@interface SnatchMenuController : NSObject
+ (instancetype)shared;
- (void)showMenu;
- (void)handlePan:(UIPanGestureRecognizer *)pan;
- (void)handleTripleTap:(UITapGestureRecognizer *)tap;
@end

@implementation SnatchMenuController

+ (instancetype)shared {
    static SnatchMenuController *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[SnatchMenuController alloc] init];
    });
    return inst;
}

- (void)showLogs {
    UIViewController *vc = topViewController();
    if (!vc) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Snatch 运行日志"
                                                                   message:recentLogsText()
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"复制全部日志" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        [UIPasteboard generalPasteboard].string = allLogsText();
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"清空已抢去重记录" style:UIAlertActionStyleDestructive handler:^(UIAlertAction * _Nonnull action) {
        @synchronized(gSeenHongBaoIDs) {
            [gSeenHongBaoIDs removeAllObjects];
        }
        persistSeenIDs();
        slog(@"已清空去重记录");
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    [vc presentViewController:alert animated:YES completion:nil];
}

- (void)showMenu {
    UIViewController *vc = topViewController();
    if (!vc) return;

    NSString *title = [NSString stringWithFormat:@"企微自动抢红包 5.0.16 (已抢 %ld)", (long)gSnatchedCount];
    NSString *msg = [NSString stringWithFormat:@"状态：%@ | 静默：%@ | 抢自己：%@ | 延迟：%ldms",
                     isEnabled() ? @"开启" : @"关闭",
                     isSilent() ? @"开" : @"关",
                     isGrabSelf() ? @"开" : @"关",
                     (long)prefDelayMs()];

    UIAlertControllerStyle style = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad)
        ? UIAlertControllerStyleAlert
        : UIAlertControllerStyleActionSheet;
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:style];

    [sheet addAction:[UIAlertAction actionWithTitle:isEnabled() ? @"⏸ 关闭自动抢红包" : @"✅ 开启自动抢红包"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        BOOL next = !isEnabled();
        setPrefBool(kPrefEnabled, next);
        slog(@"总开关切换为: %@", next ? @"ON" : @"OFF");
        updateFabAppearance();
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:isSilent() ? @"🔔 静默模式：开（点此关闭可看拆包动画）" : @"🔕 静默模式：关（点此开启静默抢包）"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        BOOL next = !isSilent();
        setPrefBool(kPrefSilent, next);
        slog(@"静默模式切换为: %@", next ? @"ON" : @"OFF");
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:isGrabSelf() ? @"🙋 抢自己发的红包：开" : @"🙅 抢自己发的红包：关"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        BOOL next = !isGrabSelf();
        setPrefBool(kPrefGrabSelf, next);
        slog(@"抢自己红包切换为: %@", next ? @"ON" : @"OFF");
    }]];

    NSInteger curDelay = prefDelayMs();
    NSInteger nextDelay = (curDelay == 0) ? 300 : (curDelay == 300 ? 800 : (curDelay == 800 ? 1500 : 0));
    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"⏱ 拆包延迟：%ldms → 切换为 %ldms", (long)curDelay, (long)nextDelay]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        setPrefDelayMs(nextDelay);
        slog(@"拆包延迟设为: %ldms", (long)nextDelay);
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"📋 查看 / 复制实时日志"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        [self showLogs];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:isShowFab() ? @"👁 隐藏悬浮球（三指双击可随时呼出）" : @"👁 显示悬浮球"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        setPrefBool(kPrefShowFab, !isShowFab());
        updateFabAppearance();
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [vc presentViewController:sheet animated:YES completion:nil];
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    UIView *btn = pan.view;
    UIView *parent = btn.superview;
    if (!btn || !parent) return;

    CGPoint delta = [pan translationInView:parent];
    CGPoint center = CGPointMake(btn.center.x + delta.x, btn.center.y + delta.y);
    [pan setTranslation:CGPointZero inView:parent];

    CGFloat halfW = btn.bounds.size.width * 0.5;
    CGFloat halfH = btn.bounds.size.height * 0.5;
    center.x = MAX(halfW + 6, MIN(parent.bounds.size.width - halfW - 6, center.x));
    center.y = MAX(halfH + 44, MIN(parent.bounds.size.height - halfH - 44, center.y));
    btn.center = center;

    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        CGFloat snapX = (center.x < parent.bounds.size.width * 0.5)
            ? (halfW + 8)
            : (parent.bounds.size.width - halfW - 8);
        [UIView animateWithDuration:0.2 animations:^{
            btn.center = CGPointMake(snapX, center.y);
        }];
    }
}

- (void)handleTripleTap:(UITapGestureRecognizer *)tap {
    if (tap.state == UIGestureRecognizerStateEnded) {
        [self showMenu];
    }
}

@end

static void installFloatingUI(void) {
    UIWindow *win = mainAppWindow();
    if (!win) return;

    if (!gFabButton) {
        CGFloat size = 42.0;
        CGRect bounds = win.bounds;
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.frame = CGRectMake(bounds.size.width - size - 8.0, bounds.size.height * 0.65, size, size);
        btn.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.65];
        btn.layer.cornerRadius = size * 0.5;
        btn.layer.borderWidth = 1.0;
        btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;
        btn.layer.zPosition = 9999;
        [btn setTitle:@"🧧" forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont systemFontOfSize:20.0];
        [btn addTarget:[SnatchMenuController shared] action:@selector(showMenu) forControlEvents:UIControlEventTouchUpInside];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:[SnatchMenuController shared] action:@selector(handlePan:)];
        [btn addGestureRecognizer:pan];

        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(size - 11, 2, 9, 9)];
        dot.layer.cornerRadius = 4.5;
        dot.layer.borderWidth = 1.0;
        dot.layer.borderColor = [UIColor whiteColor].CGColor;
        dot.userInteractionEnabled = NO;
        [btn addSubview:dot];

        gFabButton = btn;
        gFabDot = dot;

        // 三指双击全局呼出菜单（方便隐藏悬浮球后找回）
        UITapGestureRecognizer *triple = [[UITapGestureRecognizer alloc] initWithTarget:[SnatchMenuController shared] action:@selector(handleTripleTap:)];
        triple.numberOfTouchesRequired = 3;
        triple.numberOfTapsRequired = 2;
        triple.cancelsTouchesInView = NO;
        [win addGestureRecognizer:triple];
    }

    if (gFabButton.superview != win) {
        [win addSubview:gFabButton];
    }
    [win bringSubviewToFront:gFabButton];
    updateFabAppearance();
}

#pragma mark - Entry Point

__attribute__((constructor))
static void snatch_tweak_init(void) {
    @autoreleasepool {
        gLaunchTime = CFAbsoluteTimeGetCurrent();
        gLogLines = [NSMutableArray array];
        gSnatchingHongBaoIDs = [NSMutableSet set];
        gHeldBubbleViews = [NSMutableDictionary dictionary];

        NSArray *savedSeen = [[NSUserDefaults standardUserDefaults] arrayForKey:kPrefSeenIDs];
        gSeenHongBaoIDs = savedSeen ? [NSMutableSet setWithArray:savedSeen] : [NSMutableSet set];

        slog(@"=== 企微 5.0.16 抢红包插件加载 (enabled=%d silent=%d self=%d delay=%ldms) ===",
             isEnabled(), isSilent(), isGrabSelf(), (long)prefDelayMs());

        int ok = 0;
        ok += hookInstanceMethod(
            NSClassFromString(@"WWKConversationNewViewController"),
            sel_registerName("viewWillAppear:"),
            (IMP)hook_convVC_viewWillAppear,
            (IMP *)&orig_convVC_viewWillAppear
        );

        Class msgCls = NSClassFromString(@"WWKMessage");
        ok += hookInstanceMethod(
            msgCls,
            sel_registerName("p_parseHongBaoMessage:"),
            (IMP)hook_parse_hb,
            (IMP *)&orig_parse_hb
        );
        ok += hookInstanceMethod(
            msgCls,
            sel_registerName("setIsNewAdded:"),
            (IMP)hook_msg_setIsNewAdded,
            (IMP *)&orig_msg_setIsNewAdded
        );

        Class openWinCls = NSClassFromString(@"WWRedEnvOpenHongBaoWindow");
        ok += hookInstanceMethod(openWinCls, sel_registerName("makeKeyWindow"), (IMP)hook_openWin_makeKeyWindow, (IMP *)&orig_openWin_makeKeyWindow);
        ok += hookInstanceMethod(openWinCls, sel_registerName("makeKeyAndVisible"), (IMP)hook_openWin_makeKeyAndVisible, (IMP *)&orig_openWin_makeKeyAndVisible);
        ok += hookInstanceMethod(openWinCls, sel_registerName("setQyhbSubType:"), (IMP)hook_openWin_setQyhbSubType, (IMP *)&orig_openWin_setQyhbSubType);
        ok += hookInstanceMethod(openWinCls, sel_registerName("playOpenSuccessVoice"), (IMP)hook_openWin_playVoice, (IMP *)&orig_openWin_playVoice);

        Class resWinCls = NSClassFromString(@"WWRedEnvOpenResultWindow");
        ok += hookInstanceMethod(resWinCls, sel_registerName("makeKeyWindow"), (IMP)hook_resWin_makeKeyWindow, (IMP *)&orig_resWin_makeKeyWindow);
        ok += hookInstanceMethod(resWinCls, sel_registerName("makeKeyAndVisible"), (IMP)hook_resWin_makeKeyAndVisible, (IMP *)&orig_resWin_makeKeyAndVisible);

        ok += hookInstanceMethod(
            NSClassFromString(@"WWKNavigationController"),
            sel_registerName("pushViewController:animated:"),
            (IMP)hook_nav_pushVC,
            (IMP *)&orig_nav_pushVC
        );

        slog(@"Hook 注册完成：%d/10", ok);

        // 等待主窗口就绪后挂载悬浮控制球
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            installFloatingUI();
        });
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification * _Nonnull note) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                installFloatingUI();
            });
        }];
    }
}
