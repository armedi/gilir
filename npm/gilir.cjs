#!/usr/bin/env node

const { spawn } = require('node:child_process');
const { constants } = require('node:os');
const { getBinary } = require('./download.cjs');

async function main() {
  const binary = await getBinary();
  // The launcher owns this cached binary's updates. Marking the child lets
  // `gilir self-update` refuse and point at npm instead of overwriting a file
  // that `npm install` will replace on the next version bump.
  const env = { ...process.env, GILIR_NPM_LAUNCHER: '1' };
  const child = spawn(binary, process.argv.slice(2), { stdio: 'inherit', env });
  process.on('SIGINT', () => {
    // On Windows the child receives Ctrl+C from the console directly.
    if (process.platform !== 'win32') child.kill('SIGINT');
  });
  process.on('SIGTERM', () => child.kill('SIGTERM'));
  child.on('error', fail);
  child.on('exit', (code, signal) => {
    process.exitCode = code ?? (128 + constants.signals[signal]);
  });
}

function fail(error) {
  console.error(`gilir: ${error.message}`);
  process.exitCode = 1;
}

main().catch(fail);
