# ssts 文稿浮层 dylib

给随身听书 iOS 版（自签 IPA）加一层文稿浮层。**不越狱，不碰 SwiftUI**。

```
src/Tweak.m                 全部逻辑（零 swizzle，只用公开 API 轮询）
.github/workflows/build.yml 在 GitHub macOS runner 上编译 + 注入 + ad-hoc 签名
```

## 它是怎么工作的

| 数据 | 来源 |
|---|---|
| 书名 / 集名 / 时长 / 播放位置 | `MPNowPlayingInfoCenter.nowPlayingInfo`（同进程可读，宿主为后台播放必然设置） |
| 文稿 | 插件写下的 `script_<itemId>.json`（由 ScriptTest 插件在起播回调里生成） |

浮层是独立 `UIWindow`，`userInteractionEnabled = NO`，事件全部穿透给宿主，**不会挡住任何按钮**。

## 一次性准备

1. GitHub 账号，建一个仓库（第一版不含敏感串，**用 public 最省事**：macOS runner 在公开仓库免费且不计分钟数）。
2. 签名工具：**全能签**（你就用这个）或 [Sideloadly](https://sideloadly.io/)。
3. 一个可用证书。免费 Apple ID 也能签，代价是 7 天过期、每账号限 3 个 App。
4. 手机用 USB 连一次电脑，点「信任」。

## 与原版共存

同一个 bundle id 只能存在一份，所以想「原版留着、改版另装一个」，必须改包名。这个 IPA 改包名是**安全的**，实测过：

| 检查项 | 结果 |
|---|---|
| App Group（`group.*`） | 无 |
| URL Scheme（`CFBundleURLTypes`） | 无 |
| 内嵌 Extension / Frameworks | 无 |
| 二进制里硬编码 `com.wang.ssts` | 0 处 |
| Keychain 存取（`SecItemAdd` 等） | 无 |

所以改包名后就是两个完全独立的 App：各自沙箱、各自书架、各自插件。代价是**克隆版是全新环境**——书架为空、要重新导入插件、之前的播放进度不带过来。

构建会产出两个 IPA：

```
ssts-5.8.1-injected.ipa         原 bundle id（com.wang.ssts），会覆盖原版
ssts-5.8.1-injected-clone.ipa   改包名（com.wang.ssts.doc），可与原版同时安装
```

**测试期请用 clone 版**，原版和它的书库、插件一点不受影响。

## 先验证共存（不用等构建）

`dist/ssts-5.8.1-clone.ipa` 是**原版 5.8.1 只改了包名、没有注入任何东西**的包。它的唯一用途是提前回答「全能签能不能让两个同源 App 并存」，跟 dylib 无关。

步骤：全能签导入 → 选证书 → **不开注入** → 签名安装 → 回到桌面看是不是多了「随身听书·测试」，原版还在、能正常打开。

- 两个都在、都能启动 → 共存这条路成立，后面 clone 版注入包照同样方式装就行
- 装的时候提示「已被替换」或原版消失 → 说明全能签没认包里改过的 bundle id，改成在签名界面手动填 `com.wang.ssts.doc`
- 签名直接失败 → 是证书/配额问题，跟包无关，先换证书

## 步骤

### 1. 上传代码

在这个目录里执行（替换成你的仓库地址）：

```bash
git init
git add .
git commit -m "init ssts doc overlay"
git branch -M main
git remote add origin git@github.com:<你的账号>/ssts-tweak.git
git push -u origin main
```

### 2. 跑构建

仓库页面 → **Actions** → 左侧 *Build dylib* → 右侧 **Run workflow**。

一次大约 2–4 分钟。跑完在 Artifacts 里下载 **ssts-injected**，解压得到：

```
ssts-5.8.1-injected.ipa          原包名，覆盖安装用
ssts-5.8.1-injected-clone.ipa    改包名，共存安装用（测试期用这个）
libsstsdoc.dylib                 单独一份，备用
```

### 3. 签名安装（全能签）

1. 全能签 → **导入** IPA（选 `ssts-5.8.1-injected-clone.ipa`）
2. 选你的证书
3. **不要开「注入 dylib / 插件 / 动态库」之类的开关** —— IPA 里已经注好了，重复注入会加两条 `LC_LOAD_DYLIB`，启动即崩
4. 不要在全能签里再改包名（clone 版已经改好；手动再改一次没有意义）
5. 开始签名 → 安装

装完首次打开会被拦：*设置 → 通用 → VPN与设备管理 → 信任你的证书*。

装好后桌面上会多一个**「随身听书·测试」**，原版「随身听书」还在，两者互不影响。

### 4. 验证

打开 App 播一集，看浮层（屏幕下方 60% 位置）：

| 现象 | 说明 |
|---|---|
| 出现「等待播放信息…」 | dylib 已加载，但还没拿到 nowPlayingInfo |
| 出现书名 + 集名 + 时间 | 数据通路成立 ✅ |
| 时间不随播放走 | nowPlayingInfo 没刷新，需要改取时间的方式 |
| 有「文稿 xx/xxx」和 ▶ 高亮行 | 插件也通了 ✅ |
| 完全没有浮层 | dylib 没加载，看下面「排查」 |

## 排查

**App 一打开就闪退** —— 注入出了问题。用 `idevicesyslog`（libimobiledevice）抓崩溃日志，重点看是不是 `Library not loaded`（dylib 路径不对）或签名不匹配。自签的开发证书默认带 `get-task-allow`，可以直接附调试器。

**浮层不出现但 App 正常** —— dylib 加载了但 `SDSetup` 没跑通。常见原因是启动 2 秒时还没有 foregroundActive 的 `UIWindowScene`（App 还停在启动图）。`SDSetup` 自带 1 秒重试，若仍不行，把 `SDEntry` 里的 2.0 改成 4.0。

**文稿一直「未就绪」** —— 插件没写缓存。去插件的「日志」看有没有「文稿已缓存」。注意 `SDFindLatestScript` 是递归搜索，深度上限 12 层、最多扫 4000 个目录，如果宿主的缓存目录更深就会漏，届时把它固定成实测路径。

## 已知限制

- 只对走 `AVPlayer` 的格式有效。WMA 走 App 自带的 `WmaDecoder`，不经过 `AVPlayer`，但本项目读的是 `nowPlayingInfo` 而不是播放器实例，所以 **WMA 也能正常显示**（文稿仍由插件按当前集 ID 提供）。
- 免费证书 7 天过期，重签要重走第 3 步（IPA 不用重新构建，Artifacts 长期可下载）。
- App 升级后必须重新注入一次（换 release 地址 + 重跑 workflow）。
