// Переход по щелчку в любом месте строки таблицы. Без скрипта работает ссылка в первой ячейке.
document.addEventListener("click", (event) => {
  const row = event.target.closest("tr[data-href]");
  if (!row || event.target.closest("a, button") || window.getSelection().toString()) return;
  window.location.assign(row.dataset.href);
});
