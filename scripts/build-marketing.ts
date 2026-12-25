import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, resolve } from 'node:path'

function minifyCss(css: string): string {
  return css
    .replace(/\/\*[\s\S]*?\*\//g, '')
    .replace(/\s+/g, ' ')
    .replace(/\s*([{}:;,>~])\s*/g, (_, ch: string) => ch)
    .replace(/;}/g, '}')
    .trim()
}

const css = minifyCss(readFileSync(resolve(import.meta.dir, '../docs/.theme/marketing.css'), 'utf8'))

const bootScript = `<script>(function(){var m=["light","dark"],r=document.documentElement,g=function(f){try{return f()||""}catch(e){return""}},q=g(function(){return new URLSearchParams(location.search).get("theme")}),s=g(function(){return localStorage.getItem("den-theme")||localStorage.getItem("bunpress-theme")||localStorage.getItem("stacks-theme")}),d=g(function(){return matchMedia("(prefers-color-scheme: dark)").matches?"dark":"light"}),t=[q,s,d].find(function(x){return m.indexOf(x)!==-1})||"light";function apply(next){if(m.indexOf(next)===-1)return;r.setAttribute("data-theme",next);r.classList.toggle("dark",next==="dark");var meta=document.querySelector('meta[name="theme-color"]');if(meta)meta.setAttribute("content",next==="dark"?"#0b0806":"#efeae4");var btns=document.querySelectorAll(".theme-toggle button[data-t]");for(var i=0;i<btns.length;i++)btns[i].setAttribute("aria-pressed",String(btns[i].getAttribute("data-t")===next))}apply(t);window.denTheme=function(next){try{localStorage.setItem("den-theme",next);localStorage.setItem("bunpress-theme",next);localStorage.setItem("stacks-theme",next)}catch(e){}apply(next)};function onReady(){apply(r.getAttribute("data-theme")||t);var hero=document.querySelector(".hero-row");if(hero&&typeof IntersectionObserver!=="undefined"){r.setAttribute("data-den-nav","ready");r.setAttribute("data-den-nav-visible","false");new IntersectionObserver(function(es){var e=es[0];if(e)r.setAttribute("data-den-nav-visible",e.isIntersecting?"false":"true")},{threshold:0.08}).observe(hero)}}if(document.readyState==="loading")document.addEventListener("DOMContentLoaded",onReady,{once:true});else onReady();document.addEventListener("click",function(e){var b=e.target&&e.target.closest?e.target.closest(".theme-toggle button[data-t]"):null;if(b){window.denTheme(b.getAttribute("data-t"));return}var c=e.target&&e.target.closest?e.target.closest("[data-copy]"):null;if(c&&navigator.clipboard){var text=c.getAttribute("data-copy")||"";navigator.clipboard.writeText(text).then(function(){c.setAttribute("data-copied","true");var lbl=c.querySelector(".copy-label");if(lbl){var prev=lbl.textContent;lbl.textContent="Copied";setTimeout(function(){c.removeAttribute("data-copied");lbl.textContent=prev},1600)}}).catch(function(){})}})})()</script>`

const sunIcon = `<svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.93 4.93l1.41 1.41M17.66 17.66l1.41 1.41M2 12h2M20 12h2M6.34 17.66l-1.41 1.41M19.07 4.93l-1.41 1.41"/></svg>`
const moonIcon = `<svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z"/></svg>`

function themeToggle(compact = false): string {
  return `<div class="theme-toggle${compact ? ' theme-toggle--compact' : ''}" role="group" aria-label="Color theme">
  <button type="button" data-t="light" aria-pressed="true">${sunIcon}<span${compact ? ' class="sr-only"' : ''}>Light</span></button>
  <button type="button" data-t="dark" aria-pressed="false">${moonIcon}<span${compact ? ' class="sr-only"' : ''}>Dark</span></button>
</div>`
}

const builtins = [
  'from json',
  'to yaml',
  'where',
  'select',
  'sort-by',
  'group-by',
  'detect columns',
  'table',
  'grid',
  'den import-zsh',
  'den --serve',
  'den --connect',
  'den --lsp',
  'den upgrade',
  'wasm',
  'ai',
  'bench',
  'watch',
  'parallel',
  'http',
  'uuid',
  'calc',
  'setopt',
  'bindkey',
]

