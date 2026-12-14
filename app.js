(() => {
  const REFRESH_MS = 12 * 60 * 60 * 1000;
  let currentEdition = null;
  let activeTabId = "all";
  // Hosted mode (GitHub Pages): no laptop server, a new edition is built online every 12 hours.
  const isHosted = /\.github\.io$/i.test(window.location.hostname) || window.DWAITH_HOSTED === true;
  let isServerMode = !isHosted && (window.location.protocol === "http:" || window.location.protocol === "https:");
  let refreshInProgress = false;
  let lastAutoAttempt = 0;

  const TAB_LABELS = {
    "tech-ai-cloud": "Tech",
    "core-sectors-listed": "Energy & Sectors",
    "nifty-market-outlook": "Markets",
    "gold-silver-metals": "Metals",
    "startups-vc": "VC & Startups",
    "legal-regulatory": "Regulation",
    "major-impact": "Major Impact",
    "serious-politics": "Policy",
    "rbi-imf-worldbank": "RBI & Macro",
    "indian-bond-markets": "Bonds",
    "other-industries": "Other Sectors"
  };

  const DESK_TABS = { portfolio: "Portfolio", watchlist: "Watchlist" };

  const els = {
    liveIndicator: document.getElementById("live-indicator"),
    lastUpdated: document.getElementById("last-updated"),
    countdown: document.getElementById("next-refresh-countdown"),
    refreshBtn: document.getElementById("refresh-btn"),
    refreshBtnLabel: document.getElementById("refresh-btn-label"),
    filterInput: document.getElementById("story-filter"),
    issueNumber: document.getElementById("issue-number"),
    datelineDate: document.getElementById("dateline-date"),
    paperTagline: document.getElementById("paper-tagline"),
    sectionTabs: document.getElementById("section-tabs"),
    leadStorySlot: document.getElementById("lead-story-slot"),
    sectionsContainer: document.getElementById("sections-container"),
    desksContainer: document.getElementById("desks-container"),
    marketsList: document.getElementById("markets-list"),
    marketsUpdatedNote: document.getElementById("markets-updated-note"),
    quoteText: document.getElementById("investor-quote-text"),
    quoteAuthor: document.getElementById("investor-quote-author"),
    storyCountBadge: document.getElementById("story-count-badge"),
    sourcesGrid: document.getElementById("sources-grid"),
    toastBanner: document.getElementById("toast-banner")
  };

  function createEl(tag, className, text) {
    const el = document.createElement(tag);
    if (className) el.className = className;
    if (text !== undefined && text !== null) el.textContent = text;
    return el;
  }

  function createExternalLink(url, text, className) {
    const a = document.createElement("a");
    a.href = url;
    a.target = "_blank";
    a.rel = "noopener noreferrer";
    if (className) a.className = className;
    a.textContent = text;
    return a;
  }

  function showToast(message, durationMs = 5000) {
    els.toastBanner.textContent = message;
    els.toastBanner.classList.remove("hidden");
    if (durationMs > 0) {
      window.clearTimeout(showToast._timer);
      showToast._timer = window.setTimeout(() => {
        els.toastBanner.classList.add("hidden");
      }, durationMs);
    }
  }

  function renderTabs(edition) {
    els.sectionTabs.innerHTML = "";

    const allBtn = createEl("button", `tab-btn${activeTabId === "all" ? " active" : ""}`, "All");
    allBtn.type = "button";
    allBtn.setAttribute("role", "tab");
    allBtn.setAttribute("aria-selected", activeTabId === "all" ? "true" : "false");
    allBtn.addEventListener("click", () => {
      activeTabId = "all";
      renderPaper();
    });
    els.sectionTabs.appendChild(allBtn);

    (edition.desks || []).forEach((desk) => {
      const label = DESK_TABS[desk.id] || desk.title;
      const btn = createEl("button", `tab-btn tab-btn-desk${activeTabId === desk.id ? " active" : ""}`, label);
      btn.type = "button";
      btn.setAttribute("role", "tab");
      btn.setAttribute("aria-selected", activeTabId === desk.id ? "true" : "false");
      btn.addEventListener("click", () => {
        activeTabId = desk.id;
        renderPaper();
      });
      els.sectionTabs.appendChild(btn);
    });

    (edition.sections || []).forEach((sec) => {
      const label = TAB_LABELS[sec.id] || sec.title;
      const btn = createEl("button", `tab-btn${activeTabId === sec.id ? " active" : ""}`, label);
      btn.type = "button";
      btn.setAttribute("role", "tab");
      btn.setAttribute("aria-selected", activeTabId === sec.id ? "true" : "false");
      btn.addEventListener("click", () => {
        activeTabId = sec.id;
        renderPaper();
      });
      els.sectionTabs.appendChild(btn);
    });
  }

  function renderLeadStory(story, sectionTitle) {
    els.leadStorySlot.innerHTML = "";
    if (!story) return;

    const card = createEl("article", "lead-story-card");

    const topMeta = createEl("div", "lead-top-meta");
    topMeta.appendChild(createEl("span", "section-kicker-red", `LEAD STORY \u2022 ${sectionTitle || story.sectionTitle || "TOP DISPATCH"}`));
    topMeta.appendChild(createEl("span", "lead-source-time", `${story.source || ""} \u2022 ${story.publishedDisplay || ""}`));
    card.appendChild(topMeta);

    const headline = createEl("h2", "lead-headline");
    headline.appendChild(createExternalLink(story.url, story.title));
    card.appendChild(headline);

    card.appendChild(createEl("p", "lead-summary", story.summary || ""));

    const footer = createEl("div", "lead-footer");
    footer.appendChild(createEl("span", "story-source-name", story.relativeAge ? `Updated ${story.relativeAge}` : ""));
    footer.appendChild(createExternalLink(story.url, "Read More \u2192", "read-more-link"));
    card.appendChild(footer);

    els.leadStorySlot.appendChild(card);
  }

  function renderStoryCard(story, sectionLabel) {
    const card = createEl("article", "story-card");

    const top = createEl("div");
    const meta = createEl("div", "story-card-meta");
    meta.appendChild(createEl("span", "section-kicker-red", sectionLabel));
    meta.appendChild(createEl("span", "story-age", story.relativeAge || ""));
    top.appendChild(meta);

    const headline = createEl("h3", "story-headline");
    headline.appendChild(createExternalLink(story.url, story.title));
    top.appendChild(headline);

    top.appendChild(createEl("p", "story-summary", story.summary || ""));
    card.appendChild(top);

    const footer = createEl("div", "story-footer");
    footer.appendChild(createEl("span", "story-source-name", story.source || "Trusted Source"));
    footer.appendChild(createExternalLink(story.url, "Read More \u2192", "read-more-link"));
    card.appendChild(footer);

    return card;
  }

  function renderMarketsSidebar(edition) {
    els.marketsList.innerHTML = "";
    const items = edition.markets || [];
    if (items.length === 0) {
      els.marketsList.appendChild(createEl("div", "market-sub", "Market quotes unavailable in offline snapshot. Click Refresh Now when server is running."));
      return;
    }

    items.forEach((m) => {
      const row = createEl("div", "market-row");
      const left = createEl("div");
      left.appendChild(createEl("div", "market-name", m.label));
      left.appendChild(createEl("div", "market-sub", m.sublabel || ""));

      const right = createEl("div", "market-right");
      right.appendChild(createEl("div", "market-price", m.value));
      const chg = createEl("span", `market-chg ${m.direction || "flat"}`, m.change || "--");
      right.appendChild(chg);

      row.appendChild(left);
      row.appendChild(right);
      els.marketsList.appendChild(row);
    });

    els.marketsUpdatedNote.textContent = `Synced ${edition.generatedAtDisplay || "with edition"}`;
  }

  function renderDesk(desk, q) {
    const companies = (desk.companies || [])
      .map((co) => {
        const nameHit = q && co.name.toLowerCase().includes(q);
        const stories = (co.stories || []).filter((st) => !q || nameHit || `${st.title} ${st.source}`.toLowerCase().includes(q));
        return { name: co.name, stories };
      })
      .filter((co) => co.stories.length > 0);

    if (q && companies.length === 0) return { el: null, count: 0 };

    const secEl = createEl("section", `editorial-section desk-section desk-${desk.id}`);
    secEl.id = `desk-${desk.id}`;

    const header = createEl("div", "section-header desk-header");
    const headerLeft = createEl("div");
    headerLeft.appendChild(createEl("span", "section-kicker-red", desk.title));
    headerLeft.appendChild(createEl("h2", "section-heading", desk.kicker));
    header.appendChild(headerLeft);
    const storyTotal = companies.reduce((n, co) => n + co.stories.length, 0);
    header.appendChild(
      createEl(
        "span",
        "section-submeta",
        `${companies.length} of ${desk.trackedCount} companies in the news \u2022 Last ${desk.windowDays || 7} days`
      )
    );
    secEl.appendChild(header);

    if (companies.length === 0) {
      secEl.appendChild(createEl("p", "desk-empty", `No fresh coverage on these companies in the last ${desk.windowDays || 7} days.`));
      return { el: secEl, count: 0 };
    }

    const grid = createEl("div", "desk-grid");
    companies.forEach((co) => {
      const block = createEl("article", "desk-company");
      const head = createEl("div", "desk-company-head");
      head.appendChild(createEl("h3", "desk-company-name", co.name));
      head.appendChild(createEl("span", "desk-company-count", `${co.stories.length} ${co.stories.length === 1 ? "story" : "stories"}`));
      block.appendChild(head);

      const list = createEl("ul", "desk-stories");
      co.stories.forEach((st) => {
        const li = createEl("li", "desk-story");
        li.appendChild(createExternalLink(st.url, st.title, "desk-headline"));
        li.appendChild(createEl("div", "desk-story-meta", `${st.source || "Source"} \u2022 ${st.relativeAge || st.publishedDisplay || ""}`));
        list.appendChild(li);
      });
      block.appendChild(list);
      grid.appendChild(block);
    });
    secEl.appendChild(grid);
    return { el: secEl, count: storyTotal };
  }

  function renderPaper() {
    const edition = currentEdition;
    if (!edition) return;

    const q = els.filterInput.value.trim().toLowerCase();

    els.liveIndicator.textContent = isServerMode ? "LIVE EDITION" : isHosted ? "ONLINE EDITION" : "SNAPSHOT";
    els.lastUpdated.textContent = edition.generatedAtDisplay || "--";
    els.issueNumber.textContent = `${edition.volumeLabel || "VOL. I"} \u2022 ${edition.issueNumber || "ISSUE NO. 001"}`;
    els.datelineDate.textContent = edition.dateline || "";
    if (edition.tagline) els.paperTagline.textContent = edition.tagline;
    els.storyCountBadge.textContent = `${edition.totalStories || 0} stories`;

    if (edition.quote) {
      els.quoteText.textContent = `\u201C${edition.quote.quote}\u201D`;
      els.quoteAuthor.textContent = `\u2014 ${edition.quote.author}${edition.quote.title ? `, ${edition.quote.title}` : ""}`;
    }

    renderTabs(edition);
    renderMarketsSidebar(edition);

    const visibleSections = (edition.sections || []).filter((sec) => activeTabId === "all" || sec.id === activeTabId);

    // Determine big Lead Story
    let leadStory = null;
    let leadSectionTitle = "";
    let excludeLeadUrl = "";

    if (activeTabId === "all") {
      const candidates = (edition.leadStories || []).filter((st) => {
        if (!q) return true;
        return `${st.title} ${st.summary} ${st.source} ${st.sectionTitle}`.toLowerCase().includes(q);
      });
      if (candidates.length > 0) {
        leadStory = candidates[0];
        leadSectionTitle = leadStory.sectionTitle || "Front Page";
        excludeLeadUrl = leadStory.url;
      }
    } else if (visibleSections.length === 1) {
      const sec = visibleSections[0];
      const secMatches = (sec.stories || []).filter((st) => {
        if (!q) return true;
        return `${st.title} ${st.summary} ${st.source}`.toLowerCase().includes(q);
      });
      if (secMatches.length > 0) {
        leadStory = secMatches[0];
        leadSectionTitle = sec.title;
        excludeLeadUrl = leadStory.url;
      }
    }

    renderLeadStory(leadStory, leadSectionTitle);

    // Portfolio Desk & Watchlist Wire
    els.desksContainer.innerHTML = "";
    let deskShown = 0;
    (edition.desks || [])
      .filter((desk) => activeTabId === "all" || desk.id === activeTabId)
      .forEach((desk) => {
        const { el, count } = renderDesk(desk, q);
        if (el) {
          els.desksContainer.appendChild(el);
          deskShown += count;
        }
      });

    // Render 3-column story sections
    els.sectionsContainer.innerHTML = "";
    let totalShown = (leadStory ? 1 : 0) + deskShown;

    visibleSections.forEach((sec) => {
      const stories = (sec.stories || []).filter((st) => {
        if (st.url === excludeLeadUrl) return false;
        if (!q) return true;
        return `${st.title} ${st.summary} ${st.source}`.toLowerCase().includes(q);
      });

      if (stories.length === 0) return;
      totalShown += stories.length;

      const secEl = createEl("section", "editorial-section");
      secEl.id = `section-${sec.id}`;

      const header = createEl("div", "section-header");
      const headerLeft = createEl("div");
      headerLeft.appendChild(createEl("span", "section-kicker-red", `SECTION ${String(sec.number).padStart(2, "0")}`));
      headerLeft.appendChild(createEl("h2", "section-heading", sec.title));
      header.appendChild(headerLeft);
      header.appendChild(createEl("span", "section-submeta", `${sec.kicker} \u2022 ${stories.length} Stories`));
      secEl.appendChild(header);

      const grid = createEl("div", "stories-grid");
      const shortTag = TAB_LABELS[sec.id] || sec.title;
      stories.forEach((st) => {
        grid.appendChild(renderStoryCard(st, shortTag));
      });
      secEl.appendChild(grid);

      els.sectionsContainer.appendChild(secEl);
    });

    if (totalShown === 0) {
      els.sectionsContainer.appendChild(createEl("div", "empty-state", "No stories match your current search filter."));
    }

    // Trusted Sources Colophon
    els.sourcesGrid.innerHTML = "";
    (edition.trustedSources || []).forEach((src) => {
      const chip = createExternalLink(src.url || "#", "", "source-chip");
      chip.appendChild(createEl("span", "", src.name));
      chip.appendChild(createEl("span", "source-chip-count", `${src.count} ${src.count === 1 ? "story" : "stories"}`));
      els.sourcesGrid.appendChild(chip);
    });

    updateCountdown();
  }

  function updateCountdown() {
    if (!currentEdition || !currentEdition.nextRefreshIso) {
      els.countdown.textContent = "12h 00m";
      return;
    }
    const target = Date.parse(currentEdition.nextRefreshIso);
    if (Number.isNaN(target)) {
      els.countdown.textContent = "12h 00m";
      return;
    }
    const diffMs = target - Date.now();
    if (diffMs <= 0) {
      els.countdown.textContent = "Due now";
      if ((isServerMode || isHosted) && !refreshInProgress && Date.now() - lastAutoAttempt > 15 * 60 * 1000) {
        lastAutoAttempt = Date.now();
        triggerRefresh(true);
      }
      return;
    }
    const totalMins = Math.floor(diffMs / 60000);
    const hrs = Math.floor(totalMins / 60);
    const mins = totalMins % 60;
    els.countdown.textContent = `${hrs}h ${String(mins).padStart(2, "0")}m`;
  }

  async function fetchHostedEdition() {
    const res = await fetch(`data/edition.json?t=${Date.now()}`, { cache: "no-store" });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    return res.json();
  }

  async function checkHostedEdition(isAuto) {
    refreshInProgress = true;
    els.refreshBtn.disabled = true;
    els.refreshBtn.classList.add("is-loading");
    els.refreshBtnLabel.textContent = "Checking...";
    try {
      const latest = await fetchHostedEdition();
      const isNewer = !currentEdition || Date.parse(latest.generatedAtIso) > Date.parse(currentEdition.generatedAtIso);
      currentEdition = latest;
      renderPaper();
      if (isNewer) {
        showToast(`Latest edition loaded \u2014 ${latest.totalStories} stories, built ${latest.generatedAtDisplay}.`, 5000);
      } else if (!isAuto) {
        showToast(`You're on the latest edition (built ${latest.generatedAtDisplay}). A new one is published automatically every 12 hours.`, 6500);
      }
    } catch (err) {
      if (!isAuto) showToast(`Couldn't check for a new edition (${err.message}). Check your internet connection.`, 6000);
    } finally {
      refreshInProgress = false;
      els.refreshBtn.disabled = false;
      els.refreshBtn.classList.remove("is-loading");
      els.refreshBtnLabel.textContent = "Refresh Now";
    }
  }

  async function loadInitialEdition() {
    if (isHosted) {
      try {
        currentEdition = await fetchHostedEdition();
        renderPaper();
        return;
      } catch (_) { /* fall back to the bundled snapshot below */ }
    }
    if (isServerMode) {
      try {
        const res = await fetch("/api/edition", { cache: "no-store" });
        if (res.ok) {
          currentEdition = await res.json();
          renderPaper();
          return;
        }
      } catch (_) {
        isServerMode = false;
      }
    }

    if (window.DWAITH_TIMES_EDITION) {
      currentEdition = window.DWAITH_TIMES_EDITION;
      renderPaper();
    } else {
      showToast("No edition snapshot found yet. Run Start-Dwaith-Times.bat to generate today's edition.", 0);
    }
  }

  async function triggerRefresh(isAuto = false) {
    if (refreshInProgress) return;
    if (isHosted) {
      await checkHostedEdition(isAuto);
      return;
    }
    if (!isServerMode) {
      showToast("Live RSS & market refresh requires the local Dwaith Times server. Launch Start-Dwaith-Times.bat.", 6500);
      return;
    }

    refreshInProgress = true;
    els.refreshBtn.disabled = true;
    els.refreshBtn.classList.add("is-loading");
    els.refreshBtnLabel.textContent = isAuto ? "Updating..." : "Refreshing...";

    try {
      // 1) Ask the laptop to start refreshing (it replies straight away)
      const startRes = await fetch("/api/refresh", { method: "POST", cache: "no-store" });
      if (!startRes.ok) throw new Error(`HTTP ${startRes.status}`);

      // 2) Check back every few seconds until the new edition is ready (max ~10 min)
      const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
      const startedAt = Date.now();
      let status = null;
      let netErrors = 0;
      await sleep(2000);
      while (Date.now() - startedAt < 10 * 60 * 1000) {
        try {
          const st = await fetch("/api/status", { cache: "no-store" });
          if (st.ok) {
            status = await st.json();
            netErrors = 0;
            if (!status.isRefreshing && !status.refreshRequested) break;
          }
        } catch (_) {
          // Phone may briefly drop Wi-Fi or sleep; keep trying a few times
          netErrors++;
          if (netErrors >= 10) throw new Error("lost connection to the laptop");
        }
        const secs = Math.round((Date.now() - startedAt) / 1000);
        els.refreshBtnLabel.textContent = `${isAuto ? "Updating" : "Refreshing"}... ${secs}s`;
        await sleep(3000);
      }
      if (!status || status.isRefreshing || status.refreshRequested) {
        throw new Error("still working on the laptop, try again in a minute");
      }
      if (status.lastError) throw new Error(status.lastError);

      // 3) Load the fresh edition
      const res = await fetch("/api/edition", { cache: "no-store" });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      currentEdition = await res.json();
      renderPaper();
      showToast(
        `${isAuto ? "12-hour auto-update" : "Edition refreshed"} \u2014 ${currentEdition.totalStories} stories & live market quotes synced.`,
        5000
      );
    } catch (err) {
      showToast(`Refresh failed (${err.message}). Keeping current edition.`, 6000);
    } finally {
      refreshInProgress = false;
      els.refreshBtn.disabled = false;
      els.refreshBtn.classList.remove("is-loading");
      els.refreshBtnLabel.textContent = "Refresh Now";
    }
  }

  els.refreshBtn.addEventListener("click", () => triggerRefresh(false));
  els.filterInput.addEventListener("input", renderPaper);

  window.setInterval(updateCountdown, 60 * 1000);
  window.setInterval(() => {
    if ((isServerMode || isHosted) && !refreshInProgress) {
      triggerRefresh(true);
    }
  }, REFRESH_MS);

  loadInitialEdition();
})();
