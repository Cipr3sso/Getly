/**
 * Getly Main-World Hook (executed via manifest.json `"world": "MAIN"`)
 * Eliminates inline <script> injection so strict-CSP pages (e.g. google.com)
 * never trigger CSP errors, while capturing detached audio/video playback and
 * relaying Click'n'Load (CNL2) form submissions over the extension bridge.
 */
(() => {
  if (window.__GETLY_MAIN_HOOK_INSTALLED__) return;
  window.__GETLY_MAIN_HOOK_INSTALLED__ = true;

  // 1. Expose Click'n'Load marker on Filecrypt domains if page scripts check it
  try {
    if (/filecrypt\./i.test(window.location.hostname || "")) {
      window.jdownloader = true;
    }
  } catch (_) {}

  // 2. HTMLMediaElement play/pause hooks for detached / in-memory players
  const notifyMedia = (type, elem) => {
    try {
      const src = elem.currentSrc || elem.src || "";
      const isAudio =
        elem.tagName.toLowerCase() === "audio" ||
        (elem.videoWidth === 0 && elem.videoHeight === 0);
      window.dispatchEvent(
        new CustomEvent("__GETLY_MEDIA_EVENT__", {
          detail: {
            type: type,
            tagName: elem.tagName.toLowerCase(),
            mediaType: isAudio ? "audio" : "video",
            src: src,
          },
        })
      );
    } catch (_) {}
  };

  try {
    const origPlay = HTMLMediaElement.prototype.play;
    HTMLMediaElement.prototype.play = function () {
      notifyMedia("PLAY", this);
      return origPlay.apply(this, arguments);
    };

    const origPause = HTMLMediaElement.prototype.pause;
    HTMLMediaElement.prototype.pause = function () {
      notifyMedia("PAUSE", this);
      return origPause.apply(this, arguments);
    };
  } catch (_) {}

  // 3. Intercept programmatic HTMLFormElement.prototype.submit() targeting local CNL2 port 9666
  try {
    const CNL_ACTION_RE = /^https?:\/\/(127\.0\.0\.1|localhost):9666\/flash\/(addcrypted2|add)(\?.*)?$/i;
    const origSubmit = HTMLFormElement.prototype.submit;
    HTMLFormElement.prototype.submit = function () {
      try {
        const actionAttr = this.getAttribute("action") || this.action || "";
        if (CNL_ACTION_RE.test(String(actionAttr))) {
          const fields = {};
          const fd = new FormData(this);
          for (const [k, v] of fd.entries()) {
            fields[k] = typeof v === "string" ? v : String(v);
          }
          window.postMessage(
            {
              source: "GETLY_PAGE_HOOK",
              type: "CNL_SUBMIT",
              action: String(actionAttr),
              fields: fields,
            },
            "*"
          );
          return;
        }
      } catch (_) {}
      return origSubmit.apply(this, arguments);
    };
  } catch (_) {}
})();
