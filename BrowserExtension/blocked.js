(() => {
  const params = new URLSearchParams(location.search);
  const platformNames = {
    tiktok: "TikTok",
    instagram: params.get("route") === "stories" ? "Instagram Stories" : "Instagram Reels",
    youtube: "YouTube Shorts",
    facebook: "Facebook Reels"
  };
  const platform = Object.hasOwn(platformNames, params.get("platform")) && platformNames[params.get("platform")];
  const mode = params.get("mode");
  const isShortForm = mode === "short-form" && platform;
  const isYouTubeSession = mode === "youtube-session";
  const title = document.getElementById("title");
  const copy = document.getElementById("copy");
  const hint = document.getElementById("hint");
  const manage = document.getElementById("manage");
  const sessionStatus = document.getElementById("session-status");
  let pollTimer = null;

  if (isShortForm) {
    document.title = `Vaulty — ${platform} blocked`;
    title.textContent = `${platform} blocked`;
    copy.textContent = {
      instagram: "You can still open regular posts, messages and sign-in links on Instagram.",
      facebook: "You can still open Ads Library, groups and sign-in links on Facebook.",
      youtube: "You can watch longer videos from your allowed channels or during a Vaulty session.",
      tiktok: "Vaulty blocks all of TikTok, including profile links and individual videos."
    }[params.get("platform")];
    manage.textContent = "Go back";
    hint.textContent = "Vaulty blocks short videos in this browser.";
  } else if (isYouTubeSession) {
    document.title = "Vaulty — YouTube locked";
    title.textContent = "YouTube is locked";
    copy.textContent = "Complete a challenge in Vaulty on your Mac, then approve a 45-minute session.";
    manage.textContent = "Unlock in Vaulty";
    hint.textContent = "Shorts stay blocked throughout your session.";
    pollSession();
  }

  manage?.addEventListener("click", () => {
    if (isShortForm) {
      if (history.length > 1) history.back();
      else location.replace("about:blank");
      return;
    }
    if (isYouTubeSession) {
      window.location.href = "vaulty://unlock-youtube";
      return;
    }
    chrome.runtime.openOptionsPage();
  });

  function pollSession() {
    clearTimeout(pollTimer);
    chrome.runtime.sendMessage(
      { type: "vaulty-session-status", force: true },
      (status) => {
        if (chrome.runtime.lastError || !status?.installed) {
          sessionStatus.textContent = "Finish the one-time guard setup in Vaulty first.";
          sessionStatus.className = "session-status warning";
          pollTimer = setTimeout(pollSession, 1500);
          return;
        }

        if (status.locked === false && Number(status.remainingSeconds) > 0) {
          sessionStatus.textContent = `Open for ${formatTime(status.remainingSeconds)}. Returning to YouTube…`;
          sessionStatus.className = "session-status success";
          const video = params.get("v");
          const target = video && /^[\w-]{11}$/.test(video)
            ? `https://www.youtube.com/watch?v=${video}` : "https://www.youtube.com/";
          setTimeout(() => location.replace(target), 250);
          return;
        }

        sessionStatus.textContent = "Locked now · no session time is running.";
        sessionStatus.className = "session-status";
        pollTimer = setTimeout(pollSession, 1000);
      }
    );
  }

  function formatTime(rawSeconds) {
    const seconds = Math.max(0, Number(rawSeconds) || 0);
    const minutes = Math.floor(seconds / 60);
    const remainder = Math.floor(seconds % 60);
    return `${String(minutes).padStart(2, "0")}:${String(remainder).padStart(2, "0")}`;
  }
})();
