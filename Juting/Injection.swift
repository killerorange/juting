import Foundation

/// 注入网站的清理脚本（documentStart 注入，MutationObserver 增量扫描，抗 SPA 换页）。
///
/// 只做界面清理，不抓取音频、不绕过任何付费/VIP：
/// - 隐藏网站自带五栏底栏（原生底栏只有听书/我）
/// - 隐藏「下载APP」、影视/短剧/聊天入口（含我页的看影视记录/看短剧记录/聊天中心）
/// - 抑制「公告/收藏本站/截图保存」弹窗
/// - 网页播放/暂停时通知原生激活/释放音频会话（锁屏不断播）
/// - 网站没设 MediaSession 时补标题，设了就不动它的控制逻辑
///
/// 匹配原则：按链接 href 和精确文字匹配，不写死易变的 class 名；
/// 「影视/短剧/聊天」这类通用词只认链接/按钮入口，不泛扫正文，防误删书名分类；
/// 扫描以新增节点为范围增量进行，长章节列表不做全 DOM 反复遍历。
enum InjectionScript {
    static let source = #"""
    (function () {
      if (window.__jutingInstalled) return;
      window.__jutingInstalled = true;

      var BLOCKED = ['/movie', '/short-drama', '/chat'];
      // 通用词只在可点击入口（链接/按钮）里精确命中才隐藏。
      var HIDE_CLICK_TEXTS = ['下载APP', '下载 App', '下载app', '影视', '短剧', '聊天'];
      // 指向性明确的入口名可以在列表项/小块里命中。
      var HIDE_ENTRY_TEXTS = ['看影视记录', '看短剧记录', '聊天中心'];
      var TAB_WORDS = ['听书', '影视', '短剧', '聊天', '我的'];

      function hide(el) {
        if (!el || el === document.body || el === document.documentElement) return;
        el.setAttribute('data-juting-hide', '1');
        el.style.setProperty('display', 'none', 'important');
      }

      function textOf(el) {
        return (el && el.textContent ? el.textContent : '').replace(/\s+/g, ' ').trim();
      }

      // 在 root 范围内收集匹配 selector 的元素（含 root 本身）。
      function collect(root, selector) {
        var out = [];
        if (!root || root.nodeType !== 1) return out;
        if (root.matches && root.matches(selector)) out.push(root);
        var found = root.querySelectorAll ? root.querySelectorAll(selector) : [];
        for (var i = 0; i < found.length; i++) out.push(found[i]);
        return out;
      }

      function isBlockedHref(href) {
        if (!href) return false;
        try {
          var u = new URL(href, location.href);
          if (u.hostname !== location.hostname) return false;
          for (var i = 0; i < BLOCKED.length; i++) {
            if (u.pathname === BLOCKED[i] || u.pathname.indexOf(BLOCKED[i] + '/') === 0) return true;
          }
        } catch (e) {}
        return false;
      }

      // 从命中元素向上找到可整块隐藏的入口容器（链接/按钮/列表项），
      // 但父级文字明显更多时停下，避免连带隐藏相邻入口。
      function entryContainer(el) {
        var node = el;
        for (var i = 0; i < 4 && node && node.parentElement; i++) {
          var parent = node.parentElement;
          var tag = parent.tagName;
          if (tag === 'A' || tag === 'BUTTON' || tag === 'LI') { node = parent; continue; }
          if (textOf(parent) === textOf(el) && parent.children.length <= 3) { node = parent; continue; }
          break;
        }
        return node;
      }

      function hideBlockedLinks(root) {
        var links = collect(root, 'a[href]');
        for (var i = 0; i < links.length; i++) {
          if (isBlockedHref(links[i].getAttribute('href'))) hide(entryContainer(links[i]));
        }
      }

      function hideTextEntries(root) {
        var nodes = collect(root, 'a, button, li, div, span, p');
        for (var i = 0; i < nodes.length; i++) {
          var el = nodes[i];
          if (el.getAttribute('data-juting-hide')) continue;
          if (el.children.length > 3) continue;
          // 子树太大的先跳过，避免对整页容器算 textContent。
          if (el.getElementsByTagName('*').length > 6) continue;
          var t = textOf(el);
          var clickable = el.tagName === 'A' || el.tagName === 'BUTTON';
          var hit = HIDE_ENTRY_TEXTS.indexOf(t) !== -1 ||
                    (clickable && HIDE_CLICK_TEXTS.indexOf(t) !== -1) ||
                    ((el.tagName === 'LI' || el.tagName === 'DIV') &&
                     (t === '下载APP' || t === '下载 App' || t === '下载app'));
          if (!hit) continue;
          var r = el.getBoundingClientRect();
          // 入口都是小块；大块同名文字多半是正文，不动。
          if (r.height > 90 || r.width > window.innerWidth * 0.92) continue;
          hide(entryContainer(el));
        }
      }

      // 网站五栏底栏：固定在底部、横贯全宽、同时含多个栏目标签的容器。
      // 先用几何条件筛，再算文字；含 audio 的是播放器栏，绝不隐藏。
      function hideSiteTabBar(root) {
        var candidates = collect(root, 'nav, footer, div');
        for (var i = 0; i < candidates.length; i++) {
          var el = candidates[i];
          if (el.getAttribute('data-juting-hide')) continue;
          if (el.children.length === 0 || el.children.length > 10) continue;
          var r = el.getBoundingClientRect();
          if (r.width < window.innerWidth * 0.8) continue;
          if (r.height === 0 || r.height > 130) continue;
          if (window.innerHeight - r.bottom > 4) continue;
          var style = window.getComputedStyle(el);
          if (style.position !== 'fixed' && style.position !== 'sticky') continue;
          if (el.querySelector && el.querySelector('audio')) continue;
          var t = textOf(el);
          if (t.length > 40) continue;
          var hits = 0;
          for (var j = 0; j < TAB_WORDS.length; j++) {
            if (t.indexOf(TAB_WORDS[j]) !== -1) hits++;
          }
          if (hits < 3) continue;
          hide(el);
        }
      }

      // 公告弹窗：固定定位的大层 + 特征文字（公告 + 收藏本站/截图保存/永久官网）。
      function hideAnnouncement(root) {
        var nodes = collect(root, 'div, section, aside');
        for (var i = 0; i < nodes.length; i++) {
          var el = nodes[i];
          if (el.getAttribute('data-juting-hide')) continue;
          if (el.children.length > 20) continue;
          if (el.getElementsByTagName('*').length > 40) continue;
          var t = textOf(el);
          if (t.length > 600) continue;
          if (t.indexOf('公告') === -1) continue;
          if (t.indexOf('收藏本站') === -1 && t.indexOf('截图保存') === -1 &&
              t.indexOf('永久官网') === -1 && t.indexOf('避免走失') === -1) continue;
          // 向上找固定/绝对定位的弹窗容器；找不到就只隐藏命中块本身。
          var node = el, found = null;
          for (var k = 0; k < 6 && node && node !== document.body; k++) {
            var pos = window.getComputedStyle(node).position;
            if (pos === 'fixed' || pos === 'absolute') { found = node; break; }
            node = node.parentElement;
          }
          hide(found || el);
          // 弹窗常锁滚动，解开。
          if (document.body) document.body.style.removeProperty('overflow');
          if (document.documentElement) document.documentElement.style.removeProperty('overflow');
        }
      }

      var mediaSessionOwned = false;
      function setupMediaSession() {
        try {
          var audios = document.querySelectorAll('audio');
          for (var i = 0; i < audios.length; i++) {
            audios[i].setAttribute('playsinline', '');
            audios[i].setAttribute('webkit-playsinline', '');
          }
          if (!('mediaSession' in navigator)) return;
          var meta = navigator.mediaSession.metadata;
          if (!meta) {
            // 网站没设才补，并且只补一次、只设自己的播放/暂停；
            // 网站设了就不碰它的切集等控制逻辑。
            navigator.mediaSession.metadata = new MediaMetadata({
              title: document.title || '橘听',
              artist: '橘听'
            });
            if (!mediaSessionOwned) {
              mediaSessionOwned = true;
              var firstAudio = function () { return document.querySelector('audio'); };
              navigator.mediaSession.setActionHandler('play', function () {
                var a = firstAudio(); if (a) a.play();
              });
              navigator.mediaSession.setActionHandler('pause', function () {
                var a = firstAudio(); if (a) a.pause();
              });
            }
          } else if (meta.artist === '橘听' && document.title && meta.title !== document.title) {
            // 只更新我们自己设的标题，不覆盖网站设的章节信息。
            navigator.mediaSession.metadata = new MediaMetadata({
              title: document.title,
              artist: '橘听'
            });
          }
        } catch (e) {}
      }

      // 播放状态桥：通知原生激活/释放音频会话。暂停延迟 1 秒再报，
      // 切章时短暂的 pause/play 不会反复抢放会话。
      var pauseTimer = null;
      function postAudioState(state) {
        try {
          if (window.webkit && window.webkit.messageHandlers &&
              window.webkit.messageHandlers.jutingAudio) {
            window.webkit.messageHandlers.jutingAudio.postMessage(state);
          }
        } catch (e) {}
      }
      document.addEventListener('play', function (e) {
        if (!e.target || e.target.tagName !== 'AUDIO') return;
        if (pauseTimer) { clearTimeout(pauseTimer); pauseTimer = null; }
        postAudioState('playing');
        setupMediaSession();
      }, true);
      document.addEventListener('pause', function (e) {
        if (!e.target || e.target.tagName !== 'AUDIO') return;
        if (pauseTimer) clearTimeout(pauseTimer);
        pauseTimer = setTimeout(function () {
          pauseTimer = null;
          postAudioState('paused');
        }, 1000);
      }, true);

      function cleanRoot(root) {
        hideSiteTabBar(root);
        hideBlockedLinks(root);
        hideTextEntries(root);
        hideAnnouncement(root);
      }
      function clean() {
        try {
          if (document.body) cleanRoot(document.body);
          setupMediaSession();
        } catch (e) {}
      }
      window.__jutingClean = clean;

      // 增量扫描：只处理新增节点所在子树，500ms 节流合并。
      var pendingRoots = [];
      var timer = null;
      function scheduleRoots(roots) {
        for (var i = 0; i < roots.length; i++) pendingRoots.push(roots[i]);
        if (timer) return;
        timer = setTimeout(function () {
          timer = null;
          var roots = pendingRoots;
          pendingRoots = [];
          try {
            // 新增节点太多说明整页重渲染，直接全量扫一次更划算。
            if (roots.length > 60) { clean(); return; }
            for (var i = 0; i < roots.length; i++) {
              if (roots[i].isConnected) cleanRoot(roots[i]);
            }
          } catch (e) {}
        }, 500);
      }

      function startObserver() {
        if (!document.documentElement) { setTimeout(startObserver, 50); return; }
        var observer = new MutationObserver(function (mutations) {
          var roots = [];
          for (var i = 0; i < mutations.length; i++) {
            var added = mutations[i].addedNodes;
            for (var j = 0; j < added.length; j++) {
              if (added[j].nodeType === 1) roots.push(added[j]);
            }
          }
          if (roots.length) scheduleRoots(roots);
        });
        observer.observe(document.documentElement, { childList: true, subtree: true });
        clean();
      }
      startObserver();
      document.addEventListener('DOMContentLoaded', clean);
      window.addEventListener('load', clean);

      // SPA 路由变化后全量补扫一次（换页频率低，成本可接受）。
      ['pushState', 'replaceState'].forEach(function (name) {
        var original = history[name];
        history[name] = function () {
          var result = original.apply(this, arguments);
          setTimeout(clean, 300);
          return result;
        };
      });
      window.addEventListener('popstate', function () { setTimeout(clean, 300); });
      window.addEventListener('hashchange', function () { setTimeout(clean, 300); });
    })();
    """#
}
