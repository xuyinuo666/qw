package com.snatch.wecom;

import android.app.Application;
import android.content.Context;
import android.os.Handler;
import android.os.Looper;
import android.widget.Toast;

import java.lang.reflect.Array;
import java.lang.reflect.InvocationHandler;
import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.nio.charset.StandardCharsets;
import java.util.Locale;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicBoolean;

import de.robv.android.xposed.IXposedHookLoadPackage;
import de.robv.android.xposed.XC_MethodHook;
import de.robv.android.xposed.XC_MethodReplacement;
import de.robv.android.xposed.XSharedPreferences;
import de.robv.android.xposed.XposedBridge;
import de.robv.android.xposed.XposedHelpers;
import de.robv.android.xposed.callbacks.XC_LoadPackage;

/**
 * 企业微信 5.0.16 (com.tencent.wework) 协议层自动抢红包 LSPosed 模块
 *
 * 特点：
 * 1. 不依赖任何 UI：直接 Hook Conversation$2.onAddMessages + WeworkNotificationListener.onObserve
 * 2. 首页消息列表、其他群、后台、息屏状态均可直接触发
 * 3. 直接调用 RedEnvelopesService.unWrapHongBao (1 次 RPC 极速直拆)，失败时自动回退 grabHongBao -> unWrapHongBao
 * 4. 时间戳 90 秒保鲜 + hongbaoid 内存去重，绝不误抢历史旧红包
 */
public class WeComHookEntry implements IXposedHookLoadPackage {

    private static final String TAG = "[WeComSnatch] ";
    private static final String TARGET_PKG = "com.tencent.wework";
    private static final String MODULE_PKG = "com.snatch.wecom";
    private static final String PREFS_NAME = "snatch_prefs";

    // WwMessage contentType 常量（已从 5.0.16.87399 DEX 核验）
    private static final int CONTENT_TYPE_HONGBAO = 26;       // kHongBaoMsg
    private static final int CONTENT_TYPE_ITIL_HONGBAO = 58;  // kItilHongbaoMsg
    private static final int CONTENT_TYPE_MCH_HONGBAO = 76;   // kMchHongBaoMsg

    private static final AtomicBoolean HOOKED = new AtomicBoolean(false);
    private static final ConcurrentHashMap<String, Boolean> SEEN_HB_IDS = new ConcurrentHashMap<>();
    private static final Handler MAIN_HANDLER = new Handler(Looper.getMainLooper());

    private static volatile Context sAppContext;
    private static volatile ClassLoader sClassLoader;
    private static volatile XSharedPreferences sPrefs;

    @Override
    public void handleLoadPackage(XC_LoadPackage.LoadPackageParam lpparam) {
        // 标记自身设置页「模块已激活」
        if (MODULE_PKG.equals(lpparam.packageName)) {
            XposedHelpers.findAndHookMethod(
                    "com.snatch.wecom.SettingsActivity",
                    lpparam.classLoader,
                    "isModuleActive",
                    XC_MethodReplacement.returnConstant(true)
            );
            return;
        }

        if (!TARGET_PKG.equals(lpparam.packageName)) return;
        // 只注入主进程，避免 push/tools 等子进程无 RedEnvelopesService 重复触发
        if (!TARGET_PKG.equals(lpparam.processName)) return;

        log("进入企微主进程: " + lpparam.processName);
        initPrefs();

        // 等 Application.attach 后再使用完整 MultiDex ClassLoader 挂 Hook
        XposedHelpers.findAndHookMethod(
                Application.class,
                "attach",
                Context.class,
                new XC_MethodHook() {
                    @Override
                    protected void afterHookedMethod(MethodHookParam param) {
                        Context ctx = (Context) param.args[0];
                        if (ctx == null) return;
                        sAppContext = ctx.getApplicationContext() != null ? ctx.getApplicationContext() : ctx;
                        sClassLoader = ctx.getClassLoader();
                        installWeComHooks(sClassLoader);
                    }
                }
        );
    }

