package com.snatch.wecom;

import android.annotation.SuppressLint;
import android.app.Activity;
import android.content.Context;
import android.content.SharedPreferences;
import android.graphics.Color;
import android.os.Bundle;
import android.view.Gravity;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.Switch;
import android.widget.TextView;
import android.widget.Toast;

public class SettingsActivity extends Activity {

    private static final String PREFS_NAME = "snatch_prefs";
    private SharedPreferences prefs;

    // LSPosed 激活后由 WeComHookEntry Hook 为返回 true
    public static boolean isModuleActive() {
        return false;
    }

    private boolean worldReadableOk = false;

    @SuppressLint("WorldReadableFiles")
    private SharedPreferences openPrefs() {
        try {
            // LSPosed 启用本模块且声明 xposedsharedprefs=true 时，MODE_WORLD_READABLE 不会抛 SecurityException
            SharedPreferences p = getSharedPreferences(PREFS_NAME, Context.MODE_WORLD_READABLE);
            worldReadableOk = true;
            return p;
        } catch (SecurityException e) {
            worldReadableOk = false;
            return getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        }
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        prefs = openPrefs();

        ScrollView scroll = new ScrollView(this);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        int pad = dp(18);
        root.setPadding(pad, pad, pad, pad);
        scroll.addView(root);

        // 状态横幅
        boolean active = worldReadableOk || isModuleActive();
        TextView banner = new TextView(this);
        banner.setText(active
                ? "✅ LSPosed 模块已激活（适配企微 5.0.16）"
                : "⚠️ 模块未激活：请先在 LSPosed 管理器启用本模块并勾选「企业微信」，然后强行停止并重启企微");
        banner.setTextColor(Color.WHITE);
        banner.setTextSize(14);
        banner.setPadding(dp(14), dp(12), dp(14), dp(12));
        banner.setBackgroundColor(active ? Color.parseColor("#2E7D32") : Color.parseColor("#C62828"));
        root.addView(banner, lpMarginBottom(16));

        // 开关项
        addSwitch(root, "开启自动抢红包", "enabled", true);
        addSwitch(root, "极速直拆模式（1 次 RPC 直接拆包，失败自动回退两步）", "direct_unwrap", true);
        addSwitch(root, "抢自己发的红包（方便自测，日常使用可关闭）", "grab_self", true);
        addSwitch(root, "抢包结果 Toast 提示", "toast", true);

        // 延迟切换按钮
        Button delayBtn = new Button(this);
        updateDelayButtonText(delayBtn);
        delayBtn.setOnClickListener(v -> {
            int cur = prefs.getInt("delay_ms", 0);
            int next = (cur == 0) ? 300 : (cur == 300 ? 800 : (cur == 800 ? 1500 : 0));
            prefs.edit().putInt("delay_ms", next).apply();
            updateDelayButtonText(delayBtn);
            Toast.makeText(this, "拆包延迟已设为 " + next + "ms（实时生效）", Toast.LENGTH_SHORT).show();
        });
        root.addView(delayBtn, lpMarginBottom(16));

        // 说明文字
        TextView tips = new TextView(this);
        tips.setTextSize(13);
        tips.setTextColor(Color.parseColor("#444444"));
        tips.setText(
                "使用说明（红米 K20 Pro / 小米 9T）：\n"
                + "1. 在 LSPosed 管理器中启用「企微抢红包」，作用域勾选「企业微信 (com.tencent.wework)」。\n"
                + "2. 强行停止并重新打开企业微信，看到顶部「🧧 企微抢红包模块已加载」即生效。\n"
                + "3. 建议在 MIUI 省电策略中将企业微信设为「无限制」并锁定后台卡片，可实现首页列表、切后台甚至息屏秒抢。\n"
                + "4. 所有设置实时生效，无需重启企微；详细毫秒级日志可在 LSPosed 管理器 → 日志 中查看（搜索 WeComSnatch）。"
        );
        root.addView(tips);

        setContentView(scroll);
    }

    private void addSwitch(LinearLayout parent, String label, String key, boolean defVal) {
        Switch sw = new Switch(this);
        sw.setText(label);
        sw.setTextSize(15);
        sw.setChecked(prefs.getBoolean(key, defVal));
        sw.setPadding(0, dp(10), 0, dp(10));
        sw.setOnCheckedChangeListener((buttonView, isChecked) -> {
            prefs.edit().putBoolean(key, isChecked).apply();
            Toast.makeText(this, "已保存（实时生效）", Toast.LENGTH_SHORT).show();
        });
        parent.addView(sw, lpMarginBottom(6));
    }

    private void updateDelayButtonText(Button btn) {
        int cur = prefs.getInt("delay_ms", 0);
        btn.setText("⏱ 当前拆包延迟：" + cur + " ms（点击切换 0 / 300 / 800 / 1500）");
        btn.setGravity(Gravity.CENTER);
    }

    private LinearLayout.LayoutParams lpMarginBottom(int dpVal) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.bottomMargin = dp(dpVal);
        return lp;
    }

    private int dp(int v) {
        return Math.round(v * getResources().getDisplayMetrics().density);
    }
}
