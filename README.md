# 橘听

原生听书软件，底栏只有「听书 / 我」，数据来源 tingyouba 听友源（直连官方接口，无需登录）。

- 听书：搜索、榜单/评书/小说分类、章节播放、倍速、睡眠定时、后台与锁屏播放
- 我：书架、听书历史、听书数据、外观模式、清理缓存、免责声明

未签名 IPA 由 GitHub Actions 构建（workflow_dispatch / tag v*），自签安装。

基于开源项目 [tangxl00/tingshu](https://github.com/tangxl00/tingshu)（MIT 协议，署名见 LICENSE）改造：
单源锁定听友，移除多音源入口、更新检测与远程配置，界面按简约液态玻璃风格收口。
仓库中仍留有其他音源的死代码文件，未被调用。