    private static void initPrefs() {
        try {
            XSharedPreferences p = new XSharedPreferences(MODULE_PKG, PREFS_NAME);
            p.makeWorldReadable();
            sPrefs = p;
        } catch (Throwable t) {
            log("初始化 XSharedPreferences 异常: " + t);
        }
    }

    private static void reloadPrefs() {
        try {
            if (sPrefs == null) initPrefs();
            if (sPrefs != null) sPrefs.reload();
        } catch (Throwable ignored) {
        }
    }

    private static boolean isEnabled() {
        return sPrefs == null || sPrefs.getBoolean("enabled", true);
    }

    private static boolean isDirectUnwrap() {
        return sPrefs == null || sPrefs.getBoolean("direct_unwrap", true);
    }

    private static boolean isGrabSelf() {
        return sPrefs == null || sPrefs.getBoolean("grab_self", true);
    }

    private static boolean isToastOn() {
        return sPrefs == null || sPrefs.getBoolean("toast", true);
    }

    private static int getDelayMs() {
        return sPrefs == null ? 0 : sPrefs.getInt("delay_ms", 0);
    }

    private static void installWeComHooks(ClassLoader cl) {
        if (!HOOKED.compareAndSet(false, true)) return;
        int ok = 0;

        // Hook 1: Conversation$2.onAddMessages(Conversation, Message[], boolean)
        try {
            Class<?> convCls = XposedHelpers.findClass("com.tencent.wework.foundation.model.Conversation", cl);
            Class<?> msgCls = XposedHelpers.findClass("com.tencent.wework.foundation.model.Message", cl);
            Class<?> msgArrCls = Array.newInstance(msgCls, 0).getClass();

            XposedHelpers.findAndHookMethod(
                    "com.tencent.wework.foundation.model.Conversation$2",
                    cl,
                    "onAddMessages",
                    convCls,
                    msgArrCls,
                    boolean.class,
                    new XC_MethodHook() {
                        @Override
                        protected void afterHookedMethod(MethodHookParam param) {
                            Object[] msgs = (Object[]) param.args[1];
                            if (msgs == null || msgs.length == 0) return;
                            for (Object msg : msgs) {
                                handleIncomingMessage(msg, "onAddMessages");
                            }
                        }
                    }
            );
            ok++;
            log("Hook 成功: Conversation$2.onAddMessages");
        } catch (Throwable t) {
            log("Hook 失败 Conversation$2.onAddMessages: " + t);
        }

        // Hook 2: WeworkNotificationListener.onObserve(int, NotificationInfo) 兜底全局未打开会话的新消息
        try {
            Class<?> notifInfoCls = XposedHelpers.findClass(
                    "com.tencent.wework.foundation.notification.NotificationInfo", cl);
            XposedHelpers.findAndHookMethod(
                    "com.tencent.wework.foundation.notification.WeworkNotificationListener",
                    cl,
                    "onObserve",
                    int.class,
                    notifInfoCls,
                    new XC_MethodHook() {
                        @Override
                        protected void afterHookedMethod(MethodHookParam param) {
                            Object notifInfo = param.args[1];
                            if (notifInfo == null) return;
                            try {
                                Object detail = XposedHelpers.callMethod(notifInfo, "getDetail");
                                dispatchIfMessage(detail);
                                Object detail2 = XposedHelpers.callMethod(notifInfo, "getDetail2");
                                dispatchIfMessage(detail2);
                            } catch (Throwable ignored) {
                            }
                        }
                    }
            );
            ok++;
            log("Hook 成功: WeworkNotificationListener.onObserve");
        } catch (Throwable t) {
            log("Hook 失败 WeworkNotificationListener.onObserve: " + t);
        }

        log("全部 Hook 初始化完成 (" + ok + "/2)");
        if (ok > 0 && isToastOn()) {
            showToast("🧧 企微抢红包模块已加载");
        }
    }

