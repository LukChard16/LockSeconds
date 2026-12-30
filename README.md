# LockSeconds

锁屏时钟显示秒，外观与原生一致，跟随系统 12 / 24 小时制。

渲染方式复刻 LSTimeSeconds 0.0.5：只改 `_timeFormatter.dateFormat` 并调用 `_updateTimeString`，由系统自己重排；**不换字体、不覆盖文字、不设颜色**。`layoutSubviews` 里按 `(文本实测宽 + 3) / 1.2` 重算宽度并水平居中。

## 当前版本：1.0.0

- `NSTimer` 固定 1.0s 驱动，每秒把父类 `_date` 推进到当前时间后刷新；只刷新可见视图，首帧由 `viewDidAppear` / `didMoveToWindow` 立即补刷
- 0.1.5 起移除 `CADisplayLink`（它绑定屏幕刷新，锁屏下 ProMotion 在 1/10/60Hz 间切换会导致「停一秒 / 连跳两秒」）
- 1.0.0 移除全部日志写入（不再创建 / 追加任何 `.log` 文件），其余逻辑不变

目标环境：iPhone 14 Pro (iPhone15,2) / iOS 16.4.1 / roothide / arm64e。

## ⚠️ 安装提示

**先卸载 LSTimeSeconds / `com.sini921.lstimeseconds`**（会互相抢 `dateFormat` 与 `_date`），再安装本 deb（`postinst` 自动 `killall SpringBoard`）。

## 环境与依赖

- Theos（roothide 方案）
- `mobilesubstrate`
- 架构：arm64e 单架构，deb `Architecture: iphoneos-arm64e`

## 源码结构

| 文件 | 说明 |
|---|---|
| `Tweak.m` | 插件主体实现 |
| `Makefile`、`control` | Theos 构建配置与 Debian 包元信息 |
| `LockSeconds.plist` | 注入目标过滤配置 |
| `layout/DEBIAN/postinst` | 安装后重启 SpringBoard |
| `LICENSE-LSTimeSeconds.txt` | 上游 LSTimeSeconds MIT 许可 |

## 许可

渲染逻辑来自 LSTimeSeconds（b4db1r3 & SINI，MIT），见 `LICENSE-LSTimeSeconds.txt`。

## 构建

在配置好 Theos 与 roothide 工具链的环境下执行：

```bash
make FINALPACKAGE=1
```
