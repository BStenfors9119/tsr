#!/usr/bin/env node
//
// Import a normalized DirecTV package→channel lineup into the TSR backend.
//
// WHY: the backend's package filtering reads provider_packages /
// city_provider_package / provider_package_channel (see
// _db/migrations/directv_packages.sql). This script takes a normalized lineup
// file and loads it through the bulk endpoint
//   POST /api/providers/package/channels/import
// so a location only sees games on channels its subscribed packages carry.
//
// INPUT FILE (JSON), e.g. _location_info/directv-lineup.json:
//   {
//     "provider": "DirecTV",
//     "rows": [
//       { "package": "Commercial Entertainment", "channel": 206 },          // national tier → replicated to EVERY city of the provider
//       { "package": "Commercial Xtra Pack",     "channel": 207 },
//       { "package": "Sports Pack", "channel": 684, "city": "Del Mar" }      // market-specific RSN → that city only (SPACED city name)
//     ]
//   }
//
// DirecTV tiers are CUMULATIVE — a channel in Entertainment is also watchable
// by Choice/Ultimate/Premier subscribers. The filter matches ONE package, so
// the normalized file must already list each channel under EVERY tier that
// carries it (the PDF-parsing step that builds this file does that expansion).
//
// USAGE:
//   node _scripts/import-directv-packages.js <lineup.json> [--api <baseUrl>] [--dry-run]
//   # default api: https://api.thesportsremote.com/api
//
// Requires Node 18+ (global fetch). No npm deps.

const fs = require('fs');
const path = require('path');

function parseArgs(argv) {
    const args = { file: null, api: 'https://api.thesportsremote.com/api', dryRun: false };
    for (let i = 2; i < argv.length; i++) {
        const a = argv[i];
        if (a === '--api') args.api = argv[++i];
        else if (a === '--dry-run') args.dryRun = true;
        else if (!args.file) args.file = a;
    }
    return args;
}

const CHUNK = 100; // rows per request — the server loops sequentially per row

async function main() {
    const args = parseArgs(process.argv);
    if (!args.file) {
        console.error('Usage: node import-directv-packages.js <lineup.json> [--api <baseUrl>] [--dry-run]');
        process.exit(1);
    }

    const raw = fs.readFileSync(path.resolve(args.file), 'utf8');
    const data = JSON.parse(raw);
    const provider = data.provider;
    const rows = Array.isArray(data.rows) ? data.rows : [];
    if (!provider || !rows.length) {
        console.error('Input must have a "provider" and a non-empty "rows" array.');
        process.exit(1);
    }

    // Light validation so a malformed file fails loudly before any writes.
    const bad = rows.filter((r) => !r || !r.package || !(Number(r.channel) > 0));
    if (bad.length) {
        console.error(`${bad.length} row(s) missing package or channel, e.g.`, bad[0]);
        process.exit(1);
    }

    const national = rows.filter((r) => !r.city).length;
    console.log(`provider=${provider} rows=${rows.length} (${national} national / ${rows.length - national} city-specific)`);
    if (args.dryRun) {
        console.log('--dry-run: not sending. First 5 rows:', rows.slice(0, 5));
        return;
    }

    const totals = { rows: 0, upserted: 0, replicatedCities: 0, errors: 0 };
    for (let i = 0; i < rows.length; i += CHUNK) {
        const chunk = rows.slice(i, i + CHUNK);
        const resp = await fetch(`${args.api}/providers/package/channels/import`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ provider, rows: chunk })
        });
        if (!resp.ok) {
            console.error(`chunk ${i / CHUNK} failed: HTTP ${resp.status} ${await resp.text()}`);
            process.exit(1);
        }
        const summary = await resp.json();
        totals.rows += summary.rows || 0;
        totals.upserted += summary.upserted || 0;
        totals.replicatedCities += summary.replicatedCities || 0;
        totals.errors += (summary.errors && summary.errors.length) || 0;
        if (summary.errors && summary.errors.length) {
            console.warn(`  chunk ${i / CHUNK}: ${summary.errors.length} row error(s):`, summary.errors.slice(0, 3));
        }
        process.stdout.write(`  ${Math.min(i + CHUNK, rows.length)}/${rows.length}\r`);
    }
    console.log('\nDone:', totals);
    if (totals.errors) process.exitCode = 2;
}

main().catch((err) => {
    console.error(err);
    process.exit(1);
});
