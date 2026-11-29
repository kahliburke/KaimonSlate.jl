// Slate animation player — a precomputed frame stack played back entirely in the browser.
// See ANIMATION_PIPELINE_DESIGN.md. The cell JSON carries a small manifest (per animation) with a
// `framesUrl` (gzip'd UInt8 stack, browser-gunzipped on fetch) + `lutUrl` (256×RGBA colormap).
// Rendering is GPU-first: the stack is one WebGL2 R8 TEXTURE_2D_ARRAY, colormapped + bilinearly and
// temporally interpolated + dithered in a fragment shader. Playback runs off a wall clock with
// frame-drop (never accumulates lag); nothing touches Julia during playback.
(function () {
  'use strict';

  const players = (window._animPlayers = window._animPlayers || {});   // cellId -> [SlatePlayer]

  // ── Reconcile players for a cell against its manifests (mirrors renderCharts) ────────────────
  // Returns whether it actually mounted. The caller memoizes on the spec array to avoid re-mounting
  // on every unrelated re-render, and it must NOT record that memo for a render that did not happen:
  // the host may not be in the DOM yet (the cell's output arrives over two transports, and Preact
  // may not have committed the `.anim` div when the first one lands). Recording it anyway marked
  // the animation as rendered forever, and the player only appeared after a full page reload.
  window.renderAnimation = function renderAnimation(c) {
    const host = document.querySelector('#cell-' + c.id + ' .anim');
    if (!host) return false;
    const specs = c.animations || [];
    let insts = players[c.id] || (players[c.id] = []);
    // Reconcile against the ARRAY as well as the DOM. A cell remounts under the same id whenever it
    // is re-parented (gaining or losing a `column=N` tag moves it in or out of the row wrapper), and
    // it comes back with an empty `.anim` host while `players[id]` still holds the old players. The
    // two counts then disagree, the loops below mount fresh boxes, and `setManifest` goes to the
    // OLD players — which are attached to detached nodes, so the new boxes stay blank and the old
    // frame stacks are never released. Start over when they have drifted apart.
    if (insts.length !== host.children.length) {
      insts.forEach(p => p && p.dispose());
      insts.length = 0;
      host.innerHTML = '';
    }
    while (host.children.length > specs.length) {                 // dispose extras
      host.removeChild(host.lastChild);
      const p = insts.pop(); p && p.dispose();
    }
    while (host.children.length < specs.length) {                 // mount new
      const box = document.createElement('div');
      box.className = 'animplayer';
      host.appendChild(box);
      insts.push(new SlatePlayer(box));
    }
    specs.forEach((s, i) => insts[i].setManifest(s));
    return true;
  };

  // Release a cell's players and forget them. Called from the cell's unmount cleanup, beside the
  // inline-chart disposal — a frame stack is a WebGL texture array, so an unreleased one holds real
  // GPU memory for the life of the page.
  window.disposeAnimations = function disposeAnimations(cellId) {
    const insts = players[cellId];
    if (!insts) return;
    insts.forEach(p => { try { p && p.dispose(); } catch (_) {} });
    delete players[cellId];
  };

  const VERT = `#version 300 es
  in vec2 p; out vec2 uv;
  void main(){ uv = vec2((p.x+1.0)*0.5, (1.0-(p.y+1.0)*0.5)); gl_Position = vec4(p,0.0,1.0); }`;

  // Fragment: sample two adjacent layers, mix by the fractional frame (temporal lerp), add a small
  // ordered dither, then look the scalar up in the colormap LUT.
  const FRAG = `#version 300 es
  precision highp float; precision highp sampler2DArray;
  in vec2 uv; out vec4 outColor;
  uniform sampler2DArray frames; uniform sampler2D lut;
  uniform float layer; uniform int n; uniform float dither;
  const mat4 bayer = mat4(
     0.0, 8.0, 2.0,10.0, 12.0, 4.0,14.0, 6.0,
     3.0,11.0, 1.0, 9.0, 15.0, 7.0,13.0, 5.0) / 16.0;
  void main(){
    float f0 = floor(layer);
    float f1 = min(f0 + 1.0, float(n - 1));
    float fr = layer - f0;
    float v0 = texture(frames, vec3(uv, f0)).r;
    float v1 = texture(frames, vec3(uv, f1)).r;
    float v = mix(v0, v1, fr);
    if (dither > 0.5) {
      int bx = int(mod(gl_FragCoord.x, 4.0)); int by = int(mod(gl_FragCoord.y, 4.0));
      v += (bayer[bx][by] - 0.5) / 255.0;
    }
    v = clamp(v, 0.0, 1.0);
    outColor = texture(lut, vec2(v, 0.5));
  }`;

  // Fragment for kind=:image (RGBA8 frames, real color — no LUT/dither, just temporal lerp).
  const FRAG_IMG = `#version 300 es
  precision highp float; precision highp sampler2DArray;
  in vec2 uv; out vec4 outColor;
  uniform sampler2DArray frames; uniform float layer; uniform int n;
  void main(){
    float f0 = floor(layer);
    float f1 = min(f0 + 1.0, float(n - 1));
    float fr = layer - f0;
    vec4 c0 = texture(frames, vec3(uv, f0));
    vec4 c1 = texture(frames, vec3(uv, f1));
    outColor = mix(c0, c1, fr);
  }`;

  // Stable per-id colors for overlay markers/trails (e.g. tracked-object identity).
  const OVERLAY_COLORS = ['#ff5252', '#40c4ff', '#ffd740', '#69f0ae', '#e040fb', '#ff6e40', '#18ffff', '#eeff41'];

  function compile(gl, type, src) {
    const s = gl.createShader(type); gl.shaderSource(s, src); gl.compileShader(s);
    if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) { console.warn('anim shader:', gl.getShaderInfoLog(s)); }
    return s;
  }

  class SlatePlayer {
    constructor(box) {
      this.box = box;
      this.manifest = null; this.key = '';
      this.frames = null; this.lut = null;          // Uint8Array stack + 256*4 LUT
      this.N = 0; this.H = 0; this.W = 0;
      this.kind = 'heatmap'; this.overlay = null;   // 'heatmap' (scalar+LUT) or 'image' (RGBA video)
      this.fps = 30; this.times = null;
      this.playing = false; this.loop = true; this.speed = 1;
      this.t0 = 0; this.layer = 0;                   // wall-clock anchor + current fractional frame
      this.visible = false; this.raf = 0; this.fetching = false;
      this._buildDom();
      // Lazy: fetch the stack only when the player scrolls into view; pause when it leaves.
      this.io = new IntersectionObserver((es) => {
        const vis = es.some(e => e.isIntersecting);
        this.visible = vis;
        if (vis) { this._ensureData(); if (this._wantAutoplay) this.play(); }
        else this._stopLoop();
      }, { rootMargin: '400px 0px' });
      this.io.observe(this.box);
      document.addEventListener('visibilitychange', this._onVis = () => {
        if (document.hidden) this._stopLoop(); else if (this.playing) this._startLoop();
      });
    }

    _buildDom() {
      const b = this.box;
      b.innerHTML =
        '<div class="anim-stage"><div class="anim-canvas-wrap">' +
        '<canvas class="anim-canvas"></canvas><canvas class="anim-overlay"></canvas></div>' +
        '<canvas class="anim-cbar" title="colorbar"></canvas></div>' +
        '<div class="anim-axes"></div>' +
        '<div class="anim-bar">' +
          '<button class="anim-play" title="Play/Pause (space)">' + _ic('play') + '</button>' +
          '<input class="anim-scrub" type="range" min="0" max="0" step="1" value="0">' +
          '<span class="anim-time">0 / 0</span>' +
          '<select class="anim-speed" title="Speed">' +
            '<option value="0.25">0.25×</option><option value="0.5">0.5×</option>' +
            '<option value="1" selected>1×</option><option value="2">2×</option><option value="4">4×</option>' +
          '</select>' +
          '<button class="anim-loop anim-on" title="Loop">↻</button>' +
        '</div>';
      this.canvas = b.querySelector('.anim-canvas');
      this.overlayCanvas = b.querySelector('.anim-overlay');
      this.octx = this.overlayCanvas.getContext('2d');
      this.cbar = b.querySelector('.anim-cbar');
      this.axes = b.querySelector('.anim-axes');
      this.elPlay = b.querySelector('.anim-play');
      this.elScrub = b.querySelector('.anim-scrub');
      this.elTime = b.querySelector('.anim-time');
      this.elSpeed = b.querySelector('.anim-speed');
      this.elLoop = b.querySelector('.anim-loop');
      this.elPlay.onclick = () => this.toggle();
      this.elScrub.oninput = () => { this.pause(); this.layer = +this.elScrub.value; this._draw(); this._tick(); };
      this.elSpeed.onchange = () => { this.speed = +this.elSpeed.value; this.t0 = 0; };
      this.elLoop.onclick = () => { this.loop = !this.loop; this.elLoop.classList.toggle('anim-on', this.loop); };
      // Keyboard transport when focused within the player.
      b.tabIndex = 0;
      b.onkeydown = (e) => {
        if (e.key === ' ') { e.preventDefault(); this.toggle(); }
        else if (e.key === 'ArrowRight') { e.preventDefault(); this.step(e.shiftKey ? 10 : 1); }
        else if (e.key === 'ArrowLeft') { e.preventDefault(); this.step(e.shiftKey ? -10 : -1); }
      };
    }

    setManifest(m) {
      const key = (m && m.framesUrl) || '', lutKey = (m && m.lutUrl) || '';
      const sameStack = (key === this.key), sameLut = (lutKey === this._lutKey);
      this.manifest = m;
      // Display config can change WITHOUT the frame stack changing (e.g. editing x/y ranges, title,
      // clim, colormap), so always refresh it + the axes — don't early-return on a matching framesUrl.
      this.N = (m.shape && m.shape[0]) || 0;
      this.H = (m.shape && m.shape[1]) || 0;
      this.W = (m.shape && m.shape[2]) || 0;
      this.animId = m.animId || '';
      this.fps = m.fps || 30;
      this.times = (m.times && m.times.length === this.N) ? m.times : null;
      this.dither = !(m.dither === false);
      this.kind = m.kind === 'image' ? 'image' : 'heatmap';
      this.overlay = m.overlay || null;                 // frame-synced markers, either kind
      this.cbar.style.display = this.kind === 'image' ? 'none' : '';
      // Only adopt the manifest's loop/autoplay on a NEW stack — don't override the user's live toggle
      // or restart playback on an unrelated axis edit.
      if (!sameStack) {
        this.loop = !(m.controls && m.controls.loop === false);
        this.elLoop.classList.toggle('anim-on', this.loop);
        this._wantAutoplay = !!(m.controls && m.controls.autoplay) &&
          !window.matchMedia('(prefers-reduced-motion: reduce)').matches;
      }
      this._renderAxes();
      if (sameStack) {
        if (this.gl) {
          this.gl.useProgram(this.prog);
          this.gl.uniform1f(this.gl.getUniformLocation(this.prog, 'dither'), this.dither ? 1 : 0);
        }
        if (!sameLut) { this._lutKey = lutKey; this._reloadLut(); }   // colormap changed, frames didn't
        this._draw();
        return;                                       // frames unchanged → keep playing, config refreshed
      }
      // New frame stack → reset and (lazily) reload everything.
      this.key = key; this._lutKey = lutKey;
      this._lastFrame = -1;
      this.frames = null; this.lut = null; this.tex = null;
      this.elScrub.max = String(Math.max(0, this.N - 1));
      this.layer = 0;
      if (this.visible) this._ensureData();
    }

    // Re-fetch just the LUT (colormap changed but frames didn't) and recolor in place. Not applicable
    // in image mode — true color, no colormap.
    async _reloadLut() {
      if (this.kind === 'image' || !this.manifest || !this.manifest.lutUrl) return;
      try {
        const lb = await fetch(this._url(this.manifest.lutUrl)).then(r => r.arrayBuffer());
        this.lut = new Uint8Array(lb);
        if (this.gl && this.lutTex) {
          const gl = this.gl; gl.bindTexture(gl.TEXTURE_2D, this.lutTex);
          gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 256, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, this.lut);
        }
        this._drawCbar(); this._draw();
      } catch (_) {}
    }

    async _ensureData() {
      if (this.frames || this.fetching || !this.key) return;
      this.fetching = true;
      this.box.classList.add('anim-loading');
      const key = this.key;   // a re-run can swap the manifest while this stack downloads
      try {
        const [fb, lb] = await Promise.all([
          fetch(this._url(this.manifest.framesUrl)).then(r => r.arrayBuffer()),
          fetch(this._url(this.manifest.lutUrl)).then(r => r.arrayBuffer()),
        ]);
        if (key !== this.key) return;                              // stale: the finally fetches the current one
        this.frames = new Uint8Array(fb);
        this.lut = new Uint8Array(lb);
        this._initGL();
        this._draw();
        if (this._wantAutoplay) this.play();
      } catch (e) { console.warn('anim fetch failed', e); }
      finally {
        this.fetching = false; this.box.classList.remove('anim-loading');
        if (key !== this.key) this._ensureData();
      }
    }

    _url(u) { return (window.apiBase ? window.apiBase : '') + u; }   // base-URL safe (matches blob URLs)

    // ── WebGL2 setup (falls back to a 2-D canvas renderer) ────────────────────────────────────
    _initGL() {
      const gl = this.canvas.getContext('webgl2', { antialias: false, premultipliedAlpha: false });
      if (!gl) { this.gl = null; this._initLUT2D(); return; }
      this.gl = gl;
      this.imageMode = this.kind === 'image';
      const prog = gl.createProgram();
      gl.attachShader(prog, compile(gl, gl.VERTEX_SHADER, VERT));
      gl.attachShader(prog, compile(gl, gl.FRAGMENT_SHADER, this.imageMode ? FRAG_IMG : FRAG));
      gl.bindAttribLocation(prog, 0, 'p'); gl.linkProgram(prog);
      this.prog = prog; gl.useProgram(prog);
      const quad = new Float32Array([-1,-1, 1,-1, -1,1, -1,1, 1,-1, 1,1]);
      const vbo = gl.createBuffer(); gl.bindBuffer(gl.ARRAY_BUFFER, vbo);
      gl.bufferData(gl.ARRAY_BUFFER, quad, gl.STATIC_DRAW);
      gl.enableVertexAttribArray(0); gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
      // Frame stack → 2D array texture. Heatmap: single-channel R8 + a colormap LUT. Image (real
      // video/RGB frames): RGBA8, sampled directly — no LUT. Both LINEAR for free bilinear spatial
      // interpolation.
      const tex = gl.createTexture(); gl.bindTexture(gl.TEXTURE_2D_ARRAY, tex);
      gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
      gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
      gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
      gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
      gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
      if (this.imageMode) {
        gl.texImage3D(gl.TEXTURE_2D_ARRAY, 0, gl.RGBA8, this.W, this.H, this.N, 0, gl.RGBA, gl.UNSIGNED_BYTE, this.frames);
      } else {
        gl.texImage3D(gl.TEXTURE_2D_ARRAY, 0, gl.R8, this.W, this.H, this.N, 0, gl.RED, gl.UNSIGNED_BYTE, this.frames);
      }
      this.tex = tex;
      if (!this.imageMode) {
        // LUT → 256×1 RGBA texture (heatmap only).
        const lt = gl.createTexture(); gl.bindTexture(gl.TEXTURE_2D, lt);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 256, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, this.lut);
        this.lutTex = lt;
        gl.uniform1i(gl.getUniformLocation(prog, 'lut'), 1);
        gl.uniform1f(gl.getUniformLocation(prog, 'dither'), this.dither ? 1 : 0);
      } else {
        this.lutTex = null;
      }
      gl.uniform1i(gl.getUniformLocation(prog, 'frames'), 0);
      gl.uniform1i(gl.getUniformLocation(prog, 'n'), this.N);
      this.uLayer = gl.getUniformLocation(prog, 'layer');
      this._sizeCanvas();
      if (!this.imageMode) this._drawCbar();
    }

    _initLUT2D() {  // CPU fallback: precompute an ImageData per draw (nearest frame, no temporal lerp)
      this.imageMode = this.kind === 'image';
      this.ctx2d = this.canvas.getContext('2d');
      this.canvas.width = this.W; this.canvas.height = this.H;
      this._img = this.ctx2d.createImageData(this.W, this.H);
      this._sizeCanvas();
      if (!this.imageMode) this._drawCbar();
    }

    _sizeCanvas() {
      // Honor the data aspect ratio (fixes squished heatmaps); back the canvas at on-screen size ×dpr
      // so the GPU upscales the texture smoothly (LINEAR) rather than scaling a tiny bitmap.
      //
      // Aspect is preserved throughout, so height and width are two ways of saying the same thing and
      // the cell width is always the hard bound. Without a constraint the height follows the aspect
      // unbounded, which is a wall for a stack taller than it is wide — hence maxheight.
      const box = Math.max(80, this.box.clientWidth || 320);
      const sz = (this.manifest && this.manifest.size) || {};
      const aspect = this.H / Math.max(1, this.W);
      let cssW = sz.width ? Math.min(sz.width, box) : box;
      let cssH = Math.round(cssW * aspect);
      if (sz.height) {
        cssH = sz.height;
        cssW = Math.round(cssH / Math.max(1e-6, aspect));
        if (cssW > box) { cssW = box; cssH = Math.round(cssW * aspect); }
      }
      if (sz.maxheight && cssH > sz.maxheight) {
        cssH = sz.maxheight;
        cssW = Math.round(cssH / Math.max(1e-6, aspect));
      }
      this.canvas.style.width = cssW + 'px'; this.canvas.style.height = cssH + 'px';
      if (this.gl) {
        const dpr = Math.min(2, window.devicePixelRatio || 1);
        this.canvas.width = Math.round(cssW * dpr); this.canvas.height = Math.round(cssH * dpr);
        this.gl.viewport(0, 0, this.canvas.width, this.canvas.height);
      }
      // Overlay canvas always tracks the on-screen size at dpr, independent of the GL/2D frame path.
      const odpr = Math.min(2, window.devicePixelRatio || 1);
      this.overlayCanvas.style.width = cssW + 'px'; this.overlayCanvas.style.height = cssH + 'px';
      this.overlayCanvas.width = Math.round(cssW * odpr); this.overlayCanvas.height = Math.round(cssH * odpr);
    }

    _drawCbar() {
      const c = this.cbar, n = 128; c.width = 14; c.height = n;
      const ctx = c.getContext('2d'); const img = ctx.createImageData(14, n);
      for (let y = 0; y < n; y++) {
        const v = 1 - y / (n - 1); const idx = Math.min(255, Math.max(0, Math.round(v * 255)));
        const r = this.lut[idx*4], g = this.lut[idx*4+1], b = this.lut[idx*4+2];
        for (let x = 0; x < 14; x++) { const o = (y*14+x)*4; img.data[o]=r; img.data[o+1]=g; img.data[o+2]=b; img.data[o+3]=255; }
      }
      ctx.putImageData(img, 0, 0);
    }

    _renderAxes() {
      const ax = this.manifest && this.manifest.axes; if (!ax) { this.axes.textContent = ''; return; }
      const fmt = (v) => (Math.abs(v) >= 1000 || (v !== 0 && Math.abs(v) < 0.01)) ? v.toExponential(1) : (+v.toFixed(3));
      const rng = (a) => (a && a.length) ? (fmt(a[0]) + ' … ' + fmt(a[a.length-1])) : '';
      const parts = [];
      if (ax.title) parts.push('<b>' + ax.title + '</b>');
      if (ax.x && ax.x.length) parts.push('x: ' + rng(ax.x));
      if (ax.y && ax.y.length) parts.push('y: ' + rng(ax.y));
      const cl = this.manifest.clim;
      if (cl && cl.range) parts.push('clim: ' + fmt(cl.range[0]) + ' … ' + fmt(cl.range[1]));
      this.axes.innerHTML = parts.join('<span class="anim-sep">·</span>');
    }

    // ── Playback (presentation clock + frame-drop) ────────────────────────────────────────────
    _durationS() {
      if (this.times) return Math.max(1e-3, this.times[this.N-1] - this.times[0]);
      return this.N / Math.max(1e-6, this.fps);
    }
    _layerAt(elapsedS) {                       // elapsed (already speed-scaled) → fractional frame
      if (this.times) {
        const t = this.times[0] + elapsedS;
        let i = 0; while (i < this.N - 1 && this.times[i + 1] <= t) i++;
        if (i >= this.N - 1) return this.N - 1;
        const span = this.times[i+1] - this.times[i] || 1e-6;
        return i + (t - this.times[i]) / span;
      }
      return elapsedS * this.fps;
    }
    _elapsedAt(layer) {                        // the inverse: fractional frame → elapsed (speed-scaled)
      if (this.times) {
        const i = Math.max(0, Math.min(this.N - 1, Math.floor(layer))), j = Math.min(this.N - 1, i + 1);
        return this.times[i] + (layer - i) * (this.times[j] - this.times[i]) - this.times[0];
      }
      return layer / Math.max(1e-6, this.fps);
    }

    play() { if (this.playing || this.N <= 1) return; this.playing = true; this.elPlay.innerHTML = _ic('pause'); this.t0 = 0; this._startLoop(); }
    pause() { this.playing = false; this.elPlay.innerHTML = _ic('play'); this._stopLoop(); }
    toggle() { this.playing ? this.pause() : this.play(); }
    step(d) { this.pause(); this.layer = Math.max(0, Math.min(this.N - 1, Math.round(this.layer + d))); this._draw(); this._tick(); }

    _startLoop() { if (this.raf || !this.visible) return; this.raf = requestAnimationFrame((ts) => this._frame(ts)); }
    _stopLoop() { if (this.raf) cancelAnimationFrame(this.raf); this.raf = 0; }

    _frame(ts) {
      this.raf = 0;
      if (!this.playing || !this.visible) return;
      if (!this.t0) this.t0 = ts - this._elapsedAt(this.layer) * 1000 / this.speed;   // resume where it stands
      const elapsed = (ts - this.t0) / 1000 * this.speed;        // wall-clock → frame-drop is automatic
      let layer = this._layerAt(elapsed);
      if (layer >= this.N - 1) {
        if (this.loop) { this.t0 = ts; layer = 0; } else { layer = this.N - 1; this.layer = layer; this._draw(); this._tick(); return this.pause(); }
      }
      this.layer = layer; this._draw(); this._tick();
      this._startLoop();
    }

    _tick() {
      this.elScrub.value = String(Math.round(this.layer));
      const cur = Math.round(this.layer);
      const tcur = this.times ? this.times[cur] : cur / this.fps;
      this.elTime.textContent = cur + ' / ' + (this.N - 1) + '  ·  ' + tcur.toFixed(2) + 's';
      this._pushPlayhead();
    }

    // Drive a `@bind t playhead(anim)` in another cell: push the current 1-based frame index
    // (browser→Julia), throttled to ~10 Hz and deduped by frame, so a second cell can react to
    // playback without the player ever waiting on a Julia recompute.
    _findPlayhead() {
      try {
        const st = (typeof nbState !== 'undefined' && nbState) ? nbState : null;
        if (!st || !st.cells || !this.animId) return null;
        for (const c of st.cells) for (const b of (c.binds || []))
          if (b.widget === 'playhead' && b.params && b.params.animId === this.animId)
            return { cellId: c.id, name: b.name };
      } catch (_) {}
      return null;
    }
    _pushPlayhead() {
      if (!this.animId) return;
      const now = performance.now();
      if (now - (this._lastPush || 0) < 100) return;        // ~10 Hz, independent of render fps
      const target = this._findPlayhead();
      if (!target) return;
      const frame = Math.round(this.layer) + 1;             // 1-based → frames[t] in Julia
      if (frame === this._lastFrame) return;
      this._lastFrame = frame; this._lastPush = now;
      try {
        api('POST', '/api/bind/' + target.cellId, { name: target.name, value: frame })
          .then(s => { (window.slateApplyAck || updateStates)(s); })   // ack, not full state — see applyAck
          .catch(() => {});
      } catch (_) {}
    }

    _draw() {
      if (!this.frames) return;
      if (this.gl) {
        const gl = this.gl;
        gl.useProgram(this.prog);
        gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D_ARRAY, this.tex);
        if (!this.imageMode) { gl.activeTexture(gl.TEXTURE1); gl.bindTexture(gl.TEXTURE_2D, this.lutTex); }
        gl.uniform1f(this.uLayer, this.layer);
        gl.drawArrays(gl.TRIANGLES, 0, 6);
      } else if (this.ctx2d) {
        const f = Math.round(this.layer), d = this._img.data;
        if (this.imageMode) {
          const base = f * this.H * this.W * 4;
          d.set(this.frames.subarray(base, base + this.H * this.W * 4));
        } else {
          const base = f * this.H * this.W;
          for (let i = 0, p = base; i < this.H * this.W; i++, p++) {
            const idx = this.frames[p] * 4, o = i * 4;
            d[o] = this.lut[idx]; d[o+1] = this.lut[idx+1]; d[o+2] = this.lut[idx+2]; d[o+3] = 255;
          }
        }
        this.ctx2d.putImageData(this._img, 0, 0);
      }
      this._drawOverlay();
    }

    // Frame-synced markers (e.g. tracked object positions) drawn on a transparent canvas layered
    // over the frame — independent of the frame texture/kind. A short fading trail per point `id`
    // shows recent motion without needing per-frame baked-in pixels.
    _drawOverlay() {
      const ctx = this.octx;
      const cw = this.overlayCanvas.width, ch = this.overlayCanvas.height;
      ctx.clearRect(0, 0, cw, ch);
      if (!this.overlay || !this.overlay.length || !this.W || !this.H) return;
      const cur = Math.round(this.layer);
      const sx = cw / this.W, sy = ch / this.H;
      const dpr = Math.min(2, window.devicePixelRatio || 1);
      const trail = 12;
      for (let k = trail; k >= 0; k--) {
        const fi = cur - k;
        const pts = (fi >= 0 && fi < this.overlay.length) ? this.overlay[fi] : null;
        if (!pts) continue;
        const alpha = k === 0 ? 1 : Math.max(0, 0.35 * (1 - k / trail));
        const rad = (k === 0 ? 5 : 2.5) * dpr;
        for (const p of pts) {
          const col = OVERLAY_COLORS[Math.abs(p[2] | 0) % OVERLAY_COLORS.length];
          ctx.globalAlpha = alpha;
          ctx.fillStyle = col;
          ctx.beginPath();
          ctx.arc(p[0] * sx, p[1] * sy, rad, 0, Math.PI * 2);
          ctx.fill();
          if (k === 0) { ctx.globalAlpha = 1; ctx.lineWidth = 1; ctx.strokeStyle = '#000'; ctx.stroke(); }
        }
      }
      ctx.globalAlpha = 1;
    }

    dispose() {
      this._stopLoop();
      try { this.io.disconnect(); } catch (_) {}
      document.removeEventListener('visibilitychange', this._onVis);
      if (this.gl) { const gl = this.gl; try { gl.deleteTexture(this.tex); gl.deleteTexture(this.lutTex); gl.deleteProgram(this.prog); } catch (_) {} }
      this.box.innerHTML = '';
    }
  }

  // Re-fit canvases on resize (debounced).
  let rt = 0;
  window.addEventListener('resize', () => {
    clearTimeout(rt);
    rt = setTimeout(() => { Object.values(players).flat().forEach(p => { try { p._sizeCanvas(); p._draw(); } catch (_) {} }); }, 120);
  });
})();