    private static void dispatchIfMessage(Object obj) {
        if (obj == null) return;
        String name = obj.getClass().getName();
        if ("com.tencent.wework.foundation.model.Message".equals(name)) {
            handleIncomingMessage(obj, "onObserve");
        } else if (obj instanceof Object[]) {
            for (Object item : (Object[]) obj) {
                if (item != null && "com.tencent.wework.foundation.model.Message".equals(item.getClass().getName())) {
                    handleIncomingMessage(item, "onObserve[]");
                }
            }
        }
    }

    private static long getSelfVid() {
        try {
            Class<?> appCls = XposedHelpers.findClass("com.tencent.wework.foundation.logic.Application", sClassLoader);
            Object appInst = XposedHelpers.callStaticMethod(appCls, "getInstance");
            if (appInst != null) {
                return (long) XposedHelpers.callMethod(appInst, "getVid");
            }
        } catch (Throwable ignored) {
        }
        return 0L;
    }

    private static void handleIncomingMessage(Object messageObj, String source) {
        if (messageObj == null || sClassLoader == null) return;
        try {
            reloadPrefs();
            if (!isEnabled()) return;

            Object info = XposedHelpers.callMethod(messageObj, "requestInfo");
            if (info == null) {
                info = XposedHelpers.callMethod(messageObj, "getInfo");
            }
            if (info == null) return;

            int contentType = XposedHelpers.getIntField(info, "contentType");
            if (contentType != CONTENT_TYPE_HONGBAO
                    && contentType != CONTENT_TYPE_ITIL_HONGBAO
                    && contentType != CONTENT_TYPE_MCH_HONGBAO) {
                return;
            }

            // 时间戳保鲜：过滤超过 90 秒的历史消息
            int sendTime = XposedHelpers.getIntField(info, "sendTime");
            long nowSec = System.currentTimeMillis() / 1000L;
            if (sendTime > 1500000000 && Math.abs(nowSec - sendTime) > 90) {
                return;
            }

            long sender = XposedHelpers.getLongField(info, "sender");
            long myVid = getSelfVid();
            boolean isSelf = (myVid > 0 && sender == myVid);

            byte[] content = (byte[]) XposedHelpers.getObjectField(info, "content");
            if (content == null || content.length == 0) return;

            Class<?> hbContentCls = XposedHelpers.findClass(
                    "com.tencent.wework.foundation.model.pb.WwRedenvelopes$HongBaoMsgContent",
                    sClassLoader
            );
            Object hb = XposedHelpers.callStaticMethod(hbContentCls, "parseFrom", content);
            if (hb == null) return;

            String hbId = (String) XposedHelpers.getObjectField(hb, "hongbaoid");
            if (hbId == null || hbId.isEmpty()) return;

            // 去重：防止同一红包重复触发
            if (SEEN_HB_IDS.putIfAbsent(hbId, Boolean.TRUE) != null) return;
            if (SEEN_HB_IDS.size() > 500) {
                SEEN_HB_IDS.clear();
                SEEN_HB_IDS.put(hbId, Boolean.TRUE);
            }

            if (isSelf && !isGrabSelf()) {
                log("跳过自己发的红包 id=" + hbId);
                return;
            }

            byte[] ticketBytes = (byte[]) XposedHelpers.getObjectField(hb, "hbticket");
            String hbTicket = (ticketBytes != null && ticketBytes.length > 0)
                    ? new String(ticketBytes, StandardCharsets.UTF_8) : "";
            int vidTicket = XposedHelpers.getIntField(hb, "vidticket");
            int sceneId = XposedHelpers.getIntField(hb, "sceneid");
            byte[] wishBytes = (byte[]) XposedHelpers.getObjectField(hb, "wishing");
            String wishing = (wishBytes != null && wishBytes.length > 0)
                    ? new String(wishBytes, StandardCharsets.UTF_8) : "";

            final long startMs = System.currentTimeMillis();
            final int delayMs = getDelayMs();
            final boolean direct = isDirectUnwrap();

            log(String.format(Locale.US,
                    "发现新红包[%s] id=%s type=%d self=%s delta=%ds vidTicket=%d scene=%d wishing=%s mode=%s delay=%dms",
                    source, hbId, contentType, isSelf, (nowSec - sendTime),
                    vidTicket, sceneId, wishing, direct ? "直拆" : "两步", delayMs));

            Runnable task = () -> {
                if (direct) {
                    callUnWrap(hbId, hbTicket, vidTicket, sceneId, myVid, startMs, true);
                } else {
                    callGrabThenUnWrap(hbId, hbTicket, vidTicket, sceneId, myVid, startMs);
                }
            };

            if (delayMs > 0) {
                MAIN_HANDLER.postDelayed(task, delayMs);
            } else {
                task.run();
            }
        } catch (Throwable t) {
            log("handleIncomingMessage 异常: " + t);
        }
    }

