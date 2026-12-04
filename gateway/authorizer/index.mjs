// Lambda REQUEST authorizer. Two credential types:
//   plsk_... API key  -> asks pleased-identity (/credentials/validate) on every call
//   JWT access token  -> verified here with pleased-identity's public keys (JWKS), no call per request
import { createPublicKey, verify } from 'node:crypto';

const IDENTITY_URL = process.env.IDENTITY_URL ?? 'http://host.docker.internal:9000';
const INTERNAL_KEY = process.env.IDENTITY_INTERNAL_KEY ?? '';
const TIMEOUT_MS = Number(process.env.IDENTITY_TIMEOUT_MS ?? 2000);
const JWKS_URL = process.env.IDENTITY_JWKS_URL ?? `${IDENTITY_URL}/oauth2/jwks`;
const TOKEN_ISSUER = process.env.TOKEN_ISSUER ?? 'http://pleased-identity';
const TOKEN_AUDIENCE = process.env.TOKEN_AUDIENCE ?? 'pleased-public-api';
const CLOCK_SKEW_SECONDS = Number(process.env.CLOCK_SKEW_SECONDS ?? 60);
const JWKS_MIN_REFRESH_MS = 10_000;
const JWKS_MAX_AGE_MS = Number(process.env.JWKS_MAX_AGE_SECONDS ?? 300) * 1000;

let signingKeys = new Map();
let jwksFetchedAt = 0;

const bearerFrom = (headers = {}) => {
  const value = Object.entries(headers).find(([name]) => name.toLowerCase() === 'authorization')?.[1] ?? '';
  const [scheme, credential] = value.split(' ');
  return scheme?.toLowerCase() === 'bearer' && credential ? credential : null;
};

const isJwt = (credential) => credential.split('.').length === 3;

const validateApiKey = async (credential) => {
  const response = await fetch(`${IDENTITY_URL}/api/v1/i/credentials/validate`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'X-Internal-Key': INTERNAL_KEY },
    body: JSON.stringify({ credential }),
    signal: AbortSignal.timeout(TIMEOUT_MS),
  });
  if (!response.ok) throw new Error(`identity validate returned ${response.status}`);
  return response.json();
};

const fetchSigningKeys = async () => {
  const response = await fetch(JWKS_URL, { signal: AbortSignal.timeout(TIMEOUT_MS) });
  if (!response.ok) throw new Error(`identity jwks returned ${response.status}`);
  const { keys = [] } = await response.json();
  signingKeys = new Map(keys
    .filter((jwk) => jwk.kty === 'RSA' && jwk.kid)
    .map((jwk) => [jwk.kid, createPublicKey({ key: jwk, format: 'jwk' })]));
  jwksFetchedAt = Date.now();
  console.log(JSON.stringify({ jwks: 'fetched', kids: [...signingKeys.keys()] }));
};

// Refetch when the cache is older than JWKS_MAX_AGE_MS (retired keys age out), or on an unknown kid
// (key rotation, or a forged kid: at most once per JWKS_MIN_REFRESH_MS).
const signingKeyFor = async (kid) => {
  const age = Date.now() - jwksFetchedAt;
  const unknownKid = !signingKeys.has(kid) && age > JWKS_MIN_REFRESH_MS;
  if (age > JWKS_MAX_AGE_MS || unknownKid) await fetchSigningKeys();
  return signingKeys.get(kid);
};

const decodeSegment = (segment) => JSON.parse(Buffer.from(segment, 'base64url').toString('utf8'));

const hasValidClaims = (claims) => {
  const now = Math.floor(Date.now() / 1000);
  const audiences = [].concat(claims.aud ?? []);
  return claims.iss === TOKEN_ISSUER
    && audiences.includes(TOKEN_AUDIENCE)
    && typeof claims.exp === 'number' && claims.exp + CLOCK_SKEW_SECONDS > now
    && (claims.nbf === undefined || claims.nbf - CLOCK_SKEW_SECONDS <= now)
    && Boolean(claims.workspace_id);
};

const rejected = (reason) => {
  console.log(JSON.stringify({ decision: 'deny', credential_type: 'OAUTH_ACCESS_TOKEN', reason }));
  return { active: false };
};

