/**
 * Getly - Media Download Floating Panel (Content Script)
 * Automatically detects HTML5 video players (YouTube, Vimeo, Twitch, web videos)
 * AND active audio/music streams (YouTube Music, SoundCloud, Bandcamp, Spotify, podcast players, HTML5 audio),
 * displaying an acrylic floating download bar inspired by IDM with modern WinUI 3 aesthetics.
 *
 * Features:
 * - Smart detection: Identifies Video vs. Audio/Music playback and adapts UI, icons, and quality options.
 * - 100% Opaque solid background (#0f172a): zero ghost buttons visible from underneath.
 * - Draggable & Movable: Drag anywhere across the player container or viewport via the drag handle (⠿).
 * - Persistent position: remembers user's preferred spot across media items and page loads.
 * - Full bubble-phase event isolation: stops clicks/pointers from bleeding into underlying web players.
 * - Real-time playback event listener: triggers floating panel when audio/music playback begins.
 * - Root-level anchoring: Never gets clipped by container overflow:hidden (e.g. SoundCloud, Spotify).
 * - Real-time Network Sniffer Integration: Instantly reacts when background worker intercepts audio streams.
 */

(function () {
  "use strict";

  // Prevent multiple injections in the same frame
  if (window.__GETLY_CONTENT_SCRIPT_LOADED__) return;
  window.__GETLY_CONTENT_SCRIPT_LOADED__ = true;

  let floatingButtonEnabled = true;

  // Retrieve user settings
  if (typeof chrome !== "undefined" && chrome.storage && chrome.storage.local) {
    chrome.storage.local.get(["floatingButtonEnabled"], (res) => {
      if (res && res.floatingButtonEnabled !== undefined) {
        floatingButtonEnabled = res.floatingButtonEnabled;
      }
    });

    chrome.storage.onChanged.addListener((changes, area) => {
      if (area === "local" && changes.floatingButtonEnabled) {
        floatingButtonEnabled = changes.floatingButtonEnabled.newValue !== false;
        toggleAllPanelsVisibility(floatingButtonEnabled);
      }
    });
  }

  // Registry of attached media elements to avoid duplicate panels
  // WeakMap<HTMLMediaElement, MediaPanelInstance>
  const activePanels = new WeakMap();
  const allPanelInstances = new Set();
  let currentVisiblePanel = null;
  let globalWebAudioPanel = null;

  function isElementActuallyVisible(el) {
    if (!el || !document.contains(el)) return false;
    try {
      const rect = el.getBoundingClientRect();
      const vw = window.innerWidth || document.documentElement.clientWidth || 0;
      const vh = window.innerHeight || document.documentElement.clientHeight || 0;
      if (rect.width < 260 || rect.height < 150) return false;
      if (rect.bottom <= 0 || rect.top >= vh || rect.right <= 0 || rect.left >= vw) return false;
      const style = window.getComputedStyle(el);
      if (style.display === "none" || style.visibility === "hidden" || parseFloat(style.opacity || "1") <= 0.1) {
        return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  function isDecorativeAutoplayVideo(media) {
    if (!media || !(media instanceof HTMLVideoElement)) return false;
    try {
      if (media.muted && media.loop && !media.controls) return true;
      if (media.getAttribute("aria-hidden") === "true" && !media.controls) return true;
      const style = window.getComputedStyle(media);
      if (style.pointerEvents === "none" && !media.controls) return true;
    } catch (_) {}
    return false;
  }

  function shouldAutoShowPanel(media, mediaType) {
    if (mediaType === "audio") return true;
    if (!media) return false;
    if (isDecorativeAutoplayVideo(media)) return false;

    const host = window.location.hostname.toLowerCase();
    const href = window.location.href.toLowerCase();
    const isDedicatedWatchPage =
      (host.includes("youtube.com") && (href.includes("/watch") || href.includes("/shorts"))) ||
      host.includes("vimeo.com") ||
      host.includes("twitch.tv") ||
      (host.includes("dailymotion.com") && href.includes("/video"));

    if (isDedicatedWatchPage) return true;

    try {
      const rect = media.getBoundingClientRect();
      return !media.paused && !media.muted && rect.width >= 380 && rect.height >= 220;
    } catch (_) {
      return false;
    }
  }

  // =========================================================================
  // 1. Main-World Media & Click'n'Load Bridge (script runs in world: "MAIN")
  // =========================================================================
  const CNL_ACTION_RE = /^https?:\/\/(127\.0\.0\.1|localhost):9666\/flash\/(addcrypted2|add)(\?.*)?$/i;

  const forwardCnlSubmission = (action, fields) => {
    if (typeof chrome === "undefined" || !chrome.runtime || !chrome.runtime.sendMessage) return;
    try {
      chrome.runtime.sendMessage({
        type: "CNL_FORWARD",
        action: action,
        fields: fields || {},
      });
    } catch (_) {}
  };

  window.addEventListener("message", (event) => {
    if (event.source !== window || !event.data) return;
    if (event.data.source === "GETLY_PAGE_HOOK" && event.data.type === "CNL_SUBMIT") {
      if (event.data.action && CNL_ACTION_RE.test(String(event.data.action))) {
        forwardCnlSubmission(String(event.data.action), event.data.fields || {});
      }
    }
  });

  document.addEventListener(
    "submit",
    (e) => {
      const form = e.target;
      if (!form || form.tagName !== "FORM") return;
      const action = form.getAttribute("action") || form.action || "";
      if (!CNL_ACTION_RE.test(String(action))) return;
      e.preventDefault();
      e.stopPropagation();
      const fields = {};
      try {
        const fd = new FormData(form);
        for (const [k, v] of fd.entries()) {
          fields[k] = typeof v === "string" ? v : String(v);
        }
      } catch (_) {}
      forwardCnlSubmission(String(action), fields);
    },
    true
  );

  // Listen to main-world audio/video playback events
  window.addEventListener("__GETLY_MEDIA_EVENT__", (e) => {
    const detail = e.detail;
    if (!detail) return;
    if (detail.type === "PLAY") {
      onPlaybackDetected(detail.mediaType, detail.src);
    }
  });

  /**
   * Identifies whether the media element represents Audio / Music or Video
   */
  function determineMediaType(media) {
    if (media && media.tagName && media.tagName.toLowerCase() === "audio") {
      return "audio";
    }

    const host = window.location.hostname.toLowerCase();
    if (
      host.includes("soundcloud.com") ||
      host.includes("music.youtube.com") ||
      host.includes("bandcamp.com") ||
      host.includes("mixcloud.com") ||
      host.includes("audiomack.com") ||
      host.includes("spotify.com") ||
      host.includes("deezer.com")
    ) {
      return "audio";
    }

    if (
      media &&
      media.tagName &&
      media.tagName.toLowerCase() === "video" &&
      media.videoWidth === 0 &&
      media.videoHeight === 0 &&
      !media.paused &&
      media.currentTime > 0
    ) {
      return "audio";
    }

    return "video";
  }

  /**
   * Helper to safely extract title from page or player
   */
  function extractMediaTitle(media, mediaType) {
    // 1. SoundCloud specific title & artist (Bottom bar and Track Page)
    if (window.location.hostname.includes("soundcloud.com")) {
      const cleanScText = (el) => {
        if (!el) return "";
        let t = el.getAttribute("title") || "";
        if (!t.trim()) {
          const clone = el.cloneNode(true);
          clone.querySelectorAll(".sc-visuallyhidden").forEach((n) => n.remove());
          t = clone.textContent.trim();
        }
        t = t.replace(/^Current track:\s*/i, "").replace(/^Current track_\s*/i, "").trim();
        const half = Math.floor(t.length / 2);
        if (half > 3 && t.slice(0, half) === t.slice(half)) {
          t = t.slice(0, half).trim();
        }
        return t;
      };

      const bottomTitle = document.querySelector(".playbackSoundBadge__titleLink, a.playbackSoundBadge__title");
      const bottomArtist = document.querySelector(".playbackSoundBadge__lightLink, a.playbackSoundBadge__username");
      const trackName = cleanScText(bottomTitle);
      if (trackName) {
        const artistName = cleanScText(bottomArtist);
        const artistPrefix = artistName ? `${artistName} - ` : "";
        return `${artistPrefix}${trackName}`;
      }

      const heroTitle = document.querySelector(".soundTitle__title span, h1.soundTitle__title");
      const heroArtist = document.querySelector(".soundTitle__username");
      const heroTrack = cleanScText(heroTitle);
      if (heroTrack) {
        const heroArt = cleanScText(heroArtist);
        const artistPrefix = heroArt ? `${heroArt} - ` : "";
        return `${artistPrefix}${heroTrack}`;
      }
    }

    // 2. YouTube Music specific title & artist
    if (window.location.hostname.includes("music.youtube.com")) {
      const ytMusicTitle = document.querySelector(
        "ytmusic-player-bar .title, ytmusic-player-bar .yt-formatted-string.title, .middle-controls .title"
      );
      if (ytMusicTitle && ytMusicTitle.textContent.trim()) {
        const artist = document.querySelector("ytmusic-player-bar .byline, .middle-controls .byline");
        const artistText = artist && artist.textContent.trim() ? ` - ${artist.textContent.trim()}` : "";
        return `${ytMusicTitle.textContent.trim()}${artistText}`;
      }
    }

    // 3. Standard YouTube video title
    const ytTitle = document.querySelector(
      "h1.ytd-watch-metadata yt-formatted-string, #title h1 yt-formatted-string, ytd-reel-player-header-renderer h2"
    );
    if (ytTitle && ytTitle.textContent.trim()) {
      return ytTitle.textContent.trim();
    }

    // 4. Bandcamp title & artist
    const bcTitle = document.querySelector(".trackTitle, .title_link, #name-section .trackTitle");
    if (bcTitle && bcTitle.textContent.trim()) {
      const bcArtist = document.querySelector("#name-section h3 span a");
      const artistText = bcArtist && bcArtist.textContent.trim() ? `${bcArtist.textContent.trim()} - ` : "";
      return `${artistText}${bcTitle.textContent.trim()}`;
    }

    // 5. Spotify Web title & artist
    const spTitle = document.querySelector("[data-testid='now-playing-widget'] [data-testid='context-item-info-title']");
    if (spTitle && spTitle.textContent.trim()) {
      const spArtist = document.querySelector(
        "[data-testid='now-playing-widget'] [data-testid='context-item-info-subartists']"
      );
      const artistText = spArtist && spArtist.textContent.trim() ? `${spArtist.textContent.trim()} - ` : "";
      return `${artistText}${spTitle.textContent.trim()}`;
    }

    // 6. Direct media filename if present and not blob
    const src = media ? media.currentSrc || media.src || "" : "";
    if (src && !src.startsWith("blob:") && !src.startsWith("data:")) {
      try {
        const parsed = new URL(src);
        const name = parsed.pathname.split("/").pop();
        if (name && name.includes(".")) {
          return decodeURIComponent(name).split("?")[0].replace(/\.[^/.]+$/, "");
        }
      } catch (_) {}
    }

    // 7. OpenGraph or Twitter meta tag
    const ogTitle = document.querySelector('meta[property="og:title"], meta[name="twitter:title"]');
    if (ogTitle && ogTitle.content && ogTitle.content.trim()) {
      return ogTitle.content.trim();
    }

    // 8. Document title cleaned from common branding suffixes
    let title = document.title || (mediaType === "audio" ? "audio" : "video");
    title = title
      .replace(/\s*-\s*YouTube Music$/, "")
      .replace(/\s*-\s*YouTube$/, "")
      .replace(/\s*\|\s*SoundCloud$/, "")
      .replace(/\s*\|\s*Bandcamp$/, "")
      .replace(/\s*-\s*Spotify$/, "")
      .replace(/\s*-\s*Vimeo$/, "")
      .trim();
    return title;
  }

  /**
   * Helper to resolve canonical media URL
   */
  function resolveMediaTargetUrl(media) {
    // On SoundCloud, resolve exact playing track from bottom player bar link if present
    if (window.location.hostname.includes("soundcloud.com")) {
      const scLink = document.querySelector(".playbackSoundBadge__titleLink, a.playbackSoundBadge__title");
      if (scLink && scLink.href && scLink.href.startsWith("http")) {
        return scLink.href.split("?")[0];
      }
    }

    // On YouTube Music, resolve exact playing video/track link
    if (window.location.hostname.includes("music.youtube.com")) {
      const ytMusicLink = document.querySelector("ytmusic-player-bar a.yt-simple-endpoint[href*='watch?v=']");
      if (ytMusicLink && ytMusicLink.href) {
        return ytMusicLink.href;
      }
    }

    const loc = window.location.href;

    // On YouTube & YouTube Music, watch & shorts URLs are the source of truth for yt-dlp
    if (
      loc.includes("youtube.com/watch") ||
      loc.includes("youtube.com/shorts") ||
      loc.includes("music.youtube.com/watch") ||
      loc.includes("youtu.be/")
    ) {
      return loc;
    }

    // Generic direct source if present and not blob/data
    const src = media ? media.currentSrc || media.src || "" : "";
    if (src && !src.startsWith("blob:") && !src.startsWith("data:")) {
      return src;
    }

    // Fallback to page URL (SoundCloud, Bandcamp, Spotify, Vimeo, Twitch, Twitter, TikTok)
    return loc;
  }

  /**
   * MediaPanelInstance represents the floating bar attached to a specific video or audio element
   */
  class MediaPanelInstance {
    constructor(media, mediaType, options = {}) {
      this.media = media;
      this.mediaType = mediaType || determineMediaType(media);
      this.options = options;
      this.host = null;
      this.shadow = null;
      this.hideTimer = null;
      this.isMenuOpen = false;
      this.isMouseOverPanel = false;
      this.isDismissed = false;
      this.isFixed = true;
      this.isSending = false;
      this.hasCustomPosition = false;
      this.savedPos = null;
      this.container = null;
      this.anchorEl = null;
      this._onScrollResize = null;
      this._onFullscreenChange = null;
      this._onDocClick = null;
      this.isDestroyed = false;

      this.init();
    }

    init() {
      allPanelInstances.add(this);

      // Find the best media container to anchor against (without ever parenting inside it)
      this.container = this.options.container || this.findPlayerContainer();
      if (!this.container) this.container = document.body;

      this.isFixed = true;
      this.anchorEl =
        this.container && this.container !== document.body && this.container !== document.documentElement
          ? this.container
          : this.media;

      // Create host element mounted at document root / fullscreen root with maximum isolation
      this.host = document.createElement("div");
      this.host.className = `getly-media-panel-host getly-panel-${this.mediaType}`;
      this.host.setAttribute("data-getly-panel", "1");
      this.host.setAttribute("data-media-type", this.mediaType);

      // Critical root styles: hidden & click-through until showPanel() explicitly reveals it
      this.host.style.setProperty("all", "initial", "important");
      this.host.style.setProperty("display", "none", "important");
      this.host.style.setProperty("position", "fixed", "important");
      this.host.style.setProperty("z-index", "2147483647", "important");
      this.host.style.setProperty("pointer-events", "none", "important");
      this.host.style.setProperty("isolation", "isolate", "important");
      this.host.style.setProperty("width", "max-content", "important");
      this.host.style.setProperty("height", "auto", "important");
      this.host.style.setProperty("margin", "0", "important");
      this.host.style.setProperty("padding", "0", "important");
      this.host.style.setProperty("overflow", "visible", "important");
      this.host.setAttribute("data-hidden", "1");

      this.loadSavedPosition();

      // Attach isolated Shadow DOM to guarantee zero CSS conflict
      this.shadow = this.host.attachShadow({ mode: "open" });
      this.render();
      this.bindEvents(this.container);
      this.mountHost();
      this.updatePosition();

      // Only auto-popup for audio players or primary dedicated watch pages;
      // multi-video catalog cards (e.g. Steam Store) stay cleanly hidden until hover
      if (this.options.autoShow !== false && shouldAutoShowPanel(this.media, this.mediaType)) {
        this.showPanel();
        this.scheduleHide(this.mediaType === "audio" ? 6000 : 3500);
      }
    }

    mountHost() {
      if (!this.host) return;
      const fsElem = document.fullscreenElement || document.webkitFullscreenElement;
      const targetRoot = fsElem || document.documentElement || document.body;
      if (targetRoot && this.host.parentNode !== targetRoot) {
        try {
          targetRoot.appendChild(this.host);
        } catch (_) {
          if (document.body && this.host.parentNode !== document.body) {
            document.body.appendChild(this.host);
          }
        }
      }
    }

    loadSavedPosition() {
      try {
        const raw = localStorage.getItem(`getly_floating_panel_pos_${this.mediaType}`);
        if (raw) {
          const parsed = JSON.parse(raw);
          if (parsed && typeof parsed.xRatio === "number" && typeof parsed.yRatio === "number") {
            this.savedPos = parsed;
            this.hasCustomPosition = true;
          }
        }
      } catch (_) {}
    }

    updatePosition() {
      if (this.isDestroyed || !this.host || this.isDismissed) return;
      if (this.media && !document.contains(this.media)) {
        this.destroy();
        return;
      }

      const pillBar = this.shadow?.getElementById("pillBar");
      const pillW = (pillBar && pillBar.offsetWidth) || 185;
      const pillH = (pillBar && pillBar.offsetHeight) || 34;
      const vw = window.innerWidth;
      const vh = window.innerHeight;

      if (this.hasCustomPosition && this.savedPos && vw > 200) {
        const left = Math.max(8, Math.min(vw - pillW - 8, this.savedPos.xRatio * vw));
        const top = Math.max(8, Math.min(vh - pillH - 8, this.savedPos.yRatio * vh));
        this.host.style.setProperty("visibility", "visible", "important");
        this.host.style.setProperty("right", "auto", "important");
        this.host.style.setProperty("bottom", "auto", "important");
        this.host.style.setProperty("left", `${Math.round(left)}px`, "important");
        this.host.style.setProperty("top", `${Math.round(top)}px`, "important");
      } else if (
        this.mediaType === "video" &&
        this.anchorEl &&
        this.anchorEl !== document.body &&
        this.anchorEl !== document.documentElement
      ) {
        if (!document.contains(this.anchorEl)) {
          this.hidePanel(true);
          this.host.style.setProperty("visibility", "hidden", "important");
          return;
        }

        const anchorStyle = window.getComputedStyle(this.anchorEl);
        if (
          anchorStyle.display === "none" ||
          anchorStyle.visibility === "hidden" ||
          parseFloat(anchorStyle.opacity || "1") <= 0.1
        ) {
          this.hidePanel(true);
          this.host.style.setProperty("visibility", "hidden", "important");
          return;
        }

        let rect = this.anchorEl.getBoundingClientRect();
        if (rect.width < 100 || rect.height < 60) {
          if (this.media && this.media !== this.anchorEl && document.contains(this.media)) {
            rect = this.media.getBoundingClientRect();
          }
        }

        if (
          rect.width < 100 ||
          rect.height < 60 ||
          rect.bottom < 0 ||
          rect.top > vh ||
          rect.right < 0 ||
          rect.left > vw
        ) {
          this.hidePanel(true);
          this.host.style.setProperty("visibility", "hidden", "important");
          return;
        }

        this.host.style.setProperty("visibility", "visible", "important");

        let top;
        let left;
        if (rect.top >= pillH + 14) {
          // Place cleanly above top-right edge of video so player buttons (CC/settings/fullscreen) are never overlapped
          top = rect.top - pillH - 6;
          left = Math.max(8, Math.min(vw - pillW - 8, rect.right - pillW));
        } else {
          // Video touches top edge or is fullscreen: anchor top-left away from top-right player controls
          top = Math.max(8, Math.min(vh - pillH - 8, rect.top + 12));
          left = Math.max(8, Math.min(vw - pillW - 8, rect.left + 12));
        }

        this.host.style.setProperty("right", "auto", "important");
        this.host.style.setProperty("bottom", "auto", "important");
        this.host.style.setProperty("left", `${Math.round(left)}px`, "important");
        this.host.style.setProperty("top", `${Math.round(top)}px`, "important");
      } else {
        const containerRect = this.container
          ? this.container.getBoundingClientRect()
          : { height: 0, bottom: 0 };
        const isHorizontalBottomBar =
          this.mediaType === "audio" &&
          containerRect.height > 0 &&
          containerRect.bottom >= vh - 80;
        const bottomOffset = isHorizontalBottomBar ? Math.round(Math.max(containerRect.height, 48) + 12) : 64;
        const left = Math.max(8, vw - pillW - 24);
        const top = Math.max(8, vh - pillH - bottomOffset);

        this.host.style.setProperty("visibility", "visible", "important");
        this.host.style.setProperty("right", "auto", "important");
        this.host.style.setProperty("bottom", "auto", "important");
        this.host.style.setProperty("left", `${Math.round(left)}px`, "important");
        this.host.style.setProperty("top", `${Math.round(top)}px`, "important");
      }

      if (this.isMenuOpen) {
        this.positionDropdownMenu();
      }
    }

    positionDropdownMenu() {
      const pillBar = this.shadow?.getElementById("pillBar");
      const qualityMenu = this.shadow?.getElementById("qualityMenu");
      if (!pillBar || !qualityMenu) return;

      const pillRect = pillBar.getBoundingClientRect();
      const menuWidth = qualityMenu.offsetWidth || 230;
      const menuHeight = qualityMenu.offsetHeight || 220;
      const vw = window.innerWidth;
      const vh = window.innerHeight;

      if (pillRect.bottom + menuHeight + 12 <= vh) {
        qualityMenu.style.top = "calc(100% + 6px)";
        qualityMenu.style.bottom = "auto";
      } else {
        qualityMenu.style.bottom = "calc(100% + 6px)";
        qualityMenu.style.top = "auto";
      }

      const desiredLeft = pillRect.right - menuWidth;
      const clampedLeft = Math.max(8, Math.min(vw - menuWidth - 8, desiredLeft));
      qualityMenu.style.left = `${Math.round(clampedLeft - pillRect.left)}px`;
      qualityMenu.style.right = "auto";
    }

    findPlayerContainer() {
      // 1. YouTube video player
      if (
        this.mediaType === "video" &&
        window.location.hostname.includes("youtube.com") &&
        !window.location.hostname.includes("music.youtube.com")
      ) {
        const ytPlayer = document.querySelector(
          "#movie_player, .html5-video-player, #player-container, ytd-reel-video-renderer"
        );
        if (ytPlayer && (!this.media || ytPlayer.contains(this.media) || ytPlayer === this.media.parentElement)) {
          return ytPlayer;
        }
      }

      // 2. SoundCloud bottom player bar
      if (window.location.hostname.includes("soundcloud.com")) {
        const scBar = document.querySelector(".playControls, .playControls__elements");
        if (scBar) return scBar;
        const heroPlayer = document.querySelector(".soundTitle__title, .waveformCommentsNode, .listenArtworkWrapper");
        if (heroPlayer) return heroPlayer;
      }

      // 3. YouTube Music bar container
      if (window.location.hostname.includes("music.youtube.com")) {
        const ytMusicBar = document.querySelector("ytmusic-player-bar, #player-bar-background");
        if (ytMusicBar) return ytMusicBar;
      }

      // 4. Spotify Web
      if (window.location.hostname.includes("spotify.com")) {
        const spBar = document.querySelector("footer[data-testid='now-playing-bar'], [data-testid='now-playing-widget']");
        if (spBar) return spBar;
      }

      // 5. Bandcamp player
      if (window.location.hostname.includes("bandcamp.com")) {
        const bcPlayer = document.querySelector(".inline_player, #trackInfoInner, .audioplayer");
        if (bcPlayer) return bcPlayer;
      }

      // 6. Look upwards from media element
      if (this.media) {
        let parent = this.media.parentElement;
        while (parent && parent !== document.body && parent !== document.documentElement) {
          const style = window.getComputedStyle(parent);
          const pos = style.position;
          const cls = (parent.className || "").toString().toLowerCase();
          const id = (parent.id || "").toLowerCase();

          if (
            cls.includes("player") ||
            cls.includes("video-js") ||
            cls.includes("plyr") ||
            cls.includes("jwplayer") ||
            cls.includes("audioplayer") ||
            cls.includes("playback") ||
            cls.includes("controls") ||
            id.includes("player") ||
            pos === "relative" ||
            pos === "absolute" ||
            pos === "fixed"
          ) {
            return parent;
          }
          parent = parent.parentElement;
        }
      }

      // Fallback: document.body
      return document.body;
    }

    render() {
      const isAudio = this.mediaType === "audio";
      const accentColor = isAudio ? "#FBBF24" : "#34D399";
      const accentStrong = isAudio ? "#F59E0B" : "#10B981";
      const accentHoverBg = isAudio ? "rgba(251, 191, 36, 0.14)" : "rgba(16, 185, 129, 0.15)";
      const accentBorderHover = isAudio ? "rgba(251, 191, 36, 0.45)" : "rgba(52, 211, 153, 0.45)";
      const brandGlow = isAudio ? "rgba(245, 158, 11, 0.35)" : "rgba(16, 185, 129, 0.35)";

      const styles = `
        * {
          box-sizing: border-box;
          font-family: -apple-system, BlinkMacSystemFont, "Segoe UI Variable Text", "Segoe UI Variable Display", "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif !important;
        }

        :host {
          all: initial;
          display: block;
          z-index: 2147483647 !important;
          font-family: -apple-system, BlinkMacSystemFont, "Segoe UI Variable Text", "Segoe UI Variable Display", "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif !important;
          user-select: none;
          -webkit-user-select: none;
          pointer-events: none !important;
          isolation: isolate !important;
        }

        :host([data-dismissed="1"]),
        :host([data-hidden="1"]) {
          display: none !important;
          visibility: hidden !important;
          pointer-events: none !important;
        }

        .panel-wrap, .pill, .menu, .menu-item, .btn-main, .btn-dropdown, .btn-close, button, input, select, textarea, span, div {
          font-family: -apple-system, BlinkMacSystemFont, "Segoe UI Variable Text", "Segoe UI Variable Display", "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif !important;
        }

        .panel-wrap {
          position: relative;
          display: inline-block;
          width: max-content;
          opacity: 0;
          visibility: hidden;
          transform: translateY(-4px) scale(0.97);
          transition: opacity 0.18s cubic-bezier(0.16, 1, 0.3, 1), transform 0.18s cubic-bezier(0.16, 1, 0.3, 1);
          pointer-events: none !important;
        }

        .panel-wrap:not(.visible),
        .panel-wrap:not(.visible) * {
          pointer-events: none !important;
        }

        .panel-wrap.visible {
          opacity: 1;
          visibility: visible;
          transform: translateY(0) scale(1);
          pointer-events: none !important;
        }

        .panel-wrap.visible .pill,
        .panel-wrap.visible .menu.open,
        .panel-wrap.visible .toast.visible {
          pointer-events: auto !important;
        }

        .panel-wrap.dragging {
          transition: none !important;
          cursor: grabbing !important;
        }

        /* Modern 2026 Floating Pill */
        .pill {
          display: inline-flex;
          align-items: center;
          height: 36px;
          padding: 3px 5px 3px 6px;
          background: rgba(15, 18, 25, 0.88) !important;
          backdrop-filter: blur(18px) saturate(160%);
          -webkit-backdrop-filter: blur(18px) saturate(160%);
          border: 1px solid rgba(255, 255, 255, 0.11);
          border-radius: 12px;
          box-shadow: 0 12px 32px rgba(0, 0, 0, 0.65), 0 2px 6px rgba(0, 0, 0, 0.4), inset 0 1px 0 rgba(255, 255, 255, 0.06);
          transition: border-color 0.18s ease, box-shadow 0.18s ease, background 0.18s ease;
          user-select: none;
        }

        .pill:hover {
          background: rgba(18, 22, 31, 0.94) !important;
          border-color: ${accentBorderHover};
          box-shadow: 0 14px 36px rgba(0, 0, 0, 0.78), 0 0 16px ${brandGlow}, inset 0 1px 0 rgba(255, 255, 255, 0.08);
        }

        .panel-wrap.dragging .pill {
          border-color: ${accentColor} !important;
          box-shadow: 0 18px 42px rgba(0, 0, 0, 0.85), 0 0 18px ${brandGlow} !important;
          cursor: grabbing !important;
        }

        /* Movable Drag Handle */
        .pill-drag-handle {
          display: inline-flex;
          align-items: center;
          justify-content: center;
          width: 16px;
          height: 26px;
          cursor: grab;
          color: #64748B;
          margin-right: 2px;
          border-radius: 6px;
          transition: color 0.15s ease, background 0.15s ease;
          touch-action: none;
        }

        .pill-drag-handle:hover {
          color: ${accentColor};
          background: rgba(255, 255, 255, 0.06);
        }

        .pill-drag-handle:active, .panel-wrap.dragging .pill-drag-handle {
          cursor: grabbing !important;
          color: ${accentColor};
        }

        .drag-icon {
          width: 11px;
          height: 16px;
          fill: currentColor;
          pointer-events: none;
        }

        /* Primary action button */
        .btn-main {
          display: inline-flex;
          align-items: center;
          gap: 7px;
          height: 28px;
          padding: 0 9px 0 6px;
          background: transparent;
          border: none;
          border-radius: 8px;
          color: #F8FAFC;
          font-size: 12px;
          font-weight: 600;
          letter-spacing: -0.01em;
          cursor: pointer;
          outline: none;
          transition: background 0.15s ease, color 0.15s ease, transform 0.1s ease;
        }

        .btn-main:hover {
          background: rgba(255, 255, 255, 0.09);
          color: ${accentColor};
        }

        .btn-main:active {
          transform: scale(0.97);
        }

        /* Brand icon */
        .brand-icon {
          width: 15px;
          height: 15px;
          fill: none;
          stroke: ${accentColor};
          stroke-width: 2.2;
          stroke-linecap: round;
          stroke-linejoin: round;
          filter: drop-shadow(0 0 6px ${brandGlow});
          pointer-events: none;
        }

        /* Divider inside pill */
        .pill-divider {
          width: 1px;
          height: 16px;
          background: rgba(255, 255, 255, 0.12);
          margin: 0 3px;
          pointer-events: none;
        }

        /* Dropdown arrow button & Close button */
        .btn-dropdown, .btn-close {
          display: inline-flex;
          align-items: center;
          justify-content: center;
          width: 26px;
          height: 26px;
          background: transparent;
          border: none;
          border-radius: 7px;
          color: #94A3B8;
          cursor: pointer;
          outline: none;
          transition: background 0.15s ease, color 0.15s ease;
        }

        .btn-dropdown:hover {
          background: rgba(255, 255, 255, 0.1);
          color: #F8FAFC;
        }

        .btn-close:hover {
          background: rgba(239, 68, 68, 0.16);
          color: #FCA5A5;
        }

        .arrow-icon, .close-icon {
          width: 13px;
          height: 13px;
          fill: none;
          stroke: currentColor;
          stroke-width: 2;
          stroke-linecap: round;
          stroke-linejoin: round;
          pointer-events: none;
        }

        /* Modern 2026 Fluent Dropdown Menu */
        .menu {
          display: none;
          position: absolute !important;
          z-index: 10;
          width: 248px;
          max-height: calc(100vh - 24px);
          overflow-y: auto;
          background: rgba(15, 18, 25, 0.94) !important;
          backdrop-filter: blur(20px) saturate(160%);
          -webkit-backdrop-filter: blur(20px) saturate(160%);
          border: 1px solid rgba(255, 255, 255, 0.12);
          border-radius: 14px;
          padding: 6px;
          box-shadow: 0 20px 48px rgba(0, 0, 0, 0.78), 0 4px 12px rgba(0, 0, 0, 0.45), inset 0 1px 0 rgba(255, 255, 255, 0.06);
          animation: menuFadeIn 0.16s cubic-bezier(0.16, 1, 0.3, 1);
          box-sizing: border-box;
        }

        .menu::-webkit-scrollbar {
          width: 4px;
        }

        .menu::-webkit-scrollbar-thumb {
          background: rgba(255, 255, 255, 0.14);
          border-radius: 99px;
        }

        .menu.open {
          display: block;
        }

        @keyframes menuFadeIn {
          from { opacity: 0; transform: translateY(-6px) scale(0.98); }
          to { opacity: 1; transform: translateY(0) scale(1); }
        }

        .menu-header {
          padding: 6px 8px 5px 8px;
          font-size: 10px;
          font-weight: 700;
          text-transform: uppercase;
          letter-spacing: 0.07em;
          color: #64748B;
        }

        .menu-item {
          display: flex;
          align-items: center;
          justify-content: space-between;
          width: 100%;
          min-height: 32px;
          padding: 4px 8px;
          background: transparent;
          border: 1px solid transparent;
          border-radius: 8px;
          color: #E2E8F0;
          font-size: 12px;
          font-weight: 500;
          cursor: pointer;
          outline: none;
          box-sizing: border-box;
          transition: background 0.12s ease, border-color 0.12s ease, color 0.12s ease;
        }

        .menu-item:hover {
          background: ${accentHoverBg};
          border-color: ${accentBorderHover};
          color: #FFFFFF;
        }

        .item-left {
          display: flex;
          align-items: center;
          gap: 8px;
          min-width: 0;
        }

        .item-svg {
          width: 14px;
          height: 14px;
          fill: none;
          stroke: ${accentColor};
          stroke-width: 2;
          stroke-linecap: round;
          stroke-linejoin: round;
          flex-shrink: 0;
        }

        .item-label {
          overflow: hidden;
          text-overflow: ellipsis;
          white-space: nowrap;
        }

        .item-badge {
          font-size: 10px;
          font-weight: 700;
          letter-spacing: 0.02em;
          padding: 2px 6px;
          border-radius: 6px;
          background: rgba(255, 255, 255, 0.07);
          border: 1px solid rgba(255, 255, 255, 0.08);
          color: #94A3B8;
          flex-shrink: 0;
          transition: background 0.12s ease, color 0.12s ease, border-color 0.12s ease;
        }

        .menu-item:hover .item-badge {
          background: ${accentStrong};
          border-color: transparent;
          color: #090D16;
        }

        .menu-divider {
          height: 1px;
          background: rgba(255, 255, 255, 0.08);
          margin: 5px 4px;
        }

        /* Feedback Toast (out-of-flow so appearing never shifts the pill) */
        .toast {
          display: none;
          position: absolute !important;
          z-index: 11;
          white-space: nowrap;
          right: 0;
          top: calc(100% + 6px);
          align-items: center;
          gap: 7px;
          padding: 7px 12px;
          background: rgba(5, 150, 105, 0.96) !important;
          backdrop-filter: blur(12px);
          border: 1px solid rgba(255, 255, 255, 0.18);
          border-radius: 10px;
          color: #FFFFFF;
          font-size: 12px;
          font-weight: 600;
          box-shadow: 0 10px 24px rgba(5, 150, 105, 0.4);
          animation: toastPop 0.2s cubic-bezier(0.16, 1, 0.3, 1);
        }

        .toast.visible {
          display: flex;
        }

        .toast-icon {
          width: 14px;
          height: 14px;
          fill: none;
          stroke: currentColor;
          stroke-width: 2.3;
          stroke-linecap: round;
          stroke-linejoin: round;
          flex-shrink: 0;
        }

        @keyframes toastPop {
          from { opacity: 0; transform: scale(0.92) translateY(-2px); }
          to { opacity: 1; transform: scale(1) translateY(0); }
        }
      `;

      const svgSparkle = `<svg class="item-svg" viewBox="0 0 24 24"><path d="M12 3l2.2 5.8L20 11l-5.8 2.2L12 19l-2.2-5.8L4 11l5.8-2.2z"/></svg>`;
      const svgNote = `<svg class="item-svg" viewBox="0 0 24 24"><path d="M9 18V5l12-2v13"/><circle cx="6" cy="18" r="3"/><circle cx="18" cy="16" r="3"/></svg>`;
      const svgMonitor = `<svg class="item-svg" viewBox="0 0 24 24"><rect x="2" y="4" width="20" height="14" rx="2"/><path d="M8 21h8M12 18v3"/></svg>`;

      // Musical double-note for audio, download arrow for video
      const brandIconSvg = isAudio
        ? `<svg class="brand-icon" viewBox="0 0 24 24">
             <path d="M9 18V5l12-2v13" />
             <circle cx="6" cy="18" r="3" fill="currentColor" />
             <circle cx="18" cy="16" r="3" fill="currentColor" />
           </svg>`
        : `<svg class="brand-icon" viewBox="0 0 24 24">
             <path d="M12 3v12m0 0l-4-4m4 4l4-4M5 19h14" />
           </svg>`;

      const btnTitle = isAudio ? "Scarica audio con Getly" : "Scarica con Getly";
      const btnLabel = isAudio ? "Scarica audio" : "Scarica video";

      const menuItems = isAudio
        ? `
          <div class="menu-header">Qualità e Formato Audio</div>
          <button class="menu-item" data-format="audio">
            <span class="item-left">${svgSparkle}<span class="item-label">Migliore (Auto)</span></span>
            <span class="item-badge">Max</span>
          </button>
          <button class="menu-item" data-format="audio_mp3">
            <span class="item-left">${svgNote}<span class="item-label">MP3 Alta Qualità</span></span>
            <span class="item-badge">320k</span>
          </button>
          <button class="menu-item" data-format="audio_m4a">
            <span class="item-left">${svgNote}<span class="item-label">M4A / AAC Originale</span></span>
            <span class="item-badge">M4A</span>
          </button>
          <button class="menu-item" data-format="audio_flac">
            <span class="item-left">${svgNote}<span class="item-label">FLAC Senza Perdita</span></span>
            <span class="item-badge">FLAC</span>
          </button>
        `
        : `
          <div class="menu-header">Risoluzione e Qualità</div>
          <button class="menu-item" data-format="best">
            <span class="item-left">${svgSparkle}<span class="item-label">Migliore (Auto)</span></span>
            <span class="item-badge">Max</span>
          </button>
          <button class="menu-item" data-format="1080p">
            <span class="item-left">${svgMonitor}<span class="item-label">1080p Full HD</span></span>
            <span class="item-badge">MP4</span>
          </button>
          <button class="menu-item" data-format="720p">
            <span class="item-left">${svgMonitor}<span class="item-label">720p HD</span></span>
            <span class="item-badge">MP4</span>
          </button>
          <button class="menu-item" data-format="480p">
            <span class="item-left">${svgMonitor}<span class="item-label">480p SD</span></span>
            <span class="item-badge">MP4</span>
          </button>
          <div class="menu-divider"></div>
          <button class="menu-item" data-format="audio">
            <span class="item-left">${svgNote}<span class="item-label">Solo Audio</span></span>
            <span class="item-badge">MP3 / M4A</span>
          </button>
        `;

      const template = `
        <style>${styles}</style>
        <div class="panel-wrap" id="panelWrap">
          <!-- Main Pill -->
          <div class="pill ${isAudio ? "audio-pill" : ""}" id="pillBar">
            <!-- Movable Drag Handle -->
            <div class="pill-drag-handle" id="dragHandle" title="Trascina per spostare la barra">
              <svg class="drag-icon" viewBox="0 0 24 24">
                <circle cx="8" cy="6" r="1.6" />
                <circle cx="16" cy="6" r="1.6" />
                <circle cx="8" cy="12" r="1.6" />
                <circle cx="16" cy="12" r="1.6" />
                <circle cx="8" cy="18" r="1.6" />
                <circle cx="16" cy="18" r="1.6" />
              </svg>
            </div>

            <button class="btn-main" id="btnMain" title="${btnTitle}">
              ${brandIconSvg}
              <span id="btnText">${btnLabel}</span>
            </button>

            <div class="pill-divider"></div>

            <button class="btn-dropdown" id="btnDropdown" title="Scegli opzioni di formato e qualità">
              <svg class="arrow-icon" viewBox="0 0 24 24">
                <path d="M6 9l6 6 6-6" />
              </svg>
            </button>

            <button class="btn-close" id="btnClose" title="Nascondi per questa sessione">
              <svg class="close-icon" viewBox="0 0 24 24">
                <path d="M18 6L6 18M6 6l12 12" />
              </svg>
            </button>
          </div>

          <!-- Toast feedback -->
          <div class="toast" id="feedbackToast">
            <svg class="toast-icon" viewBox="0 0 24 24"><path d="M20 6L9 17l-5-5"/></svg>
            <span id="toastMsg">Inviato a Getly!</span>
          </div>

          <!-- Quality Dropdown Menu -->
          <div class="menu" id="qualityMenu">
            ${menuItems}
            <!-- Dynamic sniffed streams list if available -->
            <div id="sniffedContainer" style="display: none;">
              <div class="menu-divider"></div>
              <div class="menu-header">Flussi di rete intercettati</div>
              <div id="sniffedList"></div>
            </div>
          </div>
        </div>
      `;

      this.shadow.innerHTML = template;
    }

    bindEvents(container) {
      const panelWrap = this.shadow.getElementById("panelWrap");
      const pillBar = this.shadow.getElementById("pillBar");
      const dragHandle = this.shadow.getElementById("dragHandle");
      const btnMain = this.shadow.getElementById("btnMain");
      const btnDropdown = this.shadow.getElementById("btnDropdown");
      const btnClose = this.shadow.getElementById("btnClose");
      const qualityMenu = this.shadow.getElementById("qualityMenu");
      const sniffedContainer = this.shadow.getElementById("sniffedContainer");
      const sniffedList = this.shadow.getElementById("sniffedList");

      // Prevent mouse/pointer/touch events on interactive parts from escaping to the underlying page
      const BUBBLE_STOP_EVENTS = [
        "pointerdown",
        "pointerup",
        "pointercancel",
        "mousedown",
        "mouseup",
        "click",
        "dblclick",
        "contextmenu",
        "touchstart",
        "touchend",
        "touchmove",
      ];

      BUBBLE_STOP_EVENTS.forEach((evt) => {
        panelWrap.addEventListener(evt, (e) => {
          e.stopPropagation();
        });
      });

      // Drag state must be declared before hover handlers reference it
      let isDragging = false;
      let hasDragged = false;
      let startPointerX = 0;
      let startPointerY = 0;
      let startHostLeft = 0;
      let startHostTop = 0;
      let lastDragEndTime = 0;

      // Hover on visible pill/menu maintains visibility
      const onPanelEnter = () => {
        this.isMouseOverPanel = true;
        this.showPanel();
        this.clearHideTimer();
      };

      const onPanelLeave = () => {
        if (pillBar.matches(":hover") || qualityMenu.matches(":hover")) return;
        this.isMouseOverPanel = false;
        if (!this.isMenuOpen && !isDragging) {
          this.scheduleHide(2000);
        }
      };

      pillBar.addEventListener("mouseenter", onPanelEnter);
      pillBar.addEventListener("mouseleave", onPanelLeave);
      qualityMenu.addEventListener("mouseenter", onPanelEnter);
      qualityMenu.addEventListener("mouseleave", onPanelLeave);

      // Hover on video/audio container reveals panel
      const hoverTarget =
        container && container !== document.body && container !== document.documentElement
          ? container
          : this.media && this.media !== document.body
            ? this.media
            : null;

      if (hoverTarget) {
        const onContainerEnter = () => {
          if (!this.isDismissed && floatingButtonEnabled) {
            this.showPanel();
            this.clearHideTimer();
          }
        };

        const onContainerLeave = () => {
          if (!this.isMouseOverPanel && !this.isMenuOpen && !isDragging) {
            this.scheduleHide(this.mediaType === "audio" ? 1800 : 600);
          }
        };

        hoverTarget.addEventListener("mouseenter", onContainerEnter);
        hoverTarget.addEventListener("mouseleave", onContainerLeave);
        hoverTarget.addEventListener("mousemove", () => {
          if (!this.isDismissed && floatingButtonEnabled) {
            this.showPanel();
            if (!this.isMouseOverPanel && !this.isMenuOpen && !isDragging) {
              this.scheduleHide(2500);
            }
          }
        });
      }

      // Track viewport scroll, resize, and fullscreen changes so root-mounted pill follows the player
      let rafPending = false;
      const throttledUpdate = () => {
        if (this.isDestroyed || rafPending || isDragging || this.isDismissed) return;
        rafPending = true;
        requestAnimationFrame(() => {
          rafPending = false;
          this.updatePosition();
        });
      };

      this._onScrollResize = throttledUpdate;
      window.addEventListener("scroll", throttledUpdate, { capture: true, passive: true });
      window.addEventListener("resize", throttledUpdate, { passive: true });

      const onFullscreenChange = () => {
        if (this.isDestroyed) return;
        this.mountHost();
        this.updatePosition();
      };
      this._onFullscreenChange = onFullscreenChange;
      document.addEventListener("fullscreenchange", onFullscreenChange);
      document.addEventListener("webkitfullscreenchange", onFullscreenChange);

      // Drag & Drop System (viewport-clamped on fixed host)
      const startDrag = (e) => {
        if (e.button !== 0) return; // Left mouse click only

        isDragging = true;
        hasDragged = false;
        startPointerX = e.clientX;
        startPointerY = e.clientY;

        const pillRect = pillBar.getBoundingClientRect();
        startHostLeft = pillRect.left;
        startHostTop = pillRect.top;

        this.host.style.setProperty("right", "auto", "important");
        this.host.style.setProperty("bottom", "auto", "important");
        this.host.style.setProperty("left", `${Math.round(startHostLeft)}px`, "important");
        this.host.style.setProperty("top", `${Math.round(startHostTop)}px`, "important");

        panelWrap.classList.add("dragging");
        this.clearHideTimer();

        window.addEventListener("pointermove", onPointerMove, { capture: true, passive: false });
        window.addEventListener("pointerup", onPointerUp, { capture: true, passive: false });
        window.addEventListener("pointercancel", onPointerUp, { capture: true, passive: false });
      };

      const onPointerMove = (e) => {
        if (!isDragging) return;

        const dx = e.clientX - startPointerX;
        const dy = e.clientY - startPointerY;

        if (!hasDragged && (Math.abs(dx) > 3 || Math.abs(dy) > 3)) {
          hasDragged = true;
        }

        if (hasDragged) {
          e.preventDefault();
          e.stopPropagation();

          const pillRect = pillBar.getBoundingClientRect();
          const pillW = pillRect.width || 185;
          const pillH = pillRect.height || 34;

          let newLeft = startHostLeft + dx;
          let newTop = startHostTop + dy;

          const maxLeft = Math.max(8, window.innerWidth - pillW - 8);
          const maxTop = Math.max(8, window.innerHeight - pillH - 8);

          newLeft = Math.max(8, Math.min(maxLeft, newLeft));
          newTop = Math.max(8, Math.min(maxTop, newTop));

          this.host.style.setProperty("left", `${Math.round(newLeft)}px`, "important");
          this.host.style.setProperty("top", `${Math.round(newTop)}px`, "important");

          if (this.isMenuOpen) {
            this.positionDropdownMenu();
          }
        }
      };

      const onPointerUp = (e) => {
        if (!isDragging) return;
        isDragging = false;
        panelWrap.classList.remove("dragging");

        window.removeEventListener("pointermove", onPointerMove, { capture: true });
        window.removeEventListener("pointerup", onPointerUp, { capture: true });
        window.removeEventListener("pointercancel", onPointerUp, { capture: true });

        if (hasDragged) {
          lastDragEndTime = Date.now();
          e.preventDefault();
          e.stopPropagation();

          const baseWidth = Math.max(window.innerWidth, 1);
          const baseHeight = Math.max(window.innerHeight, 1);
          const currentLeft = parseFloat(this.host.style.left) || 8;
          const currentTop = parseFloat(this.host.style.top) || 8;
          const xRatio = currentLeft / baseWidth;
          const yRatio = currentTop / baseHeight;

          this.savedPos = { xRatio, yRatio };
          this.hasCustomPosition = true;

          try {
            localStorage.setItem(
              `getly_floating_panel_pos_${this.mediaType}`,
              JSON.stringify(this.savedPos)
            );
          } catch (_) {}
        }
      };

      dragHandle.addEventListener("pointerdown", (e) => {
        e.stopPropagation();
        e.preventDefault();
        startDrag(e);
      });

      pillBar.addEventListener("pointerdown", (e) => {
        const path = e.composedPath ? e.composedPath() : [e.target];
        const isButton = path.some((el) => {
          if (!el || !el.id) return false;
          return el.id === "btnMain" || el.id === "btnDropdown" || el.id === "btnClose";
        });
        if (isButton) return;
        e.stopPropagation();
        startDrag(e);
      });

      btnMain.addEventListener("click", (e) => {
        e.stopPropagation();
        e.preventDefault();
        if (this.isDismissed || this.isDestroyed) return;
        if (Date.now() - lastDragEndTime < 250) return;
        this.triggerDownload(this.mediaType === "audio" ? "audio" : "best");
      });

      btnDropdown.addEventListener("click", (e) => {
        e.stopPropagation();
        e.preventDefault();
        if (this.isDismissed || this.isDestroyed) return;
        if (Date.now() - lastDragEndTime < 250) return;

        this.isMenuOpen = !this.isMenuOpen;
        if (this.isMenuOpen) {
          qualityMenu.classList.add("open");
          this.positionDropdownMenu();
          this.populateSniffedStreams(sniffedContainer, sniffedList);
        } else {
          qualityMenu.classList.remove("open");
        }
      });

      qualityMenu.querySelectorAll(".menu-item").forEach((btn) => {
        btn.addEventListener("click", (e) => {
          e.stopPropagation();
          e.preventDefault();
          if (this.isDismissed || this.isDestroyed) return;
          const format = btn.getAttribute("data-format") || (this.mediaType === "audio" ? "audio" : "best");
          this.isMenuOpen = false;
          qualityMenu.classList.remove("open");
          this.triggerDownload(format);
        });
      });

      btnClose.addEventListener("pointerdown", (e) => {
        e.stopPropagation();
      });

      btnClose.addEventListener("click", (e) => {
        e.stopPropagation();
        e.preventDefault();
        this.dismiss();
      });

      this._onDocClick = (e) => {
        if (this.isDestroyed) return;
        const path = e.composedPath ? e.composedPath() : [];
        if (this.isMenuOpen && !path.includes(this.host) && !this.host.contains(e.target)) {
          this.isMenuOpen = false;
          qualityMenu.classList.remove("open");
          if (!this.isMouseOverPanel) {
            this.scheduleHide(1500);
          }
        }
      };
      document.addEventListener("click", this._onDocClick);
    }

    populateSniffedStreams(containerEl, listEl) {
      if (typeof chrome === "undefined" || !chrome.runtime || !chrome.runtime.sendMessage) return;

      try {
        chrome.runtime.sendMessage({ type: "GET_TAB_MEDIA" }, (response) => {
          if (chrome.runtime.lastError || !response || !Array.isArray(response.media) || response.media.length === 0) {
            containerEl.style.display = "none";
            if (this.isMenuOpen) this.positionDropdownMenu();
            return;
          }

          containerEl.style.display = "block";
          listEl.innerHTML = "";

          const streams = response.media.slice(-4);
          streams.forEach((item) => {
            const itemBtn = document.createElement("button");
            itemBtn.className = "menu-item";
            const isAudioBadge =
              (item.formatBadge || "").toLowerCase() === "mp3" || (item.formatBadge || "").toLowerCase() === "audio";
            const iconSvg = isAudioBadge
              ? `<svg class="item-svg" viewBox="0 0 24 24"><path d="M9 18V5l12-2v13"/><circle cx="6" cy="18" r="3"/><circle cx="18" cy="16" r="3"/></svg>`
              : `<svg class="item-svg" viewBox="0 0 24 24"><polygon points="6 4 20 12 6 20 6 4"/></svg>`;
            itemBtn.innerHTML = `
              <span class="item-left">
                ${iconSvg}
                <span class="item-label" style="max-width: 130px;">${item.filename}</span>
              </span>
              <span class="item-badge">${item.formatBadge || "MEDIA"}</span>
            `;
            itemBtn.addEventListener("click", (e) => {
              e.stopPropagation();
              e.preventDefault();
              this.isMenuOpen = false;
              this.shadow.getElementById("qualityMenu").classList.remove("open");
              try {
                chrome.runtime.sendMessage(
                  {
                    type: "DOWNLOAD_MEDIA_ITEM",
                    item: item,
                    referer: window.location.href,
                  },
                  (res) => {
                    if (chrome.runtime.lastError) {
                      this.showToast(`Errore: ${chrome.runtime.lastError.message}`, true);
                      return;
                    }
                    if (res && res.success) {
                      this.showToast("Inviato a Getly!");
                    } else {
                      this.showToast((res && res.error) || "Errore di invio", true);
                    }
                  }
                );
              } catch (_) {
                this.showToast("Estensione ricaricata: aggiorna la pagina", true);
              }
            });
            listEl.appendChild(itemBtn);
          });

          if (this.isMenuOpen) {
            this.positionDropdownMenu();
          }
        });
      } catch (_) {}
    }

    triggerDownload(format) {
      if (this.isSending || this.isDismissed || this.isDestroyed) return;
      const wrap = this.shadow?.getElementById("panelWrap");
      if (!wrap || !wrap.classList.contains("visible")) return;
      this.isSending = true;

      const targetUrl = resolveMediaTargetUrl(this.media);
      const title = extractMediaTitle(this.media, this.mediaType);

      const btnText = this.shadow.getElementById("btnText");
      const defaultText = this.mediaType === "audio" ? "Scarica audio" : "Scarica video";
      if (btnText) btnText.textContent = "Invio...";

      let settled = false;
      const safetyTimer = setTimeout(() => {
        finish(false, "Timeout invio a Getly");
      }, 10000);

      const finish = (ok, toastMessage) => {
        if (settled) return;
        settled = true;
        clearTimeout(safetyTimer);
        this.isSending = false;
        if (btnText) btnText.textContent = defaultText;
        this.showToast(toastMessage, !ok);
      };

      try {
        chrome.runtime.sendMessage(
          {
            type: "DOWNLOAD_MEDIA_FROM_PAGE",
            mediaType: this.mediaType,
            url: targetUrl,
            title: title,
            format: format,
            referer: window.location.href,
            mediaSrc: this.media ? this.media.currentSrc || this.media.src || "" : "",
          },
          (response) => {
            if (chrome.runtime.lastError) {
              finish(false, `Errore: ${chrome.runtime.lastError.message || "Estensione non raggiungibile"}`);
              return;
            }

            if (response && response.success) {
              const isAudioDownload = this.mediaType === "audio" || (format && format.startsWith("audio"));
              finish(true, isAudioDownload ? "Audio inviato a Getly!" : "Video inviato a Getly!");
            } else {
              const err = response && response.error ? response.error : "Getly offline";
              finish(false, `Errore: ${err}`);
            }
          }
        );
      } catch (_) {
        finish(false, "Estensione ricaricata: aggiorna la pagina");
      }
    }

    showToast(message, isError = false) {
      const toast = this.shadow.getElementById("feedbackToast");
      const toastMsg = this.shadow.getElementById("toastMsg");
      const pillBar = this.shadow.getElementById("pillBar");
      if (!toast || !toastMsg) return;

      toastMsg.textContent = message;
      if (isError) {
        toast.style.background = "#DC2626";
        toast.style.boxShadow = "0 8px 20px rgba(220, 38, 38, 0.4)";
      } else {
        toast.style.background = "#059669";
        toast.style.boxShadow = "0 8px 20px rgba(5, 150, 105, 0.4)";
      }

      toast.classList.add("visible");

      if (pillBar) {
        const pillRect = pillBar.getBoundingClientRect();
        const toastW = toast.offsetWidth || 180;
        const toastH = toast.offsetHeight || 30;
        const vw = window.innerWidth;
        const vh = window.innerHeight;

        if (pillRect.bottom + toastH + 12 <= vh) {
          toast.style.top = "calc(100% + 6px)";
          toast.style.bottom = "auto";
        } else {
          toast.style.bottom = "calc(100% + 6px)";
          toast.style.top = "auto";
        }

        const desiredLeft = pillRect.right - toastW;
        const clampedLeft = Math.max(8, Math.min(vw - toastW - 8, desiredLeft));
        toast.style.left = `${Math.round(clampedLeft - pillRect.left)}px`;
        toast.style.right = "auto";
      }

      setTimeout(() => {
        toast.classList.remove("visible");
      }, 3000);
    }

    showPanel() {
      if (this.isDestroyed || this.isDismissed || !floatingButtonEnabled) return;
      if (this.media && !document.contains(this.media)) {
        this.destroy();
        return;
      }

      // Enforce exclusivity: at most one visible floating bar at a time
      if (currentVisiblePanel && currentVisiblePanel !== this && !currentVisiblePanel.isMenuOpen) {
        currentVisiblePanel.hidePanel(true);
      }
      for (const other of allPanelInstances) {
        if (other !== this && !other.isMenuOpen) {
          other.hidePanel(true);
        }
      }

      if (this.host) {
        this.host.removeAttribute("data-hidden");
        this.host.style.setProperty("display", "block", "important");
      }
      this.mountHost();
      this.updatePosition();
      const wrap = this.shadow.getElementById("panelWrap");
      if (wrap) wrap.classList.add("visible");
      currentVisiblePanel = this;
    }

    hidePanel(force = false) {
      if (!force && (this.isMenuOpen || this.isMouseOverPanel)) return;
      const wrap = this.shadow?.getElementById("panelWrap");
      if (wrap) wrap.classList.remove("visible");
      if (this.host) {
        this.host.setAttribute("data-hidden", "1");
        this.host.style.setProperty("display", "none", "important");
      }
      if (currentVisiblePanel === this) {
        currentVisiblePanel = null;
      }
    }

    dismiss() {
      this.isDismissed = true;
      this.isMenuOpen = false;
      this.isMouseOverPanel = false;
      this.clearHideTimer();
      const qualityMenu = this.shadow?.getElementById("qualityMenu");
      if (qualityMenu) qualityMenu.classList.remove("open");
      const wrap = this.shadow?.getElementById("panelWrap");
      if (wrap) wrap.classList.remove("visible");
      if (currentVisiblePanel === this) {
        currentVisiblePanel = null;
      }
      if (this.host) {
        this.host.setAttribute("data-dismissed", "1");
        this.host.setAttribute("data-hidden", "1");
        this.host.style.setProperty("display", "none", "important");
        this.host.style.setProperty("pointer-events", "none", "important");
        if (this.host.parentNode) {
          this.host.parentNode.removeChild(this.host);
        }
      }
    }

    destroy() {
      if (this.isDestroyed) return;
      this.isDestroyed = true;
      this.isMenuOpen = false;
      this.isMouseOverPanel = false;
      this.clearHideTimer();

      if (this._onScrollResize) {
        window.removeEventListener("scroll", this._onScrollResize, { capture: true });
        window.removeEventListener("resize", this._onScrollResize);
      }
      if (this._onFullscreenChange) {
        document.removeEventListener("fullscreenchange", this._onFullscreenChange);
        document.removeEventListener("webkitfullscreenchange", this._onFullscreenChange);
      }
      if (this._onDocClick) {
        document.removeEventListener("click", this._onDocClick);
      }

      if (this.host && this.host.parentNode) {
        this.host.parentNode.removeChild(this.host);
      }
      allPanelInstances.delete(this);
      if (currentVisiblePanel === this) {
        currentVisiblePanel = null;
      }
    }

    scheduleHide(delayMs) {
      this.clearHideTimer();
      this.hideTimer = setTimeout(() => {
        this.hidePanel();
      }, delayMs);
    }

    clearHideTimer() {
      if (this.hideTimer) {
        clearTimeout(this.hideTimer);
        this.hideTimer = null;
      }
    }
  }

  function toggleAllPanelsVisibility(enabled) {
    document.querySelectorAll(".getly-media-panel-host").forEach((host) => {
      if (host.getAttribute("data-dismissed") === "1") return;
      host.style.setProperty("display", enabled ? "block" : "none", "important");
    });
  }

  // =========================================================================
  // 2. Web Player Monitor (SoundCloud, YouTube Music, Spotify, Bandcamp)
  // =========================================================================
  function ensureWebAudioPanel(container, siteName) {
    if (globalWebAudioPanel && globalWebAudioPanel.isDismissed) {
      return;
    }
    if (!globalWebAudioPanel || !document.body.contains(globalWebAudioPanel.host)) {
      globalWebAudioPanel = new MediaPanelInstance(null, "audio", { container });
    } else {
      globalWebAudioPanel.showPanel();
      globalWebAudioPanel.scheduleHide(6000);
    }
  }

  function checkActiveMusicPlayers() {
    // 1. SoundCloud: check bottom play bar or sound playing state
    if (window.location.hostname.includes("soundcloud.com")) {
      const isPlaying = Boolean(
        document.querySelector(
          ".playControl.playing, button.playControl[title*='Pause'], button.playControls__play[aria-label*='Pause'], .sc-button-pause, .playButton.playing"
        )
      );
      const hasTrackInPlayer = Boolean(
        document.querySelector(".playbackSoundBadge__titleLink, .soundTitle__title")
      );
      if (isPlaying || hasTrackInPlayer) {
        const scBar = document.querySelector(".playControls, .playControls__elements") || document.body;
        ensureWebAudioPanel(scBar, "soundcloud");
      }
      return;
    }

    // 2. YouTube Music
    if (window.location.hostname.includes("music.youtube.com")) {
      const bar = document.querySelector("ytmusic-player-bar");
      const isPlaying = Boolean(
        bar &&
          (bar.hasAttribute("is-playing") ||
            document.querySelector("ytmusic-player-bar #play-pause-button[title*='Paus']"))
      );
      if (isPlaying && bar) {
        ensureWebAudioPanel(bar, "ytmusic");
      }
      return;
    }

    // 3. Spotify Web
    if (window.location.hostname.includes("spotify.com")) {
      const isPlaying = Boolean(
        document.querySelector("button[data-testid='control-button-playpause'][aria-label*='Paus']")
      );
      if (isPlaying) {
        const spBar =
          document.querySelector("footer[data-testid='now-playing-bar'], [data-testid='now-playing-widget']") ||
          document.body;
        ensureWebAudioPanel(spBar, "spotify");
      }
      return;
    }

    // 4. Bandcamp
    if (window.location.hostname.includes("bandcamp.com")) {
      const isPlaying = Boolean(document.querySelector(".playbutton.playing, .playing .playbutton"));
      if (isPlaying) {
        const bcPlayer = document.querySelector(".inline_player, #trackInfoInner") || document.body;
        ensureWebAudioPanel(bcPlayer, "bandcamp");
      }
      return;
    }
  }

  // =========================================================================
  // 3. Network Sniffer Real-time Listener (from background.js)
  // =========================================================================
  if (typeof chrome !== "undefined" && chrome.runtime && chrome.runtime.onMessage) {
    chrome.runtime.onMessage.addListener((request) => {
      if (request.type === "MEDIA_SNIFFED" && request.mediaItem) {
        const item = request.mediaItem;
        const badge = (item.formatBadge || "").toLowerCase();
        const mime = (item.mimeType || "").toLowerCase();
        const url = (item.url || "").toLowerCase();

        const isAudio =
          badge === "mp3" ||
          badge === "audio" ||
          mime.startsWith("audio/") ||
          url.includes(".mp3") ||
          url.includes(".m4a") ||
          url.includes(".aac") ||
          url.includes(".flac") ||
          url.includes(".wav") ||
          url.includes(".ogg") ||
          url.includes(".opus") ||
          window.location.hostname.includes("soundcloud.com") ||
          window.location.hostname.includes("music.youtube.com") ||
          window.location.hostname.includes("spotify.com") ||
          window.location.hostname.includes("bandcamp.com");

        if (isAudio) {
          const container =
            document.querySelector(".playControls, ytmusic-player-bar, .playback-bar, [data-testid='now-playing-widget']") ||
            document.body;
          ensureWebAudioPanel(container, "sniffer");
        }
      }
    });
  }

  function onPlaybackDetected(mediaType, src) {
    if (mediaType === "audio") {
      const container =
        document.querySelector(".playControls, ytmusic-player-bar, .playback-bar, [data-testid='now-playing-widget']") ||
        document.body;
      ensureWebAudioPanel(container, "playback-event");
    }
  }

  /**
   * Evaluates a DOM media element (video or audio) and attaches a floating panel if appropriate
   */
  function handleMediaElement(media) {
    if (!media || !(media instanceof HTMLMediaElement)) return;
    if (activePanels.has(media)) return;

    const isAudio = media.tagName.toLowerCase() === "audio";
    const isVideo = media.tagName.toLowerCase() === "video";
    const type = determineMediaType(media);

    if (isVideo) {
      const rect = media.getBoundingClientRect();
      const isVisible = isElementActuallyVisible(media);
      const isYouTubePlayer =
        window.location.hostname.includes("youtube.com") &&
        media.closest("#movie_player, .html5-video-player") !== null;
      const isMusicSite = type === "audio";

      if (!isVisible && !isYouTubePlayer && !isMusicSite) {
        return;
      }

      if (isDecorativeAutoplayVideo(media) && (rect.width < 320 || rect.height < 180)) {
        return;
      }
    } else if (isAudio) {
      const hasSrc = Boolean(media.src || media.currentSrc || media.querySelector("source"));
      const isPlaying = !media.paused && media.currentTime > 0;
      const hasControls = media.hasAttribute("controls");

      if (!hasSrc && !isPlaying && !hasControls) {
        return;
      }
    }

    const panel = new MediaPanelInstance(media, type, {
      autoShow: shouldAutoShowPanel(media, type),
    });
    activePanels.set(media, panel);
  }

  /**
   * Scans document for both video and audio elements
   */
  function scanAndAttachMedia() {
    // Prune panels whose <video>/<audio> element was removed from the DOM (e.g. carousel slide / SPA change)
    for (const panel of Array.from(allPanelInstances)) {
      if (panel.media && !document.contains(panel.media)) {
        panel.destroy();
      }
    }

    checkActiveMusicPlayers();

    const mediaElements = document.querySelectorAll("video, audio");
    mediaElements.forEach((el) => {
      handleMediaElement(el);
    });
  }

  // Initial scan
  scanAndAttachMedia();

  // Real-time playback event listener (capture phase catches ANY audio/video starting playback)
  const onMediaPlaybackStarted = (e) => {
    const target = e.target;
    if (!target || !(target instanceof HTMLMediaElement)) return;

    // Never auto-popup for muted looping background videos (e.g. Steam micro-trailers / store previews)
    if (
      target.tagName.toLowerCase() === "video" &&
      (isDecorativeAutoplayVideo(target) || (target.muted && !target.controls))
    ) {
      return;
    }

    let panel = activePanels.get(target);
    if (!panel) {
      handleMediaElement(target);
      panel = activePanels.get(target);
    }
    if (panel) {
      panel.showPanel();
      panel.scheduleHide(panel.mediaType === "audio" ? 6000 : 3500);
    }
  };

  document.addEventListener("play", onMediaPlaybackStarted, true);
  document.addEventListener("playing", onMediaPlaybackStarted, true);

  // Periodic and MutationObserver monitoring for dynamically loaded players (SPA, SoundCloud, YouTube)
  const observer = new MutationObserver(() => {
    scanAndAttachMedia();
  });

  observer.observe(document.body || document.documentElement, {
    childList: true,
    subtree: true,
  });

  // SPA navigation events
  window.addEventListener("yt-navigate-finish", () => {
    setTimeout(scanAndAttachMedia, 600);
  });
  window.addEventListener("spfdone", () => {
    setTimeout(scanAndAttachMedia, 600);
  });

  // Re-scan periodically (every 1.5s) to catch delayed audio/video rendering or track change
  setInterval(scanAndAttachMedia, 1500);
})();
