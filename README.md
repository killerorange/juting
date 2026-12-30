# 橘听

把听友听书网站（tingyouba.com）装进自用 iOS App，与「橘读」成对。

- 原生底栏只有 **听书 / 我** 两项：听书 = `/listening`，我 = `/me`
- 网站自带五栏、「下载APP」、影视/短剧/聊天入口在 App 内隐藏，公告弹窗抑制
- 两栏共享登录态（默认 WKWebsiteDataStore），切栏不重载、不打断播放
  （WKWebView 实例由模型长期持有，不随视图重建销毁）
- 下拉刷新、左右滑返回、橙色加载进度条、断网错误页 + 重试
- 后台/锁屏播放：AVAudioSession `.playback` + `UIBackgroundModes: audio`
  + MediaSession 注入兜底；网页音频后台是否稳定以真机验收为准
- 不抓取音频流，不绕过 VIP/付费；内容与账号都在网站一侧

## 构建

GitHub Actions（`macos-26-intel`）云端构建未签名 IPA：
手动触发 `workflow_dispatch`，或推 `v*` 标签自动发 Release。

产物：`Juting-unsigned.ipa`，用 SideStore / LiveContainer 自签安装。
免费自签名额已满时默认放 LiveContainer 内运行。

- Bundle ID：`com.killerorange.juting`
- 部署目标：iOS 17.0
- 版本：1.0.0 (1)
