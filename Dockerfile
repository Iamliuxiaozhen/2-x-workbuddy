FROM ubuntu:26.04

ENV DEBIAN_FRONTEND=noninteractive

# ---------------------------------------------------------------------------
# Package groups, each one load-bearing. Removing a line here has a specific
# failure mode; the interesting ones are called out inline.
# ---------------------------------------------------------------------------
RUN apt-get update && apt-get install -y --no-install-recommends \
        # --- Electron / Chromium base runtime ---
        libgtk-3-0t64 \
        libnotify4 \
        libnss3 \
        libxss1 \
        libxtst6 \
        xdg-utils \
        libatspi2.0-0t64 \
        libsecret-1-0 \
        libgbm1 \
        libdrm2 \
        libxcomposite1 \
        libxdamage1 \
        libxrandr2 \
        libxkbcommon0 \
        libasound2t64 \
        libcups2t64 \
        libpango-1.0-0 \
        libcairo2 \
        libdbus-1-3 \
        libappindicator3-1 \
        ca-certificates \
        # --- Graphics stack ---
        # Without libegl1 the app starts, logs look healthy, and no window
        # ever appears. See docs/PITFALLS.md #1.
        libegl1 \
        libgles2 \
        libgl1 \
        libglx-mesa0 \
        libegl-mesa0 \
        libvulkan1 \
        mesa-vulkan-drivers \
        libxcb-cursor0 \
        libxcb-icccm4 \
        libxcb-keysyms1 \
        libxcb-shape0 \
        libxcb-xinerama0 \
        libxcb-xkb1 \
        libfontconfig1 \
        libfreetype6 \
        # --- Virtual display + web projection ---
        # Xvfb: headless X server. x11vnc: exports it over VNC.
        # websockify + novnc: bridges VNC to a browser.
        xvfb \
        x11vnc \
        novnc \
        websockify \
        openbox \
        xdotool \
        imagemagick \
        # --- Clipboard bridge ---
        # x11vnc alone cannot keep clipboard contents alive; something has to
        # hold the X selection. See docs/PITFALLS.md #6.
        xclip \
        autocutsel \
        dbus-x11 \
        tini \
        procps \
        # --- Fonts ---
        # The UI is Chinese; without CJK fonts the whole interface renders
        # as empty boxes.
        fonts-noto-cjk \
        fonts-wqy-microhei \
        fonts-dejavu-core \
    && rm -rf /var/lib/apt/lists/*

# ubuntu:26.04 ships an `ubuntu` user at uid/gid 1000, which we reuse so that
# bind-mounted data directories keep sane ownership. Creating our own uid 1000
# fails with "UID 1000 is not unique".
WORKDIR /home/ubuntu

COPY scripts/wbstart.sh /usr/local/bin/wbstart.sh
RUN chmod 755 /usr/local/bin/wbstart.sh

# noVNC web UI. Bound to 0.0.0.0 inside the container; the host decides what
# to publish.
EXPOSE 6080

ENTRYPOINT ["/usr/local/bin/wbstart.sh"]
