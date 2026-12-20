// Validates both browser builds stay in sync. Run: node scripts/check.mjs
import { readFileSync } from 'node:fs';
const chrome = JSON.parse(readFileSync('chrome/manifest.json', 'utf8'));
const firefox = JSON.parse(readFileSync('firefox/manifest.json', 'utf8'));
const fail = (m) => { console.error('FAIL:', m); process.exit(1); };
if (chrome.version !== firefox.version) fail(`version mismatch ${chrome.version} vs ${firefox.version}`);
if (chrome.manifest_version !== 3) fail('chrome must be MV3');
const cm = chrome.content_scripts[0].matches, fm = firefox.content_scripts[0].matches;
if (JSON.stringify(cm) !== JSON.stringify(fm)) fail('content-script matches differ between builds');
if (JSON.stringify(cm) !== JSON.stringify(chrome.host_permissions)) fail('chrome host_permissions must mirror matches (popup tabs.query)');
for (const f of ['content.js', 'popup.html', 'popup.js']) {
  if (readFileSync(`chrome/${f}`, 'utf8') !== readFileSync(`firefox/${f}`, 'utf8')) fail(`${f} differs between builds`);
}
for (const f of ['chrome/content.js','chrome/popup.js','chrome/background.js','firefox/background.js']) {
  new Function(readFileSync(f, 'utf8')); // syntax check only
}
console.log(`OK: v${chrome.version}, ${cm.length} host patterns, shared files in sync`);