    private static Object getRedEnvelopesService() {
        Class<?> svcCls = XposedHelpers.findClass(
                "com.tencent.wework.foundation.logic.RedEnvelopesService", sClassLoader);
        return XposedHelpers.callStaticMethod(svcCls, "getService");
    }

    private static void callUnWrap(
            String hbId,
            String hbTicket,
            int vidTicket,
            int sceneId,
            long myVid,
            long startMs,
            boolean allowFallbackToGrab
    ) {
        try {
            Object service = getRedEnvelopesService();
            if (service == null) {
                log("错误: RedEnvelopesService.getService() 为空");
                return;
            }

            Class<?> cbInterface = XposedHelpers.findClass(
                    "com.tencent.wework.foundation.callback.IRedEnvelopeUnWrapCallBack", sClassLoader);

            Object cbProxy = Proxy.newProxyInstance(
                    sClassLoader,
                    new Class<?>[]{cbInterface},
                    new InvocationHandler() {
                        @Override
                        public Object invoke(Object proxy, Method method, Object[] args) {
                            if (!"onResult".equals(method.getName()) || args == null || args.length < 3) {
                                return null;
                            }
                            boolean isLocal = (boolean) args[0];
                            int errCode = (int) args[1];
                            Object resultObj = args[2];
                            long costMs = System.currentTimeMillis() - startMs;

                            int status = -1;
                            String errMsg = "";
                            long myAmountFen = -1;

                            try {
                                if (resultObj != null) {
                                    Object info = XposedHelpers.callMethod(resultObj, "getInfo");
                                    if (info != null) {
                                        status = XposedHelpers.getIntField(info, "status");
                                        byte[] em = (byte[]) XposedHelpers.getObjectField(info, "errmsg");
                                        if (em != null && em.length > 0) {
                                            errMsg = new String(em, StandardCharsets.UTF_8);
                                        }
                                        Object[] recvList = (Object[]) XposedHelpers.getObjectField(info, "recvinfo");
                                        if (recvList != null) {
                                            for (Object r : recvList) {
                                                if (r == null) continue;
                                                long vid = XposedHelpers.getLongField(r, "vid");
                                                long amt = XposedHelpers.getLongField(r, "amount");
                                                if (myVid > 0 && vid == myVid) {
                                                    myAmountFen = amt;
                                                    break;
                                                }
                                                if (myAmountFen < 0 && amt > 0) {
                                                    myAmountFen = amt;
                                                }
                                            }
                                        }
                                    }
                                }
                            } catch (Throwable t) {
                                log("解析 UnWrap 结果异常: " + t);
                            }

                            log(String.format(Locale.US,
                                    "UnWrap 回调 id=%s isLocal=%s err=%d status=%d amount=%.2f元 (+%dms) msg=%s",
                                    hbId, isLocal, errCode, status,
                                    myAmountFen >= 0 ? myAmountFen / 100.0 : -1.0, costMs, errMsg));

                            if (errCode == 0 && myAmountFen > 0) {
                                showToast(String.format(Locale.US,
                                        "🧧 抢到 %.2f 元（耗时 %dms）", myAmountFen / 100.0, costMs));
                            } else if (errCode == 0 && (status == 2 || status == 3)) {
                                showToast(String.format(Locale.US,
                                        "🧧 拆包完成 status=%d（%dms）", status, costMs));
                            } else if (allowFallbackToGrab && errCode != 0 && status != 4 && status != 5) {
                                log("直拆返回 err=" + errCode + "，自动回退两步 Grab->UnWrap: " + hbId);
                                callGrabThenUnWrap(hbId, hbTicket, vidTicket, sceneId, myVid, startMs);
                            } else if (status == 4 || status == 5) {
                                showToast("🧧 手慢了 / 红包已领完");
                            }
                            return null;
                        }
                    }
            );

            log("发起 unWrapHongBao id=" + hbId + " (+" + (System.currentTimeMillis() - startMs) + "ms)");
            XposedHelpers.callMethod(
                    service,
                    "unWrapHongBao",
                    new Class<?>[]{String.class, String.class, int.class, int.class, cbInterface},
                    hbId, hbTicket, vidTicket, sceneId, cbProxy
            );
        } catch (Throwable t) {
            log("callUnWrap 异常: " + t);
        }
    }

