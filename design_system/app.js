// SPDX-License-Identifier: MIT
(() => {
  "use strict";

  const storageKey = "unbound-design-system-v3-candidate-07";
  const pages = ["foundations", "components", "templates", "motion"];
  const accents = [
    "cobalt",
    "violet",
    "forest",
    "teal",
    "crimson",
    "amber",
    "cyan",
    "magenta",
  ];
  const viewports = ["desktop", "mobile"];
  const templates = [
    "chats-home",
    "chat-empty",
    "chat-populated",
    "agent-live",
    "agent-attention",
    "agent-terminal",
    "settings",
    "assistant",
    "onboarding",
    "models",
    "subscription",
    "search",
  ];
  const retainedTemplates = new Set([
    "onboarding",
    "agent-live",
    "agent-attention",
    "agent-terminal",
  ]);
  const templateNames = {
    "chats-home": "Chats · Home",
    "chat-empty": "Chat · Empty",
    "chat-populated": "Chat · Conversation",
    "agent-live": "Agent · Live run",
    "agent-attention": "Agent · Permission",
    "agent-terminal": "Agent · Failed",
    settings: "Settings",
    assistant: "Assistant",
    onboarding: "Onboarding",
    models: "Models",
    subscription: "Subscription",
    search: "Search",
  };
  const pageNames = {
    foundations: "Foundations",
    components: "Components",
    templates: "Templates",
    motion: "Motion & guidance",
  };

  const conversations = [
    { icon: "🧭", title: "Product direction and launch scope decisions", preview: "Keep the first release focused around one coherent workflow.", time: "Now", favorite: true, unread: true },
    { icon: "🧪", title: "Agent benchmark regression review", preview: "Compare the latest run with the accepted baseline.", time: "8m", agent: true, unread: true },
    { icon: "🇭🇷", title: "Croatia itinerary for visiting family", preview: "A slower route with two nights near Plitvice.", time: "24m" },
    { icon: "🛠️", title: "Fix streaming retry race after conversation deletion", preview: "Trace the mounted state before persistence resumes.", time: "42m", favorite: true },
    { icon: "🔎", title: "Four-day workweek evidence brief", preview: "Six sources compared; draft still updating.", time: "1h", agent: true },
    { icon: "🌍", title: "Translate release notes to German and Croatian", preview: "Keep placeholders and product names unchanged.", time: "2h" },
    { icon: "⚖️", title: "Contractor agreement questions", preview: "Summarize the termination and IP clauses.", time: "3h", favorite: true },
    { icon: "🥗", title: "Weeknight meal plan with pantry leftovers", preview: "Five dinners, one shopping list, low waste.", time: "4h" },
    { icon: "📦", title: "Android AAB release checklist", preview: "Verify signing, symbols, and the version code.", time: "5h", favorite: true },
    { icon: "🤖", title: "Compare Claude 4.5 Sonnet and GPT-5.2 for coding", preview: "Focus on tool use, long context, and cost.", time: "Yesterday" },
    { icon: "🎤", title: "Wedding speech rough draft", preview: "Warm, short, and not too sentimental.", time: "Yesterday" },
    { icon: "📷", title: "Camera whitelist updater design", preview: "Make the refresh atomic and easy to audit.", time: "Yesterday" },
    { icon: "💶", title: "OpenRouter model cost notes", preview: "Normalize prompt and completion pricing.", time: "Mon", favorite: true },
    { icon: "🏠", title: "Home renovation budget — kitchen and bathroom", preview: "Add a 15% contingency and compare phases.", time: "Mon" },
    { icon: "🗣️", title: "Customer interview themes — June", preview: "Trust, speed, and model choice recur most often.", time: "Sun" },
    { icon: "🧬", title: "Explain blood test results in plain language", preview: "What each range means and what to ask the doctor.", time: "Sun" },
    { icon: "🌊", title: "Quiet weekend in Istria", preview: "Small towns, good food, minimal driving.", time: "Sat" },
    { icon: "🗄️", title: "Refactor database migration ladder", preview: "Separate copy, validation, and destructive cleanup.", time: "Sat" },
    { icon: "🎁", title: "Gift ideas for someone who already has everything", preview: "Prefer experiences and useful small luxuries.", time: "Fri" },
    { icon: "🧾", title: "Tax documents checklist for 2026", preview: "Group receipts, statements, and filing deadlines.", time: "Fri", favorite: true },
    { icon: "🔐", title: "Draft privacy policy update for AI connectors", preview: "Explain provider boundaries without legal fog.", time: "Thu" },
    { icon: "🗨️", title: "Learn Croatian — practical conversation practice", preview: "Ordering food, asking directions, and small talk.", time: "Thu" },
    { icon: "🧰", title: "Agent tool permission UX review", preview: "Make scope, duration, and consequence explicit.", time: "Wed", agent: true },
    { icon: "💬", title: "Support reply: conversations not syncing", preview: "Acknowledge the issue and give reversible steps.", time: "Wed" },
    { icon: "📚", title: "Book notes — The Design of Everyday Things", preview: "Affordances, feedback, mapping, and constraints.", time: "Tue" },
    { icon: "📈", title: "Q3 planning and operating priorities", preview: "Three outcomes, owners, risks, and checkpoints.", time: "Tue" },
    { icon: "💭", title: "Untitled chat", preview: "Can you help me think through this?", time: "Jul 1" },
  ];

  const providerLabels = {
    alibaba: "Alibaba",
    anthropic: "Anthropic",
    cohere: "Cohere",
    deepseek: "DeepSeek",
    google: "Google",
    meta: "Meta",
    microsoft: "Microsoft",
    mistral: "Mistral AI",
    nvidia: "NVIDIA",
    openai: "OpenAI",
    openrouter: "OpenRouter",
    perplexity: "Perplexity",
    qwen: "Qwen",
    xai: "xAI",
  };

  const models = [
    { provider: "anthropic", name: "Claude 4.5 Sonnet", context: "200K", tags: ["Vision", "Reasoning", "ZDR"], favorite: true },
    { provider: "openai", name: "GPT-5.2 Chat", context: "400K", tags: ["Vision", "Reasoning"], favorite: true },
    { provider: "google", name: "Gemini 3.1 Pro Preview", context: "1M", tags: ["Vision", "Reasoning"], favorite: true, selected: true },
    { provider: "deepseek", name: "DeepSeek R1 0528 (free)", context: "164K", tags: ["Reasoning", "Free"], favorite: true },
    { provider: "anthropic", name: "Claude 4.5 Opus 2025-11-24", context: "200K", tags: ["Vision", "Reasoning", "ZDR"] },
    { provider: "anthropic", name: "Claude 3.7 Sonnet: Extended Thinking", context: "200K", tags: ["Vision", "Reasoning"] },
    { provider: "openai", name: "GPT-5 Mini", context: "400K", tags: ["Vision", "Reasoning"] },
    { provider: "openai", name: "GPT-4.1 2025-04-14", context: "1M", tags: ["Vision"] },
    { provider: "openai", name: "o3", context: "200K", tags: ["Vision", "Reasoning"] },
    { provider: "openai", name: "o4 Mini High", context: "200K", tags: ["Vision", "Reasoning"] },
    { provider: "google", name: "Gemini 3 Flash Preview", context: "1M", tags: ["Vision", "Reasoning"] },
    { provider: "google", name: "Gemini 2.5 Pro", context: "1M", tags: ["Vision", "Reasoning"] },
    { provider: "google", name: "Gemini 2.5 Flash", context: "1M", tags: ["Vision"] },
    { provider: "deepseek", name: "DeepSeek V3.1 Terminus", context: "164K", tags: ["Reasoning"] },
    { provider: "qwen", name: "Qwen3 235B A22B Thinking 2507", context: "262K", tags: ["Reasoning"] },
    { provider: "qwen", name: "Qwen3 Coder 480B A35B Instruct", context: "262K", tags: ["Reasoning"] },
    { provider: "qwen", name: "Qwen2.5 VL 72B Instruct", context: "33K", tags: ["Vision"] },
    { provider: "meta", name: "Llama 4 Maverick", context: "1M", tags: ["Vision"] },
    { provider: "meta", name: "Llama 3.3 70B Instruct (free)", context: "131K", tags: ["Free"] },
    { provider: "mistral", name: "Mistral Large 2411", context: "131K", tags: ["ZDR"] },
    { provider: "mistral", name: "Mistral Small 3.1 24B Instruct", context: "128K", tags: ["Vision"] },
    { provider: "xai", name: "Grok 4.1 Fast", context: "2M", tags: ["Reasoning"] },
    { provider: "xai", name: "Grok 3 Mini Beta", context: "131K", tags: ["Reasoning"] },
    { provider: "perplexity", name: "Sonar Pro Search", context: "200K", tags: ["Reasoning"] },
    { provider: "nvidia", name: "Llama 3.1 Nemotron Ultra 253B v1", context: "131K", tags: ["Reasoning"] },
    { provider: "cohere", name: "Command R7B 12-2024", context: "128K", tags: [] },
    { provider: "microsoft", name: "Phi-4 Multimodal Instruct", context: "131K", tags: ["Vision"] },
    { provider: "openrouter", name: "Auto Router", context: "Varies", tags: ["ZDR"] },
    { provider: "openrouter", name: "Horizon Beta", context: "256K", tags: ["Reasoning", "Free"] },
    { provider: "alibaba", name: "Tongyi DeepResearch 30B A3B", context: "128K", tags: ["Reasoning"] },
  ];

  const escapeMarkup = (value) => String(value).replace(
    /[&<>"']/g,
    (character) => ({
      "&": "&amp;",
      "<": "&lt;",
      ">": "&gt;",
      '"': "&quot;",
      "'": "&#039;",
    })[character],
  );

  const conversationRows = (compact) => conversations.map((chat, index) => {
    const title = escapeMarkup(chat.title);
    const agentBadge = chat.agent
      ? '<span class="agent-badge">Agent</span>'
      : "";
    const unreadDot = chat.unread
      ? '<i class="unread-dot" aria-label="Unread"></i>'
      : "";
    const favorite = chat.favorite
      ? '<svg aria-label="Favorite"><use href="#i-star"></use></svg>'
      : "";
    if (compact) {
      return `<button class="sidebar-chat ${index === 0 ? "selected" : ""}" type="button" title="${title}"><span>${unreadDot}<strong>${title}</strong>${agentBadge}</span><small>${escapeMarkup(chat.time)}</small></button>`;
    }
    return `<button class="home-conversation-row ${index === 0 ? "selected" : ""}" type="button"><span class="conversation-avatar hue-${(index % 8) + 1}">${chat.icon}</span><span class="conversation-copy"><span><strong>${title}</strong>${agentBadge}</span><small>${escapeMarkup(chat.preview)}</small></span><span class="conversation-meta">${favorite}<small>${escapeMarkup(chat.time)}</small>${unreadDot}</span></button>`;
  }).join("");

  const modelRows = (items) => items.map((model) => {
    const name = escapeMarkup(model.name);
    const provider = escapeMarkup(providerLabels[model.provider]);
    const tags = model.tags.map(
      (tag) => `<span class="model-tag ${tag.toLowerCase()}">${escapeMarkup(tag)}</span>`,
    ).join("");
    return `<div class="model-row ${model.selected ? "selected" : ""}"><button class="model-select" type="button" title="${name} · ${provider}"><span class="provider-logo provider-${model.provider}" aria-hidden="true"></span><span class="model-copy"><strong>${name}</strong><small>${provider} · ${escapeMarkup(model.context)} context</small><span class="model-tags">${tags}</span></span>${model.selected ? '<span class="model-selected"><svg><use href="#i-check"></use></svg></span>' : ""}</button><span class="model-row-actions"><button class="model-action" type="button" aria-label="Settings for ${name}"><svg><use href="#i-settings"></use></svg></button><button class="model-action ${model.favorite ? "favorite" : ""}" type="button" aria-label="Favorite ${name}"><svg><use href="#i-star"></use></svg></button></span></div>`;
  }).join("");

  const renderFixtures = () => {
    const sidebarTemplate = document.querySelector("#workspace-sidebar-template");
    document.querySelectorAll("[data-workspace-sidebar]").forEach((sidebar) => {
      sidebar.replaceChildren(sidebarTemplate.content.cloneNode(true));
    });
    document.querySelectorAll("[data-sidebar-chats]").forEach((target) => {
      target.innerHTML = conversationRows(true);
    });
    document.querySelectorAll("[data-home-chats]").forEach((target) => {
      target.innerHTML = conversationRows(false);
    });
    const modelFixtures = {
      favorites: models.filter((model) => model.favorite),
      recent: [models[2], models[0], models[14], models[21]],
      all: models,
    };
    document.querySelectorAll("[data-model-fixture]").forEach((target) => {
      target.innerHTML = modelRows(modelFixtures[target.dataset.modelFixture]);
    });
  };

  const readStoredState = () => {
    try {
      return JSON.parse(localStorage.getItem(storageKey) || "{}");
    } catch (_) {
      return {};
    }
  };

  const stored = readStoredState();
  const query = new URLSearchParams(window.location.search);
  const state = {
    theme: ["light", "dark"].includes(query.get("theme"))
      ? query.get("theme")
      : ["light", "dark"].includes(stored.theme)
        ? stored.theme
        : "light",
    accent: accents.includes(query.get("accent"))
      ? query.get("accent")
      : accents.includes(stored.accent)
        ? stored.accent
        : "cobalt",
    viewport: viewports.includes(query.get("viewport"))
      ? query.get("viewport")
      : viewports.includes(stored.viewport)
        ? stored.viewport
        : "desktop",
    motion: ["full", "reduced"].includes(query.get("motion"))
      ? query.get("motion")
      : ["full", "reduced"].includes(stored.motion)
        ? stored.motion
        : window.matchMedia("(prefers-reduced-motion: reduce)").matches
          ? "reduced"
          : "full",
    template: templates.includes(query.get("template"))
      ? query.get("template")
      : templates.includes(stored.template)
        ? stored.template
        : "onboarding",
  };

  const body = document.body;
  body.classList.add("is-initializing");
  const pageTitle = document.querySelector("[data-page-title]");
  const templateSelect = document.querySelector("[data-template-select]");
  const accentSelect = document.querySelector("[data-accent-select]");
  const previewName = document.querySelector("[data-preview-name]");
  const previewSize = document.querySelector("[data-preview-size]");
  const viewportReadout = document.querySelector("[data-viewport-readout]");
  const dialog = document.querySelector("#preview-dialog");
  const toast = document.querySelector("[data-toast]");
  let toastTimer;

  const persist = () => {
    try {
      localStorage.setItem(storageKey, JSON.stringify(state));
    } catch (_) {
      // The preview remains fully functional when file storage is unavailable.
    }
  };

  const setPressedState = (selector, value) => {
    document.querySelectorAll(selector).forEach((control) => {
      const isActive = control.dataset.setTheme === value
        || control.dataset.setViewport === value
        || control.dataset.setAccent === value;
      control.classList.toggle("active", isActive);
      control.setAttribute("aria-pressed", String(isActive));
    });
  };

  const applyTheme = () => {
    body.dataset.theme = state.theme;
    setPressedState("[data-set-theme]", state.theme);
  };

  const applyAccent = () => {
    body.dataset.accent = state.accent;
    accentSelect.value = state.accent;
    setPressedState("[data-set-accent]", state.accent);
  };

  const applyViewport = () => {
    body.dataset.viewport = state.viewport;
    setPressedState("[data-set-viewport]", state.viewport);
    const dimensions = state.viewport === "mobile" ? "412 × 892" : "1280 × 800";
    previewSize.textContent = dimensions;
    viewportReadout.textContent = dimensions;
  };

  const applyMotion = () => {
    body.dataset.motion = state.motion;
    const reduced = state.motion === "reduced";
    document.querySelectorAll("[data-toggle-motion]").forEach((button) => {
      button.setAttribute("aria-pressed", String(reduced));
    });
    document.querySelectorAll("[data-motion-label]").forEach((label) => {
      label.textContent = reduced ? "Reduced" : "On";
    });
  };

  const applyTemplate = () => {
    templateSelect.value = state.template;
    const rejectedGroup = document.querySelector("[data-rejected-templates]");
    rejectedGroup.open = !retainedTemplates.has(state.template);
    document.querySelectorAll("[data-template]").forEach((template) => {
      template.hidden = template.dataset.template !== state.template;
    });
    document.querySelectorAll("[data-set-template]").forEach((button) => {
      const active = button.dataset.setTemplate === state.template;
      button.classList.toggle("active", active);
      button.setAttribute("aria-pressed", String(active));
    });
    previewName.textContent = templateNames[state.template];
  };

  const currentPage = () => {
    const route = window.location.hash.replace(/^#/, "").split("?")[0];
    return pages.includes(route) ? route : "templates";
  };

  const applyRoute = () => {
    const page = currentPage();
    document.querySelectorAll("[data-page]").forEach((section) => {
      section.hidden = section.dataset.page !== page;
    });
    document.querySelectorAll("[data-route]").forEach((link) => {
      const active = link.dataset.route === page;
      link.classList.toggle("active", active);
      if (active) link.setAttribute("aria-current", "page");
      else link.removeAttribute("aria-current");
    });
    pageTitle.textContent = pageNames[page];
    document.title = `${pageNames[page]} · Unbound Design System v3`;
    body.classList.remove("rail-open");
    window.scrollTo({ top: 0, behavior: state.motion === "reduced" ? "auto" : "smooth" });
  };

  const applyAll = () => {
    applyTheme();
    applyAccent();
    applyViewport();
    applyMotion();
    applyTemplate();
    applyRoute();
    persist();
  };

  const showToast = (message) => {
    window.clearTimeout(toastTimer);
    toast.querySelector("span").textContent = message;
    toast.hidden = false;
    toastTimer = window.setTimeout(() => {
      toast.hidden = true;
    }, 2400);
  };

  document.addEventListener("click", (event) => {
    const themeControl = event.target.closest("[data-set-theme]");
    if (themeControl) {
      state.theme = themeControl.dataset.setTheme;
      applyTheme();
      persist();
      return;
    }

    const viewportControl = event.target.closest("[data-set-viewport]");
    if (viewportControl) {
      state.viewport = viewportControl.dataset.setViewport;
      applyViewport();
      persist();
      return;
    }

    const accentControl = event.target.closest("[data-set-accent]");
    if (accentControl) {
      state.accent = accentControl.dataset.setAccent;
      applyAccent();
      persist();
      return;
    }

    const templateControl = event.target.closest("[data-set-template]");
    if (templateControl) {
      state.template = templateControl.dataset.setTemplate;
      applyTemplate();
      persist();
      return;
    }

    if (event.target.closest("[data-toggle-motion]")) {
      state.motion = state.motion === "full" ? "reduced" : "full";
      applyMotion();
      persist();
      return;
    }

    if (event.target.closest("[data-toggle-rail]")) {
      body.classList.toggle("rail-open");
      return;
    }

    if (event.target.closest("[data-open-dialog]")) {
      dialog.showModal();
      return;
    }

    if (event.target.closest("[data-replay-motion]")) {
      body.classList.remove("motion-replay");
      requestAnimationFrame(() => {
        requestAnimationFrame(() => body.classList.add("motion-replay"));
      });
    }
  });

  accentSelect.addEventListener("change", () => {
    state.accent = accentSelect.value;
    applyAccent();
    persist();
  });

  templateSelect.addEventListener("change", () => {
    state.template = templateSelect.value;
    applyTemplate();
    persist();
  });

  dialog.addEventListener("click", (event) => {
    if (event.target === dialog) dialog.close("cancel");
  });

  dialog.addEventListener("close", () => {
    if (dialog.returnValue === "confirm") showToast("Message updated in preview");
  });

  window.addEventListener("hashchange", applyRoute);
  window.addEventListener("keydown", (event) => {
    if (event.key === "Escape") body.classList.remove("rail-open");
  });

  if (!window.location.hash) {
    history.replaceState(null, "", `${window.location.pathname}${window.location.search}#templates`);
  }
  renderFixtures();
  applyAll();
  requestAnimationFrame(() => {
    requestAnimationFrame(() => body.classList.remove("is-initializing"));
  });
})();
