// Where yasc declares its names: tcc's -fdump-decls output (docs/yasc_editor.md
// in libs/tinycc), parsed.  The C/C++ extension reads plain C, so a declaration
// yasc wrote is not in what it knows, and Ctrl+click has nothing to answer with
// -- the compiler that read yasc answers instead.
'use strict';
const path = require('path');

// One line: `path:line:col:KIND:name`.  col is 1-based, 0 when tcc did not
// read the name straight from a file (a macro), so the caller finds it on that
// line.  The path is absolute for an included header; `-` for stdin.
function parseDump(stdout, cwd) {
  const out = [];
  for (const raw of stdout.split(/\r?\n/)) {
    const m = /^(.*):(\d+):(\d+):([fdvtsme]):([A-Za-z_]\w*)$/.exec(raw.replace(/\s+$/, ''));
    if (!m) continue;
    out.push({
      file: m[1] === '-' ? '-' : path.resolve(cwd, m[1]),
      line: +m[2],
      col: +m[3],
      kind: m[4],
      name: m[5],
    });
  }
  return out;
}

// The identifier TEXT holds at LINE/CHARACTER (0-based), else null -- what
// VSCode was asked about.  yasc's names are ASCII, as C's.
function symbolAt(text, line, character) {
  const lines = text.split('\n');
  if (line < 0 || line >= lines.length) return null;
  const l = lines[line];
  const word = /[A-Za-z_]\w*/g;
  let m;
  while ((m = word.exec(l))) {
    if (m.index <= character && character <= m.index + m[0].length) return m[0];
    if (m.index > character) break;
  }
  return null;
}

// The place of NAME on a dump line whose column tcc could not give: the first
// whole-word match, as the editor sees it (0-based).
function findInLine(line, name) {
  const m = new RegExp('(?:^|\\W)' + name + '(?!\\w)').exec(line);
  return m ? (m.index + (m[0].length - name.length)) : null;
}

// The modules TEXT imports (`import a.b;`, `import a.b: x, y;`, `import a.b
// as c;`, in an export block too), dotted names in the order written.
// Comments and strings are skipped so a word in prose is not an import.
function importedModules(text) {
  const code = text.replace(/\/\*[\s\S]*?\*\/|\/\/[^\n]*|"(?:\\.|[^"\\\n])*"/g, ' ');
  const out = [];
  const re = /(?:^|[;{}\s])import\s+([A-Za-z_]\w*(?:\s*\.\s*[A-Za-z_]\w*)*)/g;
  let m;
  while ((m = re.exec(code))) {
    const name = m[1].replace(/\s+/g, '');
    if (!out.includes(name)) out.push(name);
  }
  return out;
}

module.exports = { parseDump, symbolAt, findInLine, importedModules };
