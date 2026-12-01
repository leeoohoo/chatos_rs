const filters = document.querySelectorAll('.filter');
const cards = document.querySelectorAll('.reference-card');

for (const button of filters) {
  button.addEventListener('click', () => {
    for (const item of filters) item.classList.toggle('active', item === button);
    for (const card of cards) card.hidden = button.dataset.filter !== 'all' && card.dataset.kind !== button.dataset.filter;
  });
}
