import { expect, test } from "@playwright/test";
import {
  proxyGet,
  proxyRequest,
  uniquePrefix,
} from "../../../helpers/kong";
import {
  audienceMapper,
  clientLogin,
  createClient,
} from "../../../helpers/keycloak";
import {
  KEY_PATHS,
  decodeClientAssertion,
  addJwtVerification,
  capturesForClient,
  cleanupByPrefix,
  provisionPluginRoute,
  proxyPluginGet,
  selfSignedTokenEndpoint,
  tokenEndpoint,
  tokenScopes,
} from "../../../helpers/token-exchange";

const PREFIX = uniquePrefix("token-exchange-request");
let clientCounter = 0;

function clientId(label: string): string {
  clientCounter += 1;
  return `${PREFIX}-${label}-${clientCounter}`;
}

function config(id: string, endpoint: string) {
  return {
    private_key_location: KEY_PATHS.rsa2048,
    client_id: id,
    token_endpoint: endpoint,
  };
}

test.describe("token-exchange — subject extraction and endpoint request", () => {
  test.beforeAll(async ({ request }) => {
    await cleanupByPrefix(request, PREFIX);
  });

  test.afterAll(async ({ request }) => {
    await cleanupByPrefix(request, PREFIX);
  });

  test("selects the endpoint from jwt-keycloak verified context and fails closed without a match", async ({ request }) => {
    test.setTimeout(60_000);
    const issuer = "http://keycloak.localtest.me:9081/auth/realms/e2e";
    for (const mapped of [true, false]) {
      const id = clientId(mapped ? "mapped-issuer" : "unmapped-issuer");
      const subjectClient = await createClient(request, {
        standardFlowEnabled: false,
        directAccessGrantsEnabled: false,
        protocolMappers: [audienceMapper("p2p exchange audience", id)],
      });
      const subjectToken = await clientLogin(subjectClient.clientId, subjectClient.clientSecret);
      const selectedEndpoint = tokenEndpoint("success", { issuer: "selected" });
      const { routeId, routePath } = await provisionPluginRoute(request, {
        prefix: PREFIX,
        config: {
          private_key_location: KEY_PATHS.rsa2048,
          client_id: id,
          token_endpoints: [
            { issuer: "https://unmatched.example/realm", token_endpoint: tokenEndpoint("success", { issuer: "wrong" }) },
            ...(mapped ? [{ issuer, token_endpoint: selectedEndpoint }] : []),
          ],
        },
      });
      await addJwtVerification(request, routeId, routePath, id);
      const response = await proxyRequest(request, routePath, {
        headers: { Authorization: `Bearer ${subjectToken}` },
      });
      const captures = await capturesForClient(request, id);
      if (mapped) {
        expect(response.status()).toBe(200);
        expect(captures.length).toBeGreaterThan(0);
        for (const capture of captures) {
          expect(capture.path).toBe(new URL(selectedEndpoint).pathname + new URL(selectedEndpoint).search);
          expect(decodeClientAssertion(capture.form.client_assertion).payload.aud).toBe(selectedEndpoint);
          expect(capture.form.subject_token).toBe(subjectToken);
        }
      } else {
        expect(response.status()).toBe(401);
        expect((await response.json()).error.code).toBe("E6");
        expect(captures).toEqual([]);
      }
    }
  });

  // [Verifies: token-exchange.subject-token-extraction.bearer-token-extracted]
  test("extracts a bearer token after one or more whitespace characters", async ({
    request,
  }) => {
    const cases = [
      ["Bearer one-space", "one-space"],
      ["Bearer\tseveral-spaces", "several-spaces"],
    ];

    for (const [authorization, expectedSubject] of cases) {
      const id = clientId("bearer");
      const { proxyUrl } = await provisionPluginRoute(request, {
        prefix: PREFIX,
        config: config(id, tokenEndpoint("success")),
      });
      const response = await proxyPluginGet(request, proxyUrl, {
        Authorization: authorization,
      });
      expect(response.status()).toBe(200);
      const captures = await capturesForClient(request, id);
      expect(captures).toHaveLength(1);
      expect(captures[0].form.subject_token).toBe(expectedSubject);
    }
  });

  // [Verifies: token-exchange.subject-token-extraction.missing-header-handled]
  test("returns a handled 401 when Authorization is missing", async ({ request }) => {
    const id = clientId("missing-authorization");
    const { proxyUrl } = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: config(id, tokenEndpoint("success")),
    });

    const response = await proxyPluginGet(request, proxyUrl);
    expect(response.status()).toBe(401);
    expect(await response.json()).toEqual({
      message: "Token exchange failed",
      error: { code: "E5" },
    });
    expect(await capturesForClient(request, id)).toEqual([]);
  });

  // [Verifies: token-exchange.subject-token-extraction.nonmatching-header-rejected]
  test("rejects a nonmatching subject token without calling the endpoint", async ({ request }) => {
    for (const authorization of ["bearer lowercase", "Basic credentials"]) {
      const id = clientId("nonmatching");
      const { proxyUrl } = await provisionPluginRoute(request, {
        prefix: PREFIX,
        config: config(id, tokenEndpoint("success")),
      });
      const response = await proxyPluginGet(request, proxyUrl, {
        Authorization: authorization,
      });
      expect(response.status()).toBe(401);
      const captures = await capturesForClient(request, id);
      expect(captures).toEqual([]);
    }
  });

  // [Verifies: token-exchange.subject-token-extraction.embedded-bearer-substring-accepted]
  test("accepts an embedded Bearer substring", async ({ request }) => {
    const id = clientId("embedded-bearer");
    const { proxyUrl } = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: config(id, tokenEndpoint("success")),
    });
    const response = await proxyPluginGet(request, proxyUrl, {
      Authorization: "arbitrary prefix Bearer embedded-token",
    });
    expect(response.status()).toBe(200);
    const captures = await capturesForClient(request, id);
    expect(captures).toHaveLength(1);
    expect(captures[0].form.subject_token).toBe("embedded-token");
  });

  // [Verifies: token-exchange.token-endpoint-request.standard-request]
  test("sends one canonical form-encoded exchange request", async ({ request }) => {
    const id = clientId("standard-request");
    const endpoint = tokenEndpoint("success");
    const { proxyUrl } = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: config(id, endpoint),
    });
    const response = await proxyPluginGet(request, proxyUrl, {
      Authorization: "Bearer inbound-subject",
    });
    expect(response.status()).toBe(200);

    const captures = await capturesForClient(request, id);
    expect(captures).toHaveLength(1);
    const capture = captures[0];
    expect(capture.method).toBe("POST");
    expect(capture.headers["content-type"]).toContain("application/x-www-form-urlencoded");
    expect(capture.headers.accept).toBe("application/json");
    expect(capture.form.client_id).toBe(id);
    expect(capture.form.client_assertion.split(".")).toHaveLength(3);
    expect(capture.form.client_assertion_type).toBe(
      "urn:ietf:params:oauth:client-assertion-type:jwt-bearer"
    );
    expect(capture.form.grant_type).toBe(
      "urn:ietf:params:oauth:grant-type:token-exchange"
    );
    expect(capture.form.subject_token_type).toBe(
      "urn:ietf:params:oauth:token-type:access_token"
    );
    expect(capture.form.requested_token_type).toBe(
      "urn:ietf:params:oauth:token-type:access_token"
    );
    expect(capture.form.subject_token).toBe("inbound-subject");
  });

  // [Verifies: token-exchange.token-endpoint-request.standard-request]
  test("verifies the token endpoint TLS certificate", async ({ request }) => {
    const id = clientId("tls-verification");
    const { proxyUrl } = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: config(id, selfSignedTokenEndpoint()),
    });
    const response = await proxyPluginGet(request, proxyUrl, {
      Authorization: "Bearer inbound",
    });
    expect(response.status()).toBe(500);
    const body = await response.json();
    expect(body.message).toBe("Token exchange failed");
    expect(body.error).toMatchObject({ code: "E1" });
    expect(await capturesForClient(request, id)).toEqual([]);
  });

  // [Verifies: token-exchange.token-endpoint-request.audience-conditional]
  test("includes audience only when configured", async ({ request }) => {
    const configuredId = clientId("audience-set");
    const configured = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: {
        ...config(configuredId, tokenEndpoint("success")),
        audience: "payments-api",
      },
    });
    expect(
      (
        await proxyGet(request, configured.routePath, {
          headers: { Authorization: "Bearer inbound" },
        })
      ).status()
    ).toBe(200);
    const configuredCaptures = await capturesForClient(request, configuredId);
    expect(configuredCaptures).toHaveLength(1);
    expect(configuredCaptures[0].form.audience).toBe("payments-api");

    const omittedId = clientId("audience-unset");
    const omitted = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: config(omittedId, tokenEndpoint("success")),
    });
    expect(
      (
        await proxyGet(request, omitted.routePath, {
          headers: { Authorization: "Bearer inbound" },
        })
      ).status()
    ).toBe(200);
    const omittedCaptures = await capturesForClient(request, omittedId);
    expect(omittedCaptures).toHaveLength(1);
    expect(omittedCaptures[0].form).not.toHaveProperty("audience");
  });

  // [Verifies: token-exchange.token-endpoint-request.scopes-joined-in-order]
  test("joins scopes in configured order and omits an empty scope", async ({ request }) => {
    const configuredId = clientId("scopes-set");
    const configured = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: {
        ...config(configuredId, tokenEndpoint("success")),
        scopes: ["read:first", "write:second", "admin:third"],
      },
    });
    expect(
      (
        await proxyGet(request, configured.routePath, {
          headers: { Authorization: "Bearer inbound" },
        })
      ).status()
    ).toBe(200);
    const configuredCaptures = await capturesForClient(request, configuredId);
    expect(configuredCaptures).toHaveLength(1);
    expect(configuredCaptures[0].form.scope).toBe(
      "read:first write:second admin:third"
    );

    const emptyId = clientId("scopes-empty");
    const empty = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: {
        ...config(emptyId, tokenEndpoint("success")),
        scopes: [],
      },
    });
    expect(
      (
        await proxyGet(request, empty.routePath, {
          headers: { Authorization: "Bearer inbound" },
        })
      ).status()
    ).toBe(200);
    const emptyCaptures = await capturesForClient(request, emptyId);
    expect(emptyCaptures).toHaveLength(1);
    expect(emptyCaptures[0].form).not.toHaveProperty("scope");
  });

  // [Verifies: token-exchange.scope-transfer.verified-subject-scopes]
  test("uses the verified subject token scopes instead of configured scopes", async ({
    request,
  }) => {
    const id = clientId("verified-subject-scopes");
    const subjectClient = await createClient(request, {
      standardFlowEnabled: false,
      directAccessGrantsEnabled: false,
      protocolMappers: [audienceMapper("sdx exchange audience", id)],
    });
    const subjectToken = await clientLogin(
      subjectClient.clientId,
      subjectClient.clientSecret
    );
    const subjectScopes = tokenScopes(subjectToken);
    expect(subjectScopes.length).toBeGreaterThan(0);
    const targetPrivacyZoneScope = "urn:ca:bc:gov:provider";
    const managedScopeAllowlist = [
      subjectScopes[0],
      "managed.scope.not.in.subject",
    ];
    const expectedScopes = [subjectScopes[0], targetPrivacyZoneScope];

    const { routePath, routeId } = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: {
        ...config(id, tokenEndpoint("success")),
        scopes: managedScopeAllowlist,
        scope_source: "verified_subject_token",
        target_privacy_zone_scope: targetPrivacyZoneScope,
        audience: "provider-resource",
      },
    });
    await addJwtVerification(request, routeId, routePath, id);

    const response = await proxyRequest(request, routePath, {
      headers: { Authorization: `Bearer ${subjectToken}` },
      shouldRetry: async (candidate) => {
        if (candidate.status() !== 200) {
          return true;
        }
        const captures = await capturesForClient(request, id);
        return captures.at(-1)?.form.scope !== expectedScopes.join(" ");
      },
    });

    expect(response.status()).toBe(200);
    const captures = await capturesForClient(request, id);
    expect(captures.length).toBeGreaterThan(0);
    const capture = captures.at(-1)!;
    expect(capture.form.scope?.split(" ")).toEqual(expectedScopes);
    expect(capture.form.scope).not.toContain("managed.scope.not.in.subject");
    for (const excluded of subjectScopes.slice(1)) {
      expect(capture.form.scope?.split(" ")).not.toContain(excluded);
    }
  });

  // [Verifies: token-exchange.scope-transfer.managed-allowlist-required]
  test("fails closed when verified-subject scope allowlist is empty", async ({
    request,
  }) => {
    const id = clientId("verified-empty-allowlist");
    const subjectClient = await createClient(request, {
      standardFlowEnabled: false,
      directAccessGrantsEnabled: false,
      protocolMappers: [audienceMapper("sdx exchange audience", id)],
    });
    const subjectToken = await clientLogin(
      subjectClient.clientId,
      subjectClient.clientSecret
    );
    const { routePath, routeId } = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: {
        ...config(id, tokenEndpoint("success")),
        scopes: [],
        scope_source: "verified_subject_token",
      },
    });
    await addJwtVerification(request, routeId, routePath, id);

    const response = await proxyRequest(request, routePath, {
      headers: { Authorization: "Bearer " + subjectToken },
    });

    expect(response.status()).toBe(500);
    const body = await response.json();
    expect(body.message).toContain(
      "The SDX token-exchange client is not configured to complete this request."
    );
    expect(body.error).toEqual({
      code: "SDX_TOKEN_EXCHANGE_CONFIGURATION_ERROR",
    });
    expect(await capturesForClient(request, id)).toEqual([]);
  });

  // [Verifies: token-exchange.scope-transfer.query-token-rejected]
  test("does not accept a verified token from the jwt query parameter", async ({
    request,
  }) => {
    const subjectClient = await createClient(request, {
      standardFlowEnabled: false,
      directAccessGrantsEnabled: false,
    });
    const subjectToken = await clientLogin(
      subjectClient.clientId,
      subjectClient.clientSecret
    );
    const id = clientId("query-token-rejected");
    const { proxyUrl, routePath, routeId } = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: {
        ...config(id, tokenEndpoint("success")),
        scopes: tokenScopes(subjectToken),
        scope_source: "verified_subject_token",
      },
    });
    await addJwtVerification(request, routeId, routePath, id);

    const response = await request.get(
      `${proxyUrl}/headers?jwt=${encodeURIComponent(subjectToken)}`
    );

    expect(response.status()).toBe(401);
    const body = await response.json();
    expect(body).toEqual({ message: "Unauthorized" });
    expect(body.error?.code).not.toBe("E4");
    expect(await capturesForClient(request, id)).toEqual([]);
  });

  // [Verifies: token-exchange.audience-transfer.configured-and-original]
  // [Verifies: token-exchange.audience-transfer.repeated-parameters]
  // [Verifies: token-exchange.audience-transfer.exchange-client-retained]
  // [Verifies: token-exchange.audience-transfer.authorized-party-excluded]
  test("merges the configured audience while retaining the SDX client", async ({
    request,
  }) => {
    const id = clientId("verified-subject-audiences");
    const subjectClientId = clientId("subject-authorized-party");
    const configuredAudience = "provider-resource";
    const optionalAudience = "provider-downstream-client";
    const subjectClient = await createClient(request, {
      clientId: subjectClientId,
      standardFlowEnabled: false,
      directAccessGrantsEnabled: false,
      protocolMappers: [
        audienceMapper("sdx exchange audience", id),
        audienceMapper("subject client audience", subjectClientId),
        audienceMapper("configured provider audience", configuredAudience),
        audienceMapper("optional downstream audience", optionalAudience),
      ],
    });
    const subjectToken = await clientLogin(
      subjectClient.clientId,
      subjectClient.clientSecret
    );
    const { routePath, routeId } = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: {
        ...config(id, tokenEndpoint("success")),
        audience: configuredAudience,
        scopes: tokenScopes(subjectToken),
        scope_source: "verified_subject_token",
      },
    });
    await addJwtVerification(request, routeId, routePath, id);

    const response = await proxyRequest(request, routePath, {
      headers: { Authorization: `Bearer ${subjectToken}` },
      shouldRetry: async (candidate) => {
        if (candidate.status() !== 200) return true;
        return (await capturesForClient(request, id)).length === 0;
      },
    });

    expect(response.status()).toBe(200);
    const captures = await capturesForClient(request, id);
    expect(captures).toHaveLength(1);
    const requestedAudiences = captures[0].formAll.audience;
    expect(requestedAudiences).toHaveLength(3);
    expect(requestedAudiences[0]).toBe(configuredAudience);
    expect(requestedAudiences).toEqual(
      expect.arrayContaining([configuredAudience, id, optionalAudience])
    );
    expect(requestedAudiences).not.toContain(subjectClientId);
  });

  // [Verifies: token-exchange.audience-transfer.string-audience]
  // [Verifies: token-exchange.audience-transfer.configured-audience-optional]
  test("exchanges a token containing only the SDX client audience", async ({
    request,
  }) => {
    const id = clientId("sdx-audience-only");
    const subjectClient = await createClient(request, {
      standardFlowEnabled: false,
      directAccessGrantsEnabled: false,
      protocolMappers: [audienceMapper("sdx exchange audience", id)],
    });
    const subjectToken = await clientLogin(
      subjectClient.clientId,
      subjectClient.clientSecret
    );
    const { routePath, routeId } = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: {
        ...config(id, tokenEndpoint("success")),
        scopes: tokenScopes(subjectToken),
        scope_source: "verified_subject_token",
      },
    });
    await addJwtVerification(request, routeId, routePath, id);

    const response = await proxyRequest(request, routePath, {
      headers: { Authorization: `Bearer ${subjectToken}` },
      shouldRetry: async (candidate) => {
        if (candidate.status() !== 200) return true;
        return (await capturesForClient(request, id)).length === 0;
      },
    });

    expect(response.status()).toBe(200);
    const captures = await capturesForClient(request, id);
    expect(captures).toHaveLength(1);
    expect(captures[0].formAll.audience).toEqual([id]);
  });

  // [Verifies: token-exchange.audience-transfer.subject-not-authorized]
  test("returns a correlated 400 before exchange when the subject omits the SDX client", async ({
    request,
  }) => {
    const id = clientId("missing-sdx-audience");
    const subjectClient = await createClient(request, {
      standardFlowEnabled: false,
      directAccessGrantsEnabled: false,
      protocolMappers: [
        audienceMapper("unrelated audience", "provider-downstream-client"),
      ],
    });
    const subjectToken = await clientLogin(
      subjectClient.clientId,
      subjectClient.clientSecret
    );

    const { routePath, routeId } = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: {
        ...config(id, tokenEndpoint("success")),
        audience: "provider-resource",
        scopes: tokenScopes(subjectToken),
        scope_source: "verified_subject_token",
      },
    });
    await addJwtVerification(request, routeId, routePath, id);

    const response = await proxyRequest(request, routePath, {
      headers: { Authorization: `Bearer ${subjectToken}` },
    });

    expect(response.status()).toBe(400);
    const requestId = response.headers()["x-kong-request-id"];
    expect(requestId).toBeTruthy();
    expect(await response.json()).toEqual({
      message:
        "The supplied token is not authorized for SDX token exchange. " +
        `Refer to the SDX documentation and use request ID ${requestId} when requesting support.`,
      error: { code: "SDX_TOKEN_EXCHANGE_NOT_AUTHORIZED" },
    });
    expect(await capturesForClient(request, id)).toEqual([]);
  });

  // [Verifies: token-exchange.token-endpoint-request.timeout-field-unavailable]
  test("uses a configured timeout and the 10-second default", async ({ request }) => {
    const configuredId = clientId("timeout-configured");
    const configured = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: {
        ...config(configuredId, tokenEndpoint("success", { delay_ms: 1000 })),
        timeout: 150,
      },
    });
    const configuredResponse = await proxyPluginGet(request, configured.proxyUrl, {
      Authorization: "Bearer inbound",
    });
    expect(configuredResponse.status()).toBe(500);
    expect((await configuredResponse.json()).error).toMatchObject({ code: "E1" });
    const configuredCaptures = await capturesForClient(request, configuredId);
    expect(configuredCaptures).toHaveLength(1);
    expect(Date.now() - configuredCaptures[0].receivedAt).toBeLessThan(900);

    const defaultId = clientId("timeout-default");
    const omitted = await provisionPluginRoute(request, {
      prefix: PREFIX,
      config: config(defaultId, tokenEndpoint("success", { delay_ms: 11_000 })),
    });
    const defaultResponse = await proxyPluginGet(request, omitted.proxyUrl, {
      Authorization: "Bearer inbound",
    });
    expect(defaultResponse.status()).toBe(500);
    expect((await defaultResponse.json()).error).toMatchObject({ code: "E1" });
    const defaultCaptures = await capturesForClient(request, defaultId);
    expect(defaultCaptures).toHaveLength(1);
    const elapsedFromEndpointRequest = Date.now() - defaultCaptures[0].receivedAt;
    expect(elapsedFromEndpointRequest).toBeGreaterThanOrEqual(9_000);
    expect(elapsedFromEndpointRequest).toBeLessThan(13_000);
  });
});
