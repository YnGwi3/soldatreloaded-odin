// Small, dependency-free enhancements. Every page works without it; the server list and
// the latest-release label simply stay empty until this runs.
document.addEventListener("DOMContentLoaded", () => {
  const toggle = document.querySelector(".nav-toggle");
  const nav = document.querySelector(".site-nav");
  if (toggle && nav) {
    toggle.addEventListener("click", () => {
      const open = nav.classList.toggle("is-open");
      toggle.setAttribute("aria-expanded", open ? "true" : "false");
    });
  }

  const downloads = document.querySelector("[data-downloads]");
  if (downloads) {
    const ua = navigator.userAgent.toLowerCase();
    let current = "";
    if (ua.includes("windows")) current = "windows";
    else if (ua.includes("mac")) current = "windows"; // macOS players use the Windows build with Wine
    else if (ua.includes("linux") || ua.includes("x11")) current = "linux";
    if (current) {
      const card = downloads.querySelector(`[data-platform="${current}"]`);
      if (card) card.classList.add("is-current");
    }
    const line = document.querySelector("[data-release-line]");
    const repo = downloads.dataset.repo;
    if (line && repo) {
      fetch(`https://api.github.com/repos/${encodeURIComponent(repo).replace("%2F", "/")}/releases/latest`, {
        headers: { Accept: "application/vnd.github+json" },
      })
        .then((r) => (r.ok ? r.json() : Promise.reject(new Error(String(r.status)))))
        .then((release) => {
          if (!release || !release.tag_name) return;
          const tag = document.createElement("span");
          tag.className = "release-tag";
          tag.textContent = " Latest: " + release.tag_name + ".";
          line.prepend(tag);
        })
        .catch(() => {});
    }
  }

  const list = document.querySelector("[data-servers]");
  if (list) {
    const refresh = document.querySelector("[data-servers-refresh]");
    const load = () => {
      const loading = document.createElement("p");
      loading.className = "muted loading-line";
      loading.textContent = "Loading servers…";
      list.replaceChildren(loading);
      fetch("/v1/servers", { headers: { Accept: "application/json" }, cache: "no-store" })
        .then((r) => (r.ok ? r.json() : Promise.reject(new Error(String(r.status)))))
        .then((data) => {
          const servers = (data && data.servers) || [];
          list.replaceChildren();
          if (servers.length === 0) {
            const empty = document.createElement("div");
            empty.className = "empty-state";
            const h = document.createElement("h3");
            h.textContent = "No public servers are listed right now.";
            const p = document.createElement("p");
            p.textContent = "A server appears here after it heartbeats to the lobby. You can still connect to the gather server from the client's Gather page.";
            empty.append(h, p);
            list.append(empty);
            return;
          }
          for (const server of servers) {
            const row = document.createElement("article");
            row.className = "server-row";
            const left = document.createElement("div");
            const addr = document.createElement("div");
            addr.className = "server-addr";
            addr.textContent = `${server.address}:${server.port}`;
            const live = document.createElement("span");
            live.className = "server-live";
            live.textContent = "heartbeat listed";
            left.append(addr, live);
            const button = document.createElement("button");
            button.type = "button";
            button.className = "button button-ghost button-small";
            button.textContent = "Copy address";
            button.addEventListener("click", async () => {
              const text = `${server.address}:${server.port}`;
              try {
                await navigator.clipboard.writeText(text);
                button.textContent = "Copied";
              } catch (_) {
                window.prompt("Copy this server address:", text);
              }
              setTimeout(() => { button.textContent = "Copy address"; }, 1600);
            });
            row.append(left, button);
            list.append(row);
          }
        })
        .catch(() => {
          list.replaceChildren();
          const empty = document.createElement("div");
          empty.className = "empty-state";
          const h = document.createElement("h3");
          h.textContent = "The lobby could not be reached.";
          const p = document.createElement("p");
          p.textContent = "Try again in a moment, or use the raw servers.txt feed.";
          empty.append(h, p);
          list.append(empty);
        });
    };
    load();
    if (refresh) refresh.addEventListener("click", load);
  }

  document.querySelectorAll("form[data-confirm]").forEach((form) => {
    form.addEventListener("submit", (event) => {
      if (!window.confirm(form.dataset.confirm || "Are you sure?")) event.preventDefault();
    });
  });

  document.querySelectorAll("[data-heat-panel]").forEach((panel) => {
    const dots = panel.querySelectorAll(".heat-dot");
    const teams = panel.querySelectorAll(".heat-team");
    const players = panel.querySelectorAll(".heat-player");
    const state = { team: "alpha", player: "all", kind: "all" };
    const apply = () => {
      dots.forEach((dot) => {
        const okTeam = dot.dataset.team === state.team;
        const okPlayer = state.player === "all" || dot.dataset.player === state.player;
        const okKind = state.kind === "all" || dot.dataset.kind === state.kind;
        dot.style.display = okTeam && okPlayer && okKind ? "" : "none";
      });
    };
    const selectTeam = (team) => {
      state.team = team;
      state.player = "all";
      teams.forEach((b) => b.classList.toggle("is-active", b.dataset.team === team));
      players.forEach((b) => b.classList.remove("is-active"));
    };
    teams.forEach((btn) => {
      btn.addEventListener("click", () => {
        selectTeam(btn.dataset.team);
        apply();
      });
    });
    players.forEach((btn) => {
      btn.addEventListener("click", () => {
        selectTeam(btn.dataset.team);
        state.player = btn.dataset.player;
        players.forEach((b) => b.classList.toggle("is-active", b === btn));
        apply();
      });
    });
    panel.querySelectorAll(".heat-kind").forEach((btn) => {
      btn.addEventListener("click", () => {
        panel.querySelectorAll(".heat-kind").forEach((b) => b.classList.toggle("is-active", b === btn));
        state.kind = btn.dataset.kind;
        apply();
      });
    });
    apply();
  });
});
