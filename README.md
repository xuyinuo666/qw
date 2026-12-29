# Wework Snatch（企业微信抢红包 · iOS）

基于 [MyWeWork](https://github.com/doge1024/MyWeWork) 思路，适配**企业微信 5.0.16**（BundleID `com.tencent.ww`，Build `243893`）。

核心原理：免越狱注入 dylib → hook 红包领取方法 → 不等红包窗口弹出来，数据到位就直接拆红包。

全程在 **GitHub Actions** 上编译/注入/重签名，本机无需 Xcode。

---

## 前置条件

| 项 | 说明 |
|---|---|
| 脱壳 IPA | 企业微信 5.0.16 已脱壳（本仓库分析用的就是 `企业微信_5.0.16.ipa`） |
| 未越狱 iPhone | 系统 ≥ iOS 15.0 |
| Apple 证书 | `.p12`（含密码）+ `.mobileprovision` 描述文件，且描述文件覆盖你的设备 UDID |
| GitHub 仓库 | 本仓库已含全部代码 |

## 分析结论（2025-12，5.0.16）

已对脱壳二进制做静态分析，旧版 MyWeWork 依赖的 hook 点**全部存在**：

| hook 目标 | 符号 | 状态 |
|---|---|---|
| 红包气泡 | `WWKConversationRedEnvelopesBubbleView` | ✅ 存在 |
| 气泡点击方法 | `-[WWKConversationRedEnvelopesBubbleView tony_onClickHongbaoMessage]` | ✅ 完整符号仍在 |
| 拆红包窗口 | `WWRedEnvOpenHongBaoWindow` | ✅ 存在 |
| 拆按钮 | `onOpenBtnClick:` | ✅ 存在 |
| 状态字段 | `_mHongbaoStatus`（int）、`_mOpenBtn`（UIButton）、`_mFrontContainerView`（UIImageView）、`_mHongBaoID`（NSString） | ✅ 全部存在 |
| 消息体 | `WWKMessage`、`messageItems`、`WWKMessageRedEnvelopes.hongbaoID` | ✅ 存在 |
| 详情页 | `WWRedEnvDetailViewController` | ✅ 存在 |
| 服务层 | C++ `RedEnvelopesService` + protobuf `SendGrabHongBao`/`SendUnWrapHongBao` | ✅ 新版重构，是"直接抢"的最终接口 |

**越狱检测**：存在（`_isJailbreak`、`isJailByCydiaAppExist` 等），但只针对越狱设备，未越狱设备不触发。
**dylib 注入 / 签名校验检测**：未发现明显字符串，重签名注入风险低。

---

## 使用步骤

### 1. 上传脱壳 IPA（不要 push 进 git 仓库）

IPA 有 400+MB，超过 GitHub 单文件 100MB 限制。放到 **Release 附件**：

```bash
gh release create v5.0.16 "/home/nuo/Projects/Dev/local/QW/企业微信_5.0.16.ipa" --title "企业微信 5.0.16 脱壳"
```

记下生成的直链（形如 `https://github.com/<you>/qw/releases/download/v5.0.16/企业微信_5.0.16.ipa`）。

### 2. 配置 Secrets

仓库 Settings → Secrets and variables → Actions，新增：

| Secret | 值 |
|---|---|
| `P12_BASE64` | `base64 -w0 cert.p12` 的输出 |
| `P12_PASSWORD` | 证书密码 |
| `MOBILEPROVISION_BASE64` | `base64 -w0 xxx.mobileprovision` 的输出 |
| `IPA_URL` | （可选）固定 IPA 直链，不填则每次手动输入 |

### 3. 跑 workflow

Actions → `build-ipa` → Run workflow → 填 IPA 直链 → Run。

产出：artifact `WeworkSnatch.ipa`（7 天有效，尽快下载）。

### 4. 安装到未越狱 iPhone

用 **AltStore / Sideloadly / 爱思助手** 自签安装 `WeworkSnatch.ipa`。

首次启动企微，会弹 **「Snatch 注入探测」** 窗口，列出关键类/方法/ivar 的探测结果。

---

## 阶段规划

| 阶段 | 内容 | 状态 |
|---|---|---|
| ① 探测 | 注入 `libSnatch.dylib`，弹窗确认类/方法/ivar 都在 | 当前版本 |
| ② hook | 移植 MyWeWork 的 hook 逻辑（消息识别 + 直接拆红包 + 不弹窗口） | 待探测结果 |
| ③ 加速 | 进一步 hook C++ 服务层 `SendGrabHongBao`，跳过 UI 点击链 | 待 ② 验证后 |

## 目录结构

```
.github/workflows/build.yml   # CI：编译 dylib → 注入 → 重签名 → 打包
dylib/Tweak.mm                # 探测版 dylib（后续替换为抢红包 hook）
dylib/fishhook.c/.h           # C 函数 hook 依赖（备用）
scripts/resign.sh             # 重签名脚本
```
