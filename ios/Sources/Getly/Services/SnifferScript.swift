import Foundation

public enum SnifferScript {
    public static let messageHandlerName = "getlySniffer"

    /// Injected into WKWebView at documentStart across all frames.
    /// Captures fetch/XHR media requests, HTML5 <video>/<audio> elements, downloadable links, and large images.
    public static let injectionSource = #"""
(function () {
  "use strict";
  if (window.__GETLY_IOS_SNIFFER_INSTALLED__) return;
  window.__GETLY_IOS_SNIFFER_INSTALLED__ = true;

  var seen = Object.create(null);
  var mediaExtRegex = /\.(mp4|m4v|mov|webm|mkv|m3u8|mpd|ts|flv|mp3|m4a|aac|flac|ogg|wav|opus|pdf|zip|rar|7z|epub|docx?|xlsx?|pptx?|ipa|dmg|iso)(?:$|\?|#)/i;
  var imageExtRegex = /\.(jpe?g|png|webp|gif|heic|avif)(?:$|\?|#)/i;

  function isJunkOrFragment(url, mime) {
    var lower = String(url || "").toLowerCase();
    var m = String(mime || "").toLowerCase();
    var noFrag = lower.split("#")[0];
    var pageNoFrag = (window.location.href || "").toLowerCase().split("#")[0];
    if (noFrag && pageNoFrag && noFrag === pageNoFrag) return true;
    if (lower.indexOf("blob:") === 0 || lower.indexOf("data:") === 0 || lower.indexOf("javascript:") === 0) return true;
    if (lower.indexOf("googlevideo.com/videoplayback") !== -1) {
      if (lower.indexOf("range=") !== -1 || lower.indexOf("rbuf=") !== -1) return true;
    }
    if (noFrag.indexOf("youtube.com/") !== -1 || noFrag.indexOf("youtu.be/") !== -1) {
      if (
        noFrag.indexOf("/watch") !== -1 ||
        noFrag.indexOf("/shorts") !== -1 ||
        noFrag.indexOf("/live") !== -1 ||
        noFrag.indexOf("/channel") !== -1 ||
        noFrag.indexOf("/@") !== -1 ||
        noFrag === "https://m.youtube.com/" ||
        noFrag === "https://www.youtube.com/"
      ) {
        return true;
      }
    }
    if (/\.(m4s|vtt|srt|html?|jsx?|css|json)(?:$|\?|#)/i.test(lower)) return true;
    if (
      m.indexOf("text/html") !== -1 ||
      m.indexOf("application/javascript") !== -1 ||
      m.indexOf("text/javascript") !== -1 ||
      m.indexOf("text/css") !== -1 ||
      m.indexOf("application/json") !== -1 ||
      m.indexOf("text/vtt") !== -1
    ) {
      return true;
    }
    return false;
  }

  function postResource(payload) {
    try {
      if (!payload || !payload.url) return;
      var url = String(payload.url);
      if (url.indexOf("http://") !== 0 && url.indexOf("https://") !== 0) return;
      if (isJunkOrFragment(url, payload.mimeType || "")) return;

      var key = url.split("#")[0];
      var sig = key + "|" + (payload.contentLength || "") + "|" + (payload.mimeType || "");
      if (seen[sig]) return;
      seen[sig] = true;

      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.getlySniffer;
      if (handler) {
        handler.postMessage({
          url: url,
          title: payload.title || document.title || "",
          mimeType: payload.mimeType || "",
          contentLength: payload.contentLength || 0,
          category: payload.category || "",
          sourceKind: payload.sourceKind || "dom",
          referer: window.location.href || ""
        });
      }
    } catch (_) {}
  }

  function resolveURL(raw) {
    try {
      var trimmed = String(raw || "").trim();
      if (!trimmed || trimmed.charAt(0) === "#") return "";
      var lower = trimmed.toLowerCase();
      if (lower.indexOf("blob:") === 0 || lower.indexOf("data:") === 0 || lower.indexOf("javascript:") === 0) {
        return "";
      }
      return new URL(trimmed, window.location.href).href;
    } catch (_) {
      return "";
    }
  }

  function looksDownloadable(url, mime) {
    var m = (mime || "").toLowerCase();
    if (
      m.indexOf("video/") === 0 ||
      m.indexOf("audio/") === 0 ||
      m.indexOf("mpegurl") !== -1 ||
      m.indexOf("dash+xml") !== -1 ||
      m.indexOf("application/pdf") !== -1 ||
      m.indexOf("application/zip") !== -1 ||
      m.indexOf("application/octet-stream") !== -1
    ) {
      return true;
    }
    return mediaExtRegex.test(url);
  }

  // 1. Hook fetch()
  if (typeof window.fetch === "function") {
    var origFetch = window.fetch;
    window.fetch = function (input, init) {
      var reqUrl = "";
      try {
        reqUrl = typeof input === "string" ? input : (input && input.url ? input.url : "");
        reqUrl = resolveURL(reqUrl);
        if (reqUrl && looksDownloadable(reqUrl, "")) {
          postResource({ url: reqUrl, sourceKind: "fetch" });
        }
      } catch (_) {}

      return origFetch.apply(this, arguments).then(function (resp) {
        try {
          var finalUrl = (resp && resp.url) ? resp.url : reqUrl;
          var ct = (resp && resp.headers && resp.headers.get("content-type")) || "";
          var cl = parseInt((resp && resp.headers && resp.headers.get("content-length")) || "0", 10) || 0;
          if (finalUrl && looksDownloadable(finalUrl, ct)) {
            postResource({
              url: finalUrl,
              mimeType: ct,
              contentLength: cl,
              sourceKind: "fetch"
            });
          }
        } catch (_) {}
        return resp;
      });
    };
  }

  // 2. Hook XMLHttpRequest
  if (typeof window.XMLHttpRequest === "function") {
    var origOpen = XMLHttpRequest.prototype.open;
    var origSend = XMLHttpRequest.prototype.send;

    XMLHttpRequest.prototype.open = function (method, url) {
      try {
        this.__getlyUrl = resolveURL(url);
      } catch (_) {}
      return origOpen.apply(this, arguments);
    };

    XMLHttpRequest.prototype.send = function () {
      try {
        var xhr = this;
        if (xhr.__getlyUrl && looksDownloadable(xhr.__getlyUrl, "")) {
          postResource({ url: xhr.__getlyUrl, sourceKind: "xhr" });
        }
        xhr.addEventListener("load", function () {
          try {
            var u = xhr.responseURL || xhr.__getlyUrl;
            var ct = xhr.getResponseHeader("content-type") || "";
            var cl = parseInt(xhr.getResponseHeader("content-length") || "0", 10) || 0;
            if (u && looksDownloadable(u, ct)) {
              postResource({
                url: u,
                mimeType: ct,
                contentLength: cl,
                sourceKind: "xhr"
              });
            }
          } catch (_) {}
        });
      } catch (_) {}
      return origSend.apply(this, arguments);
    };
  }

  // 3. Hook HTMLMediaElement play()
  if (typeof HTMLMediaElement === "function") {
    var origPlay = HTMLMediaElement.prototype.play;
    HTMLMediaElement.prototype.play = function () {
      try {
        var src = this.currentSrc || this.src || "";
        var resolved = resolveURL(src);
        var isAudio = (this.tagName || "").toLowerCase() === "audio";
        if (resolved) {
          postResource({
            url: resolved,
            category: isAudio ? "audio" : "video",
            sourceKind: "player"
          });
        }
      } catch (_) {}
      return origPlay.apply(this, arguments);
    };
  }

  // 4. DOM Scanner (video, audio, source, downloadable links, large images)
  function scanDOM() {
    try {
      var mediaNodes = document.querySelectorAll("video, audio, source");
      for (var i = 0; i < mediaNodes.length; i++) {
        var el = mediaNodes[i];
        var raw = el.currentSrc || el.src || el.getAttribute("src") || "";
        var abs = resolveURL(raw);
        if (!abs) continue;
        var tag = (el.tagName || "").toLowerCase();
        var parentTag = (el.parentElement && el.parentElement.tagName || "").toLowerCase();
        var cat = (tag === "audio" || parentTag === "audio") ? "audio" : "video";
        postResource({ url: abs, category: cat, sourceKind: "dom" });
      }

      var anchors = document.querySelectorAll("a[href]");
      for (var j = 0; j < anchors.length; j++) {
        var a = anchors[j];
        var href = resolveURL(a.getAttribute("href") || "");
        if (!href) continue;
        if (a.hasAttribute("download") || mediaExtRegex.test(href)) {
          var linkText = (a.textContent || "").trim();
          postResource({
            url: href,
            title: linkText || document.title || "",
            sourceKind: "link"
          });
        }
      }

      var imgs = document.querySelectorAll("img[src]");
      for (var k = 0; k < imgs.length && k < 150; k++) {
        var img = imgs[k];
        var nw = img.naturalWidth || img.width || 0;
        var nh = img.naturalHeight || img.height || 0;
        if ((nw > 0 && nw < 120) || (nh > 0 && nh < 120)) continue;
        var imgUrl = resolveURL(img.currentSrc || img.src || "");
        if (!imgUrl) continue;
        if (imageExtRegex.test(imgUrl) || nw >= 200) {
          postResource({
            url: imgUrl,
            title: img.alt || "",
            category: "image",
            sourceKind: "image"
          });
        }
      }
    } catch (_) {}
  }

  window.__getlyRescan = function () {
    scanDOM();
    return Object.keys(seen).length;
  };

  var scanTimer = null;
  function scheduleScan() {
    if (scanTimer) return;
    scanTimer = setTimeout(function () {
      scanTimer = null;
      scanDOM();
    }, 650);
  }

  document.addEventListener("DOMContentLoaded", function () {
    scanDOM();
    if (typeof MutationObserver === "function" && document.body) {
      var observer = new MutationObserver(scheduleScan);
      observer.observe(document.body, { childList: true, subtree: true, attributes: true, attributeFilter: ["src", "href"] });
    }
  });

  window.addEventListener("load", scanDOM);
})();
"""#

    /// Extracts readable article/page text and formats it cleanly as Markdown.
    public static let extractArticleScript = #"""
(function () {
  var title = (document.title || "Pagina").trim();
  var root = document.querySelector("article") || document.querySelector("main") || document.querySelector("[role='main']") || document.body;
  if (!root) {
    return { title: title, markdown: "# " + title + "\n\n" };
  }

  var clone = root.cloneNode(true);
  var junk = clone.querySelectorAll("script, style, nav, footer, header, aside, noscript, iframe, svg, form, button");
  for (var i = 0; i < junk.length; i++) {
    junk[i].remove();
  }

  var blocks = clone.querySelectorAll("h1, h2, h3, h4, p, li, pre, blockquote");
  var lines = ["# " + title, "", "Fonte: " + window.location.href, ""];
  var seenLines = Object.create(null);

  for (var j = 0; j < blocks.length; j++) {
    var el = blocks[j];
    var txt = (el.innerText || el.textContent || "").replace(/\s+/g, " ").trim();
    if (!txt || seenLines[txt]) continue;
    seenLines[txt] = true;

    var tag = el.tagName.toUpperCase();
    if (tag === "H1") lines.push("# " + txt, "");
    else if (tag === "H2") lines.push("## " + txt, "");
    else if (tag === "H3" || tag === "H4") lines.push("### " + txt, "");
    else if (tag === "LI") lines.push("- " + txt);
    else if (tag === "BLOCKQUOTE") lines.push("> " + txt, "");
    else if (tag === "PRE") lines.push("```", txt, "```", "");
    else lines.push(txt, "");
  }

  if (lines.length <= 4) {
    var rawText = (clone.innerText || "").trim();
    lines.push(rawText);
  }

  return { title: title, markdown: lines.join("\n") };
})();
"""#

    public static let extractYouTubePlayerResponseScript = "JSON.stringify(window.ytInitialPlayerResponse || null)"
}