    private static void callGrabThenUnWrap(
            String hbId,
            String hbTicket,
            int vidTicket,
            int sceneId,
            long myVid,
            long startMs
    ) {
        try {
            Object service = getRedEnvelopesService();
            if (service == null) return;

            Class<?> cbInterface = XposedHelpers.findClass(
                    "com.tencent.wework.foundation.callback.IRedEnvelopeGrabCallBack", sClassLoader);

            Object cbProxy = Proxy.newProxyInstance(
                    sClassLoader,
                    new Class<?>[]{cbInterface},
                    new InvocationHandler() {
                        @Override
                        public Object invoke(Object proxy, Method method, Object[] args) {
                            if (!"onResult".equals(method.getName()) || args == null || args.length < 3) {
                                return null;
                            }
                            int errCode = (int) args[1];
                            Object resultObj = args[2];
                            int status = -1;
                            try {
                                if (resultObj != null) {
                                    Object info = XposedHelpers.callMethod(resultObj, "getInfo");
                                    if (info != null) {
                                        status = XposedHelpers.getIntField(info, "status");
                                    }
                                }
                            } catch (Throwable ignored) {
                            }
                            log(String.format(Locale.US,
                                    "Grab 回调 id=%s err=%d status=%d (+%dms)",
                                    hbId, errCode, status, (System.currentTimeMillis() - startMs)));

                            if (errCode == 0 && status == 2) {
                                callUnWrap(hbId, hbTicket, vidTicket, sceneId, myVid, startMs, false);
                            }
                            return null;
                        }
                    }
            );

            log("发起 grabHongBao id=" + hbId + " (+" + (System.currentTimeMillis() - startMs) + "ms)");
            XposedHelpers.callMethod(
                    service,
                    "grabHongBao",
                    new Class<?>[]{String.class, String.class, int.class, int.class, cbInterface},
                    hbId, hbTicket, vidTicket, sceneId, cbProxy
            );
        } catch (Throwable t) {
            log("callGrabThenUnWrap 异常: " + t);
        }
    }

    private static void showToast(String msg) {
        if (!isToastOn() || sAppContext == null) return;
        MAIN_HANDLER.post(() -> {
            try {
                Toast.makeText(sAppContext, msg, Toast.LENGTH_SHORT).show();
            } catch (Throwable ignored) {
            }
        });
    }

    private static void log(String msg) {
        XposedBridge.log(TAG + msg);
    }
}
