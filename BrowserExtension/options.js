(() => {
  const policy = globalThis.VaultyPolicy;
  const list = document.getElementById("channel-list");
  const message = document.getElementById("message");
  const guardStatus = document.getElementById("guard-status");
  const saveButton = document.getElementById("save");
  const resetButton = document.getElementById("reset");

  function lineForChannel(channel) {
    const handle = channel.handles?.[0] ? `@${channel.handles[0]}` : "";
    const id = channel.ids?.[0] || "";
    if (!handle && channel.name === id) return id;
    if (!id && channel.name === handle) return handle;
    return [channel.name || handle || id, handle, id].join(" | ").replace(/ \| $/, "");
  }

  function load() {
    chrome.storage.sync.get({ allowedChannels: policy.DEFAULT_CHANNELS }, (result) => {
      const channels = policy.normalizeAllowlist(result.allowedChannels);
      list.value = channels.map(lineForChannel).join("\n");
    });
  }

  function parseLines() {
    const errors = [];
    const entries = [];
    list.value.split(/\r?\n/).forEach((rawLine, index) => {
      const line = rawLine.trim();
      if (!line) return;
      const parts = line.split("|").map((part) => part.trim());
      let entry;
      if (parts.length === 1) {
        entry = parts[0].startsWith("UC")
          ? { name: parts[0], channelId: parts[0] }
          : { name: parts[0], handle: parts[0] };
      } else {
        entry = {
          name: parts[0],
          handle: parts[1],
          channelId: parts[2]
        };
      }
      if (!policy.normalizeChannel(entry)) {
        errors.push(`line ${index + 1}`);
      } else {
        entries.push(entry);
      }
    });
    return { entries, errors };
  }

  function save() {
    const parsed = parseLines();
    if (parsed.errors.length) {
      message.textContent = `Invalid ${parsed.errors.join(", ")}. Use a @handle or UC channel ID.`;
      message.className = "message error";
      return;
    }
    if (!parsed.entries.length) {
      message.textContent = "Add at least one allowed channel, or use Reset defaults.";
      message.className = "message error";
      return;
    }
    storeChannels(parsed.entries, "Channels saved.");
  }

  function storeChannels(entries, confirmation) {
    chrome.storage.sync.set({ allowedChannels: entries }, () => {
      if (chrome.runtime.lastError) {
        message.textContent = "Chrome could not save the list. Check your storage and try again.";
        message.className = "message error";
        return;
      }
      load();
      message.textContent = confirmation;
      message.className = "message success";
    });
  }

  function reset() {
    storeChannels(policy.DEFAULT_CHANNELS, "Defaults restored. Alex Hormozi and MoreMozi are allowed.");
  }

  function loadGuardStatus() {
    chrome.runtime.sendMessage(
      { type: "vaulty-session-status", force: true },
      (status) => {
        const locked = !chrome.runtime.lastError && status?.installed === true && status.locked !== false;
        list.disabled = locked;
        saveButton.disabled = locked;
        resetButton.disabled = locked;
        if (locked) {
          guardStatus.textContent = "YouTube is locked. Fallback channel edits are held until a verified 45-minute session is open.";
          guardStatus.className = "message success";
        } else if (status?.installed === true) {
          guardStatus.textContent = "Timed YouTube session open. Fallback settings can be edited now.";
          guardStatus.className = "message";
        } else {
          guardStatus.textContent = "Channel filtering is active. Connecting Vaulty for Mac switches YouTube to timed sessions.";
          guardStatus.className = "message";
        }
      }
    );
  }

  saveButton.addEventListener("click", save);
  resetButton.addEventListener("click", reset);
  load();
  loadGuardStatus();
})();
