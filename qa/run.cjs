'use strict';
const path = require('node:path');
const {spawnSync} = require('node:child_process');
const role = process.env.PEER;
const mobile = role === 'android';
if (!['wina','winb','android'].includes(role) || process.env.RUNNER_ENVIRONMENT !== 'github-hosted') process.exit(2);
process.env.NODE_PATH = path.resolve('qa/node_modules');
const child = spawnSync(mobile ? 'bash' : 'pwsh',
  mobile ? ['qa/android.sh'] : ['-NoProfile','-File','qa/windows.ps1','-Role',role],
  {stdio:'inherit'});
process.exit(child.status ?? 1);