const validateAccessToken = async (token) => {
  const [encodedHeader, encodedClaims, signature] = token.split('.');
  let header;
  let claims;
  try {
    header = decodeSegment(encodedHeader);
    claims = decodeSegment(encodedClaims);
  } catch {
    return rejected('malformed');
  }
  if (header.alg !== 'RS256') return rejected('algorithm');
  const key = await signingKeyFor(header.kid);
  if (!key) return rejected('unknown kid');
  const signed = Buffer.from(`${encodedHeader}.${encodedClaims}`);
  if (!verify('RSA-SHA256', signed, key, Buffer.from(signature, 'base64url'))) return rejected('signature');
  if (!hasValidClaims(claims)) return rejected('claims');
  return {
    active: true,
    workspaceId: claims.workspace_id,
    clientApplicationId: claims.client_application_id,
    credentialId: claims.sub,
    type: 'OAUTH_ACCESS_TOKEN',
    scopes: [].concat(claims.scope ?? []),
  };
};

// Routes each scope opens, as METHOD/path under the stage. Keep in step with docs/openapi-public.yaml.
const ROUTES_BY_SCOPE = {
  'ticket.read': ['GET/v1/tickets', 'GET/v1/tickets/*'],
  'ticket.create': ['POST/v1/tickets'],
  'webhook.manage': ['*/v1/webhooks', '*/v1/webhooks/*'],
};

// Open to every credential that has at least one scope: Zapier's auth test and connection label.
const ROUTES_FOR_ANY_SCOPE = ['GET/v1/me'];

const stageArn = (methodArn) => methodArn.split('/').slice(0, 2).join('/');

const routesFor = (scopes) => {
  const scoped = [...new Set(scopes)].flatMap((scope) => ROUTES_BY_SCOPE[scope] ?? []);
  return scoped.length === 0 ? [] : [...scoped, ...ROUTES_FOR_ANY_SCOPE];
};

// The policy covers every route the scopes open, not just this request, so a cached result stays correct on AWS.
const allowedResources = ({ methodArn, scopes }) => routesFor(scopes)
  .map((route) => `${stageArn(methodArn)}/${route}`);

// Each key is mapped to an X-* header in the gateway integration (gateway/init/10-create-gateway.sh).
const MAPPED_CONTEXT_KEYS = ['workspace_id', 'client_application_id', 'credential_type', 'scopes'];

const contextFor = (result) => ({
  workspace_id: result.workspaceId,
  client_application_id: result.clientApplicationId,
  credential_id: result.credentialId,
  credential_type: result.type,
  scopes: (result.scopes ?? []).join(' '),
});

// API Gateway skips a header mapping whose context value is empty, which lets the client's own header through.
const hasEmptyMappedValue = (context) => MAPPED_CONTEXT_KEYS.some((key) => !context[key]);

const statement = (effect, resources) => ({ Action: 'execute-api:Invoke', Effect: effect, Resource: resources });

const matchesResource = (pattern, arn) => new RegExp(
  `^${pattern.split('*').map((part) => part.replace(/[.+?^${}()|[\]\\]/g, '\\$&')).join('.*')}$`,
).test(arn);

const policy = ({ statements, principalId, context }) => ({
  principalId,
  policyDocument: { Version: '2012-10-17', Statement: statements },
  ...(context && { context }),
});

// LocalStack puts the resource's method (ANY) in methodArn and decides on the first statement's effect alone, so a
// route the scopes don't open is checked here from httpMethod + path and gets an explicit Deny first.
// On AWS the extra Deny is harmless: that route is denied either way, and the Allow still covers the others.
const requestArn = (event) => `${stageArn(event.methodArn)}/${event.httpMethod}${event.path}`;

const scopedStatements = ({ resources, event }) => (resources.some((pattern) => matchesResource(pattern, requestArn(event)))
  ? [statement('Allow', resources)]
  : [statement('Deny', [event.methodArn]), statement('Allow', resources)]);

export const handler = async (event) => {
  const credential = bearerFrom(event.headers);
  if (!credential) throw new Error('Unauthorized');

  const result = isJwt(credential) ? await validateAccessToken(credential) : await validateApiKey(credential);
  if (!result.active) throw new Error('Unauthorized');

  const context = contextFor(result);
  const principalId = result.clientApplicationId ?? 'unknown';
  const resources = allowedResources({ methodArn: event.methodArn, scopes: result.scopes ?? [] });
  const denyReason = hasEmptyMappedValue(context) ? 'empty context value'
    : resources.length === 0 ? 'no route for these scopes' : null;
  if (denyReason) {
    console.log(JSON.stringify({
      decision: 'deny', credential_type: result.type, credential_id: result.credentialId, reason: denyReason,
    }));
    return policy({ statements: [statement('Deny', [`${stageArn(event.methodArn)}/*`])], principalId });
  }

  console.log(JSON.stringify({
    decision: 'allow', credential_type: result.type, credential_id: result.credentialId, workspace_id: result.workspaceId,
  }));
  return policy({ statements: scopedStatements({ resources, event }), principalId, context });
};
