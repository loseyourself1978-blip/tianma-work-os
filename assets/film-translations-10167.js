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
