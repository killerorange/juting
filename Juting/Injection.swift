import Foundation

/// 注入网站的清理脚本（documentStart 注入，MutationObserver 持续生效，抗 SPA 换页）。
///
/// 只做界面清理，不抓取音频、不绕过任何付费/VIP：
/// - 隐藏网站自带五栏底栏（原生底栏只有听书/我）
/// - 隐藏「下载APP」、影视/短剧/聊天入口（含我页的看影视记录/看短剧记录/聊天中心）
/// - 抑制「公告/收藏本站/截图保存」弹窗
/// - 给网页播放器补 MediaSession 信息，锁屏控制中心尽量有标题和播放/暂停
///
/// 匹配原则：按链接 href 和精确文字匹配，不写死易变的 class 名；
/// 文字入口只认完整相等的小元素，避免误删听书记录/收藏/订阅。
enum InjectionScript {
    static let source = #"""
    (function () {
      if (window.__jutingInstalled) return;
      window.__jutingInstalled = true;

      var BLOCKED = ['/movie', '/short-drama', '/chat'];
      // 精确文字命中才隐藏的入口（完整相等，不用包含匹配，防误删）。
      var HIDE_TEXTS = ['下载APP', '下载 App', '下载app',
                        '看影视记录', '看短剧记录', '聊天中心',
                        '影视', '短剧', '聊天'];
      var TAB_WORDS = ['听书', '影视', '短剧', '聊天', '我的'];

      function hide(el) {
        if (!el || el === document.body || el === document.documentElement) return;
        el.setAttribute('data-juting-hide', '1');
        el.style.setProperty('display', 'none', 'important');
      }

      function textOf(el) {
        return (el && el.textContent ? el.textContent : '').replace(/\s+/g, ' ').trim();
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

      function hideBlockedLinks() {
        var links = document.querySelectorAll('a[href]');
        for (var i = 0; i < links.length; i++) {
          if (isBlockedHref(links[i].getAttribute('href'))) hide(entryContainer(links[i]));
        }
      }

      function hideTextEntries() {
        var nodes = document.querySelectorAll('a, button, li, div, span, p');
        for (var i = 0; i < nodes.length; i++) {
          var el = nodes[i];
          if (el.getAttribute('data-juting-hide')) continue;
          if (el.children.length > 3) continue;
          var t = textOf(el);
          if (HIDE_TEXTS.indexOf(t) === -1) continue;
          var r = el.getBoundingClientRect();
          // 入口都是小块；大块同名文字多半是正文，不动。
          if (r.height > 90 || r.width > window.innerWidth * 0.92) continue;
          hide(entryContainer(el));
        }
      }

      // 网站五栏底栏：固定在底部、横贯全宽、同时含多个栏目标签的容器。
      function hideSiteTabBar() {
        var candidates = document.querySelectorAll('nav, footer, div');
        for (var i = 0; i < candidates.length; i++) {
          var el = candidates[i];
          if (el.getAttribute('data-juting-hide')) continue;
          if (el.children.length === 0 || el.children.length > 10) continue;
          var t = textOf(el);
          if (t.length > 40) continue;
          var hits = 0;
          for (var j = 0; j < TAB_WORDS.length; j++) {
            if (t.indexOf(TAB_WORDS[j]) !== -1) hits++;
          }
          if (hits < 3) continue;
          var style = window.getComputedStyle(el);
          if (style.position !== 'fixed' && style.position !== 'sticky') continue;
          var r = el.getBoundingClientRect();
          if (r.width < window.innerWidth * 0.8) continue;
          if (r.height === 0 || r.height > 130) continue;
          if (window.innerHeight - r.bottom > 4) continue;
          hide(el);
        }
      }

      // 公告弹窗：固定定位的大层 + 特征文字（公告 + 收藏本站/截图保存/永久官网）。
      function hideAnnouncement() {
        var nodes = document.querySelectorAll('div, section, aside');
        for (var i = 0; i < nodes.length; i++) {
          var el = nodes[i];
          if (el.getAttribute('data-juting-hide')) continue;
          if (el.children.length > 20) continue;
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
            navigator.mediaSession.metadata = new MediaMetadata({
              title: document.title || '橘听',
              artist: '橘听'
            });
          } else if (meta.artist === '橘听' && document.title && meta.title !== document.title) {
            // 只更新我们自己设的标题，不覆盖网站设的章节信息。
            navigator.mediaSession.metadata = new MediaMetadata({
              title: document.title,
              artist: '橘听'
            });
          }
          var firstAudio = function () { return document.querySelector('audio'); };
          navigator.mediaSession.setActionHandler('play', function () {
            var a = firstAudio(); if (a) a.play();
          });
          navigator.mediaSession.setActionHandler('pause', function () {
            var a = firstAudio(); if (a) a.pause();
          });
        } catch (e) {}
      }

      var timer = null;
      function clean() {
        try {
          hideSiteTabBar();
          hideBlockedLinks();
          hideTextEntries();
          hideAnnouncement();
          setupMediaSession();
        } catch (e) {}
      }
      function schedule() {
        if (timer) return;
        timer = setTimeout(function () { timer = null; clean(); }, 250);
      }
      window.__jutingClean = clean;

      function startObserver() {
        if (!document.documentElement) { setTimeout(startObserver, 50); return; }
        var observer = new MutationObserver(schedule);
        observer.observe(document.documentElement, { childList: true, subtree: true });
        clean();
      }
      startObserver();
      document.addEventListener('DOMContentLoaded', clean);
      window.addEventListener('load', clean);

      // SPA 路由变化后补扫。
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