const html = `<!doctype html>
<html lang="en-US">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Den Shell | A modern POSIX &amp; zsh-compatible shell written in Zig</title>
  <meta name="description" content="Den is a fast, memory-safe POSIX and zsh-compatible shell written in Zig. 2.4 ms startup, 1.92 MB single binary, 164 built-in commands, structured data pipelines, and persistent remote daemon sessions.">
  <meta name="theme-color" content="#efeae4">
  <link rel="canonical" href="https://den-shell.org/">
  <link rel="icon" href="/images/favicon.svg" type="image/svg+xml">
  <link rel="apple-touch-icon" href="/images/logo.png">
  <link rel="mask-icon" href="/images/logo-mini.svg" color="#f25c19">
  <meta property="og:type" content="website">
  <meta property="og:site_name" content="Den Shell">
  <meta property="og:url" content="https://den-shell.org/">
  <meta property="og:title" content="Den Shell | A modern POSIX &amp; zsh-compatible shell written in Zig">
  <meta property="og:description" content="2.4 ms cold start, 1.92 MB single Zig binary, 164 built-in commands, structured data pipelines, and remote daemon sessions.">
  <meta property="og:image" content="https://den-shell.org/images/og-image.png">
  <meta name="twitter:card" content="summary_large_image">
  <meta name="twitter:title" content="Den Shell | A modern POSIX &amp; zsh-compatible shell written in Zig">
  <meta name="twitter:description" content="2.4 ms cold start, 1.92 MB single Zig binary, 164 built-in commands, structured data pipelines, and remote daemon sessions.">
  <meta name="twitter:image" content="https://den-shell.org/images/og-image.png">
  ${bootScript}
  <style>${css}</style>
</head>
<body>
  <a class="skip-link" href="#main">Skip to content</a>

  <header class="den-nav">
    <div class="den-nav-inner">
      <a class="den-brand" href="/" aria-label="Den Shell home">
        <img src="/images/logo.svg" width="30" height="30" alt="">
        <span>Den</span>
      </a>
      <nav class="den-nav-links" aria-label="Main navigation">
        <a href="/intro">Docs</a>
        <a href="#features">Features</a>
        <a href="#benchmarks">Benchmarks</a>
        <a href="/BUILTINS">Builtins</a>
        <a href="https://github.com/den-shell/den">GitHub</a>
        ${themeToggle(true)}
        <a class="den-nav-cta" href="/install">Install Den</a>
      </nav>
      <details class="den-nav-menu">
        <summary aria-label="Open menu"><svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M4 7h16M4 12h16M4 17h16"/></svg></summary>
        <div class="den-nav-drawer">
          <a href="/intro">Docs</a>
          <a href="#features">Features</a>
          <a href="#benchmarks">Benchmarks</a>
          <a href="/BUILTINS">Builtins</a>
          <a href="https://github.com/den-shell/den">GitHub</a>
          <a href="/install">Install Den</a>
        </div>
      </details>
    </div>
  </header>

  <main id="main" class="den-bento" tabindex="-1">
    <!-- Band 1: 3-Column Cinema Bento Hero (Pitch + Live Den Terminal + iPhone Remote Companion) -->
    <section class="hero-row" aria-labelledby="hero-title">
      <div class="hero-pitch pane">
        <div class="hero-pitch-top">
          <a class="hero-badge" href="/BENCHMARKS">
            <span class="hero-badge-dot" aria-hidden="true"></span>
            <span>v0.4.1</span>
            <span aria-hidden="true">/</span>
            <span>2.4 ms · 1.92 MB</span>
          </a>
          ${themeToggle(true)}
        </div>

        <div class="hero-pitch-main">
          <img class="hero-mark" src="/images/logo.svg" alt="Den Shell fox icon" width="64" height="64">
          <h1 id="hero-title" class="hero-title">
            Meet Den.
            <span>The native Zig shell.</span>
            <span>Zero plugin tax.</span>
          </h1>
          <p class="hero-sub">POSIX-compliant, zsh-compatible, and batteries-included in one 1.92 MB Zig binary with 164 builtins, structured data pipes, and persistent remote daemon sessions.</p>

          <div class="hero-ctas">
            <a class="pill pill--ember" href="/install">Install Den</a>
            <a class="pill pill--secondary" href="/intro">Read Docs</a>
          </div>

          <button type="button" class="copy-cmd hero-install" data-copy="pantry install den">
            <span><span class="prompt">$</span> pantry install den</span>
            <span class="copy-label">Copy</span>
          </button>

          <ul class="hero-chips" aria-label="Supported platforms">
            <li>macOS arm64</li>
            <li>Linux musl (0 dylibs)</li>
            <li>FreeBSD &amp; Windows</li>
            <li>MIT Open Source</li>
          </ul>
        </div>
      </div>

      <div class="hero-desktop pane" aria-label="Den Shell live desktop terminal with structured data pipelines and multi-host daemon">
        <div class="hero-menubar" aria-hidden="true">
          <div class="hero-menubar-left">
            <strong>Den</strong>
            <span>Shell</span>
            <span>Data Pipes</span>
            <span>Sessions</span>
            <span>Builtins</span>
          </div>
          <div class="hero-menubar-right">
            <span class="hero-menubar-pill">dend · connected</span>
            <span>2.4 ms</span>
          </div>
        </div>

        <div class="den-win">
          <div class="den-win-bar">
            <span class="win-dots" aria-hidden="true"><i></i><i></i><i></i></span>
            <span>~/code/den · den 0.4.1</span>
            <div class="den-win-tabs" aria-hidden="true">
              <span class="den-win-tab den-win-tab--active">s1:main</span>
              <span class="den-win-tab">s2:build</span>
              <span class="den-win-tab">dend</span>
            </div>
          </div>

          <div class="den-win-grid">
            <div class="den-pane">
              <div><span class="den-prompt">➜</span> ~/code/den <span class="den-git">git:(main)</span> <span class="den-cmd">den</span> -v</div>
              <div class="den-dim">Den Shell v0.4.1 (zig 0.17.1, arm64-macos)</div>
              <div><span class="den-prompt">➜</span> ~/code/den <span class="den-git">git:(main)</span> <span class="den-cmd">den</span> session ls</div>
              <pre class="den-ascii-table">ID   NAME    HOST        CWD           STATE
s1   main    local       ~/code/den    <span class="den-ok">attached</span>
s2   build   build-box   ~/code/den    <span class="den-str">running</span>
s3   ci      linux-musl  /srv/den      <span class="den-dim">idle</span></pre>
              <div><span class="den-prompt">➜</span> ~/code/den <span class="den-git">git:(main)</span> <span class="den-cmd">cat</span> package.json <span class="den-pipe">|</span> <span class="den-cmd">from</span> json <span class="den-pipe">|</span> <span class="den-cmd">get</span> scripts <span class="den-pipe">|</span> <span class="den-cmd">table</span></div>
              <pre class="den-ascii-table">╭──────────┬─────────────────────────────────────╮
│ <span class="den-cmd">script</span>   │ <span class="den-cmd">command</span>                             │
├──────────┼─────────────────────────────────────┤
│ <span class="den-str">build</span>    │ zig build -Doptimize=ReleaseSmall   │
│ <span class="den-str">test</span>     │ zig build test-all                  │
│ <span class="den-str">docs</span>     │ bun --bun bunpress build            │
╰──────────┴─────────────────────────────────────╯</pre>
              <div><span class="den-prompt">➜</span> ~/code/den <span class="den-git">git:(main)</span> <span class="den-cmd">den</span> session send build <span class="den-str">"zig build test-all"</span> --enter</div>
              <div class="den-dim">sent 18 bytes -&gt; s2:build</div>
              <div><span class="den-prompt">➜</span> ~/code/den <span class="den-git">git:(main)</span> <span class="den-cmd">git</span> che<span class="den-ghost">ckout -b feat/dend-vt</span><span class="den-cursor" aria-hidden="true"></span></div>
            </div>

            <div class="den-pane">
              <div class="den-subpane">
                <div class="den-subhead"><span>s2:build · build-box</span><span>libghostty-vt</span></div>
                <div><span class="den-prompt">➜</span> ~/code/den <span class="den-cmd">zig</span> build test-all</div>
                <div class="den-dim">Build Summary: 14/14 steps succeeded</div>
                <div class="den-ok">✓ lexer, parser, builtins (318 pass)</div>
                <div class="den-ok">✓ vt, daemon, protocol (94 pass)</div>
                <div style="margin-top:0.2rem"><span class="den-prompt">➜</span> ~/code/den <span class="den-cmd">ls</span> -lh zig-out/bin/den</div>
                <div class="den-str">-rwxr-xr-x 1 chris 1.9M den</div>
                <div><span class="den-prompt">➜</span> ~/code/den <span class="den-cmd">hyperfine</span> <span class="den-str">'den -c true'</span></div>
                <div class="den-ok">Time (mean ± σ): 2.4 ms ± 0.1 ms</div>
              </div>
              <div class="den-subpane">
                <div class="den-subhead"><span>dend · daemon</span><span>unix sock</span></div>
                <div class="den-dim"><span class="den-log-ts">[dend]</span> /tmp/dend-501.sock listening</div>
                <div class="den-dim"><span class="den-log-ts">[dend]</span> vt 120x38 · 2 clients attached</div>
                <div class="den-ok"><span class="den-log-ts">[dend]</span> synced s2:build -&gt; iPhone (0.3ms)</div>
              </div>
            </div>
          </div>
        </div>

        <div class="den-dock" aria-hidden="true">
          <span class="den-dock-item"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/></svg></span>
          <span class="den-dock-item den-dock-item--active"><img src="/images/logo.svg" alt="" width="24" height="24"></span>
          <span class="den-dock-item"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><polyline points="4 17 10 11 4 5"/><line x1="12" y1="19" x2="20" y2="19"/></svg></span>
          <span class="den-dock-item"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><polyline points="16 18 22 12 16 6"/><polyline points="8 6 2 12 8 18"/></svg></span>
        </div>
      </div>

      <div class="hero-phone-card pane" aria-label="Den Remote terminal session mirrored on iPhone via dend">
        <div class="den-iphone">
          <div class="den-iphone-screen">
            <div class="ios-statusbar" aria-hidden="true">
              <span>09:41</span>
              <span class="ios-island"></span>
              <span class="ios-battery"><i></i></span>
            </div>

            <div class="ios-head">
              <div class="ios-head-id">
                <img src="/images/logo.svg" width="22" height="22" alt="">
                <div>
                  <strong>s2:build · ~/code/den</strong>
                  <span><i class="ios-dot" aria-hidden="true"></i>build-box · dend</span>
                </div>
              </div>
              <span class="ios-tag">VT</span>
            </div>

            <div class="ios-term">
              <div><span class="den-prompt">➜</span> <span class="den-cmd">den</span> session ls</div>
              <div class="den-dim">s1  main   local     <span class="den-ok">attached</span></div>
              <div class="den-dim">s2  build  build-box <span class="den-str">running</span></div>
              <div class="ios-term-sep"></div>
              <div><span class="den-prompt">➜</span> <span class="den-cmd">zig</span> build test-all</div>
              <div class="den-dim">Build Summary: 14/14 succeeded</div>
              <div class="den-ok">✓ 412 passed · 0 failed (1.42s)</div>
              <div class="ios-term-sep"></div>
              <div><span class="den-prompt">➜</span> <span class="den-cmd">ls</span> -lh zig-out/bin/den</div>
              <div class="den-str">-rwxr-xr-x  1.9M  den</div>
              <div><span class="den-prompt">➜</span> <span class="den-cmd">hyperfine</span> <span class="den-str">'den -c true'</span></div>
              <div class="den-ok">mean: 2.4 ms ± 0.1 ms</div>
              <div><span class="den-prompt">➜</span> ~/code/den <span class="den-cursor" aria-hidden="true"></span></div>
            </div>

            <div class="ios-cmd-pill" aria-hidden="true">
              <span>&gt; den session send...</span>
              <span>⌘K</span>
            </div>
            <div class="ios-keys" aria-hidden="true">
              <span>Esc</span>
              <span>Tab</span>
              <span>Ctrl</span>
              <span>|</span>
              <span>↑</span>
              <span>↵</span>
            </div>
            <div class="ios-homebar" aria-hidden="true"></div>
          </div>
        </div>
      </div>
    </section>

    <!-- Band 2: Full-Bleed Dark Editorial Intro + 4-Tab Explorer + Verified Stats -->
    <section class="intro-pane pane" aria-labelledby="intro-title">
      <div class="intro-grid">
        <div>
          <h2 id="intro-title" class="lead lead--invert">Den is a modern POSIX shell written from scratch in Zig. <span>Completion, autosuggestions, syntax highlighting, an async git prompt, structured data pipelines, and persistent daemon sessions compile straight into one 1.92 MB binary.</span></h2>
          <p class="intro-coda">No Oh My Zsh startup lag. No plugin manager rot. One static native executable with SHA-256 verified self-updates via <code>den upgrade</code>.</p>
        </div>

        <div class="code-explorer">
          <input class="code-tab-radio" type="radio" name="den-code" id="ct-0" checked>
          <input class="code-tab-radio" type="radio" name="den-code" id="ct-1">
          <input class="code-tab-radio" type="radio" name="den-code" id="ct-2">
          <input class="code-tab-radio" type="radio" name="den-code" id="ct-3">

          <div class="code-bar">
            <span class="win-dots" aria-hidden="true"><i></i><i></i><i></i></span>
            <div class="code-tabs">
              <label class="code-tab" for="ct-0">Interactive</label>
              <label class="code-tab" for="ct-1">Data Pipes</label>
              <label class="code-tab" for="ct-2">POSIX + Zsh</label>
              <label class="code-tab" for="ct-3">Migrate</label>
            </div>
          </div>

          <div class="code-panels">
            <div class="code-panel"><pre><code>➜ ~/code/den git:(main) den -v
den 0.4.1 (zig 0.17.1, arm64-macos)

➜ ~/code/den git:(main) git che&lt;TAB&gt;
checkout   cherry-pick   check-ignore   check-ref-format

➜ ~/code/den git:(main) cd /u/l/b&lt;TAB&gt;
➜ ~/code/den git:(main) cd /usr/local/bin</code></pre></div>
            <div class="code-panel"><pre><code># Parse JSON, CSV, TOML, or YAML straight in POSIX pipes
➜ cat package.json | from json | get scripts | table

# Filter &amp; project structured tables without jq or awk
➜ ls | where size &gt; 4096 | select name size | sort-by size | table

# Query whitespace-aligned Unix command output
➜ df -h | detect columns | select Filesystem Avail Mounted | table</code></pre></div>
            <div class="code-panel"><pre><code>#!/usr/bin/env den
export PROJECT="den"
files=(src/**/*.zig)

build_release() {
  local target="\${1:-ReleaseSmall}"
  echo "Building $PROJECT ($target) across \${#files[@]} files"
  zig build -Doptimize="$target" &amp;&amp; echo "Done in $((SECONDS))s"
}

build_release ReleaseSmall</code></pre></div>
            <div class="code-panel"><pre><code># Preview what migrates from ~/.zshenv, ~/.zprofile, ~/.zshrc
➜ den import-zsh

# Append translated aliases, exports, functions &amp; sources safely
➜ den import-zsh --write

# Set as login shell &amp; check SHA-256 verified releases
➜ den set-shell &amp;&amp; den upgrade --check</code></pre></div>
          </div>
        </div>
      </div>

      <div class="stats-row" aria-label="Measured Den performance">
        <div class="stat-item"><strong>2.4 ms</strong><span>Cold start (<code>den -c true</code>), faster than zsh 5.9</span></div>
        <div class="stat-item"><strong>~1.0 ms</strong><span>External command spawn via <code>posix_spawnp</code></span></div>
        <div class="stat-item"><strong>1.92 MB</strong><span>Single stripped binary · 2.5 MiB idle RSS</span></div>
        <div class="stat-item"><strong>164</strong><span>Built-in commands compiled directly in</span></div>
      </div>
    </section>

    <!-- Band 3: 2-Column Split — Multi-Host Daemon + 5-Mode Switcher -->
    <div class="pair-row">
      <section class="pane split-pane" aria-labelledby="daemon-title">
        <div>
          <h2 id="daemon-title" class="lead">Make any machine feel like localhost. <span>Persistent shell sessions run through <code>dend</code>, keeping processes alive across disconnects and syncing cleanly between your Mac and remote hosts.</span></h2>
        </div>

        <div class="host-picker" aria-label="Den remote session picker">
          <div class="host-picker-head">
            <span>dend · Persistent PTY Sessions</span>
            <span>den session ls / attach</span>
          </div>
          <div class="host-item host-item--active"><span>● s1 · main (local)</span><code>~/code/den</code></div>
          <div class="host-item"><span>● s2 · build (build-box)</span><code>zig build test-all</code></div>
          <div class="host-item"><span>● s3 · ci (linux-musl)</span><code>/srv/den</code></div>
          <div class="host-item"><span>● s4 · prod (tailscale)</span><code>den --connect</code></div>
        </div>

        <button type="button" class="copy-cmd" data-copy="den session ls">
          <span><span class="prompt">$</span> den session ls</span>
          <span class="copy-label">Copy</span>
        </button>
      </section>

      <section class="pane split-pane" aria-labelledby="modes-title">
        <input class="mode-radio" type="radio" name="den-mode" id="m-0" checked>
        <input class="mode-radio" type="radio" name="den-mode" id="m-1">
        <input class="mode-radio" type="radio" name="den-mode" id="m-2">
        <input class="mode-radio" type="radio" name="den-mode" id="m-3">
        <input class="mode-radio" type="radio" name="den-mode" id="m-4">

        <div>
          <h2 id="modes-title" class="lead">One shell. Five superpowers built in. <span>Switch seamlessly between classic POSIX scripting, structured data tables, zsh compatibility, WASM plugins, and an editor-ready LSP.</span></h2>
        </div>

        <div class="mode-pills" role="group" aria-label="Den capabilities">
          <label class="mode-pill" for="m-0">Interactive</label>
          <label class="mode-pill" for="m-1">Data Pipes</label>
          <label class="mode-pill" for="m-2">164 Builtins</label>
          <label class="mode-pill" for="m-3">Zsh Compat</label>
          <label class="mode-pill" for="m-4">WASM &amp; LSP</label>
        </div>

        <div class="mode-panels">
          <div class="mode-panel">
            <h3>Emacs &amp; Vi line editor with live highlighting</h3>
            <p>Fish-style inline autosuggestions, history substring search, navigable completion grids, git branch completion, and mid-word path expansion (<code>/u/l/b</code> to <code>/usr/local/bin</code>).</p>
          </div>
          <div class="mode-panel">
            <h3>Native JSON, CSV, TOML &amp; YAML in pipes</h3>
            <p>Transform structured records with <code>from</code>, <code>to</code>, <code>where</code>, <code>select</code>, <code>sort-by</code>, <code>group-by</code>, and <code>detect columns</code> without shelling out to <code>jq</code> or <code>awk</code>.</p>
          </div>
          <div class="mode-panel">
            <h3>Fast native coreutils with $PATH fallback</h3>
            <p>164 built-in commands including <code>ls</code>, <code>grep</code>, <code>find</code>, <code>tree</code>, <code>http</code>, <code>uuid</code>, <code>calc</code>, <code>parallel</code>, <code>watch</code>, and <code>bench</code>, falling back cleanly to system tools for specialized flags.</p>
          </div>
          <div class="mode-panel">
            <h3>Drop-in zsh &amp; bash migration</h3>
            <p>Supports <code>setopt</code>, <code>bindkey</code>, glob qualifiers, arrays, associative arrays, and automated non-destructive rc migration via <code>den import-zsh</code>.</p>
          </div>
          <div class="mode-panel">
            <h3>Sandboxed WASM plugins, AI &amp; LSP server</h3>
            <p>Extend Den with WebAssembly modules, draft shell commands with built-in <code>ai</code>, or connect Neovim, VS Code, and Zed to <code>den --lsp</code> for live diagnostics.</p>
          </div>
        </div>
      </section>
    </div>

    <!-- Band 4: 3-Up Quickstart Workflow Cards -->
    <section class="triple-row" aria-label="Quick start highlights">
      <article class="pane wf-card">
        <div class="wf-term"><div><span class="den-prompt">$</span> pantry install den</div><div class="den-ok">✓ Installed den 0.4.1 (1.92 MB)</div></div>
        <div><h3>Install in seconds</h3><p>Available via Pantry, Homebrew, curl script, or Zig 0.17 source across macOS, Linux musl, FreeBSD, and Windows.</p></div>
        <button type="button" class="copy-cmd" data-copy="pantry install den"><span><span class="prompt">$</span> pantry install den</span><span class="copy-label">Copy</span></button>
      </article>
      <article class="pane wf-card">
        <div class="wf-term"><div><span class="den-prompt">➜</span> ls | where size &gt; 4096 | table</div><div class="den-str">Rendered 12 rows in 0.8 ms</div></div>
        <div><h3>Structured data without glue</h3><p>Query files, APIs, CSVs, and command tables inline without memorizing esoteric <code>awk</code> incantations.</p></div>
        <button type="button" class="copy-cmd" data-copy="ls | where size > 4096 | table"><span><span class="prompt">➜</span> ls | where size &gt; 4096</span><span class="copy-label">Copy</span></button>
      </article>
      <article class="pane wf-card">
        <div class="wf-term"><div><span class="den-prompt">$</span> den import-zsh --write</div><div class="den-ok">✓ Migrated 28 aliases &amp; 9 functions</div></div>
        <div><h3>Bring your muscle memory</h3><p>Translate existing <code>~/.zshrc</code> aliases, exports, and functions safely without overwriting a single file.</p></div>
        <button type="button" class="copy-cmd" data-copy="den import-zsh"><span><span class="prompt">$</span> den import-zsh</span><span class="copy-label">Copy</span></button>
      </article>
    </section>

    <!-- Band 5: Measured Performance Benchmarks -->
    <section id="benchmarks" class="bench-pane pane" aria-labelledby="bench-title">
      <h2 id="bench-title" class="lead lead--invert">Measured performance, not marketing numbers. <span>Reproducible <code>hyperfine</code> benchmarks on Apple M3 Pro (macOS arm64) comparing Den's stripped <code>ReleaseSmall</code> build against system Bash 3.2 and Zsh 5.9.</span></h2>
      <div class="bench-grid">
        <div class="bench-card">
          <h3>External Command Spawn (<code>posix_spawnp</code>)</h3>
          <div class="bar-row"><span>Den 0.4</span><div class="bar-track"><div class="bar-fill bar-fill--den" style="width:52%"></div></div><span>1.0 ms</span></div>
          <div class="bar-row"><span>Bash 3.2</span><div class="bar-track"><div class="bar-fill" style="width:84%"></div></div><span>1.6 ms</span></div>
          <div class="bar-row"><span>Zsh 5.9</span><div class="bar-track"><div class="bar-fill" style="width:96%"></div></div><span>1.8 ms</span></div>
        </div>
        <div class="bench-card">
          <h3>Cold Startup (<code>-c true</code>)</h3>
          <div class="bar-row"><span>Den 0.4</span><div class="bar-track"><div class="bar-fill bar-fill--den" style="width:74%"></div></div><span>2.4 ms</span></div>
          <div class="bar-row"><span>Bash 3.2</span><div class="bar-track"><div class="bar-fill" style="width:54%"></div></div><span>1.7 ms</span></div>
          <div class="bar-row"><span>Zsh 5.9</span><div class="bar-track"><div class="bar-fill" style="width:98%"></div></div><span>3.1 ms</span></div>
        </div>
        <div class="bench-card">
          <h3>Idle Memory (Clean Config)</h3>
          <div class="bar-row"><span>Den 0.4</span><div class="bar-track"><div class="bar-fill bar-fill--den" style="width:88%"></div></div><span>2.5 MiB</span></div>
          <div class="bar-row"><span>Bash 3.2</span><div class="bar-track"><div class="bar-fill" style="width:93%"></div></div><span>2.6 MiB</span></div>
          <div class="bar-row"><span>Zsh 5.9</span><div class="bar-track"><div class="bar-fill" style="width:98%"></div></div><span>2.7 MiB</span></div>
        </div>
        <div class="bench-card">
          <h3>Binary Size &amp; Dynamic Libraries</h3>
          <div class="bar-row"><span>Den 0.4</span><div class="bar-track"><div class="bar-fill bar-fill--den" style="width:90%"></div></div><span>1.92 MB</span></div>
          <div class="bar-row"><span>Bash 3.2</span><div class="bar-track"><div class="bar-fill" style="width:94%"></div></div><span>1.96 MB</span></div>
          <div class="bar-row"><span>Zsh 5.9</span><div class="bar-track"><div class="bar-fill" style="width:99%"></div></div><span>2.05 MB</span></div>
        </div>
      </div>
    </section>

    <!-- Band 6: 12-Column Feature Bento Grid -->
    <section id="features" class="features-pane pane" aria-labelledby="features-title">
      <h2 id="features-title" class="lead">Everything a modern terminal expects. <span>Compiled straight into one safe Zig binary so every interactive feature starts in 2.4 milliseconds.</span></h2>

      <div class="bento-grid">
        <a class="bento-card bento-card--wide" href="/features/structured-data">
          <div>
            <h3>Structured data right inside POSIX pipes</h3>
            <p>Parse JSON, CSV, TOML, and YAML natively, filter rows with <code>where</code> and <code>select</code>, and format clean terminal tables without leaving your shell.</p>
          </div>
          <pre class="bento-code"><code>from csv &lt; metrics.csv | where ms &gt; 100 | sort-by ms | to json</code></pre>
          <span class="bento-foot"><span>Explore structured data</span><span aria-hidden="true">→</span></span>
        </a>

        <a class="bento-card bento-card--narrow" href="/config">
          <div>
            <h3>Clean declarative <code>den.jsonc</code></h3>
            <p>User-owned config alongside familiar <code>~/.denenv</code>, <code>~/.denprofile</code>, and <code>~/.denrc</code> startup files. Untrusted repo-local configs are never auto-loaded.</p>
          </div>
          <pre class="bento-code"><code>{
  "prompt": { "show_git": true },
  "history": { "search_mode": "fuzzy" }
}</code></pre>
          <span class="bento-foot"><span>Configuration reference</span><span aria-hidden="true">→</span></span>
        </a>

        <a class="bento-card" href="/LINE_EDITING">
          <div>
            <h3>Modern line editor &amp; completion grid</h3>
            <p>Emacs and Vi keymaps, live syntax highlighting, fish-style autosuggestions, history substring search, and mid-word path completion.</p>
          </div>
          <span class="bento-foot"><span>Line editing guide</span><span aria-hidden="true">→</span></span>
        </a>

        <a class="bento-card" href="/ZSH_MIGRATION">
          <div>
            <h3>Drop-in zsh &amp; bash compatibility</h3>
            <p>Bring scripts, arrays, associative arrays, <code>setopt</code>, <code>bindkey</code>, and glob qualifiers — plus non-destructive migration via <code>den import-zsh</code>.</p>
          </div>
          <span class="bento-foot"><span>Migration guides</span><span aria-hidden="true">→</span></span>
        </a>

        <a class="bento-card bento-card--narrow" href="/ARCHITECTURE">
          <div>
            <h3>Memory-safe single Zig binary</h3>
            <p>Zero dynamic libraries on static Linux musl, only libc on macOS, full Unicode tables, and built-in SHA-256 verified <code>den upgrade</code>.</p>
          </div>
          <span class="bento-foot"><span>Inspect architecture</span><span aria-hidden="true">→</span></span>
        </a>

        <a class="bento-card bento-card--ember bento-card--wide" href="/EXTENDED_FEATURES">
          <div>
            <h3>WASM plugins, AI, LSP &amp; <code>dend</code> remote sessions</h3>
            <p>Run sandboxed WebAssembly modules, draft commands with <code>ai</code>, attach your editor to <code>den --lsp</code>, and keep live sessions mirrored across machines with <code>den --serve</code>.</p>
          </div>
          <span class="bento-foot"><span>Explore extended features</span><span aria-hidden="true">→</span></span>
        </a>
      </div>
    </section>

    <!-- Band 7: Builtins Cloud & Install CTA -->
    <section class="pane split-pane" aria-labelledby="builtins-title">
      <h2 id="builtins-title" class="lead">164 built-in commands in the box. <span>POSIX core, structured transforms, fast coreutils, zsh widgets, and diagnostics ready on first launch.</span></h2>
      <div class="chip-cloud">
        ${builtins.map(b => `<span>${b}</span>`).join('')}
      </div>
      <div><a class="pill pill--secondary" href="/BUILTINS">Browse all 164 builtins →</a></div>
    </section>

    <section class="install-cta pane" aria-labelledby="cta-title">
      <div>
        <h2 id="cta-title">Switch to Den in 10 seconds.</h2>
        <p>Free, open source, and MIT licensed for macOS, Linux, FreeBSD, and Windows.</p>
      </div>
      <div class="install-box">
        <button type="button" class="copy-cmd" data-copy="pantry install den">
          <span><span class="prompt">$</span> pantry install den</span>
          <span class="copy-label">Copy</span>
        </button>
        <div class="hero-ctas" style="margin-top:0">
          <a class="pill pill--ember" href="/install">All Install Methods</a>
          <a class="pill pill--secondary" href="/guide/quick-start">Quick Start Guide</a>
          <a class="pill pill--secondary" href="https://github.com/den-shell/den">Star on GitHub</a>
        </div>
      </div>
    </section>

    <footer class="den-footer">
      <div class="den-brand">
        <img src="/images/logo.svg" width="24" height="24" alt="" loading="lazy">
        <span>Den Shell · MIT License</span>
      </div>
      <nav class="den-footer-links" aria-label="Footer navigation">
        <a href="/intro">Docs</a>
        <a href="/install">Install</a>
        <a href="/BUILTINS">Builtins</a>
        <a href="/BENCHMARKS">Benchmarks</a>
        <a href="/ZSH_MIGRATION">Zsh Migration</a>
        <a href="/ARCHITECTURE">Architecture</a>
        <a href="https://github.com/den-shell/den">GitHub</a>
      </nav>
      ${themeToggle(false)}
    </footer>
  </main>
</body>
</html>
`

const outPath = resolve(import.meta.dir, '../docs/dist/.bunpress/index.html')
mkdirSync(dirname(outPath), { recursive: true })
writeFileSync(outPath, html, 'utf8')
console.log(`✓ Built Den Rex-style marketing homepage -> ${outPath} (${(html.length / 1024).toFixed(1)} KB)`)
