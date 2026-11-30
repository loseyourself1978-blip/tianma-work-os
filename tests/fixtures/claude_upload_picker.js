// Synthetic local website. Its file input is mounted only in the Upload tab.
const fileControl = document.querySelector('input[type=file]');
fileControl.remove();
const trigger = document.createElement('button');
trigger.id = 'composer-files';
trigger.setAttribute('aria-haspopup', 'menu');
trigger.setAttribute('aria-label', 'Add files, connectors, and more');
document.getElementById('draft-area').append(trigger);
trigger.onclick = () => {
  const menu = document.createElement('div');
  menu.setAttribute('role', 'menu');
  menu.setAttribute('aria-labelledby', FOREIGN_MENU ? 'other-editor' : trigger.id);
  const upload = document.createElement('button');
  upload.setAttribute('role', 'menuitem');
  upload.textContent = 'Upload or add files';
  menu.append(upload);
  document.body.append(menu);
  upload.onclick = () => {
    menu.remove();
    const dialog = document.createElement('div');
    dialog.setAttribute('role', 'dialog');
    dialog.innerHTML = '<h2>Upload or add files</h2><button role="tab">Artifacts</button><button role="tab">Upload</button>';
    document.body.append(dialog);
    dialog.lastElementChild.onclick = () => {
      dialog.lastElementChild.setAttribute('aria-selected', 'true');
      const choose = document.createElement('button');
      choose.textContent = 'Choose files';
      if (DROP_ONLY) {
        const group = document.createElement('div');
        group.setAttribute('role','group');
        group.setAttribute('aria-label','Drag files or photos here');
        group.append(choose);dialog.append(group);
        group.addEventListener('drop', event => {
          fileControl.files = event.dataTransfer.files;
          fileControl.dispatchEvent(new Event('change'));
          dialog.remove();
        }, {once:true});
      } else {
        dialog.append(choose, fileControl);
        fileControl.addEventListener('change', () => dialog.remove(), {once:true});
      }
    };
  };
};
