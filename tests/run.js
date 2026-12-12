// Runs the tests without a Lua install:
//  1. checks chartscout.lua against Lua 5.1 (grammar, globals, standard library) with luaparse;
//  2. runs tests/test_chartscout.lua with fengari (Lua 5.3 written in JavaScript).
// Neither package is part of this repository. Install them anywhere outside it, then point
// NODE_PATH at that folder's node_modules:
//   npm install --prefix C:\Temp\lua-tools fengari luaparse
//   $env:NODE_PATH = "C:\Temp\lua-tools\node_modules"    (cmd: set NODE_PATH=..., bash: export NODE_PATH=...)
//   node tests/run.js

const fs = require('fs');
const path = require('path');

const root = path.resolve(__dirname, '..');
process.chdir(root);
let failed = false;

// Lua 5.1's standard library, as far as an SDK could use it.
const LUA51 = {
  string: 'byte char dump find format gmatch gsub len lower match rep reverse sub upper',
  table: 'concat insert maxn remove sort',
  math: 'abs acos asin atan atan2 ceil cos cosh deg exp floor fmod frexp huge ldexp log log10 max min modf pi pow rad random randomseed sin sinh sqrt tan tanh',
  os: 'clock date difftime execute exit getenv remove rename setlocale time tmpname',
  io: 'close flush input lines open output popen read stderr stdin stdout tmpfile type write',
  debug: 'traceback getinfo',
};
// Globals chartscout.lua may use: Lua 5.1's base library and Solar2D's.
const GLOBALS = new Set([
  'print', 'pairs', 'ipairs', 'next', 'type', 'tostring', 'tonumber', 'pcall', 'error', 'select',
  'require', 'setmetatable', 'getmetatable', 'rawget', 'rawset',
  'string', 'table', 'math', 'os', 'io', 'debug',
  'system', 'network', 'Runtime', 'timer', 'display',
]);

function checkLua51() {
  let luaparse;
  try {
    luaparse = require('luaparse');
  } catch (e) {
    console.log('skip  Lua 5.1 check (luaparse not found; see the top of tests/run.js)');
    return;
  }
  const source = fs.readFileSync(path.join(root, 'chartscout.lua'), 'utf8');
  let ast;
  try {
    ast = luaparse.parse(source, { luaVersion: '5.1', scope: true, locations: true });
  } catch (e) {
    console.log('FAIL  chartscout.lua is not Lua 5.1: ' + e.message);
    failed = true;
    return;
  }
  const problems = [];
  const globals = new Set(ast.globals.map((g) => g.name));
  for (const name of globals) {
    if (!GLOBALS.has(name)) problems.push('global "' + name + '"');
  }
  // library calls such as table.unpack that Lua 5.1 does not have
  const walk = (node) => {
    if (!node || typeof node !== 'object') return;
    if (Array.isArray(node)) { node.forEach(walk); return; }
    if (node.type === 'MemberExpression' && node.base.type === 'Identifier' && !node.base.isLocal &&
        LUA51[node.base.name] !== undefined) {
      const known = LUA51[node.base.name].split(' ');
      if (!known.includes(node.identifier.name)) {
        problems.push(node.base.name + '.' + node.identifier.name + ' (line ' + node.loc.start.line + ')');
      }
    }
    if (node.type === 'StringLiteral' && /\\(x|z|u\{)/.test(node.raw)) {
      problems.push('escape not in Lua 5.1: ' + node.raw + ' (line ' + node.loc.start.line + ')');
    }
    for (const key of Object.keys(node)) {
      if (key !== 'loc' && key !== 'range') walk(node[key]);
    }
  };
  walk(ast.body);
  if (problems.length) {
    console.log('FAIL  chartscout.lua uses what Lua 5.1 lacks: ' + problems.join(', '));
    failed = true;
  } else {
    console.log('ok    chartscout.lua is Lua 5.1 (grammar, globals and library calls)');
  }
}

function runTests() {
  let fengari;
  try {
    fengari = require('fengari');
  } catch (e) {
    console.log('FAIL  fengari not found; see the top of tests/run.js');
    failed = true;
    return;
  }
  const { lua, lauxlib, lualib, to_luastring } = fengari;
  const L = lauxlib.luaL_newstate();
  lualib.luaL_openlibs(L);
  const status = lauxlib.luaL_dofile(L, to_luastring('tests/test_chartscout.lua'));
  if (status !== lua.LUA_OK) {
    console.log(lua.lua_tojsstring(L, -1));
    failed = true;
  }
}

checkLua51();
runTests();
process.exit(failed ? 1 : 0);
