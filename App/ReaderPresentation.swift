import Foundation

enum ReaderPresentation {
    /// App-owned handlers; publisher scripts remain disabled.
    static let videoPlayback = """
      document.addEventListener('play', function(event) {
        const video = event.target;
        if (video.tagName !== 'VIDEO') return;
        video.dataset.readerRequestedPlay = 'true';
        const error = (video.nextElementSibling && video.nextElementSibling.matches('[data-reader-video-error]') ? video.nextElementSibling : null);
        if (error) error.remove();
        window.webkit.messageHandlers.cacheVideo.postMessage(video.currentSrc || video.src);
      }, true);
      document.addEventListener('error', function(event) {
        const video = event.target;
        if (video.tagName !== 'VIDEO') return;
        const remote = video.getAttribute('data-reader-video-remote');
        if (remote) {
          video.removeAttribute('data-reader-video-remote');
          video.src = remote;
          video.load();
          if (video.dataset.readerRequestedPlay === 'true') video.play().catch(function() {});
          return;
        }
        if ((video.nextElementSibling && video.nextElementSibling.matches('[data-reader-video-error]') ? video.nextElementSibling : null)) return;
        const retry = document.createElement('button');
        retry.setAttribute('data-reader-video-error', '');
        retry.textContent = 'Video could not play. Retry';
        retry.addEventListener('click', function() {
          retry.remove();
          video.load();
          video.play().catch(function() {});
        });
        video.insertAdjacentElement('afterend', retry);
      }, true);
      window.addEventListener('pagehide', function() {
        document.querySelectorAll('video').forEach(function(video) { video.pause(); });
      });
      """

    static func navigation(initialOffset: Double) -> String {
        """
        const scrollKey = document.documentElement.getAttribute('data-reader-key');
        let restoring = \(initialOffset) > 0 ? \(initialOffset) : null;
        const restoreUntil = Date.now() + 8000;
        let scrollTimer = null, lastOffset = null, lastFlushedOffset = null;
        const reportScroll = (flush = false) => {
          clearTimeout(scrollTimer);
          scrollTimer = null;
          const offset = window.scrollY;
          if (!scrollKey || (flush ? offset === lastFlushedOffset : offset === lastOffset)) return;
          lastOffset = offset;
          lastFlushedOffset = flush ? offset : null;
          window.webkit.messageHandlers.readerScroll.postMessage({key: scrollKey, offset, flush});
        };
        const restore = () => {
          if (restoring === null) return;
          if (Math.abs(window.scrollY - restoring) >= 1) window.scrollTo(0, restoring);
          if (Date.now() >= restoreUntil) { restoring = null; reportScroll(); }
        };
        const stopRestore = () => { restoring = null; };
        for (const type of ['touchstart', 'pointerdown', 'wheel', 'keydown'])
          document.addEventListener(type, stopRestore, {passive: true});
        if (restoring !== null) {
          const observer = new ResizeObserver(restore);
          observer.observe(document.body);
          setTimeout(() => { restore(); observer.disconnect(); }, 8100);
        }
        window.addEventListener('scroll', () => {
          if (restoring === null && scrollTimer === null) scrollTimer = setTimeout(reportScroll, 100);
        }, {passive: true});
        const flushScroll = () => { if (restoring === null) reportScroll(true); };
        window.addEventListener('pagehide', flushScroll);
        document.addEventListener('visibilitychange', () => { if (document.hidden) flushScroll(); });
        document.addEventListener('click', event => {
          const link = event.target.closest('a[href]');
          if (!link) return;
          event.preventDefault();
          reportScroll(true);
          window.webkit.messageHandlers.readerLink.postMessage({url: link.href, external: link.hasAttribute('data-reader-original-link')});
        });
        """
    }

    // Run in WebKit’s isolated client world after parsing the local article.
    // Leave other frames, photos and posters deferred until promotion.
    // Removing the deferred URL keeps afterFirstFrame from resetting the player.
    static let warmPlayer = """
        \(requestCue)
        window.webkit.messageHandlers.readerWarm.postMessage(document.documentElement.getAttribute('data-reader-key'));
        """

