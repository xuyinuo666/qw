// Tweak.mm —— 探测版 dylib
// 阶段一目标：验证「注入 + 重签名 + 安装」整条链路打通，
//            并确认企微 5.0.16 里旧版 hook 依赖的类/方法/ivar 是否还在。
// 结果通过 UIAlert 弹窗展示（未越狱设备最直观），同时写沙盒日志文件。

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static NSMutableString *gProbeLog = nil;

static void plog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    if (!gProbeLog) gProbeLog = [NSMutableString string];
    [gProbeLog appendFormat:@"%@\n", line];
    NSLog(@"[SnatchProbe] %@", line);
}

static void writeLogFile(NSString *content) {
    @try {
        NSString *dir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        NSString *path = [dir stringByAppendingPathComponent:@"snatch_probe.log"];
        [content writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        plog(@"日志已写入: %@", path);
    } @catch (NSException *e) {
        plog(@"写日志失败: %@", e);
    }
}

static void probeClass(NSString *name) {
    Class c = NSClassFromString(name);
    plog(@"类 %@ : %@", name, c ? @"✅" : @"❌ 缺失");
}

static void probeMethod(NSString *clsName, const char *selName) {
    Class c = NSClassFromString(clsName);
    if (!c) { plog(@"方法 %s : ❌ 类不存在", selName); return; }
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(c, sel);
    // 也检查类方法
    if (!m) m = class_getClassMethod(c, sel);
    plog(@"方法 [%s %s] : %@", clsName.UTF8String, selName, m ? @"✅" : @"❌ 缺失");
}

static void probeIvar(NSString *clsName, const char *ivarName) {
    Class c = NSClassFromString(clsName);
    if (!c) { plog(@"ivar %s : ❌ 类不存在", ivarName); return; }
    Ivar iv = class_getInstanceVariable(c, ivarName);
    plog(@"ivar  %s.%s : %@", clsName.UTF8String, ivarName, iv ? @"✅" : @"❌ 缺失");
}

static UIViewController *topViewController(void) {
    UIViewController *top = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (!w.isKeyWindow) continue;
        top = w.rootViewController;
        while (top.presentedViewController) top = top.presentedViewController;
        break;
    }
    return top;
}

static UIWindow *gAlertWindow = nil;

static void showResult(void) {
    writeLogFile(gProbeLog);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIViewController *vc = topViewController();
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Snatch 注入探测"
                                                                       message:gProbeLog ?: @"(空)"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"复制日志" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
            [UIPasteboard generalPasteboard].string = gProbeLog ?: @"";
            gAlertWindow.hidden = YES;
            gAlertWindow = nil;
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:^(UIAlertAction * _Nonnull action) {
            gAlertWindow.hidden = YES;
            gAlertWindow = nil;
        }]];
        if (vc) {
            [vc presentViewController:alert animated:YES completion:nil];
        } else {
            gAlertWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
            gAlertWindow.windowLevel = UIWindowLevelAlert + 1;
            gAlertWindow.rootViewController = [UIViewController new];
            [gAlertWindow makeKeyAndVisible];
            [gAlertWindow.rootViewController presentViewController:alert animated:YES completion:nil];
        }
    });
}

__attribute__((constructor))
static void snatch_probe_init(void) {
    @autoreleasepool {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            plog(@"=== 企微 5.0.16 注入探测开始 ===");
            plog(@"BundleID: %@", [[NSBundle mainBundle] bundleIdentifier]);

            // ---- 关键类 ----
            probeClass(@"WWKMessage");
            probeClass(@"WWKMessageRedEnvelopes");
            probeClass(@"WWKMessageLishiRedEnvelopes");
            probeClass(@"WWKConversationRedEnvelopesBubbleView");
            probeClass(@"WWRedEnvOpenHongBaoWindow");
            probeClass(@"WWRedEnvOpenResultWindow");
            probeClass(@"WWRedEnvDetailViewController");
            probeClass(@"WWRedEnvelopesMgr");
            probeClass(@"WWKConversationViewController");

            // ---- 关键方法 ----
            probeMethod(@"WWKConversationRedEnvelopesBubbleView", "tony_onClickHongbaoMessage");
            probeMethod(@"WWKConversationRedEnvelopesBubbleView", "onClickHongbaoMessage");
            probeMethod(@"WWRedEnvOpenHongBaoWindow", "onOpenBtnClick:");
            probeMethod(@"WWRedEnvOpenHongBaoWindow", "setQyhbSubType:");
            probeMethod(@"WWRedEnvOpenHongBaoWindow", "startOpenHongbaoAnimation");
            probeMethod(@"WWRedEnvOpenHongBaoWindow", "playOpenSuccessVoice");
            probeMethod(@"WWRedEnvOpenHongBaoWindow", "makeKeyWindow");
            probeMethod(@"WWRedEnvOpenHongBaoWindow", "makeKeyAndVisible");
            probeMethod(@"WWRedEnvOpenHongBaoWindow", "_initUI");
            probeMethod(@"WWKMessage", "initWithMessage:");
            probeMethod(@"WWKMessage", "initWithMessage:andConversation:firstTabIsRead:");

            // ---- 关键 ivar ----
            probeIvar(@"WWRedEnvOpenHongBaoWindow", "_mHongbaoStatus");
            probeIvar(@"WWRedEnvOpenHongBaoWindow", "_mOpenBtn");
            probeIvar(@"WWRedEnvOpenHongBaoWindow", "_mFrontContainerView");
            probeIvar(@"WWRedEnvOpenHongBaoWindow", "_mHongBaoID");
            probeIvar(@"WWKMessage", "_messageItems");
            probeIvar(@"WWKMessageRedEnvelopes", "_hongbaoID");

            plog(@"=== 探测结束，请截图弹窗发回 ===");
            showResult();
        });
    }
}
