// Optional: node website/export.mjs /path/to/Canopy.html
// Writes the homepage there and the docs beside it as Canopy-docs.html, each one self-contained file.
// The site itself opens directly from index.html without Node or a server.
import { readFileSync, writeFileSync } from 'node:fs';
import { basename, dirname, extname, join } from 'node:path';

const destination = process.argv[2];
if (!destination) throw new Error("Supply an output file path");
const extension = extname(destination);
const docs = join(dirname(destination), basename(destination, extension) + '-docs' + extension);
const names = { 'index.html': basename(destination), 'docs.html': basename(docs) };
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
function bundle(page) {
  const scripts = [];
  return text(page)
    .replace(/<link rel="stylesheet" href="([^"]+)">/g, (_, path) =>
      '<style>\n' + text(path).replace(/url\((assets\/[^)]+)\)/g, (_, asset) => 'url(' + embed(asset) + ')') + '</style>')
    .replace(/(href|src)="(assets\/[^"]+)"/g, (_, key, path) => key + '="' + embed(path) + '"')
    .replace(/href="(index\.html|docs\.html)(#[^"]*)?"/g, (_, path, hash = '') =>
      'href="' + encodeURIComponent(names[path]) + hash + '"')
    .replace(/<script defer src="([^"]+)"><\/script>/g, (_, path) => {
      scripts.push('<script>\n' + text(path) + '</script>');
      return '';
    })
    .replace('</body>', () => scripts.join('\n') + '\n<!-- Font licenses\n' + licenses + '\n-->\n</body>');
}
writeFileSync(destination, bundle('index.html'));
writeFileSync(docs, bundle('docs.html'));
