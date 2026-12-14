for (const figure of document.querySelectorAll('.demo-player')) {
  const video = figure.querySelector('video');
  const translation = figure.querySelector('.film-translation');
  const track = video.querySelector('track[kind="metadata"]').track;
  const line = translation.querySelector('.translated-line');
  function update() {
    const cues = track.activeCues;
    line.textContent = translation.open && cues && cues.length ? cues[0].text : '';
  }
  translation.addEventListener('toggle', () => {
    track.mode = translation.open ? 'hidden' : 'disabled';
    update();
  });
  track.addEventListener('cuechange', update);
}

// A chapter jump is an explicit playback request. Keep the other five films silent.
for (const player of document.querySelectorAll('.case-row .demo-player')) {
  const video = player.querySelector('video');
  const chapters = player.querySelector('.jump-links');
  const others = [...document.querySelectorAll('.case-row video')].filter(v => v !== video);
  const pauseOthers = () => others.forEach(other => { if (!other.paused) other.pause(); });
  video.addEventListener('play', pauseOthers);
  let pendingTime = null;
  video.addEventListener('loadedmetadata', () => {
    if (pendingTime !== null) {
      video.currentTime = pendingTime;
      pendingTime = null;
    }
  });
  for (const step of chapters.querySelectorAll('button[data-seek]')) {
    step.addEventListener('click', () => {
      pauseOthers();
      const time = Number(step.dataset.seek);
      if (video.readyState >= 1) video.currentTime = time;
      else pendingTime = time;
      video.play().catch(() => { video.controls = true; });
      if (video.getBoundingClientRect().top < 0) video.scrollIntoView({block: 'center'});
    });
  }
  chapters.hidden = false;
}

for (const row of document.querySelectorAll('.case-row .demo-player')) {
  const video = row.querySelector('video');
  const jumps = Array.from(row.querySelectorAll('[data-seek]'));
  video.addEventListener('timeupdate', () => {
    jumps.forEach((button, i) => {
      const from = Number(button.dataset.seek);
      const to = i + 1 < jumps.length ? Number(jumps[i + 1].dataset.seek) : Infinity;
      if (video.currentTime >= from && video.currentTime < to) button.setAttribute('aria-current', 'step');
      else button.removeAttribute('aria-current');
    });
  });
}

// Leave the words on the cover clear. Without JS the native poster remains playable.
for (const video of document.querySelectorAll('.case-row video[poster]')) {
  const frame = document.createElement('div');
  frame.className = 'film-frame';
  video.before(frame);
  const start = document.createElement('button');
  start.type = 'button';
  start.className = 'film-start';
  const zh = video.closest('[lang]').lang === 'zh-CN';
  start.setAttribute('aria-label', (zh ? '播放 ' : 'Play ') + video.getAttribute('aria-label'));
  start.style.backgroundImage = 'url("' + video.poster + '")';
  frame.append(video, start);
  video.controls = false;
  function reveal() {
    video.controls = true;
    start.remove();
  }
  video.addEventListener('play', reveal, {once:true});
  video.addEventListener('error', reveal, {once:true});
  start.addEventListener('click', () => {
    const focused = document.activeElement === start;
    reveal();
    if (focused) video.focus({preventScroll:true});
    video.play().catch(() => { video.controls = true; });
  });
}
