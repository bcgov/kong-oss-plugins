import { test, expect } from "@playwright/test";
import { uniquePrefix, proxyGet, proxyRequest } from "../../../helpers/kong";
import {
  provisionPluginRoute,
  provisionSigningKeyset,
  trustSignConfig,
  cleanupByPrefix,
  cleanupStale,
  decodeJwt,
  findHeader,
  type SigningKeyset,
} from "../../../helpers/trust-sign";

const PREFIX = uniquePrefix("trust-sign");

const ISSUER = "https://edge.example.test/sdx.edge.myrg.dev";
const JWKS_URI = "https://jwks.example.test/keys.json";

let keyset: SigningKeyset;

test.describe("trust-sign — request manifest signing", () => {
  test.beforeAll(async ({ request }) => {
    await cleanupStale(request, "trust-sign-");
    keyset = await provisionSigningKeyset(request, { prefix: PREFIX });
  });

  test.afterAll(async ({ request }) => {
    await cleanupByPrefix(request, PREFIX);
  });

  // [Verifies: trust-sign.request-manifest-signing.standard-request-signing]
  test("signs the configured header with identity, digest, iss and jwks_uri claims", async ({
    request,
  }) => {
    const { routePath } = await provisionPluginRoute(request, {
      prefix: PREFIX,
      serviceTags: ["client:c1", "service:s1"],
      config: trustSignConfig(keyset.keysetName, {
        direction: "request",
        signature_header_key: "X-Trust-Manifest",
        issuer: ISSUER,
        jwks_uri: JWKS_URI,
      }),
    });

    const body = "standard signing body";
    const res = await proxyRequest(request, routePath, {
      method: "POST",
      pathSuffix: "/anything",
      data: body,
      headers: { "Content-Type": "text/plain" },
    });
    expect(res.status()).toBe(200);

    const echoedHeaders = (await res.json()).headers;
    const token = findHeader(echoedHeaders, "X-Trust-Manifest");
    expect(token).toBeTruthy();

    const { payload } = decodeJwt(token!);
    expect(payload.client_id).toBe("c1");
    expect(payload.service_id).toBe("s1");
    expect(payload.digest).toBe(findHeader(echoedHeaders, "Content-Digest"));
    expect(payload.iss).toBe(ISSUER);
    expect(payload.jwks_uri).toBe(JWKS_URI);

    // request_id is the Kong request ID for this exchange
    const kongRequestId = res.headers()["x-kong-request-id"];
    expect(kongRequestId).toBeTruthy();
    expect(payload.request_id).toBe(kongRequestId);
  });

  // [Verifies: trust-sign.request-manifest-signing.missing-service-tags-omit-identity]
  test("omits identity claims when the service has no tags", async ({
    request,
  }) => {
    const { routePath } = await provisionPluginRoute(request, {
      prefix: PREFIX,
      // no serviceTags
      config: trustSignConfig(keyset.keysetName, {
        direction: "request",
        jwks_uri: JWKS_URI,
      }),
    });

    const res = await proxyGet(request, routePath);
    expect(res.status()).toBe(200);

    const echoedHeaders = (await res.json()).headers;
    const token = findHeader(echoedHeaders, "X-Edge-Token");
    expect(token).toBeTruthy();

    const { payload } = decodeJwt(token!);
    expect(payload).not.toHaveProperty("client_id");
    expect(payload).not.toHaveProperty("service_id");
  });

  // [Verifies: trust-sign.request-manifest-signing.jwks-uri-unset-omits-claim]
  test("omits the jwks_uri claim when config.jwks_uri is unset", async ({
    request,
  }) => {
    const { routePath } = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: trustSignConfig(keyset.keysetName, { direction: "request" }), // jwks_uri deliberately unset
    });

    const res = await proxyGet(request, routePath);
    expect(res.status()).toBe(200);

    const echoedHeaders = (await res.json()).headers;
    const token = findHeader(echoedHeaders, "X-Edge-Token");
    expect(token).toBeTruthy();
    const { payload } = decodeJwt(token!);
    expect(payload).not.toHaveProperty("iss");
    expect(payload).not.toHaveProperty("jwks_uri");
  });

  // [Verifies: trust-sign.request-manifest-signing.signature-header-key-defaults-to-x-edge-token]
  test("writes the manifest to X-Edge-Token when signature_header_key is omitted", async ({
    request,
  }) => {
    const { routePath } = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: trustSignConfig(keyset.keysetName, { direction: "request" }), // signature_header_key deliberately omitted
    });

    const res = await proxyGet(request, routePath);
    expect(res.status()).toBe(200);

    const echoedHeaders = (await res.json()).headers;
    const token = findHeader(echoedHeaders, "X-Edge-Token");
    expect(token).toBeTruthy();
    const { header } = decodeJwt(token!);
    expect(header.kid).toBe(keyset.expectedKid);
  });
});
