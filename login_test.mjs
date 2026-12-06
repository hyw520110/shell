import { chromium } from 'playwright';

const browser = await chromium.launch({
  executablePath: '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
  headless: true
});
const page = await browser.newPage();

await page.goto('http://localhost:8080/login', { waitUntil: 'domcontentloaded', timeout: 30000 });
console.log('标题:', await page.title());

await page.fill('#j_username', 'jks');
await page.fill('#j_password', 'admin123');

const [response] = await Promise.all([
  page.waitForNavigation({ timeout: 15000 }),
  page.click('button[type="submit"], input[type="submit"]')
]);

console.log('登录后 URL:', page.url());
console.log('状态:', response.status());
const bodyText = await page.evaluate(() => document.body.innerText.substring(0, 500));
console.log('页面内容:', bodyText.replace(/\n/g, ' | '));

await browser.close();
