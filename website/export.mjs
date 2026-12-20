// Optional: node website/export.mjs /path/to/Canopy.html
// The site itself opens directly from index.html without Node or a server.
import { readFileSync, writeFileSync } from 'node:fs';
import { extname } from 'node:path';

const destination = process.argv[2];
if (!destination) throw new Error("Supply an output file path");
const read = path => readFileSync(new URL(path, import.meta.url));
const text = path => read(path).toString('utf8');
const types = { '.webp': 'image/webp', '.png': 'image/png', '.woff2': 'font/woff2' };
function embed(path) {
  const type = types[extname(path)];
  if (!type) throw new Error('Unexpected asset ' + path);
  return 'data:' + type + ';base64,' + read(path).toString('base64');
}
const licenses = ['dmsans', 'instrumentserif', 'devanagari']
  .map(name => text('assets/fonts/' + name + '-OFL.txt')).join('\n');
const scripts = [];
const html = text('index.html')
  .replace(/<link rel="stylesheet" href="([^"]+)">/g, (_, path) =>
    '<style>\n' + text(path).replace(/url\((assets\/[^)]+)\)/g, (_, asset) => 'url(' + embed(asset) + ')') + '</style>')
  .replace(/(href|src)="(assets\/[^"]+)"/g, (_, key, path) => key + '="' + embed(path) + '"')
  .replace(/<script defer src="([^"]+)"><\/script>/g, (_, path) => {
    scripts.push('<script>\n' + text(path) + '</script>');
    return '';
  })
  .replace('</body>', () => scripts.join('\n') + '\n<!-- Font licenses\n' + licenses + '\n-->\n</body>');
writeFileSync(destination, html);