    static let afterFirstFrame = """
        (() => {
          const key = document.documentElement.getAttribute('data-reader-key');
          if (!key) return;

          const photos = document.querySelectorAll('img[data-reader-src]');
          const addPreview = photo => {
            const frame = document.createElement('span');
            frame.className = 'reader-photo';
            const link = photo.closest('a[href]');
            const target = link && link.childElementCount === 1 && link.firstElementChild === photo
              && !link.textContent.trim() ? link : photo;
            target.replaceWith(frame);
            const button = document.createElement('button');
            button.type = 'button';
            button.setAttribute('aria-label', 'Preview image');
            button.addEventListener('click', event => {
              event.preventDefault();
              event.stopPropagation();
              window.webkit.messageHandlers.readerPreview.postMessage({key, src: photo.src, alt: photo.alt});
            });
            frame.append(target, button);
          };
          const updatePhotos = (setup = false) => {
            const column = document.querySelector('article')?.clientWidth || window.innerWidth;
            const pixels = Math.min(4096, Math.max(1, column * window.devicePixelRatio));
            const width = Math.ceil(pixels / 128) * 128;
            for (const photo of photos) {
              if (setup) addPreview(photo);
              const original = new URL(photo.dataset.readerSrc);
              original.protocol = 'reader-image:';
              original.search = '?' + width + (original.search ? '&' + original.search.slice(1) : '');
              if (photo.getAttribute('src') !== original.href) photo.src = original.href;
            }
          };
          updatePhotos(true);
          window.addEventListener('resize', () => updatePhotos());
          requestAnimationFrame(function() { requestAnimationFrame(function() {
            window.webkit.messageHandlers.readerReady.postMessage(key);
            for (const element of document.querySelectorAll('iframe[data-reader-src]')) {
              element.setAttribute('src', element.getAttribute('data-reader-src'));
              element.removeAttribute('data-reader-src');
            }
            for (const video of document.querySelectorAll('video[data-reader-poster]')) {
              video.setAttribute('poster', video.getAttribute('data-reader-poster'));
              video.removeAttribute('data-reader-poster');
            }
          }); });
        })();
        """
}


extension ReaderPresentation {
    static var embedBaseURL: URL? {
        guard let bundle = Bundle.main.bundleIdentifier else { return nil }
        return URL(string: "https://\(bundle.lowercased())/")
    }

    // Only the generated player bootstrap and its versioned widget script.
    static let playerScripts = "https://www.youtube.com/iframe_api https://www.youtube.com/s/player/"

    // Install in the page world before the isolated reader requests a cue.
    // The reader's message handlers remain inaccessible to provider scripts.
    static let cueListener = """
        document.addEventListener('readerCue', function(event) {
          const frame = event.target;
          if (frame.tagName !== 'IFRAME') return;
          const source = frame.getAttribute('data-reader-src') || '';
          const prefix = 'https://www.youtube-nocookie.com/embed/';
          if (!source.startsWith(prefix)) return;
          const id = source.slice(prefix.length).split('?')[0];
          if (!/^[A-Za-z0-9_-]{11}$/.test(id)) return;
          event.preventDefault();
          frame.removeAttribute('data-reader-src');
          const slot = document.createElement('div');
          slot.className = 'reader-player';
          frame.replaceWith(slot);
          let finished = false, requested = false;
          const report = name => document.dispatchEvent(new Event(name));
          const fallback = () => {
            if (finished) return;
            finished = true;
            clearTimeout(timer);
            report('readerCueFallback');
            slot.replaceWith(frame);
            frame.src = source;
          };
          const timer = setTimeout(fallback, 6000);
          window.onYouTubeIframeAPIReady = () => {
            if (finished) return;
            const mount = document.createElement('div');
            slot.appendChild(mount);
            try {
              new YT.Player(mount, {
                host: 'https://www.youtube-nocookie.com',
                width: '100%', height: '100%',
                playerVars: {playsinline: 1, autoplay: 0, controls: 1, origin: location.origin},
                events: {
                  onReady(e) {
                    if (finished || requested) return;
                    requested = true;
                    report('readerPlayerReady');
                    try { e.target.cueVideoById(id); } catch (_) { fallback(); }
                  },
                  onStateChange(e) {
                    if (finished || !requested) return;
                    // Do not replace a player the user already started.
                    if (e.data === 5 || e.data === 1 || e.data === 3) {
                      finished = true;
                      clearTimeout(timer);
                      if (e.data === 5) report('readerCued');
                    }
                  },
                  onError: fallback
                }
              });
            } catch (_) { fallback(); }
          };
          const api = document.createElement('script');
          api.src = 'https://www.youtube.com/iframe_api';
          api.onerror = fallback;
          document.head.appendChild(api);
        }, {once: true});
        """

    static let requestCue = """
        (() => {
          const frame = document.querySelector('iframe[data-reader-src^="https://www.youtube-nocookie.com/embed/"]');
          if (!frame) return;
          frame.setAttribute('loading', 'eager');
          if (frame.dispatchEvent(new Event('readerCue', {bubbles:true, cancelable:true}))) {
            frame.setAttribute('src', frame.getAttribute('data-reader-src'));
            frame.removeAttribute('data-reader-src');
          }
        })();
        """
}
