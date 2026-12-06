let clickCount = 0;

const cardText = document.getElementById('cardText');
const clickButton = document.getElementById('clickButton');

clickButton.addEventListener('click', () => {
  clickCount += 1;
  if (clickCount % 2 === 1) {
    cardText.textContent = '哦，你按了奇数次呢！再按一次试试？';
  } else {
    cardText.textContent = '哇，你按了偶数次呢！再来？';
  }
});
