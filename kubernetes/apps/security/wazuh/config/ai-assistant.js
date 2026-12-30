// AI Assistant of the dashboard, as code: privacy mode and the model provider.
//
// Wazuh keeps both in the indexer and reads neither from opensearch_dashboards.yml.
// Runs in the dashboard image and uses the plugin's own cipher and defaults, so the
// stored format always fits the version that reads it. Never prints a secret.
//
// Files in /secrets: INDEXER_PASSWORD, ENCRYPTION_KEY (same value as the
// dashboard's), PROVIDER_API_KEY.
// Environment: PROVIDER_NAME, PROVIDER_BASE_URL, PROVIDER_MODEL,
// NODE_EXTRA_CA_CERTS, optional INDEXER (https://indexer:9200), PLUGIN.
'use strict';

const { readFileSync } = require('node:fs');

const PLUGIN = process.env.PLUGIN || '/usr/share/wazuh-dashboard/plugins/wazuhAiAssistant';
const { ApiKeyCipher, parseEncryptionKey } = require(`${PLUGIN}/server/crypto/api-key-cipher`);
const { FIELD_POLICY_DEFAULTS } = require(`${PLUGIN}/server/tools/privacy`);

const INDEXER = process.env.INDEXER || 'https://indexer:9200';
const SETTINGS = '/_plugins/_setup/ai_assistant/settings';
const PROVIDERS = '/_plugins/_setup/ai_assistant/providers';
// Fixed, so that every run updates the same entry. The API key is encrypted for this ID.
const PROVIDER_ID = '5b0c8f0e-6d0f-4c55-9a41-0d8c2f7f3a10';

function env(name) {
  const value = process.env[name];
  if (!value) throw new Error(`${name} is not set`);
  return value;
}

function secret(name) {
  const value = readFileSync(`/secrets/${name}`, 'utf8');
  if (!value) throw new Error(`/secrets/${name} is empty`);
  return value;
}

async function call(method, path, body) {
  const auth = Buffer.from(`admin:${secret('INDEXER_PASSWORD')}`).toString('base64');
  const response = await fetch(INDEXER + path, {
    method,
    headers: { Authorization: `Basic ${auth}`, 'Content-Type': 'application/json' },
    body: body && JSON.stringify(body),
    signal: AbortSignal.timeout(30000),
  });
  if (method === 'GET' && response.status === 404) return {};
  // Without the response body: it may quote the request.
  if (!response.ok) throw new Error(`${method} ${path}: HTTP ${response.status}`);
  return method === 'GET' ? response.json() : undefined;
}

async function privacy() {
  const current = await call('GET', SETTINGS);
  // A field policy edited in the dashboard stays.
  await call('PUT', SETTINGS, {
    privacy_default_on: true,
    privacy_default_per_provider: {},
    user_can_override: current.user_can_override ?? true,
    field_policy: current.field_policy?.length ? current.field_policy : FIELD_POLICY_DEFAULTS,
  });
  if ((await call('GET', SETTINGS)).privacy_default_on !== true) throw new Error('privacy mode is not on');
  console.log('privacy mode on');
}

async function provider() {
  const cipher = new ApiKeyCipher(parseEncryptionKey(secret('ENCRYPTION_KEY')));
  const list = async () => (await call('GET', PROVIDERS)).providers ?? [];
  const wanted = {
    name: env('PROVIDER_NAME'),
    type: 'openai_compatible',
    base_url: env('PROVIDER_BASE_URL'),
    model: env('PROVIDER_MODEL'),
    api_key: cipher.encrypt(secret('PROVIDER_API_KEY'), PROVIDER_ID),
    is_default: true,
  };
  const existing = await list();
  if (existing.some((p) => p._id === PROVIDER_ID)) await call('PUT', `${PROVIDERS}/${PROVIDER_ID}`, wanted);
  else await call('POST', PROVIDERS, { ...wanted, id: PROVIDER_ID });
  // Only one default. Providers added in the dashboard stay otherwise unchanged.
  for (const { _id, ...other } of existing) {
    if (_id !== PROVIDER_ID && other.is_default) {
      await call('PUT', `${PROVIDERS}/${_id}`, { ...other, is_default: false });
    }
  }
  const stored = (await list()).find((p) => p._id === PROVIDER_ID);
  if (!stored || stored.model !== wanted.model ||
      cipher.decrypt(stored.api_key, PROVIDER_ID) !== secret('PROVIDER_API_KEY')) {
    throw new Error('the provider was not stored correctly');
  }
  console.log(`provider ${wanted.name} ok, model ${wanted.model}`);
}

// Privacy first: no provider without it.
privacy().then(provider).catch((error) => {
  console.error(error.message, error.cause?.code ?? '');
  process.exitCode = 1;
});
